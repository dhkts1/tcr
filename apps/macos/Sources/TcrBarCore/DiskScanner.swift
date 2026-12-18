import Darwin
import Foundation

/// The cache file, `~/.cache/tcr/disk-sizes.json`, written for scripts that
/// want sizes without running `du` as much as for the tab. Shape (version 1):
///
///     { "version": 1,
///       "rows": [ { "ref": { "path", "kind", "name"?, "memberCount"?, "linkTarget"? },
///                   "touched", "size"?, "method"?: "walk" | "walkCapped" (absent: "dirStats"),
///                   "scannedAt"?, "signalAtScan"?, "sourceEstimate"?,
///                   "buildOutputs"?: [ { "relativePath", "kind", "allocated"?, "fromPackageCache"?,
///                                        "notSized"? } ],
///                   "nested"?, "stale"?, "changedAt"? } ] }
///
/// `size` is `du`'s figure for the row's folder (or the sum over a group's
/// members). For a checkout it is what was sized plus `sourceEstimate`, the
/// tracked files' sum from the git index, so with `sourceEstimate` present the
/// size is an estimate. A root's "other" row has the root's
/// path and the name `other`; its `nested` are the entries lifted out as
/// their own rows. Dates are whole seconds since 1970. An absent number is
/// 0, an absent flag false, `signalAtScan` absent means equal to `touched`,
/// and `name` absent means the path's last component.
public struct DiskSizesFile: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public var version = DiskSizesFile.currentVersion
    public var rows: [DiskItem] = []
}

public struct DiskScanCache: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public static func standard(home: String) -> DiskScanCache {
        DiskScanCache(url: URL(fileURLWithPath: home + "/.cache/tcr/disk-sizes.json"))
    }

    /// `nil` when there is no cache or it is another version: everything is re-sized.
    public func load() -> DiskSizesFile? {
        guard let data = try? Data(contentsOf: url),
            let file = try? JSONDecoder().decode(DiskSizesFile.self, from: data),
            file.version == DiskSizesFile.currentVersion
        else { return nil }
        return file
    }

    public func save(_ file: DiskSizesFile) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(file).write(to: url, options: .atomic)
    }
}

public struct DiskScanProgress: Equatable, Sendable {
    /// Rows waiting to be sized again: those with no size yet and those whose
    /// size is out of date.
    public var stale = 0
    /// Rows with no size at all, links left out: what the headline's
    /// "N to size" counts, so the footer says the same number with the same words.
    public var unsized = 0
    public var sizing = false
    public var lastError: String?
    /// The live stream is held: the tab is open.
    public var live = false
    /// Rows sized since this opening, and when its sizing ended, how long it took.
    public var sizedThisPass = 0
    public var passSeconds: TimeInterval?

    public init() {}
}

/// Keeps the Disk tab's row sizes current at about no cost.
///
/// A row's size is one kernel call (``DiskDirStats``), or the bounded walk
/// when the call is refused. Nothing is sized twice without a reason: a row is
/// re-sized only when one of its signals moved (a handful of `stat`s: its
/// folder, its git index, HEAD and its log, its build folders and lockfiles),
/// when its size is older than ``maxAge``, or when the live stream named it
/// while the tab was visible, and then only once it has been quiet for
/// ``settle`` (a build in progress is in use anyway).
///
/// ``open()`` draws from the cache at once, re-checks signals, holds the live
/// stream and sizes stale rows, the ones on screen first, two at a time, for
/// at most ``openBudget``. ``close()`` stops all of it. ``tick(budget:)`` is the
/// same without the stream, for the hourly background activity. With the tab
/// closed and no tick running, nothing of this runs.
///
/// What deleting frees is a property of a SET of rows and needs the exact
/// walk: ``measureFreed(_:isCancelled:)``, on demand.
public final class DiskScanner: @unchecked Sendable {
    public typealias Observer = (_ items: [DiskItem], _ progress: DiskScanProgress) -> Void
    public typealias Sizer = (String) -> (bytes: Int64, method: DiskDirStats.Method)?

    public static let defaultSettle: TimeInterval = 10 * 60
    public static let defaultMaxAge: TimeInterval = 7 * 86_400
    /// An entry of a root's "other" row this large is its own row.
    public static let defaultFloor: Int64 = 1_000_000_000

    private let roots: DiskRoots
    private let cache: DiskScanCache
    private let size: Sizer
    /// One kernel call and no walk: how an entry of "other" is read.
    private let probe: (String) -> Int64?
    private let floor: Int64
    private let exactSizer: DirectorySizer
    private let settle: TimeInterval
    private let maxAge: TimeInterval
    private let openBudget: TimeInterval
    private let observer: Observer
    private let state = DispatchQueue(label: "tcr.disk.state", qos: .utility)
    private let workers = DispatchQueue(label: "tcr.disk.size", qos: .utility, attributes: .concurrent)
    /// The workers an open started; empty once a close has let the call in flight finish.
    private let running = DispatchGroup()
    private let lock = NSLock()
    private var generation = 0
    // Below: touched on `state` only.
    private var file = DiskSizesFile()
    private var loaded = false
    private var live: DiskLiveStream?
    private var claimed: Set<String> = []
    private var visible: Set<String> = []
    private var lastSave = Date.distantPast
    /// The rows as last read from or written to the cache file.
    private var savedFile = DiskSizesFile()
    private var progress = DiskScanProgress()
    /// Live events between drains, as row ids: the stream's queue inserts,
    /// the drain takes them every ``drainInterval``. An event for a row
    /// already waiting is a set insert that changes nothing.
    private let pendingLock = NSLock()
    private var pendingRows: Set<String> = []
    private var pendingRescan: Set<String> = []
    /// Changed folders the stream has named since this scanner was made
    /// (the measurement harness reads it).
    private var notedPaths = 0
    var eventsNoted: Int {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return notedPaths
    }
    private var drainTimer: DispatchSourceTimer?
    /// This pass sizes only rows with no size yet (``tick(budget:unsizedOnly:)``).
    private var unsizedOnly = false
    public static let drainInterval: TimeInterval = 2

    public init(
        roots: DiskRoots, cache: DiskScanCache, size: @escaping Sizer = { DiskDirStats.size(of: $0) },
        probe: @escaping (String) -> Int64? = { DiskDirStats.read($0)?.bytes },
        floor: Int64 = DiskScanner.defaultFloor,
        exactSizer: DirectorySizer = BulkAttributeSizer(entryLimit: .max, sampleDependencies: false),
        settle: TimeInterval = DiskScanner.defaultSettle, maxAge: TimeInterval = DiskScanner.defaultMaxAge,
        openBudget: TimeInterval = 120, observer: @escaping Observer
    ) {
        self.roots = roots
        self.cache = cache
        self.size = size
        self.probe = probe
        self.floor = floor
        self.exactSizer = exactSizer
        self.settle = settle
        self.maxAge = maxAge
        self.openBudget = openBudget
        self.observer = observer
    }

    // MARK: Lifetime

    public func open() {
        let token = bump()
        state.async { [self] in
            loadIfNeeded()
            unsizedOnly = false
            publish()
            refresh()
            // One stream per scanner: a second open replaces, never adds.
            live?.stop()
            live = DiskLiveStream(roots: roots.roots.map(\.path)) { [weak self] batch in
                self?.note(batch)
            }
            drainTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: state)
            timer.schedule(
                deadline: .now() + Self.drainInterval, repeating: Self.drainInterval,
                leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.drain() }
            timer.resume()
            drainTimer = timer
            let started = Date()
            progress.live = live != nil
            progress.sizedThisPass = 0
            progress.passSeconds = nil
            publish()
            let deadline = started.addingTimeInterval(openBudget)
            for _ in 0..<2 { workers.async(group: running) { [self] in work(token, deadline: deadline) } }
            // The footer's "sized N in X s" is this, measured, never a guess.
            running.notify(queue: state) { [self] in
                guard isCurrent(token) else { return }
                progress.passSeconds = Date().timeIntervalSince(started)
                publish()
            }
        }
    }

    public func close() {
        _ = bump()
        state.async { [self] in
            live?.stop()
            live = nil
            drainTimer?.cancel()
            drainTimer = nil
            progress.live = false
            save(force: true)
        }
    }

    /// After a delete: the rows named are read again now, with no settle wait,
    /// and the listing too, so a removed folder's row goes. Runs only while open.
    public func rescan(_ ids: [String]) {
        lock.lock()
        let token = generation
        lock.unlock()
        state.async { [self] in
            guard live != nil else { return }
            for index in file.rows.indices where ids.contains(file.rows[index].id) {
                file.rows[index].stale = true
                file.rows[index].changedAt = nil
            }
            refresh()
            let deadline = Date().addingTimeInterval(openBudget)
            for _ in 0..<2 { workers.async(group: running) { [self] in work(token, deadline: deadline) } }
        }
    }

    /// Blocks until the workers an open started have stopped. A close stops
    /// them at the next kernel call; the call in flight runs to its end, since
    /// an unmarked directory is walked inside the kernel and the call cannot be
    /// interrupted.
    func waitUntilStopped() {
        running.wait()
    }

    /// One pass with the tab hidden: re-check signals, size stale rows two at
    /// a time until `budget` runs out, save. Blocks the caller; run it at
    /// background QoS. `unsizedOnly`: size only rows that have never had a
    /// size (the first population), leaving stale ones for an opening.
    @discardableResult
    public func tick(budget: TimeInterval, unsizedOnly: Bool = false) -> DiskScanProgress {
        let token = bump()
        state.sync {
            loadIfNeeded()
            refresh()
            self.unsizedOnly = unsizedOnly
        }
        let deadline = Date().addingTimeInterval(budget)
        let group = DispatchGroup()
        for _ in 0..<2 { workers.async(group: group) { [self] in work(token, deadline: deadline) } }
        group.wait()
        return state.sync {
            save(force: true)
            return progress
        }
    }

    /// Rows on screen, sized first.
    public func prioritize(_ paths: [String]) {
        state.async { [self] in visible = Set(paths) }
    }

    /// The first population is done: every row has had a size once (a link
    /// stands for another row and has none of its own).
    public static func populated(_ rows: [DiskItem]) -> Bool {
        // A row read once and failed (unreadable, gone) counts as done too:
        // it is not retried by the first population, which would never end.
        rows.allSatisfy { $0.size != nil || $0.ref.linkTarget != nil || $0.scannedAt != nil }
    }

    /// ``populated(_:)`` of this scanner's rows.
    public func isPopulated() -> Bool {
        state.sync {
            loadIfNeeded()
            return Self.populated(file.rows)
        }
    }

    public func items() -> [DiskItem] {
        state.sync {
            loadIfNeeded()
            return file.rows
        }
    }

    /// What deleting these rows together gives back: the exact walk of every
    /// folder they stand for, resolved as one set (a hard link or a clone
    /// group is freed only when all its names are in the set). Seconds on a
    /// large row, so the caller shows a measuring state; never cached.
    public func measureFreed(_ refs: [DiskItemRef], isCancelled: () -> Bool = { false }) throws -> DiskUsage {
        var parts: [(prefix: String, usage: DiskUsage)] = []
        for ref in refs {
            let role: DiskPartRole = ref.kind == .caches || ref.kind == .targets ? .build(.whole) : .source
            for path in ref.paths {
                parts.append(
                    (
                        prefix: "",
                        usage: try exactSizer.measure(
                            path: path, role: role, shallow: false, isCancelled: isCancelled)
                    ))
            }
        }
        return DiskUsage.combined(parts)
    }

    /// The stream's side, on its own queue: each changed folder becomes the
    /// id of the row it falls in (byte compares, no sort) and goes into a
    /// set. Nothing here touches the rows, so no event waits on sizing and
    /// no sizing waits on events.
    func note(_ changes: DiskChanges) {
        // Slices first: a batch names the same few rows many times over, and
        // only each distinct row becomes a string.
        var slices: Set<Substring> = []
        for path in changes.paths {
            if let hit = roots.rowSlice(for: path) { slices.insert(hit.row) }
        }
        let rows = slices.map(String.init)
        pendingLock.lock()
        pendingRows.formUnion(rows)
        notedPaths += changes.paths.count
        pendingRescan.formUnion(changes.rescanRoots)
        pendingLock.unlock()
    }

    /// Takes what the stream noted since the last drain and marks those rows.
    private func drain() {
        pendingLock.lock()
        let rows = pendingRows
        let rescan = pendingRescan
        pendingRows = []
        pendingRescan = []
        pendingLock.unlock()
        guard !rows.isEmpty || !rescan.isEmpty else { return }
        apply(rows: rows, rescanRoots: rescan)
    }

    /// The order a pass would size the stale rows in, with nothing sized (tests).
    func claimOrder() -> [String] {
        state.sync {
            loadIfNeeded()
            refresh()
            var out: [String] = []
            while let next = claimNext() { out.append(next.id) }
            claimed.removeAll()
            return out
        }
    }

    /// Holds the scanner's queue for `seconds`, as a long step would (tests).
    func occupyQueue(for seconds: TimeInterval) {
        state.async { Thread.sleep(forTimeInterval: seconds) }
    }

    /// Applies changes as if the live stream had delivered them, drained at
    /// once (tests).
    func ingest(_ changes: DiskChanges) {
        note(changes)
        state.sync {
            loadIfNeeded()
            drain()
        }
    }

    private func bump() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        return generation
    }

    private func isCurrent(_ token: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == token
    }

    // MARK: Rows and signals

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let stored = cache.load() {
            file = stored
            savedFile = stored
        }
    }

    /// The roots' rows plus nested repositories, each with its signals read
    /// again: a moved signal or an old size makes the row stale.
    private func refresh() {
        var known = Dictionary(uniqueKeysWithValues: file.rows.map { ($0.id, $0) })
        var listed = roots.list()
        for parent in file.rows {
            for relative in parent.nested ?? [] {
                let path = parent.ref.path + "/" + relative
                guard !listed.contains(where: { $0.id == path }), Self.isDirectory(path) else { continue }
                // An entry lifted out of "other" is named by itself, a nested repository under its parent.
                let name =
                    roots.isRest(parent.ref)
                    ? relative : (parent.ref.name as NSString).appendingPathComponent(relative)
                listed.append(
                    DiskItem(ref: .init(path: path, kind: parent.ref.kind, name: name), touched: .distantPast)
                )
            }
        }
        let now = Date()
        file.rows = listed.map { fresh in
            var row = known.removeValue(forKey: fresh.id) ?? fresh
            // A pattern that gained or lost a member is stale whatever the mtimes say.
            let membersMoved = row.ref.memberCount != fresh.ref.memberCount
            row.ref = fresh.ref
            row.touched = Self.signal(for: row)
            // A cache folder is written by its tool all day and its size is
            // only shown, never acted on, so its mtime is not a reason to read
            // it again: the age cap and a live event while the tab is open are.
            // Measured: one hour on a busy Mac moved ten cache folders' mtimes
            // and the cache roots', a re-read costing seconds of kernel time
            // each. A leftover pattern's row keeps its signal: it is acted on.
            let signalCounts = !(row.ref.kind == .caches && row.ref.memberCount == 0)
            if row.ref.linkTarget != nil {
                row.stale = false
            } else if row.size == nil || membersMoved
                || (signalCounts && row.touched > (row.signalAtScan ?? .distantPast))
                || now.timeIntervalSince(row.scannedAt ?? .distantPast) > maxAge
            {
                row.stale = true
            }
            return row
        }
        publish()
    }

    /// Drained live events: each row id the stream noted is stale and
    /// changed now. An id no row stands for (a loose entry of a root) is its
    /// root's "other" row; a row with nested repositories marks them too. A
    /// root whose events cannot be trusted marks every row in it. One pass
    /// over the rows, whatever the event count.
    private func apply(rows changed: Set<String>, rescanRoots: Set<String>) {
        let now = Date()
        var owner: [String: Int] = [:]
        var rest: [String: Int] = [:]
        var nestedUnder: [String: [Int]] = [:]
        for index in file.rows.indices {
            let ref = file.rows[index].ref
            if roots.isRest(ref) {
                rest[ref.path] = index
                continue
            }
            for path in ref.paths { owner[path] = index }
            if let parent = roots.rowPath(for: ref.path)?.row, parent != ref.path {
                nestedUnder[parent, default: []].append(index)
            }
        }
        var marked: Set<Int> = []
        for id in changed {
            if let index = owner[id] {
                marked.insert(index)
                marked.formUnion(nestedUnder[id] ?? [])
            } else if let root = roots.rowPath(for: id)?.root.path, let index = rest[root] {
                marked.insert(index)
            }
        }
        if !rescanRoots.isEmpty {
            for index in file.rows.indices
            where roots.rowPath(for: file.rows[index].ref.path).map({ rescanRoots.contains($0.root.path) })
                == true
            {
                marked.insert(index)
            }
        }
        for index in marked where file.rows[index].ref.linkTarget == nil {
            file.rows[index].stale = true
            file.rows[index].changedAt = now
        }
        if !marked.isEmpty { publish() }
    }

    /// The newest mtime among a row's signals: its folders (a group's first
    /// 16), and for a checkout its git index, HEAD, HEAD's log, each known
    /// build folder, cargo's tag in it and the lockfile beside a dependency
    /// folder. A handful of `lstat`s.
    static func signal(for row: DiskItem) -> Date {
        var paths = Array(row.ref.paths.prefix(16))
        if row.ref.kind == .worktrees || row.ref.kind == .checkouts, row.ref.linkTarget == nil {
            if let index = try? GitIndexReader.indexPath(checkout: row.ref.path) {
                let gitdir = (index as NSString).deletingLastPathComponent
                paths += [index, gitdir + "/HEAD", gitdir + "/logs/HEAD"]
            }
            for output in row.buildOutputs {
                let folder = row.ref.path + "/" + output.relativePath
                paths.append(folder)
                if output.kind == .cargo { paths.append(folder + "/CACHEDIR.TAG") }
                if case .sampleFirst(let lockfiles) = BuildOutputTable.strategy(for: output.kind) {
                    let parent = (folder as NSString).deletingLastPathComponent
                    paths += lockfiles.map { parent + "/" + $0 }
                }
            }
        }
        var newest = Date.distantPast
        for path in paths {
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            newest = max(newest, Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)))
        }
        return newest
    }

    // MARK: Sizing

    /// Rows with no size at all first, then visible rows, then payoff (caches
    /// and leftovers, target roots, worktrees, checkouts); a row a live event
    /// named within ``settle`` waits. A row with no size shows a blank where
    /// a stale one still shows a figure, so refreshing 470 stale sizes ahead
    /// of 222 blanks (a live Mac, 2026-12-18) left the blanks for ever.
    private func claimNext(now: Date = Date()) -> DiskItem? {
        // "other" subtracts the sizes of its root's other rows, so it waits
        // until none of them is stale or being sized.
        // (In a first population only rows with no size yet are waited on: a
        // stale size is still one to subtract.)
        let pending = file.rows.filter {
            ($0.stale && $0.ref.linkTarget == nil && !(unsizedOnly && $0.size != nil))
                || claimed.contains($0.id)
        }
        let candidates = file.rows.filter { row in
            row.stale && !claimed.contains(row.id)
                && !(unsizedOnly && (row.size != nil || row.scannedAt != nil))
                && !(row.size != nil && row.changedAt.map { now.timeIntervalSince($0) < settle } == true)
                && !(roots.isRest(row.ref)
                    && pending.contains { $0.id != row.id && $0.ref.path.hasPrefix(row.ref.path + "/") })
        }
        func rank(_ row: DiskItem) -> Int {
            let base: Int
            switch row.ref.kind {
            case .caches: base = 0
            case .targets: base = 1
            case .worktrees: base = 2
            case .checkouts: base = 3
            }
            // Never read: first. A row read once and failed is not, or it would lead every pass.
            return (row.size == nil && row.scannedAt == nil ? 0 : 100) + (visible.contains(row.id) ? 0 : 10)
                + base
        }
        guard let next = candidates.min(by: { rank($0) < rank($1) }) else { return nil }
        claimed.insert(next.id)
        return next
    }

    private func work(_ token: Int, deadline: Date) {
        while isCurrent(token), Date() < deadline {
            guard let (row, rows) = state.sync(execute: { claimNext().map { ($0, file.rows) } }) else {
                break
            }
            let rest = roots.isRest(row.ref)
            // A close or a new open stops a row between its kernel calls, and a
            // row it stopped is dropped, not saved half-sized. A row let finish
            // went on for its remaining calls after a close.
            let stopped = { [self] in !isCurrent(token) }
            let (sized, lifted) =
                rest
                ? measureRest(row, rows: rows, isCancelled: stopped)
                : (measure(row, isCancelled: stopped), [])
            if stopped() {
                state.sync { _ = claimed.remove(row.id) }
                break
            }
            state.sync {
                claimed.remove(row.id)
                if let index = file.rows.firstIndex(where: { $0.id == row.id }) { file.rows[index] = sized }
                for big in lifted {
                    if let index = file.rows.firstIndex(where: { $0.id == big.id }) {
                        file.rows[index] = big
                    } else {
                        file.rows.append(big)
                    }
                }
                // Nested repositories are rows from now, sized in this same pass.
                for relative in rest ? [] : sized.nested ?? [] {
                    let path = sized.ref.path + "/" + relative
                    guard !file.rows.contains(where: { $0.id == path }) else { continue }
                    let name = (sized.ref.name as NSString).appendingPathComponent(relative)
                    file.rows.append(
                        DiskItem(
                            ref: .init(path: path, kind: sized.ref.kind, name: name), touched: .distantPast))
                }
                progress.sizedThisPass += 1 + lifted.count
                publish()
                save(force: false)
            }
        }
        state.sync {
            progress.sizing = !claimed.isEmpty
            publish()
        }
    }

    /// One row: its size, and for a checkout its build folders (one call
    /// each), its source estimate from the index, and the repositories at its
    /// top level.
    ///
    /// Tracked source is never sized: the index's sum stands for it, and the
    /// row's size is then an estimate (it runs 10-20% under the allocated
    /// blocks). What is sized is what the index does not list: `.git`, each
    /// untracked top-level entry, and every build or dependency folder found
    /// beside any tracked folder (``buildFolders(checkout:index:)``), so a
    /// `.venv` two levels down counts (a worktree shown at 5.13 GB was 14.36
    /// GB on disk for want of them). A dependency folder filled from a
    /// package cache is flagged and not sized, since deleting it frees about
    /// nothing. The whole folder is never read here: on a folder not marked
    /// for directory statistics that walks inside the kernel, and a first
    /// population of 386 rows that way took over 8 minutes for 55 rows
    /// (61 s of kernel CPU, 2026-12-15). The exact walk of one row is on
    /// demand, "Measure freed" (``measureFreed(_:isCancelled:)``).
    func measure(
        _ row: DiskItem, isCancelled: () -> Bool = { false }
    ) -> DiskItem {
        var out = row
        out.stale = false
        out.changedAt = nil
        out.scannedAt = Date()
        var total: Int64 = 0
        var method = DiskDirStats.Method.dirStats
        var sized = false
        func add(_ path: String) {
            guard !isCancelled(), let reading = size(path) else { return }
            sized = true
            total += reading.bytes
            // The weakest method of any part names the row's: capped, then walk.
            if Self.weakness(reading.method) > Self.weakness(method) { method = reading.method }
        }
        guard row.ref.kind == .worktrees || row.ref.kind == .checkouts else {
            for path in row.ref.paths { add(path) }
            out.size = sized ? total : nil
            out.method = sized ? method : nil
            out.touched = Self.signal(for: out)
            out.signalAtScan = out.touched
            return out
        }
        let index = try? GitIndexReader.read(checkout: row.ref.path)
        out.sourceEstimate = index?.trackedBytes
        let plan = Self.buildFolders(checkout: row.ref.path, index: index)
        out.nested = plan.nested.isEmpty ? nil : plan.nested
        // What the index does not list is sized, one call each: each
        // untracked top-level entry (`.git` among them) except a build folder
        // or a nested repository (its own row), and every build or dependency
        // folder at any depth. Tracked source is the index's sum.
        let topBuilds = Set(
            plan.folders.map(\.0).filter { ($0 as NSString).deletingLastPathComponent == row.ref.path }
                .map { ($0 as NSString).lastPathComponent })
        let skip = Set(plan.nested).union(topBuilds)
        let tracked = index?.topLevel ?? []
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: row.ref.path)) ?? [])
        where !skip.contains(name) && !tracked.contains(name) {
            let path = row.ref.path + "/" + name
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            if st.st_mode & S_IFMT == S_IFDIR {
                add(path)
            } else {
                total += Int64(st.st_blocks) * 512
                sized = true
            }
        }
        var outputs: [BuildOutput] = []
        for (path, kind) in plan.folders {
            var output = BuildOutput(
                relativePath: String(path.dropFirst(row.ref.path.count + 1)), kind: kind, allocated: 0,
                freed: 0)
            if case .sampleFirst = BuildOutputTable.strategy(for: kind) {
                // A dependency folder is never walked by a background pass
                // (Gil: "no need to go into huge folders like node_modules").
                // Clones of a package store (pnpm, bun, uv) free about nothing;
                // real copies wait for "Measure freed", and the row reads
                // "at least".
                if Self.isFromPackageCache(path) {
                    output.fromPackageCache = true
                } else {
                    output.notSized = true
                }
            } else {
                let before = total
                add(path)
                output.allocated = total - before
            }
            outputs.append(output)
        }
        out.buildOutputs = outputs.sorted { $0.allocated > $1.allocated }
        if let estimate = out.sourceEstimate {
            total += estimate
            sized = true
        }
        out.size = sized ? total : nil
        out.method = sized ? method : nil
        out.touched = Self.signal(for: out)
        out.signalAtScan = out.touched
        return out
    }

    /// A root's "other" row: every entry of the root that no other row stands
    /// for, and the entries of it at or above ``floor``, lifted out as rows.
    ///
    /// A cache root is read whole with one call (the walk if it is refused).
    /// Its entries are then read one call each, in name order, until what is
    /// left unaccounted is under the floor, so no entry left unread can be
    /// floor-sized; "other" is the root less its other rows and the lifted
    /// entries. A worktree or checkout root is never read whole, since that
    /// would size every checkout in it again: each of its other entries is one
    /// call and "other" is their sum. An entry the call refuses (it reads
    /// zero on many small folders) counts as zero; nothing here walks.
    func measureRest(_ row: DiskItem, rows: [DiskItem], isCancelled: () -> Bool = { false }) -> (
        rest: DiskItem, lifted: [DiskItem]
    ) {
        let root = row.ref.path
        let now = Date()
        let lastLifted = Set((row.nested ?? []).map { root + "/" + $0 })
        let inside = rows.filter {
            $0.id != root && $0.ref.linkTarget == nil && !lastLifted.contains($0.id)
                && $0.ref.paths.contains { $0.hasPrefix(root + "/") }
        }
        let owned = Set(inside.flatMap(\.ref.paths).compactMap { roots.rowPath(for: $0)?.row })
            .union(roots.roots.map(\.path))
        let named = inside.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
        let whole = row.ref.kind == .caches ? size(root) : nil
        var accounted = named
        var other: Int64 = 0
        var lifted: [DiskItem] = []
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted() {
            if isCancelled() { break }
            if let whole, whole.bytes - accounted < floor { break }
            let path = root + "/" + name
            var st = stat()
            guard !owned.contains(path), lstat(path, &st) == 0 else { continue }
            let isDirectory = st.st_mode & S_IFMT == S_IFDIR
            let bytes = isDirectory ? probe(path) ?? 0 : Int64(st.st_blocks) * 512
            accounted += bytes
            guard isDirectory, bytes >= floor else {
                other += bytes
                continue
            }
            var big = DiskItem(ref: .init(path: path, kind: row.ref.kind, name: name), touched: .distantPast)
            big.size = bytes
            big.method = .dirStats
            big.stale = false
            big.scannedAt = now
            big.touched = Self.signal(for: big)
            big.signalAtScan = big.touched
            lifted.append(big)
        }
        var out = row
        out.stale = false
        out.changedAt = nil
        out.scannedAt = now
        out.size = whole.map { max(0, $0.bytes - named - lifted.reduce(0) { $0 + ($1.size ?? 0) }) } ?? other
        out.method = whole?.method ?? .dirStats
        out.nested = lifted.isEmpty ? nil : lifted.map(\.ref.name)
        out.touched = Self.signal(for: out)
        out.signalAtScan = out.touched
        return (out, lifted)
    }

    /// The build and dependency folders a checkout holds, found without
    /// walking it: each top-level folder the table names, and each table
    /// folder beside a manifest the index tracks, at any depth (a `.venv`
    /// beside `tools/x/pyproject.toml`); a few dozen `lstat`s, where checking
    /// every tracked folder took a quarter of a first population (2026-12-15).
    /// One inside another is not listed again. Untracked top-level folders
    /// holding a `.git` are reported as nested repositories, their own rows.
    static func buildFolders(checkout: String, index: GitIndexSummary?)
        -> (folders: [(String, BuildOutputKind)], nested: [String])
    {
        var folders: [(String, BuildOutputKind)] = []
        var nested: [String] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: checkout)) ?? []
        for name in names.sorted() where name != ".git" {
            let path = checkout + "/" + name
            guard isDirectory(path) else { continue }
            if let kind = buildKind(name: name, path: path) {
                folders.append((path, kind))
            } else if let index, !index.topLevel.contains(name),
                FileManager.default.fileExists(atPath: path + "/.git")
            {
                nested.append(name)
            }
        }
        for directory in (index?.manifestDirectories ?? []).sorted() where !directory.isEmpty {
            let parent = checkout + "/" + directory
            if folders.contains(where: { parent.hasPrefix($0.0 + "/") }) { continue }
            for row in BuildOutputTable.rows {
                let path = parent + "/" + row.name
                if isDirectory(path), let kind = buildKind(name: row.name, path: path) {
                    folders.append((path, kind))
                }
            }
        }
        return (folders, nested)
    }

    static func weakness(_ method: DiskDirStats.Method) -> Int {
        switch method {
        case .dirStats: return 0
        case .walk: return 1
        case .walkCapped: return 2
        }
    }

    static func isDirectory(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR
    }

    static func buildKind(name: String, path: String) -> BuildOutputKind? {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        return BuildOutputTable.kind(name: name, directoryFD: fd)
    }

    static func isFromPackageCache(_ path: String) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return BulkWalk.isFromPackageCache(fd: fd)
    }

    private func publish() {
        progress.stale = file.rows.filter(\.stale).count
        progress.unsized = DiskTab.counted(file.rows).filter { $0.size == nil }.count
        observer(file.rows, progress)
    }

    /// At most every ten seconds while sizing, always on close and at the end of a tick.
    private func save(force: Bool) {
        guard force || Date().timeIntervalSince(lastSave) > 10 else { return }
        // Nothing changed since the file was read or written: no encode, no write.
        let written = Self.asWritten(file)
        guard written != savedFile else { return }
        lastSave = Date()
        do {
            try cache.save(file)
            savedFile = written
        } catch {
            progress.lastError = "could not save \(cache.url.path): \(error)"
        }
    }
}

extension DiskScanner {
    /// The file as the cache keeps it: members are not written (``DiskItemRef``).
    static func asWritten(_ file: DiskSizesFile) -> DiskSizesFile {
        var out = file
        for index in out.rows.indices { out.rows[index].ref.members = [] }
        return out
    }
}

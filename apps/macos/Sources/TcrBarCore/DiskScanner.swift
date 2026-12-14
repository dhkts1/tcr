import Darwin
import Foundation

/// The cache file, `~/.cache/tcr/disk-sizes.json`, written for scripts that
/// want sizes without running `du` as much as for the tab. Shape (version 1):
///
///     { "version": 1,
///       "rows": [ { "ref": { "path", "kind", "name"?, "memberCount"?, "linkTarget"? },
///                   "touched", "size"?, "method"?: "walk" | "walkCapped" (absent: "dirStats"),
///                   "counter"?, "scannedAt"?, "signalAtScan"?, "sourceEstimate"?,
///                   "buildOutputs"?: [ { "relativePath", "kind", "allocated"?, "fromPackageCache"? } ],
///                   "nested"?, "stale"?, "changedAt"? } ] }
///
/// `size` is `du`'s figure for the row's folder (or the sum over a group's
/// members). Dates are whole seconds since 1970. An absent number is 0, an
/// absent flag false, `signalAtScan` absent means equal to `touched`, and
/// `name` absent means the path's last component.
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
    /// Rows waiting to be re-sized.
    public var stale = 0
    public var sizing = false
    public var lastError: String?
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
    public typealias Sizer = (String) -> (bytes: Int64, counter: UInt64?, method: DiskDirStats.Method)?

    public static let defaultSettle: TimeInterval = 10 * 60
    public static let defaultMaxAge: TimeInterval = 7 * 86_400

    private let roots: DiskRoots
    private let cache: DiskScanCache
    private let size: Sizer
    private let exactSizer: DirectorySizer
    private let settle: TimeInterval
    private let maxAge: TimeInterval
    private let openBudget: TimeInterval
    private let observer: Observer
    private let state = DispatchQueue(label: "tcr.disk.state", qos: .utility)
    private let workers = DispatchQueue(label: "tcr.disk.size", qos: .utility, attributes: .concurrent)
    private let lock = NSLock()
    private var generation = 0
    // Below: touched on `state` only.
    private var file = DiskSizesFile()
    private var loaded = false
    private var live: DiskLiveStream?
    private var claimed: Set<String> = []
    private var visible: Set<String> = []
    private var lastSave = Date.distantPast
    private var progress = DiskScanProgress()

    public init(
        roots: DiskRoots, cache: DiskScanCache, size: @escaping Sizer = { DiskDirStats.size(of: $0) },
        exactSizer: DirectorySizer = BulkAttributeSizer(entryLimit: .max, sampleDependencies: false),
        settle: TimeInterval = DiskScanner.defaultSettle, maxAge: TimeInterval = DiskScanner.defaultMaxAge,
        openBudget: TimeInterval = 120, observer: @escaping Observer
    ) {
        self.roots = roots
        self.cache = cache
        self.size = size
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
            publish()
            refresh()
            live = DiskLiveStream(roots: roots.roots.map(\.path)) { [weak self] batch in
                self?.state.async { self?.apply(batch) }
            }
            let deadline = Date().addingTimeInterval(openBudget)
            for _ in 0..<2 { workers.async { [self] in work(token, deadline: deadline) } }
        }
    }

    public func close() {
        _ = bump()
        state.async { [self] in
            live?.stop()
            live = nil
            save(force: true)
        }
    }

    /// One pass with the tab hidden: re-check signals, size stale rows two at
    /// a time until `budget` runs out, save. Blocks the caller; run it at
    /// background QoS.
    @discardableResult
    public func tick(budget: TimeInterval) -> DiskScanProgress {
        let token = bump()
        state.sync {
            loadIfNeeded()
            refresh()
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

    /// Applies changes as if the live stream had delivered them (tests).
    func ingest(_ changes: DiskChanges) {
        state.sync {
            loadIfNeeded()
            apply(changes)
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
        if let stored = cache.load() { file = stored }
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
                let name = (parent.ref.name as NSString).appendingPathComponent(relative)
                listed.append(
                    DiskItem(ref: .init(path: path, kind: parent.ref.kind, name: name), touched: .distantPast)
                )
            }
        }
        let now = Date()
        file.rows = listed.map { fresh in
            var row = known.removeValue(forKey: fresh.id) ?? fresh
            row.ref = fresh.ref
            row.touched = Self.signal(for: row)
            if row.ref.linkTarget != nil {
                row.stale = false
            } else if row.size == nil || row.touched > (row.signalAtScan ?? .distantPast)
                || now.timeIntervalSince(row.scannedAt ?? .distantPast) > maxAge
            {
                row.stale = true
            }
            return row
        }
        publish()
    }

    /// A live batch: the rows it names are stale and changed now.
    private func apply(_ changes: DiskChanges) {
        let now = Date()
        for index in file.rows.indices {
            let paths = file.rows[index].ref.paths
            let root = roots.rowPath(for: file.rows[index].ref.path)?.root.path
            let named =
                root.map { changes.rescanRoots.contains($0) } == true
                || changes.paths.contains { changed in
                    paths.contains { changed == $0 || changed.hasPrefix($0 + "/") }
                }
            guard named, file.rows[index].ref.linkTarget == nil else { continue }
            file.rows[index].stale = true
            file.rows[index].changedAt = now
        }
        publish()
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

    /// Visible rows first, then payoff (caches and leftovers, target roots,
    /// worktrees, checkouts); a row a live event named within ``settle`` waits.
    private func claimNext(now: Date = Date()) -> DiskItem? {
        let candidates = file.rows.filter { row in
            row.stale && !claimed.contains(row.id)
                && !(row.size != nil && row.changedAt.map { now.timeIntervalSince($0) < settle } == true)
        }
        func rank(_ row: DiskItem) -> Int {
            let base: Int
            switch row.ref.kind {
            case .caches: base = 0
            case .targets: base = 1
            case .worktrees: base = 2
            case .checkouts: base = 3
            }
            return visible.contains(row.id) ? base : 10 + base
        }
        guard let next = candidates.min(by: { rank($0) < rank($1) }) else { return nil }
        claimed.insert(next.id)
        return next
    }

    private func work(_ token: Int, deadline: Date) {
        while isCurrent(token), Date() < deadline {
            guard let row = state.sync(execute: { claimNext() }) else { break }
            let sized = measure(row)
            state.sync {
                claimed.remove(row.id)
                if let index = file.rows.firstIndex(where: { $0.id == row.id }) { file.rows[index] = sized }
                // Nested repositories are rows from now, sized in this same pass.
                for relative in sized.nested ?? [] {
                    let path = sized.ref.path + "/" + relative
                    guard !file.rows.contains(where: { $0.id == path }) else { continue }
                    let name = (sized.ref.name as NSString).appendingPathComponent(relative)
                    file.rows.append(
                        DiskItem(
                            ref: .init(path: path, kind: sized.ref.kind, name: name), touched: .distantPast))
                }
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
    /// each, a dependency folder sampled for clones of a package cache), its
    /// source estimate from the index, and the repositories at its top level.
    func measure(_ row: DiskItem) -> DiskItem {
        var out = row
        out.stale = false
        out.changedAt = nil
        out.scannedAt = Date()
        var total: Int64 = 0
        var method = DiskDirStats.Method.dirStats
        var sized = false
        var sizes: [String: Int64] = [:]
        func add(_ path: String) {
            guard let reading = size(path) else { return }
            sized = true
            total += reading.bytes
            sizes[path] = reading.bytes
            out.counter = reading.counter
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
        // One call per top-level folder, so a top-level build folder is sized
        // once, not again inside the row; a nested repository is its own row and
        // left out; loose top-level files from one `lstat` each.
        let skip = Set(plan.nested)
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: row.ref.path)) ?? [])
        where !skip.contains(name) {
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
        out.size = sized ? total : nil
        out.method = sized ? method : nil
        out.buildOutputs = plan.folders.compactMap { path, kind in
            var output = BuildOutput(
                relativePath: String(path.dropFirst(row.ref.path.count + 1)), kind: kind,
                allocated: sizes[path] ?? size(path)?.bytes ?? 0, freed: 0)
            if case .sampleFirst = BuildOutputTable.strategy(for: kind), Self.isFromPackageCache(path) {
                output.fromPackageCache = true
            }
            return output
        }.sorted { $0.allocated > $1.allocated }
        out.touched = Self.signal(for: out)
        out.signalAtScan = out.touched
        return out
    }

    /// The build folders a checkout holds, found without walking it: each
    /// top-level folder the table names, and each table folder beside a
    /// manifest the index lists. Untracked top-level folders holding a `.git`
    /// are reported as nested repositories, their own rows.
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
            for row in BuildOutputTable.rows {
                let path = checkout + "/" + directory + "/" + row.name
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
        observer(file.rows, progress)
    }

    /// At most every ten seconds while sizing, always on close and at the end of a tick.
    private func save(force: Bool) {
        guard force || Date().timeIntervalSince(lastSave) > 10 else { return }
        lastSave = Date()
        do {
            try cache.save(file)
        } catch {
            progress.lastError = "could not save \(cache.url.path): \(error)"
        }
    }
}

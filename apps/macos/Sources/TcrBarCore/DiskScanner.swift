import Darwin
import Foundation

/// One walked directory of a row: a build-output folder, an untracked
/// top-level entry, a cache entry, a launch copy, a repository's packs.
public struct DiskPart: Codable, Equatable, Sendable {
    /// Absolute, canonical.
    public var path: String
    /// `nil` walks it as source (build folders found inside become buckets);
    /// otherwise every byte is that kind of build output.
    public var build: BuildOutputKind?
    /// Only the folder's own files: a repository's `.git` and its `objects/pack`.
    public var git: Bool?
    public var usage: DiskUsage?
    public var dirty = true
    /// When FSEvents last named something inside. A build-output part that
    /// changed within ``DiskScanner/defaultSettle`` is in use and not re-walked yet.
    public var changedAt: Date?
    /// The newest lockfile beside a sampled dependency folder when it was
    /// measured: that, not events inside, is what makes it stale.
    public var lockModified: Date?
    /// Walk the row's members as one set: a group of look-alike leftovers,
    /// whose shared blocks only the whole group frees.
    public var members: Bool?

    public init(path: String, build: BuildOutputKind?, git: Bool? = nil) {
        self.path = path
        self.build = build
        self.git = git
    }

    public var role: DiskPartRole { git == true ? .git : build.map { .build($0) } ?? .source }
}

/// One row as the cache keeps it.
public struct DiskRowRecord: Codable, Equatable, Sendable {
    public var item: DiskItem
    public var parts: [DiskPart] = []
    /// Something changed at the row's top level or in its index: list its top
    /// level and re-read its index before the next walk.
    public var needsPlan = true
    /// Repositories at the row's top level, relative: each is its own row.
    public var nested: [String]?
}

/// The cache file, `~/.cache/tcr/disk.json`, readable by scripts that want
/// sizes without running `du`. Shape (version 1):
///
///     { "version": 1, "mark": { "eventID": UInt64, "volumeUUID": String },
///       "rows": [ { "item": { "ref": { "path", "kind", "name", "members"?, "linkTarget"? },
///                             "touchedHint", "usage"?: DiskUsage, "sourceEstimate"?, "pendingParts" },
///                   "parts": [ { "path", "build"?, "git"?, "usage"?, "dirty", ... } ],
///                   "needsPlan": Bool } ] }
///
/// `DiskUsage` omits zero and empty fields. Dates are seconds since 2001
/// (Foundation's default). A row's size is `usage.allocated` (walked parts)
/// plus `sourceEstimate` (tracked files, from the git index, never walked).
public struct DiskScanSnapshot: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public var version = DiskScanSnapshot.currentVersion
    public var mark: DiskEventMark?
    public var rows: [DiskRowRecord] = []
}

public struct DiskScanCache: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public static func standard(home: String) -> DiskScanCache {
        DiskScanCache(url: URL(fileURLWithPath: home + "/.cache/tcr/disk.json"))
    }

    /// `nil` when there is no cache or it is another version: a full rescan.
    public func load() -> DiskScanSnapshot? {
        guard let data = try? Data(contentsOf: url),
            let snapshot = try? JSONDecoder().decode(DiskScanSnapshot.self, from: data),
            snapshot.version == DiskScanSnapshot.currentVersion
        else { return nil }
        return snapshot
    }

    public func save(_ snapshot: DiskScanSnapshot) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }
}

public struct DiskScanProgress: Equatable, Sendable {
    public var pendingParts = 0
    /// Some row has never had a part measured: the first population is running.
    public var populating = false
    public var lastError: String?
}

/// Keeps the Disk tab's rows current without walking anything twice.
///
/// Nothing runs while the tab is hidden. ``open()`` draws from the cache at
/// once, replays FSEvents history since the stored mark, holds a live stream
/// only while the tab is visible, and walks the dirty parts one at a time on
/// one utility-QoS queue. ``close()`` stops the stream, cancels the walk and
/// saves. ``tick(budget:)`` is the same pass, bounded, for the hourly activity.
///
/// What is walked, and when, is ``BuildOutputTable``'s strategy per class of
/// folder: tracked source never (the git index's estimate), build output once
/// and after settled changes, dependency folders only when a sample shows real
/// copies, a repository's `.git` at its packs and top level. A nested
/// repository is its own row. Each walk stops at an entry limit and reports
/// "at least"; ``measureExactly(_:)`` is the full walk of one row, on demand.
public final class DiskScanner: @unchecked Sendable {
    public typealias Observer = (_ items: [DiskItem], _ progress: DiskScanProgress) -> Void

    /// How long a changed build-output part must stay quiet before it is
    /// re-walked: an active build is in use anyway, and re-walking it on every
    /// write is the cost this tab must not have.
    public static let defaultSettle: TimeInterval = 10 * 60
    private let settle: TimeInterval

    private let roots: DiskRoots
    private let sizer: DirectorySizer
    private let exactSizer: DirectorySizer
    private let cache: DiskScanCache
    private let observer: Observer
    private let queue = DispatchQueue(label: "tcr.disk.scan", qos: .utility)
    private let lock = NSLock()
    private var generation = 0
    // Below: touched on `queue` only.
    private var snapshot = DiskScanSnapshot()
    private var loaded = false
    private var live: DiskLiveStream?
    private var lastSave = Date.distantPast
    private var progress = DiskScanProgress()

    public init(
        roots: DiskRoots, sizer: DirectorySizer = BulkAttributeSizer(),
        exactSizer: DirectorySizer = BulkAttributeSizer(entryLimit: .max, sampleDependencies: false),
        cache: DiskScanCache, settle: TimeInterval = DiskScanner.defaultSettle, observer: @escaping Observer
    ) {
        self.settle = settle
        self.roots = roots
        self.sizer = sizer
        self.exactSizer = exactSizer
        self.cache = cache
        self.observer = observer
    }

    // MARK: Lifetime

    public func open() {
        let current = bump()
        queue.async { [self] in
            loadIfNeeded()
            publish()
            catchUp()
            if isCurrent(current), let mark = snapshot.mark {
                live = DiskLiveStream(roots: roots.roots.map(\.path), since: mark) { [weak self] batch in
                    self?.queue.async { self?.apply(batch, updateMark: false) }
                }
            }
            step(current)
        }
    }

    public func close() {
        _ = bump()
        queue.async { [self] in
            if let mark = live?.stop() { snapshot.mark = mark }
            live = nil
            save(force: true)
        }
    }

    /// One pass with the tab hidden: replay, walk until `budget` runs out
    /// (always at least one part, so a spent budget still makes progress),
    /// save. Blocks the caller; run it at background QoS.
    @discardableResult
    public func tick(budget: TimeInterval) -> DiskScanProgress {
        let current = bump()
        return queue.sync {
            loadIfNeeded()
            catchUp()
            let deadline = Date().addingTimeInterval(budget)
            var first = true
            while isCurrent(current), first || Date() < deadline,
                walkOnePart(current, deadline: first ? nil : deadline)
            {
                first = false
            }
            save(force: true)
            return progress
        }
    }

    public func items() -> [DiskItem] {
        queue.sync {
            loadIfNeeded()
            return snapshot.rows.map(\.item)
        }
    }

    /// Every byte of one row, tracked source and dependency folders included,
    /// no entry limit: what a confirm sheet's "Frees X" and an automatic
    /// removal use. Runs on the caller's thread and is never cached.
    public func measureExactly(_ ref: DiskItemRef, isCancelled: () -> Bool = { false }) throws -> DiskUsage {
        let role: DiskPartRole = ref.kind == .caches || ref.kind == .targets ? .build(.whole) : .source
        let parts = try ref.paths.map { path in
            (
                prefix: "",
                usage: try exactSizer.measure(
                    path: path, role: role, shallow: false, isCancelled: isCancelled)
            )
        }
        return DiskUsage.combined(parts)
    }

    /// Applies changes as if FSEvents had delivered them (tests).
    func ingest(_ changes: DiskChanges) {
        queue.sync {
            loadIfNeeded()
            apply(changes, updateMark: false)
        }
    }

    /// A new generation: every walk started under an older one stops.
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

    // MARK: Cache and history

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let stored = cache.load() {
            snapshot = stored
            for index in snapshot.rows.indices where !snapshot.rows[index].parts.isEmpty { recombine(index) }
        }
    }

    private func catchUp() {
        let changes = DiskEvents.replay(roots: roots.roots.map(\.path), since: snapshot.mark)
        relist()
        apply(changes, updateMark: true)
        // Planning can find nested repositories; they are rows from this pass on.
        let count = snapshot.rows.count
        relist()
        if snapshot.rows.count != count {
            for index in snapshot.rows.indices where snapshot.rows[index].needsPlan { plan(index) }
            publish()
        }
    }

    /// The roots' rows plus the repositories walks found nested inside them.
    private func relist() {
        var known = Dictionary(uniqueKeysWithValues: snapshot.rows.map { ($0.item.id, $0) })
        var listed = roots.list()
        let nested = snapshot.rows.flatMap { record in
            ((record.nested ?? []) + (record.item.usage?.nestedRepos ?? [])).map { (record.item.ref, $0) }
        }
        for (parent, relative) in nested
        where !listed.contains(where: { $0.id == parent.path + "/" + relative }) {
            let path = parent.path + "/" + relative
            guard Self.isDirectory(path) else { continue }
            let name = (parent.name as NSString).appendingPathComponent(relative)
            let kind: DiskRootKind = parent.kind == .worktrees ? .worktrees : .checkouts
            listed.append(
                DiskItem(ref: .init(path: path, kind: kind, name: name), touchedHint: DiskRoots.touched(path))
            )
        }
        snapshot.rows = listed.map { item in
            guard var record = known.removeValue(forKey: item.id) else { return DiskRowRecord(item: item) }
            if record.item.ref != item.ref { record.needsPlan = true }
            record.item.ref = item.ref
            record.item.touchedHint = item.touchedHint
            return record
        }
    }

    /// Marks what `changes` touched. A change inside a dependency folder only
    /// re-plans the row (its lockfile decides); inside any other part it makes
    /// that part dirty; anywhere else in the row it re-plans the row.
    private func apply(_ changes: DiskChanges, updateMark: Bool) {
        if updateMark, let mark = changes.mark { snapshot.mark = mark }
        let now = Date()
        for index in snapshot.rows.indices {
            let paths = snapshot.rows[index].item.ref.paths
            let rowRoot = paths.first.flatMap { roots.rowPath(for: $0)?.root.path }
            if let rowRoot, changes.rescanRoots.contains(rowRoot) {
                snapshot.rows[index].needsPlan = true
                for part in snapshot.rows[index].parts.indices {
                    snapshot.rows[index].parts[part].dirty = true
                }
                continue
            }
            for changed in changes.paths
            where paths.contains(where: { changed == $0 || changed.hasPrefix($0 + "/") }) {
                let parts = snapshot.rows[index].parts
                // A group's one part holds a change under any of its members.
                let holder =
                    parts.count == 1 && parts[0].members == true
                    ? 0
                    : parts.indices.filter { parts[$0].holds(changed) }
                        .max { parts[$0].path.count < parts[$1].path.count }
                if let holder, !Self.isSampled(parts[holder]) {
                    snapshot.rows[index].parts[holder].dirty = true
                    snapshot.rows[index].parts[holder].changedAt = now
                    // A changed `.git` may be a new index: re-read the source estimate.
                    if parts[holder].git == true { snapshot.rows[index].needsPlan = true }
                } else {
                    snapshot.rows[index].needsPlan = true
                }
            }
        }
        for index in snapshot.rows.indices where snapshot.rows[index].needsPlan { plan(index) }
        publish()
    }

    // MARK: Planning

    private func plan(_ index: Int) {
        var record = snapshot.rows[index]
        record.needsPlan = false
        let ref = record.item.ref
        var planned: [DiskPart] = []
        switch ref.kind {
        case .caches, .targets:
            var part = DiskPart(path: ref.path, build: .whole)
            // A heap of launch copies is its folder; look-alikes at the root are a set.
            if !ref.members.isEmpty, ref.members.first != nil,
                !ref.members.allSatisfy({ $0.hasPrefix(ref.path + "/") })
            {
                part.members = true
            }
            planned = [part]
        case .worktrees, .checkouts:
            guard ref.linkTarget == nil else { break }
            let index = try? GitIndexReader.read(checkout: ref.path)
            record.item.sourceEstimate = index?.trackedBytes
            (planned, record.nested) = Self.walkPlan(checkout: ref.path, index: index)
        }
        let old = Dictionary(record.parts.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        record.parts = planned.map { fresh in
            guard var part = old[fresh.path] else { return fresh }
            part.build = fresh.build
            part.git = fresh.git
            if Self.isSampled(part), Self.lockModified(beside: part.path) != part.lockModified {
                part.dirty = true
            }
            return part
        }
        snapshot.rows[index] = record
        recombine(index)
    }

    /// What a checkout's walk covers: each top-level entry the index does not
    /// list (a nested repository excepted: it is its own row), each build
    /// folder beside a manifest the index lists, and `.git` at its top level
    /// and its packs. Without an index, only the build-output table's folders.
    static func walkPlan(checkout: String, index: GitIndexSummary?) -> (parts: [DiskPart], nested: [String]) {
        var out: [DiskPart] = []
        var nested: [String] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: checkout)) ?? []
        var untracked: Set<String> = []
        for name in names.sorted() where name != ".git" {
            let path = checkout + "/" + name
            guard isDirectory(path) else { continue }
            let kind = buildKind(name: name, path: path)
            if let index {
                guard !index.topLevel.contains(name) || kind != nil else { continue }
                if kind == nil, FileManager.default.fileExists(atPath: path + "/.git") {
                    nested.append(name)
                    continue
                }
                untracked.insert(name)
                out.append(DiskPart(path: path, build: kind))
            } else if let kind {
                out.append(DiskPart(path: path, build: kind))
            }
        }
        for directory in (index?.manifestDirectories ?? []).sorted() {
            for row in BuildOutputTable.rows {
                let relative = directory.isEmpty ? row.name : directory + "/" + row.name
                guard !untracked.contains(String(relative.split(separator: "/").first ?? "")) else {
                    continue
                }
                let path = checkout + "/" + relative
                if isDirectory(path), let kind = buildKind(name: row.name, path: path) {
                    out.append(DiskPart(path: path, build: kind))
                }
            }
        }
        if isDirectory(checkout + "/.git") {
            out.append(DiskPart(path: checkout + "/.git", build: nil, git: true))
            if isDirectory(checkout + "/.git/objects/pack") {
                out.append(DiskPart(path: checkout + "/.git/objects/pack", build: nil, git: true))
            }
        }
        return (out, nested)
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

    static func isSampled(_ part: DiskPart) -> Bool {
        guard let kind = part.build, case .sampleFirst = BuildOutputTable.strategy(for: kind) else {
            return false
        }
        return true
    }

    /// The newest of the class's lockfiles in the folder holding `path`.
    static func lockModified(beside path: String) -> Date? {
        let parent = (path as NSString).deletingLastPathComponent
        let kind = buildKind(name: (path as NSString).lastPathComponent, path: path)
        guard let kind, case .sampleFirst(let lockfiles) = BuildOutputTable.strategy(for: kind) else {
            return nil
        }
        return lockfiles.compactMap { name -> Date? in
            var st = stat()
            guard stat(parent + "/" + name, &st) == 0 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        }.max()
    }

    /// The row's usage from its parts as one set, its build-output list
    /// relative to the row.
    private func recombine(_ index: Int) {
        let record = snapshot.rows[index]
        let rowPath = record.item.ref.path
        let whole = record.item.ref.kind == .caches || record.item.ref.kind == .targets
        func relative(_ path: String) -> String {
            if whole || path == rowPath { return "." }
            return path.hasPrefix(rowPath + "/") ? String(path.dropFirst(rowPath.count + 1)) : path
        }
        var measured: [(prefix: String, usage: DiskUsage)] = []
        var outputs: [BuildOutput] = []
        for part in record.parts {
            guard let usage = part.usage else { continue }
            let base = relative(part.path)
            measured.append((prefix: "", usage: usage))
            outputs += usage.buildOutputs.map { output in
                var output = output
                output.relativePath =
                    output.relativePath == "."
                    ? base : base == "." ? output.relativePath : base + "/" + output.relativePath
                return output
            }
        }
        var usage = measured.isEmpty ? nil : DiskUsage.combined(measured)
        usage?.buildOutputs = outputs.sorted { $0.allocated > $1.allocated }
        usage?.nestedRepos = record.parts.flatMap { part in
            (part.usage?.nestedRepos ?? []).map {
                relative(part.path) == "." ? $0 : relative(part.path) + "/" + $0
            }
        }
        snapshot.rows[index].item.usage = usage
        snapshot.rows[index].item.pendingParts = record.parts.filter(\.dirty).count
    }

    // MARK: Walking

    /// Payoff first: caches and leftovers, target roots, build output in
    /// worktrees, then in checkouts; untracked source and `.git` last.
    static func priority(kind: DiskRootKind, part: DiskPart) -> Int {
        let base: Int
        switch kind {
        case .caches: base = 0
        case .targets: base = 1
        case .worktrees: base = 2
        case .checkouts: base = 3
        }
        return part.build == nil ? 10 + base : base
    }

    /// The next dirty part, skipping a measured one that changed within
    /// ``defaultSettle``: it is being written to and will be read when it settles.
    private func nextDirty(now: Date = Date()) -> (row: Int, part: Int)? {
        var best: (row: Int, part: Int, rank: Int)?
        for (row, record) in snapshot.rows.enumerated() {
            for (part, candidate) in record.parts.enumerated() where candidate.dirty {
                if candidate.usage != nil, let changed = candidate.changedAt,
                    now.timeIntervalSince(changed) < settle
                {
                    continue
                }
                let rank = Self.priority(kind: record.item.ref.kind, part: candidate)
                if best.map({ rank < $0.rank }) ?? true { best = (row, part, rank) }
            }
        }
        return best.map { ($0.row, $0.part) }
    }

    /// One part per queue step, so event batches interleave with the walk and
    /// a close lands between parts.
    private func step(_ token: Int) {
        guard isCurrent(token), walkOnePart(token) else {
            save(force: true)
            return
        }
        queue.async { [self] in step(token) }
    }

    /// `false` when nothing is left to walk now, or the walk was cancelled.
    /// A part cut off by `deadline` is left dirty and walked from the start by
    /// a later pass; the entry limit keeps every part short enough to finish
    /// as the first of one.
    private func walkOnePart(_ token: Int, deadline: Date? = nil) -> Bool {
        guard let (row, part) = nextDirty() else {
            publish()
            return false
        }
        let target = snapshot.rows[row].parts[part]
        do {
            let cancelled: () -> Bool = { [weak self] in
                (self.map { !$0.isCurrent(token) } ?? true) || deadline.map { Date() >= $0 } == true
            }
            let paths = target.members == true ? snapshot.rows[row].item.ref.paths : [target.path]
            let usage = DiskUsage.combined(
                try paths.map { path in
                    (
                        prefix: "",
                        usage: try sizer.measure(
                            path: path, role: target.role, shallow: target.git == true, isCancelled: cancelled
                        )
                    )
                })
            snapshot.rows[row].parts[part].usage = usage
            snapshot.rows[row].parts[part].dirty = false
            if Self.isSampled(target) {
                snapshot.rows[row].parts[part].lockModified = Self.lockModified(beside: target.path)
            }
        } catch let error as DirectorySizerError where error.errno == ECANCELED {
            return false
        } catch let error as DirectorySizerError where error.errno == ENOENT || error.errno == ENOTDIR {
            snapshot.rows[row].parts.remove(at: part)
        } catch {
            snapshot.rows[row].parts[part].dirty = false
            progress.lastError = String(describing: error)
        }
        recombine(row)
        publish()
        save(force: false)
        return true
    }

    private func publish() {
        progress.pendingParts = snapshot.rows.reduce(0) { $0 + $1.item.pendingParts }
        progress.populating = snapshot.rows.contains { record in
            !record.parts.isEmpty && record.parts.allSatisfy { $0.usage == nil }
        }
        observer(snapshot.rows.map(\.item), progress)
    }

    /// At most every ten seconds while walking, and always on close and at
    /// the end of a pass. The mark is saved with the dirty flags it implies,
    /// so a crash between saves replays the gap rather than losing it.
    private func save(force: Bool) {
        guard force || Date().timeIntervalSince(lastSave) > 10 else { return }
        lastSave = Date()
        do {
            try cache.save(snapshot)
        } catch {
            progress.lastError = "could not save \(cache.url.path): \(error)"
        }
    }
}

extension DiskRowRecord {
    enum CodingKeys: String, CodingKey { case item, parts, needsPlan, nested }

    /// Part paths are written relative to the row, and the row's combined
    /// usage is left out when its parts can rebuild it (``DiskScanner`` does
    /// on load): the two together were most of the cache's bytes.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        item = try c.decode(DiskItem.self, forKey: .item)
        let base = item.ref.path
        parts = try (c.decodeIfPresent([DiskPart].self, forKey: .parts) ?? []).map { part in
            var part = part
            part.path =
                part.path == "." ? base : part.path.hasPrefix("/") ? part.path : base + "/" + part.path
            return part
        }
        needsPlan = try c.decodeIfPresent(Bool.self, forKey: .needsPlan) ?? false
        nested = try c.decodeIfPresent([String].self, forKey: .nested)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        var stored = item
        if !parts.isEmpty { stored.usage = nil }
        try c.encode(stored, forKey: .item)
        let base = item.ref.path
        let relative = parts.map { part -> DiskPart in
            var part = part
            if part.path == base {
                part.path = "."
            } else if part.path.hasPrefix(base + "/") {
                part.path = String(part.path.dropFirst(base.count + 1))
            }
            return part
        }
        if !relative.isEmpty { try c.encode(relative, forKey: .parts) }
        if needsPlan { try c.encode(true, forKey: .needsPlan) }
        if let nested, !nested.isEmpty { try c.encode(nested, forKey: .nested) }
    }
}

extension DiskPart {
    /// Whether a changed directory belongs to this part. A `.git` part is
    /// its own folder only, not what is below it.
    func holds(_ changed: String) -> Bool {
        git == true ? changed == path : changed == path || changed.hasPrefix(path + "/")
    }
}

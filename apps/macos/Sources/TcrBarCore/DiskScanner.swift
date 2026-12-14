import Darwin
import Foundation

/// One walked directory of a row: a build-output folder, an untracked
/// top-level entry, a cache entry, a launch copy.
public struct DiskPart: Codable, Equatable, Sendable {
    /// Absolute, canonical.
    public var path: String
    /// `nil` walks it as source (build folders found inside become buckets);
    /// otherwise every byte is that kind of build output.
    public var build: BuildOutputKind?
    public var usage: DiskUsage?
    /// FSEvents named something inside since `usage` was taken, or it never was.
    public var dirty = true

    public var role: DiskPartRole { build.map { .build($0) } ?? .source }
}

/// One row as the cache keeps it.
public struct DiskRowRecord: Codable, Equatable, Sendable {
    public var item: DiskItem
    public var index: GitIndexSummary?
    public var parts: [DiskPart] = []
    /// Something changed at the row's top level, or its index may have: list
    /// its top level and re-read its index (one `stat` when unchanged).
    public var needsPlan = true
}

/// The cache file, `~/.cache/tcr/disk.json`, readable by scripts that want
/// sizes without running `du`. Shape (version 1):
///
///     { "version": 1, "mark": { "eventID": UInt64, "volumeUUID": String },
///       "rows": [ { "item": { "ref": { "path", "kind", "name", "members", "linkTarget" },
///                             "touchedHint", "usage": DiskUsage, "sourceEstimate", "pendingParts" },
///                   "index": GitIndexSummary, "parts": [DiskPart], "needsPlan": Bool } ] }
///
/// Dates are seconds since 2001 (Foundation's default). `usage.allocated` is
/// `du`'s figure for the walked parts; tracked source is `sourceEstimate`.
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

    /// `nil` when there is no cache or it is from another version: a full rescan.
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
/// once, replays FSEvents history since the stored mark to learn what
/// changed, holds a live stream while the tab is visible, and walks only the
/// dirty parts, one at a time, on one utility-QoS queue. ``close()`` stops
/// the stream, cancels the walk between parts (or within one, at the next 64
/// directories) and saves. ``tick(budget:)`` is the same pass for the hourly
/// background activity, bounded in time.
///
/// Tracked source is never walked (``GitIndexSummary``). What is walked, the
/// first time and after each change only: untracked top-level entries, build
/// folders beside the index's manifests, and cache entries. Exact numbers for
/// one row come from ``measureExactly(_:)``, on demand.
public final class DiskScanner: @unchecked Sendable {
    public typealias Observer = (_ items: [DiskItem], _ progress: DiskScanProgress) -> Void

    private let roots: DiskRoots
    private let sizer: DirectorySizer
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
        roots: DiskRoots, sizer: DirectorySizer = BulkAttributeSizer(), cache: DiskScanCache,
        observer: @escaping Observer
    ) {
        self.roots = roots
        self.sizer = sizer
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
            step(current, deadline: nil)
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

    /// One bounded pass with the tab hidden: replay, walk until `budget`
    /// runs out, save. Blocks the caller; run it at background QoS.
    @discardableResult
    public func tick(budget: TimeInterval) -> DiskScanProgress {
        let current = bump()
        return queue.sync {
            loadIfNeeded()
            catchUp()
            let deadline = Date().addingTimeInterval(budget)
            while isCurrent(current), Date() < deadline, walkOnePart(current) {}
            save(force: true)
            return progress
        }
    }

    /// The rows as the cache has them now.
    public func items() -> [DiskItem] {
        queue.sync {
            loadIfNeeded()
            return snapshot.rows.map(\.item)
        }
    }

    /// Every byte of one row, tracked source included: the figure a confirm
    /// sheet's "Frees X" and an automatic removal use. Runs on the caller's
    /// thread; never cached, because it is wanted fresh.
    public func measureExactly(_ ref: DiskItemRef, isCancelled: () -> Bool = { false }) throws -> DiskUsage {
        let role: DiskPartRole = ref.kind == .caches || ref.kind == .targets ? .build(.whole) : .source
        let parts = try ref.paths.map { path in
            (
                prefix: "",
                usage: try sizer.measure(path: path, role: role, shallow: false, isCancelled: isCancelled)
            )
        }
        return DiskUsage.combined(parts)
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
        if let stored = cache.load() { snapshot = stored }
    }

    /// History since the mark, a fresh listing of the roots, and a re-plan of
    /// every row something happened to.
    private func catchUp() {
        let changes = DiskEvents.replay(roots: roots.roots.map(\.path), since: snapshot.mark)
        relist()
        apply(changes, updateMark: true)
    }

    private func relist() {
        var known = Dictionary(uniqueKeysWithValues: snapshot.rows.map { ($0.item.id, $0) })
        var rows: [DiskRowRecord] = []
        for item in roots.list() {
            if var record = known.removeValue(forKey: item.id) {
                if record.item.ref != item.ref { record.needsPlan = true }
                record.item.ref = item.ref
                record.item.touchedHint = item.touchedHint
                rows.append(record)
            } else {
                rows.append(DiskRowRecord(item: item))
            }
        }
        snapshot.rows = rows
    }

    /// Marks what `changes` touched: a part whose folder holds a changed path
    /// is dirty; any other change in a row re-plans the row.
    private func apply(_ changes: DiskChanges, updateMark: Bool) {
        if updateMark, let mark = changes.mark { snapshot.mark = mark }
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
                if let part = snapshot.rows[index].parts.firstIndex(where: {
                    changed == $0.path || changed.hasPrefix($0.path + "/")
                }) {
                    snapshot.rows[index].parts[part].dirty = true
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
        var planned: [(String, BuildOutputKind?)] = []
        switch ref.kind {
        case .caches, .targets:
            planned = ref.paths.map { ($0, .whole) }
        case .worktrees, .checkouts:
            guard ref.linkTarget == nil else { break }
            record.index = try? GitIndexReader.read(checkout: ref.path, previous: record.index)
            record.item.sourceEstimate = record.index?.trackedBytes
            planned = Self.walkPlan(checkout: ref.path, index: record.index)
        }
        let old = Dictionary(uniqueKeysWithValues: record.parts.map { ($0.path, $0) })
        record.parts = planned.map { path, build in
            old[path].map {
                var part = $0
                part.build = build
                return part
            } ?? DiskPart(path: path, build: build)
        }
        snapshot.rows[index] = record
        recombine(index)
    }

    /// What a checkout's walk covers: every top-level entry the index does not
    /// list (`.git` aside), and each build folder beside a manifest the index
    /// lists, unless an untracked entry already covers it. Without an index,
    /// only top-level folders the build-output table names.
    static func walkPlan(checkout: String, index: GitIndexSummary?) -> [(String, BuildOutputKind?)] {
        var out: [(String, BuildOutputKind?)] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: checkout)) ?? []
        var untracked: Set<String> = []
        for name in names.sorted() where name != ".git" {
            let path = checkout + "/" + name
            guard isDirectory(path) else { continue }
            let kind = buildKind(name: name, path: path)
            if let index {
                guard !index.topLevel.contains(name) || kind != nil else { continue }
                untracked.insert(name)
                out.append((path, kind))
            } else if let kind {
                out.append((path, kind))
            }
        }
        for directory in (index?.manifestDirectories ?? []).sorted() {
            for name in ["target", ".build", "node_modules", ".next"] {
                let relative = directory.isEmpty ? name : directory + "/" + name
                let top = String(relative.split(separator: "/").first ?? "")
                guard !untracked.contains(top) else { continue }
                let path = checkout + "/" + relative
                if isDirectory(path), let kind = buildKind(name: name, path: path) {
                    out.append((path, kind))
                }
            }
        }
        return out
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

    private func recombine(_ index: Int) {
        let parts = snapshot.rows[index].parts
        let measured = parts.compactMap { part in part.usage.map { (prefix: "", usage: $0) } }
        snapshot.rows[index].item.usage = measured.isEmpty ? nil : DiskUsage.combined(measured)
        snapshot.rows[index].item.pendingParts = parts.filter(\.dirty).count
    }

    // MARK: Walking

    /// Payoff first: caches and leftovers, target roots, build output in
    /// worktrees, build output in checkouts; untracked source last.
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

    private func nextDirty() -> (row: Int, part: Int)? {
        var best: (row: Int, part: Int, rank: Int)?
        for (row, record) in snapshot.rows.enumerated() {
            for (part, candidate) in record.parts.enumerated() where candidate.dirty {
                let rank = Self.priority(kind: record.item.ref.kind, part: candidate)
                if best == nil || rank < best!.rank { best = (row, part, rank) }
            }
        }
        return best.map { ($0.row, $0.part) }
    }

    /// Walks the next dirty part, then queues the step after it, so event
    /// batches interleave with the walk and a close lands between parts.
    private func step(_ token: Int, deadline: Date?) {
        guard isCurrent(token), deadline.map({ Date() < $0 }) ?? true, walkOnePart(token) else {
            save(force: true)
            return
        }
        queue.async { [self] in step(token, deadline: deadline) }
    }

    /// `false` when nothing is left to walk.
    private func walkOnePart(_ token: Int) -> Bool {
        guard let (row, part) = nextDirty() else {
            progress.pendingParts = 0
            progress.populating = false
            publish()
            return false
        }
        let target = snapshot.rows[row].parts[part]
        do {
            let usage = try sizer.measure(path: target.path, role: target.role, shallow: false) {
                [weak self] in
                self.map { !$0.isCurrent(token) } ?? true
            }
            snapshot.rows[row].parts[part].usage = usage
            snapshot.rows[row].parts[part].dirty = false
        } catch let error as DirectorySizerError where error.errno == ECANCELED {
            return false
        } catch let error as DirectorySizerError where error.errno == ENOENT {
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

import Combine
import Foundation

/// The automatic-cleaning rules and the Disk tab's thresholds, as one value
/// the engine reads at each run (`docs/design/disk-autoclean-mockup.html`,
/// with Gil's changes of 2026-12-15: build output goes in ANY idle worktree,
/// dirty or unmerged included, since it never touches source; leftovers are a
/// fourth rule, on).
public struct DiskCleaningRules: Codable, Equatable, Sendable {
    public var paused = false
    public var pausedAt: Date?
    public var cleanBuildOutput = true
    public var buildOutputIdleDays = 7
    public var alsoCheckouts = false
    public var removeMerged = false
    public var removeMergedIdleDays = 3
    public var lowDiskFloor = true
    public var lowDiskFloorGB = 50
    public var deleteLeftovers = true
    public var leftoverHours = 24
    /// An entry of a root's "other" row this large is its own row.
    public var rowFloorGB = 1.0
    /// A size older than this is read again.
    public var maxAgeDays = 7

    public init() {}

    private enum Key: String, CodingKey {
        case paused, pausedAt, cleanBuildOutput, buildOutputIdleDays, alsoCheckouts, removeMerged
        case removeMergedIdleDays, lowDiskFloor, lowDiskFloorGB, deleteLeftovers, leftoverHours, rowFloorGB
        case maxAgeDays
    }

    /// Every field read if present, its default if not: a release that adds
    /// a field still reads what an older one stored, pause included.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let d = DiskCleaningRules()
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? d.paused
        pausedAt = try c.decodeIfPresent(Date.self, forKey: .pausedAt)
        cleanBuildOutput = try c.decodeIfPresent(Bool.self, forKey: .cleanBuildOutput) ?? d.cleanBuildOutput
        buildOutputIdleDays =
            try c.decodeIfPresent(Int.self, forKey: .buildOutputIdleDays) ?? d.buildOutputIdleDays
        alsoCheckouts = try c.decodeIfPresent(Bool.self, forKey: .alsoCheckouts) ?? d.alsoCheckouts
        removeMerged = try c.decodeIfPresent(Bool.self, forKey: .removeMerged) ?? d.removeMerged
        removeMergedIdleDays =
            try c.decodeIfPresent(Int.self, forKey: .removeMergedIdleDays) ?? d.removeMergedIdleDays
        lowDiskFloor = try c.decodeIfPresent(Bool.self, forKey: .lowDiskFloor) ?? d.lowDiskFloor
        lowDiskFloorGB = try c.decodeIfPresent(Int.self, forKey: .lowDiskFloorGB) ?? d.lowDiskFloorGB
        deleteLeftovers = try c.decodeIfPresent(Bool.self, forKey: .deleteLeftovers) ?? d.deleteLeftovers
        leftoverHours = try c.decodeIfPresent(Int.self, forKey: .leftoverHours) ?? d.leftoverHours
        rowFloorGB = try c.decodeIfPresent(Double.self, forKey: .rowFloorGB) ?? d.rowFloorGB
        maxAgeDays = try c.decodeIfPresent(Int.self, forKey: .maxAgeDays) ?? d.maxAgeDays
    }

    public static let bounds = (
        idleDays: 1...90, mergedDays: 1...90, floorGB: 5...500, leftoverHours: 1...720,
        rowFloorGB: 0.1...100.0,
        maxAgeDays: 1...30
    )
}

/// Settings › Disk, persisted the way the other panes persist (one
/// `UserDefaults` key per value, read once, written on every change, published
/// to whoever shows it), applied at once: the engine and the tab read
/// ``rules`` and ``roots`` at each use, so nothing needs a restart.
@MainActor
public final class DiskSettings: ObservableObject {
    public nonisolated static let rulesKey = "diskCleaningRules"
    public nonisolated static let rootsKey = "diskRoots"

    /// What is stored of a root: where and what kind, never its leftover
    /// patterns. Those are derived from the path at every load
    /// (``DiskRoots/withPatterns(_:home:)``), so a release that narrows a
    /// pattern reaches everyone, and a folder a person adds gets none.
    struct StoredRoot: Codable, Equatable {
        var kind: DiskRootKind
        var path: String
        var isItself: Bool
    }

    /// The defaults suite (`nil`: the standard one), by name so a run off
    /// the main thread opens its own handle.
    public nonisolated let suiteName: String?
    private let defaults: UserDefaults
    private let standardRoots: [DiskRoot]
    private let home: String

    /// The stored rules would not decode: automatic cleaning is paused until
    /// they are set again.
    @Published public private(set) var unreadable = false

    @Published public var rules: DiskCleaningRules {
        didSet {
            store(rules, Self.rulesKey)
            unreadable = false
        }
    }

    @Published private var stored: [StoredRoot] {
        didSet { store(stored, Self.rootsKey) }
    }

    /// The folders the tab watches, each with its derived patterns. Removing
    /// one drops its rows and, on the next save, its entries in the cache:
    /// rows are listed from the roots.
    public var roots: [DiskRoot] {
        get {
            stored.map {
                DiskRoots.withPatterns(
                    DiskRoot(kind: $0.kind, path: $0.path, isItself: $0.isItself), home: home)
            }
        }
        set { stored = newValue.map { StoredRoot(kind: $0.kind, path: $0.path, isItself: $0.isItself) } }
    }

    public init(suiteName: String? = nil, standardRoots: [DiskRoot], home: String = NSHomeDirectory()) {
        self.suiteName = suiteName
        let defaults = Self.open(suiteName)
        self.defaults = defaults
        self.standardRoots = standardRoots
        self.home = home
        rules = Self.readRules(defaults)
        unreadable = Self.rulesUnreadable(defaults)
        stored =
            Self.load([StoredRoot].self, defaults, Self.rootsKey)
            ?? standardRoots.map { StoredRoot(kind: $0.kind, path: $0.path, isItself: $0.isItself) }
    }

    /// Read off the main thread by a cleaning run in flight, before each step:
    /// paused now, as stored.
    public nonisolated static func pausedNow(suiteName: String?) -> Bool {
        Self.readRules(Self.open(suiteName)).paused
    }

    /// Read off the main thread by a cleaning run in flight, before each
    /// step: the watched folders now, as stored (nil: never edited, the
    /// standard set).
    public nonisolated static func storedRootPaths(suiteName: String?) -> [String]? {
        Self.load([StoredRoot].self, Self.open(suiteName), Self.rootsKey).map { $0.map(\.path) }
    }

    public func resetRoots() { roots = standardRoots }

    /// The pause switch, remembering since when (the panel's status line says it).
    public func setPaused(_ paused: Bool, now: Date = Date()) {
        rules.paused = paused
        rules.pausedAt = paused ? now : nil
    }

    /// A folder picked in Settings, to watch. It gets no leftover patterns.
    public func addRoot(_ path: String, kind: DiskRootKind) {
        guard let canonical = DiskRoots.canonical(path), !stored.contains(where: { $0.path == canonical })
        else {
            return
        }
        stored.append(StoredRoot(kind: kind, path: canonical, isItself: false))
    }

    nonisolated static func open(_ suiteName: String?) -> UserDefaults {
        suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    private func store<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    /// The stored rules: none stored reads as the defaults; a stored blob that
    /// will not decode at all reads as PAUSED, so a lost setting never turns
    /// a default-on rule back on (``unreadable`` says so in Settings).
    nonisolated static func readRules(_ defaults: UserDefaults) -> DiskCleaningRules {
        guard let data = defaults.data(forKey: rulesKey) else { return DiskCleaningRules() }
        if let rules = try? JSONDecoder().decode(DiskCleaningRules.self, from: data) { return rules }
        var paused = DiskCleaningRules()
        paused.paused = true
        return paused
    }

    nonisolated static func rulesUnreadable(_ defaults: UserDefaults) -> Bool {
        guard let data = defaults.data(forKey: rulesKey) else { return false }
        return (try? JSONDecoder().decode(DiskCleaningRules.self, from: data)) == nil
    }

    private nonisolated static func load<T: Decodable>(
        _ type: T.Type, _ defaults: UserDefaults, _ key: String
    ) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}

/// What one run of automatic cleaning would do, from the scanner's cached
/// rows. Every step still goes through ``DiskActions``, which reads
/// everything again and refuses what is not safe; the plan only chooses
/// candidates.
public struct DiskCleaningStep: Equatable, Sendable {
    public enum Kind: Hashable, Sendable {
        case cleanBuildOutput(folder: String)
        case removeWorktree
        case deleteLeftover(member: String)
    }

    public var kind: Kind
    /// The row it belongs to.
    public var row: String
    public var bytes: Int64
    /// Low disk ignores the idle days.
    public var lowDisk = false
}

public enum DiskCleaningPlan {
    /// When a row last changed. "Idle" means no git activity (the scanner's
    /// signal, ``DiskItem/touched``) AND no change at the top of a worktree or
    /// checkout: an edit made without git touches its folder, or one of the
    /// usual source folders just below (`src/`, `Sources/`, ...). Build
    /// output and `.git` are not counted: a build or a fetch is not an edit.
    public static func lastChange(_ item: DiskItem) -> Date {
        guard item.ref.kind == .worktrees || item.ref.kind == .checkouts else { return item.touched }
        return max(item.touched, topLevelChange(item.ref.path) ?? .distantPast)
    }

    static let sourceFolders: Set<String> = [
        "src", "Sources", "lib", "app", "apps", "crates", "packages", "cmd", "internal", "pkg", "tests",
        "Tests",
        "scripts", "docs",
    ]
    static let notEdits: Set<String> = [
        ".git", "target", "node_modules", ".build", ".next", "DerivedData", ".venv",
    ]

    static func topLevelChange(_ folder: String) -> Date? {
        func mtime(_ path: String) -> Date? {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
        }
        var newest = mtime(folder)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        for name in names where !notEdits.contains(name) && !name.hasPrefix(DiskActions.tombstonePrefix) {
            let path = folder + "/" + name
            newest = [newest, mtime(path)].compactMap { $0 }.max()
            guard sourceFolders.contains(name) else { continue }
            for child in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
                newest = [newest, mtime(path + "/" + child)].compactMap { $0 }.max()
            }
        }
        return newest
    }

    public static func plan(
        _ items: [DiskItem], roots: DiskRoots, rules: DiskCleaningRules, volume: DiskVolume?, now: Date,
        lastChange: (DiskItem) -> Date = { lastChange($0) }
    ) -> [DiskCleaningStep] {
        guard !rules.paused else { return [] }
        // A tombstone (listed mid-delete, or kept aside), or anything inside
        // one, is never a row to clean or remove, though it looks like a
        // worktree: it has a .git.
        let items = items.filter { item in
            !item.ref.path.split(separator: "/").contains { $0.hasPrefix(DiskActions.tombstonePrefix) }
        }
        let day: TimeInterval = 86_400
        var changed: [String: Date] = [:]
        for item in items { changed[item.id] = lastChange(item) }
        func idle(_ item: DiskItem) -> TimeInterval {
            now.timeIntervalSince(changed[item.id] ?? item.touched)
        }
        var steps: [DiskCleaningStep] = []
        if rules.cleanBuildOutput {
            let rows = Set(items.filter { idle($0) >= Double(rules.buildOutputIdleDays) * day }.map(\.id))
            steps += buildSteps(items, rules: rules, sharedTargets: false).filter { rows.contains($0.row) }
        }
        if rules.removeMerged {
            for item in items
            where item.ref.kind == .worktrees && item.ref.linkTarget == nil
                && !roots.isRest(item.ref) && idle(item) >= Double(rules.removeMergedIdleDays) * day
            {
                steps.append(DiskCleaningStep(kind: .removeWorktree, row: item.id, bytes: item.size ?? 0))
            }
        }
        if rules.deleteLeftovers {
            for item in items where item.ref.memberCount > 0 {
                guard let root = roots.rowPath(for: item.ref.path)?.root, !root.patterns.isEmpty else {
                    continue
                }
                for member in item.ref.members {
                    steps.append(
                        DiskCleaningStep(kind: .deleteLeftover(member: member), row: item.id, bytes: 0))
                }
            }
        }
        // Under the floor: build output oldest first, whatever its idle days,
        // shared target folders included, until free space is back over it.
        // Steps that are refused (in use) free nothing, so the runner reads
        // free space again before each one.
        if rules.lowDiskFloor, let volume, volume.free < Int64(rules.lowDiskFloorGB) * 1_000_000_000 {
            let planned = Set(steps.map { $0.kind })
            for var step in buildSteps(items, rules: rules, sharedTargets: true).sorted(by: {
                (changed[$0.row] ?? .distantPast) < (changed[$1.row] ?? .distantPast)
            })
            where !planned.contains(step.kind) {
                step.lowDisk = true
                steps.append(step)
            }
        }
        return steps
    }

    /// Every build folder automatic cleaning may delete: in worktrees (any,
    /// dirty or unmerged included: build output is never source), and in
    /// checkouts when that rule is on. A shared target folder
    /// (`CARGO_TARGET_DIR`, every checkout's builds) only under the low-disk
    /// rule (`sharedTargets`). Never a dependency folder (`node_modules/`,
    /// `.venv/`): one filled by clones frees about nothing, and one of real
    /// copies may hold local edits (patch-package, a hand fix); Clean by hand,
    /// with its confirm, still offers it.
    static func buildSteps(_ items: [DiskItem], rules: DiskCleaningRules, sharedTargets: Bool)
        -> [DiskCleaningStep]
    {
        var out: [DiskCleaningStep] = []
        for item in items where item.ref.linkTarget == nil {
            switch item.ref.kind {
            case .targets:
                guard sharedTargets else { continue }
                out.append(
                    DiskCleaningStep(
                        kind: .cleanBuildOutput(folder: item.ref.path), row: item.id, bytes: item.size ?? 0))
            case .worktrees, .checkouts:
                guard item.ref.kind == .worktrees || rules.alsoCheckouts else { continue }
                for output in item.buildOutputs
                where output.fromPackageCache != true && output.allocated > 0 && !isDependency(output.kind) {
                    out.append(
                        DiskCleaningStep(
                            kind: .cleanBuildOutput(folder: item.ref.path + "/" + output.relativePath),
                            row: item.id, bytes: output.allocated))
                }
            case .caches:
                continue
            }
        }
        return out
    }

    static func isDependency(_ kind: BuildOutputKind) -> Bool { kind == .node || kind == .venv }

    /// The row's second-line note: "auto-clean in 2d", "due · paused", or nil.
    public static func forecast(_ item: DiskItem, rules: DiskCleaningRules, now: Date) -> String? {
        guard rules.cleanBuildOutput, !buildSteps([item], rules: rules, sharedTargets: false).isEmpty else {
            return nil
        }
        let due = lastChange(item).addingTimeInterval(Double(rules.buildOutputIdleDays) * 86_400)
        if due <= now { return rules.paused ? "due · paused" : "due" }
        let days = Int(ceil(due.timeIntervalSince(now) / 86_400))
        return "auto-clean in \(days)d"
    }

    /// Written in the last hour: being built, so the low-disk rule leaves it.
    static func recentlyWritten(_ folder: String, now: Date) -> Bool {
        func mtime(_ path: String) -> Date? {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
        }
        var newest = mtime(folder)
        for child in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
            newest = [newest, mtime(folder + "/" + child)].compactMap { $0 }.max()
        }
        return newest.map { now.timeIntervalSince($0) < 3_600 } ?? false
    }
}

/// One run of automatic cleaning, the engine's body. Blocking; run it at
/// background QoS (the hourly activity does).
public enum DiskCleaningRun {
    public struct Result: Equatable, Sendable {
        public var done: [DiskActivity] = []
        public var refused = 0
        /// Why the run stopped before its plan was through, if it did.
        public var stopped: String?
    }

    /// Plans from the cached rows (a signal check only, `tick(budget: 0)`) and
    /// acts through ``DiskActions`` with `automatic: true`. Before every step
    /// it asks again: `isPaused` (a pause during a run stops it) and
    /// `watchedRoots` (a folder removed in Settings meanwhile is left; `nil`
    /// means the standard set), and under the floor it reads free space again
    /// (a failed read stops the run; back over the floor ends the low-disk
    /// steps; a folder written in the last hour is being built and is left).
    public static func run(
        scanner: DiskScanner, roots: DiskRoots, rules: DiskCleaningRules, actions: DiskActions,
        volume: () -> DiskVolume?, now: Date, isPaused: () -> Bool = { false },
        watchedRoots: () -> [String]? = { nil },
        lastChange: (DiskItem) -> Date = { DiskCleaningPlan.lastChange($0) }
    ) -> Result {
        var result = Result()
        guard !rules.paused, !isPaused() else { return result }
        scanner.tick(budget: 0)
        let steps = DiskCleaningPlan.plan(
            scanner.items(), roots: roots, rules: rules, volume: volume(), now: now, lastChange: lastChange)
        final class Done: @unchecked Sendable {
            let lock = NSLock()
            var entries: [DiskActivity] = []
        }
        let done = Done()
        let logged: @Sendable (DiskActivity) -> Void = { entry in
            done.lock.lock()
            done.entries.append(entry)
            done.lock.unlock()
        }
        func watched(_ path: String) -> Bool {
            guard let paths = watchedRoots() else { return true }
            return paths.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        let floor = Int64(rules.lowDiskFloorGB) * 1_000_000_000
        // Leftovers go together, one batch per root: one read of the
        // processes before the moves and one after, not one per member.
        var leftovers: [String: (root: DiskRoot, members: [String])] = [:]
        for step in steps {
            if isPaused() {
                result.stopped = "paused"
                break
            }
            guard watched(step.row) else { continue }
            if step.lowDisk {
                guard let free = volume()?.free else {
                    result.stopped = "free space could not be read"
                    break
                }
                if free >= floor { continue }
                if case .cleanBuildOutput(let folder) = step.kind,
                    DiskCleaningPlan.recentlyWritten(folder, now: now)
                {
                    continue
                }
            }
            let refusals: [DiskRefusal]
            switch step.kind {
            case .cleanBuildOutput(let folder):
                // A worktree's or checkout's build folder is kept by any
                // process in the worktree; a target root is its own row.
                let holder = folder == step.row ? nil : step.row
                refusals = actions.clean(folder, holder: holder, automatic: true, onLogged: logged)
            case .removeWorktree:
                refusals = actions.remove(step.row, shown: nil, automatic: true, onLogged: logged).refusals
            case .deleteLeftover(let member):
                guard let root = roots.rowPath(for: member)?.root else { continue }
                leftovers[root.path, default: (root, [])].members.append(member)
                continue
            }
            if !refusals.isEmpty { result.refused += 1 }
            if step.lowDisk { actions.waitForDeletes() }
        }
        if result.stopped == nil {
            for (root, members) in leftovers.values {
                if isPaused() {
                    result.stopped = "paused"
                    break
                }
                guard watched(root.path) else { continue }
                let outcome = actions.deleteLeftovers(
                    members, root: root, minimumAge: Double(rules.leftoverHours) * 3_600, automatic: true,
                    onLogged: logged)
                result.refused += outcome.values.filter { !$0.isEmpty }.count
            }
        }
        actions.waitForDeletes()
        done.lock.lock()
        result.done = done.entries
        done.lock.unlock()
        return result
    }
}

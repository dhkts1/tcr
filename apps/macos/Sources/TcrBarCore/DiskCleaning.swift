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
    public static let rulesKey = "diskCleaningRules"
    public static let rootsKey = "diskRoots"

    private let defaults: UserDefaults
    private let standardRoots: [DiskRoot]

    @Published public var rules: DiskCleaningRules {
        didSet { store(rules, Self.rulesKey) }
    }

    /// The folders the tab watches. Removing one drops its rows and, on the
    /// next save, its entries in the cache: rows are listed from the roots.
    @Published public var roots: [DiskRoot] {
        didSet { store(roots, Self.rootsKey) }
    }

    public init(defaults: UserDefaults = .standard, standardRoots: [DiskRoot]) {
        self.defaults = defaults
        self.standardRoots = standardRoots
        rules = Self.load(DiskCleaningRules.self, defaults, Self.rulesKey) ?? DiskCleaningRules()
        roots = Self.load([DiskRoot].self, defaults, Self.rootsKey) ?? standardRoots
    }

    public func resetRoots() { roots = standardRoots }

    /// The pause switch, remembering since when (the panel's status line says it).
    public func setPaused(_ paused: Bool, now: Date = Date()) {
        rules.paused = paused
        rules.pausedAt = paused ? now : nil
    }

    /// A folder picked in Settings: worktrees, checkouts, or leftovers (the
    /// temp folders' pattern table).
    public func addRoot(_ path: String, kind: DiskRootKind) {
        guard let canonical = DiskRoots.canonical(path), !roots.contains(where: { $0.path == canonical })
        else {
            return
        }
        roots.append(
            DiskRoot(kind: kind, path: canonical, patterns: kind == .caches ? DiskLeftoverPattern.temp : []))
    }

    private func store<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    private static func load<T: Decodable>(_ type: T.Type, _ defaults: UserDefaults, _ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}

/// What one run of automatic cleaning would do, from the scanner's cached
/// rows: "idle" is the row's staleness signal (``DiskItem/touched``), never a
/// walk. Every step still goes through ``DiskActions``, which reads everything
/// again and refuses what is not safe; the plan only chooses candidates.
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
    public static func plan(
        _ items: [DiskItem], roots: DiskRoots, rules: DiskCleaningRules, volume: DiskVolume?, now: Date
    ) -> [DiskCleaningStep] {
        guard !rules.paused else { return [] }
        let day: TimeInterval = 86_400
        func idle(_ item: DiskItem) -> TimeInterval { now.timeIntervalSince(item.touched) }
        var steps: [DiskCleaningStep] = []
        let builds = buildSteps(items, rules: rules)
        if rules.cleanBuildOutput {
            let rows = Set(
                items.filter { idle($0) >= Double(rules.buildOutputIdleDays) * day }.map(\.id))
            steps += builds.filter { rows.contains($0.row) }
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
        // until enough is planned to be back over it. Steps that are refused
        // (in use) free nothing, so the runner re-reads free space and stops
        // only when it is really over.
        if rules.lowDiskFloor, let volume {
            let floor = Int64(rules.lowDiskFloorGB) * 1_000_000_000
            if volume.free < floor {
                let planned = Set(steps.map { $0.kind })
                let touched = Dictionary(items.map { ($0.id, $0.touched) }, uniquingKeysWith: { a, _ in a })
                for var step in builds.sorted(by: {
                    (touched[$0.row] ?? .distantPast) < (touched[$1.row] ?? .distantPast)
                })
                where !planned.contains(step.kind) {
                    step.lowDisk = true
                    steps.append(step)
                }
            }
        }
        return steps
    }

    /// Every build folder automatic cleaning may delete: in worktrees (any,
    /// dirty or unmerged included: build output is never source), in cargo
    /// target roots, and in checkouts when that rule is on.
    static func buildSteps(_ items: [DiskItem], rules: DiskCleaningRules) -> [DiskCleaningStep] {
        var out: [DiskCleaningStep] = []
        for item in items where item.ref.linkTarget == nil {
            switch item.ref.kind {
            case .targets:
                out.append(
                    DiskCleaningStep(
                        kind: .cleanBuildOutput(folder: item.ref.path), row: item.id, bytes: item.size ?? 0))
            case .worktrees, .checkouts:
                guard item.ref.kind == .worktrees || rules.alsoCheckouts else { continue }
                for output in item.buildOutputs where output.fromPackageCache != true && output.allocated > 0
                {
                    out.append(
                        DiskCleaningStep(
                            kind: .cleanBuildOutput(folder: item.ref.path + "/" + output.relativePath),
                            row: item.id,
                            bytes: output.allocated))
                }
            case .caches:
                continue
            }
        }
        return out
    }

    /// The row's second-line note: "auto-clean in 2d", "due · paused", or nil.
    public static func forecast(_ item: DiskItem, rules: DiskCleaningRules, now: Date) -> String? {
        guard rules.cleanBuildOutput, !buildSteps([item], rules: rules).isEmpty else { return nil }
        let due = item.touched.addingTimeInterval(Double(rules.buildOutputIdleDays) * 86_400)
        if due <= now { return rules.paused ? "due · paused" : "due" }
        let days = Int(ceil(due.timeIntervalSince(now) / 86_400))
        return "auto-clean in \(days)d"
    }
}

/// One run of automatic cleaning, the engine's body. Blocking; run it at
/// background QoS (the hourly activity does).
public enum DiskCleaningRun {
    public struct Result: Equatable, Sendable {
        public var done: [DiskActivity] = []
        public var refused = 0
    }

    /// Plans from the cached rows (a signal check only, `tick(budget: 0)`),
    /// acts through ``DiskActions`` with `automatic: true`, and re-reads free
    /// space after each low-disk delete, stopping once it is back over the
    /// floor. With nothing to do it costs the signal check.
    public static func run(
        scanner: DiskScanner, roots: DiskRoots, rules: DiskCleaningRules, actions: DiskActions,
        volume: () -> DiskVolume?, now: Date
    ) -> Result {
        var result = Result()
        guard !rules.paused else { return result }
        scanner.tick(budget: 0)
        let steps = DiskCleaningPlan.plan(
            scanner.items(), roots: roots, rules: rules, volume: volume(), now: now)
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
        let floor = Int64(rules.lowDiskFloorGB) * 1_000_000_000
        // Leftovers go together, one batch per root: one read of the
        // processes before the moves and one after, not one per member.
        var leftovers: [String: (root: DiskRoot, members: [String])] = [:]
        for step in steps {
            if step.lowDisk, let free = volume()?.free, free >= floor { continue }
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
        for (root, members) in leftovers.values {
            let outcome = actions.deleteLeftovers(
                members, root: root, minimumAge: Double(rules.leftoverHours) * 3_600, automatic: true,
                onLogged: logged)
            result.refused += outcome.values.filter { !$0.isEmpty }.count
        }
        actions.waitForDeletes()
        done.lock.lock()
        result.done = done.entries
        done.lock.unlock()
        return result
    }
}

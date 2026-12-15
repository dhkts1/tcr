import Darwin
import XCTest

@testable import TcrBarCore

/// Automatic cleaning on temp fixtures with an injected clock. Every delete
/// goes through ``DiskActions``; these tests are about which candidates each
/// rule picks and when, and that a paused engine does nothing.
final class DiskCleaningTests: XCTestCase {
    private var root = ""
    private let day: TimeInterval = 86_400

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-cleaning-\(getpid())-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(DiskSizerTests.realpath(base.path))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: Fixtures

    private var roots: DiskRoots {
        DiskRoots(roots: [
            DiskRoot(kind: .worktrees, path: root + "/worktrees"),
            DiskRoot(kind: .caches, path: root + "/T", patterns: DiskLeftoverPattern.temp),
        ])
    }

    private func scanner(_ roots: DiskRoots? = nil, floor: Int64 = DiskScanner.defaultFloor) -> DiskScanner {
        DiskScanner(
            roots: roots ?? self.roots,
            cache: DiskScanCache(url: URL(fileURLWithPath: root + "/state/sizes.json")),
            floor: floor
        ) { _, _ in }
    }

    private func actions(owners: @escaping DiskProcesses.Reader = { _, _ in [] }) -> DiskActions {
        DiskActions(
            home: root + "/home", git: DiskGit(run: DiskActionsTests.gitRun), mergedPulls: { _, _ in nil },
            owners: owners, pathDirectories: [],
            log: DiskActivityLog(url: URL(fileURLWithPath: root + "/activity.jsonl")))
    }

    /// A worktree-root entry that is a git checkout, UNMERGED and DIRTY, with
    /// a cargo target/ of `bytes`.
    private func dirtyCheckoutWithTarget(_ name: String, bytes: Int = 1 << 20) throws -> String {
        let repo = root + "/worktrees/" + name
        try write(repo + "/src/main.rs", "fn main() {}\n")
        try write(repo + "/.gitignore", "target/\n")
        _ = DiskActionsTests.gitRun(repo, ["init", "-q", "-b", "main"])
        _ = DiskActionsTests.gitRun(repo, ["add", "-A"])
        _ = DiskActionsTests.gitRun(repo, ["commit", "-q", "-m", "init"])
        try write(repo + "/src/main.rs", "fn main() { todo!() }\n")
        try write(repo + "/target/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        try Data(count: bytes).write(to: try url(repo + "/target/debug/app"))
        return repo
    }

    private func run(
        _ rules: DiskCleaningRules, now: Date, volume: @escaping () -> DiskVolume? = { nil },
        isPaused: @escaping () -> Bool = { false }, watchedRoots: @escaping () -> [String]? = { nil },
        owners: @escaping DiskProcesses.Reader = { _, _ in [] }
    ) -> DiskCleaningRun.Result {
        let scan = scanner()
        scan.tick(budget: 60)
        return DiskCleaningRun.run(
            scanner: scan, roots: roots, rules: rules, actions: actions(owners: owners), volume: volume,
            now: now,
            isPaused: isPaused, watchedRoots: watchedRoots)
    }

    /// Every file and folder under `folder` (and it) dated `date`.
    private func backdate(_ folder: String, to date: Date) throws {
        let walker = FileManager.default.enumerator(atPath: folder)
        while let relative = walker?.nextObject() as? String {
            try FileManager.default.setAttributes(
                [.modificationDate: date], ofItemAtPath: folder + "/" + relative)
        }
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: folder)
    }

    // MARK: Rules

    /// Build output goes in an idle worktree whatever its git state: it is
    /// never source. Not before the idle days.
    func testBuildOutputInAnIdleDirtyUnmergedWorktreeIsCleanedAfterItsIdleDays() throws {
        let repo = try dirtyCheckoutWithTarget("feature")
        let rules = DiskCleaningRules()
        XCTAssertTrue(run(rules, now: Date().addingTimeInterval(6 * day)).done.isEmpty)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: repo + "/target"), "cleaned before its idle days")
        let result = run(rules, now: Date().addingTimeInterval(8 * day))
        XCTAssertEqual(result.done.map(\.action), [.cleanBuildOutput])
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/target"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/src/main.rs"), "source was touched")
    }

    func testAPausedEngineDoesNothing() throws {
        let repo = try dirtyCheckoutWithTarget("feature")
        try write(root + "/T/playwright_chromiumdev_profile-aB1cD2/x", "x")
        var rules = DiskCleaningRules()
        rules.paused = true
        rules.removeMerged = true
        let result = run(
            rules, now: Date().addingTimeInterval(400 * day), volume: { DiskVolume(free: 0, total: 1) })
        XCTAssertEqual(result, DiskCleaningRun.Result())
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/target"))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: root + "/T/playwright_chromiumdev_profile-aB1cD2"))
        XCTAssertEqual(DiskActivityLog(url: URL(fileURLWithPath: root + "/activity.jsonl")).entries(), [])
    }

    /// Below the floor, build output goes oldest first whatever its idle days,
    /// and the run stops as soon as free space is back over the floor.
    func testLowDiskCleansOldestFirstAndStopsOnceOverTheFloor() throws {
        let older = try dirtyCheckoutWithTarget("older")
        let newer = try dirtyCheckoutWithTarget("newer")
        let past = Date().addingTimeInterval(-3 * day)
        try backdate(older, to: past)
        // Both targets older than an hour (not being built); newer's source changed today.
        try backdate(newer + "/target", to: Date().addingTimeInterval(-2 * 3_600))
        var rules = DiskCleaningRules()
        rules.cleanBuildOutput = false
        rules.lowDiskFloorGB = 50
        final class Reads: @unchecked Sendable { var count = 0 }
        let reads = Reads()
        // Under the floor at the plan and before the first delete, over it after.
        let volume = { () -> DiskVolume? in
            reads.count += 1
            return DiskVolume(
                free: reads.count <= 2 ? 10_000_000_000 : 60_000_000_000, total: 100_000_000_000)
        }
        let result = run(rules, now: Date(), volume: volume)
        XCTAssertEqual(result.done.map(\.path), [older + "/target"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: newer + "/target"), "cleaned past the floor")
    }

    func testRemovingMergedWorktreesIsOffByDefaultAndWaitsItsDays() throws {
        var item = DiskItem(
            ref: .init(path: root + "/worktrees/done", kind: .worktrees, name: "done"),
            touched: Date().addingTimeInterval(-2 * day))
        item.size = 10
        let plan = { (rules: DiskCleaningRules, now: Date) in
            DiskCleaningPlan.plan([item], roots: self.roots, rules: rules, volume: nil, now: now)
        }
        XCTAssertEqual(plan(DiskCleaningRules(), Date()), [], "on by default")
        var rules = DiskCleaningRules()
        rules.removeMerged = true
        XCTAssertEqual(plan(rules, Date()), [], "removed before its days")
        XCTAssertEqual(plan(rules, Date().addingTimeInterval(day)).map(\.kind), [.removeWorktree])
    }

    func testLeftoversGoAfterTheirHoursAndOnlyFromTheTable() throws {
        let old = root + "/T/playwright_chromiumdev_profile-aB1cD2"
        let young = root + "/T/playwright_chromiumdev_profile-eF3gH4"
        try write(old + "/x", "x")
        try write(young + "/x", "x")
        try write(root + "/T/mine/x", "x")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-2 * day)], ofItemAtPath: old)
        let result = run(DiskCleaningRules(), now: Date())
        XCTAssertEqual(result.done.map(\.path), [old])
        XCTAssertTrue(FileManager.default.fileExists(atPath: young))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/T/mine"))
    }

    // MARK: A run in flight

    /// The processes cannot be read: every step is skipped, nothing deleted.
    func testABlindProcessReadDuringARunDeletesNothing() throws {
        let repo = try dirtyCheckoutWithTarget("feature")
        let result = run(
            DiskCleaningRules(), now: Date().addingTimeInterval(8 * day),
            owners: { _, _ in throw DiskProcesses.Blind(reason: "test") })
        XCTAssertEqual(result.done, [])
        XCTAssertEqual(result.refused, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/target"))
    }

    /// A pause while a run is under way stops it before its next step.
    func testAPauseDuringARunStopsItBeforeTheNextStep() throws {
        let first = try dirtyCheckoutWithTarget("first")
        let second = try dirtyCheckoutWithTarget("second")
        final class Asks: @unchecked Sendable { var count = 0 }
        let asks = Asks()
        // Not paused at the start or at the first step; paused from then on.
        let result = run(
            DiskCleaningRules(), now: Date().addingTimeInterval(8 * day),
            isPaused: {
                asks.count += 1
                return asks.count > 2
            })
        XCTAssertEqual(result.stopped, "paused")
        XCTAssertEqual(result.done.count, 1)
        let left = [first, second].filter { FileManager.default.fileExists(atPath: $0 + "/target") }
        XCTAssertEqual(left.count, 1, "a paused run went on")
    }

    /// A folder removed in Settings during a run is left alone.
    func testARootRemovedDuringARunIsLeft() throws {
        let repo = try dirtyCheckoutWithTarget("feature")
        let result = run(
            DiskCleaningRules(), now: Date().addingTimeInterval(8 * day), watchedRoots: { [self.root + "/T"] }
        )
        XCTAssertEqual(result.done, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/target"))
    }

    /// Under the floor, a free-space read that fails stops the run; it does
    /// not go on deleting.
    func testAFailedFreeSpaceReadStopsTheLowDiskRule() throws {
        let repo = try dirtyCheckoutWithTarget("feature")
        try backdate(repo, to: Date().addingTimeInterval(-3 * day))
        var rules = DiskCleaningRules()
        rules.cleanBuildOutput = false
        final class Reads: @unchecked Sendable { var count = 0 }
        let reads = Reads()
        let result = run(
            rules, now: Date(),
            volume: {
                reads.count += 1
                return reads.count == 1 ? DiskVolume(free: 1, total: 100_000_000_000) : nil
            })
        XCTAssertEqual(result.stopped, "free space could not be read")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/target"))
    }

    /// Under the floor, a build folder written in the last hour is being built.
    func testTheLowDiskRuleLeavesAFolderBeingBuilt() throws {
        let repo = try dirtyCheckoutWithTarget("feature")
        var rules = DiskCleaningRules()
        rules.cleanBuildOutput = false
        let result = run(rules, now: Date(), volume: { DiskVolume(free: 1, total: 100_000_000_000) })
        XCTAssertEqual(result.done, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/target"))
    }

    // MARK: What the rules pick

    /// A shared target folder is the low-disk rule's only, never the idle
    /// rule's; node_modules is never automatic.
    func testSharedTargetsAreLowDiskOnlyAndDependenciesNeverAutomatic() {
        var target = DiskItem(
            ref: .init(path: root + "/cargo-target", kind: .targets, name: "cargo-target"),
            touched: Date().addingTimeInterval(-30 * day))
        target.size = 10
        var worktree = DiskItem(
            ref: .init(path: root + "/worktrees/w", kind: .worktrees, name: "w"),
            touched: Date().addingTimeInterval(-30 * day))
        worktree.buildOutputs = [
            BuildOutput(relativePath: "node_modules", kind: .node, allocated: 10, freed: 10)
        ]
        let old = { (_: DiskItem) in Date().addingTimeInterval(-30 * self.day) }
        let idle = DiskCleaningPlan.plan(
            [target, worktree], roots: roots, rules: DiskCleaningRules(), volume: nil, now: Date(),
            lastChange: old)
        XCTAssertEqual(idle, [], "the idle rule cleaned a shared target or node_modules")
        let low = DiskCleaningPlan.plan(
            [target, worktree], roots: roots, rules: DiskCleaningRules(),
            volume: DiskVolume(free: 1, total: 100_000_000_000), now: Date(), lastChange: old)
        XCTAssertEqual(low.map(\.kind), [.cleanBuildOutput(folder: root + "/cargo-target")])
    }

    /// An edit made without git (a new file at the top, a changed file in
    /// src/) keeps a worktree from being idle.
    func testAnEditWithoutGitKeepsAWorktreeFromBeingIdle() throws {
        let repo = try dirtyCheckoutWithTarget("feature")
        try backdate(repo, to: Date().addingTimeInterval(-30 * day))
        let item = DiskItem(
            ref: .init(path: repo, kind: .worktrees, name: "feature"),
            touched: Date().addingTimeInterval(-30 * day))
        XCTAssertLessThan(DiskCleaningPlan.lastChange(item), Date().addingTimeInterval(-29 * day))
        try Data("edited\n".utf8).write(to: URL(fileURLWithPath: repo + "/src/new.rs"))
        XCTAssertGreaterThan(DiskCleaningPlan.lastChange(item), Date().addingTimeInterval(-60))
        // A build is not an edit.
        try backdate(repo, to: Date().addingTimeInterval(-30 * day))
        try Data("binary".utf8).write(to: URL(fileURLWithPath: repo + "/target/new-artifact"))
        XCTAssertLessThan(DiskCleaningPlan.lastChange(item), Date().addingTimeInterval(-29 * day))
    }

    /// A kept or mid-delete tombstone looks like a worktree (it has a .git)
    /// but is never a row any rule cleans or removes, nor is a row inside one.
    func testNoRuleTouchesATombstoneOrARowInsideOne() {
        for path in [
            root + "/worktrees/" + DiskActions.tombstonePrefix + "feat-0A1B2C3D",
            root + "/worktrees/" + DiskActions.tombstonePrefix + "group-0A1B2C3D/feat",
        ] {
            var tomb = DiskItem(
                ref: .init(path: path, kind: .worktrees, name: (path as NSString).lastPathComponent),
                touched: Date().addingTimeInterval(-30 * day))
            tomb.buildOutputs = [BuildOutput(relativePath: "target", kind: .cargo, allocated: 10, freed: 10)]
            var rules = DiskCleaningRules()
            rules.removeMerged = true
            let steps = DiskCleaningPlan.plan(
                [tomb], roots: roots, rules: rules, volume: DiskVolume(free: 1, total: 100_000_000_000),
                now: Date(), lastChange: { $0.touched })
            XCTAssertEqual(steps, [], path)
        }
    }

    // MARK: Stored settings across releases

    /// A release that adds a field must still read an older blob, pause
    /// included; a blob that will not decode at all reads as paused.
    @MainActor
    func testStoredRulesSurviveANewFieldAndGarbageReadsAsPaused() throws {
        let suite = "disk-cleaning-decode-\(getpid())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"paused": true, "lowDiskFloorGB": 80}"#.utf8), forKey: DiskSettings.rulesKey)
        let older = DiskSettings(suiteName: suite, standardRoots: [], home: root + "/home")
        XCTAssertTrue(older.rules.paused, "a blob missing fields lost its pause")
        XCTAssertEqual(older.rules.lowDiskFloorGB, 80)
        XCTAssertTrue(older.rules.deleteLeftovers, "a missing field did not take its default")
        XCTAssertFalse(older.unreadable)
        defaults.set(Data("not json".utf8), forKey: DiskSettings.rulesKey)
        let garbage = DiskSettings(suiteName: suite, standardRoots: [], home: root + "/home")
        XCTAssertTrue(garbage.rules.paused)
        XCTAssertTrue(garbage.unreadable)
        XCTAssertTrue(DiskSettings.pausedNow(suiteName: suite), "a run in flight would read it as not paused")
    }

    // MARK: Settings: roots and thresholds

    func testARemovedRootsRowsAndCacheEntriesGo() throws {
        try write(root + "/worktrees/a/.git/HEAD", "ref: refs/heads/main\n")
        try write(root + "/T/playwright_chromiumdev_profile-aB1cD2/x", "x")
        scanner().tick(budget: 60)
        let onlyWorktrees = DiskRoots(roots: [DiskRoot(kind: .worktrees, path: root + "/worktrees")])
        let after = scanner(onlyWorktrees)
        after.tick(budget: 60)
        XCTAssertFalse(
            after.items().contains { $0.ref.path.hasPrefix(root + "/T") }, "the removed root's rows stayed")
        let cached = try XCTUnwrap(
            DiskScanCache(url: URL(fileURLWithPath: root + "/state/sizes.json")).load())
        XCTAssertFalse(
            cached.rows.contains { $0.ref.path.hasPrefix(root + "/T") }, "its cache entries stayed")
    }

    func testTheSizeFloorChangesWhichEntriesGetRows() throws {
        try Data(count: 3 << 20).write(to: try url(root + "/T/big-thing/blob"))
        let low = scanner(floor: 1 << 20)
        low.tick(budget: 60)
        XCTAssertTrue(low.items().contains { $0.ref.name == "big-thing" })
        try FileManager.default.removeItem(atPath: root + "/state")
        let high = scanner(floor: 10 << 20)
        high.tick(budget: 60)
        XCTAssertFalse(high.items().contains { $0.ref.name == "big-thing" })
    }

    /// A folder a person adds gets no leftover patterns, whatever kind they
    /// pick, and what is stored is path and kind only: patterns are derived
    /// from the path at load, so a release that narrows one reaches everyone.
    @MainActor
    func testAnAddedFolderGetsNoPatternsAndNoneAreStored() throws {
        let suite = "disk-cleaning-patterns-\(getpid())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let downloads = root + "/Downloads"
        try FileManager.default.createDirectory(
            atPath: downloads + "/playwright-artifacts-1234", withIntermediateDirectories: true)
        let settings = DiskSettings(suiteName: suite, standardRoots: [], home: root + "/home")
        settings.addRoot(downloads, kind: .caches)
        XCTAssertEqual(settings.roots.map(\.patterns), [[]], "an added folder got leftover patterns")
        settings.roots = [DiskRoot(kind: .caches, path: downloads, patterns: DiskLeftoverPattern.temp)]
        XCTAssertEqual(settings.roots.first?.patterns, [], "patterns set by hand survived")
        XCTAssertEqual(
            DiskRoots.withPatterns(
                DiskRoot(kind: .caches, path: downloads, patterns: DiskLeftoverPattern.temp),
                home: root + "/home"
            ).patterns, [], "a root's own patterns outlived the derivation")
        let stored = try XCTUnwrap(defaults.data(forKey: DiskSettings.rootsKey))
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("pattern"), "patterns were stored")
        // The system temp folder T/ is the one place profiles are leftovers.
        let temp = try XCTUnwrap(DiskRoots.userDirectory(_CS_DARWIN_USER_TEMP_DIR))
        let systemT = DiskRoot(kind: .caches, path: (temp as NSString).deletingLastPathComponent + "/T")
        XCTAssertEqual(
            DiskRoots.withPatterns(systemT, home: root + "/home").patterns, DiskLeftoverPattern.temp)
    }

    @MainActor
    func testSettingsPersistAndApplyAtOnce() throws {
        let suite = "disk-cleaning-tests-\(getpid())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for folder in ["/worktrees", "/T"] {
            try FileManager.default.createDirectory(atPath: root + folder, withIntermediateDirectories: true)
        }
        let standard = roots.roots
        let settings = DiskSettings(suiteName: suite, standardRoots: standard)
        XCTAssertEqual(settings.rules, DiskCleaningRules())
        settings.rules.paused = true
        settings.rules.lowDiskFloorGB = 80
        try FileManager.default.createDirectory(atPath: root + "/extra", withIntermediateDirectories: true)
        settings.addRoot(root + "/extra", kind: .checkouts)
        settings.roots.removeAll { $0.kind == .caches }
        let reread = DiskSettings(suiteName: suite, standardRoots: standard)
        XCTAssertTrue(reread.rules.paused)
        XCTAssertEqual(reread.rules.lowDiskFloorGB, 80)
        XCTAssertEqual(reread.roots.map(\.path), [root + "/worktrees", root + "/extra"])
    }

    /// A run with nothing to do is the signal check and a plan: under 50 ms CPU.
    func testARunWithNothingToDoIsCheap() throws {
        for index in 0..<40 { _ = try dirtyCheckoutWithTarget("w\(index)", bytes: 4_096) }
        let scan = scanner()
        scan.tick(budget: 120)
        let cost = DiskScanMeasurementTests.cost {
            _ = DiskCleaningRun.run(
                scanner: scan, roots: roots, rules: DiskCleaningRules(), actions: actions(), volume: { nil },
                now: Date())
        }
        print("DISK-MEASURE autoclean-idle rows=\(scan.items().count) cpu=\(cost.cpu)s wall=\(cost.wall)s")
        XCTAssertLessThan(cost.cpu, 0.05)
    }

    // MARK: Helpers

    private func url(_ path: String) throws -> URL {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        return URL(fileURLWithPath: path)
    }

    private func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: try url(path))
    }
}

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

    private func actions() -> DiskActions {
        DiskActions(
            home: root + "/home", git: DiskGit(run: DiskActionsTests.gitRun), mergedPulls: { _, _ in nil },
            owners: { _, _ in [] }, pathDirectories: [],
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

    private func run(_ rules: DiskCleaningRules, now: Date, volume: @escaping () -> DiskVolume? = { nil })
        -> DiskCleaningRun.Result
    {
        let scan = scanner()
        scan.tick(budget: 60)
        return DiskCleaningRun.run(
            scanner: scan, roots: roots, rules: rules, actions: actions(), volume: volume, now: now)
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
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: older)
        for signal in ["/target", "/target/CACHEDIR.TAG", "/.git/index", "/.git/HEAD", "/.git/logs/HEAD"] {
            try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: older + signal)
        }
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

    @MainActor
    func testSettingsPersistAndApplyAtOnce() throws {
        let suite = "disk-cleaning-tests-\(getpid())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for folder in ["/worktrees", "/T"] {
            try FileManager.default.createDirectory(atPath: root + folder, withIntermediateDirectories: true)
        }
        let standard = roots.roots
        let settings = DiskSettings(defaults: defaults, standardRoots: standard)
        XCTAssertEqual(settings.rules, DiskCleaningRules())
        settings.rules.paused = true
        settings.rules.lowDiskFloorGB = 80
        try FileManager.default.createDirectory(atPath: root + "/extra", withIntermediateDirectories: true)
        settings.addRoot(root + "/extra", kind: .checkouts)
        settings.roots.removeAll { $0.kind == .caches }
        let reread = DiskSettings(defaults: defaults, standardRoots: standard)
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

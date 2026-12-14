import Darwin
import XCTest

@testable import TcrBarCore

/// A sizer that records every path it is asked to walk.
final class CountingSizer: DirectorySizer, @unchecked Sendable {
    private let lock = NSLock()
    private var walked: [String] = []
    let inner = BulkAttributeSizer()

    func measure(path: String, role: DiskPartRole, shallow: Bool, isCancelled: () -> Bool) throws -> DiskUsage
    {
        lock.lock()
        walked.append(path)
        lock.unlock()
        return try inner.measure(path: path, role: role, shallow: shallow, isCancelled: isCancelled)
    }

    func take() -> [String] {
        lock.lock()
        defer {
            walked = []
            lock.unlock()
        }
        return walked
    }
}

/// The scanner end to end on a temp tree: a worktree root holding a real git
/// checkout, and a cache root. FSEvents history is the real volume's.
final class DiskScannerTests: XCTestCase {
    private var root = ""

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-scanner-\(getpid())-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(DiskSizerTests.realpath(base.path))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    /// A checkout with tracked source, an ignored cargo target, a SwiftPM
    /// build folder beside a tracked manifest, and an untracked scratch folder.
    private func makeCheckout(_ path: String) throws {
        try write(path + "/Cargo.toml", bytes: 50)
        try write(path + "/src/main.rs", bytes: 4_000)
        try write(path + "/apps/macos/Package.swift", bytes: 300)
        try write(path + "/.gitignore", bytes: 0, text: "target/\n.build/\nscratch/\n")
        try git(path, "init", "-q", "-b", "main")
        try git(path, "add", "-A")
        try git(path, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init")
        try write(path + "/target/CACHEDIR.TAG", bytes: 10)
        try write(path + "/target/debug/big", bytes: 2 << 20)
        try write(path + "/apps/macos/.build/debug/obj.o", bytes: 1 << 20)
        try write(path + "/scratch/notes.txt", bytes: 1_000)
    }

    func testTheWalkPlanCoversBuildOutputAndUntrackedEntriesNeverTrackedSource() throws {
        let checkout = root + "/repo"
        try makeCheckout(checkout)
        let index = try GitIndexReader.read(checkout: checkout)
        let plan = DiskScanner.walkPlan(checkout: checkout, index: index)
        let byPath = Dictionary(uniqueKeysWithValues: plan.map { ($0.0, $0.1) })
        XCTAssertEqual(
            Set(byPath.keys), [checkout + "/target", checkout + "/scratch", checkout + "/apps/macos/.build"])
        XCTAssertEqual(byPath[checkout + "/target"], .cargo)
        XCTAssertEqual(byPath[checkout + "/apps/macos/.build"], .swiftpm)
        XCTAssertEqual(byPath[checkout + "/scratch"], .some(nil), "untracked source is walked as source")
    }

    /// First pass walks the plan; a second with nothing changed walks nothing;
    /// a change inside `target/` re-walks `target/` and nothing else.
    func testOnlyWhatChangedIsWalkedAgain() throws {
        let worktrees = root + "/worktrees"
        try makeCheckout(worktrees + "/repo")
        try write(root + "/caches/Thing/blob", bytes: 1 << 20)
        let sizer = CountingSizer()
        let cache = DiskScanCache(url: URL(fileURLWithPath: root + "/state/disk.json"))
        let roots = DiskRoots(roots: [
            DiskRoot(kind: .worktrees, path: worktrees), DiskRoot(kind: .caches, path: root + "/caches"),
        ])
        let scanner = DiskScanner(roots: roots, sizer: sizer, cache: cache) { _, _ in }
        scanner.tick(budget: 60)
        let first = Set(sizer.take())
        XCTAssertEqual(
            first,
            [
                worktrees + "/repo/target", worktrees + "/repo/scratch",
                worktrees + "/repo/apps/macos/.build",
                root + "/caches/Thing",
            ])
        let repo = try XCTUnwrap(scanner.items().first { $0.ref.name == "repo" })
        XCTAssertEqual(
            repo.sourceEstimate, 4_375,
            "the source estimate is the index's tracked sizes (.gitignore is 25 bytes)")
        XCTAssertGreaterThanOrEqual(repo.usage?.allocated ?? 0, 3 << 20)
        XCTAssertEqual(repo.pendingParts, 0)
        XCTAssertNotNil(cache.load(), "nothing was saved")

        // A fresh scanner from the cache: the restart case.
        let again = DiskScanner(roots: roots, sizer: sizer, cache: cache) { _, _ in }
        again.tick(budget: 60)
        XCTAssertEqual(sizer.take(), [], "an unchanged tree was walked again")

        try write(worktrees + "/repo/target/debug/new", bytes: 1 << 20)
        try write(worktrees + "/repo/src/edit.rs", bytes: 10)
        // The newest events reach a history reader seconds late; a pass that
        // misses them keeps its mark and sees them on the next one.
        var walked: [String] = []
        for _ in 0..<30 where walked.isEmpty {
            sleep(1)
            again.tick(budget: 60)
            walked = sizer.take()
        }
        XCTAssertEqual(
            walked, [worktrees + "/repo/target"], "a change in target/ re-walked more than target/")
    }

    func testAMissingCacheRescansEverythingAndAForeignMarkToo() throws {
        let changes = DiskEvents.replay(roots: [root], since: nil)
        XCTAssertEqual(changes.rescanRoots, [root])
        let foreign = DiskEventMark(eventID: 1, volumeUUID: "00000000-0000-0000-0000-000000000000")
        XCTAssertEqual(DiskEvents.replay(roots: [root], since: foreign).rescanRoots, [root])
    }

    func testHistoryReplayNamesTheDirectoryThatChanged() throws {
        let watched = root + "/w"
        try write(watched + "/sub/a", bytes: 1)
        let mark = try XCTUnwrap(DiskEvents.currentMark(for: root))
        sleep(1)
        try write(watched + "/sub/b", bytes: 1)
        var changes = DiskChanges()
        for _ in 0..<30 where !changes.paths.contains(watched + "/sub") {
            sleep(1)
            changes = DiskEvents.replay(roots: [watched], since: mark)
        }
        XCTAssertTrue(changes.paths.contains(watched + "/sub"), "\(changes.paths)")
        XCTAssertTrue(changes.rescanRoots.isEmpty)
        XCTAssertGreaterThan(changes.mark?.eventID ?? 0, mark.eventID)
    }

    func testTheLiveStreamDeliversWhileHeldAndStopsCleanly() throws {
        let watched = root + "/live"
        try write(watched + "/x", bytes: 1)
        let mark = try XCTUnwrap(DiskEvents.currentMark(for: root))
        let delivered = expectation(description: "batch")
        delivered.assertForOverFulfill = false
        let stream = try XCTUnwrap(
            DiskLiveStream(roots: [watched], since: mark, latency: 0.2) { batch in
                if batch.paths.contains(watched) { delivered.fulfill() }
            })
        try write(watched + "/y", bytes: 1)
        wait(for: [delivered], timeout: 10)
        let end = try XCTUnwrap(stream.stop())
        XCTAssertGreaterThanOrEqual(end.eventID, mark.eventID)
        XCTAssertNil(stream.stop(), "a second stop found a stream still running")
    }

    func testMeasuringExactlyIncludesTrackedSource() throws {
        let checkout = root + "/repo"
        try makeCheckout(checkout)
        let scanner = DiskScanner(
            roots: DiskRoots(roots: []), cache: DiskScanCache(url: URL(fileURLWithPath: root + "/c.json"))
        ) { _, _ in }
        let exact = try scanner.measureExactly(DiskItemRef(path: checkout, kind: .worktrees, name: "repo"))
        XCTAssertGreaterThanOrEqual(exact.allocated, (3 << 20) + 4_000)
        XCTAssertGreaterThan(exact.freed, 3 << 20)
    }

    // MARK: Helpers

    private func write(_ path: String, bytes: Int, text: String? = nil) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, bytes) }
        try (text.map { Data($0.utf8) } ?? data).write(to: URL(fileURLWithPath: path))
    }

    private func git(_ repo: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repo] + arguments
        process.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "HOME": root]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments) failed")
    }
}

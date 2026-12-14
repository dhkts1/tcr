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

/// The scanner on temp trees: a worktree root holding a real git checkout,
/// and a cache root. Change handling is driven with synthetic FSEvents
/// changes (`ingest`), so it is tested without waiting on fseventsd; the
/// stream itself has its own tests below.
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

    /// Tracked source, an ignored cargo target, a SwiftPM build folder beside
    /// a tracked manifest, an untracked scratch folder, and a nested repository.
    private func makeCheckout(_ path: String) throws {
        try write(path + "/Cargo.toml", bytes: 50)
        try write(path + "/src/main.rs", bytes: 4_000)
        try write(path + "/apps/macos/Package.swift", bytes: 300)
        try write(path + "/.gitignore", bytes: 0, text: "target/\n.build/\nscratch/\nvendor/\n")
        try git(path, "init", "-q", "-b", "main")
        try git(path, "add", "-A")
        try git(path, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init")
        try write(path + "/target/CACHEDIR.TAG", bytes: 10)
        try write(path + "/target/debug/big", bytes: 2 << 20)
        try write(path + "/apps/macos/.build/debug/obj.o", bytes: 1 << 20)
        try write(path + "/scratch/notes.txt", bytes: 1_000)
        try write(path + "/vendor/.git/HEAD", bytes: 0, text: "ref: refs/heads/main\n")
    }

    private func scanner(_ sizer: DirectorySizer, settle: TimeInterval = DiskScanner.defaultSettle)
        -> DiskScanner
    {
        DiskScanner(
            roots: DiskRoots(roots: [
                DiskRoot(kind: .worktrees, path: root + "/worktrees"),
                DiskRoot(kind: .caches, path: root + "/caches"),
            ]),
            sizer: sizer, cache: DiskScanCache(url: URL(fileURLWithPath: root + "/state/disk.json")),
            settle: settle
        ) { _, _ in }
    }

    func testTheWalkPlanCoversBuildOutputUntrackedEntriesAndPacksNeverTrackedSource() throws {
        let checkout = root + "/repo"
        try makeCheckout(checkout)
        let plan = DiskScanner.walkPlan(
            checkout: checkout, index: try GitIndexReader.read(checkout: checkout))
        XCTAssertEqual(plan.nested, ["vendor"], "the nested repository was not reported as its own row")
        let byPath = Dictionary(uniqueKeysWithValues: plan.parts.map { ($0.path, $0) })
        XCTAssertEqual(
            Set(byPath.keys),
            [
                checkout + "/target", checkout + "/scratch", checkout + "/apps/macos/.build",
                checkout + "/.git",
                checkout + "/.git/objects/pack",
            ], "tracked src/ or the nested vendor/ repository was planned")
        XCTAssertEqual(byPath[checkout + "/target"]?.build, .cargo)
        XCTAssertEqual(byPath[checkout + "/apps/macos/.build"]?.build, .swiftpm)
        XCTAssertNil(byPath[checkout + "/scratch"]?.build, "untracked source is walked as source")
        XCTAssertEqual(byPath[checkout + "/.git"]?.role, .git)
    }

    /// First pass walks the plan; a fresh scanner from the cache walks nothing;
    /// a change in `target/` re-walks `target/` only, and only once it settled.
    func testOnlyWhatChangedIsWalkedAgainAndOnlyOnceItSettled() throws {
        let repo = root + "/worktrees/repo"
        try makeCheckout(repo)
        try write(root + "/caches/Thing/blob", bytes: 1 << 20)
        let sizer = CountingSizer()
        let first = scanner(sizer)
        first.tick(budget: 60)
        XCTAssertEqual(
            Set(sizer.take()),
            [
                repo + "/target", repo + "/scratch", repo + "/apps/macos/.build", repo + "/.git",
                repo + "/.git/objects/pack", root + "/caches/Thing", repo + "/vendor/.git",
            ], "the nested vendor/ repository is walked as its own row, at its .git only")
        let row = try XCTUnwrap(first.items().first { $0.ref.name == "repo" })
        XCTAssertEqual(row.sourceEstimate, 4_383, "the index's tracked sizes (.gitignore is 33 bytes)")
        XCTAssertGreaterThanOrEqual(row.usage?.allocated ?? 0, 3 << 20)
        XCTAssertEqual(row.pendingParts, 0)
        XCTAssertTrue(
            first.items().contains { $0.ref.path == repo + "/vendor" }, "the nested repository is no row")

        let settled = scanner(sizer)
        settled.tick(budget: 60)
        XCTAssertEqual(sizer.take(), [], "an unchanged tree was walked again")

        try write(repo + "/target/debug/new", bytes: 1 << 20)
        settled.ingest(DiskChanges(paths: [repo + "/target/debug", repo + "/src"]))
        settled.tick(budget: 60)
        XCTAssertEqual(sizer.take(), [], "a build-output part was re-walked while it was still changing")

        let quick = scanner(sizer, settle: 0)
        quick.ingest(DiskChanges(paths: [repo + "/target/debug", repo + "/src"]))
        quick.tick(budget: 60)
        // Only the repo's parts: real FSEvents for the fixture's own writes may
        // arrive late and legitimately re-walk the cache row too.
        XCTAssertEqual(
            sizer.take().filter { $0.hasPrefix(repo) }, [repo + "/target"],
            "a change in target/ re-walked more than target/")
    }

    /// pnpm-style: every file is a hard link into a store outside the
    /// checkout. Sampled, not walked; events inside do nothing; a new
    /// lockfile re-measures it.
    func testADependencyFolderFromAPackageCacheIsSampledAndFollowsItsLockfile() throws {
        let repo = root + "/worktrees/web"
        try write(repo + "/package.json", bytes: 20)
        try write(repo + "/pnpm-lock.yaml", bytes: 20)
        try git(repo, "init", "-q", "-b", "main")
        try git(repo, "add", "-A")
        try git(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init")
        for index in 0..<40 {
            let store = root + "/store/pkg\(index)/index.js"
            try write(store, bytes: 64 * 1024)
            try FileManager.default.createDirectory(
                atPath: repo + "/node_modules/pkg\(index)", withIntermediateDirectories: true)
            try FileManager.default.linkItem(
                atPath: store, toPath: repo + "/node_modules/pkg\(index)/index.js")
        }
        let sizer = CountingSizer()
        let scan = scanner(sizer, settle: 0)
        scan.tick(budget: 60)
        XCTAssertTrue(sizer.take().contains(repo + "/node_modules"))
        let output = try XCTUnwrap(
            scan.items().first { $0.ref.name == "web" }?.usage?.buildOutputs.first { $0.kind == .node })
        XCTAssertEqual(output.fromPackageCache, true, "a hard-linked install was walked as real copies")
        XCTAssertEqual(output.allocated, 0)

        scan.ingest(DiskChanges(paths: [repo + "/node_modules/pkg3"]))
        scan.tick(budget: 60)
        XCTAssertEqual(sizer.take(), [], "an event inside a sampled folder re-measured it")

        let later = Date().addingTimeInterval(5)
        try FileManager.default.setAttributes(
            [.modificationDate: later], ofItemAtPath: repo + "/pnpm-lock.yaml")
        scan.ingest(DiskChanges(paths: [repo]))
        scan.tick(budget: 60)
        XCTAssertEqual(sizer.take(), [repo + "/node_modules"], "a new lockfile did not re-measure the folder")
    }

    func testARealCopyInstallIsWalked() throws {
        let item = root + "/plainnode"
        for index in 0..<20 { try write(item + "/node_modules/p\(index)/x.js", bytes: 8192) }
        let usage = try BulkAttributeSizer().measure(
            path: item, role: .source, shallow: false, isCancelled: { false })
        let output = try XCTUnwrap(usage.buildOutputs.first)
        XCTAssertNil(output.fromPackageCache)
        XCTAssertGreaterThanOrEqual(output.allocated, 20 * 8192)
    }

    func testAWalkStopsAtItsEntryLimitAndSaysAtLeast() throws {
        let item = root + "/many"
        for index in 0..<300 { try write(item + "/f\(index)", bytes: 4096) }
        let capped = try BulkAttributeSizer(entryLimit: 100).measure(
            path: item, role: .source, shallow: false, isCancelled: { false })
        XCTAssertTrue(capped.truncated)
        XCTAssertLessThan(capped.counts.files, 300)
        let whole = try BulkAttributeSizer().measure(
            path: item, role: .source, shallow: false, isCancelled: { false })
        XCTAssertFalse(whole.truncated)
        XCTAssertEqual(whole.counts.files, 300)
    }

    func testANestedRepositoryStopsTheWalk() throws {
        let item = root + "/outer"
        try write(item + "/a.txt", bytes: 10)
        try write(item + "/libs/inner/.git/HEAD", bytes: 10)
        try write(item + "/libs/inner/big.bin", bytes: 4 << 20)
        let usage = try BulkAttributeSizer().measure(
            path: item, role: .source, shallow: false, isCancelled: { false })
        XCTAssertEqual(usage.nestedRepos, ["libs/inner"])
        XCTAssertLessThan(usage.allocated, 1 << 20, "the nested repository was walked from outside")
    }

    func testTheCacheIsCompact() throws {
        let repo = root + "/worktrees/repo"
        try makeCheckout(repo)
        let scan = scanner(BulkAttributeSizer())
        scan.tick(budget: 60)
        let bytes = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: root + "/state/disk.json")[.size] as? NSNumber
        ).intValue
        XCTAssertLessThan(
            bytes / max(scan.items().count, 1), 1_500, "\(bytes) bytes for \(scan.items().count) rows")
        let reloaded = scanner(BulkAttributeSizer()).items()
        XCTAssertEqual(
            reloaded.map(\.displaySize), scan.items().map(\.displaySize), "sizes did not survive a reload")
        XCTAssertEqual(
            reloaded.map(\.usage), scan.items().map(\.usage), "the compact coding does not round-trip")
    }

    func testMeasuringExactlyIncludesTrackedSource() throws {
        let checkout = root + "/repo"
        try makeCheckout(checkout)
        let exact = try scanner(BulkAttributeSizer()).measureExactly(
            DiskItemRef(path: checkout, kind: .worktrees, name: "repo"))
        XCTAssertGreaterThanOrEqual(exact.allocated, (3 << 20) + 4_000)
        XCTAssertGreaterThan(exact.freed, 3 << 20)
    }

    // MARK: FSEvents

    func testAMissingMarkRescansEverythingAndAForeignMarkToo() throws {
        XCTAssertEqual(DiskEvents.replay(roots: [root], since: nil).rescanRoots, [root])
        let foreign = DiskEventMark(eventID: 1, volumeUUID: "00000000-0000-0000-0000-000000000000")
        XCTAssertEqual(DiskEvents.replay(roots: [root], since: foreign).rescanRoots, [root])
    }

    /// The newest events reach a history reader seconds late (measured), so
    /// this polls; a pass that misses them keeps its mark and sees them next.
    func testHistoryReplayNamesTheDirectoryThatChanged() throws {
        let watched = root + "/w"
        try write(watched + "/sub/a", bytes: 1)
        let mark = try XCTUnwrap(DiskEvents.currentMark(for: root))
        try write(watched + "/sub/b", bytes: 1)
        var changes = DiskChanges()
        for _ in 0..<30 where !changes.paths.contains(watched + "/sub") {
            sleep(1)
            changes = DiskEvents.replay(roots: [watched], since: mark)
        }
        XCTAssertTrue(changes.paths.contains(watched + "/sub"), "\(changes.paths)")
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
        wait(for: [delivered], timeout: 30)
        let end = try XCTUnwrap(stream.stop())
        XCTAssertGreaterThanOrEqual(end.eventID, mark.eventID)
        XCTAssertNil(stream.stop(), "a second stop found a stream still running")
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

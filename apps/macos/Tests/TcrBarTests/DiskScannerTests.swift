import Darwin
import XCTest

@testable import TcrBarCore

/// A size function that records every path it is asked about.
final class CountingSize: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []

    func size(_ path: String) -> (bytes: Int64, method: DiskDirStats.Method)? {
        lock.lock()
        asked.append(path)
        lock.unlock()
        return DiskDirStats.size(of: path)
    }

    func take() -> Set<String> {
        lock.lock()
        defer {
            asked = []
            lock.unlock()
        }
        return Set(asked)
    }
}

/// The scanner on temp trees: a worktree root holding a real git checkout,
/// and a cache root. Live changes are fed through `ingest`, so their handling
/// is tested without waiting on fseventsd.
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
    /// a tracked manifest, and an untracked nested repository.
    private func makeCheckout(_ path: String) throws {
        try write(path + "/Cargo.toml", bytes: 50)
        try write(path + "/src/main.rs", bytes: 4_000)
        try write(path + "/apps/macos/Package.swift", bytes: 300)
        try write(path + "/.gitignore", bytes: 0, text: "target/\n.build/\nvendor/\n")
        try git(path, "init", "-q", "-b", "main")
        try git(path, "add", "-A")
        try git(path, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init")
        try write(path + "/target/CACHEDIR.TAG", bytes: 10)
        try write(path + "/target/debug/big", bytes: 2 << 20)
        try write(path + "/apps/macos/.build/debug/obj.o", bytes: 1 << 20)
        try write(path + "/vendor/.git/HEAD", bytes: 0, text: "ref: refs/heads/main\n")
        try write(path + "/vendor/lib.rs", bytes: 1 << 20)
    }

    private func scanner(
        _ counting: CountingSize, settle: TimeInterval = 0, maxAge: TimeInterval = 86_400,
        floor: Int64 = DiskScanner.defaultFloor,
        probe: @escaping (String) -> Int64? = { DiskDirStats.read($0)?.bytes }
    ) -> DiskScanner {
        DiskScanner(
            roots: DiskRoots(roots: [
                DiskRoot(kind: .worktrees, path: root + "/worktrees"),
                DiskRoot(kind: .caches, path: root + "/caches", patterns: DiskLeftoverPattern.temp),
            ]),
            cache: DiskScanCache(url: URL(fileURLWithPath: root + "/state/disk-sizes.json")),
            size: counting.size, probe: probe, floor: floor, settle: settle, maxAge: maxAge
        ) { _, _ in }
    }

    func testBuildFoldersAreFoundWithoutWalkingAndNestedRepositoriesReported() throws {
        let checkout = root + "/repo"
        try makeCheckout(checkout)
        let plan = DiskScanner.buildFolders(
            checkout: checkout, index: try GitIndexReader.read(checkout: checkout))
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: plan.folders.map { ($0.0, $0.1) }),
            [checkout + "/target": .cargo, checkout + "/apps/macos/.build": .swiftpm])
        XCTAssertEqual(plan.nested, ["vendor"])
    }

    /// First tick reads each row whole (less a nested repository, its own
    /// row), each build folder for the breakdown, and the cache root's
    /// "other" once; a fresh scanner from the cache sizes nothing; a moved
    /// signal re-sizes that row only.
    func testOnlyARowWhoseSignalMovedIsSizedAgain() throws {
        let repo = root + "/worktrees/repo"
        try makeCheckout(repo)
        try write(root + "/caches/Thing/blob", bytes: 1 << 20)
        let counting = CountingSize()
        let first = scanner(counting)
        first.tick(budget: 60)
        XCTAssertEqual(
            counting.take(),
            [repo, repo + "/vendor", repo + "/target", repo + "/apps/macos/.build", root + "/caches"],
            "the row is one whole-folder call, its nested repository comes off it, each build folder is one"
                + " call for the breakdown; the cache root's other row is one call on the root")
        let row = try XCTUnwrap(first.items().first { $0.ref.path == repo })
        XCTAssertEqual(row.method, .dirStats)
        XCTAssertGreaterThanOrEqual(row.size ?? 0, 3 << 20)
        XCTAssertLessThan(row.size ?? 0, 4 << 20, "the nested repository's MiB was counted in its parent too")
        XCTAssertEqual(row.sourceEstimate, 4_374, "the index's tracked sizes (.gitignore is 24 bytes)")
        XCTAssertEqual(row.buildOutputs.map(\.relativePath), ["target", "apps/macos/.build"])
        XCTAssertTrue(
            first.items().contains { $0.ref.path == repo + "/vendor" }, "the nested repository is no row")

        let again = scanner(counting)
        again.tick(budget: 60)
        XCTAssertEqual(counting.take(), [], "an unchanged tree was sized again")

        // A build writes into target/: its folder's mtime is a signal.
        let later = Date().addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: repo + "/target")
        again.tick(budget: 60)
        XCTAssertEqual(
            counting.take(), [repo, repo + "/vendor", repo + "/target", repo + "/apps/macos/.build"])
    }

    /// A dependency folder two levels inside tracked folders is found and
    /// counted: the row is the whole folder's reading, so a `.venv` in
    /// `tools/py/` is in it, and in the breakdown.
    func testARowCountsADependencyFolderDeepInsideTrackedFolders() throws {
        let repo = root + "/worktrees/repo"
        try makeCheckout(repo)
        try write(repo + "/tools/py/main.py", bytes: 100)
        try git(repo, "add", "tools/py/main.py")
        try git(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "py")
        try write(repo + "/tools/py/.venv/pyvenv.cfg", bytes: 0, text: "home = /usr/bin\n")
        try write(repo + "/tools/py/.venv/lib/big.so", bytes: 4 << 20)
        let scan = scanner(CountingSize())
        scan.tick(budget: 60)
        let row = try XCTUnwrap(scan.items().first { $0.ref.path == repo })
        let venv = try XCTUnwrap(row.buildOutputs.first { $0.relativePath == "tools/py/.venv" })
        XCTAssertEqual(venv.kind, .venv)
        XCTAssertGreaterThanOrEqual(
            row.size ?? 0, (3 << 20) + (4 << 20), "the .venv is not in the row's size")
        XCTAssertLessThan(row.size ?? 0, 8 << 20, "the nested repository's MiB was counted in its parent too")
        let plan = DiskScanner.buildFolders(
            checkout: repo, index: try GitIndexReader.read(checkout: repo), budget: 1)
        XCTAssertFalse(
            plan.folders.contains { $0.0.hasSuffix("/.venv") }, "the folder budget did not bound the search")
    }

    /// A cache root's "other": the root in one call, then its entries in
    /// name order until what is left is under the floor. A floor-sized entry
    /// is lifted out as its own row; a pattern's row is subtracted.
    func testOtherLiftsAFloorSizedEntryAndStopsReadingEarly() throws {
        try write(root + "/caches/a-big/blob", bytes: 3 << 20)
        for name in ["b", "c", "d", "e"] { try write(root + "/caches/\(name)/x", bytes: 8_192) }
        try write(root + "/caches/playwright-artifacts-x1Y2z3/blob", bytes: 2 << 20)
        let probed = CountingSize()
        let scan = scanner(CountingSize(), floor: 1 << 20) { probed.size($0)?.bytes }
        scan.tick(budget: 60)
        let rows = Dictionary(uniqueKeysWithValues: scan.items().map { ($0.ref.name, $0) })
        XCTAssertEqual(Set(rows.keys), ["Playwright artifacts", "a-big", "other"])
        XCTAssertEqual(
            probed.take(), [root + "/caches/a-big"], "entries were read after nothing floor-sized was left")
        XCTAssertGreaterThanOrEqual(rows["a-big"]?.size ?? 0, 3 << 20)
        let other = try XCTUnwrap(rows["other"]?.size)
        XCTAssertGreaterThan(other, 0)
        XCTAssertLessThan(other, 1 << 20, "the lifted entry or the pattern's row was counted in other too")
        let again = scanner(CountingSize(), floor: 1 << 20) { probed.size($0)?.bytes }
        XCTAssertEqual(
            Set(again.items().map(\.ref.name)), Set(rows.keys), "the lifted row did not survive a reload")
    }

    /// A cache folder's mtime moves all day and its size is only shown, so a
    /// moved mtime does not re-read it; a leftover pattern that gains a member
    /// is re-read, since it is acted on.
    func testACacheFoldersMtimeIsNoReasonToReadItAgainButALeftoversIs() throws {
        try write(root + "/caches/Tool/blob", bytes: 3 << 20)
        try write(root + "/caches/playwright-artifacts-aB1cD2/x", bytes: 4_096)
        let counting = CountingSize()
        scanner(counting, floor: 1 << 20).tick(budget: 60)
        XCTAssertTrue(counting.take().contains(root + "/caches/playwright-artifacts-aB1cD2"))
        let later = Date().addingTimeInterval(5)
        for folder in ["/caches/Tool", "/caches"] {
            try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: root + folder)
        }
        scanner(counting, floor: 1 << 20).tick(budget: 60)
        XCTAssertEqual(counting.take(), [], "a cache folder was read again for a moved mtime")
        try write(root + "/caches/playwright-artifacts-eF3gH4/x", bytes: 4_096)
        scanner(counting, floor: 1 << 20).tick(budget: 60)
        XCTAssertTrue(
            counting.take().contains(root + "/caches/playwright-artifacts-eF3gH4"),
            "a leftover pattern that gained a member was not read again")
    }

    /// Closing the tab stops a row between its kernel calls and saves nothing
    /// half-sized: the closed tab runs nothing.
    func testClosingStopsARowInFlightAndKeepsNoHalfSize() throws {
        let repo = root + "/worktrees/repo"
        try makeCheckout(repo)
        let started = DispatchSemaphore(value: 0)
        let asked = CountingSize()
        let slow: DiskScanner.Sizer = { path in
            _ = asked.size(path)
            started.signal()
            usleep(300_000)
            return (1, .dirStats)
        }
        let scan = DiskScanner(
            roots: DiskRoots(roots: [DiskRoot(kind: .worktrees, path: root + "/worktrees")]),
            cache: DiskScanCache(url: URL(fileURLWithPath: root + "/state/disk-sizes.json")),
            size: slow
        ) { _, _ in }
        scan.open()
        XCTAssertEqual(started.wait(timeout: .now() + 30), .success)
        scan.close()
        usleep(1_000_000)
        XCTAssertEqual(asked.take().count, 1, "the row went on sizing after the close")
        XCTAssertNil(scan.items().first { $0.ref.path == repo }?.size, "a half-sized row was kept")
    }

    /// A worktree root's "other" is never one call on the root (that would size
    /// every checkout in it again): each non-checkout entry is one call.
    func testAWorktreeRootsOtherSumsItsEntriesWithoutReadingTheRoot() throws {
        try makeCheckout(root + "/worktrees/repo")
        try write(root + "/worktrees/scratch.target/x", bytes: 64 * 1024)
        let counting = CountingSize()
        let probed = CountingSize()
        let scan = scanner(counting) { probed.size($0)?.bytes }
        scan.tick(budget: 60)
        XCTAssertFalse(counting.take().contains(root + "/worktrees"), "the worktree root was sized whole")
        XCTAssertEqual(probed.take(), [root + "/worktrees/scratch.target"])
        let other = try XCTUnwrap(scan.items().first { $0.ref.path == root + "/worktrees" })
        XCTAssertGreaterThanOrEqual(other.size ?? 0, 64 * 1024)
    }

    /// An edit to a tracked file moves no signal until git sees it; the age
    /// cap still re-sizes every row eventually.
    func testAnOldSizeIsReadAgainAfterTheAgeCap() throws {
        try write(root + "/caches/Thing/blob", bytes: 1 << 20)
        let counting = CountingSize()
        scanner(counting).tick(budget: 60)
        XCTAssertEqual(counting.take(), [root + "/caches"])
        scanner(counting, maxAge: -1).tick(budget: 60)
        XCTAssertEqual(counting.take(), [root + "/caches"], "a size past its age cap was trusted")
    }

    /// A row the live stream names while it is being written to waits until
    /// it has been quiet for the settle time.
    func testALiveChangeWaitsUntilTheRowSettles() throws {
        try write(root + "/caches/Thing/blob", bytes: 1 << 20)
        let counting = CountingSize()
        let busy = scanner(counting, settle: 3_600)
        busy.tick(budget: 60)
        _ = counting.take()
        busy.ingest(DiskChanges(paths: [root + "/caches/Thing"]))
        busy.tick(budget: 60)
        XCTAssertEqual(counting.take(), [], "a row was re-sized while it was still changing")
        let calm = scanner(counting, settle: 0)
        calm.ingest(DiskChanges(paths: [root + "/caches/Thing"]))
        calm.tick(budget: 60)
        XCTAssertEqual(counting.take(), [root + "/caches"])
    }

    /// When the kernel call refuses, the walk sizes the row and says so.
    func testARefusedCallFallsBackToTheWalkAndIsLabelled() throws {
        try write(root + "/caches/Thing/blob", bytes: 1 << 20)
        let refused = DiskDirStats.size(of: root + "/caches/Thing", reader: { _ in nil })
        XCTAssertEqual(refused?.method, .walk)
        XCTAssertGreaterThanOrEqual(refused?.bytes ?? 0, 1 << 20)
        let capped = DiskDirStats.size(
            of: root + "/caches/Thing", fallback: BulkAttributeSizer(entryLimit: 0), reader: { _ in nil })
        XCTAssertEqual(capped?.method, .walkCapped)
    }

    /// The kernel's answer is the walk's (du's) size.
    func testTheKernelCallMatchesTheWalk() throws {
        let item = root + "/stats"
        for index in 0..<50 { try write(item + "/d\(index % 5)/f\(index)", bytes: 10_000 + index) }
        let reading = try XCTUnwrap(DiskDirStats.read(item), "fsctl dir stats refused on the temp volume")
        let walked = try BulkAttributeSizer().measure(
            path: item, role: .source, shallow: false, isCancelled: { false })
        XCTAssertEqual(reading.bytes, walked.allocated)
        XCTAssertEqual(reading.descendants, 55)
    }

    func testAPackageCacheInstallIsFlaggedNotWalked() throws {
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
        let scan = scanner(CountingSize())
        scan.tick(budget: 60)
        let output = try XCTUnwrap(scan.items().first { $0.ref.path == repo }?.buildOutputs.first)
        XCTAssertEqual(output.kind, .node)
        XCTAssertEqual(output.fromPackageCache, true, "a hard-linked install was taken for real copies")
    }

    func testTheCacheIsSmallAndRoundTrips() throws {
        try makeCheckout(root + "/worktrees/repo")
        for index in 0..<20 { try write(root + "/caches/c\(index)/x", bytes: 100) }
        let scan = scanner(CountingSize())
        scan.tick(budget: 60)
        let bytes = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: root + "/state/disk-sizes.json")[.size] as? NSNumber
        ).intValue
        XCTAssertLessThan(bytes / scan.items().count, 400, "\(bytes) bytes for \(scan.items().count) rows")
        let reloaded = scanner(CountingSize()).items()
        XCTAssertEqual(reloaded.map(\.size), scan.items().map(\.size))
        XCTAssertEqual(reloaded.map(\.buildOutputs), scan.items().map(\.buildOutputs))
    }

    /// Freed is a property of the set: two launch copies of a replaced app
    /// free nothing each and the app once together.
    func testFreedIsMeasuredForTheSetOnDemand() throws {
        try write(root + "/app/A.app/bin", bytes: 8 << 20)
        for index in 0..<2 {
            try FileManager.default.createDirectory(
                atPath: root + "/caches/c\(index)", withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/cp")
            process.arguments = ["-c", "-R", root + "/app/A.app", root + "/caches/c\(index)/"]
            try process.run()
            process.waitUntilExit()
        }
        try FileManager.default.removeItem(atPath: root + "/app")
        let scan = scanner(CountingSize())
        let refs = (0..<2).map { DiskItemRef(path: root + "/caches/c\($0)", kind: .caches, name: "c\($0)") }
        XCTAssertEqual(try scan.measureFreed([refs[0]]).freed, 0)
        XCTAssertEqual(Double(try scan.measureFreed(refs).freed), Double(8 << 20), accuracy: 65_536)
    }

    // MARK: The live stream

    func testTheLiveStreamDeliversWhileHeldAndStopsCleanly() throws {
        let watched = root + "/live"
        try write(watched + "/x", bytes: 1)
        let delivered = expectation(description: "batch")
        delivered.assertForOverFulfill = false
        let stream = try XCTUnwrap(
            DiskLiveStream(roots: [watched], latency: 0.2) { batch in
                if batch.paths.contains(watched) { delivered.fulfill() }
            })
        try write(watched + "/y", bytes: 1)
        wait(for: [delivered], timeout: 30)
        XCTAssertTrue(stream.stop())
        XCTAssertFalse(stream.stop(), "a second stop found a stream still running")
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

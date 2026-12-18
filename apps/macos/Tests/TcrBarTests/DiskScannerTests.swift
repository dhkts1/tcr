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

    /// First tick sizes what the index does not list and the cache root's
    /// "other" once, and never the whole checkout; a fresh scanner from the
    /// cache sizes nothing; a moved signal re-sizes that row only.
    func testOnlyARowWhoseSignalMovedIsSizedAgain() throws {
        let repo = root + "/worktrees/repo"
        try makeCheckout(repo)
        try write(root + "/caches/Thing/blob", bytes: 1 << 20)
        let counting = CountingSize()
        let first = scanner(counting)
        first.tick(budget: 60)
        XCTAssertEqual(
            counting.take(),
            [
                repo + "/target", repo + "/.git", repo + "/apps/macos/.build", repo + "/vendor/.git",
                root + "/caches",
            ],
            "tracked source (src, apps) is the index's estimate, never sized, nor is the whole checkout; the"
                + " nested repository is its own row; the cache root's other row is one call on the root")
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
            counting.take(), [repo + "/target", repo + "/.git", repo + "/apps/macos/.build"])
    }

    /// A dependency folder two levels inside tracked folders, beside a
    /// tracked manifest, is found and listed, never walked by a background
    /// pass: real copies read "sized when you measure" and the row "at
    /// least". One beside no manifest is not looked for.
    func testADeepDependencyFolderIsFoundButNeverWalkedInTheBackground() throws {
        let repo = root + "/worktrees/repo"
        try makeCheckout(repo)
        try write(repo + "/tools/py/pyproject.toml", bytes: 0, text: "[project]\n")
        try write(repo + "/tools/other/main.py", bytes: 100)
        try git(repo, "add", "tools")
        try git(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "py")
        try write(repo + "/tools/other/.venv/pyvenv.cfg", bytes: 0, text: "home = /usr/bin\n")
        try write(repo + "/tools/py/.venv/pyvenv.cfg", bytes: 0, text: "home = /usr/bin\n")
        try write(repo + "/tools/py/.venv/lib/big.so", bytes: 4 << 20)
        let counting = CountingSize()
        let scan = scanner(counting)
        scan.tick(budget: 60)
        XCTAssertFalse(
            counting.take().contains { $0.hasSuffix("/.venv") }, "a background pass walked a .venv")
        let row = try XCTUnwrap(scan.items().first { $0.ref.path == repo })
        let venv = try XCTUnwrap(row.buildOutputs.first { $0.relativePath == "tools/py/.venv" })
        XCTAssertEqual(venv.kind, .venv)
        XCTAssertEqual(venv.notSized, true)
        XCTAssertEqual(DiskTab.buildLine(venv).detail, "dependencies, sized when you measure")
        XCTAssertTrue(DiskTab.sizeIsAtLeast(row))
        XCTAssertFalse(
            row.buildOutputs.contains { $0.relativePath == "tools/other/.venv" }, "no manifest, no look")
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

    /// A pnpm 10 install, shaped as one is on disk: every package file a full
    /// clone of the store (`cp -c`), each package at
    /// `.pnpm/<pkg>@<v>/node_modules/<pkg>/`, a symlink to it at the top, and
    /// pnpm's own metadata (`.modules.yaml`, `.pnpm/lock.yaml`) as real
    /// private files. The sampler that read breadth-first from the top spent
    /// its folders on `.pnpm`'s empty package folders, met only the metadata
    /// and called the install real copies, so it was walked whole.
    func testAPnpmInstallOfStoreClonesIsFlaggedNotWalked() throws {
        let modules = root + "/repo/node_modules"
        try write(modules + "/.modules.yaml", bytes: 0, text: "layoutVersion: 5\n")
        try write(modules + "/.pnpm/lock.yaml", bytes: 0, text: "lockfileVersion: '9.0'\n")
        for index in 0..<40 {
            let store = root + "/store/files/\(index)/index.js"
            try write(store, bytes: 64 * 1024)
            let package = modules + "/.pnpm/pkg\(index)@1.0.0/node_modules/pkg\(index)"
            try FileManager.default.createDirectory(atPath: package, withIntermediateDirectories: true)
            let cp = Process()
            cp.executableURL = URL(fileURLWithPath: "/bin/cp")
            cp.arguments = ["-c", store, package + "/index.js"]
            try cp.run()
            cp.waitUntilExit()
            XCTAssertEqual(cp.terminationStatus, 0)
            try FileManager.default.createSymbolicLink(
                atPath: modules + "/pkg\(index)",
                withDestinationPath: ".pnpm/pkg\(index)@1.0.0/node_modules/pkg\(index)")
        }
        XCTAssertTrue(
            DiskScanner.isFromPackageCache(modules), "a pnpm install of store clones read as real copies")
        // The same shape with real copies is real.
        let real = root + "/real/node_modules"
        for index in 0..<40 {
            try write(real + "/.pnpm/pkg\(index)@1.0.0/node_modules/pkg\(index)/index.js", bytes: 4096)
        }
        XCTAssertFalse(DiskScanner.isFromPackageCache(real))
    }

    /// A uv venv: scripts in `bin/` and `*.dist-info` written by uv, listed
    /// first, and every package file a clone of uv's cache. It is a package
    /// cache install; the same venv with real package files is not.
    func testAUvVenvOfCacheClonesIsFlaggedThoughItsScriptsAreReal() throws {
        func venv(_ path: String, clones: Bool) throws {
            try write(path + "/pyvenv.cfg", bytes: 0, text: "home = /usr/bin\n")
            for index in 0..<60 { try write(path + "/bin/tool\(index)", bytes: 512) }
            let site = path + "/lib/python3.12/site-packages"
            for index in 0..<40 {
                try write(site + "/pkg\(index)-1.0.dist-info/METADATA", bytes: 512)
                try write(site + "/pkg\(index)-1.0.dist-info/RECORD", bytes: 512)
                let file = site + "/pkg\(index)/__init__.py"
                guard clones else {
                    try write(file, bytes: 4096)
                    continue
                }
                let cached = root + "/uv-cache/\(index)/__init__.py"
                try write(cached, bytes: 64 * 1024)
                try FileManager.default.createDirectory(
                    atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                let cp = Process()
                cp.executableURL = URL(fileURLWithPath: "/bin/cp")
                cp.arguments = ["-c", cached, file]
                try cp.run()
                cp.waitUntilExit()
                XCTAssertEqual(cp.terminationStatus, 0)
            }
        }
        try venv(root + "/uv/.venv", clones: true)
        XCTAssertTrue(
            DiskScanner.isFromPackageCache(root + "/uv/.venv"),
            "a uv venv of cache clones read as real copies")
        try venv(root + "/pip/.venv", clones: false)
        XCTAssertFalse(DiskScanner.isFromPackageCache(root + "/pip/.venv"))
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

    /// The first population sizes only rows with no size yet, a slice at a
    /// time, until every row has one; a stale size waits for an opening.
    func testAFirstPopulationSizesOnlyUnsizedRowsUntilEveryRowHasOne() throws {
        let repo = root + "/worktrees/repo"
        try makeCheckout(repo)
        try write(root + "/caches/Thing/blob", bytes: 1 << 20)
        let counting = CountingSize()
        let first = scanner(counting)
        first.tick(budget: 0, unsizedOnly: true)
        XCTAssertFalse(first.isPopulated())
        first.tick(budget: 60, unsizedOnly: true)
        XCTAssertTrue(
            first.isPopulated(), "\(first.items().filter { $0.size == nil }.map(\.id))")
        _ = counting.take()
        // A moved signal makes a sized row stale: a first population leaves it.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: repo + "/target")
        let again = scanner(counting)
        again.tick(budget: 60, unsizedOnly: true)
        XCTAssertEqual(counting.take(), [], "a first population re-sized a row that had a size")
        again.tick(budget: 60)
        XCTAssertFalse(counting.take().isEmpty, "an ordinary pass did not re-size the stale row")
    }

    /// A row with no size is sized before a stale one, whatever their kinds
    /// and names: a blank waits behind no refresh of a figure already shown.
    func testARowWithNoSizeIsSizedBeforeAStaleOne() throws {
        let old = root + "/worktrees/a-old"
        try makeCheckout(old)
        let counting = CountingSize()
        scanner(counting).tick(budget: 60)
        let new = root + "/worktrees/z-new"
        try makeCheckout(new)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: old + "/target")
        let order = scanner(counting).claimOrder()
        XCTAssertEqual(order.first, new, "\(order)")
        XCTAssertTrue(order.contains(old), "the stale row was not claimed at all: \(order)")
    }

    /// A row whose size cannot be read counts as done for the first
    /// population, which would otherwise run every minute for ever.
    func testAFailedReadEndsTheFirstPopulation() throws {
        try makeCheckout(root + "/worktrees/repo")
        let scan = DiskScanner(
            roots: DiskRoots(roots: [DiskRoot(kind: .worktrees, path: root + "/worktrees")]),
            cache: DiskScanCache(url: URL(fileURLWithPath: root + "/state/sizes.json")),
            size: { _ in nil }, settle: 0, observer: { _, _ in })
        scan.tick(budget: 30, unsizedOnly: true)
        XCTAssertTrue(scan.isPopulated(), "a row that failed to read held the population open")
    }

    /// The progress counts the rows with no size, as the headline does, so
    /// the footer's "to size" is the headline's number.
    func testTheProgressCountsTheRowsWithNoSizeLikeTheHeadline() throws {
        try makeCheckout(root + "/worktrees/one")
        try makeCheckout(root + "/worktrees/two")
        try FileManager.default.createSymbolicLink(
            atPath: root + "/worktrees/link", withDestinationPath: root + "/worktrees/one")
        let scan = DiskScanner(
            roots: DiskRoots(roots: [DiskRoot(kind: .worktrees, path: root + "/worktrees")]),
            cache: DiskScanCache(url: URL(fileURLWithPath: root + "/state/sizes.json")),
            size: { _ in (1_000, .dirStats) }, settle: 0, observer: { _, _ in })
        // Listed, nothing sized: two rows to size, the link not among them.
        let listed = scan.tick(budget: 0)
        XCTAssertEqual(scan.items().count, 3)
        XCTAssertEqual(listed.unsized, 2)
        XCTAssertEqual(listed.unsized, DiskTab.counted(scan.items()).filter { $0.size == nil }.count)
        XCTAssertEqual(scan.tick(budget: 30).unsized, 0)
    }

    /// The app side: the slice runs only with the tab closed and shown in
    /// Settings, every minute while a row has no size and every hour once all
    /// have, never stopping for good (new worktrees keep coming). Read at the
    /// source, since the app target is not linked here.
    func testTheFirstFillRunsClosedTabOnlyAndRearmsForNewRows() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/TcrBar").standardized
        let fill = try String(contentsOf: app.appendingPathComponent("DiskFirstFill.swift"), encoding: .utf8)
        XCTAssertTrue(fill.contains("guard !running, tabs.showsDisk, !DiskController.isOpen else { return }"))
        XCTAssertTrue(fill.contains("scanner.tick(budget: slice, unsizedOnly: true)"))
        XCTAssertFalse(fill.contains("doneKey"), "a done flag stops the fill for good")
        XCTAssertFalse(fill.contains("DiskLiveStream"), "the first fill holds no event stream")
        XCTAssertTrue(
            fill.contains(
                "schedule(every: populated || slices >= Self.maxSlices ? Self.checkInterval : Self.fillInterval)"
            ))
        XCTAssertTrue(fill.contains("static let checkInterval: TimeInterval = 3_600"))
    }

    /// With the tab open, a change on disk reaches its row through the
    /// stream and the 2 s drain, with no call from outside.
    func testAnOpenScannerMarksAChangedRowWithinADrain() throws {
        let repo = root + "/worktrees/repo"
        try makeCheckout(repo)
        let scan = scanner(CountingSize())
        scan.tick(budget: 60)
        scan.open()
        _ = scan.items()
        try write(repo + "/src/new.rs", bytes: 10)
        let deadline = Date().addingTimeInterval(20)
        var marked = false
        while !marked, Date() < deadline {
            usleep(250_000)
            marked = scan.items().first { $0.id == repo }?.changedAt != nil
        }
        scan.close()
        scan.waitUntilStopped()
        XCTAssertTrue(marked, "a change under an open tab never reached its row")
    }

    // MARK: Live events at a busy Mac's rate

    /// 410 rows under 8 roots, as on a real Mac: a worktree root of 400
    /// checkouts beside seven other roots.
    private func busyRoots() throws -> DiskRoots {
        var list = [DiskRoot(kind: .worktrees, path: root + "/worktrees")]
        for n in 0..<7 {
            try FileManager.default.createDirectory(
                atPath: root + "/cache\(n)/tool", withIntermediateDirectories: true)
            list.append(DiskRoot(kind: .caches, path: root + "/cache\(n)"))
        }
        for n in 0..<400 {
            try FileManager.default.createDirectory(
                atPath: root + "/worktrees/wt-\(n)/.git", withIntermediateDirectories: true)
        }
        return DiskRoots(roots: list)
    }

    private func eventPaths(_ count: Int) -> [String] {
        (0..<count).map { n in
            n % 10 == 0
                ? root + "/cache\(n % 7)/tool/blob\(n % 97)"
                : root + "/worktrees/wt-\((n / 10) % 400)/target/debug/deps/x\(n % 53)"
        }
    }

    /// Every event is mapped to its row by byte compares over roots sorted
    /// once: 100,000 events against 410 rows well under 50 ms.
    func testOneHundredThousandEventsMapToTheirRowsUnderFiftyMilliseconds() throws {
        let roots = try busyRoots()
        let paths = eventPaths(100_000)
        XCTAssertEqual(paths.filter { roots.rowPath(for: $0) != nil }.count, 100_000)
        let scan = DiskScanner(
            roots: roots, cache: DiskScanCache(url: URL(fileURLWithPath: root + "/state/sizes.json")),
            size: { _ in (1, .dirStats) }, settle: 0, observer: { _, _ in })
        scan.tick(budget: 0)
        XCTAssertEqual(scan.items().count, 407, "400 checkouts and the 7 cache roots' other rows")
        // The stream's side: 100,000 distinct changed folders in one batch.
        let changes = DiskChanges(paths: Set(paths))
        let start = ProcessInfo.processInfo.systemUptime
        scan.note(changes)
        let mapped = ProcessInfo.processInfo.systemUptime - start
        // The drain, every 2 s: one pass over the rows.
        let drainStart = ProcessInfo.processInfo.systemUptime
        scan.ingest(DiskChanges())
        let drained = ProcessInfo.processInfo.systemUptime - drainStart
        print(
            "DISK-MEASURE note 100k events=\(Int(mapped * 1000)) ms; drain into 407 rows="
                + "\(Int(drained * 1000)) ms")
        XCTAssertLessThan(mapped, 0.05, "100,000 events took \(mapped) s to map")
        // Every row: each checkout, and each cache root's other row.
        XCTAssertEqual(scan.items().filter { $0.changedAt != nil }.count, 407)
    }

    /// The stream's side never waits on the rows, and sizing never waits on
    /// events. With the scanner's queue held busy for 6 s (as a long sizing
    /// step holds it), a million events are still taken in at full speed;
    /// and a sizing pass with a million events noted meanwhile still sizes
    /// every row.
    func testAMillionEventsNeitherWaitOnSizingNorDelayIt() throws {
        let roots = try busyRoots()
        let scan = DiskScanner(
            roots: roots, cache: DiskScanCache(url: URL(fileURLWithPath: root + "/state/sizes.json")),
            size: { path in (Int64(path.utf8.count), .dirStats) }, settle: 0, observer: { _, _ in })
        let paths = DiskChanges(paths: Set(eventPaths(1_000)))
        scan.occupyQueue(for: 6)
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<1_000 { scan.note(paths) }
        let noted = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThan(noted, 5, "a million events waited on the scanner's queue: \(noted) s")
        // Sizing with events arriving: every row is sized in the pass.
        let producer = DispatchQueue(label: "events", qos: .utility)
        producer.async { for _ in 0..<1_000 { scan.note(paths) } }
        let pass = ProcessInfo.processInfo.systemUptime
        scan.tick(budget: 120)
        let sized = ProcessInfo.processInfo.systemUptime - pass
        producer.sync {}
        XCTAssertTrue(scan.isPopulated())
        print(
            "DISK-MEASURE 1M events noted with the queue held: \(Int(noted * 1000)) ms;"
                + " sizing pass of 407 rows with 1M events arriving: \(Int(sized * 1000)) ms")
    }

    /// One stream per scanner however often it is opened, none once closed.
    func testOneStreamWhileOpenAndNoneAfterClose() throws {
        try FileManager.default.createDirectory(
            atPath: root + "/worktrees", withIntermediateDirectories: true)
        let before = DiskLiveStream.active
        let scan = scanner(CountingSize())
        scan.open()
        scan.open()
        _ = scan.items()
        XCTAssertEqual(DiskLiveStream.active - before, 1, "a second open added a stream")
        scan.close()
        _ = scan.items()
        XCTAssertEqual(DiskLiveStream.active - before, 0, "close left a stream running")
        scan.waitUntilStopped()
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

import Darwin
import XCTest

@testable import TcrBarCore

/// Clean on a tool's cache: the row is chosen by name, and the action runs
/// the tool's own command only when the tool names the folder as its cache
/// and is not using it. The tools are stand-in scripts on a test PATH that
/// answer the way `go` and `uv` do and write down how they were run.
final class DiskToolCacheTests: XCTestCase {
    private var root = ""

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-tool-cache-\(getpid())-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(DiskSizerTests.realpath(base.path))
        try FileManager.default.createDirectory(atPath: root + "/bin", withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    private var ran: String { root + "/ran.txt" }

    /// A stand-in for `name` on the test PATH: `body` is sh, run with the
    /// arguments; every run appends its arguments to ``ran``.
    private func tool(_ name: String, _ body: String) throws {
        let path = root + "/bin/" + name
        try ("#!/bin/sh\necho \"$*\" >> '\(ran)'\n" + body).write(
            toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(path, 0o755), 0)
    }

    /// A cache folder holding `bytes` in one entry, plus uv's lock file.
    private func cache(_ name: String, bytes: Int = 4_000_000) throws -> String {
        let folder = root + "/caches/" + name
        try FileManager.default.createDirectory(atPath: folder + "/00", withIntermediateDirectories: true)
        try Data(count: bytes).write(to: URL(fileURLWithPath: folder + "/00/entry"))
        FileManager.default.createFile(atPath: folder + "/.lock", contents: nil)
        return folder
    }

    private func actions(
        processes: @escaping @Sendable () throws -> [DiskProcessEntry] = { [] }, path: [String]? = nil
    ) -> DiskActions {
        DiskActions(
            home: root + "/home", git: DiskGit(run: { _, _ in (0, "") }), mergedPulls: { _, _ in nil },
            owners: { _, _ in [] }, processes: processes, pathDirectories: path ?? [root + "/bin"],
            log: DiskActivityLog(url: URL(fileURLWithPath: root + "/state/activity.jsonl")))
    }

    private var logged: [DiskActivity] {
        DiskActivityLog(url: URL(fileURLWithPath: root + "/state/activity.jsonl")).entries()
    }

    private var runs: [String] {
        ((try? String(contentsOfFile: ran, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    // MARK: Which rows

    /// go-build and uv are tool caches; Homebrew, a root's "other" row, a
    /// leftover group and a worktree that happen to share a name are not.
    func testOnlyACacheRowNamedForItsToolGetsClean() {
        let roots = DiskRoots.pinned([
            DiskRoot(kind: .caches, path: "/Users/alice/Library/Caches"),
            DiskRoot(kind: .caches, path: "/Users/alice/.cache"),
            DiskRoot(kind: .worktrees, path: "/Users/alice/worktrees"),
        ])
        func ref(_ path: String, _ kind: DiskRootKind = .caches, members: [String] = []) -> DiskItemRef {
            DiskItemRef(path: path, kind: kind, name: (path as NSString).lastPathComponent, members: members)
        }
        XCTAssertEqual(DiskToolCache.of(ref("/Users/alice/Library/Caches/go-build"), roots: roots), .goBuild)
        XCTAssertEqual(DiskToolCache.of(ref("/Users/alice/.cache/uv"), roots: roots), .uv)
        XCTAssertNil(DiskToolCache.of(ref("/Users/alice/Library/Caches/Homebrew"), roots: roots))
        XCTAssertNil(DiskToolCache.of(ref("/Users/alice/.cache/cargo-staging"), roots: roots))
        XCTAssertNil(DiskToolCache.of(ref("/Users/alice/.cache"), roots: roots), "the other row")
        XCTAssertNil(
            DiskToolCache.of(ref("/Users/alice/.cache/uv", members: ["/Users/alice/.cache/uv"]), roots: roots)
        )
        XCTAssertNil(DiskToolCache.of(ref("/Users/alice/worktrees/uv", .worktrees), roots: roots))
        // uv's cache added as a watched folder of its own: its "other" row is
        // only what no other row holds, so uv's clean of the whole folder is not its Clean.
        let watched = DiskRoots.pinned([DiskRoot(kind: .caches, path: "/Users/alice/.cache/uv")])
        XCTAssertNil(DiskToolCache.of(ref("/Users/alice/.cache/uv"), roots: watched), "the other row in uv")
    }

    // MARK: go

    /// The tool's own command runs on exactly this folder (GOCACHE set to
    /// it, no toolchain download), and the clean is logged by hand with the
    /// free space the disk gave back.
    func testGoCleanRunsGoOnItsOwnCacheAndLogsWhatTheDiskGaveBack() throws {
        let folder = try cache("go-build")
        try tool(
            "go",
            """
            if [ "$1" = env ]; then echo '\(folder)'; exit 0; fi
            echo "GOCACHE=$GOCACHE GOTOOLCHAIN=$GOTOOLCHAIN" >> '\(ran)'
            rm -rf "$GOCACHE"/00
            """)
        let act = actions()
        XCTAssertEqual(act.checkCleanCache(folder, tool: .goBuild), [])
        XCTAssertEqual(act.cleanCache(folder, tool: .goBuild), [])
        XCTAssertEqual(
            runs, ["env GOCACHE", "env GOCACHE", "clean -cache", "GOCACHE=\(folder) GOTOOLCHAIN=local"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "/00"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder), "the tool's folder itself stays")
        let entry = try XCTUnwrap(logged.last)
        XCTAssertEqual(entry.action, .cleanCache)
        XCTAssertEqual(entry.path, folder)
        XCTAssertFalse(entry.automatic)
        XCTAssertNotNil(entry.freedMeasured, "the log has no measured free-space change")
        XCTAssertNil(entry.error)
    }

    /// Go takes no lock on its cache: a `go` command of this user running is
    /// in use, and nothing runs.
    func testARunningGoCommandKeepsGoBuildAndNothingRuns() throws {
        let folder = try cache("go-build")
        try tool("go", "if [ \"$1\" = env ]; then echo '\(folder)'; fi")
        let act = actions(processes: {
            [DiskProcessEntry(pid: 4_242, parent: 1, uid: getuid(), name: "go")]
        })
        XCTAssertEqual(act.cleanCache(folder, tool: .goBuild), [.toolBusy("go (pid 4242) is running")])
        XCTAssertFalse(runs.contains("clean -cache"), "\(runs)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder + "/00/entry"))
        XCTAssertEqual(logged, [])
    }

    /// A process table that cannot be read is blindness, as for every other action.
    func testAnUnreadableProcessTableKeepsGoBuild() throws {
        let folder = try cache("go-build")
        try tool("go", "if [ \"$1\" = env ]; then echo '\(folder)'; fi")
        let act = actions(processes: { throw DiskProcesses.Blind(reason: "test") })
        XCTAssertEqual(
            act.cleanCache(folder, tool: .goBuild), [.blind("could not read the running processes: test")])
        XCTAssertFalse(runs.contains("clean -cache"), "\(runs)")
    }

    /// A folder named go-build that go does not name as its cache is not cleaned.
    func testAFolderTheToolDoesNotNameIsNotCleaned() throws {
        let folder = try cache("go-build")
        try tool("go", "if [ \"$1\" = env ]; then echo /somewhere/else/go-build; fi")
        let act = actions()
        XCTAssertEqual(
            act.cleanCache(folder, tool: .goBuild),
            [.notToolCache(program: "go", says: "/somewhere/else/go-build")])
        XCTAssertFalse(runs.contains("clean -cache"), "\(runs)")
    }

    /// No go on the PATH, or no PATH known: refused, saying which.
    func testAToolNotFoundIsRefused() throws {
        let folder = try cache("go-build")
        XCTAssertEqual(
            actions(path: [root + "/empty"]).cleanCache(folder, tool: .goBuild),
            [.toolMissing(program: "go", pathKnown: true)])
        let unknown = DiskActions(
            home: root + "/home", git: DiskGit(run: { _, _ in (0, "") }), mergedPulls: { _, _ in nil },
            owners: { _, _ in [] }, processes: { [] }, loginShell: "",
            log: DiskActivityLog(url: URL(fileURLWithPath: root + "/state/activity.jsonl")))
        XCTAssertEqual(
            unknown.cleanCache(folder, tool: .goBuild), [.toolMissing(program: "go", pathKnown: false)])
    }

    // MARK: uv

    /// uv prunes its own cache, pointed at it by `--cache-dir`, never forced.
    func testUvPruneRunsOnItsOwnCacheWithoutForce() throws {
        let folder = try cache("uv")
        try tool(
            "uv",
            """
            if [ "$2" = dir ]; then echo '\(folder)'; exit 0; fi
            echo "UV_LOCK_TIMEOUT=$UV_LOCK_TIMEOUT" >> '\(ran)'
            rm -rf '\(folder)'/00
            """)
        XCTAssertEqual(actions().cleanCache(folder, tool: .uv), [])
        XCTAssertEqual(runs, ["cache dir", "cache prune --cache-dir \(folder)", "UV_LOCK_TIMEOUT=10"])
        XCTAssertFalse(runs.joined().contains("--force"))
        XCTAssertEqual(logged.map(\.action), [.cleanCache])
    }

    /// Another uv holding the cache's lock (a uvx server does, for as long
    /// as it runs) is in use: uv is not run at all.
    func testUvHoldingItsLockIsInUseAndPruneDoesNotRun() throws {
        let folder = try cache("uv")
        try tool("uv", "if [ \"$2\" = dir ]; then echo '\(folder)'; fi")
        let held = open(folder + "/.lock", O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(held, 0)
        defer { close(held) }
        XCTAssertEqual(flock(held, LOCK_SH), 0)
        XCTAssertEqual(
            actions().cleanCache(folder, tool: .uv),
            [.toolBusy("another uv or uvx is running and holds its lock")])
        XCTAssertEqual(runs, ["cache dir"])
        XCTAssertEqual(logged, [])
    }

    /// A uv that took the lock first and outlasted uv's wait: uv says so on
    /// stderr and exits 2. That is in use, not a failure, and nothing is logged.
    func testUvThatWaitedOutItsLockIsInUseNotAFailure() throws {
        let folder = try cache("uv")
        try tool(
            "uv",
            """
            if [ "$2" = dir ]; then echo '\(folder)'; exit 0; fi
            echo "error: Timeout (10s) when waiting for lock on \(folder)" >&2
            exit 2
            """)
        XCTAssertEqual(
            actions().cleanCache(folder, tool: .uv),
            [.toolBusy("another uv or uvx held its lock for 10 s")])
        XCTAssertEqual(logged, [])
    }

    /// Any other failure is shown with the tool's own last line, and logged.
    func testAFailedCleanIsShownWithTheToolsWordsAndLogged() throws {
        let folder = try cache("uv")
        try tool(
            "uv",
            """
            if [ "$2" = dir ]; then echo '\(folder)'; exit 0; fi
            echo "error: Permission denied" >&2
            exit 2
            """)
        let failed = DiskRefusal.toolFailed("uv cache prune failed (exit 2): error: Permission denied")
        XCTAssertEqual(actions().cleanCache(folder, tool: .uv), [failed])
        XCTAssertEqual(logged.map(\.error), [failed.description])
    }
}

import Darwin
import XCTest

@testable import TcrBarCore

/// Remove, Clean and leftovers on temp git repositories with real worktrees,
/// and real child processes for "in use". Every refusal has its own test.
final class DiskActionsTests: XCTestCase {
    private var root = ""
    private var children: [Process] = []

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-actions-\(getpid())-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(DiskSizerTests.realpath(base.path))
    }

    override func tearDownWithError() throws {
        for child in children where child.isRunning { child.terminate() }
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: Fixtures

    /// An origin, a main checkout cloned from it, and a worktree on branch
    /// `feat` holding one commit main does not have.
    private func makeWorktree() throws -> (main: String, worktree: String) {
        let origin = root + "/origin.git"
        let main = root + "/main"
        let worktree = root + "/worktrees/feat"
        try FileManager.default.createDirectory(
            atPath: root + "/worktrees", withIntermediateDirectories: true)
        try git(root, "init", "-q", "--bare", "-b", "main", origin)
        try git(root, "clone", "-q", origin, main)
        try write(main + "/README", "hello\n")
        try git(main, "add", "-A")
        try git(main, "commit", "-q", "-m", "init")
        try git(main, "push", "-q", "origin", "main")
        try git(main, "worktree", "add", "-q", "-b", "feat", worktree)
        try write(worktree + "/feature.txt", "new\n")
        try git(worktree, "add", "-A")
        try git(worktree, "commit", "-q", "-m", "feature")
        return (main, worktree)
    }

    private func actions(
        owners: @escaping DiskProcesses.Reader = { _, _ in [] },
        pulls: @escaping DiskMergedPulls = { _, _ in nil },
        path: [String] = []
    ) -> DiskActions {
        DiskActions(
            home: root + "/home", git: DiskGit(run: Self.gitRun), mergedPulls: pulls, owners: owners,
            pathDirectories: path, log: DiskActivityLog(url: URL(fileURLWithPath: root + "/activity.jsonl")))
    }

    // MARK: Remove

    func testAnUnmergedWorktreeIsRefusedAndAMergedCleanOneIsRemovedAndLogged() throws {
        let (main, worktree) = try makeWorktree()
        let act = actions()
        XCTAssertEqual(act.checkRemove(worktree).refusals, [.notMerged])
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree), "an unmerged worktree was removed")

        try git(main, "merge", "-q", "--ff-only", "feat")
        try git(main, "push", "-q", "origin", "main")
        let check = act.checkRemove(worktree)
        XCTAssertEqual(check.refusals, [])
        XCTAssertEqual(check.merged, "into origin/main")
        act.remove(worktree, automatic: false)
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root + "/worktrees")
        XCTAssertEqual(siblings, [], "a tombstone was left: \(siblings)")
        XCTAssertFalse(
            Self.gitRun(main, ["worktree", "list"]).output.contains(worktree), "git still lists it")
        let entry = try XCTUnwrap(
            DiskActivityLog(url: URL(fileURLWithPath: root + "/activity.jsonl")).entries().last)
        XCTAssertEqual(entry.action, .removeWorktree)
        XCTAssertEqual(entry.restore, "git -C \(main) worktree add \(worktree) feat")
        XCTAssertNotNil(entry.freedMeasured, "the log has no measured free-space change")
    }

    /// This repository squash-merges: the branch's commits are on no default
    /// branch, so a merged pull request whose head contains HEAD is merged.
    func testASquashMergedBranchIsMergedByItsPullRequestHead() throws {
        let (_, worktree) = try makeWorktree()
        let head = Self.gitRun(worktree, ["rev-parse", "HEAD"]).output.trimmingCharacters(
            in: .whitespacesAndNewlines)
        XCTAssertEqual(
            actions(pulls: { _, _ in nil }).checkRemove(worktree).refusals, [.notMerged],
            "unknown is unmerged")
        XCTAssertEqual(actions(pulls: { _, _ in [] }).checkRemove(worktree).refusals, [.notMerged])
        let merged = actions(pulls: { _, branch in branch == "feat" ? [head] : nil }).checkRemove(worktree)
        XCTAssertEqual(merged.refusals, [])
        XCTAssertEqual(merged.merged, "as merged pull request head \(head.prefix(9))")
    }

    /// Untracked files outside build output are dirty; build output and a
    /// stash are not.
    func testUntrackedFilesAreDirtyButBuildOutputAndAStashAreNot() throws {
        let (_, worktree) = try makeWorktree()
        let act = actions(pulls: { _, _ in
            [
                Self.gitRun(worktree, ["rev-parse", "HEAD"]).output.trimmingCharacters(
                    in: .whitespacesAndNewlines)
            ]
        })
        try write(worktree + "/target/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        try write(worktree + "/target/debug/app", "binary")
        try write(worktree + "/README", "changed\n")
        try git(worktree, "stash", "-q")
        XCTAssertEqual(act.checkRemove(worktree).refusals, [], "build output or a stash counted as dirty")
        try write(worktree + "/notes.txt", "mine\n")
        XCTAssertEqual(act.checkRemove(worktree).refusals, [.dirty(["notes.txt"])])
        try write(worktree + "/feature.txt", "edited\n")
        XCTAssertEqual(act.checkRemove(worktree).dirty.sorted(), ["feature.txt", "notes.txt"])
    }

    /// Ignored files outside build output are listed and block an automatic
    /// removal; a removal by hand, after the sheet showed them, goes ahead.
    func testIgnoredFilesOutsideBuildOutputBlockOnlyAnAutomaticRemoval() throws {
        let (_, worktree) = try makeWorktree()
        let head = Self.gitRun(worktree, ["rev-parse", "HEAD"]).output.trimmingCharacters(
            in: .whitespacesAndNewlines)
        try write(worktree + "/.gitignore", "*.env\n")
        try git(worktree, "add", ".gitignore")
        try git(worktree, "commit", "-q", "-m", "ignore")
        let act = actions(pulls: { _, _ in
            [
                Self.gitRun(worktree, ["rev-parse", "HEAD"]).output.trimmingCharacters(
                    in: .whitespacesAndNewlines)
            ]
        })
        _ = head
        try write(worktree + "/local.env", "TOKEN=fake\n")
        let check = act.checkRemove(worktree)
        XCTAssertEqual(check.ignored, ["local.env"])
        XCTAssertTrue(check.removable)
        XCTAssertFalse(check.removableAutomatically)
        act.remove(worktree, automatic: true)
        act.waitForDeletes()
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: worktree), "an automatic removal deleted ignored files")
    }

    /// A live process with its working directory inside refuses, read live.
    func testALiveProcessInsideRefuses() throws {
        let (_, worktree) = try makeWorktree()
        let head = Self.gitRun(worktree, ["rev-parse", "HEAD"]).output.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let act = actions(owners: DiskProcesses.live, pulls: { _, _ in [head] })
        XCTAssertEqual(act.checkRemove(worktree).refusals, [])
        let child = try spawn("/bin/sleep", ["30"], in: worktree)
        let refusals = act.checkRemove(worktree).refusals
        guard case .inUse(let owners)? = refusals.first else {
            return XCTFail("a process working inside did not refuse: \(refusals)")
        }
        XCTAssertEqual(owners.first?.pid, child.processIdentifier)
        XCTAssertEqual(owners.first?.hold, .cwd)
    }

    /// A read that could not see the processes refuses: no owner found is not
    /// the same as no owner.
    func testABlindProcessReadRefuses() throws {
        let (_, worktree) = try makeWorktree()
        let head = Self.gitRun(worktree, ["rev-parse", "HEAD"]).output.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let act = actions(
            owners: { _, _ in throw DiskProcesses.Blind(reason: "test") }, pulls: { _, _ in [head] })
        XCTAssertEqual(
            act.checkRemove(worktree).refusals, [.blind("could not read the running processes: test")])
        act.remove(worktree, automatic: false)
        act.waitForDeletes()
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree))
    }

    func testACheckoutUnderPersonalOrGitIsNeverRemoved() throws {
        for folder in ["personal", "git"] {
            let checkout = root + "/home/\(folder)/app"
            try FileManager.default.createDirectory(atPath: checkout, withIntermediateDirectories: true)
            XCTAssertEqual(actions().checkRemove(checkout).refusals, [.protectedCheckout])
        }
        let (main, _) = try makeWorktree()
        XCTAssertEqual(
            actions().checkRemove(main).refusals, [.notALinkedWorktree], "a main checkout was offered Remove")
    }

    // MARK: Clean

    func testCleanRefusesAPathLinkIntoItAndAProgramRunningFromIt() throws {
        let target = root + "/repo/target"
        try write(target + "/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        try compileSleeper(to: target + "/sleeper")
        let bin = root + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: bin + "/sleeper", withDestinationPath: target + "/sleeper")
        XCTAssertEqual(actions(path: [bin]).checkClean(target), [.linkedFromPath(bin + "/sleeper")])
        try FileManager.default.removeItem(atPath: bin + "/sleeper")
        let child = try spawn(target + "/sleeper", ["30"], in: root)
        let refusals = actions(owners: DiskProcesses.live, path: [bin]).checkClean(target)
        guard case .inUse(let owners)? = refusals.first else {
            return XCTFail("a program running from target/ did not refuse: \(refusals)")
        }
        XCTAssertTrue(owners.contains { $0.pid == child.processIdentifier && $0.hold == .executable })
        child.terminate()
        child.waitUntilExit()
        let act = actions(owners: DiskProcesses.live, path: [bin])
        XCTAssertEqual(act.clean(target, automatic: false), [])
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: target))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root + "/repo"), [])
    }

    func testCleanRefusesWhatIsNotBuildOutput() throws {
        try write(root + "/repo/src/main.rs", "fn main() {}\n")
        try write(root + "/repo/target/notes.txt", "a folder called target without cargo's tag\n")
        XCTAssertEqual(actions().checkClean(root + "/repo/src"), [.notBuildOutput])
        XCTAssertEqual(actions().checkClean(root + "/repo/target"), [.notBuildOutput])
    }

    // MARK: Leftovers

    func testALeftoverIsDeletedOnlyFromTheTableOldAndUnowned() throws {
        let temp = root + "/T"
        let tempRoot = DiskRoot(kind: .caches, path: temp, patterns: DiskLeftoverPattern.temp)
        let old = temp + "/playwright_chromiumdev_profile-aB1cD2"
        let young = temp + "/playwright_chromiumdev_profile-eF3gH4"
        let mine = temp + "/notes"
        for folder in [old, young, mine] { try write(folder + "/x", "x") }
        let dayAgo = Date().addingTimeInterval(-2 * 86_400)
        for folder in [old, mine] {
            try FileManager.default.setAttributes([.modificationDate: dayAgo], ofItemAtPath: folder)
        }
        let act = actions(owners: DiskProcesses.live)
        XCTAssertEqual(act.checkLeftover(mine, root: tempRoot, minimumAge: 86_400), [.notALeftover])
        guard case .tooRecent? = act.checkLeftover(young, root: tempRoot, minimumAge: 86_400).first else {
            return XCTFail("a leftover touched just now was allowed")
        }
        // `; true` keeps sh alive with its arguments; a lone command is exec'd in place.
        let owner = try spawn("/bin/sh", ["-c", "sleep 30; true", "sh", old], in: root)
        guard case .inUse(let owners)? = act.checkLeftover(old, root: tempRoot, minimumAge: 86_400).first
        else {
            return XCTFail("a leftover named in a live process's arguments was allowed")
        }
        XCTAssertTrue(owners.contains { $0.pid == owner.processIdentifier && $0.hold == .argument })
        owner.terminate()
        owner.waitUntilExit()
        XCTAssertEqual(act.deleteLeftover(old, root: tempRoot, minimumAge: 86_400, automatic: true), [])
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
        XCTAssertTrue(FileManager.default.fileExists(atPath: young))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine))
    }

    func testATombstoneLeftBehindIsFinishedOnTheNextRun() throws {
        let tomb = root + "/worktrees/" + DiskActions.tombstonePrefix + "old-1234abcd"
        try write(tomb + "/x", "x")
        try write(root + "/worktrees/keep/x", "x")
        let act = actions()
        act.finishTombstones(in: [root + "/worktrees"])
        act.waitForDeletes()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root + "/worktrees"), ["keep"])
    }

    // MARK: Helpers

    static let gitRun: @Sendable (String, [String]) -> (status: Int32, output: String) = {
        directory, arguments in
        DiskGit.spawn(
            "/usr/bin/git",
            ["-C", directory, "-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments,
            environment: [
                "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_OPTIONAL_LOCKS": "0",
            ])
    }

    private func git(_ directory: String, _ arguments: String...) throws {
        let result = Self.gitRun(directory, arguments)
        XCTAssertEqual(result.status, 0, "git \(arguments) failed")
    }

    private func write(_ path: String, _ text: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    /// A program built into `path`: a copied system binary is not allowed to
    /// run off the system volume, and a script's executable is its shell.
    private func compileSleeper(to path: String) throws {
        let source = root + "/sleeper.c"
        try write(source, "#include <unistd.h>\nint main(void) { sleep(30); return 0; }\n")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["clang", "-o", path, source]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "clang could not build the test program")
    }

    private func spawn(_ tool: String, _ arguments: [String], in directory: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        try process.run()
        children.append(process)
        usleep(200_000)
        return process
    }
}

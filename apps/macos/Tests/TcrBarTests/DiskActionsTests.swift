import Darwin
import XCTest

@testable import TcrBarCore

/// Remove, Clean and leftovers on temp git repositories with real worktrees,
/// and real child processes for "in use": a working directory, an open file,
/// a mapped file, a unix socket, an argument spelled the way a process gets
/// it. Every refusal has its own test, written to fail without its guard.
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
        for child in children where child.isRunning {
            child.terminate()
            child.waitUntilExit()
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: Fixtures

    /// An origin, a main checkout cloned from it, and a worktree on branch
    /// `feat` holding one commit main does not have.
    private func makeWorktree(_ name: String = "feat") throws -> (main: String, worktree: String) {
        let origin = root + "/origin.git"
        let main = root + "/main"
        let worktree = root + "/worktrees/" + name
        if !FileManager.default.fileExists(atPath: main) {
            try FileManager.default.createDirectory(
                atPath: root + "/worktrees", withIntermediateDirectories: true)
            try git(root, "init", "-q", "--bare", "-b", "main", origin)
            try git(root, "clone", "-q", origin, main)
            try write(main + "/README", "hello\n")
            try git(main, "add", "-A")
            try git(main, "commit", "-q", "-m", "init")
            try git(main, "push", "-q", "origin", "main")
        }
        try git(main, "worktree", "add", "-q", "-b", name, worktree)
        try write(worktree + "/feature.txt", "new\n")
        try git(worktree, "add", "-A")
        try git(worktree, "commit", "-q", "-m", "feature")
        return (main, worktree)
    }

    /// The worktree's branch merged into origin/main.
    private func merge(_ main: String, _ branch: String = "feat") throws {
        try git(main, "merge", "-q", "--ff-only", branch)
        try git(main, "push", "-q", "origin", "main")
    }

    private func head(_ directory: String) -> String {
        Self.gitRun(directory, ["rev-parse", "HEAD"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func actions(
        owners: @escaping DiskProcesses.Reader = { _, _ in [] },
        pulls: @escaping DiskMergedPulls = { _, _ in nil },
        path: [String]? = [], targets: [String] = [], quiet: TimeInterval = 0
    ) -> DiskActions {
        DiskActions(
            home: root + "/home", git: DiskGit(run: Self.gitRun), mergedPulls: pulls, owners: owners,
            pathDirectories: path, targetRoots: targets, removeQuietAge: quiet,
            log: DiskActivityLog(url: URL(fileURLWithPath: root + "/state/activity.jsonl")))
    }

    private var logged: [DiskActivity] {
        DiskActivityLog(url: URL(fileURLWithPath: root + "/state/activity.jsonl")).entries()
    }

    // MARK: Remove

    func testAnUnmergedWorktreeIsRefusedAndAMergedCleanOneIsRemovedAndLogged() throws {
        let (main, worktree) = try makeWorktree()
        let act = actions()
        XCTAssertEqual(act.checkRemove(worktree).refusals, [.notMerged])
        try merge(main)
        let check = act.checkRemove(worktree)
        XCTAssertEqual(check.refusals, [])
        XCTAssertEqual(check.merged, "into origin/main")
        XCTAssertEqual(act.remove(worktree, shown: check, automatic: false).refusals, [])
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root + "/worktrees")
        XCTAssertEqual(siblings, [], "a tombstone was left: \(siblings)")
        XCTAssertFalse(
            Self.gitRun(main, ["worktree", "list"]).output.contains(worktree), "git still lists it")
        let entry = try XCTUnwrap(logged.last)
        XCTAssertEqual(entry.action, .removeWorktree)
        XCTAssertEqual(entry.restore, "git -C \(main) worktree add \(worktree) feat")
        XCTAssertNotNil(entry.freedMeasured, "the log has no measured free-space change")
        XCTAssertNil(entry.error)
    }

    /// Only this worktree's own record goes: another worktree's, even one
    /// whose folder is missing (what `git worktree prune` would drop), stays.
    func testRemoveDropsOnlyItsOwnRecordNotEveryPrunableOne() throws {
        let (main, worktree) = try makeWorktree()
        _ = try makeWorktree("other")
        try FileManager.default.moveItem(atPath: root + "/worktrees/other", toPath: root + "/elsewhere")
        try merge(main)
        let act = actions()
        act.remove(worktree, shown: act.checkRemove(worktree), automatic: false)
        act.waitForDeletes()
        let list = Self.gitRun(main, ["worktree", "list", "--porcelain"]).output
        XCTAssertFalse(list.contains("worktrees/feat\n"))
        XCTAssertTrue(list.contains(root + "/worktrees/other"), "another worktree's record was pruned")
    }

    /// This repository squash-merges: the branch's commits are on no default
    /// branch, so a merged pull request whose head contains HEAD is merged.
    func testASquashMergedBranchIsMergedByItsPullRequestHead() throws {
        let (_, worktree) = try makeWorktree()
        let head = head(worktree)
        XCTAssertEqual(actions(pulls: { _, _ in nil }).checkRemove(worktree).refusals, [.notMerged])
        XCTAssertEqual(actions(pulls: { _, _ in [] }).checkRemove(worktree).refusals, [.notMerged])
        let merged = actions(pulls: { _, branch in branch == "feat" ? [head] : nil }).checkRemove(worktree)
        XCTAssertEqual(merged.refusals, [])
        XCTAssertEqual(merged.merged, "by pull request (head \(head.prefix(9)))")
    }

    /// A merged answer is kept for the rows, never for the action: the pull
    /// request may be reverted, or `gh` may now answer differently.
    func testAnActionAsksMergedAgain() throws {
        let (_, worktree) = try makeWorktree()
        let head = head(worktree)
        final class Answer: @unchecked Sendable { var heads: [String]? = [] }
        let answer = Answer()
        answer.heads = [head]
        let act = actions(pulls: { _, _ in answer.heads })
        let shown = act.checkRemove(worktree)
        XCTAssertEqual(shown.refusals, [])
        answer.heads = nil
        XCTAssertEqual(act.remove(worktree, shown: shown, automatic: false).refusals, [.notMerged])
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree))
    }

    /// Untracked files outside build output are dirty; build output and a
    /// stash are not.
    func testUntrackedFilesAreDirtyButBuildOutputAndAStashAreNot() throws {
        let (_, worktree) = try makeWorktree()
        let act = actions(pulls: { _, _ in [self.head(worktree)] })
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

    /// git status cannot see an edit to a skip-worktree or assume-unchanged
    /// file; the index's own flags can.
    func testEditsGitIsToldNotToSeeRefuse() throws {
        let (_, worktree) = try makeWorktree()
        let act = actions(pulls: { _, _ in [self.head(worktree)] })
        try git(worktree, "update-index", "--skip-worktree", "feature.txt")
        try write(worktree + "/feature.txt", "edited where git does not look\n")
        XCTAssertEqual(Self.gitRun(worktree, ["status", "--porcelain"]).output, "", "git status saw it")
        XCTAssertEqual(act.checkRemove(worktree).refusals, [.hiddenChanges(["feature.txt"])])
        try git(worktree, "update-index", "--no-skip-worktree", "feature.txt")
        try git(worktree, "checkout", "--", "feature.txt")
        try git(worktree, "update-index", "--assume-unchanged", "README")
        XCTAssertEqual(act.checkRemove(worktree).refusals, [.hiddenChanges(["README"])])
    }

    func testALockedWorktreeIsRefused() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        try git(main, "worktree", "lock", "--reason", "in progress", worktree)
        let act = actions()
        XCTAssertEqual(act.checkRemove(worktree).refusals, [.locked("in progress")])
        try git(main, "worktree", "unlock", worktree)
        XCTAssertEqual(act.checkRemove(worktree).refusals, [])
    }

    /// An agent works by absolute path, not with its cwd inside: git's own
    /// writes are the sign it is in use. The default asks a quiet day.
    func testAWorktreeGitWroteToRecentlyIsRefusedUntilItHasBeenQuiet() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let gate = DiskActions(
            home: root + "/home", git: DiskGit(run: Self.gitRun), mergedPulls: { _, _ in nil },
            owners: { _, _ in [] }, pathDirectories: [],
            log: DiskActivityLog(url: URL(fileURLWithPath: root + "/state/activity.jsonl")))
        guard case .recentlyActive? = gate.checkRemove(worktree).refusals.first else {
            return XCTFail("a worktree committed to a moment ago was removable")
        }
        let later = DiskActions(
            home: root + "/home", git: DiskGit(run: Self.gitRun), mergedPulls: { _, _ in nil },
            owners: { _, _ in [] }, pathDirectories: [],
            log: DiskActivityLog(url: URL(fileURLWithPath: root + "/state/activity.jsonl")),
            now: { Date().addingTimeInterval(2 * 86_400) })
        XCTAssertEqual(later.checkRemove(worktree).refusals, [])
    }

    /// Ignored files outside build output are listed and block an automatic
    /// removal; a removal by hand, after the sheet showed them, goes ahead.
    func testIgnoredFilesBlockAnAutomaticRemovalAndGoByHandOnceShown() throws {
        let (main, worktree) = try makeWorktree()
        try write(worktree + "/.gitignore", "*.env\n")
        try git(worktree, "add", ".gitignore")
        try git(worktree, "commit", "-q", "-m", "ignore")
        try merge(main)
        try write(worktree + "/local.env", "TOKEN=fake\n")
        let act = actions()
        let check = act.checkRemove(worktree)
        XCTAssertEqual(check.ignored, ["local.env"])
        XCTAssertTrue(check.removable)
        XCTAssertFalse(check.removableAutomatically)
        act.remove(worktree, shown: nil, automatic: true)
        act.waitForDeletes()
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: worktree), "an automatic removal deleted ignored files")
        XCTAssertEqual(act.remove(worktree, shown: check, automatic: false).refusals, [])
        act.waitForDeletes()
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: worktree), "a removal by hand of what was shown")
    }

    /// The confirm deletes only what the sheet showed: an ignored file written
    /// after it, or another worktree made at the same path, refuses.
    func testAChangeBetweenTheSheetAndTheConfirmRefuses() throws {
        let (main, worktree) = try makeWorktree()
        try write(worktree + "/.gitignore", "*.env\n")
        try git(worktree, "add", ".gitignore")
        try git(worktree, "commit", "-q", "-m", "ignore")
        try merge(main)
        let act = actions()
        let shown = act.checkRemove(worktree)
        XCTAssertEqual(shown.ignored, [])
        try write(worktree + "/.env.local.env", "TOKEN=fake\n")
        let after = act.remove(worktree, shown: shown, automatic: false)
        guard case .changedSinceShown? = after.refusals.last else {
            return XCTFail("an ignored file the sheet never listed was deleted: \(after.refusals)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree + "/.env.local.env"))
        try FileManager.default.removeItem(atPath: worktree + "/.env.local.env")
        // The same path, the same branch and HEAD, but another folder.
        try git(main, "worktree", "remove", worktree)
        try git(main, "worktree", "add", "-q", worktree, "feat")
        let again = act.remove(worktree, shown: shown, automatic: false)
        XCTAssertEqual(again.refusals, [.changedSinceShown("another folder is at that path")])
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree))
    }

    /// The processes are read again on the tombstone: one that turned up
    /// between the check and the move keeps the worktree, moved back.
    func testAProcessArrivingAroundTheRenameMovesItBack() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        final class Reads: @unchecked Sendable { var count = 0 }
        let reads = Reads()
        let act = actions(owners: { folders, _ in
            reads.count += 1
            // Clear for the sheet and the confirm's check; then a session starts.
            guard reads.count > 2 else { return [] }
            return [DiskOwner(pid: 4242, name: "claude", hold: .cwd, path: folders[0])]
        })
        let shown = act.checkRemove(worktree)
        let after = act.remove(worktree, shown: shown, automatic: false)
        guard case .inUse? = after.refusals.last else { return XCTFail("removed: \(after.refusals)") }
        act.waitForDeletes()
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree + "/feature.txt"), "not moved back")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root + "/worktrees"), ["feat"])
        XCTAssertEqual(logged, [])
    }

    /// A live process with its working directory inside refuses, read live.
    func testALiveProcessWorkingInsideRefuses() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let act = actions(owners: DiskProcesses.live)
        XCTAssertEqual(act.checkRemove(worktree).refusals, [])
        let child = try spawn("/bin/sleep", ["30"], in: worktree)
        let owners = try XCTUnwrap(inUse(act.checkRemove(worktree).refusals))
        XCTAssertTrue(owners.contains { $0.pid == child.processIdentifier && $0.hold == .cwd })
    }

    /// A file held open by a process working elsewhere.
    func testAFileHeldOpenRefuses() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let child = try spawn(
            "/bin/sh", ["-c", "exec 3<\"$1\"; sleep 30; true", "sh", worktree + "/README"], in: root)
        let owners = try XCTUnwrap(inUse(actions(owners: DiskProcesses.live).checkRemove(worktree).refusals))
        XCTAssertTrue(owners.contains { $0.pid == child.processIdentifier && $0.hold == .openFile })
    }

    /// A file mapped and its descriptor closed: only the memory map shows it.
    func testAMappedFileRefuses() throws {
        let folder = root + "/repo/node_modules"
        try write(folder + "/.package-lock.json", "{}\n")
        try write(folder + "/lib/native.node", String(repeating: "x", count: 16_384))
        try compile(
            """
            #include <fcntl.h>
            #include <sys/mman.h>
            #include <unistd.h>
            int main(int argc, char **argv) {
              int fd = open(argv[1], O_RDONLY);
              void *p = mmap(0, 16384, PROT_READ, MAP_PRIVATE, fd, 0);
              close(fd);
              if (p == MAP_FAILED) return 1;
              sleep(30);
              return 0;
            }
            """, to: root + "/mapper")
        let child = try spawn(root + "/mapper", [folder + "/lib/native.node"], in: root)
        let owners = try DiskProcesses.owners(inside: [folder], arguments: false)
        XCTAssertTrue(
            owners.contains { $0.pid == child.processIdentifier && $0.hold == .mapped }, "\(owners)")
    }

    /// A unix socket bound inside (Chrome's SingletonSocket is one).
    func testAUnixSocketBoundInsideRefuses() throws {
        // A socket path holds 104 bytes; the temp root is longer than that.
        let short = try XCTUnwrap(DiskSizerTests.realpath("/tmp")) + "/tcr-sock-\(getpid())"
        let folder = short + "/c.aB1cD2"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: short) }
        let child = try spawn("/usr/bin/nc", ["-lU", folder + "/SingletonSocket"], in: root)
        let owners = try DiskProcesses.owners(inside: [folder], arguments: false)
        XCTAssertTrue(
            owners.contains { $0.pid == child.processIdentifier && $0.hold == .socket }, "\(owners)")
    }

    /// A read that could not see the processes refuses: no owner found is not
    /// the same as no owner.
    func testABlindProcessReadRefuses() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let act = actions(owners: { _, _ in throw DiskProcesses.Blind(reason: "test") })
        let shown = act.checkRemove(worktree)
        XCTAssertEqual(shown.refusals, [.blind("could not read the running processes: test")])
        act.remove(worktree, shown: shown, automatic: false)
        act.waitForDeletes()
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree))
    }

    /// The live read sees this Mac whole: if any process could not be read,
    /// every action would refuse, so this is the gate that the tab can act.
    func testTheLiveProcessReadSucceedsOnThisMac() throws {
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertNoThrow(try DiskProcesses.owners(inside: [root + "/nothing"], arguments: true))
        print("DISK-MEASURE owners-read wall=\(ProcessInfo.processInfo.systemUptime - start)s")
    }

    func testACheckoutUnderPersonalOrGitOrAMainOrSeparateGitDirCheckoutIsNeverRemoved() throws {
        for folder in ["personal", "git"] {
            let checkout = root + "/home/\(folder)/app"
            try FileManager.default.createDirectory(atPath: checkout, withIntermediateDirectories: true)
            XCTAssertEqual(actions().checkRemove(checkout).refusals, [.protectedCheckout])
        }
        let (main, _) = try makeWorktree()
        XCTAssertEqual(actions().checkRemove(main).refusals, [.notALinkedWorktree])
        // `--separate-git-dir` leaves a .git FILE in a checkout that is no
        // linked worktree.
        let separate = root + "/separate"
        try git(root, "init", "-q", "--separate-git-dir", root + "/separate.git", separate)
        try write(separate + "/a", "a\n")
        try git(separate, "add", "a")
        try git(separate, "commit", "-q", "-m", "a")
        var isDirectory: ObjCBool = true
        XCTAssertTrue(FileManager.default.fileExists(atPath: separate + "/.git", isDirectory: &isDirectory))
        XCTAssertFalse(isDirectory.boolValue)
        XCTAssertEqual(actions().checkRemove(separate).refusals, [.notALinkedWorktree])
    }

    /// git children get none of this process's GIT_* (a GIT_DIR here would
    /// point every command at another repository).
    func testGitChildrenDoNotInheritGitVariables() throws {
        let (_, worktree) = try makeWorktree()
        setenv("GIT_DIR", root + "/nowhere", 1)
        defer { unsetenv("GIT_DIR") }
        let result = DiskGit.live.run(worktree, ["rev-parse", "HEAD"])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), head(worktree))
    }

    func testAChildPastItsDeadlineFails() {
        let result = DiskGit.spawn("/bin/sleep", ["5"], timeout: 0.3)
        XCTAssertEqual(result.status, DiskGit.timedOut)
    }

    // MARK: Clean

    func testCleanRefusesAPathLinkIntoItAndAProgramRunningFromIt() throws {
        let target = root + "/repo/target"
        try write(target + "/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        try compile("#include <unistd.h>\nint main(void) { sleep(30); return 0; }\n", to: target + "/sleeper")
        let bin = root + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: bin + "/sleeper", withDestinationPath: target + "/sleeper")
        XCTAssertEqual(actions(path: [bin]).checkClean(target), [.linkedFromPath(bin + "/sleeper")])
        try FileManager.default.removeItem(atPath: bin + "/sleeper")
        // A PATH folder inside it (a .venv/bin on PATH).
        XCTAssertEqual(actions(path: [target + "/debug"]).checkClean(target), [])
        try FileManager.default.createDirectory(atPath: target + "/debug", withIntermediateDirectories: true)
        XCTAssertEqual(
            actions(path: [target + "/debug"]).checkClean(target), [.linkedFromPath(target + "/debug")])
        let child = try spawn(target + "/sleeper", ["30"], in: root)
        let owners = try XCTUnwrap(inUse(actions(owners: DiskProcesses.live, path: [bin]).checkClean(target)))
        XCTAssertTrue(owners.contains { $0.pid == child.processIdentifier && $0.hold == .executable })
        child.terminate()
        child.waitUntilExit()
        let act = actions(owners: DiskProcesses.live, path: [bin])
        XCTAssertEqual(act.clean(target, automatic: false), [])
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: target))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root + "/repo"), [])
    }

    /// The PATH an app gets is `/usr/bin:/bin:/usr/sbin:/sbin`; the default
    /// asks the user's login shell. A shell whose startup prints noise still
    /// answers between the markers, and its folders reach the link check.
    func testThePathIsTheLoginShellsNotTheApps() throws {
        let fake = root + "/fake-shell"
        try write(
            fake, "#!/bin/sh\necho 'welcome back'\nPATH=\(root)/shellbin:/usr/bin\nexport PATH\neval \"$4\"\n"
        )
        XCTAssertEqual(chmod(fake, 0o755), 0)
        XCTAssertEqual(DiskActions.loginShellPath(shell: fake), [root + "/shellbin", "/usr/bin"])
        // This user's real login shell answers, with more than the app's PATH.
        let real = try XCTUnwrap(
            DiskActions.loginShellPath(
                shell: getpwuid(getuid()).map { String(cString: $0.pointee.pw_shell) }),
            "the login shell did not answer")
        XCTAssertFalse(Set(real).isSubset(of: ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]), "\(real)")
    }

    func testCleanRefusesWhatIsNotBuildOutputOrAHomeLevelFolder() throws {
        try write(root + "/repo/src/main.rs", "fn main() {}\n")
        try write(root + "/repo/target/notes.txt", "a folder called target without cargo's tag\n")
        XCTAssertEqual(actions().checkClean(root + "/repo/src"), [.notBuildOutput])
        XCTAssertEqual(actions().checkClean(root + "/repo/target"), [.notBuildOutput])
        // A cache folder that holds CACHEDIR.TAG is not build output by that alone.
        let cache = root + "/home" + "/.cache"
        try write(cache + "/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        XCTAssertEqual(actions().checkClean(cache), [.notBuildOutput])
        XCTAssertEqual(
            actions(targets: [cache]).checkClean(cache), [.notBuildOutput])
        try write(root + "/build/cargo-target/x", "x")
        XCTAssertEqual(
            actions(targets: [root + "/build/cargo-target"]).checkClean(root + "/build/cargo-target"), [])
    }

    /// git must track nothing in a build folder and report nothing in it.
    func testCleanRefusesTrackedOrChangedFilesInside() throws {
        let (_, worktree) = try makeWorktree()
        let folder = worktree + "/node_modules"
        try write(folder + "/.package-lock.json", "{}\n")
        try write(folder + "/patched/index.js", "module.exports = 1\n")
        try git(worktree, "add", "-f", "node_modules/patched/index.js")
        try git(worktree, "commit", "-q", "-m", "vendored")
        guard case .trackedInside(let paths)? = actions().checkClean(folder).first else {
            return XCTFail("a tracked file inside node_modules was cleanable")
        }
        XCTAssertTrue(paths.contains("node_modules/patched/index.js"), "\(paths)")
    }

    /// Clean of a worktree's build output reads the worktree's processes when
    /// it acts, and a failed read refuses.
    func testCleanReadsTheWorktreesProcessesWhenItActs() throws {
        let (_, worktree) = try makeWorktree()
        let target = worktree + "/target"
        try write(target + "/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        try write(worktree + "/.gitignore", "target/\n")
        try git(worktree, "add", ".gitignore")
        try git(worktree, "commit", "-q", "-m", "ignore")
        let child = try spawn("/bin/sleep", ["30"], in: worktree)
        let held = actions(owners: DiskProcesses.live).clean(target, holder: worktree, automatic: false)
        XCTAssertTrue(try XCTUnwrap(inUse(held)).contains { $0.pid == child.processIdentifier })
        XCTAssertTrue(FileManager.default.fileExists(atPath: target))
        let blind = actions(owners: { _, _ in throw DiskProcesses.Blind(reason: "test") })
        XCTAssertEqual(
            blind.clean(target, holder: worktree, automatic: false),
            [.blind("could not read the running processes: test")])
        XCTAssertTrue(FileManager.default.fileExists(atPath: target))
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
        XCTAssertEqual(act.deleteLeftover(old, root: tempRoot, minimumAge: 86_400, automatic: true), [])
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
        XCTAssertTrue(FileManager.default.fileExists(atPath: young))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine))
    }

    /// A browser is handed its profile as `/var/folders/...`, the temp root is
    /// `/private/var/folders/...`: both spellings name it.
    func testAnArgumentSpelledWithoutPrivateHolds() throws {
        let temp = root + "/T"
        let tempRoot = DiskRoot(kind: .caches, path: temp, patterns: DiskLeftoverPattern.temp)
        let profile = temp + "/playwright_chromiumdev_profile-aB1cD2"
        try write(profile + "/x", "x")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: profile)
        XCTAssertTrue(profile.hasPrefix("/private/"), "the fixture is not under /private: \(profile)")
        let spelled = String(profile.dropFirst("/private".count))
        // `; true` keeps sh alive with its arguments; a lone command is exec'd in place.
        let owner = try spawn(
            "/bin/sh", ["-c", "sleep 30; true", "sh", "--user-data-dir=" + spelled], in: "/")
        let refusals = actions(owners: DiskProcesses.live).checkLeftover(
            profile, root: tempRoot, minimumAge: 86_400)
        let owners = try XCTUnwrap(inUse(refusals))
        XCTAssertTrue(owners.contains { $0.pid == owner.processIdentifier && $0.hold == .argument })
    }

    /// The launch-copy heap is never a member, though the Chrome profile
    /// prefix matches its name; its children are.
    func testTheLaunchCopyHeapIsNeverItselfALeftover() throws {
        let temp = root + "/T"
        let tempRoot = DiskRoot(kind: .caches, path: temp, patterns: DiskLeftoverPattern.temp)
        let heap = temp + "/com.google.Chrome.code_sign_clone"
        try write(heap + "/code_sign_clone.aB1cD2/x", "x")
        XCTAssertFalse(DiskActions.isLeftover(heap, root: tempRoot))
        XCTAssertTrue(DiskActions.isLeftover(heap + "/code_sign_clone.aB1cD2", root: tempRoot))
        XCTAssertTrue(DiskActions.isLeftover(temp + "/com.google.Chrome.x1Yz2W", root: tempRoot))
    }

    // MARK: Tombstones

    /// Only listed tombstones are finished, and only those no live process is
    /// deleting; a tombstone-named folder nothing listed stays.
    func testOnlyListedTombstonesOfNoLiveProcessAreFinished() throws {
        let orphan = root + "/worktrees/" + DiskActions.tombstonePrefix + "old-1234abcd"
        let busy = root + "/worktrees/" + DiskActions.tombstonePrefix + "busy-5678abcd"
        let unlisted = root + "/worktrees/" + DiskActions.tombstonePrefix + "unlisted-9abcdef0"
        for folder in [orphan, busy, unlisted] { try write(folder + "/x", "x") }
        let other = try spawn("/bin/sleep", ["30"], in: root)
        let list: [[String: Any]] = [
            ["path": orphan, "pid": 2_000_000_000], ["path": busy, "pid": Int(other.processIdentifier)],
        ]
        try FileManager.default.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: list).write(
            to: URL(fileURLWithPath: root + "/state/disk-tombstones.json"))
        let act = actions()
        try act.finishTombstones()
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan))
        XCTAssertTrue(FileManager.default.fileExists(atPath: busy), "another live TcrBar's delete was taken")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unlisted), "an unlisted folder was deleted")
    }

    // MARK: Helpers

    private func inUse(_ refusals: [DiskRefusal]) -> [DiskOwner]? {
        for refusal in refusals { if case .inUse(let owners) = refusal { return owners } }
        XCTFail("no in-use refusal: \(refusals)")
        return nil
    }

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
    private func compile(_ source: String, to path: String) throws {
        let file = root + "/program-\(UUID().uuidString.prefix(8)).c"
        try write(file, source)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["clang", "-o", path, file]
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
        usleep(300_000)
        return process
    }
}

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
    /// The pids this test started, for ``ownChildren``.
    private let spawned = Pids()

    final class Pids: @unchecked Sendable {
        private let lock = NSLock()
        private var set: Set<pid_t> = []
        func insert(_ pid: pid_t) { lock.withLock { _ = set.insert(pid) } }
        func contains(_ pid: pid_t) -> Bool { lock.withLock { set.contains(pid) } }
    }

    /// The live reader over this test's own children only: what else runs on
    /// the machine (a CI runner's daemons, a passing `ps`) never decides a
    /// test. The one test of the whole machine is
    /// ``testTheLiveProcessReadSucceedsOnThisMac()``.
    private var ownChildren: DiskProcesses.Reader {
        { [spawned] folders, arguments in
            try DiskProcesses.owners(
                inside: folders, arguments: arguments,
                table: { try DiskProcesses.processTable().filter { spawned.contains($0.pid) } })
        }
    }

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
        path: [String]? = [], targets: [String] = [], checkouts: [String] = [], quiet: TimeInterval = 0
    ) -> DiskActions {
        DiskActions(
            home: root + "/home", git: DiskGit(run: Self.gitRun), mergedPulls: pulls, owners: owners,
            pathDirectories: path, targetRoots: targets, checkoutRoots: checkouts, removeQuietAge: quiet,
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

    /// A copy (`cp -R`) points at the original's record; removing the copy
    /// must not delete that record, or the original stops being a worktree.
    func testACopyOfAWorktreeIsNeverRemovedAndTheOriginalKeepsItsRecord() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let copy = root + "/worktrees/feat-copy"
        let cp = Process()
        cp.executableURL = URL(fileURLWithPath: "/bin/cp")
        cp.arguments = ["-R", worktree, copy]
        try cp.run()
        cp.waitUntilExit()
        XCTAssertEqual(cp.terminationStatus, 0)
        try write(worktree + "/feature.txt", "an edit in the original\n")
        let act = actions()
        let check = act.checkRemove(copy)
        guard case .copyOfAnotherWorktree? = check.refusals.first else {
            return XCTFail("a copy was removable: \(check.refusals)")
        }
        act.remove(copy, shown: check, automatic: false)
        act.waitForDeletes()
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy))
        XCTAssertEqual(
            Self.gitRun(worktree, ["status", "--porcelain"]).output.trimmingCharacters(
                in: .whitespacesAndNewlines),
            "M feature.txt", "the original lost its record or index")
        // The original, too, stays: removing it would take the copy's git.
        XCTAssertTrue(act.checkRemove(worktree).refusals.contains(.recordShared([worktree, copy])))
    }

    /// git 2.48's `worktree.useRelativePaths` writes the record's back-pointer
    /// relative to the record folder: a real worktree is not "a copy".
    func testAWorktreeWithARelativeBackPointerIsItsOwn() throws {
        let (main, _) = try makeWorktree()
        let worktree = root + "/worktrees/relative"
        try git(
            main, "-c", "worktree.useRelativePaths=true", "worktree", "add", "-q", "-b", "relative", worktree)
        let record = try String(contentsOfFile: main + "/.git/worktrees/relative/gitdir", encoding: .utf8)
        XCTAssertFalse(record.hasPrefix("/"), "git wrote an absolute pointer: \(record)")
        try merge(main, "relative")
        XCTAssertEqual(actions().checkRemove(worktree).refusals, [])
    }

    /// A tombstone kept after its second look is content: it makes its
    /// worktree dirty. Only one listed for deletion (ours, mid-delete) is not.
    func testAKeptTombstoneInsideIsDirtyAndAListedOneIsNot() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let kept = worktree + "/" + DiskActions.tombstonePrefix + "target-0A1B2C3D"
        try write(kept + "/debug/app", "binary")
        let act = actions()
        guard case .dirty(let paths)? = act.checkRemove(worktree).refusals.first else {
            return XCTFail("a kept tombstone was invisible")
        }
        XCTAssertEqual(paths, [DiskActions.tombstonePrefix + "target-0A1B2C3D/"])
        try FileManager.default.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [["path": kept, "pid": Int(getpid())]]).write(
            to: URL(fileURLWithPath: root + "/state/disk-tombstones.json"))
        XCTAssertEqual(act.checkRemove(worktree).refusals, [])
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

    /// `git gc` in the main repository rewrites every linked worktree's
    /// reflog file (and with it the record folder's mtime): that is not the
    /// worktree working, and its quiet age must not move.
    func testGitGcInTheMainRepositoryDoesNotMakeAWorktreeRecentlyActive() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let daysAgo = Date().addingTimeInterval(-5 * 86_400)
        try write(worktree + "/later.txt", "later\n")
        try git(worktree, "add", "later.txt")
        let commit = DiskGit.spawn(
            "/usr/bin/git",
            [
                "-C", worktree, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m",
                "later",
            ],
            environment: [
                "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_COMMITTER_DATE": "\(Int(daysAgo.timeIntervalSince1970)) +0000",
            ])
        XCTAssertEqual(commit.status, 0)
        try merge(main)
        let record = Self.gitRun(worktree, ["rev-parse", "--absolute-git-dir"]).output
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for path in [record + "/index", record + "/HEAD", record + "/logs/HEAD", record] {
            try FileManager.default.setAttributes([.modificationDate: daysAgo], ofItemAtPath: path)
        }
        let act = actions(quiet: 86_400)
        let before = try XCTUnwrap(act.checkRemove(worktree).quietFor)
        XCTAssertGreaterThan(before, 4 * 86_400)
        try git(main, "gc", "-q")
        var info = stat()
        XCTAssertEqual(lstat(record + "/logs/HEAD", &info), 0)
        XCTAssertLessThan(
            Date().timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec), 3_600,
            "gc no longer rewrites the reflog: this test no longer reproduces the bug")
        let after = act.checkRemove(worktree)
        XCTAssertEqual(try XCTUnwrap(after.quietFor), before, accuracy: 60)
        XCTAssertEqual(after.refusals, [])
    }

    /// A reflog whose last entry does not read (cut off mid-append, or
    /// longer than the tail read) is a worktree worked on now, not one whose
    /// reflog is skipped for its older index and HEAD.
    func testAnUnreadableLastReflogEntryReadsAsWorkedOnNow() throws {
        let record = root + "/record"
        let old = Date().addingTimeInterval(-5 * 86_400)
        let now = Date()
        try write(record + "/index", "x")
        try write(record + "/HEAD", "ref: refs/heads/feat\n")
        for path in [record + "/index", record + "/HEAD"] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
        }
        let a = String(repeating: "a", count: 40)
        let b = String(repeating: "b", count: 40)
        let entry = "\(a) \(b) t <t@example.com> \(Int(old.timeIntervalSince1970)) +0000\tcommit: x"
        func worked(_ reflog: String) throws -> Date? {
            try write(record + "/logs/HEAD", reflog)
            return DiskActions.lastWorked(record, now: now)
        }
        XCTAssertEqual(
            try worked(entry + "\n"),
            Date(timeIntervalSince1970: TimeInterval(Int(old.timeIntervalSince1970))))
        XCTAssertEqual(try worked(entry + "\n" + String(entry.dropLast(5))), now, "cut off mid-append")
        let long =
            "\(a) \(b) t <t@example.com> \(Int(old.timeIntervalSince1970)) +0000\tcommit: "
            + String(repeating: "m", count: 5_000)
        XCTAssertEqual(try worked(entry + "\n" + long + "\n"), now, "an entry longer than the tail read")
        let longName =
            "\(a) \(b) " + String(repeating: "n", count: 5_000)
            + " <t@example.com> \(Int(old.timeIntervalSince1970)) +0000\tcommit: x"
        XCTAssertEqual(try worked(entry + "\n" + longName + "\n"), now, "a tail that starts inside the entry")
        XCTAssertEqual(try worked(""), now, "a reflog with no entry")
    }

    /// A 30,000-entry reflog over 15,000 commits nothing else reaches: past
    /// the 4,096 arguments a launch takes (which raised an exception and took
    /// TcrBar down), so the commits go to rev-list on stdin and all count.
    func testAThirtyThousandEntryReflogIsCountedNotRefused() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        // 15,000 real commits in one process, on a branch then deleted.
        var stream = ""
        for n in 1...15_000 {
            stream +=
                "commit refs/heads/scratch\nmark :\(n)\n"
                + "committer t <t@example.com> 1700000000 +0000\ndata 1\nx\n\n"
        }
        let marks = root + "/marks"
        let imported = DiskGit.spawn(
            "/usr/bin/git", ["-C", main, "fast-import", "--quiet", "--export-marks=" + marks],
            environment: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"], timeout: 120,
            input: Data(stream.utf8))
        XCTAssertEqual(imported.status, 0, imported.output)
        try git(main, "update-ref", "-d", "refs/heads/scratch")
        let shas = try String(contentsOfFile: marks, encoding: .utf8).split(separator: "\n")
            .compactMap { $0.split(separator: " ").last.map(String.init) }
        XCTAssertEqual(shas.count, 15_000)
        let record = Self.gitRun(worktree, ["rev-parse", "--absolute-git-dir"]).output
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let real = try String(contentsOfFile: record + "/logs/HEAD", encoding: .utf8)
        let lines = (0..<30_000).map { k in
            "\(shas[(k + 14_999) % 15_000]) \(shas[k % 15_000]) t <t@example.com> 1700000000 +0000\tcommit: old"
        }
        try write(record + "/logs/HEAD", lines.joined(separator: "\n") + "\n" + real)
        let check = actions().checkRemove(worktree)
        XCTAssertEqual(check.historyOnly, 15_000)
        XCTAssertEqual(check.refusals, [])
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

    /// git lists an ignored folder as one entry and does not walk inside it
    /// (`--ignored=matching`): a worktree with a large ignored tree answers in
    /// a second, not past the deadline. The folder is named as a folder.
    func testAnIgnoredFolderIsOneEntryGitDoesNotWalk() throws {
        let (main, worktree) = try makeWorktree()
        try write(worktree + "/.gitignore", "cache/\n")
        try git(worktree, "add", ".gitignore")
        try git(worktree, "commit", "-q", "-m", "ignore")
        try merge(main)
        try write(worktree + "/cache/a/1", "x")
        try write(worktree + "/cache/b/2", "x")
        final class Asked: @unchecked Sendable { var status: [String] = [] }
        let asked = Asked()
        let act = DiskActions(
            home: root + "/home",
            git: DiskGit { directory, arguments in
                if arguments.first == "status" { asked.status = arguments }
                return Self.gitRun(directory, arguments)
            }, mergedPulls: { _, _ in nil }, owners: { _, _ in [] }, pathDirectories: [], removeQuietAge: 0,
            log: DiskActivityLog(url: URL(fileURLWithPath: root + "/state/activity.jsonl")))
        let check = act.checkRemove(worktree)
        XCTAssertTrue(asked.status.contains("--ignored=matching"), "\(asked.status)")
        XCTAssertEqual(check.ignored, ["cache/"])
        XCTAssertFalse(check.removableAutomatically)
        XCTAssertEqual(
            DiskRemoveCheck.ignoredText(["cache/", "local.env", "a.env"]),
            "2 ignored files and 1 ignored folder with everything inside")
    }

    /// A commit reset away lives only in the worktree's reflog, which Remove
    /// deletes: the sheet counts it, an automatic removal refuses, a removal
    /// by hand after the sheet goes ahead.
    func testCommitsOnlyTheWorktreesHistoryReachesAreCountedAndBlockAnAutomaticRemoval() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let act = actions()
        XCTAssertEqual(act.checkRemove(worktree).historyOnly, 0)
        try write(worktree + "/scratch.txt", "try\n")
        try git(worktree, "add", "scratch.txt")
        try git(worktree, "commit", "-q", "-m", "scratch")
        try git(worktree, "reset", "-q", "--hard", "HEAD~1")
        let shown = act.checkRemove(worktree)
        XCTAssertEqual(shown.historyOnly, 1)
        XCTAssertTrue(shown.removable)
        XCTAssertFalse(shown.removableAutomatically)
        let automatic = act.remove(worktree, shown: nil, automatic: true)
        XCTAssertEqual(automatic.refusals, [.historyOnly(1)])
        act.waitForDeletes()
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree))
        XCTAssertEqual(act.remove(worktree, shown: shown, automatic: false).refusals, [])
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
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
        let act = actions(owners: ownChildren)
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
        let owners = try XCTUnwrap(inUse(actions(owners: ownChildren).checkRemove(worktree).refusals))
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
        let owners = try ownChildren([folder], false)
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
        let owners = try ownChildren([folder], false)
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

    /// `sudo cargo build` in a terminal runs as root under this user's
    /// shell: it cannot be read, so it refuses. `login`, between every
    /// terminal and its shell, does not.
    func testAnotherUsersProcessStartedFromThisSessionRefuses() throws {
        // pid 1 is alive and runs as root; the table says this process started it.
        let table = {
            [
                DiskProcessEntry(pid: 1, parent: getpid(), uid: 0, name: "cargo"),
                DiskProcessEntry(pid: getpid(), parent: 1, uid: getuid(), name: "xctest"),
            ]
        }
        let read = { (program: String?) in
            try DiskProcesses.owners(
                inside: [self.root], arguments: false, table: table, program: { _ in program })
        }
        XCTAssertThrowsError(try read("/opt/homebrew/bin/cargo")) { error in
            XCTAssertTrue(
                "\(error)".contains("/opt/homebrew/bin/cargo"), "the refusal does not name the program")
        }
        XCTAssertThrowsError(try read(nil), "a program that cannot be read passed as a system one")
        // The setuid wrappers between this user and root pass...
        for tool in ["/usr/bin/login", "/bin/ps", "/usr/bin/top", "/usr/bin/sudo", "/usr/bin/su"] {
            XCTAssertEqual(try read(tool), [], tool)
        }
        // ...what they run does not, system program or not: `sudo -s` gives a
        // root /bin/zsh that may work in a worktree; `sudo make install`.
        for started in ["/bin/zsh", "/usr/bin/make", "/usr/libexec/x", "/sbin/y"] {
            XCTAssertThrowsError(try read(started), "\(started) as root from this session was not seen")
        }
        // A daemon of another user that no process of this user started.
        let daemon = { [DiskProcessEntry(pid: 1, parent: 0, uid: 0, name: "launchd")] }
        XCTAssertEqual(
            try DiskProcesses.owners(
                inside: [root], arguments: false, table: daemon, program: { _ in "/sbin/launchd" }), [])
        // The live table carries other users' processes (libproc's
        // PROC_PIDTBSDINFO answers EPERM for them).
        XCTAssertTrue(try DiskProcesses.processTable().contains { $0.pid == 1 && $0.uid == 0 })
    }

    /// A process that cannot be read is read again: one that reads on a
    /// later try counts, one that has exited by then is gone (not blind), and
    /// only one still alive and still unreadable after every re-read makes
    /// the read blind.
    func testAnUnreadableProcessIsReadAgainAndOnlyALiveOneStaysBlind() throws {
        let me = getuid()
        let table = { [DiskProcessEntry(pid: 4242, parent: 1, uid: me, name: "bash")] }
        final class Count: @unchecked Sendable { var reads = 0 }
        func owners(failing: Int, alive: Bool) -> (Result<[DiskOwner], Error>, Int) {
            let count = Count()
            let result = Result {
                try DiskProcesses.owners(
                    inside: [root], arguments: false, table: table, program: { _ in "/bin/bash" },
                    alive: { _ in alive }, pauses: [1, 1, 1],
                    read: { pid, name, _, _ in
                        count.reads += 1
                        if count.reads <= failing {
                            throw DiskProcesses.Blind(reason: "memory map of \(pid)")
                        }
                        return [DiskOwner(pid: pid, name: name, hold: .cwd, path: self.root)]
                    })
            }
            return (result, count.reads)
        }
        let (third, thirdReads) = owners(failing: 2, alive: true)
        XCTAssertEqual(try third.get().map(\.pid), [4242], "a process read on its third try")
        XCTAssertEqual(thirdReads, 3)
        let (exited, exitedReads) = owners(failing: 10, alive: false)
        XCTAssertEqual(try exited.get(), [], "an exited process made the read blind")
        XCTAssertEqual(exitedReads, 1)
        let (stuck, stuckReads) = owners(failing: 10, alive: true)
        XCTAssertThrowsError(try stuck.get())
        XCTAssertEqual(stuckReads, 4, "one read and three re-reads")
    }

    /// A root `ps` that had just finished: its program no longer reads, and
    /// `kill(pid, 0)` still answers 0 for the zombie. It is gone, not blind;
    /// the same `ps` caught between its start and its program read passes
    /// on the re-read.
    func testARootPsThatJustFinishedIsGoneNotBlind() throws {
        let table = {
            [
                DiskProcessEntry(pid: 4243, parent: getpid(), uid: 0, name: "ps"),
                DiskProcessEntry(pid: getpid(), parent: 1, uid: getuid(), name: "xctest"),
            ]
        }
        XCTAssertEqual(
            try DiskProcesses.owners(
                inside: [root], arguments: false, table: table, program: { _ in nil }, alive: { _ in false },
                pauses: [1, 1, 1]), [])
        final class Count: @unchecked Sendable { var reads = 0 }
        let count = Count()
        XCTAssertEqual(
            try DiskProcesses.owners(
                inside: [root], arguments: false, table: table,
                program: { _ in
                    count.reads += 1
                    return count.reads == 1 ? nil : "/bin/ps"
                }, alive: { _ in true }, pauses: [1, 1, 1]), [])
        // A child that has exited (and been reaped) reads as not running.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        usleep(200_000)
        XCTAssertFalse(DiskProcesses.running(child.processIdentifier))
        XCTAssertTrue(DiskProcesses.running(getpid()))
        XCTAssertTrue(DiskProcesses.running(1), "another user's live process reads as running")
        child.waitUntilExit()
    }

    /// EPERM is skipped only in a system program.
    func testAnUnreadableDescriptorIsSkippedOnlyWhereItNamesNoFileOfOurs() {
        XCTAssertTrue(DiskProcesses.skippable(ENOENT, program: "/opt/homebrew/bin/codex"))
        XCTAssertTrue(DiskProcesses.skippable(EBADF, program: nil))
        XCTAssertTrue(DiskProcesses.skippable(EPERM, program: "/System/Library/Frameworks/QuickLook"))
        XCTAssertTrue(DiskProcesses.skippable(EPERM, program: "/usr/libexec/UserEventAgent"))
        XCTAssertFalse(DiskProcesses.skippable(EPERM, program: "/opt/homebrew/bin/cargo"))
        XCTAssertFalse(DiskProcesses.skippable(EPERM, program: nil))
        XCTAssertFalse(DiskProcesses.skippable(EACCES, program: "/usr/bin/git"))
    }

    /// The live read sees this Mac whole: if any process could not be read,
    /// every action would refuse, so this is the gate that the tab can act.
    ///
    /// Skipped on a GitHub runner: its provisioning daemon runs as another
    /// user under the job's session with a program path nobody may read, so
    /// the read is blind there by design (the tab would refuse, which is the
    /// safe answer). The gate is for a developer's Mac, where it must hold.
    func testTheLiveProcessReadSucceedsOnThisMac() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
            "a GitHub runner's provisioning daemon makes the live read blind")
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try DiskProcesses.live([root + "/nothing"], true)
        } catch {
            // The reason names the pid and its program: what to look at.
            XCTFail("the live read is blind on this machine, so every action would refuse: \(error)")
        }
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

    /// A launch `Process` cannot make raises an Objective-C exception that
    /// would take TcrBar (and the proxy) down: refused before it is tried,
    /// as a failed run the callers turn into a refusal.
    func testALaunchProcessCannotMakeIsRefusedNotRaised() {
        let many = (0..<10_000).map { "/tmp/path-\($0)" }
        let tooMany = DiskGit.spawn("/bin/echo", many)
        XCTAssertEqual(tooMany.status, -1)
        XCTAssertTrue(tooMany.output.contains("10000 arguments"), tooMany.output)
        XCTAssertEqual(DiskGit.spawn("/bin/echo", ["a\0b"]).status, -1)
        XCTAssertEqual(DiskGit.spawn(root + "/no-such-program", []).status, -1)
        XCTAssertEqual(DiskGit.spawn("/bin/echo", ["x"], in: root + "/no-such-folder").status, -1)
        XCTAssertEqual(DiskGit.spawn("/bin/echo", Array(many.prefix(DiskGit.maxArguments))).status, 0)
        // A child that exits without reading its input: SIGPIPE would kill
        // this process; the write fails instead and the run is a failure.
        let unread = DiskGit.spawn("/usr/bin/true", [], input: Data(count: 8 << 20))
        XCTAssertEqual(unread.status, -1, unread.output)
    }

    /// A child that exits while a grandchild still holds its output pipe
    /// never reaches end of output: a failed run, not status 0 with empty
    /// output (which a git status caller reads as "clean").
    func testAChildWhoseGrandchildHoldsThePipeIsAFailure() {
        let result = DiskGit.spawn("/bin/sh", ["-c", "sleep 8 & echo started"], timeout: 5)
        XCTAssertEqual(result.status, -1, result.output)
        XCTAssertTrue(result.output.contains("output incomplete"), result.output)
    }

    /// 10,000 untracked paths in a worktree: status answers on stdout, no
    /// argument grows with them, and the check reads them all.
    func testAWorktreeWithTenThousandUntrackedPathsIsRead() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        for n in 0..<10_000 {
            FileManager.default.createFile(atPath: worktree + "/loose-\(n).txt", contents: Data())
        }
        let check = actions().checkRemove(worktree)
        XCTAssertEqual(check.dirty.count, 10_000)
        XCTAssertEqual(check.refusals.count, 1, "\(check.refusals.prefix(2))")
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
        let owners = try XCTUnwrap(inUse(actions(owners: ownChildren, path: [bin]).checkClean(target)))
        XCTAssertTrue(owners.contains { $0.pid == child.processIdentifier && $0.hold == .executable })
        child.terminate()
        child.waitUntilExit()
        let act = actions(owners: ownChildren, path: [bin])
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

    /// A login shell that did not answer leaves PATH unknown: Clean refuses,
    /// and the failure is not kept, so the next Clean asks again.
    func testAnUnknownPathRefusesCleanAndIsAskedAgain() throws {
        let target = root + "/repo/target"
        try write(target + "/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        let shell = root + "/flaky-shell"
        let answered = root + "/answered-once"
        try write(
            shell,
            "#!/bin/sh\nif [ ! -e \(answered) ]; then : > \(answered); exit 1; fi\nPATH=/usr/bin\nexport PATH\neval \"$4\"\n"
        )
        XCTAssertEqual(chmod(shell, 0o755), 0)
        let act = DiskActions(
            home: root + "/home", git: DiskGit(run: Self.gitRun), mergedPulls: { _, _ in nil },
            owners: { _, _ in [] }, pathDirectories: nil, loginShell: shell, targetRoots: [],
            log: DiskActivityLog(url: URL(fileURLWithPath: root + "/state/activity.jsonl")))
        XCTAssertEqual(act.checkClean(target), [.pathUnknown])
        XCTAssertEqual(act.checkClean(target), [], "a failed probe was kept")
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
        let held = actions(owners: ownChildren).clean(target, holder: worktree, automatic: false)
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
        let act = actions(owners: ownChildren)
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
        let refusals = actions(owners: ownChildren).checkLeftover(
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
        XCTAssertEqual(try act.finishTombstones(roots: [root + "/worktrees"]), [])
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan))
        XCTAssertTrue(FileManager.default.fileExists(atPath: busy), "another live TcrBar's delete was taken")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unlisted), "an unlisted folder was deleted")
    }

    /// The list is a file anyone can write: an entry is deleted only with a
    /// tombstone's name, inside a watched folder, as a real directory.
    func testTheSweepDeletesOnlyEntriesThatAreOursByEverySign() throws {
        let worktrees = root + "/worktrees"
        let good = worktrees + "/" + DiskActions.tombstonePrefix + "a-0A1B2C3D"
        let named = worktrees + "/precious"
        let outside = root + "/elsewhere/" + DiskActions.tombstonePrefix + "b-0A1B2C3D"
        let link = worktrees + "/" + DiskActions.tombstonePrefix + "c-0A1B2C3D"
        let target = root + "/kept-by-link"
        for folder in [good, named, outside, target] { try write(folder + "/x", "x") }
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        let list = [good, named, outside, link].map { ["path": $0, "pid": 2_000_000_000] as [String: Any] }
        try FileManager.default.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: list).write(
            to: URL(fileURLWithPath: root + "/state/disk-tombstones.json"))
        let act = actions()
        let refused = try act.finishTombstones(roots: [worktrees])
        act.waitForDeletes()
        XCTAssertEqual(refused.count, 3, "\(refused)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: good))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: named + "/x"), "a folder without a tombstone's name")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside + "/x"), "a tombstone outside the roots")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target + "/x"), "a link's target")
        XCTAssertEqual(try act.finishTombstones(roots: [worktrees]), [], "a refused entry stayed listed")
    }

    /// A build that makes target/ again while the old one is being checked:
    /// the move back fails, so the tombstone is kept on its own list (not
    /// lost), and its row's Clean deletes it once nothing holds it.
    func testATombstoneThatCannotMoveBackIsKeptAndCleanableLater() throws {
        let target = root + "/repo/target"
        try write(target + "/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        try write(target + "/debug/app", "old build")
        final class Reads: @unchecked Sendable { var count = 0 }
        let reads = Reads()
        let act = actions(owners: { folders, _ in
            reads.count += 1
            guard reads.count == 2 else { return [] }
            // The second look, after the move: a build has made target/ again.
            try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
            return [DiskOwner(pid: 4242, name: "cargo", hold: .cwd, path: folders[0])]
        })
        let refusals = act.clean(target, automatic: false)
        guard case .moveFailed? = refusals.last else { return XCTFail("\(refusals)") }
        let kept = try act.keptTombstones()
        XCTAssertEqual(kept.map(\.original), [target])
        let tomb = try XCTUnwrap(kept.first?.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tomb + "/debug/app"))
        XCTAssertEqual(act.deleteKept(root + "/repo/other", roots: [root + "/repo"]), [.notALeftover])
        XCTAssertEqual(act.deleteKept(tomb, roots: [root + "/repo"]), [])
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: tomb))
        XCTAssertEqual(try act.keptTombstones(), [])
    }

    /// Clean of a whole target root leaves its tombstone beside it, outside
    /// every watched folder: the sweep counts that folder too. One it still
    /// refuses is kept, not dropped.
    func testTheSweepWatchesWhereTargetRootsSitAndKeepsWhatItRefuses() throws {
        let target = root + "/build/cargo-target"
        try write(target + "/x", "x")
        let beside = root + "/build/" + DiskActions.tombstonePrefix + "cargo-target-0A1B2C3D"
        let stray = root + "/stray/" + DiskActions.tombstonePrefix + "x-0A1B2C3D"
        for folder in [beside, stray] { try write(folder + "/x", "x") }
        let list = [beside, stray].map { ["path": $0, "pid": 2_000_000_000] as [String: Any] }
        try FileManager.default.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: list).write(
            to: URL(fileURLWithPath: root + "/state/disk-tombstones.json"))
        let act = actions(targets: [target])
        let refused = try act.finishTombstones(roots: [root + "/worktrees"])
        act.waitForDeletes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: beside), "a target root's tombstone was left")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stray))
        XCTAssertEqual(refused.count, 1)
        XCTAssertEqual(try act.keptTombstones().map(\.path), [stray], "a refused tombstone was dropped")
    }

    /// A worktree's tombstone kept aside because it became dirty: Delete
    /// asks git again on the tombstone and refuses; Move back restores it,
    /// to a free name if its own is taken, with git's record repaired.
    func testDeleteOnADirtyKeptWorktreeTombstoneRefusesAndMoveBackRestoresIt() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let tomb = root + "/worktrees/" + DiskActions.tombstonePrefix + "feat-0A1B2C3D"
        try FileManager.default.moveItem(atPath: worktree, toPath: tomb)
        try write(tomb + "/notes.txt", "uncommitted work\n")
        let kept = [
            DiskKeptTombstone(
                path: tomb, original: worktree, reason: "1 uncommitted or untracked files.", at: Date())
        ]
        try FileManager.default.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
        try JSONEncoder().encode(kept).write(
            to: URL(fileURLWithPath: root + "/state/disk-kept-tombstones.json"))
        let act = actions()
        let refusals = act.deleteKept(tomb, roots: [root + "/worktrees"])
        XCTAssertTrue(refusals.contains(.dirty(["notes.txt"])), "\(refusals)")
        act.waitForDeletes()
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: tomb + "/notes.txt"), "uncommitted work was deleted")
        // Its own name is taken now (another checkout made there).
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        let (to, problems) = act.moveBackKept(tomb)
        XCTAssertEqual(to, worktree + "-restored")
        XCTAssertEqual(problems, [])
        XCTAssertEqual(
            Self.gitRun(worktree + "-restored", ["status", "--porcelain"]).output.trimmingCharacters(
                in: .whitespacesAndNewlines), "?? notes.txt", "git does not know the restored worktree")
        XCTAssertEqual(try act.keptTombstones(), [])
    }

    /// A copy put back at the original name (`cp -R` of the tombstone)
    /// points at the same git record: Delete on the tombstone must not take
    /// that record from it.
    func testDeleteOnAKeptTombstoneLeavesARecordARestoredCopyUses() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let tomb = root + "/worktrees/" + DiskActions.tombstonePrefix + "feat-0A1B2C3D"
        try FileManager.default.moveItem(atPath: worktree, toPath: tomb)
        let cp = Process()
        cp.executableURL = URL(fileURLWithPath: "/bin/cp")
        cp.arguments = ["-R", tomb, worktree]
        try cp.run()
        cp.waitUntilExit()
        XCTAssertEqual(cp.terminationStatus, 0)
        let kept = [DiskKeptTombstone(path: tomb, original: worktree, reason: "test", at: Date())]
        try FileManager.default.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
        try JSONEncoder().encode(kept).write(
            to: URL(fileURLWithPath: root + "/state/disk-kept-tombstones.json"))
        let act = actions()
        let refusals = act.deleteKept(tomb, roots: [root + "/worktrees"])
        XCTAssertTrue(refusals.contains(.recordInUse(worktree)), "\(refusals)")
        act.waitForDeletes()
        XCTAssertEqual(
            Self.gitRun(worktree, ["status", "--porcelain"]).status, 0, "the restored copy lost its git")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tomb))
    }

    /// A worktree with a copy in another watched folder keeps its record:
    /// Remove would leave the copy with no git.
    func testAWorktreeWithACopyElsewhereIsNotRemoved() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let elsewhere = root + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try copyTree(worktree, to: elsewhere + "/feat")
        XCTAssertTrue(actions().checkRemove(worktree).removable, "not watched, so not seen")
        let act = actions(checkouts: [elsewhere])
        let check = act.checkRemove(worktree)
        XCTAssertTrue(
            check.refusals.contains(.recordShared([worktree, elsewhere + "/feat"])), "\(check.refusals)")
        act.remove(worktree, shown: check, automatic: false)
        act.waitForDeletes()
        XCTAssertEqual(Self.gitRun(elsewhere + "/feat", ["status", "--porcelain"]).status, 0)
    }

    /// Move back while a copy sits at the original name: the tombstone goes
    /// to `<name>-restored`, and `git worktree repair` is not run, since it
    /// would hand the one record to whichever folder ran it.
    func testMoveBackBesideACopyAtTheOriginalNameLeavesTheRecordAlone() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        let tomb = root + "/worktrees/" + DiskActions.tombstonePrefix + "feat-0A1B2C3D"
        try FileManager.default.moveItem(atPath: worktree, toPath: tomb)
        try copyTree(tomb, to: worktree)
        let kept = [DiskKeptTombstone(path: tomb, original: worktree, reason: "test", at: Date())]
        try FileManager.default.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
        try JSONEncoder().encode(kept).write(
            to: URL(fileURLWithPath: root + "/state/disk-kept-tombstones.json"))
        let record = Self.gitRun(worktree, ["rev-parse", "--absolute-git-dir"]).output
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let backlink = try String(contentsOfFile: record + "/gitdir", encoding: .utf8)
        let (to, refusals) = actions().moveBackKept(tomb)
        XCTAssertEqual(to, worktree + "-restored")
        XCTAssertEqual(refusals, [.recordShared([worktree + "-restored", worktree])])
        XCTAssertEqual(
            try String(contentsOfFile: record + "/gitdir", encoding: .utf8), backlink,
            "git worktree repair ran and moved the record")
    }

    /// Delete on a kept worktree tombstone counts what only its reflog
    /// reaches, as Remove's sheet does.
    func testAKeptWorktreeTombstoneCountsCommitsOnlyItsHistoryReaches() throws {
        let (main, worktree) = try makeWorktree()
        try merge(main)
        try write(worktree + "/scratch.txt", "try\n")
        try git(worktree, "add", "scratch.txt")
        try git(worktree, "commit", "-q", "-m", "scratch")
        try git(worktree, "reset", "-q", "--hard", "HEAD~1")
        let tomb = root + "/worktrees/" + DiskActions.tombstonePrefix + "feat-0A1B2C3D"
        try FileManager.default.moveItem(atPath: worktree, toPath: tomb)
        let act = actions()
        XCTAssertEqual(act.keptHistoryOnly(tomb), 1)
        try write(root + "/repo/" + DiskActions.tombstonePrefix + "target-0A1B2C3D/CACHEDIR.TAG", "x")
        XCTAssertEqual(
            act.keptHistoryOnly(root + "/repo/" + DiskActions.tombstonePrefix + "target-0A1B2C3D"), 0)
    }

    /// A build folder goes back only under its own name: as `target-restored`
    /// nothing would know it as build output. While `target/` is taken it
    /// stays kept, where its row offers Delete.
    func testABuildFolderMovesBackOnlyUnderItsOwnName() throws {
        let target = root + "/repo/target"
        let tomb = root + "/repo/" + DiskActions.tombstonePrefix + "target-0A1B2C3D"
        try write(tomb + "/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        let kept = [DiskKeptTombstone(path: tomb, original: target, reason: "test", at: Date())]
        try FileManager.default.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
        try JSONEncoder().encode(kept).write(
            to: URL(fileURLWithPath: root + "/state/disk-kept-tombstones.json"))
        let act = actions()
        let (to, refusals) = act.moveBackKept(tomb)
        XCTAssertNil(to)
        guard case .moveFailed? = refusals.first else { return XCTFail("\(refusals)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target + "-restored"))
        XCTAssertEqual(try act.keptTombstones().map(\.path), [tomb])
        try FileManager.default.removeItem(atPath: target)
        XCTAssertEqual(act.moveBackKept(tomb).to, target)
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

    /// `cp -R`, the way a person copies a worktree.
    private func copyTree(_ from: String, to: String) throws {
        let cp = Process()
        cp.executableURL = URL(fileURLWithPath: "/bin/cp")
        cp.arguments = ["-R", from, to]
        try cp.run()
        cp.waitUntilExit()
        XCTAssertEqual(cp.terminationStatus, 0)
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
        spawned.insert(process.processIdentifier)
        usleep(300_000)
        return process
    }
}

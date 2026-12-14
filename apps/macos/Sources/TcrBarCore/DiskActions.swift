import Darwin
import Foundation

/// A live process holding something inside a folder the Disk tab would delete.
public struct DiskOwner: Equatable, Sendable {
    public enum Hold: String, Equatable, Sendable {
        case cwd = "working directory"
        case executable
        case openFile = "open file"
        case argument
    }

    public var pid: Int32
    public var name: String
    public var hold: Hold
    public var path: String

    public init(pid: Int32, name: String, hold: Hold, path: String) {
        self.pid = pid
        self.name = name
        self.hold = hold
        self.path = path
    }
}

/// The processes of this user that hold something inside some folders: their
/// working directory, their executable, an open file, and (for leftovers) a
/// path in their arguments.
///
/// A read that sees nothing cannot tell "no owner" from "could not look", so
/// an empty process list, or a process of this user whose working directory
/// cannot be read, is ``Blind`` and every caller refuses (Gil, 2026-12-15).
public enum DiskProcesses {
    public struct Blind: Error, Equatable, CustomStringConvertible {
        public let reason: String
        public var description: String { "could not read the running processes: \(reason)" }
    }

    public typealias Reader = @Sendable (_ folders: [String], _ arguments: Bool) throws -> [DiskOwner]

    public static let live: Reader = { folders, arguments in try owners(inside: folders, arguments: arguments)
    }

    public static func owners(inside folders: [String], arguments: Bool) throws -> [DiskOwner] {
        let reported = proc_listallpids(nil, 0)
        guard reported > 0 else { throw Blind(reason: "the process list came back empty") }
        var pids = [pid_t](repeating: 0, count: Int(reported) + 64)
        let written = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size))
        }
        guard written > 0 else { throw Blind(reason: "the process list came back empty") }
        func inside(_ path: String) -> String? {
            folders.first { path == $0 || path.hasPrefix($0 + "/") }
        }
        let uid = getuid()
        var read = 0
        var out: [DiskOwner] = []
        for pid in pids.prefix(Int(written)) where pid > 0 {
            var info = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            // Gone between the listing and the read; another user's process
            // cannot hold this user's folders open for writing anyway.
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize, info.pbi_uid == uid
            else { continue }
            let name = withUnsafeBytes(of: info.pbi_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            var vnode = proc_vnodepathinfo()
            let vnodeSize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, vnodeSize) == vnodeSize else {
                // Gone, or exiting, between the two reads (on a busy Mac some
                // process always is): it holds nothing for long. Its status is read
                // again; only a live process that cannot be read is blindness.
                var again = proc_bsdinfo()
                if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &again, infoSize) != infoSize
                    || again.pbi_status == UInt32(SZOMB) || again.pbi_flags & UInt32(PROC_FLAG_INEXIT) != 0
                {
                    continue
                }
                throw Blind(reason: "the working directory of pid \(pid) (\(name)) could not be read")
            }
            read += 1
            func hold(_ kind: DiskOwner.Hold, _ path: String) {
                if inside(path) != nil { out.append(DiskOwner(pid: pid, name: name, hold: kind, path: path)) }
            }
            hold(.cwd, withUnsafeBytes(of: vnode.pvi_cdir.vip_path) { cString($0) })
            var exe = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            if proc_pidpath(pid, &exe, UInt32(exe.count)) > 0 { hold(.executable, String(cString: exe)) }
            for path in openFiles(pid) where inside(path) != nil {
                hold(.openFile, path)
                break
            }
            if arguments, let argv = ProcessTable.arguments(pid: pid),
                let hit = argv.dropFirst().first(where: { argument in
                    folders.contains { argument.contains($0) }
                })
            {
                out.append(DiskOwner(pid: pid, name: name, hold: .argument, path: hit))
            }
        }
        guard read > 0 else { throw Blind(reason: "no process of this user could be read") }
        return out
    }

    static func cString(_ raw: UnsafeRawBufferPointer) -> String {
        String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// The paths of a process's open vnodes, one `proc_pidfdinfo` each.
    static func openFiles(_ pid: pid_t) -> [String] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let count = Int(bytes) / MemoryLayout<proc_fdinfo>.size + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let got = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard got > 0 else { return [] }
        var out: [String] = []
        for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.size)
        where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else {
                continue
            }
            out.append(withUnsafeBytes(of: info.pvip.vip_path) { cString($0) })
        }
        return out
    }
}

/// `git`, run as a child with optional locks off, so a read takes no lock a
/// live session's git would wait on.
public struct DiskGit: Sendable {
    public var run: @Sendable (_ directory: String, _ arguments: [String]) -> (status: Int32, output: String)

    public init(
        run:
            @escaping @Sendable (_ directory: String, _ arguments: [String]) -> (
                status: Int32, output: String
            )
    ) {
        self.run = run
    }

    public static let live = DiskGit { directory, arguments in
        DiskGit.spawn(
            "/usr/bin/git", ["-C", directory] + arguments, environment: ["GIT_OPTIONAL_LOCKS": "0"])
    }

    static func spawn(
        _ tool: String, _ arguments: [String], environment: [String: String] = [:],
        in directory: String? = nil
    )
        -> (status: Int32, output: String)
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return (-1, "could not run \(tool): \(error)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// The head commits of merged pull requests for a branch, from `gh`, or `nil`
/// when that cannot be known (no `gh`, no network, not a GitHub repository):
/// unknown counts as unmerged.
public typealias DiskMergedPulls = @Sendable (_ repository: String, _ branch: String) -> [String]?

public enum DiskGitHub {
    public static let live: DiskMergedPulls = { repository, branch in
        let candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
        guard let gh = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }
        let result = DiskGit.spawn(
            gh,
            ["pr", "list", "--state", "merged", "--head", branch, "--json", "headRefOid", "--limit", "20"],
            in: repository)
        guard result.status == 0,
            let rows = try? JSONDecoder().decode([[String: String]].self, from: Data(result.output.utf8))
        else { return nil }
        return rows.compactMap { $0["headRefOid"] }
    }
}

/// Why an action is refused, each in a sentence the sheet can show.
public enum DiskRefusal: Equatable, Sendable, CustomStringConvertible {
    case protectedCheckout
    case notALinkedWorktree
    case notMerged
    case dirty([String])
    /// Gitignored files outside build output: shown in the confirm sheet, and
    /// they block any automatic removal.
    case ignoredFiles([String])
    case inUse([DiskOwner])
    case blind(String)
    case git(String)
    case notBuildOutput
    case linkedFromPath(String)
    case notALeftover
    case tooRecent(TimeInterval)
    case moveFailed(String)

    public var description: String {
        switch self {
        case .protectedCheckout: return "A checkout under ~/personal or ~/git is never removed."
        case .notALinkedWorktree: return "Not a linked worktree: its .git is not a pointer file."
        case .notMerged: return "Not merged: HEAD is on no merged branch or merged pull request."
        case .dirty(let paths): return "\(paths.count) uncommitted or untracked files."
        case .ignoredFiles(let paths): return "\(paths.count) ignored files outside build output."
        case .inUse(let owners):
            let first = owners[0]
            return "In use: \(first.name) (pid \(first.pid)) has its \(first.hold.rawValue) inside."
        case .blind(let reason):
            return "The running processes could not be read (\(reason)), so nothing is deleted."
        case .git(let reason): return "git could not answer: \(reason)"
        case .notBuildOutput: return "Not a build-output folder."
        case .linkedFromPath(let link): return "\(link) on PATH points inside it."
        case .notALeftover: return "Not a known leftover in a leftovers folder."
        case .tooRecent(let age): return "Touched \(Int(age / 3_600)) h ago, under the age to delete."
        case .moveFailed(let reason): return "Could not move it aside: \(reason)"
        }
    }
}

/// What Remove found about one worktree, read fresh.
public struct DiskRemoveCheck: Equatable, Sendable {
    public var path: String
    public var mainRepository: String?
    public var branch: String?
    public var head: String?
    /// How it is merged: "into origin/main" or "as PR head <sha>".
    public var merged: String?
    public var dirty: [String] = []
    public var ignored: [String] = []
    public var owners: [DiskOwner] = []
    public var refusals: [DiskRefusal] = []

    public init(path: String) { self.path = path }

    /// Nothing refuses: removable by hand (ignored files are listed, not refused).
    public var removable: Bool { refusals.isEmpty }
    /// Removable with nobody looking: also no ignored files outside build output.
    public var removableAutomatically: Bool { removable && ignored.isEmpty }

    /// The command that brings it back.
    public var restore: String? {
        guard let mainRepository else { return nil }
        if let branch { return "git -C \(mainRepository) worktree add \(path) \(branch)" }
        return head.map { "git -C \(mainRepository) worktree add --detach \(path) \($0)" }
    }
}

/// One line of the activity log, `~/.cache/tcr/disk-activity.jsonl`.
public struct DiskActivity: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable {
        case removeWorktree, cleanBuildOutput, deleteLeftover
    }

    public var at: Date
    public var action: Action
    public var path: String
    public var automatic: Bool
    /// The volume's free bytes after the delete less before it, one reading
    /// each side of a `sync`: what the disk says, not what was predicted.
    public var freedMeasured: Int64?
    public var restore: String?
    public var error: String?
}

public struct DiskActivityLog: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public static func standard(home: String) -> DiskActivityLog {
        DiskActivityLog(url: URL(fileURLWithPath: home + "/.cache/tcr/disk-activity.jsonl"))
    }

    public func append(_ entry: DiskActivity) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        var line = try encoder.encode(entry)
        line.append(UInt8(ascii: "\n"))
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } else {
            try line.write(to: url)
        }
    }

    public func entries() -> [DiskActivity] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return data.split(separator: UInt8(ascii: "\n")).compactMap {
            try? decoder.decode(DiskActivity.self, from: $0)
        }
    }
}

/// The checks and the deletes. Every action re-reads everything at the moment
/// it acts, then moves the folder aside to a sibling tombstone (one rename,
/// so the name is gone at once), and deletes the tombstone at background QoS.
/// A tombstone a quit or a crash left behind is finished on the next start
/// (``finishTombstones()``). Nothing here ever passes `--force` to git.
public final class DiskActions: @unchecked Sendable {
    public static let tombstonePrefix = ".tcr-tombstone-"

    private let protected: [String]
    private let git: DiskGit
    private let mergedPulls: DiskMergedPulls
    private let owners: DiskProcesses.Reader
    private let pathDirectories: [String]
    private let log: DiskActivityLog
    private let now: @Sendable () -> Date
    private let deletes = DispatchQueue(label: "tcr.disk.delete", qos: .background)
    private let lock = NSLock()
    /// HEADs found merged; once true, never asked again.
    private var mergedHeads: [String: String] = [:]

    public init(
        home: String, git: DiskGit = .live, mergedPulls: @escaping DiskMergedPulls = DiskGitHub.live,
        owners: @escaping DiskProcesses.Reader = DiskProcesses.live,
        pathDirectories: [String] = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map(String.init),
        log: DiskActivityLog? = nil, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        protected = [home + "/personal", home + "/git"].map { DiskRoots.canonical($0) ?? $0 }
        self.git = git
        self.mergedPulls = mergedPulls
        self.owners = owners
        self.pathDirectories = pathDirectories
        self.log = log ?? .standard(home: home)
        self.now = now
    }

    // MARK: Remove a worktree

    public func checkRemove(_ path: String) -> DiskRemoveCheck {
        let held = Result { try owners([path], false) }
        return checkRemove(path, owners: held)
    }

    /// Several worktrees with ONE read of the process table, for the rows on
    /// screen: a read walks every process's open files, so it is not done per row.
    public func checkRemove(_ paths: [String]) -> [String: DiskRemoveCheck] {
        let held = Result { try owners(paths, false) }
        return Dictionary(
            uniqueKeysWithValues: paths.map { path in
                (
                    path,
                    checkRemove(
                        path,
                        owners: held.map { $0.filter { $0.path == path || $0.path.hasPrefix(path + "/") } })
                )
            })
    }

    func checkRemove(_ path: String, owners held: Result<[DiskOwner], Error>) -> DiskRemoveCheck {
        var check = DiskRemoveCheck(path: path)
        if protected.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            check.refusals.append(.protectedCheckout)
            return check
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &isDirectory),
            !isDirectory.boolValue
        else {
            check.refusals.append(.notALinkedWorktree)
            return check
        }
        let common = git.run(path, ["rev-parse", "--path-format=absolute", "--git-common-dir"])
        let head = git.run(path, ["rev-parse", "HEAD"])
        guard common.status == 0, head.status == 0 else {
            check.refusals.append(.git("rev-parse failed in \(path)"))
            return check
        }
        let commonDir = common.output.trimmingCharacters(in: .whitespacesAndNewlines)
        check.mainRepository = (commonDir as NSString).deletingLastPathComponent
        check.head = head.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = git.run(path, ["symbolic-ref", "--quiet", "--short", "HEAD"])
        if branch.status == 0 { check.branch = branch.output.trimmingCharacters(in: .whitespacesAndNewlines) }
        check.merged = merged(check)
        if check.merged == nil { check.refusals.append(.notMerged) }
        readStatus(&check)
        switch held {
        case .success(let found):
            check.owners = found
            if !found.isEmpty { check.refusals.append(.inUse(found)) }
        case .failure(let error):
            check.refusals.append(.blind("\(error)"))
        }
        return check
    }

    /// HEAD reachable from the default branch, or the head commit of a merged
    /// pull request containing HEAD (this repository squash-merges, so a
    /// merged branch's commits are on no default branch). Asked of `gh` only
    /// for this one worktree, and remembered once true.
    func merged(_ check: DiskRemoveCheck) -> String? {
        guard let head = check.head else { return nil }
        lock.lock()
        let known = mergedHeads[head]
        lock.unlock()
        if let known { return known }
        var answer: String?
        let remoteHead = git.run(
            check.path, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"])
        let defaults =
            (remoteHead.status == 0
                ? [remoteHead.output.trimmingCharacters(in: .whitespacesAndNewlines)] : [])
            + ["origin/main", "origin/master"]
        for base in defaults
        where git.run(check.path, ["rev-parse", "--verify", "--quiet", base]).status == 0 {
            if git.run(check.path, ["merge-base", "--is-ancestor", "HEAD", base]).status == 0 {
                answer = "into \(base)"
            }
            break
        }
        if answer == nil, let branch = check.branch, let repository = check.mainRepository,
            let heads = mergedPulls(repository, branch)
        {
            for oid in heads
            where git.run(check.path, ["merge-base", "--is-ancestor", "HEAD", oid]).status == 0 {
                answer = "by pull request (head \(oid.prefix(9)))"
                break
            }
        }
        if let answer {
            lock.lock()
            mergedHeads[head] = answer
            lock.unlock()
        }
        return answer
    }

    /// Untracked files outside build output are dirty, as is any change to a
    /// tracked one; a stash is not (it lives in the main repository).
    /// Gitignored files outside build output are listed.
    func readStatus(_ check: inout DiskRemoveCheck) {
        let status = git.run(
            check.path, ["status", "--porcelain=v1", "-z", "--ignored", "--untracked-files=normal"])
        guard status.status == 0 else {
            check.refusals.append(.git("status failed in \(check.path)"))
            return
        }
        var fields = status.output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[
            ...]
        while let field = fields.popFirst() {
            guard field.count > 3 else { continue }
            let code = field.prefix(2)
            let relative = String(field.dropFirst(3))
            if code.first == "R" || code.first == "C" { _ = fields.popFirst() }
            let buildOutput = Self.isBuildOutput(check.path, relative)
            switch code {
            case "??": if !buildOutput { check.dirty.append(relative) }
            case "!!": if !buildOutput { check.ignored.append(relative) }
            default: check.dirty.append(relative)
            }
        }
        if !check.dirty.isEmpty { check.refusals.append(.dirty(check.dirty)) }
    }

    /// A path inside a folder the build-output table names (with its marker),
    /// or a tombstone this class left.
    static func isBuildOutput(_ root: String, _ relative: String) -> Bool {
        var prefix = root
        for component in relative.split(separator: "/") {
            if component.hasPrefix(tombstonePrefix) { return true }
            prefix += "/" + component
            let fd = open(prefix, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            if BuildOutputTable.kind(name: String(component), directoryFD: fd) != nil { return true }
        }
        return false
    }

    /// Re-checks, moves the worktree aside, drops git's record of it and
    /// deletes it in the background. `onLogged` runs once the delete is done
    /// and its measured line is in the log.
    @discardableResult
    public func remove(
        _ path: String, automatic: Bool, onLogged: @escaping @Sendable (DiskActivity) -> Void = { _ in }
    ) -> DiskRemoveCheck {
        let check = checkRemove(path)
        guard automatic ? check.removableAutomatically : check.removable else { return check }
        var refused = check
        do {
            let tomb = try Self.bury(path)
            if let main = check.mainRepository { _ = git.run(main, ["worktree", "prune"]) }
            finish(
                tomb, path: path, action: .removeWorktree, automatic: automatic, restore: check.restore,
                onLogged: onLogged)
        } catch {
            refused.refusals.append(.moveFailed("\(error)"))
        }
        return refused
    }

    // MARK: Clean build output

    /// Build output only: a folder the table names with its marker, or a
    /// cargo target root (`CACHEDIR.TAG`). Refused while a PATH symlink points
    /// inside it or a process runs from, works in or has a file open in it.
    public func checkClean(_ folder: String) -> [DiskRefusal] {
        var refusals: [DiskRefusal] = []
        let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let isBuild =
            fd >= 0
            && (BuildOutputTable.kind(name: (folder as NSString).lastPathComponent, directoryFD: fd) != nil
                || faccessat(fd, "CACHEDIR.TAG", F_OK, AT_SYMLINK_NOFOLLOW) == 0)
        if fd >= 0 { close(fd) }
        guard isBuild else { return [.notBuildOutput] }
        if let link = linkFromPath(into: folder) { refusals.append(.linkedFromPath(link)) }
        do {
            let found = try owners([folder], false)
            if !found.isEmpty { refusals.append(.inUse(found)) }
        } catch {
            refusals.append(.blind("\(error)"))
        }
        return refusals
    }

    func linkFromPath(into folder: String) -> String? {
        for directory in pathDirectories {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] {
                let link = directory + "/" + name
                guard (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) != nil,
                    let target = DiskRoots.canonical(link)
                else { continue }
                if target == folder || target.hasPrefix(folder + "/") { return link }
            }
        }
        return nil
    }

    @discardableResult
    public func clean(
        _ folder: String, automatic: Bool, onLogged: @escaping @Sendable (DiskActivity) -> Void = { _ in }
    ) -> [DiskRefusal] {
        var refusals = checkClean(folder)
        guard refusals.isEmpty else { return refusals }
        do {
            let tomb = try Self.bury(folder)
            finish(
                tomb, path: folder, action: .cleanBuildOutput, automatic: automatic, restore: nil,
                onLogged: onLogged)
        } catch {
            refusals.append(.moveFailed("\(error)"))
        }
        return refusals
    }

    // MARK: Leftovers

    /// A member of a leftover pattern's row: an entry of a leftovers root the
    /// root's own table matches (or a child of a launch-copy heap it matches),
    /// untouched for `minimumAge`, and owned by no live process: not its
    /// working directory, executable, an open file or a path in its arguments.
    public func checkLeftover(_ member: String, root: DiskRoot, minimumAge: TimeInterval) -> [DiskRefusal] {
        let parent = (member as NSString).deletingLastPathComponent
        let name = (member as NSString).lastPathComponent
        let heap = (parent as NSString).lastPathComponent
        let allowed =
            (parent == root.path && root.patterns.contains { !$0.membersAreChildren && $0.matches(name) })
            || ((parent as NSString).deletingLastPathComponent == root.path
                && root.patterns.contains { $0.membersAreChildren && $0.matches(heap) })
        guard allowed else { return [.notALeftover] }
        var refusals: [DiskRefusal] = []
        let age = now().timeIntervalSince(DiskRoots.modified(member))
        if age < minimumAge { refusals.append(.tooRecent(age)) }
        do {
            let found = try owners([member], true)
            if !found.isEmpty { refusals.append(.inUse(found)) }
        } catch {
            refusals.append(.blind("\(error)"))
        }
        return refusals
    }

    @discardableResult
    public func deleteLeftover(
        _ member: String, root: DiskRoot, minimumAge: TimeInterval, automatic: Bool,
        onLogged: @escaping @Sendable (DiskActivity) -> Void = { _ in }
    ) -> [DiskRefusal] {
        var refusals = checkLeftover(member, root: root, minimumAge: minimumAge)
        guard refusals.isEmpty else { return refusals }
        do {
            let tomb = try Self.bury(member)
            finish(
                tomb, path: member, action: .deleteLeftover, automatic: automatic, restore: nil,
                onLogged: onLogged)
        } catch {
            refusals.append(.moveFailed("\(error)"))
        }
        return refusals
    }

    // MARK: Tombstones

    /// Renames `path` to a sibling `.tcr-tombstone-<name>-<id>`: one rename, on
    /// the same volume, so the name is free at once and nothing is copied.
    static func bury(_ path: String) throws -> String {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let tomb = parent + "/" + tombstonePrefix + name + "-" + UUID().uuidString.prefix(8)
        guard rename(path, tomb) == 0 else { throw DirectorySizerError(path: path, errno: errno) }
        return tomb
    }

    /// Deletes a tombstone at background QoS, one at a time so each delete's
    /// measured free-space change is its own, and logs it.
    private func finish(
        _ tomb: String, path: String, action: DiskActivity.Action, automatic: Bool, restore: String?,
        onLogged: @escaping @Sendable (DiskActivity) -> Void
    ) {
        deletes.async { [self] in
            sync()
            let before = DiskVolume.read(tomb.isEmpty ? "/" : (tomb as NSString).deletingLastPathComponent)?
                .free
            var entry = DiskActivity(
                at: now(), action: action, path: path, automatic: automatic, restore: restore)
            do {
                try FileManager.default.removeItem(atPath: tomb)
            } catch {
                entry.error = "\(error)"
            }
            sync()
            let after = DiskVolume.read((tomb as NSString).deletingLastPathComponent)?.free
            if let before, let after { entry.freedMeasured = after - before }
            do {
                try log.append(entry)
            } catch {
                entry.error =
                    (entry.error.map { $0 + "; " } ?? "") + "could not write the activity log: \(error)"
            }
            onLogged(entry)
        }
    }

    /// Blocks until every delete started so far is done (tests, and a quit).
    public func waitForDeletes() {
        deletes.sync {}
    }

    /// Tombstones a quit or a crash left in `folders` (a worktree root, a
    /// leftovers root, a checkout's build-output parent): deleted now, at
    /// background QoS, and logged.
    public func finishTombstones(in folders: [String]) {
        for folder in folders {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            where name.hasPrefix(Self.tombstonePrefix) {
                let tomb = folder + "/" + name
                finish(tomb, path: tomb, action: .deleteLeftover, automatic: true, restore: nil) { _ in }
            }
        }
    }
}

import Darwin
import Foundation

/// A live process holding something inside a folder the Disk tab would delete.
public struct DiskOwner: Equatable, Sendable {
    public enum Hold: String, Equatable, Sendable {
        case cwd = "working directory"
        case executable
        case openFile = "open file"
        case mapped = "mapped file"
        case socket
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

/// The processes that hold something inside some folders: their working
/// directory, their executable, an open file, a mapped file, a unix socket
/// bound or connected inside, and (when asked) a path in their arguments.
///
/// A read that sees nothing cannot tell "no owner" from "could not look", so
/// every read that fails for a process still alive is ``Blind`` and every
/// caller refuses (Gil, 2026-12-15): the process list, a working directory,
/// the executable, the file list, one file, the memory map, the arguments,
/// and a process of another user started from this user's session (`sudo`),
/// whose files this user cannot read.
public enum DiskProcesses {
    public struct Blind: Error, Equatable, CustomStringConvertible {
        public let reason: String
        public var description: String { "could not read the running processes: \(reason)" }
    }

    public typealias Reader = @Sendable (_ folders: [String], _ arguments: Bool) throws -> [DiskOwner]

    public static let live: Reader = { folders, arguments in try owners(inside: folders, arguments: arguments)
    }

    public static func owners(inside folders: [String], arguments: Bool) throws -> [DiskOwner] {
        let forms = spellings(of: folders)
        func inside(_ path: String) -> Bool {
            forms.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        let pids = try listPids()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        var infos: [pid_t: proc_bsdinfo] = [:]
        for pid in pids where pid > 0 {
            var info = proc_bsdinfo()
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize { infos[pid] = info }
        }
        let uid = getuid()
        let me = getpid()
        /// Started from this user's session: an ancestor runs as this user.
        func fromSession(_ info: proc_bsdinfo) -> Bool {
            var parent = pid_t(info.pbi_ppid)
            for _ in 0..<64 where parent > 1 {
                guard let up = infos[parent] else { return false }
                if up.pbi_uid == uid { return true }
                parent = pid_t(up.pbi_ppid)
            }
            return false
        }
        var out: [DiskOwner] = []
        for (pid, info) in infos where pid != me {
            let name = withUnsafeBytes(of: info.pbi_comm) { cString($0) }
            if info.pbi_uid != uid {
                // A daemon of another user cannot hold this user's work; one
                // this user started with sudo can, and cannot be read.
                if fromSession(info), !gone(pid) {
                    throw Blind(reason: "pid \(pid) (\(name)) runs as another user from this session")
                }
                continue
            }
            do {
                try read(pid, name: name, arguments: arguments, inside: inside, forms: forms, into: &out)
            } catch let blind as Blind {
                if gone(pid) { continue }
                throw blind
            }
        }
        return out
    }

    /// Every spelling a path to `folders` can take: `/var`, `/tmp` and `/etc`
    /// are links to `/private/...`, and a process's arguments carry whichever
    /// one it was given (the temp folders are `/var/folders/...` in argv).
    static func spellings(of folders: [String]) -> [String] {
        var out = folders
        for folder in folders {
            for link in ["/var", "/tmp", "/etc"] {
                if folder.hasPrefix("/private" + link + "/") || folder == "/private" + link {
                    out.append(String(folder.dropFirst("/private".count)))
                } else if folder.hasPrefix(link + "/") || folder == link {
                    out.append("/private" + folder)
                }
            }
        }
        return out
    }

    /// The process list, whole: a list that filled its buffer may have been
    /// cut, so it is read again larger.
    static func listPids() throws -> [pid_t] {
        var capacity = Int(proc_listallpids(nil, 0)) + 256
        for _ in 0..<4 {
            guard capacity > 256 else { break }
            var pids = [pid_t](repeating: 0, count: capacity)
            let written = pids.withUnsafeMutableBufferPointer {
                proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size))
            }
            guard written > 0 else { break }
            if Int(written) < capacity { return Array(pids.prefix(Int(written))) }
            capacity *= 2
        }
        throw Blind(reason: "the process list could not be read whole")
    }

    /// Gone, a zombie, or exiting: it holds nothing for long.
    static func gone(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) != size || info.pbi_status == UInt32(SZOMB)
            || info.pbi_flags & UInt32(PROC_FLAG_INEXIT) != 0
    }

    private static func read(
        _ pid: pid_t, name: String, arguments: Bool, inside: (String) -> Bool, forms: [String],
        into out: inout [DiskOwner]
    ) throws {
        func hold(_ kind: DiskOwner.Hold, _ path: String) {
            if inside(path) { out.append(DiskOwner(pid: pid, name: name, hold: kind, path: path)) }
        }
        var vnode = proc_vnodepathinfo()
        let vnodeSize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, vnodeSize) == vnodeSize else {
            throw Blind(reason: "the working directory of pid \(pid) (\(name)) could not be read")
        }
        hold(.cwd, withUnsafeBytes(of: vnode.pvi_cdir.vip_path) { cString($0) })
        var exe = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        var executableKnown = true
        if proc_pidpath(pid, &exe, UInt32(exe.count)) > 0 {
            hold(.executable, String(cString: exe))
        } else if errno == ENOENT {
            // The program file was deleted after it started (an upgrade): the
            // path it was started from is read from its arguments below.
            executableKnown = false
        } else {
            throw Blind(reason: "the program of pid \(pid) (\(name)) could not be read")
        }
        try files(pid, name: name) { kind, path in hold(kind, path) }
        try regions(pid, name: name) { path in hold(.mapped, path) }
        if arguments || !executableKnown {
            guard let argv = ProcessTable.arguments(pid: pid) else {
                throw Blind(reason: "the arguments of pid \(pid) (\(name)) could not be read")
            }
            if !executableKnown, let program = argv.first { hold(.executable, program) }
            if arguments, let hit = argv.dropFirst().first(where: { names($0, forms) }) {
                out.append(DiskOwner(pid: pid, name: name, hold: .argument, path: hit))
            }
        }
    }

    /// An argument naming one of `forms` or a path inside it: the form, then
    /// the end, a `/`, or a separator (`--dir=/x`, `"/x"`, `/x,/y`).
    static func names(_ argument: String, _ forms: [String]) -> Bool {
        for form in forms {
            var search = argument.startIndex..<argument.endIndex
            while let found = argument.range(of: form, range: search) {
                if found.upperBound == argument.endIndex { return true }
                if "/\"' ,;:=".contains(argument[found.upperBound]) { return true }
                search = found.upperBound..<argument.endIndex
            }
        }
        return false
    }

    static func cString(_ raw: UnsafeRawBufferPointer) -> String {
        String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Each open file's path, and each unix socket's bound and peer paths.
    /// Three failures are skipped, or every action would refuse (56 such
    /// descriptors on this Mac, 2026-12-15): `ENOENT`, a file with no name
    /// left (deleted, or a revoked tty: lsof shows "(revoked)"), so in no
    /// folder; `EBADF`, closed between the list and its read; and `EPERM`,
    /// a path in a protected data vault (`.../0/com.apple.lockoutagent`) or
    /// any descriptor of some sandboxed Apple agents (QuickLook,
    /// ScreenTimeAgent), which at most read a file. Any other failure is
    /// blindness.
    static func files(_ pid: pid_t, name: String, _ found: (DiskOwner.Hold, String) -> Void) throws {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else {
            throw Blind(reason: "the open files of pid \(pid) (\(name)) could not be listed")
        }
        var fds = [proc_fdinfo](
            repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.size + 32)
        let got = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard got > 0 else {
            throw Blind(reason: "the open files of pid \(pid) (\(name)) could not be listed")
        }
        for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.size) {
            switch Int32(fd.proc_fdtype) {
            case PROX_FDTYPE_VNODE:
                var info = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else {
                    if [EBADF, EPERM, ENOENT].contains(errno) { continue }
                    throw Blind(
                        reason:
                            "open file \(fd.proc_fd) of pid \(pid) (\(name)) could not be read (\(String(cString: strerror(errno))))"
                    )
                }
                found(.openFile, withUnsafeBytes(of: info.pvip.vip_path) { cString($0) })
            case PROX_FDTYPE_SOCKET:
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else {
                    if [EBADF, EPERM, ENOENT].contains(errno) { continue }
                    throw Blind(reason: "socket \(fd.proc_fd) of pid \(pid) (\(name)) could not be read")
                }
                guard info.psi.soi_family == AF_UNIX, info.psi.soi_kind == Int32(SOCKINFO_UN) else {
                    continue
                }
                let unix = info.psi.soi_proto.pri_un
                for address in [unix.unsi_addr.ua_sun, unix.unsi_caddr.ua_sun] {
                    let path = withUnsafeBytes(of: address.sun_path) { cString($0) }
                    if !path.isEmpty { found(.socket, path) }
                }
            default:
                continue
            }
        }
    }

    /// Each file mapped into the process. `PROC_PIDREGIONPATHINFO2` (22, the
    /// flavor `lsof` uses) steps from one file-backed region to the next:
    /// about 13,000 calls for every process here against 480,000 for the
    /// public flavor's every region (0.09 s against 1.2 s, 2026-12-15). Where
    /// it is not answered the public flavor is walked. The walk ends with
    /// `EINVAL`; any other failure is blindness.
    static func regions(_ pid: pid_t, name: String, _ found: (String) -> Void) throws {
        for flavor in [Int32(22), PROC_PIDREGIONPATHINFO] {
            var address: UInt64 = 0
            var seen = 0
            while true {
                var info = proc_regionwithpathinfo()
                let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
                guard proc_pidinfo(pid, flavor, address, &info, size) == size else {
                    guard errno == EINVAL else {
                        throw Blind(reason: "the memory map of pid \(pid) (\(name)) could not be read")
                    }
                    break
                }
                seen += 1
                let path = withUnsafeBytes(of: info.prp_vip.vip_path) { cString($0) }
                if !path.isEmpty { found(path) }
                let next = info.prp_prinfo.pri_address + info.prp_prinfo.pri_size
                guard next > address else { break }
                address = next
            }
            // Every live process maps its own program: none found means the
            // flavor was not answered.
            if seen > 0 { return }
        }
        throw Blind(reason: "the memory map of pid \(pid) (\(name)) could not be read")
    }
}

/// `git` and `gh`, run as children: optional locks off, so a read takes no
/// lock a live session's git would wait on; no `GIT_*` from this process's
/// environment (a `GIT_DIR` or `GIT_INDEX_FILE` would point every command at
/// another repository); and a deadline, past which the answer is a failure.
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

    /// The status a child gets when it ran past its deadline.
    public static let timedOut: Int32 = -2

    public static func spawn(
        _ tool: String, _ arguments: [String], environment: [String: String] = [:],
        in directory: String? = nil, timeout: TimeInterval = 30
    )
        -> (status: Int32, output: String)
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
            .merging(environment) { $1 }
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return (-1, "could not run \(tool): \(error)")
        }
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            drained.signal()
        }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            _ = exited.wait(timeout: .now() + 2)
            return (timedOut, "\(tool) ran past \(Int(timeout)) s")
        }
        _ = drained.wait(timeout: .now() + 2)
        return (process.terminationStatus, String(decoding: box.data, as: UTF8.self))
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
            in: repository, timeout: 20)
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
    case locked(String)
    case notMerged
    case dirty([String])
    /// Gitignored files outside build output: shown in the confirm sheet, and
    /// they block any automatic removal.
    case ignoredFiles([String])
    /// Tracked files git is told not to look at (skip-worktree whose file
    /// is there, assume-unchanged): `git status` cannot see their edits.
    case hiddenChanges([String])
    case recentlyActive(TimeInterval)
    case changedSinceShown(String)
    case inUse([DiskOwner])
    case blind(String)
    case git(String)
    case notBuildOutput
    case trackedInside([String])
    case linkedFromPath(String)
    case notALeftover
    case tooRecent(TimeInterval)
    case moveFailed(String)

    public var description: String {
        switch self {
        case .protectedCheckout: return "A checkout under ~/personal or ~/git is never removed."
        case .notALinkedWorktree: return "Not a linked worktree of another repository."
        case .locked(let reason):
            return "Locked with git worktree lock" + (reason.isEmpty ? "." : ": \(reason)")
        case .notMerged: return "Not merged: HEAD is on no merged branch or merged pull request."
        case .dirty(let paths): return "\(paths.count) uncommitted or untracked files."
        case .ignoredFiles(let paths): return "\(paths.count) ignored files outside build output."
        case .hiddenChanges(let paths):
            return
                "\(paths.count) tracked files git is told not to check (skip-worktree or assume-unchanged)."
        case .recentlyActive(let age):
            return "Git was used in it \(Self.hours(age)) ago; a worktree goes only after a quiet day."
        case .changedSinceShown(let what): return "It changed since it was checked: \(what)."
        case .inUse(let owners):
            let first = owners[0]
            return "In use: \(first.name) (pid \(first.pid)) has its \(first.hold.rawValue) inside."
        case .blind(let reason):
            return "The running processes could not be read (\(reason)), so nothing is deleted."
        case .git(let reason): return "git could not answer: \(reason)"
        case .notBuildOutput: return "Not a build-output folder."
        case .trackedInside(let paths): return "\(paths.count) files inside are tracked or changed in git."
        case .linkedFromPath(let link): return "\(link) on PATH points inside it."
        case .notALeftover: return "Not a known leftover in a leftovers folder."
        case .tooRecent(let age): return "Touched \(Self.hours(age)) ago, under the age to delete."
        case .moveFailed(let reason): return "Could not move it aside: \(reason)"
        }
    }

    static func hours(_ age: TimeInterval) -> String {
        age < 3_600 ? "\(max(Int(age / 60), 0)) min" : "\(Int(age / 3_600)) h"
    }
}

/// A directory's identity: the same path holding another directory (deleted
/// and made again) is not the one that was checked.
public struct DiskIdentity: Equatable, Sendable {
    public var device: Int32
    public var inode: UInt64

    public init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
    }
}

/// What Remove found about one worktree, read fresh.
public struct DiskRemoveCheck: Equatable, Sendable {
    public var path: String
    public var identity: DiskIdentity?
    public var mainRepository: String?
    /// This worktree's own administrative folder, `<common>/worktrees/<id>`.
    public var gitDirectory: String?
    public var branch: String?
    public var head: String?
    /// How it is merged: "into origin/main" or "by pull request (head <sha>)".
    public var merged: String?
    public var dirty: [String] = []
    public var ignored: [String] = []
    public var owners: [DiskOwner] = []
    /// Since git last wrote in it (index, HEAD, its administrative folder).
    public var quietFor: TimeInterval?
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

    /// What the confirm sheet showed still holds: the same directory, HEAD and
    /// branch, and no ignored file the sheet did not list.
    func differs(from shown: DiskRemoveCheck) -> String? {
        if identity != shown.identity { return "another folder is at that path" }
        if head != shown.head { return "HEAD moved" }
        if branch != shown.branch { return "the branch changed" }
        let unlisted = Set(ignored).subtracting(shown.ignored)
        if !unlisted.isEmpty { return "\(unlisted.count) ignored files appeared (\(unlisted.sorted()[0]))" }
        return nil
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

    public init(
        at: Date, action: Action, path: String, automatic: Bool, freedMeasured: Int64? = nil,
        restore: String? = nil,
        error: String? = nil
    ) {
        self.at = at
        self.action = action
        self.path = path
        self.automatic = automatic
        self.freedMeasured = freedMeasured
        self.restore = restore
        self.error = error
    }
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

/// The tombstones committed for deletion, on disk beside the activity log, so
/// a quit or a crash mid-delete is finished on the next start. Only a
/// tombstone whose checks passed is listed: one moved aside and still being
/// checked is not, so no sweep can delete what is about to be moved back.
/// Each entry names the process deleting it; a live one's entries are left
/// to it (a second TcrBar).
struct DiskTombstones: Sendable {
    struct Entry: Codable, Equatable {
        var path: String
        var pid: Int32
    }

    let url: URL

    func add(_ path: String) throws {
        try update { $0.append(Entry(path: path, pid: getpid())) }
    }

    func remove(_ path: String) throws {
        try update { $0.removeAll { $0.path == path } }
    }

    /// The listed tombstones no live process is deleting, claimed by this one.
    func claimOrphans() throws -> [String] {
        var claimed: [String] = []
        try update { entries in
            for index in entries.indices {
                let owner = entries[index].pid
                let alive = owner == getpid() || kill(owner, 0) == 0 || errno == EPERM
                if !alive {
                    entries[index].pid = getpid()
                    claimed.append(entries[index].path)
                }
            }
        }
        return claimed
    }

    private func update(_ change: (inout [Entry]) -> Void) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw DirectorySizerError(path: url.path + ".lock", errno: errno) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw DirectorySizerError(path: url.path, errno: errno) }
        var entries: [Entry] = []
        if FileManager.default.fileExists(atPath: url.path) {
            entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))
        }
        change(&entries)
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }
}

/// The checks and the deletes.
///
/// Every action reads everything again when it acts, then moves the folder
/// aside to a sibling tombstone (one rename: the name is gone at once, and a
/// process that starts inside it now cannot find it), reads the processes
/// (and, for a worktree, git) once more ON the tombstone, moves it back if
/// anything turned up, and only then lists it for deletion at background
/// QoS. Nothing here ever passes `--force` to git.
public final class DiskActions: @unchecked Sendable {
    public static let tombstonePrefix = ".tcr-tombstone-"

    private let home: String
    private let protected: [String]
    private let git: DiskGit
    private let mergedPulls: DiskMergedPulls
    private let owners: DiskProcesses.Reader
    private let pathOverride: [String]?
    /// Read once, on first use and off the main thread: see ``userPath(home:)``.
    private var pathRead: [String]?
    private let targetRoots: [String]
    private let removeQuietAge: TimeInterval
    private let log: DiskActivityLog
    private let tombstones: DiskTombstones
    private let now: @Sendable () -> Date
    private let deletes = DispatchQueue(label: "tcr.disk.delete", qos: .background)
    private let lock = NSLock()
    /// HEADs found merged, for display only: an action asks again.
    private var mergedHeads: [String: String] = [:]

    /// - `pathDirectories`: where a program a person runs by name lives; by
    ///   default the login shell's PATH and the usual install folders, since
    ///   an app's own PATH is `/usr/bin:/bin:/usr/sbin:/sbin`.
    /// - `targetRoots`: `CARGO_TARGET_DIR` and the like, cleaned whole.
    /// - `removeQuietAge`: how long git must have been quiet in a worktree
    ///   before Remove (an agent works by absolute path, not with its cwd
    ///   inside, so its processes are not seen).
    public init(
        home: String, git: DiskGit = .live, mergedPulls: @escaping DiskMergedPulls = DiskGitHub.live,
        owners: @escaping DiskProcesses.Reader = DiskProcesses.live,
        pathDirectories: [String]? = nil, targetRoots: [String]? = nil, removeQuietAge: TimeInterval = 86_400,
        log: DiskActivityLog? = nil, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.home = DiskRoots.canonical(home) ?? home
        protected = [home + "/personal", home + "/git"].map { DiskRoots.canonical($0) ?? $0 }
        self.git = git
        self.mergedPulls = mergedPulls
        self.owners = owners
        pathOverride = pathDirectories
        self.targetRoots = (targetRoots ?? [ProcessInfo.processInfo.environment["CARGO_TARGET_DIR"] ?? ""])
            .filter { !$0.isEmpty }.compactMap { DiskRoots.canonical($0) }
        self.removeQuietAge = removeQuietAge
        let log = log ?? .standard(home: home)
        self.log = log
        tombstones = DiskTombstones(
            url: log.url.deletingLastPathComponent().appendingPathComponent("disk-tombstones.json"))
        self.now = now
    }

    /// Where a program a person runs by name lives. An app's own PATH is
    /// `/usr/bin:/bin:/usr/sbin:/sbin`, and macOS gives no other process's
    /// environment to read (`KERN_PROCARGS2` stops after argv), so the user's
    /// login shell is asked once, the way editors resolve a shell's PATH,
    /// plus this process's PATH and the folders tools install into.
    func pathDirectories() -> [String] {
        if let pathOverride { return pathOverride }
        lock.lock()
        defer { lock.unlock() }
        if let pathRead { return pathRead }
        var out = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        out +=
            Self.loginShellPath(shell: getpwuid(getuid()).map { String(cString: $0.pointee.pw_shell) }) ?? []
        out += [
            home + "/.local/bin", home + "/bin", home + "/.cargo/bin", home + "/.bun/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        var seen = Set<String>()
        let unique = out.filter { !$0.isEmpty && seen.insert($0).inserted }
        pathRead = unique
        return unique
    }

    /// The PATH an interactive login `shell` sets up, between two markers so
    /// whatever its startup files print is not read as PATH. `nil` when the
    /// shell does not answer within its deadline.
    static func loginShellPath(shell: String?) -> [String]? {
        guard let shell, !shell.isEmpty else { return nil }
        let marker = "__tcr_path__"
        let result = DiskGit.spawn(
            shell, ["-l", "-i", "-c", "printf '\(marker)%s\(marker)' \"$PATH\""], timeout: 10)
        let parts = result.output.components(separatedBy: marker)
        guard result.status == 0, parts.count >= 3 else { return nil }
        return parts[1].split(separator: ":").map(String.init)
    }

    // MARK: Remove a worktree

    /// For display: what Remove would meet now (a merged answer found before
    /// is reused).
    public func checkRemove(_ path: String) -> DiskRemoveCheck {
        checkRemove(path, owners: Result { try owners([path], true) }, fresh: false)
    }

    /// Several worktrees with ONE read of the process table, for the rows on
    /// screen: a read walks every process's open files, so it is not done per row.
    public func checkRemove(_ paths: [String]) -> [String: DiskRemoveCheck] {
        let held = Result { try owners(paths, true) }
        let forms = paths.map { ($0, DiskProcesses.spellings(of: [$0])) }
        return Dictionary(
            uniqueKeysWithValues: forms.map { path, spellings in
                let mine = held.map { found in
                    found.filter { owner in
                        owner.hold == .argument
                            ? DiskProcesses.names(owner.path, spellings)
                            : spellings.contains { owner.path == $0 || owner.path.hasPrefix($0 + "/") }
                    }
                }
                return (path, checkRemove(path, owners: mine, fresh: false))
            })
    }

    func checkRemove(_ path: String, owners held: Result<[DiskOwner], Error>, fresh: Bool) -> DiskRemoveCheck
    {
        var check = DiskRemoveCheck(path: path)
        if protected.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            check.refusals.append(.protectedCheckout)
            return check
        }
        check.identity = DiskIdentity(path)
        guard readGit(&check, in: path) else { return check }
        check.merged = merged(check, fresh: fresh)
        if check.merged == nil { check.refusals.append(.notMerged) }
        if let quiet = check.quietFor, quiet < removeQuietAge {
            check.refusals.append(.recentlyActive(quiet))
        }
        switch held {
        case .success(let found):
            check.owners = found
            if !found.isEmpty { check.refusals.append(.inUse(found)) }
        case .failure(let error):
            check.refusals.append(.blind("\(error)"))
        }
        return check
    }

    /// Git's view of a linked worktree at `directory` (the worktree, or its
    /// tombstone): its administrative folder, lock, HEAD, branch, status,
    /// hidden changes and when git last wrote. False when it is not one.
    func readGit(_ check: inout DiskRemoveCheck, in directory: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory + "/.git", isDirectory: &isDirectory),
            !isDirectory.boolValue
        else {
            check.refusals.append(.notALinkedWorktree)
            return false
        }
        let dirs = git.run(
            directory, ["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir", "HEAD"])
        let lines = dirs.output.split(separator: "\n").map(String.init)
        guard dirs.status == 0, lines.count == 3 else {
            check.refusals.append(.git("rev-parse failed in \(directory)"))
            return false
        }
        let gitDir = DiskRoots.canonical(lines[0]) ?? lines[0]
        let common = DiskRoots.canonical(lines[1]) ?? lines[1]
        // A .git file also comes from `git init --separate-git-dir`: only an
        // administrative folder under the common one's worktrees/ is a
        // linked worktree.
        guard (gitDir as NSString).deletingLastPathComponent == common + "/worktrees" else {
            check.refusals.append(.notALinkedWorktree)
            return false
        }
        check.gitDirectory = gitDir
        check.mainRepository =
            (common as NSString).lastPathComponent == ".git"
            ? (common as NSString).deletingLastPathComponent : common
        check.head = lines[2]
        if let reason = try? String(contentsOfFile: gitDir + "/locked", encoding: .utf8) {
            check.refusals.append(.locked(reason.trimmingCharacters(in: .whitespacesAndNewlines)))
        } else if FileManager.default.fileExists(atPath: gitDir + "/locked") {
            check.refusals.append(.locked(""))
        }
        let branch = git.run(directory, ["symbolic-ref", "--quiet", "--short", "HEAD"])
        if branch.status == 0 { check.branch = branch.output.trimmingCharacters(in: .whitespacesAndNewlines) }
        readStatus(&check, in: directory)
        let written = [gitDir + "/index", gitDir + "/HEAD", gitDir + "/logs/HEAD", gitDir].compactMap {
            path -> Date? in
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
        }.max()
        check.quietFor = written.map { now().timeIntervalSince($0) }
        return true
    }

    /// HEAD reachable from the default branch, or the head commit of a merged
    /// pull request containing HEAD (this repository squash-merges, so a
    /// merged branch's commits are on no default branch). Asked of `gh` only
    /// for this one worktree. A merged answer is reused for display; an
    /// action (`fresh`) asks again.
    func merged(_ check: DiskRemoveCheck, fresh: Bool) -> String? {
        guard let head = check.head else { return nil }
        if !fresh {
            lock.lock()
            let known = mergedHeads[head]
            lock.unlock()
            if let known { return known }
        }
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
        lock.lock()
        mergedHeads[head] = answer
        lock.unlock()
        return answer
    }

    /// Untracked files outside build output are dirty, as is any change to a
    /// tracked one or a submodule; a stash is not (it lives in the main
    /// repository). Gitignored files outside build output are listed. Edits
    /// git is told not to look at are found from the index's own flags.
    func readStatus(_ check: inout DiskRemoveCheck, in directory: String) {
        let status = git.run(
            directory,
            [
                "status", "--porcelain=v1", "-z", "--ignored", "--untracked-files=normal",
                "--ignore-submodules=none",
            ])
        guard status.status == 0 else {
            check.refusals.append(.git("status failed in \(directory)"))
            return
        }
        var fields = status.output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[
            ...]
        while let field = fields.popFirst() {
            guard field.count > 3 else { continue }
            let code = field.prefix(2)
            let relative = String(field.dropFirst(3))
            if code.first == "R" || code.first == "C" { _ = fields.popFirst() }
            let buildOutput = Self.isBuildOutput(directory, relative)
            switch code {
            case "??": if !buildOutput { check.dirty.append(relative) }
            case "!!": if !buildOutput { check.ignored.append(relative) }
            default: check.dirty.append(relative)
            }
        }
        if !check.dirty.isEmpty { check.refusals.append(.dirty(check.dirty)) }
        // `git ls-files -v`: `S` is skip-worktree (a sparse checkout's absent
        // file is fine; one that is there may hold edits), a lowercase tag is
        // assume-unchanged. git status reports neither.
        let flags = git.run(directory, ["ls-files", "-v", "-z"])
        guard flags.status == 0 else {
            check.refusals.append(.git("ls-files failed in \(directory)"))
            return
        }
        var hidden: [String] = []
        for entry in flags.output.split(separator: "\0") where entry.count > 2 {
            guard let tag = entry.first else { continue }
            let relative = String(entry.dropFirst(2))
            if tag.isLowercase
                || (tag == "S" && FileManager.default.fileExists(atPath: directory + "/" + relative))
            {
                hidden.append(relative)
            }
        }
        if !hidden.isEmpty { check.refusals.append(.hiddenChanges(hidden)) }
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

    /// Reads everything again, refuses unless it all still holds and matches
    /// what the confirm sheet showed (`shown`; an automatic removal has none
    /// and must have no ignored files), moves the worktree aside, reads git
    /// and the processes once more on the tombstone, and only then deletes
    /// it and its own administrative folder. `onLogged` runs once the delete
    /// is done and its measured line is in the log.
    @discardableResult
    public func remove(
        _ path: String, shown: DiskRemoveCheck?, automatic: Bool,
        onLogged: @escaping @Sendable (DiskActivity) -> Void = { _ in }
    ) -> DiskRemoveCheck {
        var check = checkRemove(path, owners: Result { try owners([path], true) }, fresh: true)
        if let shown, let change = check.differs(from: shown) {
            check.refusals.append(.changedSinceShown(change))
        }
        if shown == nil, !automatic { check.refusals.append(.changedSinceShown("nothing was shown")) }
        guard automatic ? check.removableAutomatically : check.removable,
            let gitDirectory = check.gitDirectory
        else { return check }
        let tomb: String
        do {
            tomb = try Self.bury(path)
        } catch {
            check.refusals.append(.moveFailed("\(error)"))
            return check
        }
        var after = DiskRemoveCheck(path: tomb)
        if readGit(&after, in: tomb) {
            if after.head != check.head { after.refusals.append(.changedSinceShown("HEAD moved")) }
            let unlisted = Set(after.ignored).subtracting(check.ignored)
            if !unlisted.isEmpty { after.refusals.append(.changedSinceShown("ignored files appeared")) }
            if let quiet = after.quietFor, let before = check.quietFor, quiet < before - 1 {
                after.refusals.append(.recentlyActive(quiet))
            }
        }
        after.refusals += heldAfterMove(tomb: tomb, original: path, also: [])
        guard after.refusals.isEmpty else {
            check.refusals += after.refusals
            unbury(tomb, to: path, &check.refusals)
            return check
        }
        commit(
            tomb, path: path, action: .removeWorktree, automatic: automatic, restore: check.restore,
            alsoDelete: gitDirectory, &check.refusals, onLogged: onLogged)
        return check
    }

    // MARK: Clean build output

    /// Build output only: a folder the table names with its marker, or a
    /// configured target root, never the home folder or a folder directly in
    /// it. Refused while git tracks or reports anything inside it, a PATH
    /// folder or a PATH symlink is inside it, or a process holds anything in
    /// it, or in `holder` (the worktree or checkout it is in) when given.
    public func checkClean(_ folder: String, holder: String? = nil) -> [DiskRefusal] {
        guard isBuildFolder(folder) else { return [.notBuildOutput] }
        var refusals = gitInside(folder)
        if let link = linkFromPath(into: folder) { refusals.append(.linkedFromPath(link)) }
        do {
            let found = try owners([holder ?? folder], true)
            if !found.isEmpty { refusals.append(.inUse(found)) }
        } catch {
            refusals.append(.blind("\(error)"))
        }
        return refusals
    }

    func isBuildFolder(_ folder: String) -> Bool {
        let parent = (folder as NSString).deletingLastPathComponent
        if folder == home || parent == home || folder == "/" { return false }
        if targetRoots.contains(folder) { return true }
        let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return BuildOutputTable.kind(name: (folder as NSString).lastPathComponent, directoryFD: fd) != nil
    }

    /// Inside a git work tree, git must track nothing in the folder and
    /// report nothing in it. Outside one there is nothing to ask.
    func gitInside(_ folder: String) -> [DiskRefusal] {
        var probe = (folder as NSString).deletingLastPathComponent
        var inRepository = false
        while probe.count > 1 {
            if FileManager.default.fileExists(atPath: probe + "/.git") {
                inRepository = true
                break
            }
            probe = (probe as NSString).deletingLastPathComponent
        }
        guard inRepository else { return [] }
        let parent = (folder as NSString).deletingLastPathComponent
        let name = (folder as NSString).lastPathComponent
        let tracked = git.run(parent, ["ls-files", "-z", "--", name])
        let status = git.run(parent, ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--", name])
        guard tracked.status == 0, status.status == 0 else {
            return [.git("could not ask git about \(folder)")]
        }
        let inside = (tracked.output.split(separator: "\0") + status.output.split(separator: "\0")).map(
            String.init)
        return inside.isEmpty ? [] : [.trackedInside(inside)]
    }

    func linkFromPath(into folder: String) -> String? {
        func within(_ path: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
        for directory in pathDirectories() {
            if let resolved = DiskRoots.canonical(directory), within(resolved) { return directory }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] {
                let link = directory + "/" + name
                guard (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) != nil,
                    let target = DiskRoots.canonical(link)
                else { continue }
                if within(target) { return link }
            }
        }
        return nil
    }

    @discardableResult
    public func clean(
        _ folder: String, holder: String? = nil, automatic: Bool,
        onLogged: @escaping @Sendable (DiskActivity) -> Void = { _ in }
    ) -> [DiskRefusal] {
        var refusals = checkClean(folder, holder: holder)
        guard refusals.isEmpty else { return refusals }
        let tomb: String
        do {
            tomb = try Self.bury(folder)
        } catch {
            return [.moveFailed("\(error)")]
        }
        let held = heldAfterMove(tomb: tomb, original: folder, also: holder.map { [$0] } ?? [])
        guard held.isEmpty else {
            refusals = held
            unbury(tomb, to: folder, &refusals)
            return refusals
        }
        commit(
            tomb, path: folder, action: .cleanBuildOutput, automatic: automatic, restore: nil,
            alsoDelete: nil,
            &refusals, onLogged: onLogged)
        return refusals
    }

    // MARK: Leftovers

    /// Members of a leftover pattern's row: entries of a leftovers root its
    /// own table matches (or children of a launch-copy heap it matches, never
    /// the heap), untouched for `minimumAge`, owned by no live process: not
    /// its working directory, program, an open or mapped file, a socket or a
    /// path in its arguments. ONE read of the processes for all of them.
    public func checkLeftovers(_ members: [String], root: DiskRoot, minimumAge: TimeInterval) -> [String:
        [DiskRefusal]]
    {
        var out: [String: [DiskRefusal]] = [:]
        var candidates: [String] = []
        for member in members {
            var refusals: [DiskRefusal] = []
            if !Self.isLeftover(member, root: root) {
                refusals.append(.notALeftover)
            } else {
                let age = now().timeIntervalSince(DiskRoots.modified(member))
                if age < minimumAge { refusals.append(.tooRecent(age)) }
            }
            out[member] = refusals
            if refusals.isEmpty { candidates.append(member) }
        }
        guard !candidates.isEmpty else { return out }
        do {
            let found = try owners(candidates, true)
            for member in candidates {
                let mine = Self.held(found, inside: member)
                if !mine.isEmpty { out[member, default: []].append(.inUse(mine)) }
            }
        } catch {
            for member in candidates { out[member, default: []].append(.blind("\(error)")) }
        }
        return out
    }

    public func checkLeftover(_ member: String, root: DiskRoot, minimumAge: TimeInterval) -> [DiskRefusal] {
        checkLeftovers([member], root: root, minimumAge: minimumAge)[member] ?? []
    }

    static func isLeftover(_ member: String, root: DiskRoot) -> Bool {
        let parent = (member as NSString).deletingLastPathComponent
        let name = (member as NSString).lastPathComponent
        let heap = (parent as NSString).lastPathComponent
        if parent == root.path {
            // The heap itself is never a member, though a profile prefix
            // (`com.google.Chrome.`) also matches its name.
            if root.patterns.contains(where: { $0.membersAreChildren && $0.matches(name) }) { return false }
            return root.patterns.contains { !$0.membersAreChildren && $0.matches(name) }
        }
        return (parent as NSString).deletingLastPathComponent == root.path
            && root.patterns.contains { $0.membersAreChildren && $0.matches(heap) }
    }

    static func held(_ found: [DiskOwner], inside folder: String) -> [DiskOwner] {
        let spellings = DiskProcesses.spellings(of: [folder])
        return found.filter { owner in
            owner.hold == .argument
                ? DiskProcesses.names(owner.path, spellings)
                : spellings.contains { owner.path == $0 || owner.path.hasPrefix($0 + "/") }
        }
    }

    /// Deletes the members that pass, each moved aside first; the processes
    /// are read once before and once after all the moves.
    @discardableResult
    public func deleteLeftovers(
        _ members: [String], root: DiskRoot, minimumAge: TimeInterval, automatic: Bool,
        onLogged: @escaping @Sendable (DiskActivity) -> Void = { _ in }
    ) -> [String: [DiskRefusal]] {
        var out = checkLeftovers(members, root: root, minimumAge: minimumAge)
        var buried: [(member: String, tomb: String)] = []
        for member in members where out[member]?.isEmpty ?? false {
            do {
                buried.append((member, try Self.bury(member)))
            } catch {
                out[member, default: []].append(.moveFailed("\(error)"))
            }
        }
        guard !buried.isEmpty else { return out }
        let after = Result { try owners(buried.flatMap { [$0.tomb, $0.member] }, true) }
        for (member, tomb) in buried {
            var refusals: [DiskRefusal]
            switch after {
            case .success(let found):
                let mine = Self.held(found, inside: tomb) + Self.held(found, inside: member)
                refusals = mine.isEmpty ? [] : [.inUse(mine)]
            case .failure(let error):
                refusals = [.blind("\(error)")]
            }
            if refusals.isEmpty {
                commit(
                    tomb, path: member, action: .deleteLeftover, automatic: automatic, restore: nil,
                    alsoDelete: nil, &refusals, onLogged: onLogged)
            } else {
                unbury(tomb, to: member, &refusals)
            }
            out[member] = refusals
        }
        return out
    }

    @discardableResult
    public func deleteLeftover(
        _ member: String, root: DiskRoot, minimumAge: TimeInterval, automatic: Bool,
        onLogged: @escaping @Sendable (DiskActivity) -> Void = { _ in }
    ) -> [DiskRefusal] {
        deleteLeftovers(
            [member], root: root, minimumAge: minimumAge, automatic: automatic, onLogged: onLogged)[
                member] ?? []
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

    /// Moves a tombstone whose second look found something back to its name.
    /// If that name was taken meanwhile it stays where it is, unlisted, so
    /// nothing ever deletes it, and the refusal says where.
    private func unbury(_ tomb: String, to path: String, _ refusals: inout [DiskRefusal]) {
        if renamex_np(tomb, path, UInt32(RENAME_EXCL)) != 0 {
            refusals.append(.moveFailed("it was kept at \(tomb): \(String(cString: strerror(errno)))"))
        }
    }

    /// The processes holding anything in the tombstone, in what it was moved
    /// from (an argument naming the old path), or in `also`. Blindness holds.
    private func heldAfterMove(tomb: String, original: String, also: [String]) -> [DiskRefusal] {
        do {
            let found = try owners([tomb, original] + also, true)
            return found.isEmpty ? [] : [.inUse(found)]
        } catch {
            return [.blind("\(error)")]
        }
    }

    /// Lists the tombstone for deletion, then deletes it (and `alsoDelete`,
    /// a worktree's own administrative folder) in the background.
    private func commit(
        _ tomb: String, path: String, action: DiskActivity.Action, automatic: Bool, restore: String?,
        alsoDelete: String?, _ refusals: inout [DiskRefusal],
        onLogged: @escaping @Sendable (DiskActivity) -> Void
    ) {
        do {
            try tombstones.add(tomb)
        } catch {
            refusals.append(.moveFailed("could not list it for deletion: \(error)"))
            unbury(tomb, to: path, &refusals)
            return
        }
        var adminError: String?
        if let alsoDelete {
            do {
                try FileManager.default.removeItem(atPath: alsoDelete)
            } catch {
                adminError = "git's record of it stays at \(alsoDelete): \(error)"
            }
        }
        finish(
            tomb, path: path, action: action, automatic: automatic, restore: restore, note: adminError,
            onLogged: onLogged)
    }

    /// Deletes a tombstone at background QoS, one at a time so each delete's
    /// measured free-space change is its own, logs it, and unlists it.
    private func finish(
        _ tomb: String, path: String, action: DiskActivity.Action, automatic: Bool, restore: String?,
        note: String? = nil, onLogged: @escaping @Sendable (DiskActivity) -> Void
    ) {
        deletes.async { [self] in
            let parent = (tomb as NSString).deletingLastPathComponent
            sync()
            let before = DiskVolume.read(parent)?.free
            var entry = DiskActivity(
                at: now(), action: action, path: path, automatic: automatic, restore: restore, error: note)
            do {
                try FileManager.default.removeItem(atPath: tomb)
                try tombstones.remove(tomb)
            } catch {
                entry.error = (entry.error.map { $0 + "; " } ?? "") + "\(error)"
            }
            sync()
            let after = DiskVolume.read(parent)?.free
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

    /// Tombstones listed for deletion that no live process is deleting (a
    /// quit or a crash mid-delete): deleted now, at background QoS, and logged.
    /// One no longer there is unlisted.
    public func finishTombstones() throws {
        let claimed = try tombstones.claimOrphans()
        for tomb in claimed {
            guard FileManager.default.fileExists(atPath: tomb) else {
                try tombstones.remove(tomb)
                continue
            }
            finish(tomb, path: tomb, action: .deleteLeftover, automatic: true, restore: nil) { _ in }
        }
    }
}

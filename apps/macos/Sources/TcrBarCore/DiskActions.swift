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

/// One row of the process table: what `sysctl(KERN_PROC_ALL)` gives for
/// every process, another user's included (libproc's `PROC_PIDTBSDINFO`
/// answers `EPERM` for those).
public struct DiskProcessEntry: Equatable, Sendable {
    public var pid: pid_t
    public var parent: pid_t
    public var uid: uid_t
    public var name: String
    public var zombie: Bool

    public init(pid: pid_t, parent: pid_t, uid: uid_t, name: String, zombie: Bool = false) {
        self.pid = pid
        self.parent = parent
        self.uid = uid
        self.name = name
        self.zombie = zombie
    }
}

/// The processes that hold something inside some folders: their working
/// directory, their executable, an open file, a mapped file, a unix socket
/// bound or connected inside, and (when asked) a path in their arguments.
///
/// A read that sees nothing cannot tell "no owner" from "could not look", so
/// every read that fails for a process still alive is ``Blind`` and every
/// caller refuses (Gil, 2026-12-15): the process table, a working directory,
/// the executable, the file list, one file (but see ``skippable(_:program:)``),
/// the memory map and the arguments. A process of another user is not read
/// (this user cannot); one whose parents reach a process of this user, such
/// as `sudo cargo build` started from a terminal, is blindness too, unless
/// its program is one of the named session tools (``sessionTools``: `login`, `ps`, `top`, `sudo`, `su`).
public enum DiskProcesses {
    public struct Blind: Error, Equatable, CustomStringConvertible {
        public let reason: String
        public var description: String { "could not read the running processes: \(reason)" }
    }

    public typealias Reader = @Sendable (_ folders: [String], _ arguments: Bool) throws -> [DiskOwner]

    /// The live read. Each process that cannot be read is read again (see
    /// ``rereadPauses``) before it makes the read blind.
    public static let live: Reader = { folders, arguments in
        try owners(inside: folders, arguments: arguments)
    }

    /// The setuid tools that run as root between this user and what they
    /// start, and hold nothing of this user's: the wrapper, never what it
    /// runs. A root `/bin/zsh` from `sudo -s` with its cwd in a worktree, or
    /// `sudo make install`, is not on this list and is blindness.
    static let sessionTools: Set<String> = [
        "/usr/bin/login", "/bin/ps", "/usr/bin/top", "/usr/bin/sudo", "/usr/bin/su",
    ]

    /// A program path that cannot be read is not known to be one of them.
    static func isSessionTool(_ path: String?) -> Bool {
        guard let path else { return false }
        return sessionTools.contains(path)
    }

    /// The pauses before each re-read of one process that could not be read:
    /// a short-lived `bash` or `sed` exits, a `ps` finishes, within them.
    public static let rereadPauses: [useconds_t] = [10_000, 40_000, 120_000]

    public static func owners(
        inside folders: [String], arguments: Bool,
        table: () throws -> [DiskProcessEntry] = { try processTable() },
        program: (pid_t) -> String? = { programPath($0) },
        alive: (pid_t) -> Bool = { running($0) },
        pauses: [useconds_t] = rereadPauses,
        read readOne: ((pid_t, String, [String], (String) -> Bool) throws -> [DiskOwner])? = nil
    ) throws -> [DiskOwner] {
        let forms = spellings(of: folders)
        func inside(_ path: String) -> Bool {
            forms.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        let readOne =
            readOne ?? { pid, name, forms, inside in
                var found: [DiskOwner] = []
                try read(pid, name: name, arguments: arguments, inside: inside, forms: forms, into: &found)
                return found
            }
        let rows = try table()
        let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let uid = getuid()
        let me = getpid()
        /// Started from this user's session: a parent runs as this user.
        func fromSession(_ row: DiskProcessEntry) -> Bool {
            var parent = row.parent
            for _ in 0..<64 where parent > 1 {
                guard let up = byPid[parent] else { return false }
                if up.uid == uid { return true }
                parent = up.parent
            }
            return false
        }
        /// One process, read again after each pause while it cannot be read:
        /// one that has exited by then held nothing (it is gone, not
        /// blindness); one still alive and still unreadable is blindness.
        func once(_ row: DiskProcessEntry) throws -> [DiskOwner] {
            var attempt = 0
            while true {
                do {
                    if row.uid != uid {
                        let path = program(row.pid)
                        if isSessionTool(path) { return [] }
                        throw Blind(
                            reason:
                                "pid \(row.pid) (\(row.name), \(path ?? "program unreadable")) runs as another user"
                                + " from this session and cannot be read")
                    }
                    return try readOne(row.pid, row.name, forms, inside)
                } catch let blind as Blind {
                    if !alive(row.pid) { return [] }
                    guard attempt < pauses.count else {
                        if row.uid != uid { throw blind }
                        // The program named, so a refusal says what to look at.
                        throw Blind(reason: blind.reason + " [\(program(row.pid) ?? "program unreadable")]")
                    }
                    usleep(pauses[attempt])
                    attempt += 1
                }
            }
        }
        var out: [DiskOwner] = []
        for row in rows where row.pid > 0 && row.pid != me && !row.zombie {
            if row.uid != uid, !fromSession(row) { continue }
            out += try once(row)
        }
        return out
    }

    /// Still running: in the table, not a zombie, not exiting. Read from
    /// `sysctl(KERN_PROC_PID)`, which answers for any user's process
    /// (libproc's `PROC_PIDTBSDINFO` answers EPERM for another user's, and
    /// `kill(pid, 0)` answers 0 for a zombie, which is how a `ps` that had
    /// just finished read as a live root process).
    public static func running(_ pid: pid_t) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var row = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &row, &size, nil, 0) == 0, size > 0 else { return false }
        return row.kp_proc.p_stat != CChar(SZOMB) && row.kp_proc.p_flag & P_WEXIT == 0
    }

    /// Every process, from `sysctl(KERN_PROC_ALL)`, read again larger while
    /// the table grows between the size call and the read.
    public static func processTable() throws -> [DiskProcessEntry] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        for _ in 0..<4 {
            var size = 0
            guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else { break }
            size += 64 * MemoryLayout<kinfo_proc>.stride
            var rows = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
            let status = rows.withUnsafeMutableBytes { buffer -> Int32 in
                var length = buffer.count
                let result = sysctl(&mib, u_int(mib.count), buffer.baseAddress, &length, nil, 0)
                size = length
                return result
            }
            if status != 0 {
                if errno == ENOMEM { continue }
                break
            }
            return rows.prefix(size / MemoryLayout<kinfo_proc>.stride).map { row in
                DiskProcessEntry(
                    pid: row.kp_proc.p_pid, parent: row.kp_eproc.e_ppid, uid: row.kp_eproc.e_ucred.cr_uid,
                    name: withUnsafeBytes(of: row.kp_proc.p_comm) { cString($0) },
                    zombie: row.kp_proc.p_stat == CChar(SZOMB))
            }
        }
        throw Blind(reason: "the process table could not be read whole")
    }

    /// The program a process runs, which libproc answers for any user's.
    public static func programPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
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
        try files(pid, name: name, program: executableKnown ? String(cString: exe) : nil) { kind, path in
            hold(kind, path)
        }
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

    /// A descriptor read that failed and names no file of ours, so it is
    /// skipped rather than refusing every action (56 such on this Mac,
    /// 2026-12-15). `ENOENT`: the file has no name left (deleted, or a revoked
    /// tty: lsof shows "(revoked)"). `EBADF`: closed between the list and its
    /// read. `EPERM`, only in a system program (under /System, /usr/libexec,
    /// /usr/sbin or /usr/bin): a path in a protected data vault
    /// (`.../0/com.apple.lockoutagent`), or a sandboxed Apple agent
    /// (QuickLook, ScreenTimeAgent), which at most reads a file. `EPERM` in any
    /// other program is blindness.
    static func skippable(_ error: Int32, program: String?) -> Bool {
        if error == ENOENT || error == EBADF { return true }
        guard error == EPERM, let program else { return false }
        return ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/"].contains { program.hasPrefix($0) }
    }

    /// Each open file's path, and each unix socket's bound and peer paths.
    /// A descriptor whose read fails is blindness unless
    /// ``skippable(_:program:)`` says it names no file of ours.
    static func files(
        _ pid: pid_t, name: String, program: String?, _ found: (DiskOwner.Hold, String) -> Void
    ) throws {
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
                    if skippable(errno, program: program) { continue }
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
                    if skippable(errno, program: program) { continue }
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
    /// `run` with `input` on the child's stdin (`rev-list --stdin`): a list
    /// too long for an argument vector (ARG_MAX) goes this way.
    public var feed:
        @Sendable (_ directory: String, _ arguments: [String], _ input: String) -> (
            status: Int32, output: String
        )

    public init(
        run:
            @escaping @Sendable (_ directory: String, _ arguments: [String]) -> (
                status: Int32, output: String
            ),
        feed:
            @escaping @Sendable (_ directory: String, _ arguments: [String], _ input: String) -> (
                status: Int32, output: String
            ) = DiskGit.liveFeed
    ) {
        self.run = run
        self.feed = feed
    }

    public static let live = DiskGit { directory, arguments in
        DiskGit.spawn(
            "/usr/bin/git", ["-C", directory] + arguments, environment: ["GIT_OPTIONAL_LOCKS": "0"])
    }

    public static let liveFeed: @Sendable (String, [String], String) -> (status: Int32, output: String) = {
        directory, arguments, input in
        DiskGit.spawn(
            "/usr/bin/git", ["-C", directory] + arguments, environment: ["GIT_OPTIONAL_LOCKS": "0"],
            input: Data(input.utf8))
    }

    /// The status a child gets when it ran past its deadline.
    public static let timedOut: Int32 = -2

    /// Foundation's `Process` raises an Objective-C exception, which Swift
    /// cannot catch and which takes TcrBar down with the proxy it runs, for
    /// a launch it cannot make: over 4,096 arguments ("too many arguments"),
    /// or an argument holding a NUL. Each such launch, and one whose program
    /// or folder is not there, is refused here instead, as a failed run.
    public static let maxArguments = 4_000

    static func launchRefusal(_ tool: String, _ arguments: [String], directory: String?) -> String? {
        if arguments.count > maxArguments {
            return "\(tool) not run: \(arguments.count) arguments, over the \(maxArguments) a launch takes"
        }
        if arguments.contains(where: { $0.utf8.contains(0) }) {
            return "\(tool) not run: an argument holds a NUL"
        }
        guard FileManager.default.isExecutableFile(atPath: tool) else {
            return "\(tool) not run: no such program"
        }
        var isDirectory: ObjCBool = false
        if let directory,
            !(FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory)
                && isDirectory.boolValue)
        {
            return "\(tool) not run: no folder \(directory)"
        }
        return nil
    }

    /// `withErrors`: the child's stderr goes into `output` too, for a tool
    /// whose reason for failing is only written there (uv's lock timeout).
    public static func spawn(
        _ tool: String, _ arguments: [String], environment: [String: String] = [:],
        in directory: String? = nil, timeout: TimeInterval = 30, input: Data? = nil, withErrors: Bool = false
    )
        -> (status: Int32, output: String)
    {
        if let refused = launchRefusal(tool, arguments, directory: directory) { return (-1, refused) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
            .merging(environment) { $1 }
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = withErrors ? pipe : FileHandle.nullDevice
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        if let stdin, fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != 0 {
            return (
                -1, "\(tool) not run: its stdin could not be made safe (\(String(cString: strerror(errno))))"
            )
        }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return (-1, "could not run \(tool): \(error)")
        }
        // What the reader and the writer found, handed over under a lock:
        // either may still finish after this function has given up on it.
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var data: Data?
            private var failure: String?
            func set(data: Data) { lock.withLock { self.data = data } }
            func fail(_ why: String) { lock.withLock { if failure == nil { failure = why } } }
            var result: (data: Data?, failure: String?) { lock.withLock { (data, failure) } }
        }
        let box = Box()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            // The throwing read: `readDataToEndOfFile()` raises an
            // Objective-C exception on a read error.
            do {
                box.set(data: try pipe.fileHandleForReading.readToEnd() ?? Data())
            } catch {
                box.fail("its output could not be read: \(error)")
            }
            drained.signal()
        }
        // Written off this thread, so a child that writes before it has read
        // everything never waits on a full pipe while this one waits on it. A
        // child that exits before reading it all would raise SIGPIPE, which
        // kills TcrBar: the write end is marked no-SIGPIPE (an EPIPE error
        // instead) and written with the throwing call, never `write(_:)`,
        // which raises an Objective-C exception on an error.
        let wrote = DispatchSemaphore(value: 0)
        if let stdin, let input {
            DispatchQueue.global(qos: .utility).async {
                do {
                    try stdin.fileHandleForWriting.write(contentsOf: input)
                    try stdin.fileHandleForWriting.close()
                } catch {
                    box.fail("its input could not be written: \(error)")
                    try? stdin.fileHandleForWriting.close()
                }
                wrote.signal()
            }
        } else {
            wrote.signal()
        }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            _ = exited.wait(timeout: .now() + 2)
            return (timedOut, "\(tool) ran past \(Int(timeout)) s")
        }
        // The child is gone; its output must be whole. A pipe still held open
        // (a grandchild that kept it) never reaches its end: that run is a
        // failure, never an exit status with empty output, which git status
        // callers would read as "clean".
        guard drained.wait(timeout: .now() + 2) == .success, wrote.wait(timeout: .now() + 2) == .success
        else { return (-1, "\(tool): output incomplete (its pipe stayed open after it exited)") }
        let result = box.result
        if let why = result.failure { return (-1, "\(tool): \(why)") }
        return (process.terminationStatus, String(decoding: result.data ?? Data(), as: UTF8.self))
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
    case pathUnknown
    case copyOfAnotherWorktree(String)
    case badTombstone(String)
    case recordInUse(String)
    /// An automatic removal would make commits unreachable that exist only
    /// in the worktree's own history.
    case historyOnly(Int)
    /// More than one folder's `.git` names this git record (a `cp -R` copy).
    case recordShared([String])
    /// A tool cache's program was not found; `pathKnown` false: the login
    /// shell did not say its PATH, so where to look is not known.
    case toolMissing(program: String, pathKnown: Bool)
    /// The tool names another folder as its cache, or none.
    case notToolCache(program: String, says: String)
    /// The tool is using its cache now: try later.
    case toolBusy(String)
    /// The tool's command failed, or could not be asked.
    case toolFailed(String)

    public var description: String {
        switch self {
        case .protectedCheckout: return "A checkout under ~/personal or ~/git is never removed."
        case .notALinkedWorktree: return "Not a linked worktree of another repository."
        case .locked(let reason):
            return "Locked with git worktree lock" + (reason.isEmpty ? "." : ": \(reason)")
        case .notMerged: return "Not merged: HEAD is on no merged branch or merged pull request."
        case .dirty(let paths): return "\(paths.count) uncommitted or untracked files."
        case .ignoredFiles(let paths): return "\(DiskRemoveCheck.ignoredText(paths)) outside build output."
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
        case .pathUnknown:
            return
                "Your login shell did not say its PATH, so a program run by name from inside cannot be ruled out."
        case .copyOfAnotherWorktree(let other):
            return "This folder is a copy of another worktree (\(other)); git's record belongs to that one."
        case .badTombstone(let why): return "A listed tombstone was not deleted: \(why)."
        case .recordShared(let paths):
            return "Two folders use one git record (\(paths.joined(separator: ", "))): deleting it, or"
                + " repairing it for one of them, leaves the other with no git."
        case .historyOnly(let count):
            return DiskRemoveCheck.historyOnlyText(count) + "; an automatic removal leaves it."
        case .recordInUse(let path):
            return "A worktree at \(path) uses this git record, so it stays; Move back is offered instead."
        case .toolMissing(let program, let pathKnown):
            return pathKnown
                ? "\(program) is not on your PATH, so its own clean cannot run."
                : "Your login shell did not say its PATH, so \(program) cannot be found to run its own clean."
        case .notToolCache(let program, let says):
            return "\(program) says its cache is \(says.isEmpty ? "nowhere" : says), not this folder."
        case .toolBusy(let why): return "In use: \(why). Try again later."
        case .toolFailed(let why): return why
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
    /// What that folder's `gitdir` file says: the `.git` of the worktree it belongs to.
    public var record: String?
    public var branch: String?
    public var head: String?
    /// How it is merged: "into origin/main" or "by pull request (head <sha>)".
    public var merged: String?
    public var dirty: [String] = []
    public var ignored: [String] = []
    public var owners: [DiskOwner] = []
    /// Since git last wrote in it (index, HEAD, its administrative folder).
    public var quietFor: TimeInterval?
    /// Commits reachable only through this worktree's own reflog (amended,
    /// rebased or reset away), which removing it makes unreachable; nil when
    /// that could not be read.
    public var historyOnly: Int?
    public var refusals: [DiskRefusal] = []

    public init(path: String) { self.path = path }

    /// Nothing refuses: removable by hand (ignored files are listed, not refused).
    public var removable: Bool { refusals.isEmpty }
    /// Removable with nobody looking: also no ignored files outside build output.
    public var removableAutomatically: Bool { removable && ignored.isEmpty && historyOnly == 0 }

    /// The commits only the worktree's reflog reaches, in words.
    public static func historyOnlyText(_ count: Int) -> String {
        "\(count) earlier \(count == 1 ? "commit exists" : "commits exist") only in this worktree's history"
            + " and will become unreachable"
    }

    /// The ignored paths in words: an entry ending in `/` is a whole folder
    /// git matched, with whatever is inside it.
    public static func ignoredText(_ paths: [String]) -> String {
        let folders = paths.filter { $0.hasSuffix("/") }.count
        let files = paths.count - folders
        var parts: [String] = []
        if files > 0 { parts.append("\(files) ignored \(files == 1 ? "file" : "files")") }
        if folders > 0 {
            parts.append("\(folders) ignored \(folders == 1 ? "folder" : "folders") with everything inside")
        }
        return parts.joined(separator: " and ")
    }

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
        if (historyOnly ?? 0) > (shown.historyOnly ?? 0) { return "more commits exist only in its history" }
        let unlisted = Set(ignored).subtracting(shown.ignored)
        if !unlisted.isEmpty { return "\(unlisted.count) ignored files appeared (\(unlisted.sorted()[0]))" }
        return nil
    }
}

/// One line of the activity log, `~/.cache/tcr/disk-activity.jsonl`.
public struct DiskActivity: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable {
        case removeWorktree, cleanBuildOutput, deleteLeftover
        /// A cache cleaned by its own tool's command (``DiskToolCache``).
        case cleanCache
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

/// Read, change and write a JSON list under an exclusive `flock` on a
/// sidecar `.lock` file, so two TcrBars never interleave a change.
func lockedUpdate<Entry: Codable>(_ url: URL, _ change: (inout [Entry]) -> Void) throws {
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

/// A tombstone that was moved aside and then could not go: its move back
/// failed (the name was taken meanwhile, a build made `target/` again) or
/// the sweep would not delete it. It may hold gigabytes, so it is kept on a
/// list of its own and shown as a row the user can Clean.
public struct DiskKeptTombstone: Codable, Equatable, Sendable {
    public var path: String
    /// What it was moved aside from.
    public var original: String
    public var reason: String
    public var at: Date

    public init(path: String, original: String, reason: String, at: Date) {
        self.path = path
        self.original = original
        self.reason = reason
        self.at = at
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

    /// Every listed tombstone's path: ours, mid-delete.
    func listed() throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return Set(try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url)).map(\.path))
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
        try lockedUpdate(url, change)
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
    /// The process table, for a tool cache whose tool takes no lock (go).
    private let processes: @Sendable () throws -> [DiskProcessEntry]
    private let pathOverride: [String]?
    private let loginShell: String?
    /// Read once, on first use and off the main thread: see ``userPath(home:)``.
    private var pathRead: [String]?
    private let targetRoots: [String]
    private let checkoutRoots: [String]
    private let removeQuietAge: TimeInterval
    private let log: DiskActivityLog
    private let tombstones: DiskTombstones
    private let keptURL: URL
    private let now: @Sendable () -> Date
    private let deletes = DispatchQueue(label: "tcr.disk.delete", qos: .background)
    private let lock = NSLock()
    /// HEADs found merged, for display only: an action asks again.
    private var mergedHeads: [String: String] = [:]

    /// - `pathDirectories`: where a program a person runs by name lives; by
    ///   default the login shell's PATH and the usual install folders, since
    ///   an app's own PATH is `/usr/bin:/bin:/usr/sbin:/sbin`.
    /// - `targetRoots`: `CARGO_TARGET_DIR` and the like, cleaned whole.
    /// - `checkoutRoots`: the watched worktree and checkout folders, whose
    ///   rows are searched for another folder using the same git record.
    /// - `removeQuietAge`: how long git must have been quiet in a worktree
    ///   before Remove (an agent works by absolute path, not with its cwd
    ///   inside, so its processes are not seen).
    public init(
        home: String, git: DiskGit = .live, mergedPulls: @escaping DiskMergedPulls = DiskGitHub.live,
        owners: @escaping DiskProcesses.Reader = DiskProcesses.live,
        processes: @escaping @Sendable () throws -> [DiskProcessEntry] = { try DiskProcesses.processTable() },
        pathDirectories: [String]? = nil,
        loginShell: String? = getpwuid(getuid()).map { String(cString: $0.pointee.pw_shell) },
        targetRoots: [String]? = nil, checkoutRoots: [String] = [], removeQuietAge: TimeInterval = 86_400,
        log: DiskActivityLog? = nil, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.home = DiskRoots.canonical(home) ?? home
        protected = [home + "/personal", home + "/git"].map { DiskRoots.canonical($0) ?? $0 }
        self.git = git
        self.mergedPulls = mergedPulls
        self.owners = owners
        self.processes = processes
        pathOverride = pathDirectories
        self.loginShell = loginShell
        self.targetRoots = (targetRoots ?? [ProcessInfo.processInfo.environment["CARGO_TARGET_DIR"] ?? ""])
            .filter { !$0.isEmpty }.compactMap { DiskRoots.canonical($0) }
        self.removeQuietAge = removeQuietAge
        self.checkoutRoots = checkoutRoots.compactMap { DiskRoots.canonical($0) }
        let log = log ?? .standard(home: home)
        self.log = log
        tombstones = DiskTombstones(
            url: log.url.deletingLastPathComponent().appendingPathComponent("disk-tombstones.json"))
        keptURL = log.url.deletingLastPathComponent().appendingPathComponent("disk-kept-tombstones.json")
        self.now = now
    }

    /// Where a program a person runs by name lives, or `nil` when that is not
    /// known. An app's own PATH is `/usr/bin:/bin:/usr/sbin:/sbin`, and macOS
    /// gives no other process's environment to read (`KERN_PROCARGS2` stops
    /// after argv), so the user's login shell is asked, the way editors
    /// resolve a shell's PATH, plus this process's PATH and the folders tools
    /// install into. An answer is kept; a failed probe is not (the next Clean
    /// asks again), and the probe runs outside the lock.
    func pathDirectories() -> [String]? {
        if let pathOverride { return pathOverride }
        lock.lock()
        let known = pathRead
        lock.unlock()
        if let known { return known }
        guard let shellPath = Self.loginShellPath(shell: loginShell) else { return nil }
        var out = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        out += shellPath
        out += [
            home + "/.local/bin", home + "/bin", home + "/.cargo/bin", home + "/.bun/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        var seen = Set<String>()
        let unique = out.filter { !$0.isEmpty && seen.insert($0).inserted }
        lock.lock()
        pathRead = unique
        lock.unlock()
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
        if let gitDirectory = check.gitDirectory {
            let sharing = foldersUsing(gitDirectory, besides: path)
            if !sharing.isEmpty { check.refusals.append(.recordShared([path] + sharing)) }
        }
        if let gitDirectory = check.gitDirectory {
            check.historyOnly = historyOnly(path, reflog: gitDirectory + "/logs/HEAD")
            if check.historyOnly == nil {
                check.refusals.append(.git("this worktree's history could not be read"))
            }
        }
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
    /// `ownRecord`: the record must point back at `directory` (false on the
    /// tombstone, which the caller compares with the first read instead).
    func readGit(_ check: inout DiskRemoveCheck, in directory: String, ownRecord: Bool = true) -> Bool {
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
        // A copy of a worktree (`cp -R`) points at the original's record:
        // deleting that record would turn the original, edits and all, into
        // a folder git no longer knows. The record names its own worktree.
        check.record = Self.recordBacklink(gitDir)
        if ownRecord {
            guard let record = check.record,
                (DiskRoots.canonical(record) ?? record) == DiskRoots.canonical(directory + "/.git")
            else {
                let other = check.record.map { ($0 as NSString).deletingLastPathComponent } ?? gitDir
                check.refusals.append(.copyOfAnotherWorktree(other))
                return false
            }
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
        let at = now()
        check.quietFor = Self.lastWorked(gitDir, now: at).map { at.timeIntervalSince($0) }
        return true
    }

    /// How many commits only this worktree's reflog reaches: every commit its
    /// HEAD has pointed at, less what any ref (every branch, tag, stash and
    /// every worktree's HEAD) still reaches. Removing the worktree removes
    /// the reflog and with it the only way back to them. Nil when git could
    /// not answer.
    func historyOnly(_ directory: String, reflog: String) -> Int? {
        guard FileManager.default.fileExists(atPath: reflog) else { return 0 }
        guard let text = try? String(contentsOfFile: reflog, encoding: .utf8) else { return nil }
        var commits: [String] = []
        var seen: Set<String> = []
        for line in text.split(separator: "\n") {
            for field in line.split(separator: " ", maxSplits: 2).prefix(2)
            where field.count >= 40 && field.contains(where: { $0 != "0" })
                && seen.insert(String(field)).inserted
            {
                commits.append(String(field))
            }
        }
        guard !commits.isEmpty else { return 0 }
        // A commit `git gc` already pruned is skipped, not an error. The
        // commits go on stdin: a long reflog is past ARG_MAX as arguments.
        // `--stdin` is read where it stands, so they count as positive and
        // only the `--not --all` after it is negated.
        let count = git.feed(
            directory, ["rev-list", "--count", "--ignore-missing", "--stdin", "--not", "--all"],
            commits.joined(separator: "\n") + "\n")
        guard count.status == 0 else { return nil }
        return Int(count.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// When the worktree itself last did something git records: the newest
    /// entry in its reflog (a commit, checkout, reset, rebase), its index
    /// (an add, a status that refreshed it) and its HEAD file. Never the
    /// reflog file's or the record folder's own mtime: `git gc` and
    /// `git maintenance` in the main repository rewrite every linked
    /// worktree's `logs/HEAD` (expiring entries) and with it both mtimes, so
    /// a worktree untouched for weeks would read as worked on an hour ago.
    /// A reflog that is there but whose last entry does not read (cut off
    /// mid-append, or longer than the tail read) is a worktree worked on
    /// `now`: never skipped, which would fall back to older signals.
    static func lastWorked(_ gitDir: String, now: Date) -> Date? {
        let mtimes = [gitDir + "/index", gitDir + "/HEAD"].compactMap { path -> Date? in
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
        }
        let reflog = gitDir + "/logs/HEAD"
        guard FileManager.default.fileExists(atPath: reflog) else { return mtimes.max() }
        return (mtimes + [newestReflogEntry(reflog) ?? now]).max()
    }

    /// The tail read for a reflog's last entry.
    static let reflogTail: UInt64 = 4096

    /// The time of a reflog's last entry,
    /// `<old> <new> <name> <<email>> <seconds> <zone>\t<message>\n`, read from
    /// the file's tail only. Nil when that entry is not whole: no final
    /// newline (an append in progress), no start inside the tail, or not in
    /// that shape.
    static func newestReflogEntry(_ path: String) -> Date? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        let start = size > reflogTail ? size - reflogTail : 0
        guard (try? file.seek(toOffset: start)) != nil, let data = try? file.readToEnd(),
            data.last == UInt8(ascii: "\n")
        else { return nil }
        let body = data.dropLast()
        let lineStart = body.lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 }
        // With no newline before it, the line starts in the tail only when the tail is the file.
        guard lineStart != nil || start == 0 else { return nil }
        let line = String(decoding: body[(lineStart ?? body.startIndex)...], as: UTF8.self)
        guard let head = line.split(separator: "\t", maxSplits: 1).first else { return nil }
        let fields = head.split(separator: " ")
        let isHash = { (field: Substring) in
            (field.count == 40 || field.count == 64) && field.allSatisfy(\.isHexDigit)
        }
        guard fields.count >= 4, isHash(fields[0]), isHash(fields[1]),
            let seconds = TimeInterval(fields[fields.count - 2])
        else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// The `gitdir` file of a worktree's administrative folder, made
    /// absolute: with `worktree.useRelativePaths` (git 2.48) it is relative to
    /// that folder, never to this process's working directory.
    static func recordBacklink(_ gitDir: String) -> String? {
        guard
            let record = (try? String(contentsOfFile: gitDir + "/gitdir", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines), !record.isEmpty
        else { return nil }
        if record.hasPrefix("/") { return record }
        return URL(fileURLWithPath: record, relativeTo: URL(fileURLWithPath: gitDir, isDirectory: true))
            .standardizedFileURL.path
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
    /// repository). Gitignored files outside build output are listed: with
    /// `--ignored=matching` an ignored folder is one entry (`cache/`) and git
    /// does not walk inside it (1 s against 29-39 s on a large worktree, past
    /// the 30 s deadline). Edits
    /// git is told not to look at are found from the index's own flags.
    func readStatus(_ check: inout DiskRemoveCheck, in directory: String) {
        let status = git.run(
            directory,
            [
                "status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=normal",
                "--ignore-submodules=none",
            ])
        guard status.status == 0 else {
            check.refusals.append(.git("status failed in \(directory)"))
            return
        }
        var fields = status.output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[
            ...]
        // Only a tombstone listed for deletion (ours, mid-delete) is build
        // output; one kept after its second look is content like any other.
        let listed: Set<String>
        do {
            listed = try tombstones.listed()
        } catch {
            check.refusals.append(
                .badTombstone("the list of deletes in progress could not be read: \(error)"))
            listed = []
        }
        while let field = fields.popFirst() {
            guard field.count > 3 else { continue }
            let code = field.prefix(2)
            let relative = String(field.dropFirst(3))
            if code.first == "R" || code.first == "C" { _ = fields.popFirst() }
            let buildOutput = Self.isBuildOutput(directory, relative, listed: listed)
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
    /// or inside a tombstone in `listed`.
    static func isBuildOutput(_ root: String, _ relative: String, listed: Set<String>) -> Bool {
        var prefix = root
        for component in relative.split(separator: "/") {
            if component.hasPrefix(tombstonePrefix), listed.contains(prefix + "/" + component) { return true }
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
        if automatic, let count = check.historyOnly, count > 0 { check.refusals.append(.historyOnly(count)) }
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
        if readGit(&after, in: tomb, ownRecord: false) {
            if after.gitDirectory != check.gitDirectory || after.record != check.record {
                after.refusals.append(.changedSinceShown("git's record of it changed"))
            }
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
            alsoDelete: (gitDirectory, check.record), &check.refusals, onLogged: onLogged)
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
        if let directories = pathDirectories() {
            if let link = linkFromPath(into: folder, directories) { refusals.append(.linkedFromPath(link)) }
        } else {
            refusals.append(.pathUnknown)
        }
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

    func linkFromPath(into folder: String, _ directories: [String]) -> String? {
        func within(_ path: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
        for directory in directories {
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

    // MARK: Clean a tool's cache

    /// How long a tool's clean may run before it is stopped (a partial clean
    /// of a cache is still a cache).
    public static let toolCleanTimeout: TimeInterval = 600

    /// What Clean on a tool cache's row would meet now: the tool found on
    /// PATH, the tool naming this folder as its cache, and the tool not using
    /// it. Nothing is deleted here; only the tool deletes, by its own command.
    public func checkCleanCache(_ folder: String, tool: DiskToolCache) -> [DiskRefusal] {
        checkToolCache(folder, tool).refusals
    }

    func checkToolCache(_ folder: String, _ tool: DiskToolCache) -> (
        program: String?, refusals: [DiskRefusal]
    ) {
        var info = stat()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            return (nil, [.notToolCache(program: tool.program, says: "")])
        }
        guard let directories = pathDirectories() else {
            return (nil, [.toolMissing(program: tool.program, pathKnown: false)])
        }
        guard
            let program = directories.lazy.map({ $0 + "/" + tool.program }).first(where: {
                FileManager.default.isExecutableFile(atPath: $0)
            })
        else { return (nil, [.toolMissing(program: tool.program, pathKnown: true)]) }
        let locate = tool.locate
        let asked = Self.runTool(program, locate.arguments, locate.environment, timeout: 20)
        let named = asked.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard asked.status == 0 else {
            return (
                program,
                [
                    .toolFailed(
                        "\(tool.program) \(locate.arguments.joined(separator: " ")) failed: \(Self.lastLine(named))"
                    )
                ]
            )
        }
        guard !named.isEmpty, DiskRoots.canonical(named) == folder else {
            return (program, [.notToolCache(program: tool.program, says: named)])
        }
        if let busy = toolBusy(folder, tool) { return (program, [busy]) }
        return (program, [])
    }

    /// Whether the tool is using its cache now. uv holds a shared `flock` on
    /// `<cache>/.lock` while it runs, so an exclusive one not granted at once
    /// is uv at work. Go takes no lock, so any `go` command of this user
    /// running is enough (an unreadable process table is blindness).
    func toolBusy(_ folder: String, _ tool: DiskToolCache) -> DiskRefusal? {
        switch tool {
        case .uv:
            let fd = open(folder + "/.lock", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                // No lock file: no uv has used it yet; the prune makes one.
                if errno == ENOENT { return nil }
                return .toolFailed("uv's lock could not be read: \(String(cString: strerror(errno)))")
            }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK {
                    return .toolBusy("another uv or uvx is running and holds its lock")
                }
                return .toolFailed("uv's lock could not be read: \(String(cString: strerror(errno)))")
            }
            flock(fd, LOCK_UN)
            return nil
        case .goBuild:
            do {
                let uid = getuid()
                if let go = try processes().first(where: { $0.uid == uid && !$0.zombie && $0.name == "go" }) {
                    return .toolBusy("go (pid \(go.pid)) is running")
                }
                return nil
            } catch {
                return .blind("\(error)")
            }
        }
    }

    /// Runs the tool's own clean of `folder` once every check holds again,
    /// on the delete queue so the free space measured around it is its own,
    /// and logs it with what the disk gave back. By hand only: no automatic
    /// run ever calls this. A uv that waited out its lock deleted nothing and
    /// is not logged.
    @discardableResult
    public func cleanCache(
        _ folder: String, tool: DiskToolCache, onLogged: @escaping @Sendable (DiskActivity) -> Void = { _ in }
    ) -> [DiskRefusal] {
        let (found, refusals) = checkToolCache(folder, tool)
        guard refusals.isEmpty, let program = found else { return refusals }
        let run = tool.clean(folder)
        return deletes.sync { [self] () -> [DiskRefusal] in
            sync()
            let before = DiskVolume.read(folder)?.free
            let result = Self.runTool(program, run.arguments, run.environment, timeout: Self.toolCleanTimeout)
            sync()
            let after = DiskVolume.read(folder)?.free
            if tool == .uv, result.status != 0, result.output.contains("waiting for lock") {
                return [.toolBusy("another uv or uvx held its lock for \(Int(DiskToolCache.uvLockWait)) s")]
            }
            var entry = DiskActivity(at: now(), action: .cleanCache, path: folder, automatic: false)
            if let before, let after { entry.freedMeasured = after - before }
            var out: [DiskRefusal] = []
            if result.status != 0 {
                let failed = DiskRefusal.toolFailed(
                    "\(tool.command) failed (exit \(result.status)): \(Self.lastLine(result.output))")
                entry.error = failed.description
                out.append(failed)
            }
            do {
                try log.append(entry)
            } catch {
                entry.error =
                    (entry.error.map { $0 + "; " } ?? "") + "could not write the activity log: \(error)"
            }
            onLogged(entry)
            return out
        }
    }

    /// A tool cache's program, run from `/` (no project file of a working
    /// folder is read), its errors kept with its output.
    static func runTool(
        _ program: String, _ arguments: [String], _ environment: [String: String], timeout: TimeInterval
    ) -> (status: Int32, output: String) {
        DiskGit.spawn(
            program, arguments, environment: environment, in: "/", timeout: timeout, withErrors: true)
    }

    /// The last non-empty line of a tool's output, where its error is.
    static func lastLine(_ output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        return lines.last { !$0.isEmpty } ?? "no output"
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
        guard renamex_np(tomb, path, UInt32(RENAME_EXCL)) != 0 else { return }
        let code = errno
        // What made it stay, kept with it: a Delete on its row is checked
        // against these again, and the sheet shows them.
        let why = refusals.map(\.description).joined(separator: " ")
        let reason =
            "the move back failed (\(String(cString: strerror(code))))"
            + (why.isEmpty ? "" : ". It stayed because: \(why)")
        refusals.append(.moveFailed("it was kept at \(tomb)"))
        keep(tomb, original: path, reason: reason, &refusals)
    }

    /// Lists a tombstone that cannot go now, so it is shown and can be
    /// cleaned later rather than holding its gigabytes unseen.
    private func keep(_ tomb: String, original: String, reason: String, _ refusals: inout [DiskRefusal]) {
        do {
            try lockedUpdate(keptURL) { (entries: inout [DiskKeptTombstone]) in
                entries.removeAll { $0.path == tomb }
                entries.append(DiskKeptTombstone(path: tomb, original: original, reason: reason, at: now()))
            }
        } catch {
            refusals.append(.badTombstone("\(tomb) could not be listed as kept: \(error)"))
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
    /// a worktree's own administrative folder, only while its `gitdir` file
    /// still says `record`) in the background.
    private func commit(
        _ tomb: String, path: String, action: DiskActivity.Action, automatic: Bool, restore: String?,
        alsoDelete: (folder: String, record: String?)?, _ refusals: inout [DiskRefusal],
        onLogged: @escaping @Sendable (DiskActivity) -> Void
    ) {
        if let alsoDelete, Self.recordBacklink(alsoDelete.folder) != alsoDelete.record {
            refusals.append(.changedSinceShown("git's record of it changed"))
            unbury(tomb, to: path, &refusals)
            return
        }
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
                try FileManager.default.removeItem(atPath: alsoDelete.folder)
            } catch {
                adminError = "git's record of it stays at \(alsoDelete.folder): \(error)"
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
    /// quit or a crash mid-delete): deleted now, at background QoS, and
    /// logged. One no longer there is unlisted. The list is a file anyone can
    /// write, so an entry is deleted only when it is one of ours by every
    /// sign: the name ``bury(_:)`` gives (`.tcr-tombstone-<name>-<8 hex>`), a
    /// parent inside one of `roots`, a real directory (not a link) on the
    /// parent's volume. Any other entry is unlisted, left on disk, and
    /// returned as a refusal.
    public func finishTombstones(roots: [String]) throws -> [DiskRefusal] {
        var refusals: [DiskRefusal] = []
        let watched = sweepRoots(roots)
        for tomb in try tombstones.claimOrphans() {
            var info = stat()
            guard lstat(tomb, &info) == 0 else {
                try tombstones.remove(tomb)
                continue
            }
            if let why = Self.notOurTombstone(tomb, info, roots: watched) {
                try tombstones.remove(tomb)
                refusals.append(.badTombstone("\(tomb): \(why)"))
                keep(tomb, original: tomb, reason: "the sweep would not delete it: \(why)", &refusals)
                continue
            }
            finish(tomb, path: tomb, action: .deleteLeftover, automatic: true, restore: nil) { _ in }
        }
        return refusals
    }

    /// The watched folders, plus the folder each target root sits in: Clean
    /// of a whole `CARGO_TARGET_DIR` leaves its tombstone beside it.
    func sweepRoots(_ roots: [String]) -> [String] {
        roots + targetRoots.map { ($0 as NSString).deletingLastPathComponent }
    }

    /// The tombstones kept aside, those still on disk; one gone is unlisted.
    public func keptTombstones() throws -> [DiskKeptTombstone] {
        var out: [DiskKeptTombstone] = []
        try lockedUpdate(keptURL) { (entries: inout [DiskKeptTombstone]) in
            entries.removeAll { kept in
                var info = stat()
                return lstat(kept.path, &info) != 0
            }
            out = entries
        }
        return out
    }

    /// Delete on a kept tombstone's row, never run automatically. It must be
    /// on the kept list, ours by every sign (``notOurTombstone(_:_:roots:)``),
    /// held by no live process (by itself or by the path it was moved from)
    /// and, when it is a worktree, pass everything Remove asks again on the
    /// tombstone: its record names it, merged, clean, nothing hidden, not
    /// locked, no ignored files. Then its git record goes with it.
    @discardableResult
    public func deleteKept(
        _ tomb: String, roots: [String], onLogged: @escaping @Sendable (DiskActivity) -> Void = { _ in }
    ) -> [DiskRefusal] {
        let kept: DiskKeptTombstone?
        do {
            kept = try keptTombstones().first { $0.path == tomb }
        } catch {
            return [.badTombstone("the kept list could not be read: \(error)")]
        }
        guard let kept else { return [.notALeftover] }
        var info = stat()
        guard lstat(tomb, &info) == 0 else { return [.badTombstone("\(tomb) is gone")] }
        if let why = Self.notOurTombstone(tomb, info, roots: sweepRoots(roots)) {
            return [.badTombstone("\(tomb): \(why)")]
        }
        var record: (folder: String, record: String?)?
        if Self.isWorktree(tomb) {
            var check = DiskRemoveCheck(path: tomb)
            guard readGit(&check, in: tomb, ownRecord: false) else { return check.refusals }
            let expected = kept.original + "/.git"
            if check.record.map({ ($0 as NSString).standardizingPath })
                != (expected as NSString).standardizingPath
            {
                check.refusals.append(.copyOfAnotherWorktree(check.record ?? "no record"))
            }
            // A copy put back at the original name (cp -R) points at this same
            // record, as may a copy anywhere else: deleting it would leave
            // that folder with no git.
            if let gitDirectory = check.gitDirectory {
                let users = foldersUsing(gitDirectory, besides: tomb)
                if users.contains(DiskRoots.canonical(kept.original) ?? kept.original) {
                    check.refusals.append(.recordInUse(kept.original))
                } else if !users.isEmpty {
                    check.refusals.append(.recordShared([tomb] + users))
                }
            }
            if merged(check, fresh: true) == nil { check.refusals.append(.notMerged) }
            if !check.ignored.isEmpty { check.refusals.append(.ignoredFiles(check.ignored)) }
            guard check.refusals.isEmpty, let gitDirectory = check.gitDirectory else { return check.refusals }
            record = (gitDirectory, check.record)
        }
        let held = heldAfterMove(tomb: tomb, original: kept.original, also: [])
        guard held.isEmpty else { return held }
        if let record, Self.recordBacklink(record.folder) != record.record {
            return [.changedSinceShown("git's record of it changed")]
        }
        do {
            try tombstones.add(tomb)
            try lockedUpdate(keptURL) { (entries: inout [DiskKeptTombstone]) in
                entries.removeAll { $0.path == tomb }
            }
        } catch {
            return [.badTombstone("could not list \(tomb) for deletion: \(error)")]
        }
        var note: String?
        if let record {
            do {
                try FileManager.default.removeItem(atPath: record.folder)
            } catch {
                note = "git's record of it stays at \(record.folder): \(error)"
            }
        }
        finish(
            tomb, path: kept.original, action: Self.isWorktree(tomb) ? .removeWorktree : .deleteLeftover,
            automatic: false, restore: nil, note: note, onLogged: onLogged)
        return []
    }

    /// The safe way out of a kept tombstone: back to its name, or, when that
    /// is taken (a build made `target/` again), to the first free
    /// `<name>-restored[-N]` beside it. A worktree's git record is pointed at
    /// where it now is (`git worktree repair`). Returns where it went.
    public func moveBackKept(_ tomb: String) -> (to: String?, refusals: [DiskRefusal]) {
        let kept: DiskKeptTombstone?
        do {
            kept = try keptTombstones().first { $0.path == tomb }
        } catch {
            return (nil, [.badTombstone("the kept list could not be read: \(error)")])
        }
        guard let kept else { return (nil, [.notALeftover]) }
        // A worktree may come back under a free name beside its own. Anything
        // else (a build folder, a leftover) only under its own name: as
        // `target-restored` the table would no longer know it as build output
        // and nothing would offer to clean it, so while its name is taken it
        // stays kept aside, where its row offers Delete.
        var candidates = [kept.original]
        if Self.isWorktree(tomb) {
            candidates += [kept.original + "-restored"] + (2...20).map { kept.original + "-restored-\($0)" }
        }
        for target in candidates where renamex_np(tomb, target, UInt32(RENAME_EXCL)) == 0 {
            var refusals: [DiskRefusal] = []
            do {
                try lockedUpdate(keptURL) { (entries: inout [DiskKeptTombstone]) in
                    entries.removeAll { $0.path == tomb }
                }
            } catch {
                refusals.append(.badTombstone("moved back, but still listed as kept: \(error)"))
            }
            if Self.isWorktree(target) {
                // A copy at the original name (or anywhere watched) uses the
                // same record: `repair` would point it at whichever folder ran
                // it, so neither is repaired and the person is told.
                let sharing = Self.gitFileTarget(target).map { foldersUsing($0, besides: target) } ?? []
                if !sharing.isEmpty {
                    refusals.append(.recordShared([target] + sharing))
                } else if git.run(target, ["worktree", "repair"]).status != 0 {
                    refusals.append(.git("worktree repair failed in \(target)"))
                }
            }
            return (target, refusals)
        }
        let why = String(cString: strerror(errno))
        if !Self.isWorktree(tomb) {
            return (
                nil,
                [
                    .moveFailed(
                        "\(kept.original) exists again (\(why)), so this stays kept aside; Delete removes it")
                ]
            )
        }
        return (nil, [.moveFailed("no free name beside \(kept.original): \(why)")])
    }

    /// The folders other than `folder` whose `.git` file names the record
    /// `gitDir`: the rows of every watched checkout root and the folders
    /// beside `folder` (where a `cp -R` copy usually lands). One small read
    /// per folder that has a `.git` file.
    func foldersUsing(_ gitDir: String, besides folder: String) -> [String] {
        let record = DiskRoots.canonical(gitDir) ?? gitDir
        let own = DiskRoots.canonical(folder) ?? folder
        var parents = checkoutRoots
        parents.append((own as NSString).deletingLastPathComponent)
        var found: [String] = []
        for parent in Set(parents).sorted() {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [] {
                let candidate = parent + "/" + name
                guard candidate != own, !found.contains(candidate),
                    let target = Self.gitFileTarget(candidate),
                    (DiskRoots.canonical(target) ?? target) == record
                else { continue }
                found.append(candidate)
            }
        }
        return found
    }

    /// For a kept worktree tombstone's sheet: the commits only its reflog
    /// reaches, which Delete makes unreachable (as Remove's sheet says). 0
    /// for anything that is not a worktree; nil when git could not answer.
    public func keptHistoryOnly(_ tomb: String) -> Int? {
        guard let gitDir = Self.gitFileTarget(tomb) else { return 0 }
        return historyOnly(tomb, reflog: gitDir + "/logs/HEAD")
    }

    /// Where a worktree's `.git` file points (`gitdir: <path>`), made
    /// absolute against the worktree; nil when there is no such file.
    static func gitFileTarget(_ worktree: String) -> String? {
        guard isWorktree(worktree),
            let line = try? String(contentsOfFile: worktree + "/.git", encoding: .utf8),
            line.hasPrefix("gitdir:")
        else { return nil }
        let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        if target.hasPrefix("/") { return target }
        return URL(fileURLWithPath: target, relativeTo: URL(fileURLWithPath: worktree, isDirectory: true))
            .standardizedFileURL.path
    }

    static func isWorktree(_ folder: String) -> Bool {
        var isDirectory: ObjCBool = true
        return FileManager.default.fileExists(atPath: folder + "/.git", isDirectory: &isDirectory)
            && !isDirectory.boolValue
    }

    static func notOurTombstone(_ tomb: String, _ info: stat, roots: [String]) -> String? {
        let name = (tomb as NSString).lastPathComponent
        let parent = (tomb as NSString).deletingLastPathComponent
        let suffix = name.suffix(9)
        let hex = Set("0123456789ABCDEFabcdef")
        guard name.hasPrefix(tombstonePrefix), name.count > tombstonePrefix.count + 9, suffix.first == "-",
            suffix.dropFirst().allSatisfy({ hex.contains($0) })
        else { return "not a tombstone's name" }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return "not a directory (a link or a file)" }
        guard let resolved = DiskRoots.canonical(parent), resolved == parent,
            roots.contains(where: { parent == $0 || parent.hasPrefix($0 + "/") })
        else { return "not inside a watched folder" }
        var up = stat()
        guard lstat(parent, &up) == 0, up.st_dev == info.st_dev else {
            return "on another volume than its folder"
        }
        return nil
    }
}

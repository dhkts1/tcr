import Darwin
import Foundation

/// Whether the proxy holding the port was started by a TcrBar that is gone.
///
/// A TcrBar that crashes, or is killed, leaves its `tcr server` child running. The
/// next TcrBar finds the port held and, without this, treats its own proxy as a
/// stranger's. It takes back only the process it wrote down when it started it:
/// the path, the arguments and parent 1 also describe a proxy a LaunchAgent runs,
/// or one started with nohup in a terminal since closed, and those are not
/// TcrBar's to take.
///
/// A proxy started by a TcrBar from before the record existed is therefore not
/// taken back here. The first launch after an update still asks it to hand over
/// (`TcrBarApp`, `applicationDidFinishLaunching`).
struct OrphanedProxy: Equatable {
    /// The `UserDefaults` key the record is kept under.
    static let recordKey = "startedServer"

    let pid: Int32
    /// Seconds since 1970. A pid is reused; a pid with its start time is not.
    let startedAt: Double

    init(pid: Int32, startedAt: Double) {
        self.pid = pid
        self.startedAt = startedAt
    }

    /// The running process with this pid, or `nil` when it cannot be read.
    init?(running pid: Int32) {
        guard let process = ProcessTable.snapshot(pid: pid) else { return nil }
        self.init(pid: pid, startedAt: process.startedAt.timeIntervalSince1970)
    }

    /// The server TcrBar started last, or `nil` when none was recorded.
    init?(recordedIn defaults: UserDefaults) {
        guard let record = defaults.dictionary(forKey: Self.recordKey),
            let pid = record["pid"] as? Int, let startedAt = record["startedAt"] as? Double
        else { return nil }
        self.init(pid: Int32(truncatingIfNeeded: pid), startedAt: startedAt)
    }

    func record(in defaults: UserDefaults) {
        defaults.set(["pid": Int(pid), "startedAt": startedAt], forKey: Self.recordKey)
    }

    /// Whether the process with this pid is the recorded server, and has lost the
    /// TcrBar that started it. A second TcrBar running now still is its parent.
    static func isOurs(pid: Int32, defaults: UserDefaults) -> Bool {
        guard let recorded = OrphanedProxy(recordedIn: defaults),
            recorded == OrphanedProxy(running: pid)
        else { return false }
        return ProcessTable.snapshot(pid: pid)?.parentPid == 1
    }

    /// The pid in `tcr`'s stand-down line, `another proxy holds :3456 (pid 55)`.
    /// `src/stores/singleton/tests.rs` pins that wording.
    static func incumbentPid(inMessage message: String) -> Int32? {
        guard
            let regex = try? NSRegularExpression(
                pattern: #"another proxy holds :\d+ \(pid (\d+)\)"#),
            let match = regex.firstMatch(
                in: message, range: NSRange(message.startIndex..., in: message)),
            let pid = Range(match.range(at: 1), in: message)
        else { return nil }
        return Int32(message[pid])
    }

    /// Whether the process holds a listening TCP socket. `false` when its
    /// descriptors cannot be read.
    static func isListening(pid: Int32) -> Bool {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        var fds = [proc_fdinfo](
            repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.size)
        let got = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        return fds.prefix(max(0, Int(got)) / MemoryLayout<proc_fdinfo>.size).contains { fd in
            guard Int32(fd.proc_fdtype) == PROX_FDTYPE_SOCKET else { return false }
            var info = socket_fdinfo()
            return proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size
                && info.psi.soi_kind == Int32(SOCKINFO_TCP)
                && info.psi.soi_proto.pri_tcp.tcpsi_state == Int32(TSI_S_LISTEN)
        }
    }
}

import Foundation

/// Whether the proxy holding the port was started by a TcrBar that is gone.
///
/// A TcrBar that crashes, or is killed, leaves its `tcr server` child running. The
/// next TcrBar finds the port held and, without this, treats its own proxy as a
/// stranger's. A proxy somebody started in a terminal, or that launchd runs, is
/// not TcrBar's and is never taken at launch.
enum OrphanedProxy {
    /// The pid in `tcr`'s stand-down line, `another proxy holds :3456 (pid 55)`.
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

    /// The pure decision: the process has lost its parent, and it was started as
    /// this app starts `executable`, by the same path from inside an app bundle
    /// and with one of this app's own argument sets.
    ///
    /// The path is the one in `argv`, not the file the process runs: an update
    /// replaces the bundle, and the old file's path goes with it.
    static func matches(parentPid: Int32, arguments: [String], executable: String) -> Bool {
        let ownArgumentSets = [
            ServerController.safeArguments, ServerController.takeoverArguments,
            ServerController.legacyTakeoverArguments,
        ]
        return parentPid == 1
            && executable.hasSuffix(".app/Contents/MacOS/tcr")
            && arguments.first == executable
            && ownArgumentSets.contains(Array(arguments.dropFirst()))
    }

    /// ``matches(parentPid:arguments:executable:)`` for a running process.
    /// `false` when the process cannot be read.
    static func isOurs(pid: Int32, executable: String) -> Bool {
        guard let parent = ProcessTable.snapshot(pid: pid)?.parentPid,
            let arguments = ProcessTable.arguments(pid: pid)
        else { return false }
        return matches(parentPid: parent, arguments: arguments, executable: executable)
    }
}

import Foundation
import XCTest

@testable import TcrBarCore

/// A proxy an earlier TcrBar left running is taken back at launch; anybody
/// else's is left alone. Every `tcr` here is a script in a temp directory that
/// records how it was called, so no proxy is involved.
@MainActor
final class OrphanedProxyTests: XCTestCase {
    private let bundled = "/Applications/TcrBar.app/Contents/MacOS/tcr"

    private let suite = "tcr.orphaned-proxy-tests.\(UUID().uuidString)"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite) ?? .standard }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    /// A process with parent 1 whose argv is exactly what TcrBar starts, as a
    /// LaunchAgent, or nohup in a closed terminal, runs the bundled `tcr`. It is a
    /// shell waiting on a pipe that nobody writes.
    private func launchAgentLikeProxy() throws -> Int32 {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try "/usr/bin/mkfifo pipe; read -t 30 line <> pipe\n".write(
            to: directory.appendingPathComponent("server"), atomically: true, encoding: .utf8)
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/bash")
        launcher.currentDirectoryURL = directory
        launcher.arguments = [
            "-c",
            #"(exec -a "$0" /bin/bash server --headless --no-replace) >/dev/null 2>&1 & echo $!"#,
            bundled,
        ]
        let output = Pipe()
        launcher.standardOutput = output
        try launcher.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        launcher.waitUntilExit()
        let pid = try XCTUnwrap(
            Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        addTeardownBlock { kill(pid, SIGKILL) }
        let expected = [bundled, "server", "--headless", "--no-replace"]
        let deadline = Date().addingTimeInterval(10)
        while ProcessTable.arguments(pid: pid) != expected, Date() < deadline {
            usleep(10_000)
        }
        XCTAssertEqual(ProcessTable.arguments(pid: pid), expected)
        XCTAssertEqual(ProcessTable.snapshot(pid: pid)?.parentPid, 1)
        return pid
    }

    func testALaunchAgentsProxyIsNotTaken() throws {
        let pid = try launchAgentLikeProxy()
        XCTAssertFalse(OrphanedProxy.isOurs(pid: pid, defaults: defaults), "nothing recorded")

        let process = try XCTUnwrap(OrphanedProxy(running: pid))
        OrphanedProxy(pid: pid, startedAt: process.startedAt - 1).record(in: defaults)
        XCTAssertFalse(
            OrphanedProxy.isOurs(pid: pid, defaults: defaults), "the pid of an earlier process")
        OrphanedProxy(pid: pid + 1, startedAt: process.startedAt).record(in: defaults)
        XCTAssertFalse(OrphanedProxy.isOurs(pid: pid, defaults: defaults), "another process")

        process.record(in: defaults)
        XCTAssertTrue(
            OrphanedProxy.isOurs(pid: pid, defaults: defaults), "the process TcrBar wrote down")
    }

    func testARecordedServerWhoseTcrBarStillRunsIsNotAnOrphan() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate() }
        try XCTUnwrap(OrphanedProxy(running: child.processIdentifier)).record(in: defaults)
        XCTAssertFalse(OrphanedProxy.isOurs(pid: child.processIdentifier, defaults: defaults))
    }

    func testOnlyAListeningProcessIsListening() {
        XCTAssertFalse(OrphanedProxy.isListening(pid: getpid()), "before")
        let socket = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(socket) }
        XCTAssertEqual(listen(socket, 1), 0)
        XCTAssertTrue(OrphanedProxy.isListening(pid: getpid()))
    }

    func testReadsThePidOutOfTheStandDownLine() {
        XCTAssertEqual(
            OrphanedProxy.incumbentPid(
                inMessage: "[tcr] another proxy holds :3456 (pid 76971) and it is still listening"),
            76971)
        XCTAssertNil(OrphanedProxy.incumbentPid(inMessage: "failed to bind 127.0.0.1:3456"))
    }

    /// A stand-in `tcr`: `--no-replace` finds `incumbent` on the port, `--replace`
    /// cannot get the handoff.
    private func fakeTcr(in directory: URL, incumbent: Int32) throws -> URL {
        let script = directory.appendingPathComponent("tcr")
        try """
        #!/bin/sh
        echo "$*" >> "\(directory.path)/calls"
        case "$*" in
          *--help*) echo "--replace --no-replace" ;;
          *--no-replace*) echo "another proxy holds :3456 (pid \(incumbent))" >&2 ;;
          *) echo "tcr-handoff-unavailable: No such file or directory" >&2; exit 1 ;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    private func callsAfterLaunch(
        recorded: Bool, until done: (ServerController.State) -> Bool
    ) async throws -> [String] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let incumbent = try launchAgentLikeProxy()
        if recorded { OrphanedProxy(running: incumbent)?.record(in: defaults) }
        let controller = ServerController(defaults: defaults)
        controller.startAtLaunch(executable: try fakeTcr(in: directory, incumbent: incumbent))
        let deadline = Date().addingTimeInterval(20)
        while !done(controller.state), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(done(controller.state), "ended in \(controller.state)")
        // Long enough for a takeover that should not happen to show itself.
        try await Task.sleep(for: .milliseconds(300))
        return try String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }

    func testAnOrphanIsTakenBackAtLaunchOnce() async throws {
        let calls = try await callsAfterLaunch(recorded: true) {
            if case .takeoverRefused = $0 { return true }
            return false
        }
        XCTAssertEqual(
            calls,
            ["server --headless --no-replace", "server --help", "server --headless --replace"])
    }

    func testAStrangersProxyKeepsThePort() async throws {
        let calls = try await callsAfterLaunch(recorded: false) {
            if case .incumbentHoldsPort = $0 { return true }
            return false
        }
        XCTAssertEqual(calls, ["server --headless --no-replace"])
    }

    /// The row with the sentence must not leave and come back around a takeover.
    func testTheServerRowLeavesOnlyOnceStartedAndThePanelIsShut() {
        XCTAssertTrue(ServerController.harness(pinned: .idle).drawsServerRow)
        XCTAssertFalse(ServerController.harness(pinned: .supervising(pid: 1)).drawsServerRow)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("tcr")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: script.path)
        } catch { return XCTFail("fixture: \(error)") }

        let controller = ServerController(defaults: defaults)
        defer { controller.stop() }
        var childListens = false
        controller.isListening = { _ in childListens }
        controller.startAtLaunch(executable: script)
        guard case .supervising(let pid) = controller.state else {
            return XCTFail("not started: \(controller.state)")
        }
        XCTAssertTrue(controller.drawsServerRow, "the child may still be refused")
        XCTAssertEqual(controller.panelSentence(serving: false), "Starting tcr…")
        controller.setPanelOpen(true)
        controller.pollAnswered()
        XCTAssertEqual(
            controller.panelSentence(serving: true), "Starting tcr…",
            "the proxy being replaced answered, not the child")
        XCTAssertNil(OrphanedProxy(recordedIn: defaults), "a start may still be refused")
        childListens = true
        controller.pollAnswered()
        XCTAssertNotEqual(controller.panelSentence(serving: true), "Starting tcr…")
        XCTAssertEqual(OrphanedProxy(recordedIn: defaults), OrphanedProxy(running: pid))
        XCTAssertTrue(controller.drawsServerRow, "the panel is open")
        controller.setPanelOpen(false)
        XCTAssertFalse(controller.drawsServerRow)
        controller.setPanelOpen(true)
        XCTAssertFalse(controller.drawsServerRow)
    }
}

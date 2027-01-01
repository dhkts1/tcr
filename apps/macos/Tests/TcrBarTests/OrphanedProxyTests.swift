import Foundation
import XCTest

@testable import TcrBarCore

/// A proxy an earlier TcrBar left running is taken back at launch; anybody
/// else's is left alone. Every `tcr` here is a script in a temp directory that
/// records how it was called, so no proxy is involved.
@MainActor
final class OrphanedProxyTests: XCTestCase {
    private let bundled = "/Applications/TcrBar.app/Contents/MacOS/tcr"

    private func matches(
        parent: Int32 = 1, _ arguments: [String], executable: String? = nil
    ) -> Bool {
        OrphanedProxy.matches(
            parentPid: parent, arguments: arguments, executable: executable ?? bundled)
    }

    func testAProxyTcrBarStartedAndLostIsAnOrphan() {
        XCTAssertTrue(matches([bundled, "server", "--headless", "--no-replace"]))
        XCTAssertTrue(matches([bundled, "server", "--headless", "--replace"]))
    }

    func testSomebodyElsesProxyIsNot() {
        let ours = ["server", "--headless", "--no-replace"]
        XCTAssertFalse(matches(parent: 812, [bundled] + ours), "its parent still runs")
        XCTAssertFalse(matches(["/opt/bin/tcr"] + ours), "another copy of tcr")
        XCTAssertFalse(matches([bundled, "server", "--port", "4000"]), "not how TcrBar starts it")
        XCTAssertFalse(
            matches(["/opt/bin/tcr"] + ours, executable: "/opt/bin/tcr"),
            "launchd runs a tcr outside the bundle with parent 1 too")
    }

    func testReadsThePidOutOfTheStandDownLine() {
        XCTAssertEqual(
            OrphanedProxy.incumbentPid(
                inMessage: "[tcr] another proxy holds :3456 (pid 76971) and it is still listening"),
            76971)
        XCTAssertNil(OrphanedProxy.incumbentPid(inMessage: "failed to bind 127.0.0.1:3456"))
    }

    /// A stand-in `tcr`: `--no-replace` finds pid 4242 on the port, `--replace`
    /// cannot get the handoff.
    private func fakeTcr(in directory: URL) throws -> URL {
        let script = directory.appendingPathComponent("tcr")
        try """
        #!/bin/sh
        echo "$*" >> "\(directory.path)/calls"
        case "$*" in
          *--help*) echo "--replace --no-replace" ;;
          *--no-replace*) echo "another proxy holds :3456 (pid 4242)" >&2 ;;
          *) echo "tcr-handoff-unavailable: No such file or directory" >&2; exit 1 ;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    private func callsAfterLaunch(
        orphan: Bool, until done: (ServerController.State) -> Bool
    ) async throws -> [String] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = ServerController()
        controller.isOrphanOfTcrBar = { pid, _ in pid == 4242 && orphan }
        controller.startAtLaunch(executable: try fakeTcr(in: directory))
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
        let calls = try await callsAfterLaunch(orphan: true) {
            if case .takeoverRefused = $0 { return true }
            return false
        }
        XCTAssertEqual(
            calls,
            ["server --headless --no-replace", "server --help", "server --headless --replace"])
    }

    func testAStrangersProxyKeepsThePort() async throws {
        let calls = try await callsAfterLaunch(orphan: false) {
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

        let controller = ServerController()
        defer { controller.stop() }
        controller.startAtLaunch(executable: script)
        guard case .supervising(let pid) = controller.state else {
            return XCTFail("not started: \(controller.state)")
        }
        XCTAssertTrue(controller.drawsServerRow, "the child may still be refused")
        XCTAssertEqual(controller.panelSentence(serving: false), "Starting tcr…")
        controller.setPanelOpen(true)
        controller.startGraceEnded(pid: pid)
        XCTAssertTrue(controller.drawsServerRow, "the panel is open")
        controller.setPanelOpen(false)
        XCTAssertFalse(controller.drawsServerRow)
        controller.setPanelOpen(true)
        XCTAssertFalse(controller.drawsServerRow)
    }
}

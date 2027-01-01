import AppKit
import XCTest

@testable import TcrBarCore

/// The one sentence the panel draws about the server, and the slot it has to fit.
final class PanelSentenceTests: XCTestCase {
    /// What `tcr server --replace` prints when the proxy's handoff socket file is gone.
    private let socketGone = """
        Error: tcr-handoff-unavailable: could not connect to the incumbent listener handoff \
        endpoint; stop it explicitly, or use --replace if it runs tcr 1.2.17 or newer and \
        handoff is enabled; no process was signalled

        Caused by:
            No such file or directory (os error 2)
        """

    private func refused(_ stderr: String) -> ServerController.State {
        ServerController.classifyExit(intent: .takeover, exitCode: 1, stderr: stderr)
    }

    func testAMissingHandoffFileIsOnePlainSentence() {
        let state = refused(socketGone)
        XCTAssertEqual(
            state.panelSentence(serving: true),
            "tcr is serving, but TcrBar can't restart it: its handoff file is missing.")
        XCTAssertTrue(state.summary.contains("os error 2"), "the cause stays in the hover help")
    }

    func testAProxyThatAnsweredNoPollIsNotCalledServing() {
        XCTAssertEqual(
            refused(socketGone).panelSentence(serving: false),
            "tcr is running, but TcrBar can't restart it: its handoff file is missing.")
    }

    func testAHandoffThatTimedOutDoesNotBlameTheFile() {
        XCTAssertEqual(
            refused("Error: tcr-handoff-unavailable: timed out connecting")
                .panelSentence(serving: true),
            "tcr is serving, but TcrBar can't restart it: the handoff got no answer.")
    }

    func testAnExitDrawsTheFirstLineOnly() {
        let state = ServerController.State.exited(
            exitCode: 1, message: "Error: config is not JSON\n\nCaused by:\n    line 3")
        XCTAssertEqual(
            state.panelSentence(serving: false), "Server exited (1): Error: config is not JSON")
    }

    /// The narrowest slot is the Accounts tab's: the panel's 352 pt less "Take
    /// over port…" (121 pt) and the gaps beside it. Two lines at the footer's
    /// 12.5 pt are 30 pt; a third makes the panel taller. This target cannot link
    /// the app, so the numbers are `V4`'s by hand, and the render scene
    /// `01j-handoff-unavailable` shows the same with the real ones.
    func testEveryFixedSentenceFitsTheSlot() {
        let width: CGFloat = 352 - 121 - 2 * 8
        let states: [ServerController.State] = [
            .idle, .supervising(pid: 99999),
            .incumbentHoldsPort(message: "another proxy holds :3456 (pid 55)"),
            refused(socketGone), refused("Error: tcr-handoff-unavailable: timed out"),
            refused("another proxy holds :3456 (pid 55); quit the host application"),
            refused("another proxy holds :3456 (pid 55)"),
            .incumbentNotAnswering(message: "x"), .incumbentIsStale(message: "x"),
            .toolTooOld(message: "x"), .toolMissing(searched: ["a", "b"]),
        ]
        for state in states {
            for serving in [true, false] {
                let sentence = state.panelSentence(serving: serving)
                let height = (sentence as NSString).boundingRect(
                    with: NSSize(width: width, height: 1000), options: [.usesLineFragmentOrigin],
                    attributes: [.font: NSFont.systemFont(ofSize: 12.5)]
                ).height
                XCTAssertLessThanOrEqual(
                    height, 30, sentence)
            }
        }
    }
}

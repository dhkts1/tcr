import Foundation

/// The one sentence the panel draws about the server.
///
/// The panel keeps a slot two lines tall for it beside "Take over port…", in
/// every state, so nothing moves when one sentence replaces another. Each
/// fixed sentence here has to fit that slot, which `PanelSentenceTests` measures;
/// only what a server that exited printed can be longer. The whole of what `tcr` printed is ``ServerController/State/summary``: the
/// sentence's hover help, and the log.
extension ServerController.State {
    /// - Parameters:
    ///   - serving: the last poll was answered. Without it nothing here says the
    ///     proxy serves, because a process can hold the port and answer nothing.
    ///   - executablePath: the `tcr` that was run, named when it is too old.
    public func panelSentence(serving: Bool, executablePath: String? = nil) -> String {
        switch self {
        case .idle, .supervising, .toolMissing:
            return summary
        case .incumbentHoldsPort:
            return startDisabledReason
                ?? "tcr was already running. TcrBar did not start it, so it left it alone."
        case .takeoverRefused(let message) where message.contains(Self.handoffUnavailableMarker):
            // ENOENT is the only failure that says what is wrong: the socket file
            // was deleted, or the proxy is too old to have made one.
            let reason =
                message.contains("No such file or directory")
                ? "its handoff file is missing." : "the handoff got no answer."
            return "tcr is \(serving ? "serving" : "running"), but TcrBar can't restart it: \(reason)"
        case .takeoverRefused(let message) where message.contains("host application"):
            return "tcr runs inside another program. Quit that program to restart it."
        case .takeoverRefused:
            return "The takeover didn't happen. The old proxy is still on the port."
        case .incumbentNotAnswering:
            return "Not serving: a process holds the port but doesn't answer. Stop it."
        case .incumbentIsStale:
            return "The running tcr is older than the one installed. Take over to update."
        case .toolTooOld:
            return "This tcr is too old to take over the port. Run tcr update."
        case .exited(let code, let message):
            // Already a written sentence that says what to do, so it is drawn whole.
            if PredatesCodexRefusal.matches(message) { return summary(executablePath: executablePath) }
            let first = message.split(whereSeparator: \.isNewline).first.map(String.init)
            return "Server exited (\(code)): \(first ?? "no output")"
        }
    }

    /// What `tcr` prints when the running proxy's handoff endpoint cannot be
    /// reached (`src/stores/restart.rs`, `request_listener`).
    static let handoffUnavailableMarker = "tcr-handoff-unavailable"
}

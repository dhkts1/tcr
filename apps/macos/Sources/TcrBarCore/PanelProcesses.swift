import Foundation

/// A poll's process reading for the panel: the running `claude` count the
/// no-requests banner reads, and the Tools tab's running-call stats, off ONE
/// walk of the process table, taken off the main thread.
///
/// Both used to be read on the main actor, each with its own
/// ``ProcessTable/read()``: two walks per poll, and one more on every open,
/// between the click and the first frame. Measured on one machine with 691
/// processes: a walk took 6.3 ms at the median and 50 ms at p90, so an open
/// could stall the main thread for 100 ms before the panel drew. The figures
/// are the same either way; only where the walk runs, and how often, changed.
public enum PanelProcesses {
    public struct Reading: Equatable, Sendable {
        /// How many processes are named `claude`.
        public let claudeCount: Int
        /// ``ProcessStats/poll(calls:table:previous:now:tolerance:)`` over the
        /// same table; empty when no call was asked about.
        public let running: [String: RunningCallStats]
    }

    /// One walk of `table` on a detached task, both answers derived from it.
    /// `calls` empty skips the match and returns no running stats, which is
    /// what the Tools tab draws for a poll with nothing running.
    @MainActor
    public static func read(
        calls: [RunningCallKey], previous: [String: RunningCallStats], now: Date,
        table: @escaping @Sendable () -> [ProcessSnapshot] = { ProcessTable.read() }
    ) async -> Reading {
        await Task.detached(priority: .utility) {
            let snapshot = table()
            let running =
                calls.isEmpty
                ? [:]
                : ProcessStats.poll(calls: calls, table: snapshot, previous: previous, now: now)
            return Reading(
                claudeCount: snapshot.filter { $0.name == "claude" }.count, running: running)
        }.value
    }
}

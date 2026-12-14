import Foundation
import XCTest

@testable import TcrBarCore

final class PanelProcessesTests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_000)

    private static func process(
        pid: Int32, parent: Int32, name: String, cpu: Double = 1, rss: UInt64 = 4096
    ) -> ProcessSnapshot {
        ProcessSnapshot(
            pid: pid, parentPid: parent, processGroup: pid, name: name, startedAt: start,
            cpuSeconds: cpu, residentBytes: rss)
    }

    /// Two `claude` sessions, one running a Bash call whose shell (`zsh`, pid 30)
    /// has a child; one unrelated process.
    private static let table: [ProcessSnapshot] = [
        process(pid: 10, parent: 1, name: "claude"),
        process(pid: 11, parent: 1, name: "claude"),
        process(pid: 30, parent: 10, name: "zsh", cpu: 2, rss: 1000),
        process(pid: 31, parent: 30, name: "cargo", cpu: 5, rss: 3000),
        process(pid: 40, parent: 1, name: "Finder"),
    ]

    private final class WalkCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var offMain = true
        func record() {
            lock.lock()
            value += 1
            if Thread.isMainThread { offMain = false }
            lock.unlock()
        }
        var walks: Int { lock.withLock { value } }
        var allOffMain: Bool { lock.withLock { offMain } }
    }

    /// Both answers come from ONE walk, and that walk is not on the main
    /// thread: the main thread is the one that draws the panel.
    @MainActor
    func testOneWalkOffTheMainThreadAnswersBoth() async {
        let count = WalkCount()
        let call = RunningCallKey(
            id: "call-1", sessionPid: 10, startedMs: Int64(Self.start.timeIntervalSince1970 * 1000))
        let reading = await PanelProcesses.read(
            calls: [call], previous: [:], now: Self.start.addingTimeInterval(5),
            table: {
                count.record()
                return Self.table
            })
        XCTAssertEqual(count.walks, 1, "claude count and running stats share one walk")
        XCTAssertTrue(count.allOffMain, "the process walk ran on the main thread")
        XCTAssertEqual(reading.claudeCount, 2)
        // The known-correct item: the call's shell, with its child's figures summed in.
        let stats = reading.running["call-1"]
        XCTAssertEqual(stats?.pid, 30)
        XCTAssertEqual(stats?.cpuSeconds, 7)
        XCTAssertEqual(stats?.residentBytes, 4000)
    }

    /// Nothing running still counts `claude`, which the banner needs on every
    /// poll, and returns no stats rather than a stale map.
    @MainActor
    func testNoCallsStillCountsClaude() async {
        let reading = await PanelProcesses.read(
            calls: [], previous: [:], now: Self.start, table: { Self.table })
        XCTAssertEqual(reading.claudeCount, 2)
        XCTAssertTrue(reading.running.isEmpty)
    }
}

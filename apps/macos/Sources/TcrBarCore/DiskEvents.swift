import CoreServices
import Darwin
import Foundation

/// Where FSEvents left off: the last event id seen and the volume's event-store
/// UUID. A different UUID means the store was reset and the id means nothing.
public struct DiskEventMark: Codable, Equatable, Sendable {
    public var eventID: UInt64
    public var volumeUUID: String
}

/// What changed under the roots since a mark.
public struct DiskChanges: Equatable, Sendable {
    /// Directories FSEvents named (directory-level events: the parent of a
    /// changed file, never the file).
    public var paths: Set<String> = []
    /// Roots whose history cannot be trusted (`MustScanSubDirs`, a dropped
    /// event, wrapped ids, a reset store): everything under them is stale.
    public var rescanRoots: Set<String> = []
    public var mark: DiskEventMark?
}

/// FSEvents, used two ways and never left running while the Disk tab is hidden:
///
/// - ``replay(roots:since:timeout:)``: the volume's persistent history since
///   a mark, read when the tab appears. The stream is created with
///   `sinceWhen`, drained until `HistoryDone`, and torn down: nothing stays
///   resident between openings.
/// - ``DiskLiveStream``: a stream held only while the tab is visible.
///
/// Directory-level events, no `FileEvents` flag: one event per changed
/// directory, which is all a per-part rescan needs.
public enum DiskEvents {
    /// The event-store UUID of the volume holding `path`.
    public static func volumeUUID(for path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0, let uuid = FSEventsCopyUUIDForDevice(st.st_dev) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    public static func currentMark(for path: String) -> DiskEventMark? {
        volumeUUID(for: path).map { DiskEventMark(eventID: FSEventsGetCurrentEventId(), volumeUUID: $0) }
    }

    /// Everything that changed under `roots` since `mark`. With no mark, or a
    /// mark from another event store, every root is reported stale.
    public static func replay(roots: [String], since mark: DiskEventMark?, timeout: TimeInterval = 20)
        -> DiskChanges
    {
        guard let first = roots.first, let now = currentMark(for: first) else {
            return DiskChanges(rescanRoots: Set(roots))
        }
        // Only the store UUID is compared. `FSEventsGetCurrentEventId()` was measured
        // frozen inside a process that had already run a stream (2026-12-14), so
        // an id comparison against it skipped real history; wrapped ids arrive as
        // `EventIdsWrapped` in the stream itself.
        guard let mark, mark.volumeUUID == now.volumeUUID else {
            return DiskChanges(rescanRoots: Set(roots), mark: now)
        }
        let collector = Collector(roots: roots)
        let done = DispatchSemaphore(value: 0)
        collector.onHistoryDone = { done.signal() }
        guard let stream = makeStream(roots: roots, since: mark.eventID, latency: 0, collector: collector)
        else {
            return DiskChanges(rescanRoots: Set(roots), mark: now)
        }
        let queue = DispatchQueue(label: "tcr.disk.replay", qos: .utility)
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        let finished = done.wait(timeout: .now() + timeout) == .success
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        var changes = queue.sync { collector.changes }
        if !finished { changes.rescanRoots.formUnion(roots) }
        changes.mark = DiskEventMark(
            eventID: max(changes.mark?.eventID ?? 0, mark.eventID), volumeUUID: now.volumeUUID)
        return changes
    }

    final class Collector {
        let roots: [String]
        var changes = DiskChanges()
        var onHistoryDone: (() -> Void)?
        var onBatch: ((DiskChanges) -> Void)?

        init(roots: [String]) { self.roots = roots }

        func receive(paths: [String], flags: [FSEventStreamEventFlags], ids: [FSEventStreamEventId]) {
            var batch = DiskChanges()
            let distrust =
                kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
                | kFSEventStreamEventFlagRootChanged
            var historyDone = false
            var delivered: UInt64 = 0
            for (index, path) in paths.enumerated() {
                let flag = Int(flags[index])
                if flag & kFSEventStreamEventFlagHistoryDone != 0 {
                    // Its id is not a delivered change: taking it as the mark would
                    // skip events fseventsd has not flushed yet (measured: the
                    // newest changes reach a history reader seconds late).
                    historyDone = true
                    continue
                }
                delivered = max(delivered, ids[index])
                let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
                if flag & distrust != 0 {
                    let root = roots.first { trimmed == $0 || trimmed.hasPrefix($0 + "/") }
                    batch.rescanRoots.formUnion(root.map { [$0] } ?? roots)
                } else {
                    batch.paths.insert(trimmed)
                }
            }
            if delivered > 0 { batch.mark = DiskEventMark(eventID: delivered, volumeUUID: "") }
            changes.paths.formUnion(batch.paths)
            changes.rescanRoots.formUnion(batch.rescanRoots)
            if let mark = batch.mark, mark.eventID > (changes.mark?.eventID ?? 0) { changes.mark = mark }
            onBatch?(batch)
            if historyDone { onHistoryDone?() }
        }
    }

    static func makeStream(roots: [String], since: UInt64, latency: TimeInterval, collector: Collector)
        -> FSEventStreamRef?
    {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(collector).toOpaque(), retain: nil, release: nil,
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            let collector = Unmanaged<Collector>.fromOpaque(info).takeUnretainedValue()
            let array = unsafeBitCast(paths, to: NSArray.self)
            let names = (0..<count).compactMap { array[$0] as? String }
            collector.receive(
                paths: names, flags: Array(UnsafeBufferPointer(start: flags, count: count)),
                ids: Array(UnsafeBufferPointer(start: ids, count: count)))
        }
        return FSEventStreamCreate(
            nil, callback, &context, roots as CFArray, since, latency,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer))
    }
}

/// A stream held only while the Disk tab is visible. Stopping it (the tab
/// hiding) leaves no thread and no stream behind; the next opening replays
/// history from the mark it ended on.
public final class DiskLiveStream {
    private let collector: DiskEvents.Collector
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "tcr.disk.live", qos: .utility)
    private let start: DiskEventMark

    /// `onBatch` runs on a private utility queue.
    public init?(
        roots: [String], since mark: DiskEventMark, latency: TimeInterval = 2,
        onBatch: @escaping (DiskChanges) -> Void
    ) {
        collector = DiskEvents.Collector(roots: roots)
        start = mark
        collector.onBatch = onBatch
        guard
            let stream = DiskEvents.makeStream(
                roots: roots, since: mark.eventID, latency: latency, collector: collector)
        else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    /// Stops the stream and returns the mark to resume from.
    public func stop() -> DiskEventMark? {
        guard let stream else { return nil }
        FSEventStreamFlushSync(stream)
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        let last = queue.sync { collector.changes.mark?.eventID } ?? start.eventID
        return DiskEventMark(eventID: max(last, start.eventID), volumeUUID: start.volumeUUID)
    }

    deinit { _ = stop() }
}

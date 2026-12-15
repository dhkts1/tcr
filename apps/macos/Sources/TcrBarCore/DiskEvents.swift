import CoreServices
import Foundation

/// What a live FSEvents batch named under the roots.
public struct DiskChanges: Equatable, Sendable {
    /// Directories FSEvents named (directory-level events: the parent of a
    /// changed file, never the file).
    public var paths: Set<String> = []
    /// Roots whose events cannot be trusted (`MustScanSubDirs`, a dropped
    /// event, a changed root): everything under them is stale.
    public var rescanRoots: Set<String> = []

    public init(paths: Set<String> = [], rescanRoots: Set<String> = []) {
        self.paths = paths
        self.rescanRoots = rescanRoots
    }
}

/// A directory-level FSEvents stream held ONLY while the Disk tab is visible,
/// from "now": it names which rows change while someone is looking.
///
/// No history is replayed and no event id is stored. Measured on this Mac
/// (2026-12-14): replaying one hour for `~/worktrees` took 85 to 99 s and 30
/// to 60 s of fseventsd CPU, its cost following the whole machine's event
/// rate; fseventsd dropped its whole history mid-session and a stale id then
/// returned "history done" with no events and no flag. With the tab closed,
/// staleness comes from a few `stat`s per row instead (``DiskScanner``). The
/// live stream itself cost 0.23 s CPU per 5 minutes for 133k events.
public final class DiskLiveStream {
    final class Collector {
        let roots: [String]
        let onBatch: (DiskChanges) -> Void

        init(roots: [String], onBatch: @escaping (DiskChanges) -> Void) {
            self.roots = roots
            self.onBatch = onBatch
        }

        func receive(paths: [String], flags: [FSEventStreamEventFlags]) {
            var batch = DiskChanges()
            let distrust =
                kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
            for (index, path) in paths.enumerated() {
                let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
                if Int(flags[index]) & distrust != 0 {
                    let root = roots.first { trimmed == $0 || trimmed.hasPrefix($0 + "/") }
                    batch.rescanRoots.formUnion(root.map { [$0] } ?? roots)
                } else {
                    batch.paths.insert(trimmed)
                }
            }
            onBatch(batch)
        }
    }

    private let collector: Collector
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "tcr.disk.live", qos: .utility)

    /// Streams running in this process: one while a Disk tab is looked at,
    /// none otherwise.
    public static var active: Int {
        activeLock.lock()
        defer { activeLock.unlock() }
        return activeCount
    }
    private static let activeLock = NSLock()
    nonisolated(unsafe) private static var activeCount = 0
    private static func count(_ delta: Int) {
        activeLock.lock()
        activeCount += delta
        activeLock.unlock()
    }

    /// `onBatch` runs on a private utility queue.
    public init?(roots: [String], latency: TimeInterval = 2, onBatch: @escaping (DiskChanges) -> Void) {
        collector = Collector(roots: roots, onBatch: onBatch)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(collector).toOpaque(),
            // The stream holds its own reference: a callback already queued
            // when the stream is stopped still finds its collector.
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<Collector>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<Collector>.fromOpaque(info).release()
            },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let collector = Unmanaged<Collector>.fromOpaque(info).takeUnretainedValue()
            let array = unsafeBitCast(paths, to: NSArray.self)
            collector.receive(
                paths: (0..<count).compactMap { array[$0] as? String },
                flags: Array(UnsafeBufferPointer(start: flags, count: count)))
        }
        guard
            let stream = FSEventStreamCreate(
                nil, callback, &context, roots as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                latency, FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes))
        else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        Self.count(+1)
    }

    /// Stops and releases the stream; no thread or stream is left behind.
    /// `false` when it was already stopped.
    @discardableResult
    public func stop() -> Bool {
        guard let stream else { return false }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        Self.count(-1)
        self.stream = nil
        return true
    }

    deinit { stop() }
}

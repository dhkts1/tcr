import Darwin
import Foundation

/// A directory's size in one kernel call: APFS directory statistics.
///
/// UNDOCUMENTED. `fsctl(path, 0xC1104A71, buffer, 0)` is what `apfs.util -S`
/// calls; the layout was read off that tool (change counter at +0x30,
/// descendant count at +0x38, physical bytes at +0x40). Apple may change or
/// remove it in any release, so every result is validated and anything odd
/// falls back to the walk (``DiskDirStats/size(of:fallback:)``).
///
/// Measured on this Mac (2026-12-14): it matched `du -sk` byte for byte on 341
/// of 365 roots (the rest changed between the two reads), and sized 17
/// worktrees in 5.4 s wall and 1.3 s CPU against 35 to 90 s for a walk. On a
/// directory that is not marked for statistics it still walks, inside the
/// kernel: a 1M-entry worktree took 26.9 s wall and 4.2 s CPU.
///
/// Its numbers are `du`'s, with `du`'s blind spots: a clone counts in full, a
/// compressed file as 0, a hard link where its first name is. So it is a
/// SIZE, never what deleting frees; that is the exact walk's
/// (``BulkAttributeSizer``), on demand.
///
/// Marking a directory (`apfs.util -M`) makes reads near-free and the change
/// counter meaningful, but writes a flag on the user's folders and costs every
/// write below them: that needs Gil's approval, so nothing here marks.
public enum DiskDirStats {
    public struct Reading: Equatable, Sendable {
        public var bytes: Int64
        public var descendants: Int64
        /// Rises on every write below a MARKED directory; 0 when unmarked.
        public var counter: UInt64
    }

    static let request: UInt = 0xC110_4A71

    /// The kernel's reading, or `nil` when the call failed or returned
    /// something not to be trusted (zero bytes with descendants, a negative
    /// size, an error). An empty directory reads zero and is `nil` too: the
    /// walk answers that in microseconds.
    public static func read(_ path: String) -> Reading? {
        var buffer = [UInt8](repeating: 0, count: 0x110)
        let status = buffer.withUnsafeMutableBytes { fsctl(path, request, $0.baseAddress, 0) }
        guard status == 0 else { return nil }
        let reading = buffer.withUnsafeBytes { raw in
            Reading(
                bytes: Int64(bitPattern: raw.loadUnaligned(fromByteOffset: 0x40, as: UInt64.self)),
                descendants: Int64(bitPattern: raw.loadUnaligned(fromByteOffset: 0x38, as: UInt64.self)),
                counter: raw.loadUnaligned(fromByteOffset: 0x30, as: UInt64.self))
        }
        guard reading.bytes > 0, reading.descendants > 0 else { return nil }
        return reading
    }

    /// How a size was obtained, shown beside it.
    public enum Method: String, Codable, Sendable {
        /// One directory-statistics call.
        case dirStats
        /// The bounded `getattrlistbulk` walk, because the call was refused.
        case walk
        /// The walk stopped at its entry limit: "at least".
        case walkCapped
    }

    /// The size of `path`: the kernel call when it gives a trustworthy
    /// answer, else `fallback` (the bounded walk), whose result is reported
    /// with the method that produced it.
    /// `reader` is the kernel call; tests pass one that refuses, to drive the fallback.
    public static func size(
        of path: String, fallback: DirectorySizer = BulkAttributeSizer(), reader: (String) -> Reading? = read
    ) -> (bytes: Int64, counter: UInt64?, method: Method)? {
        if let reading = reader(path) {
            return (reading.bytes, reading.counter == 0 ? nil : reading.counter, .dirStats)
        }
        guard
            let usage = try? fallback.measure(
                path: path, role: .source, shallow: false, isCancelled: { false })
        else { return nil }
        return (usage.allocated, nil, usage.truncated ? .walkCapped : .walk)
    }
}

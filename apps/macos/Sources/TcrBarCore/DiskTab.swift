import Darwin
import Foundation

/// What the Disk tab draws, as values, from the scanner's rows: the order,
/// the totals per root and the texts. No view and no I/O but ``DiskVolume``,
/// so the rules are tested here and the view only lays them out.
public enum DiskTab {
    /// An opened row's line for one build or dependency folder: what it is,
    /// and its bytes when known.
    public static func buildLine(_ output: BuildOutput) -> (detail: String, bytes: Int64?) {
        if output.fromPackageCache == true {
            return ("clones of the package store, frees about nothing", nil)
        }
        if output.notSized == true { return ("dependencies, sized when you measure", nil) }
        return (output.kind.rawValue, output.allocated)
    }

    /// A row whose size leaves out a dependency folder not yet sized.
    public static func sizeIsAtLeast(_ item: DiskItem) -> Bool {
        item.method == .walkCapped || item.buildOutputs.contains { $0.notSized == true }
    }

    /// "48.6 GB", "812 MB", "4 KB": decimal units, as Finder counts, at most
    /// "999.9 GB" wide (the size column is sized from that string).
    public static func sizeText(_ bytes: Int64) -> String {
        let value = Double(max(bytes, 0))
        if value >= 1e12 { return String(format: "%.1f TB", value / 1e12) }
        if value >= 1e9 { return String(format: "%.1f GB", value / 1e9) }
        if value >= 1e6 { return String(format: "%.0f MB", value / 1e6) }
        if value >= 1e3 { return String(format: "%.0f KB", value / 1e3) }
        return "\(Int(value)) B"
    }

    /// The same at whole gigabytes from 100 GB ("891 GB"), for the narrow
    /// places: the root filter's cells and the free-space line.
    public static func shortSizeText(_ bytes: Int64) -> String {
        bytes >= 100_000_000_000 && bytes < 1_000_000_000_000
            ? String(format: "%.0f GB", Double(bytes) / 1e9) : sizeText(bytes)
    }

    /// "2m", "1h", "23d", "6w", "11mo", "2y": at most "11mo" wide.
    public static func ageText(since date: Date, now: Date) -> String {
        guard date > .distantPast else { return "" }
        let seconds = max(0, now.timeIntervalSince(date))
        let minutes = Int(seconds / 60)
        let hours = minutes / 60
        let days = hours / 24
        if minutes < 60 { return "\(max(minutes, 1))m" }
        if hours < 24 { return "\(hours)h" }
        if days < 30 { return "\(days)d" }
        if days < 90 { return "\(days / 7)w" }
        if days < 365 { return "\(days / 30)mo" }
        return "\(days / 365)y"
    }

    /// The footer's left side: how many roots, and "live" only while the
    /// live stream is actually held.
    public static func footerLeading(roots: Int, progress: DiskScanProgress) -> String {
        progress.live ? "watching \(roots) roots · live" : "\(roots) roots"
    }

    /// The footer's right side: only measured figures, never an estimate of
    /// time or CPU. Rows still to size while a pass runs, and once it is done
    /// how many it sized and how long it took; `nil` before anything is known.
    public static func footerTrailing(_ progress: DiskScanProgress, last: DiskActivity? = nil, kept: Int = 0)
        -> String?
    {
        // The last delete, by what the disk says it gave back.
        if let last {
            if let error = last.error { return "delete failed: \(error)" }
            if let freed = last.freedMeasured { return "freed \(sizeText(max(freed, 0))), measured" }
        }
        // Tombstones that could not go, until each is cleaned from its row.
        if kept > 0 { return kept == 1 ? "1 tombstone kept aside" : "\(kept) tombstones kept aside" }
        if let seconds = progress.passSeconds {
            return progress.sizedThisPass == 0
                ? "all sizes current"
                : String(format: "sized %d in %.1f s", progress.sizedThisPass, seconds)
        }
        return progress.stale > 0 ? "\(progress.stale) to size" : nil
    }

    /// The automatic-cleaning status line that takes the footer's left side
    /// (the auto-clean mockup's B, D and E): paused and since when, under the
    /// floor and how far, or on and what it freed this week, measured.
    public static func autoCleanLine(
        rules: DiskCleaningRules, weekFreed: Int64, volume: DiskVolume?, now: Date
    ) -> String {
        if rules.paused {
            guard let since = rules.pausedAt else { return "Auto-clean paused" }
            let format = DateFormatter()
            format.dateFormat = Calendar.current.isDate(since, inSameDayAs: now) ? "HH:mm" : "d MMM"
            return "Auto-clean paused · since \(format.string(from: since))"
        }
        let floor = Int64(rules.lowDiskFloorGB) * 1_000_000_000
        if rules.lowDiskFloor, let volume, volume.free < floor {
            return "Low disk · \(shortSizeText(floor - volume.free)) to go"
        }
        return weekFreed > 0 ? "Auto-clean on · \(shortSizeText(weekFreed)) freed this week" : "Auto-clean on"
    }

    /// What automatic cleaning freed in the seven days before `now`, measured.
    public static func weekFreed(_ entries: [DiskActivity], now: Date) -> Int64 {
        entries.filter { $0.automatic && now.timeIntervalSince($0.at) < 7 * 86_400 }
            .reduce(0) { $0 + max($1.freedMeasured ?? 0, 0) }
    }

    /// The rows that carry a size: a link row stands for a row listed elsewhere.
    public static func counted(_ items: [DiskItem]) -> [DiskItem] {
        items.filter { $0.ref.linkTarget == nil }
    }

    /// Bytes per root kind, over the rows that carry a size.
    public static func totals(_ items: [DiskItem]) -> [DiskRootKind: Int64] {
        var out: [DiskRootKind: Int64] = [:]
        for item in counted(items) { out[item.ref.kind, default: 0] += item.size ?? 0 }
        return out
    }
}

/// The list's order, which moves at most once per opening (Gil, 2026-12-15:
/// no layout shifts). Until every row has a size the list is by last touched,
/// so a row's place does not depend on a number still arriving; the first time
/// every row has one it is re-sorted by size, once. After that a new size
/// updates its row in place, a new row is added at the end and a gone row
/// leaves.
public struct DiskTabOrder: Equatable, Sendable {
    public private(set) var ids: [String] = []
    public private(set) var bySize = false

    public init() {}

    public mutating func update(_ items: [DiskItem], progress: DiskScanProgress) {
        let complete =
            items.allSatisfy { $0.size != nil || $0.ref.linkTarget != nil }
            || (progress.stale == 0 && !progress.sizing)
        let present = Set(items.map(\.id))
        if !bySize, complete, !items.isEmpty {
            ids = Self.sorted(items, bySize: true)
            bySize = true
            return
        }
        ids.removeAll { !present.contains($0) }
        let known = Set(ids)
        ids += Self.sorted(items.filter { !known.contains($0.id) }, bySize: bySize)
    }

    static func sorted(_ items: [DiskItem], bySize: Bool) -> [String] {
        items.sorted { a, b in
            if bySize, (a.size ?? -1) != (b.size ?? -1) { return (a.size ?? -1) > (b.size ?? -1) }
            if a.touched != b.touched { return a.touched > b.touched }
            return a.id < b.id
        }.map(\.id)
    }
}

/// The volume the home folder is on: free and total bytes, one `statfs`.
public struct DiskVolume: Equatable, Sendable {
    public var free: Int64
    public var total: Int64

    public init(free: Int64, total: Int64) {
        self.free = free
        self.total = total
    }

    public static func read(_ path: String) -> DiskVolume? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        return DiskVolume(
            free: Int64(fs.f_bavail) * Int64(fs.f_bsize), total: Int64(fs.f_blocks) * Int64(fs.f_bsize))
    }

    /// Free space as Finder counts it: what an important write can get,
    /// purgeable space included (`volumeAvailableCapacityForImportantUsage`).
    /// The low-disk floor is judged on this, so it does not trip while Finder
    /// shows plenty; a delete's own measured change is still `statfs` (``read(_:)``).
    public static func readAvailable(_ path: String) -> DiskVolume? {
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
        ]
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
            let free = values.volumeAvailableCapacityForImportantUsage, let total = values.volumeTotalCapacity
        else { return nil }
        return DiskVolume(free: free, total: Int64(total))
    }
}

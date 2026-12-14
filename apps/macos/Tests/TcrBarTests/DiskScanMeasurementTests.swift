import Darwin
import XCTest

@testable import TcrBarCore

/// Cost of the scanner, printed as `DISK-MEASURE` lines.
///
/// The temp-tree benchmark always runs. The real-roots pass runs only with
/// `TCR_DISK_REAL=1`: it reads this Mac's roots (never writes them), keeps its
/// cache at `TCR_DISK_CACHE` (default under `/tmp`) so repeated runs resume,
/// and spends at most `TCR_DISK_BUDGET` seconds (default 300) per run. The
/// idle check runs only with `TCR_DISK_IDLE=1`.
final class DiskScanMeasurementTests: XCTestCase {
    func testBenchmarkATempTree() throws {
        let base =
            try XCTUnwrap(DiskSizerTests.realpath(FileManager.default.temporaryDirectory.path))
            + "/disk-bench-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let rows = 30
        for index in 0..<rows {
            let target = base + "/caches/c\(index)/debug/deps"
            try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
            for file in 0..<400 {
                FileManager.default.createFile(
                    atPath: target + "/f\(file)", contents: Data(repeating: 1, count: 4096))
            }
        }
        let roots = DiskRoots(roots: [DiskRoot(kind: .caches, path: base + "/caches")])
        let cache = DiskScanCache(url: URL(fileURLWithPath: base + "/disk-sizes.json"))
        let scanner = DiskScanner(roots: roots, cache: cache, floor: 1 << 20) { _, _ in }
        let first = Self.cost { scanner.tick(budget: 120) }
        let again = Self.cost {
            DiskScanner(roots: roots, cache: cache, floor: 1 << 20) { _, _ in }.tick(budget: 120)
        }
        let open = Self.cost { _ = DiskScanner(roots: roots, cache: cache) { _, _ in }.items() }
        print(
            "DISK-MEASURE bench rows=\(rows) files=\(rows * 400) first_wall=\(first.wall)s first_cpu=\(first.cpu)s"
                + " unchanged_wall=\(again.wall)s unchanged_cpu=\(again.cpu)s open_wall=\(open.wall)s"
                + " cache_bytes=\(Self.fileSize(cache.url.path))")
        // Each 1.6 MB entry is over the 1 MiB floor, so each is lifted out of "other" as its own row.
        XCTAssertEqual(
            scanner.items().filter { $0.size != nil && $0.ref.name != DiskRoots.restName }.count, rows)
    }

    func testMeasureTheRealRoots() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(
            environment["TCR_DISK_REAL"] == "1", "set TCR_DISK_REAL=1 to measure this Mac's roots")
        let budget = TimeInterval(environment["TCR_DISK_BUDGET"] ?? "") ?? 300
        let cache = DiskScanCache(
            url: URL(fileURLWithPath: environment["TCR_DISK_CACHE"] ?? "/tmp/disk-real-sizes.json"))
        let roots = DiskRoots.standard(home: NSHomeDirectory(), environment: environment)
        let rssBefore = Self.maxRSS()
        let scanner = DiskScanner(roots: roots, cache: cache) { _, _ in }
        var progress = DiskScanProgress()
        let pass = Self.cost { progress = scanner.tick(budget: budget) }
        let open = Self.cost { _ = DiskScanner(roots: roots, cache: cache) { _, _ in }.items() }
        let items = scanner.items()
        let methods = Dictionary(grouping: items.compactMap(\.method), by: { $0 }).mapValues(\.count)
        let kinds = Dictionary(grouping: items, by: { $0.ref.kind.rawValue }).mapValues(\.count)
        print(
            "DISK-MEASURE real rows_by_kind=\(kinds) other_rows=\(items.filter { roots.isRest($0.ref) }.count)"
        )
        print(
            "DISK-MEASURE real rows=\(items.count) sized=\(items.filter { $0.size != nil }.count)"
                + " stale=\(progress.stale) methods=\(methods) wall=\(pass.wall)s cpu=\(pass.cpu)s"
                + " user=\(pass.user)s sys=\(pass.sys)s maxrss_before=\(rssBefore >> 20)MiB"
                + " maxrss_after=\(Self.maxRSS() >> 20)MiB cache_bytes=\(Self.fileSize(cache.url.path))"
                + " open_from_cache=\(open.wall)s error=\(progress.lastError ?? "none")")
        let gb = { (bytes: Int64) in String(format: "%.1f", Double(bytes) / 1e9) }
        let total = items.compactMap(\.size).reduce(0, +)
        print("DISK-MEASURE real total=\(gb(total))GB")
        for item in items.sorted(by: { ($0.size ?? 0) > ($1.size ?? 0) }).prefix(12) {
            print(
                "DISK-MEASURE row kind=\(item.ref.kind.rawValue) members=\(item.ref.memberCount)"
                    + " size=\(gb(item.size ?? 0))GB build=\(gb(item.buildOutputs.reduce(0) { $0 + $1.allocated }))GB"
                    + " source_est=\(gb(item.sourceEstimate ?? 0))GB"
                    + " name=\(item.ref.kind == .caches ? item.ref.name : "<redacted>")")
        }
    }

    /// CPU this process spends idle before the tab ever opens (the baseline),
    /// then after one open and close, each over `TCR_DISK_IDLE_SECONDS`.
    func testIdleCostWithTheTabClosed() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["TCR_DISK_IDLE"] == "1", "set TCR_DISK_IDLE=1 to measure idle cost")
        let seconds = UInt32(environment["TCR_DISK_IDLE_SECONDS"] ?? "") ?? 240
        let cache = DiskScanCache(
            url: URL(fileURLWithPath: environment["TCR_DISK_CACHE"] ?? "/tmp/disk-real-sizes.json"))
        let roots = DiskRoots.standard(home: NSHomeDirectory(), environment: environment)
        let threadsBefore = Self.threadCount()
        let baseline = Self.cost { sleep(seconds) }
        let scanner = DiskScanner(roots: roots, cache: cache, openBudget: 5) { _, _ in }
        scanner.open()
        sleep(8)
        scanner.close()
        _ = scanner.items()  // waits for the close on the scanner's queue
        let threadsAfter = Self.threadCount()
        let closed = Self.cost { sleep(seconds) }
        print(
            "DISK-MEASURE idle seconds=\(seconds) baseline_cpu=\(baseline.cpu)s closed_cpu=\(closed.cpu)s"
                + " threads_before=\(threadsBefore) threads_after_close=\(threadsAfter)")
        XCTAssertLessThan(closed.cpu, baseline.cpu + 0.05, "the closed tab cost CPU")
    }

    struct Cost {
        var wall: Double
        var cpu: Double
        var user: Double
        var sys: Double
    }

    static func cost(_ body: () -> Void) -> Cost {
        let before = usage()
        let start = Date()
        body()
        let after = usage()
        let round = { (value: Double) in (value * 100).rounded() / 100 }
        return Cost(
            wall: round(Date().timeIntervalSince(start)), cpu: round(after.0 + after.1 - before.0 - before.1),
            user: round(after.0 - before.0), sys: round(after.1 - before.1))
    }

    static func usage() -> (Double, Double) {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let seconds = { (t: timeval) in Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return (seconds(usage.ru_utime), seconds(usage.ru_stime))
    }

    static func maxRSS() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return usage.ru_maxrss
    }

    static func fileSize(_ path: String) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? -1
    }

    static func threadCount() -> Int {
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS else { return -1 }
        return Int(count)
    }
}

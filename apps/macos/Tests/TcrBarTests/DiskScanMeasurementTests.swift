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
        let passStart = Date().addingTimeInterval(-1)
        let pass = Self.cost { progress = scanner.tick(budget: budget) }
        // What this pass re-sized, so an unchanged pass can be told from a busy Mac.
        for item in scanner.items() where (item.scannedAt ?? .distantPast) >= passStart {
            print(
                "DISK-MEASURE resized kind=\(item.ref.kind.rawValue) other=\(roots.isRest(item.ref))"
                    + " method=\(item.method?.rawValue ?? "none")"
                    + " name=\(item.ref.kind == .caches ? item.ref.name : "<redacted>")")
        }
        let open = Self.cost { _ = DiskScanner(roots: roots, cache: cache) { _, _ in }.items() }
        // Straight after: what a pass costs when next to nothing moved, and the
        // signal check alone (a pass with no time to size anything).
        let againStart = Date().addingTimeInterval(-1)
        let again = Self.cost { _ = DiskScanner(roots: roots, cache: cache) { _, _ in }.tick(budget: budget) }
        let againSized = DiskScanner(roots: roots, cache: cache) { _, _ in }.items()
            .filter { ($0.scannedAt ?? .distantPast) >= againStart }.count
        let signals = Self.cost { _ = DiskScanner(roots: roots, cache: cache) { _, _ in }.tick(budget: 0) }
        let listing = Self.cost { _ = roots.list() }
        let decode = Self.cost { _ = cache.load() }
        print("DISK-MEASURE real listing_cpu=\(listing.cpu)s decode_cpu=\(decode.cpu)s")
        print(
            "DISK-MEASURE real again_wall=\(again.wall)s again_cpu=\(again.cpu)s again_resized=\(againSized)"
                + " signals_only_wall=\(signals.wall)s signals_only_cpu=\(signals.cpu)s")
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

    /// The first population with the tab closed, the way the app runs it:
    /// slices of `DiskFirstFill.slice` (20 s) of unsized-only sizing, no
    /// event stream, until every row has a size. Runs only with
    /// `TCR_DISK_FIRSTFILL=1`; resumable through `TCR_DISK_CACHE`, spending
    /// at most `TCR_DISK_BUDGET` seconds (default 480) per run.
    func testFirstPopulationOfTheRealRoots() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["TCR_DISK_FIRSTFILL"] == "1", "set TCR_DISK_FIRSTFILL=1")
        let budget = TimeInterval(environment["TCR_DISK_BUDGET"] ?? "") ?? 480
        let cache = DiskScanCache(
            url: URL(fileURLWithPath: environment["TCR_DISK_CACHE"] ?? "/tmp/disk-firstfill-sizes.json"))
        let roots = DiskRoots.standard(home: NSHomeDirectory(), environment: environment)
        let start = Date()
        var slices = 0
        var done = false
        let run = Self.cost {
            while !done, Date().timeIntervalSince(start) < budget {
                let scanner = DiskScanner(roots: roots, cache: cache) { _, _ in }
                scanner.tick(budget: 20, unsizedOnly: true)
                slices += 1
                done = DiskScanner.populated(scanner.items())
            }
        }
        let items = DiskScanner(roots: roots, cache: cache) { _, _ in }.items()
        print(
            "DISK-MEASURE firstfill slices=\(slices) wall=\(run.wall)s cpu=\(run.cpu)s user=\(run.user)s"
                + " sys=\(run.sys)s rows=\(items.count) sized=\(items.filter { $0.size != nil }.count)"
                + " populated=\(done)")
    }

    /// The tab held open on the real roots after the first population: the
    /// event stream, the 2 s drains and whatever the rows' settle lets
    /// through, as this process's CPU over `TCR_DISK_OPEN_SECONDS` (300).
    /// Runs only with `TCR_DISK_OPEN=1`, on a cache the first population
    /// filled.
    func testTheTabHeldOpenOnTheRealRoots() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["TCR_DISK_OPEN"] == "1", "set TCR_DISK_OPEN=1")
        let seconds = UInt32(environment["TCR_DISK_OPEN_SECONDS"] ?? "") ?? 300
        let cache = DiskScanCache(
            url: URL(fileURLWithPath: environment["TCR_DISK_CACHE"] ?? "/tmp/disk-firstfill-sizes.json"))
        let roots = DiskRoots.standard(home: NSHomeDirectory(), environment: environment)
        let scanner = DiskScanner(roots: roots, cache: cache) { _, _ in }
        let before = DiskLiveStream.active
        scanner.open()
        // The opening's own pass: whatever went stale since the population.
        let opening = Self.cost { sleep(20) }
        let held = Self.cost { sleep(seconds) }
        let streams = DiskLiveStream.active - before
        scanner.close()
        scanner.waitUntilStopped()
        _ = scanner.items()
        print(
            "DISK-MEASURE open first20s_cpu=\(opening.cpu)s held_seconds=\(seconds) held_cpu=\(held.cpu)s"
                + " core_share=\(String(format: "%.3f", held.cpu / Double(seconds) * 100))%"
                + " events=\(scanner.eventsNoted) streams_while_open=\(streams)"
                + " streams_after_close=\(DiskLiveStream.active - before)")
        XCTAssertLessThan(held.cpu / Double(seconds), 0.01, "the open tab took over 1% of a core")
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
        // The kernel call in flight at the close runs to its end; reported on
        // its own, then the closed tab is measured from there.
        let tail = Self.cost {
            scanner.waitUntilStopped()
            _ = scanner.items()  // waits for the close on the scanner's queue
        }
        let threadsAfter = Self.threadCount()
        let closed = Self.cost { sleep(seconds) }
        print(
            "DISK-MEASURE idle seconds=\(seconds) baseline_cpu=\(baseline.cpu)s close_tail_wall=\(tail.wall)s"
                + " close_tail_cpu=\(tail.cpu)s closed_cpu=\(closed.cpu)s"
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

import Darwin
import XCTest

@testable import TcrBarCore

/// Cost of the scanner, printed as `DISK-MEASURE` lines.
///
/// The temp-tree benchmark always runs. The real-roots measurement runs only
/// with `TCR_DISK_REAL=1`: it reads this Mac's roots (never writes them) and
/// keeps its cache at `TCR_DISK_CACHE` (default under `/tmp`), so repeated runs
/// resume the first population where the last one stopped, one budgeted
/// slice (`TCR_DISK_BUDGET` seconds, default 300) per run.
final class DiskScanMeasurementTests: XCTestCase {
    func testBenchmarkATempTreeAndOneChangedPart() throws {
        let base =
            try XCTUnwrap(DiskSizerTests.realpath(FileManager.default.temporaryDirectory.path))
            + "/disk-bench-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let worktrees = 30
        let filesPerTarget = 400
        for index in 0..<worktrees {
            let target = base + "/worktrees/wt\(index)/target"
            try FileManager.default.createDirectory(
                atPath: target + "/debug/deps", withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: target + "/CACHEDIR.TAG", contents: Data("x".utf8))
            for file in 0..<filesPerTarget {
                FileManager.default.createFile(
                    atPath: target + "/debug/deps/f\(file)", contents: Data(repeating: 1, count: 4096))
            }
        }
        let roots = DiskRoots(roots: [DiskRoot(kind: .worktrees, path: base + "/worktrees")])
        let cache = DiskScanCache(url: URL(fileURLWithPath: base + "/disk.json"))
        let scanner = DiskScanner(roots: roots, cache: cache) { _, _ in }
        let first = Self.cost { scanner.tick(budget: 120) }
        let part = base + "/worktrees/wt0/target"
        let one = Self.cost {
            _ = try? BulkAttributeSizer().measure(path: part, role: .build(.cargo), shallow: false) { false }
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: cache.url.path)[.size] as? NSNumber)?
            .intValue
        print(
            "DISK-MEASURE bench rows=\(worktrees) files=\(worktrees * filesPerTarget)"
                + " first_wall=\(first.wall)s first_cpu=\(first.cpu)s one_part_wall=\(one.wall)s"
                + " one_part_cpu=\(one.cpu)s cache_bytes=\(size ?? -1)")
        XCTAssertEqual(scanner.items().filter { $0.usage != nil }.count, worktrees)
        XCTAssertLessThan(first.wall, 60, "the temp-tree first population took \(first.wall) s")
    }

    func testMeasureTheRealRoots() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(
            environment["TCR_DISK_REAL"] == "1", "set TCR_DISK_REAL=1 to measure this Mac's roots")
        let budget = TimeInterval(environment["TCR_DISK_BUDGET"] ?? "") ?? 300
        let cachePath = environment["TCR_DISK_CACHE"] ?? "/tmp/disk-real-roots-cache.json"
        let roots = DiskRoots.standard(home: NSHomeDirectory(), environment: environment)
        let cache = DiskScanCache(url: URL(fileURLWithPath: cachePath))
        let rssBefore = Self.maxRSS()
        var last = DiskScanProgress()
        let scanner = DiskScanner(roots: roots, cache: cache) { _, progress in last = progress }
        let pass = Self.cost { scanner.tick(budget: budget) }
        let items = scanner.items()
        let size = (try? FileManager.default.attributesOfItem(atPath: cachePath)[.size] as? NSNumber)?
            .intValue
        let measured = items.filter { $0.usage != nil }.count
        print(
            "DISK-MEASURE real rows=\(items.count) measured_rows=\(measured) pending_parts=\(last.pendingParts)"
                + " wall=\(pass.wall)s cpu=\(pass.cpu)s user=\(pass.user)s sys=\(pass.sys)s"
                + " maxrss_before=\(rssBefore / 1_048_576)MiB maxrss_after=\(Self.maxRSS() / 1_048_576)MiB"
                + " cache_bytes=\(size ?? -1) error=\(last.lastError ?? "none")")
        let gb = { (bytes: Int64) in String(format: "%.1f", Double(bytes) / 1e9) }
        for item in items.sorted(by: { $0.displaySize > $1.displaySize }).prefix(15) {
            let usage = item.usage
            print(
                "DISK-MEASURE row kind=\(item.ref.kind.rawValue) members=\(item.ref.members.count)"
                    + " size=\(gb(item.displaySize))GB walked=\(gb(usage?.allocated ?? 0))GB"
                    + " freed=\(gb(usage?.freed ?? 0))GB source_est=\(gb(item.sourceEstimate ?? 0))GB"
                    + " pending=\(item.pendingParts) name=\(item.ref.kind == .caches ? item.ref.name : "<redacted>")"
            )
        }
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
}

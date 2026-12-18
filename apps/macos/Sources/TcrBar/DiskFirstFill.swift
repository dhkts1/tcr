import Foundation
import TcrBarCore

/// Sizes the Disk tab's rows that have never had a size, with the tab closed.
///
/// The tab sizes rows only while it is looked at, and a panel is open for
/// seconds at a time: on a Mac with 410 rows, 5 had a size after ten
/// minutes of use (2026-12-15). So while some row has no size yet, a
/// background activity sizes a bounded slice (``slice`` seconds of work,
/// two rows at a time, background QoS, no event stream) about once a
/// minute, and only rows with no size yet; a stale size waits for an
/// opening. It skips while the tab is open (its own scanner is working) and
/// when the Disk tab is hidden in Settings.
///
/// Once every row has a size it drops to one check an hour (the cost of the
/// hourly auto-clean's own signal check: one listing of each root and a few
/// `lstat`s per row) and goes back to the minute while new rows wait. It
/// used to stop for good after the first population, and on a Mac where
/// agents add worktrees all day the new ones then waited for the tab: 216
/// worktrees with no size after three days (2026-12-18).
@MainActor
final class DiskFirstFill {
    static let slice: TimeInterval = 20
    static let fillInterval: TimeInterval = 60
    static let checkInterval: TimeInterval = 3_600
    /// Two hours of minute slices in a row at most: a population that has
    /// not ended by then waits for the hourly check, and the tab's openings.
    static let maxSlices = 120

    private let settings: DiskSettings
    private let tabs: PanelTabsPreference
    private var scheduler: NSBackgroundActivityScheduler?
    private var interval: TimeInterval = 0
    private var slices = 0
    private var running = false

    init(settings: DiskSettings, tabs: PanelTabsPreference) {
        self.settings = settings
        self.tabs = tabs
    }

    func start() {
        schedule(every: Self.fillInterval)
    }

    func stop() {
        scheduler?.invalidate()
        scheduler = nil
    }

    /// An invalidated activity is not scheduled again, so a new cadence is a new one.
    private func schedule(every seconds: TimeInterval) {
        guard scheduler == nil || interval != seconds else { return }
        scheduler?.invalidate()
        let next = NSBackgroundActivityScheduler(identifier: "com.tcr.TcrBar.disk-first-fill")
        next.repeats = true
        next.interval = seconds
        next.tolerance = seconds / 4
        next.qualityOfService = .background
        next.schedule { [weak self] completion in
            Task { @MainActor in
                await self?.runSlice()
                completion(.finished)
            }
        }
        scheduler = next
        interval = seconds
    }

    private func runSlice() async {
        guard !running, tabs.showsDisk, !DiskController.isOpen else { return }
        running = true
        let roots = DiskRoots(roots: settings.roots)
        let rules = settings.rules
        let home = NSHomeDirectory()
        let slice = Self.slice
        let populated = await Task.detached(priority: .background) {
            let scanner = DiskScanner(
                roots: roots, cache: .standard(home: home), floor: Int64(rules.rowFloorGB * 1e9),
                maxAge: Double(rules.maxAgeDays) * 86_400
            ) { _, _ in }
            scanner.tick(budget: slice, unsizedOnly: true)
            return scanner.isPopulated()
        }.value
        running = false
        guard scheduler != nil else { return }
        slices = populated ? 0 : slices + 1
        schedule(every: populated || slices >= Self.maxSlices ? Self.checkInterval : Self.fillInterval)
        if slices >= Self.maxSlices { slices = 0 }
    }
}

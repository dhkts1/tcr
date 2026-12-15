import Foundation
import TcrBarCore

/// The Disk tab's first population, with the tab closed.
///
/// The tab sizes rows only while it is looked at, and a panel is open for
/// seconds at a time: on a Mac with 410 rows, 5 had a size after ten
/// minutes of use (2026-12-15). So until every row has had a size once, a
/// background activity sizes a bounded slice (``slice`` seconds of work,
/// two rows at a time, background QoS, no event stream) about once a
/// minute, and only rows with no size yet. Once the population is done it
/// stops for good, and the closed-tab rule is again "nothing runs". It
/// skips while the tab is open (its own scanner is working) and when the
/// Disk tab is hidden in Settings.
@MainActor
final class DiskFirstFill {
    static let slice: TimeInterval = 20
    static let doneKey = "diskFirstFillDone"
    static let slicesKey = "diskFirstFillSlices"
    /// Two hours of minute slices at most: a population that has not ended
    /// by then stops, and the tab's own opening sizes what is left.
    static let maxSlices = 120

    private let settings: DiskSettings
    private let tabs: PanelTabsPreference
    private let defaults: UserDefaults
    private let scheduler = NSBackgroundActivityScheduler(identifier: "com.tcr.TcrBar.disk-first-fill")
    private var running = false

    init(settings: DiskSettings, tabs: PanelTabsPreference, defaults: UserDefaults = .standard) {
        self.settings = settings
        self.tabs = tabs
        self.defaults = defaults
    }

    func start() {
        guard !defaults.bool(forKey: Self.doneKey) else { return }
        scheduler.repeats = true
        scheduler.interval = 60
        scheduler.tolerance = 15
        scheduler.qualityOfService = .background
        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                await self?.runSlice()
                completion(.finished)
            }
        }
    }

    func stop() {
        scheduler.invalidate()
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
        let slices = defaults.integer(forKey: Self.slicesKey) + 1
        defaults.set(slices, forKey: Self.slicesKey)
        if populated || slices >= Self.maxSlices {
            defaults.set(true, forKey: Self.doneKey)
            scheduler.invalidate()
        }
    }
}

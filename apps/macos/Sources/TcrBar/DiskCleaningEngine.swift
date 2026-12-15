import Foundation
import TcrBarCore

/// Automatic cleaning's one schedule: an `NSBackgroundActivityScheduler`
/// activity, hourly with half an hour of tolerance at background QoS, so the
/// system picks a quiet moment. Nothing else of the Disk tab runs while the
/// panel is closed. Each run reads Settings › Disk at that moment, so a rule
/// changed there applies from the next run, with no restart; a paused engine
/// does nothing. A run skips while the Disk tab is open, since the tab's own
/// scanner is working the same rows then.
@MainActor
final class DiskCleaningEngine: ObservableObject {
    @Published private(set) var lastRun: Date?
    @Published private(set) var lastResult: DiskCleaningRun.Result?
    @Published private(set) var running = false

    let settings: DiskSettings
    private let scheduler = NSBackgroundActivityScheduler(identifier: "com.tcr.TcrBar.disk-autoclean")

    init(settings: DiskSettings) {
        self.settings = settings
    }

    func start() {
        scheduler.repeats = true
        scheduler.interval = 3_600
        scheduler.tolerance = 1_800
        scheduler.qualityOfService = .background
        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                await self?.runNow()
                completion(.finished)
            }
        }
    }

    func stop() {
        scheduler.invalidate()
    }

    /// One run now: "Check now" in Settings, and the scheduled activity.
    func runNow() async {
        guard !running, !settings.rules.paused, !DiskController.isOpen else { return }
        running = true
        let rules = settings.rules
        let roots = DiskRoots(roots: settings.roots)
        let home = NSHomeDirectory()
        // Read again before every step, off the main thread: a pause or a
        // folder removed in Settings during the run is honoured at once.
        let suite = settings.suiteName
        let isPaused: @Sendable () -> Bool = { DiskSettings.pausedNow(suiteName: suite) }
        let watched: @Sendable () -> [String]? = { DiskSettings.storedRootPaths(suiteName: suite) }
        let result = await Task.detached(priority: .background) {
            let scanner = DiskScanner(
                roots: roots, cache: .standard(home: home), floor: Int64(rules.rowFloorGB * 1e9),
                maxAge: Double(rules.maxAgeDays) * 86_400
            ) { _, _ in }
            return DiskCleaningRun.run(
                scanner: scanner, roots: roots, rules: rules,
                actions: DiskActions(
                    home: home,
                    checkoutRoots: roots.roots.filter { $0.kind == .worktrees || $0.kind == .checkouts }.map(
                        \.path)),
                volume: { DiskVolume.readAvailable(home) }, now: Date(), isPaused: isPaused,
                watchedRoots: watched)
        }.value
        lastResult = result
        lastRun = Date()
        running = false
    }

    func setPaused(_ paused: Bool) {
        settings.setPaused(paused)
    }
}

import SwiftUI
import TcrBarCore

/// The Disk tab's scenes, `docs/design/disk-tab-mockup.html` 1 to 3, plus the
/// leftovers filter, drawn inside the real panel shell from pinned rows: no
/// scanner, no stream, nothing read from this Mac. Every name and path is a
/// fixture (`/Users/alice`).
extension RenderStates {
    struct DiskScene {
        let name: String
        let items: [DiskItem]
        let progress: DiskScanProgress
        var expanded: String?
        var filter: DiskRootKind?
        var freed: [String: Int64] = [:]
        var checks: [String: DiskRemoveCheck] = [:]
        var sheet: DiskSheet?
        /// Automatic cleaning's rules: set, the footer draws its status line.
        var rules: DiskCleaningRules?
        var activity: [DiskActivity] = []
        var weekFreed: Int64 = 0
        var showActivity = false
        var free: Int64 = 186_000_000_000
    }

    static let diskHome = "/Users/alice"
    private static let gb: Int64 = 1_000_000_000

    static var diskScenes: [DiskScene] {
        let done = DiskScanProgress.pinned(stale: 0, live: true, sized: 6, seconds: 4.1)
        var scanning = DiskScanProgress.pinned(stale: 214, live: true, sized: 204, seconds: nil)
        let rows = diskFixture()
        let partial = rows.enumerated().map { index, item -> DiskItem in
            var item = item
            if index % 3 == 1 { item.size = nil }
            return item
        }
        scanning.unsized = DiskTab.counted(partial).filter { $0.size == nil }.count
        return [
            DiskScene(name: "70-disk-default", items: rows, progress: done, checks: diskChecks),
            DiskScene(name: "71-disk-first-scan", items: partial, progress: scanning),
            DiskScene(
                name: "72-disk-row-open", items: rows, progress: done,
                expanded: diskHome + "/worktrees/tcr-panel-speed",
                freed: [diskHome + "/worktrees/tcr-panel-speed": 41 * gb], checks: diskChecks),
            DiskScene(name: "73-disk-leftovers", items: rows, progress: done, filter: .caches),
            DiskScene(
                name: "74-disk-remove-confirm", items: rows, progress: done,
                freed: [diskHome + "/worktrees/tcr-panel-speed": 41 * gb], checks: diskChecks,
                sheet: .remove(rows[1], diskChecks[rows[1].id]!)),
            DiskScene(
                name: "75-disk-remove-refused", items: rows, progress: done, checks: diskChecks,
                sheet: .refused(rows[2], diskChecks[rows[2].id]!)),
            DiskScene(
                name: "76-disk-autoclean-on", items: rows, progress: done, checks: diskChecks,
                rules: DiskCleaningRules(), weekFreed: 81_200_000_000),
            DiskScene(
                name: "77-disk-autoclean-activity", items: rows, progress: done, checks: diskChecks,
                rules: DiskCleaningRules(), activity: diskActivity, weekFreed: 81_200_000_000,
                showActivity: true),
            DiskScene(
                name: "78-disk-autoclean-paused", items: rows, progress: done, checks: diskChecks,
                rules: pausedRules, weekFreed: 81_200_000_000),
            DiskScene(
                name: "79-disk-low-disk", items: rows, progress: done, checks: diskChecks,
                rules: DiskCleaningRules(), weekFreed: 21_400_000_000, free: 43_000_000_000),
            DiskScene(
                name: "80-disk-cache-clean-confirm", items: rows, progress: done, filter: .caches,
                sheet: .cacheClean(rows[7], .goBuild, refusals: [])),
        ]
    }

    @MainActor
    static func renderDisk(_ scene: DiskScene, appearance: Appearance, into directory: URL) -> Bool {
        withDrawingAppearance(appearance.nsAppearance) {
            rasterise(
                diskPanel(scene, appearance: appearance),
                named: "\(scene.name)-\(appearance.rawValue).png", into: directory)
        }
    }

    @MainActor
    private static func diskPanel(_ scene: DiskScene, appearance: Appearance) -> some View {
        UserDefaults.standard.removeObject(forKey: PanelDensityPreference.key)
        let controller = DiskController.pinned(
            scene.items, progress: scene.progress, volume: DiskVolume(free: scene.free, total: 994 * gb),
            roots: diskRoots, freed: scene.freed, settings: scene.rules.map(diskSettings))
        controller.pin(checks: scene.checks, sheet: scene.sheet)
        controller.pin(activity: scene.activity, weekFreed: scene.weekFreed, open: scene.showActivity)
        return PanelV4(
            freshness: "updated 3s ago",
            tabs: [.accounts, .sessions, .tools, .disk],
            selected: .disk,
            badges: [.sessions: 12, .tools: 3],
            onSelect: { _ in },
            onSettings: {},
            accountCount: 13,
            summary: { _ in EmptyView() },
            content: { tab in
                if tab == .disk {
                    DiskTabV4(
                        controller: controller, snapshotMode: true, expanded: scene.expanded,
                        filter: scene.filter, home: diskHome)
                }
            },
            footer: { tab in
                if tab == .disk {
                    PanelFooter(
                        leading: DiskTab.footerLeading(
                            roots: diskRoots.roots.count, progress: scene.progress),
                        trailing: DiskTab.footerTrailing(scene.progress)
                    ) {
                        if let settings = controller.settings {
                            DiskAutoCleanLine(
                                controller: controller, settings: settings, now: DiskTabV4.snapshotNow)
                        }
                    }
                }
            }
        )
        .environment(\.colorScheme, appearance == .dark ? .dark : .light)
        .fixedSize()
    }

    private static var diskRoots: DiskRoots {
        DiskRoots.pinned([
            DiskRoot(kind: .worktrees, path: diskHome + "/worktrees"),
            DiskRoot(kind: .checkouts, path: diskHome + "/personal"),
            DiskRoot(kind: .caches, path: diskHome + "/Library/Caches"),
            DiskRoot(kind: .caches, path: "/private/var/folders/xx/T", patterns: DiskLeftoverPattern.temp),
            DiskRoot(kind: .targets, path: diskHome + "/.cache/cargo-target", isItself: true),
        ])
    }

    /// The mockup's rows, plus quieter worktrees so the list runs past its eight.
    private static func diskFixture() -> [DiskItem] {
        let now = DiskTabV4.snapshotNow
        func row(
            _ root: String, _ name: String, _ kind: DiskRootKind, _ size: Double, ago: TimeInterval,
            builds: [(String, BuildOutputKind, Double)] = [], source: Double? = nil, members: Int = 0,
            path: String? = nil
        ) -> DiskItem {
            let at = path ?? diskHome + "/" + root + "/" + name
            let memberPaths = (0..<members).map { at + "-\($0)" }
            var item = DiskItem(
                ref: .init(path: at, kind: kind, name: name, members: memberPaths),
                touched: now.addingTimeInterval(-ago))
            item.size = Int64(size * Double(gb))
            item.method = .dirStats
            item.stale = false
            item.scannedAt = now.addingTimeInterval(-180)
            item.sourceEstimate = source.map { Int64($0 * Double(gb)) }
            item.buildOutputs = builds.map {
                BuildOutput(relativePath: $0.0, kind: $0.1, allocated: Int64($0.2 * Double(gb)), freed: 0)
            }
            return item
        }
        let day: TimeInterval = 86_400
        var rows = [
            row(
                "worktrees", "api-retry-budget", .worktrees, 48.6, ago: 23 * day,
                builds: [("target", .cargo, 46.1)], source: 0.2),
            row(
                "worktrees", "tcr-panel-speed", .worktrees, 41.2, ago: 9 * day,
                builds: [("target", .cargo, 37.5), ("apps/macos/.build", .swiftpm, 2.7)], source: 0.164),
            row(
                "worktrees", "web-dark-mode", .worktrees, 37.9, ago: 120,
                builds: [("target", .cargo, 35.1)], source: 0.3),
            row(
                "", "cargo-target", .targets, 31.4, ago: 3_600,
                path: diskHome + "/.cache/cargo-target"),
            row(
                "worktrees", "parser-fuzz-fixes", .worktrees, 22.7, ago: 42 * day,
                builds: [("target", .cargo, 21.9)], source: 0.1),
            row(
                "personal", "notes-app", .checkouts, 18.3, ago: 3 * day,
                builds: [("target", .cargo, 16.9)], source: 0.4),
            row(
                "worktrees", "docs-site-rebuild", .worktrees, 12.9, ago: 330 * day,
                builds: [("node_modules", .node, 0)], source: 0.6),
            row("Library/Caches", "go-build", .caches, 7.8, ago: day),
            row("Library/Caches", "Homebrew", .caches, 6.1, ago: 2 * day),
            row(
                "", "Playwright artifacts", .caches, 1.2, ago: 5 * day, members: 187,
                path: "/private/var/folders/xx/T/playwright-artifacts-aB1cD2"),
            row("", "other", .caches, 3.4, ago: day, path: diskHome + "/Library/Caches"),
        ]
        rows[6].buildOutputs[0].fromPackageCache = true
        for index in 0..<30 {
            rows.append(
                row(
                    "worktrees", "feature-\(index + 1)", .worktrees, 9.0 - Double(index) * 0.25,
                    ago: Double(index + 1) * 5 * day, source: 0.1))
        }
        return rows
    }
}

extension DiskScanProgress {
    /// A fixed progress for the render harness.
    static func pinned(stale: Int, live: Bool, sized: Int, seconds: TimeInterval?) -> DiskScanProgress {
        var progress = DiskScanProgress()
        progress.stale = stale
        progress.live = live
        progress.sizedThisPass = sized
        progress.passSeconds = seconds
        return progress
    }
}

extension RenderStates {
    /// What Remove found for the mockup's worktrees: three merged and clean, one
    /// in use, dirty and unmerged, one unmerged but clean.
    static var diskChecks: [String: DiskRemoveCheck] {
        func check(_ name: String, merged: String?, dirty: [String] = [], owner: DiskOwner? = nil)
            -> DiskRemoveCheck
        {
            let path = diskHome + "/worktrees/" + name
            var check = DiskRemoveCheck(path: path)
            check.quietFor = 9 * 86_400
            check.mainRepository = diskHome + "/personal/tcr"
            check.branch = name
            check.head = "9f2c1e4a7b"
            check.merged = merged
            check.dirty = dirty
            check.owners = owner.map { [$0] } ?? []
            if merged == nil { check.refusals.append(.notMerged) }
            if !dirty.isEmpty { check.refusals.append(.dirty(dirty)) }
            if let owner { check.refusals.append(.inUse([owner])) }
            return check
        }
        let checks = [
            check("api-retry-budget", merged: "by pull request (head 4b1d07c2e)"),
            check("tcr-panel-speed", merged: "by pull request (head 9f2c1e4a7)"),
            check(
                "web-dark-mode", merged: nil, dirty: (1...14).map { "src/file\($0).rs" },
                owner: DiskOwner(
                    pid: 51_203, name: "claude", hold: .cwd, path: diskHome + "/worktrees/web-dark-mode")),
            check("parser-fuzz-fixes", merged: "into origin/main"),
            check("docs-site-rebuild", merged: nil),
        ]
        return Dictionary(uniqueKeysWithValues: checks.map { ($0.path, $0) })
    }
}

extension RenderStates {
    /// Settings › Disk for the harness: its own scratch suite, cleared, so a
    /// render draws the defaults and never the operator's rules.
    @MainActor
    static var diskCleaningForSettings: DiskCleaningEngine {
        let suite = "tcr.render-disk-settings"
        UserDefaults().removePersistentDomain(forName: suite)
        let settings = DiskSettings(
            suiteName: suite, standardRoots: diskRoots.roots)
        return DiskCleaningEngine(settings: settings)
    }
}

extension RenderStates {
    /// Paused this morning, at 09:12 on the fixture clock's day.
    fileprivate static var pausedRules: DiskCleaningRules {
        var rules = DiskCleaningRules()
        rules.paused = true
        rules.pausedAt = Calendar.current.date(
            bySettingHour: 9, minute: 12, second: 0, of: DiskTabV4.snapshotNow)
        return rules
    }

    /// One scratch suite per render, cleared, holding `rules`.
    @MainActor
    fileprivate static func diskSettings(_ rules: DiskCleaningRules) -> DiskSettings {
        let suite = "tcr.render-disk-scene"
        UserDefaults().removePersistentDomain(forName: suite)
        let settings = DiskSettings(
            suiteName: suite, standardRoots: diskRoots.roots)
        settings.rules = rules
        return settings
    }

    /// The mockup's activity log (C), newest first, with invented figures.
    fileprivate static var diskActivity: [DiskActivity] {
        let now = DiskTabV4.snapshotNow
        let hour: TimeInterval = 3_600
        return [
            DiskActivity(
                at: now.addingTimeInterval(-2 * hour), action: .cleanBuildOutput,
                path: diskHome + "/worktrees/tcr-panel-speed/target", automatic: true,
                freedMeasured: 31_400_000_000),
            DiskActivity(
                at: now.addingTimeInterval(-5 * hour), action: .removeWorktree,
                path: diskHome + "/worktrees/api-retry-budget", automatic: true,
                freedMeasured: 48_600_000_000,
                restore:
                    "git -C ~/personal/api-server worktree add ~/worktrees/api-retry-budget api-retry-budget"),
            DiskActivity(
                at: now.addingTimeInterval(-9 * hour), action: .deleteLeftover,
                path: "/private/var/folders/xx/T/playwright_chromiumdev_profile-aB1cD2", automatic: true,
                freedMeasured: 1_200_000_000),
            DiskActivity(
                at: now.addingTimeInterval(-30 * hour), action: .cleanBuildOutput,
                path: diskHome + "/worktrees/release-notes-q4/node_modules", automatic: true,
                error: "Permission denied"),
        ]
    }
}

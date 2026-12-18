import XCTest

@testable import TcrBarCore

/// The Disk tab's rules as values: the order moves once, the texts fit their
/// fixed columns, the footer states only what was measured, and a hidden tab
/// runs nothing.
final class DiskTabTests: XCTestCase {
    private func item(_ name: String, size: Int64?, touched: TimeInterval) -> DiskItem {
        var item = DiskItem(
            ref: .init(path: "/Users/alice/worktrees/" + name, kind: .worktrees, name: name),
            touched: Date(timeIntervalSince1970: touched))
        item.size = size
        return item
    }

    private func progress(stale: Int) -> DiskScanProgress {
        var progress = DiskScanProgress()
        progress.stale = stale
        return progress
    }

    /// By last touched while sizes arrive, by size once every row has one,
    /// and after that nothing moves: a new size stays in place, a new row
    /// goes to the end, a gone row leaves.
    func testTheListIsByTouchedUntilEverySizeIsInThenBySizeOnceAndNeverAgain() {
        var order = DiskTabOrder()
        var rows = [
            item("old-big", size: nil, touched: 100), item("new-small", size: nil, touched: 300),
            item("mid", size: nil, touched: 200),
        ]
        order.update(rows, progress: progress(stale: 3))
        XCTAssertEqual(order.ids.map { ($0 as NSString).lastPathComponent }, ["new-small", "mid", "old-big"])
        XCTAssertFalse(order.bySize)

        rows[0].size = 50
        rows[2].size = 20
        order.update(rows, progress: progress(stale: 1))
        XCTAssertFalse(order.bySize, "sizes arriving during the first population moved the list")
        rows[1].size = 5
        order.update(rows, progress: progress(stale: 0))
        XCTAssertEqual(order.ids.map { ($0 as NSString).lastPathComponent }, ["old-big", "mid", "new-small"])
        XCTAssertTrue(order.bySize)

        rows[1].size = 900
        rows.append(item("brand-new", size: 1_000, touched: 400))
        rows.removeAll { $0.ref.name == "mid" }
        order.update(rows, progress: progress(stale: 0))
        XCTAssertEqual(
            order.ids.map { ($0 as NSString).lastPathComponent }, ["old-big", "new-small", "brand-new"],
            "the open list re-sorted after its one sort")
    }

    /// An opening whose rows already carry sizes is by size from its first
    /// draw, the rows with none after them by touched, and stays put while
    /// the rest arrive: hundreds of unsized rows (a fleet adding worktrees)
    /// must not hold the list by touched with blanks on top.
    func testAnOpeningWithCachedSizesIsBySizeAtOnceWithUnsizedRowsLast() {
        var order = DiskTabOrder()
        var rows = [
            item("small", size: 5, touched: 500), item("blank-new", size: nil, touched: 900),
            item("big", size: 50, touched: 100), item("blank-old", size: nil, touched: 200),
        ]
        order.update(rows, progress: progress(stale: 300))
        XCTAssertTrue(order.bySize)
        XCTAssertEqual(
            order.ids.map { ($0 as NSString).lastPathComponent }, ["big", "small", "blank-new", "blank-old"])
        rows[1].size = 900
        order.update(rows, progress: progress(stale: 299))
        XCTAssertEqual(
            order.ids.map { ($0 as NSString).lastPathComponent }, ["big", "small", "blank-new", "blank-old"],
            "a size arriving moved the list")
    }

    /// A first population that the opening's pass does not finish is sorted
    /// by size once, when the pass ends, not left by touched for ever.
    func testAFirstPopulationIsSortedOnceWhenThePassEnds() {
        var order = DiskTabOrder()
        var rows = [item("a", size: nil, touched: 300), item("b", size: nil, touched: 200)]
        order.update(rows, progress: progress(stale: 2))
        XCTAssertFalse(order.bySize)
        rows[1].size = 70
        var ended = progress(stale: 1)
        ended.passSeconds = 120
        order.update(rows, progress: ended)
        XCTAssertTrue(order.bySize)
        XCTAssertEqual(order.ids.map { ($0 as NSString).lastPathComponent }, ["b", "a"])
    }

    /// The headline's total never reads as complete while rows are left out of it.
    func testTheHeadlineSaysHowManyRowsItsTotalLeavesOut() {
        var link = item("link", size: nil, touched: 0)
        link.ref = .init(path: link.ref.path, kind: .worktrees, name: "link", linkTarget: "/elsewhere")
        let rows = [item("a", size: 5, touched: 0), item("b", size: nil, touched: 0), link]
        XCTAssertEqual(DiskTab.headlineLines(rows).label, "so far")
        XCTAssertEqual(DiskTab.headlineLines(rows).detail, "2 rows · 1 to size")
        XCTAssertEqual(DiskTab.headlineLines([rows[0], link]).label, "on disk")
        XCTAssertEqual(DiskTab.headlineLines([rows[0], link]).detail, "1 row")
    }

    /// Every worktree row has a button, checked or not; a checked one says
    /// what the check found; a cache or "other" row has none.
    func testEveryWorktreeRowHasAnActionBeforeItsChecksAreRead() {
        func action(worktree: Bool = true, check: DiskRemoveCheck? = nil, cleanable: Bool = false)
            -> DiskRowAction?
        {
            DiskTab.rowAction(
                worktree: worktree, check: check, cleanable: cleanable, leftovers: false, kept: false)
        }
        XCTAssertEqual(action()?.title, "Remove")
        XCTAssertEqual(action(cleanable: true)?.title, "Clean")
        XCTAssertNotEqual(action(), .remove, "an unchecked worktree drew as safe to remove")
        let path = "/Users/alice/worktrees/x"
        XCTAssertEqual(action(check: DiskRemoveCheck(path: path)), .remove)
        var dirty = DiskRemoveCheck(path: path)
        dirty.refusals = [.notMerged]
        XCTAssertEqual(action(check: dirty), .kept)
        XCTAssertEqual(action(check: dirty, cleanable: true), .clean)
        XCTAssertNil(action(worktree: false))
        XCTAssertEqual(action(worktree: false, cleanable: true), .clean)
    }

    /// The columns are sized from "999.9 GB" and "11mo"; no text may be wider.
    func testSizeAndAgeTextsStayWithinTheirWorstCases() {
        XCTAssertEqual(DiskTab.sizeText(999_949_999_999), "999.9 GB")
        XCTAssertEqual(DiskTab.sizeText(48_600_000_000), "48.6 GB")
        XCTAssertEqual(DiskTab.sizeText(812_000_000), "812 MB")
        XCTAssertEqual(DiskTab.shortSizeText(891_200_000_000), "891 GB")
        XCTAssertEqual(DiskTab.shortSizeText(44_200_000_000), "44.2 GB")
        let now = Date(timeIntervalSince1970: 1_000_000_000)
        let ages: [(TimeInterval, String)] = [
            (120, "2m"), (3_600, "1h"), (23 * 86_400, "23d"), (42 * 86_400, "6w"), (330 * 86_400, "11mo"),
        ]
        for (ago, text) in ages {
            XCTAssertEqual(DiskTab.ageText(since: now.addingTimeInterval(-ago), now: now), text)
        }
        for days in stride(from: 0, through: 3_000, by: 1) {
            let text = DiskTab.ageText(since: now.addingTimeInterval(-Double(days) * 86_400), now: now)
            XCTAssertLessThanOrEqual(text.count, 4, "\(text) is wider than 11mo")
        }
    }

    /// The footer says "live" only while the stream is held and gives a time
    /// only once one was measured.
    func testTheFooterStatesOnlyWhatWasMeasured() {
        var progress = DiskScanProgress()
        XCTAssertEqual(DiskTab.footerLeading(roots: 8, progress: progress), "8 roots")
        XCTAssertNil(DiskTab.footerTrailing(progress))
        progress.live = true
        progress.stale = 12
        XCTAssertEqual(DiskTab.footerLeading(roots: 8, progress: progress), "watching 8 roots · live")
        XCTAssertEqual(DiskTab.footerTrailing(progress), "12 to refresh")
        progress.sizedThisPass = 375
        progress.passSeconds = 6.54
        XCTAssertEqual(DiskTab.footerTrailing(progress), "sized 375 in 6.5 s")
        var last = DiskActivity(
            at: Date(), action: .removeWorktree, path: "/Users/alice/worktrees/x", automatic: false,
            freedMeasured: 41_200_000_000)
        XCTAssertEqual(DiskTab.footerTrailing(progress, last: last), "freed 41.2 GB, measured")
        XCTAssertEqual(DiskTab.footerTrailing(progress, kept: 2), "2 tombstones kept aside")
        last.error = "Permission denied"
        XCTAssertEqual(DiskTab.footerTrailing(progress, last: last), "delete failed: Permission denied")
    }

    /// "N to size" in the footer is the headline's number: rows with no size
    /// at all. Rows whose size is only out of date are "to refresh", never
    /// "to size" (the render of 2026-12-18 read "210 to size" over "470 to size").
    func testTheFooterAndTheHeadlineCountTheSameRowsToSize() {
        var rows = (0..<5).map { index in
            DiskItem(
                ref: .init(path: "/Users/alice/worktrees/w\(index)", kind: .worktrees, name: "w\(index)"),
                touched: .distantPast)
        }
        rows[0].size = 1_000
        rows[1].size = 2_000
        rows[2].size = 3_000
        var progress = DiskScanProgress()
        progress.stale = 5
        progress.unsized = DiskTab.counted(rows).filter { $0.size == nil }.count
        XCTAssertEqual(DiskTab.headlineLines(rows).detail, "5 rows · 2 to size")
        XCTAssertEqual(DiskTab.footerTrailing(progress), "2 to size")
        progress.unsized = 0
        XCTAssertEqual(DiskTab.footerTrailing(progress), "5 to refresh")
    }

    @MainActor
    func testDiskIsShownAndPeersHiddenByDefaultAndEachIsASwitch() throws {
        let suite = "disk-tab-tests-\(getpid())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let all = ["accounts", "sessions", "tools", "disk", "peers"]
        let preference = PanelTabsPreference(defaults: defaults)
        XCTAssertEqual(preference.shown(from: all), ["accounts", "sessions", "tools", "disk"])
        preference.showsPeers = true
        preference.showsDisk = false
        XCTAssertEqual(
            PanelTabsPreference(defaults: defaults).shown(from: all),
            ["accounts", "sessions", "tools", "peers"])
    }

    /// A hidden tab starts no scanner: the panel only draws the tabs the
    /// preference shows, and the one place a scanner is built is behind "the
    /// tab is selected and the panel is on screen". Read at the source, since
    /// the views are in the executable target this bundle does not link.
    func testAHiddenTabStartsNoScanner() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/TcrBar").standardized
        let tab = try String(
            contentsOf: root.appendingPathComponent("PanelV4/DiskTabV4.swift"), encoding: .utf8)
        let fleet = try String(contentsOf: root.appendingPathComponent("FleetView.swift"), encoding: .utf8)
        XCTAssertEqual(
            tab.components(separatedBy: "DiskScanner(").count - 1, 1, "a second place builds a scanner")
        let gate = try XCTUnwrap(tab.range(of: "let wanted = tabSelected && panelShown"))
        let build = try XCTUnwrap(tab.range(of: "DiskScanner("))
        XCTAssertLessThan(gate.lowerBound, build.lowerBound, "the scanner is built before the gate is read")
        XCTAssertTrue(tab.contains("if wanted, scanner == nil {"))
        XCTAssertTrue(
            fleet.contains("panelTabs.shown(from: PanelTab.allCases.map(\\.rawValue))"),
            "the panel no longer draws only the tabs Settings shows")
        // The one other scanner is automatic cleaning's, built inside its run,
        // which the hourly activity starts and a pause or an open tab skips.
        let engine = try String(
            contentsOf: root.appendingPathComponent("DiskCleaningEngine.swift"), encoding: .utf8)
        XCTAssertEqual(engine.components(separatedBy: "DiskScanner(").count - 1, 1)
        let skip = try XCTUnwrap(
            engine.range(of: "guard !running, !settings.rules.paused, !DiskController.isOpen"))
        XCTAssertLessThan(skip.lowerBound, try XCTUnwrap(engine.range(of: "DiskScanner(")).lowerBound)
    }

    /// A leftover group read from the cache has its count but no member list
    /// until the opening's listing: its button does nothing until then.
    func testALeftoverGroupFromTheCacheActsOnlyOnceItsMembersAreListed() throws {
        let listed = DiskItemRef(
            path: "/tmp/x/a.code_sign_clone", kind: .caches, name: "launch copies",
            members: ["/tmp/x/a.code_sign_clone", "/tmp/x/b.code_sign_clone"])
        XCTAssertTrue(listed.membersLoaded)
        let cached = try JSONDecoder().decode(DiskItemRef.self, from: JSONEncoder().encode(listed))
        XCTAssertEqual(cached.memberCount, 2)
        XCTAssertFalse(cached.membersLoaded)
        XCTAssertTrue(DiskItemRef(path: "/tmp/x/y", kind: .worktrees, name: "y").membersLoaded)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/TcrBar").standardized
        let tab = try String(
            contentsOf: root.appendingPathComponent("PanelV4/DiskTabV4.swift"), encoding: .utf8)
        XCTAssertTrue(tab.contains(".disabled(controller.busy || !item.ref.membersLoaded)"))
        XCTAssertTrue(tab.contains("guard item.ref.membersLoaded else { return }"))
    }

    /// The kept tombstone's sheet is built from the count of commits only
    /// its history reaches, read when the row's button is pressed.
    func testTheKeptSheetShowsCommitsOnlyItsHistoryReaches() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/TcrBar").standardized
        let tab = try String(
            contentsOf: root.appendingPathComponent("PanelV4/DiskTabV4.swift"), encoding: .utf8)
        let sheet = try String(
            contentsOf: root.appendingPathComponent("PanelV4/DiskSheetView.swift"), encoding: .utf8)
        XCTAssertTrue(tab.contains("actions.keptHistoryOnly(kept.path)"))
        XCTAssertTrue(tab.contains("sheet = .kept(item, kept, refusals: [], historyOnly: history)"))
        XCTAssertTrue(sheet.contains("history.map(DiskRemoveCheck.historyOnlyText)"))
    }

    /// One scanner, so one event stream, in the process: a rebuilt panel's
    /// controller closes the older one's, and a dropped controller closes
    /// its own.
    func testOneControllerHoldsTheScannerAndADroppedOneClosesIt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/TcrBar").standardized
        let tab = try String(
            contentsOf: root.appendingPathComponent("PanelV4/DiskTabV4.swift"), encoding: .utf8)
        XCTAssertTrue(tab.contains("if let other = Self.holder, other !== self { other.closeScanner() }"))
        XCTAssertTrue(tab.contains("static var isOpen: Bool { holder?.scanner != nil }"))
        let deinitBody = try XCTUnwrap(tab.range(of: "    deinit {"))
        XCTAssertNotNil(
            tab.range(of: "scanner?.close()", range: deinitBody.upperBound..<tab.endIndex).map {
                tab.distance(from: deinitBody.upperBound, to: $0.lowerBound) < 400
            } == true ? true : nil, "deinit does not close the scanner")
    }

    // MARK: Automatic cleaning's status line

    func testTheAutoCleanLineSaysPausedLowOrWhatTheWeekFreed() {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        var rules = DiskCleaningRules()
        let roomy = DiskVolume(free: 248_000_000_000, total: 994_000_000_000)
        XCTAssertEqual(
            DiskTab.autoCleanLine(rules: rules, weekFreed: 61_200_000_000, volume: roomy, now: now),
            "Auto-clean on · 61.2 GB freed this week")
        XCTAssertEqual(
            DiskTab.autoCleanLine(rules: rules, weekFreed: 0, volume: roomy, now: now), "Auto-clean on")
        let low = DiskVolume(free: 43_000_000_000, total: 994_000_000_000)
        XCTAssertEqual(
            DiskTab.autoCleanLine(rules: rules, weekFreed: 0, volume: low, now: now),
            "Low disk · 7.0 GB to go")
        rules.paused = true
        XCTAssertEqual(
            DiskTab.autoCleanLine(rules: rules, weekFreed: 0, volume: low, now: now), "Auto-clean paused",
            "paused outranks low disk: nothing runs")
    }

    func testTheWeekCountsOnlyAutomaticMeasuredDeletesOfTheLastSevenDays() {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let day: TimeInterval = 86_400
        let entries = [
            DiskActivity(
                at: now.addingTimeInterval(-day), action: .cleanBuildOutput, path: "/a", automatic: true,
                freedMeasured: 5),
            DiskActivity(
                at: now.addingTimeInterval(-day), action: .removeWorktree, path: "/b", automatic: false,
                freedMeasured: 100),
            DiskActivity(
                at: now.addingTimeInterval(-8 * day), action: .cleanBuildOutput, path: "/c", automatic: true,
                freedMeasured: 1_000),
            DiskActivity(
                at: now.addingTimeInterval(-day), action: .deleteLeftover, path: "/d", automatic: true,
                freedMeasured: -3),
        ]
        XCTAssertEqual(DiskTab.weekFreed(entries, now: now), 5)
    }

    func testTheForecastSaysWhenARowsBuildOutputGoes() {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        var item = DiskItem(
            ref: .init(path: "/Users/alice/worktrees/x", kind: .worktrees, name: "x"),
            touched: now.addingTimeInterval(-5 * 86_400))
        var rules = DiskCleaningRules()
        XCTAssertNil(DiskCleaningPlan.forecast(item, rules: rules, now: now), "no build output, no forecast")
        item.buildOutputs = [BuildOutput(relativePath: "target", kind: .cargo, allocated: 10, freed: 10)]
        XCTAssertEqual(DiskCleaningPlan.forecast(item, rules: rules, now: now), "auto-clean in 2d")
        item.touched = now.addingTimeInterval(-8 * 86_400)
        XCTAssertEqual(DiskCleaningPlan.forecast(item, rules: rules, now: now), "due")
        rules.paused = true
        XCTAssertEqual(DiskCleaningPlan.forecast(item, rules: rules, now: now), "due · paused")
    }
}

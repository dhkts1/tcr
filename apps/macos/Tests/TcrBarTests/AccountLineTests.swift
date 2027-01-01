import XCTest

@testable import TcrBarCore

/// The words on an account's one line (option H): the live signal, the
/// waiting line, the band heading's count and its "first back in".
///
/// Every countdown is measured from a fixed `now`, so each assertion is about
/// the rule and never about the clock. Account names are obviously fake: this
/// repository is public.
final class AccountLineTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Unix milliseconds `minutes` after ``now``.
    private func at(_ minutes: Int) -> Int64 {
        Int64((now.timeIntervalSince1970 + Double(minutes) * 60) * 1000)
    }

    // MARK: - Live signal

    func testReadyAccountSaysReady() {
        let account = lineAccount("bob@example.com", fiveHour: 0.1, sevenDay: 0.3)
        XCTAssertEqual(account.liveSignal(now: now), AccountLineText("ready", .quiet))
    }

    /// Option H's alice row: 5h near, so the signal is the 5-hour reset.
    func testNearAccountCountsDownToItsNearWindowsReset() {
        let account = lineAccount(
            "alice@example.com", quotaState: .near, fiveHour: 0.9, sevenDay: 0.9,
            fiveHourState: .near, sevenDayState: .near,
            fiveHourResetAtMs: at(47), sevenDayResetAtMs: at(6_000))
        XCTAssertEqual(account.liveSignal(now: now), AccountLineText("in 47m", .near))
    }

    /// A near WEEK with a calm 5-hour window: the 5-hour reset relieves
    /// nothing, so the countdown is to the week's reset.
    func testNearWeekWithCalmFiveHourCountsDownToTheWeek() {
        let account = lineAccount(
            "alice@example.com", quotaState: .near, fiveHour: 0.1, sevenDay: 0.9,
            fiveHourState: .ok, sevenDayState: .near,
            fiveHourResetAtMs: at(47), sevenDayResetAtMs: at(1_500))
        XCTAssertEqual(account.liveSignal(now: now), AccountLineText("in 1d 1h", .near))
    }

    /// No reset on the wire: words, never an invented time.
    func testNearWithNoResetSaysNearLimit() {
        let account = lineAccount(
            "alice@example.com", quotaState: .near, fiveHour: 0.9, sevenDay: 0.2,
            fiveHourState: .near, sevenDayState: .ok)
        XCTAssertEqual(account.liveSignal(now: now), AccountLineText("near limit", .near))
    }

    func testBrokenAndUnmeasuredAccountsSayWhatTheyAre() {
        XCTAssertEqual(
            lineAccount("erin@example.com", status: "error").liveSignal(now: now),
            AccountLineText("re-login", .bad))
        XCTAssertEqual(
            lineAccount("erin@example.com", quota: nil, probe: .never).liveSignal(now: now),
            AccountLineText("unmeasured", .info))
    }

    /// The daily spending limit, decoded from the wire: near and reached are said on the line
    /// with the figures in the text beside them, a state this build does not know still
    /// decodes, and no limit leaves the line as it was.
    func testTheDailySpendingLimitIsSaidOnTheLine() throws {
        func limited(_ state: String?) throws -> Account {
            let row = try canonicalRow("alice@example.com")
            var usage = try XCTUnwrap(row["usage"] as? [String: Any])
            if let state { usage["spendLimit"] = ["limitUsd": 17.5, "state": state] }
            return try canonical("alice@example.com", ["usage": usage])
        }
        let none = try limited(nil)
        XCTAssertEqual(none.liveSignal(now: fixtureNow), AccountLineText("ready", .quiet))
        XCTAssertNil(none.usage?.spendLimitText)

        let near = try limited("near")
        XCTAssertEqual(
            near.liveSignal(now: fixtureNow), AccountLineText("near daily limit", .near))
        XCTAssertEqual(near.usage?.spendLimitText, "$14.2 of $17.5 daily limit")

        // Requests tcr has no price for: the spend is unknown, never $0.
        let row = try canonicalRow("alice@example.com")
        var usage = try XCTUnwrap(row["usage"] as? [String: Any])
        var today = try XCTUnwrap(usage["today"] as? [String: Any])
        today["costUsd"] = NSNull()
        today["requests"] = 3
        usage["today"] = today
        usage["spendLimit"] = ["limitUsd": 17.5, "state": "ok"]
        let unpriced = try canonical("alice@example.com", ["usage": usage])
        XCTAssertEqual(unpriced.usage?.spendLimitText, "Daily limit $17.5, spend not known")

        let reached = try limited("reached")
        XCTAssertEqual(reached.liveSignal(now: fixtureNow), AccountLineText("at limit", .bad))

        let future = try limited("paused")
        XCTAssertEqual(future.liveSignal(now: fixtureNow), AccountLineText("ready", .quiet))
    }

    // MARK: - Waiting line

    func testOutOfTokensLineSaysWeekUsedAndBackIn() {
        let account = lineAccount(
            "frank@example.com", quotaState: .spent, fiveHour: 1.0, sevenDay: 0.6,
            held: [hold("5h", at(42))])
        XCTAssertEqual(account.waitingLineText, "week 60% used")
        XCTAssertEqual(
            account.waitingLineSignal(in: .outOfTokens, now: now),
            AccountLineText("back in 42m", .bad))
    }

    /// Held by BOTH windows: back when the later one resets, not the sooner.
    func testBackInIsTheLatestHoldNotTheSoonest() {
        let account = lineAccount(
            "frank@example.com", quotaState: .spent, fiveHour: 1.0, sevenDay: 1.0,
            held: [hold("5h", at(42)), hold("7d", at(3_000))])
        XCTAssertEqual(account.backInCaption(now: now), "back in 2d 2h")
    }

    /// Nothing holds it on the wire: no countdown at all, never "back in 0m".
    func testOutOfTokensWithNoHoldDrawsNoCountdown() {
        let account = lineAccount("frank@example.com", quotaState: .spent, fiveHour: 1.0)
        XCTAssertNil(account.waitingLineSignal(in: .outOfTokens, now: now))
    }

    func testParkedLinesSayNeverMeasuredOrWeekUsed() {
        let never = lineAccount("mallory@example.com", disabled: true, quota: nil, probe: .never)
        XCTAssertEqual(never.waitingLineText, "never measured")
        XCTAssertEqual(
            never.waitingLineSignal(in: .parked, now: now), AccountLineText("parked", .quiet))

        let measured = lineAccount("niaj@example.com", disabled: true, sevenDay: 0.2)
        XCTAssertEqual(measured.waitingLineText, "week 20% used")
    }

    /// Measured, but the 7-day window has no reading: the line says nothing
    /// rather than "week n/a used" or "week 0% used".
    func testMeasuredAccountWithNoWeekReadingDrawsNoMiddleText() {
        let account = lineAccount("niaj@example.com", disabled: true, sevenDay: nil)
        XCTAssertNil(account.waitingLineText)
    }

    // MARK: - Band heading

    func testOutOfTokensHeadingCountsItsRowsAndNamesTheFirstBack() {
        let fleet = Fleet(accounts: [
            lineAccount("bob@example.com"),
            lineAccount(
                "frank@example.com", quotaState: .spent, held: [hold("5h", at(72))]),
            lineAccount(
                "grace@example.com", quotaState: .spent, held: [hold("5h", at(42))]),
            lineAccount("mallory@example.com", disabled: true),
        ])
        let sections = fleet.sectionsInDisplayOrder()
        let spent = sections.first { $0.band == .outOfTokens }
        let parked = sections.first { $0.band == .parked }

        XCTAssertEqual(spent?.bandHeadingText, "Out of tokens · 2")
        XCTAssertEqual(spent?.firstBackCaption(now: now), "first back in 42m")
        XCTAssertEqual(parked?.bandHeadingText, "Parked · 1")
        XCTAssertNil(parked?.firstBackCaption(now: now))
    }

    /// A row whose hold has already passed must not hide the others' real
    /// countdowns behind a nil.
    func testFirstBackIgnoresAResetAlreadyPast() {
        let fleet = Fleet(accounts: [
            lineAccount(
                "frank@example.com", quotaState: .spent, held: [hold("5h", at(-5))]),
            lineAccount(
                "grace@example.com", quotaState: .spent, held: [hold("5h", at(90))]),
        ])
        let spent = fleet.sectionsInDisplayOrder().first { $0.band == .outOfTokens }
        XCTAssertEqual(spent?.firstBackCaption(now: now), "first back in 1h 30m")
    }

    // MARK: - Row form

    /// Inside a group section an account gets the same one line as outside
    /// one (lead ruling on H1b, 2026-10-14), chosen by the same band: a
    /// fleet mixing cards and lines reads as unfinished.
    func testAGroupedAccountResolvesToTheLineOfItsBand() {
        let fleet = Fleet(accounts: [
            lineAccount("bob@example.com", groups: ["dev"]),
            lineAccount("frank@example.com", quotaState: .spent, fiveHour: 1.0, groups: ["dev"]),
            lineAccount(
                "mallory@example.com", groups: ["henry-team"], parkedGroups: ["henry-team"]),
            lineAccount("carol@example.com"),
        ])
        let forms = Dictionary(
            uniqueKeysWithValues: fleet.sectionsInDisplayOrder().flatMap(\.rows).map {
                ($0.account.name, $0.form(carriesLease: false, carriesExit: false))
            })
        XCTAssertEqual(forms["bob@example.com"], .liveLine)
        XCTAssertEqual(forms["frank@example.com"], .waitingLine)
        XCTAssertEqual(forms["mallory@example.com"], .waitingLine)
        XCTAssertEqual(forms["carol@example.com"], .liveLine)
    }

    /// A lease line or an exit picker keeps the card, in a group or out of
    /// one: neither fits a line, and neither belongs only in a hover card.
    func testALeaseOrAnExitKeepsTheCardInAGroupToo() {
        for group in [FleetGroupKey.named("dev"), .ungrouped] {
            let row = FleetSectionRow(
                account: lineAccount("bob@example.com"), group: group, band: .live,
                isControl: false)
            XCTAssertEqual(row.form(carriesLease: true, carriesExit: false), .card, "\(group)")
            XCTAssertEqual(row.form(carriesLease: false, carriesExit: true), .card, "\(group)")
        }
    }

    // MARK: - Keep Card Open

    /// A kept-open account draws its hover card in place of its line, live or
    /// waiting, in a group or out of one; an account not in the set keeps its
    /// line; and a lease or an exit still takes the tall card.
    func testAKeptOpenRowTakesTheInlineCardAndLeaseOrExitStillTakeTheCard() {
        let keptOpen = KeptOpenCards(["bob@example.com", "frank@example.com"])
        for group in [FleetGroupKey.named("dev"), .ungrouped] {
            let live = FleetSectionRow(
                account: lineAccount("bob@example.com"), group: group, band: .live,
                isControl: false)
            let waiting = FleetSectionRow(
                account: lineAccount("frank@example.com", quotaState: .spent, fiveHour: 1.0),
                group: group, band: .outOfTokens, isControl: false)
            let other = FleetSectionRow(
                account: lineAccount("carol@example.com"), group: group, band: .live,
                isControl: false)
            XCTAssertEqual(
                live.form(carriesLease: false, carriesExit: false, keptOpen: keptOpen),
                .keptOpenCard, "\(group)")
            XCTAssertEqual(
                waiting.form(carriesLease: false, carriesExit: false, keptOpen: keptOpen),
                .keptOpenCard, "\(group)")
            XCTAssertEqual(
                other.form(carriesLease: false, carriesExit: false, keptOpen: keptOpen),
                .liveLine, "\(group)")
            XCTAssertEqual(
                live.form(carriesLease: true, carriesExit: false, keptOpen: keptOpen), .card,
                "\(group)")
            XCTAssertEqual(
                waiting.form(carriesLease: false, carriesExit: true, keptOpen: keptOpen), .card,
                "\(group)")
        }
    }

    /// One account in two groups is kept open in both: the set is keyed by
    /// the account, not by the row.
    func testAnAccountInTwoGroupsIsKeptOpenInBoth() {
        let fleet = Fleet(accounts: [
            lineAccount("bob@example.com", groups: ["dev", "ops"]),
            lineAccount("carol@example.com"),
        ])
        let keptOpen = KeptOpenCards(["bob@example.com"])
        let bobRows = fleet.sectionsInDisplayOrder().flatMap(\.rows).filter {
            $0.account.name == "bob@example.com"
        }
        XCTAssertEqual(bobRows.count, 2)
        for row in bobRows {
            XCTAssertEqual(
                row.form(carriesLease: false, carriesExit: false, keptOpen: keptOpen),
                .keptOpenCard, row.id)
        }
    }

    /// Toggling twice returns the line, and an account that left the fleet is
    /// pruned rather than kept as a ghost.
    func testToggleAndPrune() {
        var keptOpen = KeptOpenCards()
        keptOpen.toggle("bob@example.com")
        keptOpen.toggle("gone@example.com")
        XCTAssertTrue(keptOpen.contains("bob@example.com"))
        let pruned = keptOpen.pruned(to: [lineAccount("bob@example.com")])
        XCTAssertEqual(pruned.ids, ["bob@example.com"])
        keptOpen.toggle("bob@example.com")
        XCTAssertFalse(keptOpen.contains("bob@example.com"))
        XCTAssertEqual(keptOpen.ids, ["gone@example.com"])
    }

    /// A card cuts the box in its own place; no card leaves one run, the box
    /// exactly as before.
    func testLineRunsCutAtEachCard() {
        let rows = ["a", "b", "c", "d"].map {
            FleetSectionRow(
                account: lineAccount("\($0)@example.com"), group: .ungrouped, band: .live,
                isControl: false)
        }
        XCTAssertEqual(rows.lineRuns { _ in false }, [.lines(rows)])
        let cut = rows.lineRuns { $0.account.name == "b@example.com" }
        XCTAssertEqual(cut, [.lines([rows[0]]), .card(rows[1]), .lines([rows[2], rows[3]])])
        XCTAssertEqual(rows.lineRuns { $0.account.name == "a@example.com" }.first, .card(rows[0]))
    }

    /// A group's lines come before its cards within each state, so a live account
    /// drawn as a card is not pushed under the spent and the parked ones.
    func testACardFollowsTheLinesOfItsOwnState() {
        let rows = Fleet(accounts: [
            lineAccount("alice@example.com", groups: ["dev"]),
            lineAccount("bob@example.com", groups: ["dev"]),
            lineAccount("carol@example.com", disabled: true, groups: ["dev"]),
            lineAccount("dana@example.com", disabled: true, groups: ["dev"]),
        ]).sectionsInDisplayOrder().flatMap(\.rows)
        let cards = ["alice@example.com", "carol@example.com"]
        XCTAssertEqual(
            rows.inDrawOrder { cards.contains($0.account.name) }.map(\.account.name),
            ["bob@example.com", "alice@example.com", "dana@example.com", "carol@example.com"])
    }

    /// A spent account with no countdown says so on its own line in a group,
    /// whose box has no OUT OF TOKENS heading. Under that heading, outside a
    /// group, the line stays as it was.
    func testASpentLineWithNoCountdownSaysSoInAGroup() {
        func signal(_ groups: [String]?, status: String = "active") -> String? {
            Fleet(accounts: [
                lineAccount("frank@example.com", status: status, quotaState: .spent, groups: groups)
            ]).sectionsInDisplayOrder().first?.rows.first?.waitingSignal(now: now)?.text
        }
        XCTAssertEqual(signal(["dev"]), "out of tokens")
        XCTAssertEqual(signal(["dev"], status: "error"), "re-login", "a dead login is not a wait")
        XCTAssertNil(signal(nil))
    }

    // MARK: - Codex lines

    /// A Codex line draws a meter only for a window its plan reports, under the
    /// label its length gives it. The slot of a window it does not report is
    /// blank, so every bar in the panel still starts at one x.
    func testACodexLineLeavesAnUnreportedSlotBlank() throws {
        XCTAssertEqual(try canonical("bob@example.com/codex").lineSlotLabels, [nil, "7d"])
        XCTAssertEqual(try canonical("dana@example.com").lineSlotLabels, ["5h", "7d"])
        XCTAssertEqual(try canonical("alice@example.com").lineSlotLabels, ["5h", "7d"])
        XCTAssertEqual(
            try canonical("bob@example.com/codex", ["sevenDayWindowMinutes": 43200])
                .lineSlotLabels,
            [nil, "30d"])
        XCTAssertEqual(
            try canonical(
                "bob@example.com/codex",
                ["quota": NSNull(), "quotaWindows": NSNull(), "probeStatus": "never"]
            ).lineSlotLabels,
            ["5h", "7d"])
    }

    /// A plan that reports no window says so across both meter slots, once a probe
    /// has said it; before that the row is unmeasured, like any other.
    func testANoWindowPlanReadsNoUsageWindows() throws {
        let jo = try canonical("jo@example.com")
        XCTAssertEqual(jo.lineNoWindowsText, "no usage windows")
        XCTAssertEqual(jo.lineSlotLabels, [nil, nil])
        XCTAssertNil(try canonical("jo@example.com", ["probeStatus": "never"]).lineNoWindowsText)
        XCTAssertNil(try canonical("bob@example.com/codex").lineNoWindowsText)
        XCTAssertNil(try canonical("alice@example.com").lineNoWindowsText)
    }

    /// A Claude plan with no 5-hour window (Ultra) says so the way a Codex plan does,
    /// `quotaWindows: ["sevenDay"]`, and its line leaves the 5h slot blank rather than
    /// drawing a `5h` meter reading `n/a`. Without the key a Claude line is the
    /// `5h`/`7d` line it always was.
    func testAClaudePlanWithNoFiveHourWindowLeavesItsSlotBlank() throws {
        let ultra = try canonical(
            "alice@example.com", ["fiveHour": NSNull(), "quotaWindows": ["sevenDay"]])
        XCTAssertEqual(ultra.provider, .anthropic)
        XCTAssertEqual(ultra.reportedWindows, [.sevenDay])
        XCTAssertEqual(ultra.lineSlotLabels, [nil, "7d"])
        XCTAssertNil(ultra.lineNoWindowsText)

        let alice = try canonical("alice@example.com")
        XCTAssertNil(alice.quotaWindows)
        XCTAssertEqual(alice.reportedWindows, [.fiveHour, .sevenDay])
        XCTAssertEqual(alice.lineSlotLabels, ["5h", "7d"])
    }

    /// An Ultra card shows its Fable figure. The figure was tied to the card's
    /// second row by index, and an Ultra plan reports one window, so its card had
    /// no second row and drew no figure, though the server sends `sevenDayOi`. It
    /// now gets a row with no bar whose tail is the figure, one row under the
    /// money, as on a two-window card; the two-window card is unchanged, and an
    /// Ultra card with no Fable reading draws no extra row.
    func testAnUltraCardCarriesItsFableFigureOnARowUnderTheMoney() throws {
        let ultra = try canonical(
            "alice@example.com", ["fiveHour": NSNull(), "quotaWindows": ["sevenDay"]])
        XCTAssertNotNil(ultra.sevenDayOi)
        XCTAssertEqual(
            ultra.cardRows,
            [.init(window: .sevenDay, tail: .usage), .init(window: nil, tail: .fable)])

        let alice = try canonical("alice@example.com")
        XCTAssertEqual(
            alice.cardRows,
            [.init(window: .fiveHour, tail: .usage), .init(window: .sevenDay, tail: .fable)])

        let noFable = try canonical(
            "alice@example.com",
            ["fiveHour": NSNull(), "quotaWindows": ["sevenDay"], "sevenDayOi": NSNull()])
        XCTAssertEqual(noFable.cardRows, [.init(window: .sevenDay, tail: .usage)])

        // A Codex weekly-only card keeps one row: its tails are its own.
        XCTAssertEqual(
            try canonical("bob@example.com/codex", ["sevenDayOi": 0.5]).cardRows,
            [.init(window: .sevenDay, tail: .usage)])
    }

    func testTheCodexSignalWords() throws {
        let forbiddenHold: [String: Any] = [
            "gate": "refused", "freeAtMs": 1_767_225_690_000,
            "rateLimitedUntilMs": 1_767_225_690_000, "secondsUntilFree": 90,
        ]
        for account in [
            try canonical("gil@example.com"), try canonical("hal@example.com"),
            try canonical("bob@example.com/codex", forbiddenHold),
        ] {
            XCTAssertEqual(
                account.liveSignal(now: fixtureNow), AccountLineText("refused", .bad), account.name)
        }
        XCTAssertEqual(
            try canonical("kim@example.com").liveSignal(now: fixtureNow),
            AccountLineText("unreachable", .bad))
        XCTAssertEqual(
            try canonical("alice@example.com", ["gate": "rejected"]).liveSignal(now: fixtureNow),
            AccountLineText("rejected", .bad))
    }

    /// A waiting Codex line names the window its figure is from: `week` for a
    /// 7-day window, the label for any other length. Each figure is used out of 100
    /// of that one account's weekly-slot window.
    func testTheCodexWaitingLineNamesItsWindow() throws {
        XCTAssertEqual(try canonical("carol@example.com").waitingLineText, "week 100% used")
        XCTAssertEqual(
            try canonical("carol@example.com", ["sevenDayWindowMinutes": 43200]).waitingLineText,
            "30d 100% used")
        XCTAssertEqual(
            try canonical("jo@example.com", ["disabled": true]).waitingLineText,
            "no usage windows")
        XCTAssertEqual(
            try canonical("alice@example.com", ["disabled": true]).waitingLineText,
            "week 20% used")
    }
}

private func hold(_ window: String, _ resetAtMs: Int64) -> HeldWindow {
    HeldWindow(window: window, minutesUntilReset: 0, resetAtMs: resetAtMs)
}

private func lineAccount(
    _ name: String,
    status: String = "active",
    quotaState: QuotaState = .ok,
    disabled: Bool = false,
    quota: Double? = 0.5,
    probe: ProbeState = .ok,
    fiveHour: Double? = 0.1,
    sevenDay: Double? = 0.3,
    fiveHourState: QuotaState? = nil,
    sevenDayState: QuotaState? = nil,
    fiveHourResetAtMs: Int64? = nil,
    sevenDayResetAtMs: Int64? = nil,
    held: [HeldWindow] = [],
    groups: [String]? = nil,
    parkedGroups: [String]? = nil
) -> Account {
    Account(
        name: name,
        priority: 1,
        status: status,
        disabled: disabled,
        quota: quota,
        quotaState: quotaState,
        fiveHour: fiveHour,
        sevenDay: sevenDay,
        sevenDayOi: nil,
        fiveHourState: fiveHourState,
        sevenDayState: sevenDayState,
        fiveHourResetAtMs: fiveHourResetAtMs,
        sevenDayResetAtMs: sevenDayResetAtMs,
        held: held,
        requests: 0,
        inputTokens: 0,
        outputTokens: 0,
        cacheReadTokens: 0,
        cacheHitRatio: nil,
        probeStatus: probe,
        probeError: nil,
        lastStreamError: nil,
        streamErrorCount: 0,
        source: .live,
        serverSha: "abc1234",
        serverDirty: false,
        groups: groups,
        reservedGroups: nil,
        parkedGroups: parkedGroups,
        groupColors: nil
    )
}

/// 2026-01-01T00:00:00Z: the clock every canonical timestamp is written against.
private let fixtureNow = Date(timeIntervalSince1970: 1_767_225_600)

/// One canonical row from apps/macos/Tests/Fixtures/codex-status.json, with `overrides`
/// written over its JSON object (`NSNull()` writes a JSON null).
private func canonicalRow(_ name: String, _ overrides: [String: Any] = [:]) throws -> [String: Any] {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // TcrBarTests
        .deletingLastPathComponent()  // Tests
        .appendingPathComponent("Fixtures/codex-status.json")
    let rows = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
    var row = try XCTUnwrap(rows.first { $0["name"] as? String == name }, "no canonical \(name)")
    for (key, value) in overrides { row[key] = value }
    return row
}

private func decodeFleet(_ rows: [[String: Any]]) throws -> Fleet {
    try Fleet.decode(JSONSerialization.data(withJSONObject: rows))
}

/// The canonical row, decoded, failing the test if it does not decode.
private func canonical(_ name: String, _ overrides: [String: Any] = [:]) throws -> Account {
    let fleet = try decodeFleet([try canonicalRow(name, overrides)])
    XCTAssertTrue(fleet.unreadable.isEmpty, "\(fleet.unreadable)")
    return try XCTUnwrap(fleet.accounts.first)
}

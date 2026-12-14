import XCTest

/// Controls the v4 panel has to keep drawing.
///
/// Source-reading, the technique `FleetViewContextMenuTests` already uses here
/// for assertions a runtime test cannot reach cheaply: these views are built
/// from live `AccountController`/`GroupController`/`RemoveAccountController`
/// dependencies with no test doubles in this target, and ViewInspector is not a
/// dependency. The renders in `--render-states` are the second instrument —
/// `04b-needs-relogin-row` and `19-accounts-tab-parity` show both of these — and
/// this is the one that fails in CI when someone takes them out again.
final class PanelV4ControlsTests: XCTestCase {

    // MARK: - Review #1: per-account actions are visible, not right-click only

    /// `.contextMenu` was the card's ONLY interaction: seven per-account
    /// actions, two of them destructive, reachable by pointer alone.
    func testTheCardDrawsItsActionsAsVisibleControls() throws {
        let source = try panelSource("PanelV4/AccountsTabV4.swift")
        XCTAssertTrue(
            source.contains("@ViewBuilder var actions: (Account) -> Actions"),
            "AccountsTabV4 no longer takes a visible-actions slot")
        // Two anchors rather than one call-site literal: the card's `lentTo`
        // line made the call multi-line, so the old single-line spelling can
        // never match again. What the test is FOR is
        // that the actions closure still reaches the card, and that is the
        // trailing-closure argument below.
        XCTAssertTrue(
            source.contains("lentTo: PeerLease.leases(forAccountLabel: row.account.name"),
            "the card is no longer handed the leases drawn against its account")
        XCTAssertTrue(
            source.contains(
                """
                        ) {
                            actions(row.account)
                        }
                """.trimmingCharacters(in: .whitespacesAndNewlines)),
            "the card is no longer handed its actions")
        XCTAssertTrue(
            source.contains(".contextMenu { menu(row.account) }"),
            "the context menu is the SECOND route and stays")
    }

    /// A card reading NEEDS RE-LOGIN with no visible way to repair itself is the
    /// state the panel exists to get an operator out of.
    func testABrokenCardDrawsTheReloginButton() throws {
        let source = try panelSource("FleetView.swift")
        XCTAssertTrue(
            source.contains(
                """
                if account.health == .needsRelogin {
                                reloginButton
                            }
                            accountActionsMenu
                """.trimmingCharacters(in: .whitespacesAndNewlines)),
            "the v4 card's action cluster no longer draws reloginButton ahead of "
                + "the actions menu on a broken account")
    }

    /// Both slots come from ONE `AccountRow`, so the visible controls and the
    /// context menu can never be wired to different controllers.
    func testBothCardSlotsAreBuiltFromTheSameRow() throws {
        let source = try panelSource("FleetView.swift")
        XCTAssertTrue(source.contains("v4AccountRow(account, in: fleet, menuOnly: true)"))
        XCTAssertTrue(source.contains("v4AccountRow(account, in: fleet, actionsOnly: true)"))
    }

    // MARK: - Review #12: the disclosure never vanishes

    /// Expanding used to be a one-way door — both `V4Disclosure` call sites sat
    /// behind `if summarised` / `if hidden > 0`, so once a group was open
    /// neither rendered. The state persists to `UserDefaults` across launches,
    /// and the control that disappeared was the one the user had just pressed.
    func testTheDisclosureIsDrawnInBothDirections() throws {
        let source = try panelSource("PanelV4/AccountsTabV4.swift")
        XCTAssertTrue(
            source.contains("if isCollapsible(section) {"),
            "the disclosure is gated on something other than the section's own "
                + "ability to hide rows")
        XCTAssertFalse(
            source.contains("if hidden > 0 {"),
            "the one-way gate is back: a fully expanded group has hidden == 0 and "
                + "draws no way back")
        XCTAssertTrue(
            source.contains("title: disclosureTitle(section, expanded: expanded, hidden: hidden)"),
            "the disclosure's title no longer depends on which way it will move")
        XCTAssertTrue(
            source.contains("expanded: expanded,"),
            "the chevron is no longer told the state, so it points down on a group "
                + "the press will CLOSE")
    }

    func testTheClosingDirectionHasItsOwnWords() throws {
        let source = try panelSource("PanelV4/AccountsTabV4.swift")
        XCTAssertTrue(
            source.contains(
                """
                if expanded { return "Show fewer accounts" }
                """))
        XCTAssertTrue(
            source.contains("\"Collapses this group again.\""),
            "the reverse path lost the hint the pre-v4 legend button carried")
    }

    /// A wholly-parked group of three or fewer hides nothing, so it gets no
    /// control: one that does nothing is worse than none.
    func testAGroupThatHidesNothingGetsNoDisclosure() throws {
        let source = try panelSource("PanelV4/AccountsTabV4.swift")
        XCTAssertTrue(
            source.contains(
                "|| (section.isWhollyParked && section.rows.count > Self.parkedVisibleRows)"))
    }

    // MARK: - Review #13: a truncating role always offers its full value

    /// `rg '\\.help\\(' PanelV4/` returned three hits before this, all on
    /// Buttons, and `rg textSelection PanelV4/` returned none — while 8 of 8
    /// mono command rows on the Tools tab end in an ellipsis.
    func testEveryTruncatingTextRoleOffersItsFullValue() throws {
        // CODE only. A bare substring count over the whole file counts the
        // doc-comment that NAMES the modifier, which is how this assertion
        // first read 5 against four call sites.
        let source = try panelCode("PanelV4/V4Text.swift")
        XCTAssertEqual(
            source.components(separatedBy: ".help(text)").count - 1, 4,
            "one of NameText / DimText / MuteText / MonoText no longer offers its "
                + "full value on hover")
        XCTAssertEqual(
            source.components(separatedBy: ".accessibilityValue(text)").count - 1, 4,
            "one of the four roles no longer speaks its full value")
    }

    /// The file with every comment line removed, for an assertion that COUNTS
    /// occurrences rather than merely finding one.
    private func panelCode(_ relative: String) throws -> String {
        try panelSource(relative)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// A command you cannot read is one thing; a command you cannot copy is
    /// another. The mockup carries the full command as a `title=` on 7 of 7
    /// mono spans.
    func testTheMonoRoleIsSelectable() throws {
        let source = try panelSource("PanelV4/V4Text.swift")
        XCTAssertTrue(source.contains(".textSelection(.enabled)"))
    }

    /// The panel's only privacy claim read "from request bodies only · nothing
    /// lo…" while 35.5 pt of the row sat empty.
    func testTheFooterOffersItsFullLeadingRun() throws {
        let source = try panelSource("PanelV4/PanelFooter.swift")
        // `leadingHelp` is the Accounts tab's build sha; every other tab
        // passes none and gets its full sentence back.
        XCTAssertTrue(source.contains(".help(leadingHelp ?? leading)"))
        XCTAssertTrue(source.contains(".accessibilityValue(leadingHelp ?? leading)"))
    }

    /// The footer mockup's option B: "Check for updates" is a link beside the
    /// version on the Accounts tab's footer line, in the palette's `info`
    /// rather than the system accent, and runs the one `Updater` check.
    func testTheFooterLineLinksTheUpdateCheckBesideTheVersion() throws {
        let fleet = try panelSource("FleetView.swift")
        XCTAssertTrue(fleet.contains("link: tab == .accounts ? updateCheckLink : nil"))
        XCTAssertTrue(fleet.contains(") { updater.checkForUpdates() }"))
        let footer = try panelSource("PanelV4/PanelFooter.swift")
        XCTAssertTrue(footer.contains("Text(link.title).foregroundStyle(Tok.info)"))
    }

    // MARK: - Review #10: whitespace collapses before a character does

    /// The priority moved to the TRAILING column on 2026-09-13, and this test
    /// moved with it. With the priority on the label, SwiftUI handed the label
    /// its ideal width first: a command longer than the row collapsed the
    /// `Spacer` and drew the fixed-width pill on top of the label's own last
    /// characters. The pill cannot shrink; the label carries `lineLimit(1)`
    /// and a truncation mode and can.
    func testTheRowGivesItsTrailingColumnPriority() throws {
        let source = try panelSource("PanelV4/V4Card.swift")
        let trailing = try XCTUnwrap(source.range(of: "trailing()"))
        let priority = try XCTUnwrap(source.range(of: ".layoutPriority(1)"))
        XCTAssertTrue(
            priority.lowerBound > trailing.lowerBound,
            "the fixed-width trailing column takes the priority, not the label")
        XCTAssertTrue(
            source.contains(".frame(maxWidth: .infinity, alignment: .leading)")
                && source.contains(".clipShape(RowLabelClip(overhang:")
                && source.contains("width: rect.width + overhang,"),
            "a selectable Text lays out its FULL string when clicked, so the "
                + "label needs a frame and a clip, not only a line limit")
        XCTAssertTrue(
            source.contains("Spacer(minLength: 0)"),
            "a Spacer is a view, so the stack's spacing is charged on both sides "
                + "of it; a minLength of rowGap made the real gap rowGap * 3")
    }

    func testTheHeaderAndFooterGiveTheirLeadingSlotPriority() throws {
        for file in ["PanelV4/PanelHeader.swift", "PanelV4/PanelFooter.swift"] {
            let source = try panelSource(file)
            XCTAssertTrue(source.contains(".layoutPriority(1)"), "\(file)")
            XCTAssertTrue(source.contains("Spacer(minLength: 0)"), "\(file)")
        }
    }

    // MARK: - Panel footer: keep-awake switch and Quit, the counts checkbox
    // moves to Settings

    /// App state, not tab state: `v4FooterAwakeQuit` sits directly after the
    /// not-supervised line, outside the `if tab == .accounts` block that
    /// gates `v4Actions` — so it draws on Accounts, Sessions and Tools alike.
    func testTheFooterDrawsKeepAwakeAndQuitOnEveryTab() throws {
        let source = try panelSource("FleetView.swift")
        // Whitespace-stripped so the assertion survives re-indentation: what it
        // actually checks is ADJACENCY — `v4FooterAwakeQuit` sits right after
        // the not-supervised block's closing brace, not inside the
        // `if tab == .accounts` block that gates `v4Actions` above it.
        let squashed = source.components(separatedBy: .whitespacesAndNewlines).joined()
        XCTAssertTrue(
            squashed.contains(
                "if!server.state.isOurChild,tab!=.accounts{serverSummaryText}v4FooterAwakeQuit"),
            "v4FooterAwakeQuit is no longer the last, unconditional row in v4Footer")
        XCTAssertTrue(
            source.contains(".accessibilityLabel(\"Keep this Mac awake\")"),
            "the keep-awake switch lost its accessibility name")
        XCTAssertTrue(
            source.contains("V4Button(title: \"Quit\", role: .danger)"),
            "the footer's Quit button is gone or changed role")
        XCTAssertTrue(
            source.contains("Binding(get: { awake.isOn }, set: { awake.setOn($0) })"),
            "the footer switch is no longer bound to the same AwakeController "
                + "Settings uses")
    }

    /// It already lives in Settings → Menu Bar ("Show the ready count beside
    /// the cup"); a second copy under the panel is the thing this feature
    /// removes.
    func testTheCountsCheckboxIsNoLongerInThePanel() throws {
        // Scoped to `FleetPanel`, not the whole file: `MenuBarShell` itself
        // legitimately keeps `countsPreference` for `updateMark`, and its doc
        // comment quotes the Settings row's own label — neither is the panel
        // checkbox this feature removes.
        let source = try panelSource("MenuBarShell.swift")
        guard
            let start = source.range(of: "struct FleetPanel: View {"),
            let end = source.range(of: "\n}", range: start.upperBound..<source.endIndex)
        else {
            XCTFail("FleetPanel struct not found in MenuBarShell.swift")
            return
        }
        let fleetPanel = source[start.lowerBound..<end.upperBound]
        XCTAssertFalse(
            fleetPanel.contains("Show counts in the menu bar"),
            "the panel-footer counts checkbox is back — it belongs in Settings only")
        XCTAssertFalse(
            fleetPanel.contains("countsPreference"),
            "FleetPanel no longer needs MenuBarCountsPreference once its only "
                + "use (the panel checkbox) is gone")
    }

    /// One text, one alert, called from both Settings and the panel footer —
    /// never two `NSAlert`s that can drift apart.
    func testTheQuitConfirmationIsOneSharedAlert() throws {
        let quit = try panelSource("QuitConfirmation.swift")
        XCTAssertTrue(quit.contains("\"Quit TcrBar?\""))
        XCTAssertTrue(quit.contains("Every live session loses its"))

        let settings = try panelSource("SettingsPanes.swift")
        XCTAssertFalse(
            settings.contains("private func confirmQuit"),
            "Settings grew back its own confirm-quit alert")
        XCTAssertTrue(settings.contains("QuitConfirmation.confirm()"))
        XCTAssertFalse(
            settings.contains("\"Quit TcrBar?\""),
            "the alert text is duplicated in Settings instead of shared")

        let footer = try panelSource("FleetView.swift")
        XCTAssertTrue(footer.contains("QuitConfirmation.confirm()"))
        XCTAssertFalse(
            footer.contains("\"Quit TcrBar?\""),
            "the alert text is duplicated in the footer instead of shared")
    }

    // MARK: - The update line, restored under the v4 summary

    /// `rg -n updateStateLine FleetView.swift` before this change found it
    /// referenced only from the legacy `header`, which `v4Body` never draws —
    /// so an available update went unannounced on the shipped panel since the
    /// v4 migration (#248). This asserts the v4 tree now draws its own row,
    /// with a button named "Update…" and no button when there is nothing to
    /// report — the tap-through the render fixtures (`21-update-available`,
    /// `21b-update-failed`) cannot check, since `--render-states` proves
    /// pixels, not button titles.
    ///
    /// Source-reading, not ViewInspector, for the same reason every other
    /// test in this file is: `FleetView` is built from live controllers with
    /// no test doubles in this target.
    func testTheUpdateRowDrawsAButtonWhenAvailableAndNothingWhenUpToDate() throws {
        let source = try panelSource("FleetView.swift")
        XCTAssertTrue(
            source.contains("V4Button(title: \"Update…\", role: .normal)"),
            "the v4 update row lost its Update… button")
        XCTAssertTrue(
            source.contains("updater.updateState.headerMessage"),
            "the v4 update row no longer shares UpdateState.headerMessage with "
                + "the legacy line")
        XCTAssertTrue(
            source.contains("private var v4UpdateRow"),
            "the v4 update row was renamed or removed")
    }

    /// `UpdateState.headerMessage` is `nil` for `.unknown`/`.upToDate`
    /// (`UpdateStateTests.testUnknownRendersNothing`,
    /// `testUpToDateRendersNothing`) and the v4 row gates its entire body on
    /// that message — so proving the gate here, without re-deriving
    /// `headerMessage`'s own semantics, is what keeps this test from failing
    /// silently if a future edit puts an unconditional row under the
    /// `if let message =` instead.
    func testTheUpdateRowIsGatedOnHeaderMessage() throws {
        let source = try panelSource("FleetView.swift")
        XCTAssertTrue(
            source.contains("if let message = updater.updateState.headerMessage {"),
            "the update row no longer gates on headerMessage being non-nil, so "
                + "it would draw something for .unknown/.upToDate too")
    }

    private func panelSource(_ relative: String) throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // -> TcrBarTests
            .deletingLastPathComponent()  // -> Tests
            .deletingLastPathComponent()  // -> apps/macos
            .deletingLastPathComponent()  // -> apps
            .deletingLastPathComponent()  // -> repo root
        let file = repoRoot.appendingPathComponent("apps/macos/Sources/TcrBar/\(relative)")
        return try String(contentsOf: file, encoding: .utf8)
    }
}

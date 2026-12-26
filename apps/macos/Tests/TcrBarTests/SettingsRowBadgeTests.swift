import XCTest

@testable import TcrBarCore

/// The table gate 1 asks for: every
/// row the Settings window draws carries an applied-live / restart-to-apply /
/// read-only marking, and none of them silently falls back to "no entry means
/// live" — that fallback is exactly the review's S3 finding
/// (`docs/design/panel-tabs-review.md`), reproduced in code instead of markup.
final class SettingsRowBadgeTests: XCTestCase {

    /// Every public key `SettingsRowBadge` declares must have a timing entry.
    /// A key present without an entry is the S3 trap: a row on screen with no
    /// badge, which the mockup review found reads as "applied live" by
    /// default rather than by any actual guarantee.
    func testEveryDeclaredKeyHasATimingEntry() {
        let declaredKeys: [String] = [
            SettingsRowBadge.proxyRestart, SettingsRowBadge.startServerAtLaunch,
            SettingsRowBadge.pollInterval, SettingsRowBadge.launchAtLogin,
            SettingsRowBadge.keepAwake, SettingsRowBadge.showReadyCount,
            SettingsRowBadge.showRunningToolCount, SettingsRowBadge.cupShows,
            SettingsRowBadge.openOnTab,
            SettingsRowBadge.textSize, SettingsRowBadge.panelDensity,
            SettingsRowBadge.groupParked,
            SettingsRowBadge.groupReserved, SettingsRowBadge.groupMayServeAsControl,
            SettingsRowBadge.groupColor, SettingsRowBadge.groupMembers,
            SettingsRowBadge.switchThreshold, SettingsRowBadge.controlReserve,
            SettingsRowBadge.fableWeeklyThreshold, SettingsRowBadge.resetUrgencyTier,
            SettingsRowBadge.sessionAffinity, SettingsRowBadge.controlAccount,
            SettingsRowBadge.controlPooled, SettingsRowBadge.codexPooledUsage,
            SettingsRowBadge.claudePooledUsage, SettingsRowBadge.accountThrottle,
            SettingsRowBadge.fleetThrottle, SettingsRowBadge.pacing,
            SettingsRowBadge.usageRetentionDays, SettingsRowBadge.http1Only,
            SettingsRowBadge.checkNow, SettingsRowBadge.whatsNew,
            SettingsRowBadge.checkAutomatically, SettingsRowBadge.runningServer,
            SettingsRowBadge.installedCli, SettingsRowBadge.updatingReplacesBoth,
            SettingsRowBadge.serverCodex,
        ]
        for key in declaredKeys {
            XCTAssertNotNil(
                SettingsRowBadge.timing(for: key), "\(key) has no timing entry in the table")
        }
        // The reverse direction too: nothing in the table names a key this
        // test does not know about, so an entry added to the dictionary
        // without a matching `public static let` cannot go unreviewed.
        XCTAssertEqual(Set(declaredKeys), Set(SettingsRowBadge.timing.keys))
    }

    /// The five keys the review's S3 finding named explicitly — the LIMITS
    /// section that sat under the one section marked "restart to apply" and
    /// silently inherited nothing — are ALL `.boot`, matching
    /// `docs/configuration.md`'s "every other config field is a boot-time
    /// snapshot" and never `.live`.
    func testEveryLimitsRowIsBootTime() {
        for key in [
            SettingsRowBadge.accountThrottle, SettingsRowBadge.fleetThrottle,
            SettingsRowBadge.pacing, SettingsRowBadge.usageRetentionDays,
            SettingsRowBadge.http1Only,
        ] {
            XCTAssertEqual(SettingsRowBadge.timing(for: key), .boot)
        }
    }

    /// A key this app has no write path for at all — `GroupController` covers
    /// park, not reserve or control-eligibility — must read `.readOnly`, not
    /// `.boot`: `.boot` would imply a control this window does not offer.
    func testAKeyWithNoWritePathIsReadOnlyNotBoot() {
        XCTAssertEqual(SettingsRowBadge.timing(for: SettingsRowBadge.groupReserved), .readOnly)
        XCTAssertEqual(
            SettingsRowBadge.timing(for: SettingsRowBadge.groupMayServeAsControl), .readOnly)
    }

    /// Which pool the cup shows is a `UserDefaults` write the menu bar reads
    /// on its next draw, so it applies live.
    func testCupShowsIsLive() {
        XCTAssertEqual(SettingsRowBadge.cupShows, "menuBar.cupShows")
        XCTAssertEqual(SettingsRowBadge.timing(for: SettingsRowBadge.cupShows), .live)
    }

    func testAnUnknownKeyHasNoEntry() {
        XCTAssertNil(SettingsRowBadge.timing(for: "not.a.real.key"))
    }

    func testLabelsMatchTheMockupsTwoWordTags() {
        XCTAssertEqual(SettingsRowTiming.live.label, "applied live")
        XCTAssertEqual(SettingsRowTiming.boot.label, "restart to apply")
        XCTAssertEqual(SettingsRowTiming.readOnly.label, "read-only")
        XCTAssertEqual(SettingsRowTiming.nextLaunch.label, "next launch")
    }

    /// A TcrBar-own preference read once at launch is `.nextLaunch`, never
    /// `.boot` — `.boot` means the SERVER re-reading its own config file, and
    /// "start the server at launch" never touches that file.
    func testStartServerAtLaunchIsNextLaunchNotBoot() {
        XCTAssertEqual(
            SettingsRowBadge.timing(for: SettingsRowBadge.startServerAtLaunch), .nextLaunch)
    }

    /// Review #2: `Toggle("", isOn:)` with `.labelsHidden()` reached VoiceOver
    /// as "off, checkbox" with no accessible name. The fix gives the Toggle's
    /// label view the same string the visible `Text` beside it already draws
    /// — this constant, referenced by both call sites in `SettingsPanes.swift`
    /// — so an accessible name is spoken and the two strings cannot drift
    /// apart from each other.
    func testStartServerAtLaunchHasANonEmptyLabelForVoiceOver() {
        XCTAssertEqual(SettingsRowBadge.startServerAtLaunchLabel, "Start the server at launch")
        XCTAssertFalse(SettingsRowBadge.startServerAtLaunchLabel.isEmpty)
    }

    /// The Codex row under Server shows what the running proxy reports and offers no
    /// control, so it reads as read-only.
    func testTheCodexServerRowIsReadOnly() {
        XCTAssertEqual(SettingsRowBadge.timing(for: SettingsRowBadge.serverCodex), .readOnly)
        XCTAssertEqual(SettingsRowBadge.serverCodex, "server.codex")
    }
}

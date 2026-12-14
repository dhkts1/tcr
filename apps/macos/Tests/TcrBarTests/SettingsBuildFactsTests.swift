import XCTest

@testable import TcrBarCore

/// The settings render path never reads this Mac's bundle or disk.
///
/// `--render-settings` drew this Mac's own `tcr` path, home folder included, in
/// every Updates render, and "TcrBar (development buil…" in every sidebar,
/// because the panes read `AppBuild` and `TcrTool.resolve()` themselves. They
/// now read ``SettingsBuildFacts`` through `SettingsDependencies.buildFacts`,
/// and the harness passes ``SettingsBuildFacts/renderFixture``. These tests
/// hold all three halves: the fixture is constants, the panes read nothing
/// behind it, and the harness passes it.
final class SettingsBuildFactsTests: XCTestCase {

    func testTheRenderFixtureStatesFixedFactsAndNoHomeFolder() {
        let facts = SettingsBuildFacts.renderFixture
        XCTAssertEqual(facts.version, "1.2.32")
        XCTAssertEqual(facts.sha, "1a2b3c4")
        XCTAssertEqual(facts.cliPath(), "/usr/local/bin/tcr")
        XCTAssertFalse(facts.cliPath().hasPrefix(NSHomeDirectory()))
        XCTAssertEqual(facts.version, SettingsBuildFacts.fixtureVersion)
    }

    /// The panes may format a version (`AppBuild.label(version:sha:)` is a
    /// pure function) but never read one, and never resolve a `tcr` path.
    func testTheSettingsViewsReadBuildFactsOnlyThroughTheirDependencies() throws {
        let forbidden = [
            "AppBuild.shortVersion", "AppBuild.gitSha", "AppBuild.buildNumber",
            "AppBuild.label ??", "AppBuild.label?", "TcrTool.resolve(",
        ]
        for file in [
            "SettingsPanes.swift", "SettingsView.swift", "PeersSettingsView.swift",
            "SettingsEditableRows.swift", "ClaudeRouteSettingsRow.swift",
        ] {
            // Code only: a doc comment may name the reader it avoids.
            let source = try appSource(file)
                .split(separator: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            for read in forbidden {
                XCTAssertFalse(
                    source.contains(read),
                    "\(file) reads \(read) itself; read it through dependencies.buildFacts")
            }
        }
    }

    func testTheSettingsHarnessPassesTheRenderFixture() throws {
        let harness = try appSource("RenderSettings.swift")
        XCTAssertTrue(harness.contains("buildFacts: .renderFixture"))
        XCTAssertFalse(harness.contains("SettingsBuildFacts.live"))
        XCTAssertFalse(harness.contains("buildFacts: .live"))
    }

    private func appSource(_ file: String) throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // -> TcrBarTests
            .deletingLastPathComponent()  // -> Tests
            .deletingLastPathComponent()  // -> apps/macos
            .deletingLastPathComponent()  // -> apps
            .deletingLastPathComponent()  // -> repo root
        return try String(
            contentsOf: repoRoot.appendingPathComponent("apps/macos/Sources/TcrBar/\(file)"),
            encoding: .utf8)
    }
}

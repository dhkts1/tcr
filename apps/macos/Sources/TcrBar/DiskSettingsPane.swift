import AppKit
import SwiftUI
import TcrBarCore

/// Settings › Disk (the auto-clean mockup's A): every rule at its default, the
/// watched folders, and the tab's thresholds. The rules run in TcrBar, read at
/// each run, so every row here is live.
struct DiskSettingsPane: View {
    let dependencies: SettingsDependencies
    @ObservedObject private var engine: DiskCleaningEngine
    @ObservedObject private var settings: DiskSettings

    init(dependencies: SettingsDependencies) {
        self.dependencies = dependencies
        engine = dependencies.diskCleaning
        settings = dependencies.diskCleaning.settings
    }

    private var bounds:
        (
            idleDays: ClosedRange<Int>, mergedDays: ClosedRange<Int>, floorGB: ClosedRange<Int>,
            leftoverHours: ClosedRange<Int>, rowFloorGB: ClosedRange<Double>, maxAgeDays: ClosedRange<Int>
        )
    { DiskCleaningRules.bounds }

    var body: some View {
        Form {
            Section {
                Toggle(
                    isOn: Binding(get: { settings.rules.paused }, set: { engine.setPaused($0) })
                ) {
                    SettingsRowLabel(
                        systemImage: "pause.circle", title: "Pause all automatic cleaning",
                        detail: settings.unreadable
                            ? "Settings could not be read, so automatic cleaning is paused. Check the rules "
                                + "below, then switch this off."
                            : "Stops every rule on this page until you switch it back. "
                                + "Clean and Remove in the Disk tab still work.")
                }
                .toggleStyle(.switch)
            } header: {
                SectionHeader(title: "Automatic cleaning", timing: .live)
            }

            Section("Build output") {
                ruleRow(
                    "hammer", "Clean build output in idle worktrees",
                    "target/, .build/, .next/ and DerivedData/ in a worktree that has been idle this long, "
                        + "dirty or unmerged included: no git activity and no change at the top level or "
                        + "just inside the usual source folders. "
                        + "Source is never touched; node_modules/ and .venv/ only by hand.",
                    on: $settings.rules.cleanBuildOutput, value: $settings.rules.buildOutputIdleDays,
                    range: bounds.idleDays, unit: "days")
                Toggle(isOn: $settings.rules.alsoCheckouts) {
                    SettingsRowLabel(
                        systemImage: "folder", title: "Also clean build output in checkouts",
                        detail: "The same rule for repositories under ~/personal and ~/git. "
                            + "Their source is never touched.")
                }
                .toggleStyle(.switch)
            }

            Section("Worktrees") {
                ruleRow(
                    "arrow.triangle.branch", "Remove merged worktrees",
                    "Merged, clean and unused, idle this long (no git activity and no change at the top level or just inside the usual source folders). The "
                        + "branch is kept; the activity log keeps the command that brings the worktree back.",
                    on: $settings.rules.removeMerged, value: $settings.rules.removeMergedIdleDays,
                    range: bounds.mergedDays, unit: "days")
            }

            Section("Low disk") {
                ruleRow(
                    "externaldrive.badge.exclamationmark", "Keep this much space free",
                    "Below it (free space as Finder counts it), clean build output oldest first, shared "
                        + "target folders included, until free space is back above it, ignoring the idle days. "
                        + "A folder written in the last hour is being built and is left.",
                    on: $settings.rules.lowDiskFloor, value: $settings.rules.lowDiskFloorGB,
                    range: bounds.floorGB, unit: "GB")
            }

            Section("Leftovers") {
                ruleRow(
                    "sparkles", "Delete browser and test leftovers",
                    "Chrome, Playwright and Puppeteer profiles in the system temp folders and agent-browser "
                        + "sessions, untouched this long and owned by no live process. Never in a folder you add.",
                    on: $settings.rules.deleteLeftovers, value: $settings.rules.leftoverHours,
                    range: bounds.leftoverHours, unit: "hours")
            }

            Section {
                ForEach(neverTouched, id: \.0) { bold, rest in
                    HStack(spacing: 8) {
                        Image(systemName: "lock").foregroundStyle(Tok.inkDim)
                        Text(bold).fontWeight(.semibold) + Text(" " + rest).foregroundColor(Tok.inkDim)
                    }
                }
            } header: {
                Text("Never touched, by any rule")
            }

            Section {
                ForEach(settings.roots, id: \.path) { root in
                    HStack {
                        Image(systemName: icon(root.kind)).foregroundStyle(Tok.inkDim)
                        Text(root.path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(kindTitle(root.kind)).foregroundStyle(Tok.inkDim)
                        Button {
                            settings.roots.removeAll { $0.path == root.path }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Stop watching it: its rows and cached sizes go")
                    }
                }
                HStack {
                    Menu("Add a folder") {
                        ForEach([DiskRootKind.worktrees, .checkouts, .targets, .caches], id: \.self) { kind in
                            Button(kindTitle(kind)) { pick(kind) }
                        }
                    }
                    .fixedSize()
                    Spacer()
                    Button("Restore the standard folders") { settings.resetRoots() }
                }
            } header: {
                Text("Watched folders")
            }

            Section("Disk tab") {
                LabeledContent {
                    Stepper(
                        "\(settings.rules.rowFloorGB, specifier: "%.1f") GB",
                        value: $settings.rules.rowFloorGB, in: bounds.rowFloorGB, step: 0.5)
                } label: {
                    SettingsRowLabel(
                        systemImage: "list.bullet.indent", title: "Own row from",
                        detail:
                            "Smaller entries of a cache or temp folder fold into its \u{201c}other\u{201d} row."
                    )
                }
                LabeledContent {
                    Stepper(
                        "\(settings.rules.maxAgeDays) days", value: $settings.rules.maxAgeDays,
                        in: bounds.maxAgeDays)
                } label: {
                    SettingsRowLabel(
                        systemImage: "clock.arrow.circlepath", title: "Measure a size again after",
                        detail: "Sooner when its folder changes.")
                }
            }

            Section {
                HStack {
                    Text(status).foregroundStyle(Tok.inkDim)
                    Spacer()
                    Button("Check now") { Task { await engine.runNow() } }
                        .disabled(engine.running || settings.rules.paused)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var neverTouched: [(String, String)] {
        [
            ("Source", "a rule deletes build output, leftovers or a whole merged worktree, nothing else"),
            ("Anything with a live session inside", "a process with its cwd, program or an open file there"),
            ("Caches", "~/.cache and ~/Library/Caches are shown, never deleted"),
            ("Branches", "removing a worktree never deletes its branch"),
        ]
    }

    private var status: String {
        guard let last = engine.lastRun else { return "Runs about hourly while the Mac is idle." }
        let freed = (engine.lastResult?.done ?? []).reduce(Int64(0)) { $0 + max($1.freedMeasured ?? 0, 0) }
        let refused = engine.lastResult?.refused ?? 0
        return
            "Last check \(DiskTab.ageText(since: last, now: Date())) ago · \(DiskTab.sizeText(freed)) freed"
            + (refused > 0 ? " · \(refused) kept" : "")
    }

    private func ruleRow(
        _ symbol: String, _ title: String, _ detail: String, on: Binding<Bool>, value: Binding<Int>,
        range: ClosedRange<Int>, unit: String
    ) -> some View {
        // The switch row, then its value on a row of its own, always drawn and
        // greyed while the rule is off, so turning a rule on moves nothing.
        Group {
            Toggle(isOn: on) {
                SettingsRowLabel(systemImage: symbol, title: title, detail: detail)
            }
            .toggleStyle(.switch)
            LabeledContent("After") {
                Stepper("\(value.wrappedValue) \(unit)", value: value, in: range)
            }
            .disabled(!on.wrappedValue)
        }
    }

    private func icon(_ kind: DiskRootKind) -> String {
        switch kind {
        case .worktrees: return "arrow.triangle.branch"
        case .checkouts: return "folder"
        case .targets: return "hammer"
        case .caches: return "tray.full"
        }
    }

    private func kindTitle(_ kind: DiskRootKind) -> String {
        switch kind {
        case .worktrees: return "Worktrees"
        case .checkouts: return "Checkouts"
        case .targets: return "Build output"
        case .caches: return "Caches (shown, never deleted)"
        }
    }

    private func pick(_ kind: DiskRootKind) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.addRoot(url.path, kind: kind)
    }
}

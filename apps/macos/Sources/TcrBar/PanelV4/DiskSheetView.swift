import SwiftUI
import TcrBarCore

/// The confirm or the refusal drawn over the Disk tab (the mockup's scenes 4a
/// and 4b): over the list, which keeps its layout underneath, so opening it
/// moves nothing.
struct DiskSheetView: View {
    @ObservedObject var controller: DiskController
    let sheet: DiskSheet

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(V4.diskScrimAlpha)
                .onTapGesture { controller.sheet = nil }
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.top, V4.diskSheetPaddingTop)
            .padding(.horizontal, V4.diskSheetPaddingSide)
            .padding(.bottom, V4.diskSheetPaddingBottom)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: V4.diskSheetRadius).fill(Tok.raised))
            .overlay(
                RoundedRectangle(cornerRadius: V4.diskSheetRadius)
                    .strokeBorder(Tok.ink.opacity(V4.diskSheetBorderAlpha))
            )
            .padding(V4.diskSheetInset)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch sheet {
        case .remove(let item, let check):
            let frees = controller.freed[item.id].map { DiskTab.sizeText($0) }
            title("trash", "Remove \(item.ref.name)?", tint: Tok.spent)
            sub(
                (frees.map { "Frees \($0), measured." }
                    ?? "About \(DiskTab.sizeText(item.size ?? 0)) on disk.")
                    + " Checked just now:")
            checks(
                [
                    (true, "Merged \(check.merged ?? "")" + (check.branch.map { ", branch \($0)" } ?? "")),
                    (true, "Working tree clean: nothing uncommitted, nothing untracked outside build output"),
                    (true, "No process works in it, runs from it, or has a file, a socket or its path open"),
                    (
                        true,
                        "Git quiet in it for "
                            + DiskTab.ageText(
                                since: Date(timeIntervalSinceNow: -(check.quietFor ?? 0)), now: Date())
                            + ", and not locked"
                    ),
                ]
                    + (check.ignored.isEmpty
                        ? []
                        : [
                            (
                                false,
                                DiskRemoveCheck.ignoredText(check.ignored) + " go too: "
                                    + check.ignored.prefix(3).joined(separator: ", ")
                            )
                        ])
                    + ((check.historyOnly ?? 0) == 0
                        ? []
                        : [
                            (
                                false,
                                DiskRemoveCheck.historyOnlyText(check.historyOnly ?? 0)
                            )
                        ]))
            if let restore = check.restore { runs(restore) }
            buttons(confirm: "Remove · \(DiskTab.sizeText(item.size ?? 0))", danger: true)
        case .refused(let item, let check):
            title("lock", "\(item.ref.name) stays", tint: Tok.near)
            sub("TcrBar will not remove it. Each reason is enough:")
            checks(
                check.refusals.map { (false, $0.description) }
                    + (check.merged.map { [(true, "Merged \($0).")] } ?? []))
            buttons(confirm: nil, danger: false)
        case .clean(let item, let folders, let kept):
            let going = folders.filter { $0.1.isEmpty }
            title("sparkles", "Clean \(item.ref.name)'s build output?", tint: Tok.ink)
            sub(
                kept == nil
                    ? "Only build output; it is rebuilt on the next build. Checked just now:"
                    : "The worktree stays (\(kept?.refusals.first?.description ?? "")); its build output can go:"
            )
            checks(
                folders.map { folder, refusals in
                    let name = (folder as NSString).lastPathComponent + "/"
                    return refusals.isEmpty
                        ? (true, name + " goes") : (false, name + " stays: " + refusals[0].description)
                })
            buttons(confirm: going.isEmpty ? nil : "Clean \(going.count)", danger: false)
        case .leftovers(let item, let eligible, let staying):
            title("sparkles", "Delete \(eligible.count) \(item.ref.name)?", tint: Tok.ink)
            sub("Untouched for a day and owned by no live process. Checked just now:")
            checks(
                [(true, "\(eligible.count) go")]
                    + (staying == 0 ? [] : [(false, "\(staying) stay: in use, or touched in the last day")]))
            buttons(confirm: eligible.isEmpty ? nil : "Delete \(eligible.count)", danger: true)
        case .cacheClean(let item, let tool, let refusals):
            if refusals.isEmpty {
                title("sparkles", "Clean \(item.ref.name) with \(tool.program)?", tint: Tok.ink)
                sub("\(tool.takes) Checked just now:")
                checks([
                    (true, "\(tool.program) says this folder is its cache"),
                    (true, "\(tool.program) is not using it"),
                ])
                runs(tool.command)
                buttons(confirm: "Clean", danger: false)
            } else {
                title("lock", "\(item.ref.name) stays for now", tint: Tok.near)
                sub("TcrBar runs only \(tool.command), and not now:")
                checks(refusals.map { (false, $0.description) })
                buttons(confirm: nil, danger: false)
            }
        case .kept(let item, let kept, let refusals, let history):
            if refusals.isEmpty {
                title("tray.and.arrow.up", "\(item.ref.name) was kept aside", tint: Tok.near)
                sub("Moved aside to delete, then kept: \(kept.reason)")
                runs(kept.path)
                if history != 0 {
                    checks([
                        (
                            false,
                            history.map(DiskRemoveCheck.historyOnlyText)
                                ?? "This worktree's history could not be read: Delete may lose commits"
                        )
                    ])
                }
                // Move back is the safe way out; Delete checks everything again.
                HStack(spacing: V4.diskSheetButtonGap) {
                    Spacer(minLength: 0)
                    V4Button(title: "Cancel") { controller.sheet = nil }
                    V4Button(title: "Move back") { controller.moveBack(kept) }
                    V4Button(title: "Delete", role: .danger) { controller.confirm() }
                }
            } else {
                title("lock", "What was kept of \(item.ref.name) stays", tint: Tok.near)
                sub("Each reason is enough:")
                checks(refusals.map { (false, $0.description) })
                // A kept tombstone that cannot be deleted can still go back.
                HStack(spacing: V4.diskSheetButtonGap) {
                    Spacer(minLength: 0)
                    V4Button(title: "OK") { controller.sheet = nil }
                    V4Button(title: "Move back") { controller.moveBack(kept) }
                }
            }
        }
    }

    private func title(_ symbol: String, _ text: String, tint: Color) -> some View {
        HStack(spacing: V4.diskSheetTitleGap) {
            Image(systemName: symbol).font(.system(size: V4.diskSheetGlyph)).foregroundStyle(tint)
            Text(text).font(V4.font(V4.diskSheetTitleSize, .bold)).foregroundStyle(Tok.ink).lineLimit(1)
        }
        .padding(.bottom, V4.diskSheetTitleBottom)
    }

    private func sub(_ text: String) -> some View {
        Text(text)
            .font(V4.font(V4.diskSheetSubSize))
            .foregroundStyle(Tok.mute)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, V4.diskSheetBlockGap)
    }

    private func checks(_ lines: [(Bool, String)]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: V4.diskCheckGap) {
                    Image(systemName: line.0 ? "checkmark" : "xmark")
                        .font(.system(size: V4.diskCheckGlyph, weight: .semibold))
                        .foregroundStyle(line.0 ? Tok.ok : Tok.spent)
                        .frame(width: V4.diskCheckGlyphBox)
                    Text(line.1)
                        .font(V4.font(V4.diskCheckSize))
                        .foregroundStyle(line.0 ? Tok.dim : Tok.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, V4.diskCheckPaddingV)
            }
        }
        .padding(.bottom, V4.diskSheetBlockGap)
    }

    private func runs(_ command: String) -> some View {
        Text(command)
            .font(V4.mono(V4.diskRunsSize))
            .foregroundStyle(Tok.dim)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .padding(.vertical, V4.diskRunsPaddingV)
            .padding(.horizontal, V4.diskRunsPaddingH)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: V4.diskRunsRadius).fill(
                    Color.black.opacity(V4.diskRunsFillAlpha))
            )
            .padding(.bottom, V4.diskSheetBlockGap)
    }

    private func buttons(confirm: String?, danger: Bool) -> some View {
        HStack(spacing: V4.diskSheetButtonGap) {
            Spacer(minLength: 0)
            V4Button(title: confirm == nil ? "OK" : "Cancel") { controller.sheet = nil }
            if let confirm {
                V4Button(title: confirm, role: danger ? .danger : .normal) { controller.confirm() }
            }
        }
    }
}

/// The activity log drawn over the Disk tab (the auto-clean mockup's C): what
/// each delete freed, measured, and for a removed worktree the command that
/// brings it back.
struct DiskActivityView: View {
    @ObservedObject var controller: DiskController
    let now: Date

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(V4.diskScrimAlpha)
                .onTapGesture { controller.showingActivity = false }
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Automatic cleaning").font(V4.font(V4.diskSheetTitleSize, .bold)).foregroundStyle(
                        Tok.ink)
                    Spacer(minLength: 0)
                    Text(
                        "\(DiskTab.shortSizeText(DiskTab.weekFreed(controller.activity, now: now))) this week"
                    )
                    .font(V4.font(V4.diskSheetSubSize))
                    .foregroundStyle(Tok.mute)
                }
                .padding(.bottom, V4.diskSheetBlockGap)
                if controller.activity.isEmpty {
                    Text("Nothing deleted yet.").font(V4.font(V4.diskCheckSize)).foregroundStyle(Tok.mute)
                }
                ForEach(Array(controller.activity.prefix(V4.diskActivityShown).enumerated()), id: \.offset) {
                    _, entry in
                    line(entry)
                }
                HStack {
                    Spacer(minLength: 0)
                    V4Button(title: "Done") { controller.showingActivity = false }
                }
                .padding(.top, V4.diskSheetBlockGap)
            }
            .padding(.top, V4.diskSheetPaddingTop)
            .padding(.horizontal, V4.diskSheetPaddingSide)
            .padding(.bottom, V4.diskSheetPaddingBottom)
            .background(RoundedRectangle(cornerRadius: V4.diskSheetRadius).fill(Tok.raised))
            .overlay(
                RoundedRectangle(cornerRadius: V4.diskSheetRadius)
                    .strokeBorder(Tok.ink.opacity(V4.diskSheetBorderAlpha))
            )
            .padding(V4.diskSheetInset)
        }
    }

    private func line(_ entry: DiskActivity) -> some View {
        let name = (entry.path as NSString).lastPathComponent
        let title: String
        let symbol: String
        switch entry.action {
        case .cleanBuildOutput:
            title =
                (entry.error == nil ? "Cleaned " : "Could not clean ")
                + "\(name)/ of \(((entry.path as NSString).deletingLastPathComponent as NSString).lastPathComponent)"
            symbol = "checkmark"
        case .removeWorktree:
            title = (entry.error == nil ? "Removed" : "Could not remove") + " worktree \(name)"
            symbol = "trash"
        case .deleteLeftover:
            title = (entry.error == nil ? "Deleted " : "Could not delete ") + name
            symbol = "sparkles"
        case .cleanCache:
            title = (entry.error == nil ? "Cleaned " : "Could not clean ") + "the \(name) cache"
            symbol = "sparkles"
        }
        let failed = entry.error != nil
        return VStack(alignment: .leading, spacing: V4.diskHeadLineGap) {
            HStack(alignment: .top, spacing: V4.diskCheckGap) {
                Image(systemName: failed ? "exclamationmark.triangle" : symbol)
                    .font(.system(size: V4.diskCheckGlyph, weight: .semibold))
                    .foregroundStyle(failed ? Tok.near : Tok.ok)
                    .frame(width: V4.diskCheckGlyphBox)
                Text(title).font(V4.font(V4.diskCheckSize, .semibold)).foregroundStyle(Tok.ink).lineLimit(1)
                Spacer(minLength: 0)
                Text(entry.freedMeasured.map { DiskTab.sizeText(max($0, 0)) } ?? "")
                    .font(V4.font(V4.diskCheckSize))
                    .foregroundStyle(Tok.ink)
            }
            Text(
                "\(DiskTab.ageText(since: entry.at, now: now)) ago · "
                    + (entry.automatic ? "automatic" : "by hand") + (entry.error.map { " · \($0)" } ?? "")
            )
            .font(V4.font(V4.diskWhySize))
            .foregroundStyle(Tok.mute)
            .lineLimit(1)
            .padding(.leading, V4.diskCheckGlyphBox + V4.diskCheckGap)
            if let restore = entry.restore {
                Text(restore)
                    .font(V4.mono(V4.diskRunsSize))
                    .foregroundStyle(Tok.dim)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .padding(.vertical, V4.diskRunsPaddingV)
                    .padding(.horizontal, V4.diskRunsPaddingH)
                    .background(
                        RoundedRectangle(cornerRadius: V4.diskRunsRadius).fill(
                            Color.black.opacity(V4.diskRunsFillAlpha))
                    )
                    .padding(.leading, V4.diskCheckGlyphBox + V4.diskCheckGap)
            }
        }
        .padding(.vertical, V4.diskCheckPaddingV + V4.diskCheckPaddingV)
    }
}

/// Automatic cleaning's one status line in the Disk tab's footer box (the
/// auto-clean mockup's B, D and E): its left side names the state and opens
/// the activity log, its right side pauses or resumes. Always drawn while the
/// rules exist, so the tab is the same height in every state.
struct DiskAutoCleanLine: View {
    @ObservedObject var controller: DiskController
    @ObservedObject var settings: DiskSettings
    let now: Date

    var body: some View {
        let rules = settings.rules
        let low =
            rules.lowDiskFloor && !rules.paused
            && (controller.volume.map { $0.free < Int64(rules.lowDiskFloorGB) * 1_000_000_000 } ?? false)
        HStack(spacing: V4.sectionHeadGap) {
            Button {
                controller.showActivity()
            } label: {
                HStack(spacing: V4.sectionHeadGap) {
                    Image(
                        systemName: rules.paused
                            ? "pause" : low ? "exclamationmark.triangle" : "arrow.triangle.2.circlepath"
                    )
                    .font(.system(size: V4.footerGlyph))
                    Text(
                        DiskTab.autoCleanLine(
                            rules: rules, weekFreed: controller.weekFreed, volume: controller.volume, now: now
                        )
                    )
                    .lineLimit(1)
                }
                .foregroundStyle(low ? Tok.near : Tok.mute)
            }
            .buttonStyle(.plain)
            .help("Show what automatic cleaning did")
            Spacer(minLength: 0)
            Button(rules.paused ? "Resume" : "Pause") { settings.setPaused(!rules.paused) }
                .buttonStyle(.plain)
                .foregroundStyle(Tok.info)
                .frame(width: V4.diskAutoCleanSlot, alignment: .trailing)
        }
        .font(V4.font(V4.footerSize))
    }
}

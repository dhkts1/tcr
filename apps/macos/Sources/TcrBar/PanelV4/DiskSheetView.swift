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
                                "\(check.ignored.count) ignored files go too: "
                                    + check.ignored.prefix(3).joined(separator: ", ")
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

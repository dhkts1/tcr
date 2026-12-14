import SwiftUI

/// `.foot` — the provenance line: a 1 pt top rule, 10 pt above it, 8 pt below,
/// and 12.5 pt `mute` text with one fact on each end.
///
/// Per TAB, not global: the mockup gives the Sessions panel "proxy +
/// ~/.claude/sessions" and the Tools panel "from request bodies only · nothing
/// logged", because where a number came from is the one thing a footer can say
/// that the rows above it cannot. The pre-v4 panel repeated one identical block
/// — the action row, the server line and the danger button — on all three tabs.
struct PanelFooter<Extras: View>: View {
    let leading: String
    var leadingSystemImage: String?
    /// The hover help on the leading fact, when it should say more than the
    /// fact itself (the Accounts tab's build sha and number). `nil` repeats
    /// the fact, which is what a truncated provenance sentence needs.
    var leadingHelp: String?
    /// A small text link after the leading fact, `·`-separated: the footer
    /// mockup's option B ("TcrBar 1.1.17 · Check for updates"), the check
    /// beside the version number it would change.
    var link: PanelFooterLink?
    var trailing: String?
    /// Anything that must sit ABOVE the rule — the action row, a failure line,
    /// the not-supervised controls. The sheet puts the buttons above the rule and
    /// the text below it, which is the order the pre-v4 panel had inverted.
    @ViewBuilder var extras: () -> Extras

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            extras()
            Rectangle()
                .fill(Tok.cardLine)
                .frame(height: V4.footerRuleWidth)
                .padding(.top, V4.footerMarginTop)
            HStack(spacing: V4.footerGap) {
                HStack(spacing: V4.sectionHeadGap) {
                    if let leadingSystemImage {
                        Image(systemName: leadingSystemImage)
                            .font(.system(size: V4.footerGlyph))
                            .accessibilityHidden(true)
                    }
                    HStack(spacing: 0) {
                        Text(leading)
                            .lineLimit(1)
                            .help(leadingHelp ?? leading)
                            .accessibilityValue(leadingHelp ?? leading)
                        if let link { linkView(link) }
                    }
                }
                // The provenance sentence outranks the build id beside it. It
                // read "from request bodies only · nothing lo…" while
                // "server abc1234" drew in full and 35.5 pt of the row sat
                // empty — the panel's only privacy claim, truncated to make
                // room for nothing.
                .layoutPriority(1)
                Spacer(minLength: 0)
                if let trailing {
                    Text(trailing).lineLimit(1).fixedSize()
                }
            }
            .font(V4.font(V4.footerSize))
            .foregroundStyle(Tok.mute)
            .padding(.top, V4.footerPaddingTop)
        }
    }

    /// ` · Check for updates`: the separator at a word space each side, the
    /// way the rest of the panel's `·` lists are set, then the link.
    private func linkView(_ link: PanelFooterLink) -> some View {
        HStack(spacing: 0) {
            Text(" · ").accessibilityHidden(true)
            Button(action: link.action) {
                Text(link.title).foregroundStyle(Tok.info).lineLimit(1)
            }
            .buttonStyle(.plain)
            .help(link.help)
            .accessibilityLabel(link.title)
        }
        // The link never truncates: the version before it does first, since
        // the link is the only control on the line.
        .fixedSize()
    }
}

/// The footer line's one control: a title, its hover help and what it does.
struct PanelFooterLink {
    let title: String
    let help: String
    let action: () -> Void
}

extension PanelFooter where Extras == EmptyView {
    init(leading: String, leadingSystemImage: String? = nil, trailing: String? = nil) {
        self.init(
            leading: leading, leadingSystemImage: leadingSystemImage, trailing: trailing,
            extras: { EmptyView() })
    }
}

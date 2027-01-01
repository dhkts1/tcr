import AppKit
import SwiftUI
import TcrBarCore

/// The v4 number sheet, as Swift.
///
/// The mockup's `<style>` block, extracted here as one name per CSS declaration, at
/// 1 CSS px = 1 pt. It is the ONE file under `PanelV4/` allowed to hold a raw
/// number — `scripts/check-panel-v4.sh` fails the build if any sibling view
/// writes a literal size or reaches for a pre-v4 geometry token, because the
/// eleven adaptation rounds before this one drifted exactly that way: a 16 here,
/// an 8 there, each locally defensible and collectively a different design.
///
/// Colour is deliberately NOT restated here. `Tok` already carries the v4 sheet's
/// own role names (`Tok.cardFill`, `Tok.cardLine`, `Tok.dim`, `Tok.mute`) bound to
/// the gated palette, and a second set of hexes in this file would be a second
/// source of truth for the thing `scripts/tcrbar-palette.py` exists to gate. The
/// two exceptions below (`trend`, `info`) are roles the palette has no token for
/// and are named as such.
enum V4 {
    /// Whether the type and box tokens below shrink (Gil, 2026-09-13: "yes the
    /// right compact is better").
    ///
    /// ``PanelDensityPreference/resolved(defaults:accounts:)``, not
    /// `current() == .compact`: the shipped default is `.auto`, and against
    /// `.auto` that comparison is false — which would have quietly made
    /// Comfortable the default for every fleet, whatever its size. The
    /// resolver is the one place that decides, and it is read rather than
    /// stored: every token below is a computed `static var` re-evaluated on
    /// each draw, so the Settings picker AND a fleet that grew past the
    /// ceiling both take effect on the panel's next redraw with nothing to
    /// wire, restart or invalidate.
    static var compact: Bool { PanelDensityPreference.resolved() == .compact }

    // MARK: - Panel (`.panel`)

    /// The mockup's own `width:372px`. `Tok.panelWidth` is bound to this, so the
    /// popover, the size probe and this view cannot disagree about how wide the
    /// panel is.
    static let panelWidth: CGFloat = 372
    static let panelRadius: CGFloat = 18
    static let panelPaddingTop: CGFloat = 10
    static let panelPaddingSide: CGFloat = 10
    static let panelPaddingBottom: CGFloat = 8
    /// `border:1px solid var(--line)` with `border-top-color:rgba(255,255,255,.18)`.
    static let panelBorderWidth: CGFloat = 1
    static let panelTopEdgeAlpha: Double = 0.18

    // MARK: - Header (`.hdr`)

    static let headerPaddingTop: CGFloat = 2
    static let headerPaddingSide: CGFloat = 4
    static let headerPaddingBottom: CGFloat = 6
    /// `.gear` — a 26×26 button, radius 7, `rgba(255,255,255,.08)`, 15 pt glyph.
    static let gearSize: CGFloat = 26
    static let gearRadius: CGFloat = 7
    static let gearFillAlpha: Double = 0.08
    static let gearGlyphSize: CGFloat = 15
    /// `.hdr` puts the title and the freshness on one baseline with a gap.
    static let headerGap: CGFloat = 8

    // MARK: - Summary (`.sum`)

    static let summaryPaddingSide: CGFloat = 4
    static let summaryPaddingBottom: CGFloat = 10
    /// Under the Accounts tab's spend line, which the strip's headline
    /// follows: one block of lines, as the site's panel sets "$184 today ·
    /// cache 96%" over "Claude · 5 of 7 ready". At the full 10 pt the spend
    /// line floated on its own, 12 pt of empty row above the headline it
    /// belongs with.
    static let accountsSummaryPaddingBottom: CGFloat = 4

    // MARK: - Segmented control (`.seg` / `.tab` / `.badge`)

    static let segRadius: CGFloat = 10
    static let segPadding: CGFloat = 3
    static let segGap: CGFloat = 3
    static let segFillAlpha: Double = 0.06
    static var segMarginBottom: CGFloat { compact ? 8 : 12 }
    static var tabMinHeight: CGFloat { compact ? 28 : 32 }
    static let tabRadius: CGFloat = 8
    static let tabSelectedAlpha: Double = 0.12
    /// The selected tab's shadow, by appearance. Dark keeps the mockup's
    /// black at .4; light takes a quarter of it, since there the pill is
    /// lifted by its own near-white fill (``SegmentedTabs``) and a .4 shadow
    /// drew a dark smudge under it.
    static func tabSelectedShadowAlpha(_ scheme: ColorScheme) -> Double {
        scheme == .light ? 0.1 : 0.4
    }
    static let tabIconBox: CGFloat = 14
    static let tabIconStroke: CGFloat = 1.8
    static let tabGap: CGFloat = 6
    /// The least room between a tab's pill edge and its content, on both
    /// sides, on every tab. Without it a tab wider than its quarter of the
    /// strip ("Sessions" with a badge) drew its pill flush against the icon
    /// and the badge while "Accts" kept the leftover of its quarter as room.
    /// The badge takes no room (it is drawn over the icon), so eight
    /// insets on top of the four labels fit at every count, and
    /// `SegmentedTabsFitTests` fails if they stop fitting.
    static let tabInset: CGFloat = 4
    static let badgeRadius: CGFloat = 9
    static let badgePaddingH: CGFloat = 6
    static let badgeFillAlpha: Double = 0.14
    /// The tab's count is drawn small in place of the tab's icon, not at the
    /// mockup's inline `.badge` size beside the label: inline, every count
    /// change moved the strip, and a slot reserved for the widest count does
    /// not fit (`TabStripFit`). The icon's 14 pt box and the 6 pt gap after it
    /// are the room it has; at 8.5 pt with 2 pt of padding `99+` is about 21 pt
    /// wide and keeps a point clear of the "Sessions" pill's edge and 2.5 pt
    /// clear of its label (`SegmentedTabs.countBadge`).
    static let tabBadgeSize: CGFloat = 8.5
    static let tabBadgePaddingH: CGFloat = 2

    // MARK: - Card (`.card` / `.row`)

    static let cardRadius: CGFloat = 8
    static var cardPaddingV: CGFloat { compact ? 7 : 10 }
    static var cardPaddingH: CGFloat { compact ? 10 : 12 }
    /// `.card{margin:14px 0}` — adjacent cards collapse to one 14 pt gap.
    static var cardGap: CGFloat { compact ? 8 : 14 }
    /// Padding PLUS the border, which is what `box-sizing:border-box` charges a
    /// CSS box for and what a SwiftUI `strokeBorder` overlay does not: the
    /// overlay takes no layout at all, so a card padded by the CSS figure alone
    /// draws 2 pt shorter and 2 pt narrower than the same card in the browser.
    /// Measured on the first v4 render: 41 pt against the mockup's 43.
    static var cardInsetV: CGFloat { cardPaddingV + panelBorderWidth }
    static var cardInsetH: CGFloat { cardPaddingH + panelBorderWidth }
    /// The flex gap inside a `.row`.
    static var rowGap: CGFloat { compact ? 6 : 8 }
    /// `.sess .row{padding:2px 0}` — the ONLY `.row` in the sheet with vertical
    /// padding, and it is the session block's. A card's rows have none: their
    /// height is their line box and nothing else, which is what
    /// ``lineHeight(_:)`` supplies. Measured: padding the card's rows as well
    /// made every account card 3 pt tall per row — a parked card measured 47 pt
    /// against the mockup's 43.
    ///
    /// Flat 2 in both densities — the mockup carries no density split here,
    /// and round 1's `3 : 4` was measured against an EARLIER copy that read
    /// 4px; the current one on disk reads 2px in both the busy-session row
    /// and its subline. Round 2 also wires this into ``sessionRow(_:)`` for
    /// the first time — it was declared and never applied, so "matching" the
    /// mockup's number had no visible effect until now.
    static let sessRowPaddingV: CGFloat = 2

    // MARK: - Quota grid (`.q`)

    /// `grid-template-columns:24px 1fr 40px auto` — with the first track
    /// widened from the sheet's 24.
    ///
    /// 24 pt fits `5h` and `7d`, which is every label the mockup's card has.
    /// The Fable weekly window's label is a WORD, and at 24 pt `fable` wrapped
    /// to `fabl` / `e` and grew the row by a line — measured in
    /// `01-healthy-auto-dark.png` before this changed. One track, not two:
    /// three bars starting at three different x is the misalignment this grid
    /// exists to prevent, so the column is sized for the longest label the card
    /// can draw and every row keeps it.
    static var quotaLabelWidth: CGFloat { compact ? 32 : 34 }
    static let quotaPercentWidth: CGFloat = 40
    static let quotaGap: CGFloat = 8

    /// The reset caption's own column — FIXED, and reserved on every
    /// `QuotaRow` whether or not that row draws a caption at all (Gil,
    /// 2026-09-13: "not aligned nicely" — the caption used to be
    /// `.fixedSize()`, an auto-width column, so the bar beside it was
    /// whatever was left over: 66pt on alice's 5h row (`"in 2h 10m"`) against
    /// 94.5pt on her 7d row (`"in 3d"`), and a row with no live caption at
    /// all got the whole remainder. One bar length per card, and one across
    /// every card, needs one column width regardless of content.
    ///
    /// Sized by MEASURING every shape ``QuotaFormat/resetCaption(resetAtMs:now:)``
    /// can print, at Comfortable's 12 pt, the same way ``usageTailWidth`` was:
    /// the day tier never carries minutes (`"6d 23h"`, `"9d 23h"` — the days
    /// digit does not change the width because `duration(minutes:)` never
    /// prints more of it than fits one digit's row here), so the WIDEST shape
    /// is actually the hour tier's own ceiling, `"in 23h 59m"` at 64.0pt —
    /// wider than the day-tier example that motivated this column
    /// (`"in 4d 12h"`, 51.7pt), because a two-digit hour AND a two-digit
    /// minute both fit under the "under a day" branch. Reachable for a 7d
    /// window too: the format is a function of MINUTES REMAINING, not which
    /// window sent them, so a 7d window with under a day left prints the same
    /// hour-tier shape a 5h window does.
    static let resetCaptionWidth: CGFloat = 66

    /// The width every quota row reserves for the account's cost figure, on
    /// a card that carries one.
    ///
    /// RESERVED on every row, drawn on the first. The bar is the row's `1fr`
    /// column, so a figure that took width from one row alone left that row's
    /// bar shorter than the two below it, and equal percentages then drew
    /// unequal ink inside ONE card — the exact confusion `QuotaRow`'s own
    /// doc-comment says the full-width bar exists to remove.
    /// Sized by MEASURING the strings it carries, at Comfortable's 12 pt:
    /// `$12,345 · 120M` is 87.2 pt and `Team Standard` is 85.1 pt. It was 68,
    /// which fits `$540 · 1.5M` (66.9) and nothing else — `$1,190 · 3.1M` is
    /// 73.5 and was drawing as `$1,1…3.1M`, eliding the middle of a figure
    /// whose middle is the number.
    ///
    /// It does not grow past that. The column is a FIXED width shared by every
    /// quota row, so every point given to it comes out of BOTH bars on EVERY
    /// card: at 112 pt, for a window caption, the bar went from a measured
    /// 154 pt to 48 pt. A string too long for this column belongs on a line of
    /// its own, not in it — `QuotaTailWidthTests` is the gate that catches one
    /// before it ships.
    static let usageTailWidth: CGFloat = 88
    static var quotaMarginTop: CGFloat { compact ? 2 : 3 }
    static var barHeight: CGFloat { compact ? 6 : 7 }
    static let barRadius: CGFloat = 4
    static let barTrackAlpha: Double = 0.08
    /// The light appearance's track alpha. The mockup's `.08` is a dark-panel
    /// figure: near-black ink at 8% over the light card drew the empty part
    /// of a bar about one step off the card, so a 7%-used bar read as a lone
    /// dot. Double it on light, which puts the track at the hairline's tone.
    static let barTrackAlphaLight: Double = 0.16
    /// The empty part of a bar, in the appearance it is drawn in.
    static func barTrack(_ scheme: ColorScheme) -> Color {
        Tok.ink.opacity(scheme == .light ? barTrackAlphaLight : barTrackAlpha)
    }
    /// What an ENDED lease dims: the freshness dot beside its row, and
    /// nothing that carries a word.
    ///
    /// # Why this is no longer the whole row
    ///
    /// It was `endedRowOpacity`, applied to the entire card, and the card was
    /// measured off the rendered PNGs: the body sentence 2.25:1 light and
    /// 2.59:1 dark, `ended 09:36` 2.25:1, the `LEASE ENDED` pill 2.65:1, the
    /// row title 3.98:1, and the **Re-lend button's own label 3.83:1**. AA
    /// wants 4.5:1 for that text and 3:1 for that control. The state an
    /// operator lands in after a lease ends was the least readable card in the
    /// app, and its only way out was the least readable control on it.
    ///
    /// The word `ended` is on that card three times over: the pill, the
    /// sentence, and the label beside Re-lend. This panel's own rule is that
    /// colour is the second channel and never the first, so the meaning stays
    /// in the words at full ink and the dimming is spent on the one element
    /// that carries none.
    static let endedGlyphOpacity: Double = 0.55
    static let barMinWidth: CGFloat = 2
    /// `.bar.capped{max-width:110px}` — the BY TOOL bars only.
    static let barCappedWidth: CGFloat = 110

    // MARK: - Pill (`.pill`)

    static let pillFontSize: CGFloat = 10.5
    /// `letter-spacing:.06em` at 10.5 pt.
    static let pillTracking: CGFloat = 0.06 * 10.5
    static let pillPaddingV: CGFloat = 2
    static let pillPaddingH: CGFloat = 7
    static let pillRadius: CGFloat = 7
    static let pillBorderWidth: CGFloat = 1
    /// `.pill.ok{border-color:rgba(95,208,122,.35)}` and `.4` for the others.
    static let pillBorderAlpha: Double = 0.4
    static let pillGap: CGFloat = 6

    // MARK: - Status dot (`.dot`)

    static let dotSize: CGFloat = 8
    static let dotTrailingGap: CGFloat = 6
    /// `box-shadow:0 0 0 3px rgba(...,.18)` — a 3 pt ring, so a 14 pt halo.
    static let dotHaloWidth: CGFloat = 3
    static var dotHaloSize: CGFloat { dotSize + 2 * dotHaloWidth }

    // MARK: - Session block (`.sess`) and sparkline (`.spark`)

    static let sessMarginTop: CGFloat = 8
    static let sessMarginBottom: CGFloat = 2
    static let sessPaddingLeft: CGFloat = 10
    static let sessRuleWidth: CGFloat = 2
    /// `.spark{width:56px;height:14px}` — round 2 matched the mockup's
    /// current values; the earlier 64x18 was measured against a stale copy.
    static let sparklineWidth: CGFloat = 56
    static let sparklineHeight: CGFloat = 14
    static let sparklineStroke: CGFloat = 1.5
    /// How far the Sessions lead line ("12 sessions · ● 7 busy · …") steps
    /// down when its counts run too wide for the panel at the summary size.
    static let sessionsLeadStepDown: CGFloat = 2

    // MARK: - Section head (`.sec`)

    static var sectionHeadMarginTop: CGFloat { compact ? 8 : 12 }
    static let sectionHeadMarginSide: CGFloat = 4
    static let sectionHeadMarginBottom: CGFloat = 4
    static let sectionHeadGlyph: CGFloat = 12
    static let sectionHeadGap: CGFloat = 6
    static let sectionHeadSize: CGFloat = 11
    static let sectionHeadTracking: CGFloat = 0.1 * 11

    // MARK: - Ring (`.ring`)

    /// 28 / 3.5, not the sheet's 34 / 4 (Gil, 2026-09-13, measuring his own
    /// Tools crop: the app's ring drew 39 pt against the mockup's 32, and three
    /// rows took 200 pt where the mockup takes 150). This supersedes the
    /// extracted CSS: the mockup's own `.ring` is 34 in a row whose two text
    /// lines are taller than ours, and a ring sized from the stylesheet rather
    /// than from the row it sits in is what made the rows grow around it.
    static var ringSize: CGFloat { compact ? 24 : 28 }
    /// The ring on a Tools-tab RUNNING NOW row, which is smaller than every
    /// other ring on the panel — 22, the mockup's own
    /// `.tool .ring{width:22px}` (`docs/design/panel-tabs-mockup.html:263`),
    /// which overrides its generic `.ring{width:34px}` for exactly this row.
    ///
    /// The app's 28 came from that generic rule, measured down from 34 (Gil,
    /// 2026-09-13); the per-row override was missed. It matters now because
    /// this row grew a cpu/memory clause and a ✕: at 28 the line could not
    /// hold the session name, the figure and the trailing group together, and
    /// the name or the memory figure clipped. Six points here and two from the
    /// gap below are what pay for the text (Gil, 2026-09-14).
    static var toolRowRingSize: CGFloat { compact ? 20 : 22 }
    static let ringStroke: CGFloat = 3.5
    static let ringTrackAlpha: Double = 0.08
    /// The Bash tool's own timeout — the denominator a Claude `Bash` call's ring
    /// fills toward, and the figure the ring's help and spoken value state. It
    /// is ``ToolCall/bashTimeoutSeconds``, the figure the running list's sort
    /// and the near-timeout count read, so the three cannot drift. A codex call
    /// that carries its own timeout fills toward that instead.
    static let toolTimeoutSeconds: Double = ToolCall.bashTimeoutSeconds
    /// Inside this many seconds of ``toolTimeoutSeconds`` the ring turns `bad`
    /// and the row says how long is left (Gil, 2026-09-13: "red plus
    /// `· 20s to timeout` within 60 s of the 600 s limit").
    static let toolTimeoutWarnSeconds: Double = 60

    // MARK: - Kill (`✕`)

    /// The ✕'s hit target. 24, not the 22 pt `docs/design/tools-tab.md` calls
    /// the minimum: that document's own rule takes the ✕ to 24 because macOS'
    /// pointer minimum is 24 and this is the one DESTRUCTIVE control on the
    /// tab. A hit target smaller than the glyph's own confidence is how a
    /// mis-click kills the wrong command.
    static let killHitTarget: CGFloat = 24
    /// The slot a running Codex call's row gives the words "no Kill", where a Claude
    /// call's row draws its ✕: tcr cannot match a codex call to a process, so it offers
    /// none, and says so. The label measures 34.4 pt at the 12 pt mute size (32.0 pt at
    /// Compact's 11 pt), and this is that plus a margin: 11 pt wider than the ✕'s target,
    /// which a Codex row's name gives up.
    static let noKillWidth: CGFloat = 35
    /// The glyph inside that target. Smaller than the box on purpose: the box
    /// is what the pointer must hit, the glyph is what the eye must not be
    /// dominated by — a running row is about its command, not about the way
    /// to end it.
    static let killGlyph: CGFloat = 10

    /// The fixed column every row's trailing content occupies — the ring and
    /// its duration on Tools, the sparkline or the status on Sessions.
    ///
    /// A column sized per row from its own content is what made the durations
    /// zig-zag down the tab. Two widths, one per tab, because the widest
    /// trailing string differs: Tools prints "19,913 · median 2.1s" and Sessions
    /// prints "2 running · oldest 9m 40s". A single width wide enough for both
    /// would eat the session NAME, which is the one string on the row that has
    /// to stay readable.
    /// Tools: the ring, the gap, and the duration's own right-aligned column.
    /// Nothing wider — every point past those three is a point taken from the
    /// command the row is about, which is the string a reader is scanning.
    static var trailingColumnWidth: CGFloat { ringSize + rowGap + durationColumnWidth }
    /// The duration's own sub-column inside the Tools column, right-aligned so
    /// every duration ends at the card's content edge and the ring beside it
    /// starts at one x on every row.
    static let durationColumnWidth: CGFloat = 60
    /// A row carrying a ``ProgressRing`` is at least the ring plus the gap that
    /// keeps two rings from touching. `.row`'s own line box is 21 pt and the
    /// ring is 34, so without this the rings of consecutive rows overlap —
    /// measured at 74 px of ring inside a 68 px row.
    ///
    /// The row is its own two text lines, not the ring: a 15 pt mono line and a
    /// 12 pt mute line are 21 + 17 = 38 pt, and the 28 pt ring fits inside that
    /// with room to spare. Sizing the row from the ring instead is what put
    /// 67 pt between rows the mockup sets 56 pt apart.
    static var ringRowMinHeight: CGFloat { lineHeight(monoSize) + lineHeight(muteSize) }

    /// A command head gets TWO lines of its own, full width, before it
    /// ellipsises — `docs/design/tools-tab.md`'s own layout rule, from the
    /// "essential text truncation" guideline: the command is the
    /// distinguishing text, and cutting it at 36 characters to fit beside a
    /// ring hides the one thing that tells two calls apart.
    static let commandLineLimit = 2
    /// The count column on a TIMED OUT TODAY row. Wide enough for three
    /// digits: a day past 999 timeouts in one class is a different
    /// conversation.
    static let timeoutCountWidth: CGFloat = 26
    /// The BY TOOL footer line — 11 pt, the section-head size, because that
    /// is what it now is: a caption under the tab rather than a card in it.
    static let byToolLineSize: CGFloat = 11

    // MARK: - Group (`.grp`)

    static let groupPaddingTop: CGFloat = 12
    static let groupPaddingSide: CGFloat = 8
    static let groupPaddingBottom: CGFloat = 4
    /// `.grp.collapsed{padding-bottom:8px}`.
    static let groupPaddingBottomCollapsed: CGFloat = 8
    static let groupMarginTop: CGFloat = 20
    static let groupMarginBottom: CGFloat = 8
    static let groupRadius: CGFloat = 16
    static let groupStroke: CGFloat = 1.5
    /// `.grp .card{margin:6px 0}`.
    static let groupCardGap: CGFloat = 6
    /// The legend sits at `top:-7px; left:calc(var(--n0) + 4px)` with `--n0:10px`,
    /// and the stroke is masked out for a 9 px band behind it.
    ///
    /// The legend is NOT offset by a constant: `top:-7px` is the CSS's way of
    /// writing "centre an 11 pt line box on the 1.5 pt stroke" (a 15.4 pt line
    /// box lifted 7 pt sits 0.7 pt below the edge, i.e. centred), and a SwiftUI
    /// label whose height is its own text metrics is a different number.
    /// ``GroupBox`` lifts it by half its MEASURED height instead, which is the
    /// same intent and survives a font change; the constant put the legend
    /// 1.75 pt high on the first render.
    static let legendNotchStart: CGFloat = 10
    static let legendNotchPadding: CGFloat = 4
    static let legendMaskBand: CGFloat = 9
    /// How wide the stroke's notch is for a legend that measured `width`: the
    /// mask's `--n1`, clamped so a zero-width legend cannot ask for a negative
    /// band. Here rather than in the view because it is the sheet's geometry.
    static func legendNotchWidth(forLegendWidth width: CGFloat) -> CGFloat {
        max(0, legendNotchStart + legendNotchPadding * 2 + width - legendNotchStart)
    }

    /// How far a legend of height `height` is lifted so it sits centred on the
    /// stroke — the intent behind the CSS's `top:-7px` (see the note above).
    static func legendLift(forLegendHeight height: CGFloat) -> CGFloat {
        -height / 2
    }

    static let legendFontSize: CGFloat = 11
    static let legendTracking: CGFloat = 0.08 * 11
    /// 12, not the CSS's 11: the swatch reads as a rounded square beside an
    /// 11 pt uppercase legend and at 11 it sat visibly smaller than the cap
    /// height next to it (Gil, 2026-09-13).
    static let legendGlyph: CGFloat = 12
    static let legendGap: CGFloat = 6

    // MARK: - Button (`.btn` / `.more`)

    static let buttonRadius: CGFloat = 7
    static let buttonMinHeight: CGFloat = 28
    static let buttonPaddingV: CGFloat = 5
    static let buttonPaddingH: CGFloat = 11
    /// The border again (see ``cardInsetV``).
    static var buttonInsetV: CGFloat { buttonPaddingV + panelBorderWidth }
    static var buttonInsetH: CGFloat { buttonPaddingH + panelBorderWidth }
    static let buttonFillAlpha: Double = 0.10
    static let buttonFontSize: CGFloat = 13
    static let buttonGap: CGFloat = 8
    /// `.acts{margin-top:12px}` — the action row's own top margin, so it sits
    /// as far under the last card as the tabs sit above the list (the
    /// mockup's `.card{margin:14px 0}` already gives the card its half of
    /// that gap; this is the other half).
    static let actsMarginTop: CGFloat = 12
    /// `.btn.danger{border-color:rgba(239,107,107,.38)}`.
    static let dangerBorderAlpha: Double = 0.38
    /// `.more` — the disclosure control: full width, 12.5 pt/600, its own 6 pt
    /// top margin and a 12 pt chevron.
    static let discFontSize: CGFloat = 12.5
    static let discMarginTop: CGFloat = 6
    static let discGlyph: CGFloat = 12
    static let discRadius: CGFloat = 8
    static let discPaddingV: CGFloat = 5
    static let discPaddingH: CGFloat = 10
    static var discInsetV: CGFloat { discPaddingV + panelBorderWidth }
    static var discInsetH: CGFloat { discPaddingH + panelBorderWidth }
    /// `.aside` — "3 accounts have no sessions".
    static let asideFontSize: CGFloat = 12
    static let asidePaddingTop: CGFloat = 6

    // MARK: - Footer (`.foot`)

    static let footerMarginTop: CGFloat = 10
    static let footerPaddingTop: CGFloat = 8
    static let footerRuleWidth: CGFloat = 1
    static let footerGap: CGFloat = 10
    static let footerGlyph: CGFloat = 12

    // MARK: - Mini mesh card (`MiniMeshCard`)

    static let meshEmptyPaddingV: CGFloat = 18
    static let meshCardPadding: CGFloat = 8
    /// `pillLabel` draws inside `pill.frame`, narrowed by this on the leading
    /// and trailing edges combined so the reading and via-line never touch
    /// the pill's own rounded border.
    ///
    /// Bound to the layout's own value rather than written twice: the plate is
    /// now sized to fit its text PLUS this gap, so a second copy here could
    /// make the box and the words inside it disagree about how much room there
    /// is, which is the shape of the truncation that made every unmeasured
    /// reading print `not m…`.
    static let meshPillLabelInset: CGFloat = PeerMeshLayout.pillLabelInset
    /// The legend line under the drawing: `solid: direct · dashed: …`.
    static let meshLegendSize: CGFloat = 11.5
    static let meshLegendMarginTop: CGFloat = 6
    /// The reading list drawn above `PeerMeshLayout.maxMacsForGraph` trusted
    /// Macs: one line per Mac instead of the graph.
    static let meshReadingsGap: CGFloat = 5
    static let meshReadingsMarginTop: CGFloat = 4
    static let meshReadingNameSize: CGFloat = 12.5
    static let meshReadingTextSize: CGFloat = 12

    /// The gap between the lines of a pairing request's card: the sentence,
    /// the address, what Accept does, and the row of controls under them.
    static let knockLineGap: CGFloat = 3

    // MARK: - The six digits (`.code`, `.code span`)
    //
    // The pairing sheet's own block, as a CSS declaration per constant, the
    // same way every token above was written:
    //
    //   .code{display:flex;gap:10px;justify-content:center;margin:10px 0 2px}
    //   .code span{font:700 30px/1 "SF Mono",Menlo,monospace;letter-spacing:.06em;
    //    border:1px solid var(--line-strong);border-radius:10px;padding:10px 12px}

    static let pairCodeSize: CGFloat = 30
    static let pairCodeTracking: CGFloat = 0.06 * 30
    static let pairCodeGap: CGFloat = 10
    static let pairCodeRadius: CGFloat = 10
    static let pairCodePaddingV: CGFloat = 10
    static let pairCodePaddingH: CGFloat = 12
    static let pairCodeMarginTop: CGFloat = 10
    /// How many digits sit in one plate: two groups of three, so the eye
    /// compares `418` and `902` one group at a time. A person reading six
    /// digits off another screen reads them in groups.
    static let pairCodeGroup: Int = 3
    /// The field the OTHER Mac's digits are typed into. One plate rather than
    /// two: typing across two boxes is a worse job than reading across them,
    /// and the grouping is what the eye needs, not the keyboard.
    static let pairFieldSize: CGFloat = 22
    static let pairFieldTracking: CGFloat = 0.14 * 22
    static let pairFieldWidth: CGFloat = 150
    static let pairFieldPaddingV: CGFloat = 8
    /// The plate's own height. Derived rather than written: a
    /// `RoundedRectangle` in a `ZStack` has no intrinsic size and takes every
    /// point it is offered, which drew a 900 pt box in the first render of
    /// this sheet.
    static var pairFieldHeight: CGFloat { pairFieldSize + 2 * pairFieldPaddingV }
    static let pairFieldCaptionGap: CGFloat = 4

    // MARK: - Must switch (`.sw2.small`)

    static let switchWidth: CGFloat = 30
    static let switchHeight: CGFloat = 18
    static let switchKnobSize: CGFloat = 14
    static let switchKnobInset: CGFloat = 2

    // MARK: - Type

    static let titleSize: CGFloat = 17
    static let titleTracking: CGFloat = -0.01 * 17
    static let freshnessSize: CGFloat = 12.5
    static var summarySize: CGFloat { compact ? 13 : 15 }
    static var tabLabelSize: CGFloat { compact ? 12 : 12.5 }
    static let tabLabelTracking: CGFloat = 0.02 * 12.5
    static let badgeSize: CGFloat = 11
    static var nameSize: CGFloat { compact ? 13 : 15 }
    static let nameTracking: CGFloat = -0.005 * 15
    static var dimSize: CGFloat { compact ? 12 : 13 }
    static var muteSize: CGFloat { compact ? 11 : 12 }
    /// The cpu/memory figure on a Tools-tab running row — the mockup's own
    /// `.tool .stat{font-size:11px}`
    /// (`docs/design/panel-tabs-mockup.html:264`), a point under the `.who`
    /// text it sits beside.
    ///
    /// Not a taste choice and not a squeeze: it is the size that element is
    /// specified at, and it was missed when this row was first drawn. Measured
    /// need, with the name whole and the 22 pt ring: the line has 324.5 pt and
    /// the figure at `muteSize` wants 325.8, at this size 320.1.
    static var toolRowStatSize: CGFloat { compact ? 10 : 11 }
    static let monoSize: CGFloat = 12
    static let footerSize: CGFloat = 12.5
    /// The server sentence's slot: two lines as SwiftUI draws them at
    /// `footerSize`, 15 pt each, which is also the height of the button beside it.
    static let serverSentenceHeight: CGFloat = 30

    // MARK: - Motion

    /// `scale .96 over 120 ms` on press; `spring, damping 1.0, response 0.3` for a
    /// tab switch or an expand.
    static let pressScale: CGFloat = 0.96
    /// `.more:hover{background:rgba(255,255,255,.07)}` — and the same +.07 the
    /// sheet's other hovers are: `.btn` goes `.10` to `.17`, `.more` `0` to
    /// `.07`. Added OVER whatever fill a control already has, so one rule
    /// reproduces both rather than a hover value per control.
    static let hoverFillAlpha: Double = 0.07
    /// `transition:background-color .15s cubic-bezier(.2,0,0,1)`. Inside the
    /// sheet's `@media (prefers-reduced-motion:no-preference)` block, which is
    /// why Reduce Motion drops the transition and keeps the hover.
    static let hoverDuration: Double = 0.15

    // MARK: - The two colours the gated palette has no name for

    /// `--trend`, the sparkline stroke. Decorative: it draws a 1.5 pt line, never
    /// text, so it carries no contrast obligation and is not a palette token.
    static let trend = Color(red: 0x7f / 255, green: 0xb2 / 255, blue: 0xff / 255)
    /// `--info`, the UNMEASURED pill and the Agent bar. `Tok.unmeasured` is this
    /// role in the gated palette and is what the pill and bar actually use; this
    /// value is kept beside `trend` only so the sheet's own two extra roles are
    /// both named in one place.
    static let info = Color(red: 0x6a / 255, green: 0xa9 / 255, blue: 0xff / 255)

    // MARK: - Line boxes

    /// `body{font:15px/1.4}` — the mockup's ONE line-height, inherited by every
    /// line on the panel.
    ///
    /// This is the number eleven adaptation rounds did not have. A browser gives
    /// a 15 pt line a 21 pt box; SwiftUI gives it ~18 pt, so a transcription that
    /// gets every padding right still draws every card 3 pt per row short — and
    /// the previous round compensated by padding `.row` by 4, which the sheet
    /// only does for `.sess .row` and which then overshot in the other
    /// direction. One factor, applied to each text role's own size.
    static let lineHeightFactor: CGFloat = 1.4

    /// The line box a run of `size` pt text occupies, rounded the way a layout
    /// engine rounds it.
    static func lineHeight(_ size: CGFloat) -> CGFloat {
        (size * lineHeightFactor).rounded()
    }

    /// What to add BETWEEN two wrapped lines of `size` pt text so the pair
    /// occupies the same box the browser gives it.
    ///
    /// ``lineHeight(_:)`` alone only fixes a single line (it is a minimum on the
    /// frame); a `Text` that wraps stacks its own natural line height twice and
    /// comes out short again. The natural height is asked of the font rather
    /// than guessed at a factor, so this survives a font change and a
    /// Larger-Text setting.
    static func lineSpacing(_ size: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: size)
        let natural = font.ascender - font.descender + font.leading
        return max(0, lineHeight(size) - natural)
    }

    /// A `.card`'s `.row`: its tallest child is the 15 pt name, so the row is
    /// that name's line box. Every line INSIDE that row gets the same box —
    /// a CSS line box is set by its block's strut, not by the smallest span on
    /// it, so a 12 pt plan wrapping under a 15 pt name still occupies 21 pt.
    static var rowLineHeight: CGFloat { lineHeight(nameSize) }

    /// What a block's top margin becomes after a block whose bottom margin is `previous`:
    /// adjacent CSS margins collapse to the larger, and SwiftUI adds paddings, so the
    /// block pays only the difference.
    static func marginAfter(_ own: CGFloat, previous: CGFloat) -> CGFloat {
        max(own, previous) - previous
    }

    /// What a block's top margin becomes when it follows the segmented strip.
    ///
    /// Adjacent CSS margins COLLAPSE to the larger of the two: the strip's
    /// `margin-bottom:12` and the first card's `margin-top:14` make one 14 pt
    /// gap, not 26. SwiftUI adds paddings, which is how the first v4 render put
    /// 29 pt of nothing under the tabs against the mockup's 15.
    static func marginAfterStrip(_ own: CGFloat) -> CGFloat {
        marginAfter(own, previous: segMarginBottom)
    }

    // MARK: - One-line account rows (option H: `.slim`, `.wline`, `.bandhead`)

    /// `.slim{min-height:26px}` at 13 pt type: the name's line box plus 8. Written
    /// as that sum rather than as 26 so Comfortable's 15 pt name gets the same
    /// 8 pt of air instead of a row its own text overflows.
    static var lineRowHeight: CGFloat { lineHeight(nameSize) + lineRowAir }
    static let lineRowAir: CGFloat = 8
    /// `.wline{min-height:22px}`: a waiting line is 4 pt shorter than a live one,
    /// because it carries no bars.
    static var waitRowHeight: CGFloat { lineHeight(nameSize) + waitRowAir }
    static let waitRowAir: CGFloat = 4
    /// `.sbox{padding:2px 8px}` and `.wbox{padding:2px 10px}`.
    static let lineBoxPaddingV: CGFloat = 2
    static let liveBoxPaddingH: CGFloat = 8
    static let waitBoxPaddingH: CGFloat = 10
    /// `.sbox,.wbox{margin:0 0 8px}`. The band heading's own `margin-top:8`
    /// collapses into it, so the heading adds no top margin of its own.
    static let lineBoxMarginBottom: CGFloat = 8
    /// `.slim{gap:7px}`, `.wline{gap:8px}`, `.sc{gap:4px}`.
    static let liveLineGap: CGFloat = 7
    static let waitLineGap: CGFloat = 8
    static let lineMeterGap: CGFloat = 4
    /// `.slim .ln{width:54px}` (clipped with an ellipsis) and
    /// `.wline .ln{min-width:64px}`.
    /// The live name column is this at the least and grows to the widest name
    /// only as far as the line leaves room (``AccountLineFit``): four
    /// `member-N` names all read `mem…` at 54, which names nobody.
    static let liveNameWidth: CGFloat = 54
    static let waitNameMinWidth: CGFloat = 64
    /// `.sl{width:14px}`, `.mbar{width:32px;height:6px}`, `.mp{width:33px}`.
    /// The label and percent columns are at least these, and wide enough for
    /// "5h"/"7d" and "100%" at the panel's type size.
    static let lineLabelWidth: CGFloat = 14
    static let lineBarMaxWidth: CGFloat = 32
    static let lineBarHeight: CGFloat = 6
    static let linePercentWidth: CGFloat = 33
    /// `.dot{width:8px}`. The same disc as ``dotSize``, named for this row so
    /// a change to the Sessions dot does not resize every account.
    static let lineDotSize: CGFloat = 8
    /// `.lr{font-size:11.5px}`: half a point over the mute size at either
    /// density.
    static var lineSignalSize: CGFloat { muteSize + lineSignalStep }
    /// The room held for a live line's signal: the 56 pt option H leaves it at
    /// 372 pt. A longer signal still draws in whatever the row has left, and
    /// truncates only past that.
    static let lineSignalIdealWidth: CGFloat = 56
    static let lineSignalStep: CGFloat = 0.5
    /// The live line's tokens at this density's type sizes, for
    /// ``AccountLineFit``. Read on each draw, so a density change re-measures.
    static var lineMetrics: AccountLineFit.Metrics {
        AccountLineFit.Metrics(
            dot: lineDotSize, gap: liveLineGap, meterGap: lineMeterGap,
            labelMinWidth: lineLabelWidth, percentMinWidth: linePercentWidth,
            signalWidth: lineSignalIdealWidth, nameMinWidth: liveNameWidth,
            barMaxWidth: lineBarMaxWidth, nameSize: nameSize, labelSize: muteSize,
            percentSize: dimSize, signalSize: lineSignalSize)
    }
    /// A live line's width in the tab's own box, and a group's padding, which
    /// a line inside a group box loses on each side.
    static var lineRoom: AccountLineFit.Room {
        AccountLineFit.Room(
            looseWidth: panelWidth - 2 * panelPaddingSide - 2 * liveBoxPaddingH,
            groupInset: groupPaddingSide)
    }
    /// A closed group's one line: the box inside its padding, and ``V4Row``'s two
    /// gaps, one each side of its spacer, between the text and the pills.
    static var closedLineMetrics: ClosedGroupLine.Metrics {
        ClosedGroupLine.Metrics(
            room: panelWidth - 2 * panelPaddingSide - 2 * groupPaddingSide, textSize: dimSize,
            pillsGap: 2 * rowGap, pillGap: pillGap, pillSize: pillFontSize,
            pillTracking: pillTracking, pillPaddingH: pillPaddingH)
    }
    /// The ONE bar width for every live line in the panel (lead ruling on H1b,
    /// 2026-10-14): option H's 32, or less if a grouped line could not fit both
    /// labels and "100%" twice at this density.
    static var lineBarWidth: CGFloat { AccountLineFit.barWidth(lineRoom, lineMetrics) }
    /// The same bar, for a panel whose lines draw `labels`: a Codex window
    /// labelled by its length (`30d`) widens the label column, and the bar gives
    /// it the room. With `5h` and `7d` alone it is ``lineBarWidth``.
    static func lineBarWidth(labels: [String]) -> CGFloat {
        AccountLineFit.barWidth(lineRoom, lineMetrics, labels: labels)
    }
    /// `.slim+.slim{border-top:1px solid rgba(57,62,67,.6)}`: the hairline at
    /// 60 %, between rows only.
    static let lineDividerAlpha: Double = 0.6
    /// `.bandhead{margin:8px 4px 4px; gap:6px; font-size:11px; font-weight:700;
    /// letter-spacing:.1em}`.
    static let bandHeadPaddingH: CGFloat = 4
    static let bandHeadMarginBottom: CGFloat = 4
    static let bandHeadGap: CGFloat = 6
    static let bandHeadSize: CGFloat = 11
    static let bandHeadTracking: CGFloat = 0.1 * 11
    static let bandHeadTailTracking: CGFloat = 0.02 * 11

    // MARK: - Hover card (option H: `.hcard`, `.hov`)

    /// `.hcard{left:10px;right:10px}`: the card spans the panel less its own
    /// side padding, the width every box on the Accounts tab has.
    static var hoverCardInset: CGFloat { panelPaddingSide }
    /// `rr.bottom + 4` / `rr.top - h - 4`: the card stands 4 pt off its row.
    static let hoverCardGap: CGFloat = 4
    /// `box-shadow:0 10px 28px rgba(0,0,0,.65)`. SwiftUI's shadow radius is
    /// about half a CSS blur.
    static let hoverCardShadowRadius: CGFloat = 14
    static let hoverCardShadowY: CGFloat = 10
    /// The shadow's black, per appearance. Dark keeps option H's `.65`. Light
    /// is lighter (lead ruling on H1b, 2026-10-14: ".65 is too heavy in light
    /// mode"): on the light panel a `.65` black reads as a smudge around the
    /// card, where on the dark one it is barely darker than the panel.
    static func hoverCardShadowAlpha(_ scheme: ColorScheme) -> Double {
        scheme == .dark ? hoverCardShadowAlphaDark : hoverCardShadowAlphaLight
    }
    static let hoverCardShadowAlphaDark: Double = 0.65
    static let hoverCardShadowAlphaLight: Double = 0.25
    /// How long a leave waits before the card goes, so the pointer can cross
    /// from the row onto the card without the card vanishing under it.
    static let hoverCardGraceSeconds: Double = 0.15

    // MARK: - The strip over the Accounts tab (option H: `.hsum`, `.hstrip`, `.hseg`)

    /// `.hsum.htop{margin:0 4px 8px}`. The bottom is the tab bar's own
    /// ``segMarginBottom`` (8 at Compact, as the frame draws it), so the first
    /// block of the list collapses into it through ``marginAfterStrip(_:)``
    /// exactly as it collapsed into the tab bar before the strip came between.
    static let stripPaddingSide: CGFloat = 4
    static var stripMarginBottom: CGFloat { segMarginBottom }
    /// `.hsum .hl:first-child{font-size:13.5px}`: half a point over the
    /// summary size at either density.
    static var stripHeadlineSize: CGFloat { summarySize + stripHeadlineStep }
    static let stripHeadlineStep: CGFloat = 0.5
    /// `.hl{gap:6px}`.
    static let stripHeadlineGap: CGFloat = 6
    /// `.hstrip{gap:2px;height:14px;margin:5px 0 5px}`, `.hseg{border-radius:3px}`.
    static let stripHeight: CGFloat = 14
    static let stripGap: CGFloat = 2
    /// The break between the Claude and the Codex segments, in a fleet holding both. No mockup
    /// draws two pools: three ``stripGap``s read as a break at any segment width.
    static let stripPoolGap: CGFloat = 6
    /// The spacer drawn at that break: the segment row's own ``stripGap`` already sits on each side.
    static var stripPoolSpacer: CGFloat { stripPoolGap - 2 * stripGap }
    static let stripMarginV: CGFloat = 5
    static let stripSegmentRadius: CGFloat = 3
    /// `.hseg.spent{background:rgba(234,90,86,.55)}`, `.hseg.off{background:
    /// rgba(148,146,141,.3)}`: the whole segment washed, no fill.
    static let stripSpentAlpha: Double = 0.55
    static let stripOffAlpha: Double = 0.3
    /// The light appearance's: `mute` at .3 over the light panel landed about
    /// one step off it, so a parked account's segment read as a gap in the
    /// strip rather than a grey cell.
    static let stripOffAlphaLight: Double = 0.5
    /// A live segment's outline, in its own tone: the empty part stays the
    /// neutral bar track (``barTrack(_:)``) and the cell is ringed in amber,
    /// green or red, so an account near its limit (94% used, 6% room) reads
    /// as an amber cell that is nearly empty.
    ///
    /// Not a tinted track, which this replaced: amber washed over the dark
    /// panel mixes to olive at any alpha (0.22, then 0.32, both judged on
    /// scene 02 at full size), and the cell read as a dim khaki block beside
    /// its green neighbours. The outline is drawn under the fill, so it rings
    /// only the empty part and a full segment shows none of it.
    static let stripRoomEdgeAlpha: Double = 0.75
    static let stripRoomEdgeWidth: CGFloat = 1
    /// The least fill a live segment with any room left draws: 3 pt of 14.
    /// Exact to the pixel, 6% room is 0.8 pt, a line along the cell's foot
    /// that reads as a stray border rather than a level. A segment with no
    /// room at all still draws none.
    static let stripMinFill: CGFloat = 3
    /// A live segment's fill height for `room` (0 to 1).
    static func stripFillHeight(room: Double) -> CGFloat {
        guard room > 0 else { return 0 }
        return max(stripMinFill, stripHeight * room)
    }
    /// `.hseg.on{box-shadow:0 0 0 2px var(--ink)}`: a 2 pt ring OUTSIDE the
    /// segment, drawn as an overlay so pointing at one changes no size.
    static let stripRingWidth: CGFloat = 2

    // MARK: - Peers tab literals

    /// The width of the frame around the row's "more" ellipsis glyph
    /// (`PeersTabV4.rowMenuLabel`); the height is ``PeersTabV4/hitTarget``.
    static let rowMenuIconWidth: CGFloat = 16

    /// The gap above `PeersTabV4.limitedLine`, the "12 shown, 3 more not
    /// shown" footer under a capped list.
    static let limitedLineTopMargin: CGFloat = 2

    /// `PeersTabV4.yesBlock`, the card explaining what pressing yes does:
    /// its own vertical and horizontal padding, and the margin that sits it
    /// under the sentence above.
    static let yesBlockPaddingV: CGFloat = 5
    static let yesBlockPaddingH: CGFloat = 8
    static let yesBlockMarginTop: CGFloat = 6

    /// A tinted surface: its wash over the fill under it, and its border.
    ///
    /// The pair `PeersTabV4.yesBlock` has always drawn at, written here rather
    /// than at each site so a card that wears a colour and a block that wears
    /// one cannot drift into two strengths of the same idea. Nothing new
    /// entered the panel with ``V4Card``'s accent: these are that block's own
    /// two numbers, lifted.
    static let accentWashAlpha: Double = 0.07
    static let accentLineAlpha: Double = 0.35

    /// The gap between `PeerSwitch`'s track and its knob circle.
    static let peerSwitchKnobInset: CGFloat = 2

    // MARK: - Derived helpers

    /// `font-variant-numeric:tabular-nums` is set on `.panel`, so every number on
    /// this panel is tabular. Applied through one helper rather than remembered
    /// at forty call sites.
    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }

    static func mono(_ size: CGFloat) -> Font {
        .system(size: size, design: .monospaced).monospacedDigit()
    }

    /// A group's identity colour, as SwiftUI. Never a status hue — the sheet is
    /// explicit that group identity is "outline + legend only".
    static func groupColor(_ rgb: GroupTagColor.RGB) -> Color {
        Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}

// MARK: - Disk tab (`docs/design/disk-tab-mockup.html`, the "Disk tab" block)

extension V4 {
    // `.head{height:44px;gap:2px 10px;margin:0 4px 8px}`, `span{gap:8px}`
    static let diskHeadHeight: CGFloat = 44
    static let diskHeadGap: CGFloat = 8
    static let diskHeadLineGap: CGFloat = 1
    static let diskHeadMarginSide: CGFloat = 4
    static let diskHeadMarginBottom: CGFloat = 8
    // `.big{font-size:24px;font-weight:700;min-width:7.2ch}`: 7.2ch is "999.9 GB" at 24 pt bold
    static let diskBigSize: CGFloat = 24
    static let diskBigMinWidth: CGFloat = 118
    // `.head .lab{font-size:12.5px}`, `.lab small{11.5px}`, `.free{12px}`
    static let diskLabSize: CGFloat = 12.5
    static let diskLabSmallSize: CGFloat = 11.5
    static let diskFreeSize: CGFloat = 12

    // `.dbar{height:8px;border-radius:4px;background:rgba(255,255,255,.08);margin:0 4px 8px}`,
    // `.dbar.prog{background:rgba(106,169,255,.12)}`
    static let diskBarHeight: CGFloat = 8
    static let diskBarRadius: CGFloat = 4
    static let diskBarTrackAlpha: Double = 0.08
    static let diskBarProgressTrackAlpha: Double = 0.12

    // `.roots{grid-template-columns:48px repeat(4,1fr);gap:3px;background:rgba(255,255,255,.06);
    // border-radius:10px;padding:3px;margin:0 0 10px}`
    static let diskRootsGap: CGFloat = 3
    static let diskRootsPadding: CGFloat = 3
    static let diskRootsRadius: CGFloat = 10
    static let diskRootsFillAlpha: Double = 0.06
    static let diskRootsMarginBottom: CGFloat = 10
    static let diskRootAllWidth: CGFloat = 48
    // `.root{border-radius:7px;min-height:36px;gap:1px}`, `[aria-pressed]{background:rgba(255,255,255,.12)}`
    static let diskRootRadius: CGFloat = 7
    static let diskRootHeight: CGFloat = 36
    static let diskRootLineGap: CGFloat = 1
    static let diskRootSelectedAlpha: Double = 0.12
    // `.root .rn{font-size:11px;font-weight:600;gap:4px}`, `.rn i{7px;border-radius:2px}`, `.rs{10.5px}`
    static let diskRootNameSize: CGFloat = 11
    static let diskRootNameGap: CGFloat = 4
    static let diskRootSizeSize: CGFloat = 10.5
    static let diskSwatch: CGFloat = 7
    static let diskSwatchRadius: CGFloat = 2

    // `.list{padding:2px 10px}` inside its `.card` (8px top and bottom)
    static let diskListPaddingSide: CGFloat = 10
    static let diskListPaddingV: CGFloat = 8
    // `.colh{grid-template-columns:1fr 62px 34px 60px;gap:8px;padding:2px 0 4px;font-size:10.5px;
    // font-weight:700;letter-spacing:.08em}`: size "999.9 GB" 62, age "11mo" 34, action "Remove" 60
    static let diskColumnGap: CGFloat = 8
    static let diskSizeColumn: CGFloat = 62
    static let diskAgeColumn: CGFloat = 34
    static let diskActionColumn: CGFloat = 60
    static let diskColumnHeadSize: CGFloat = 10.5
    static let diskColumnHeadTracking: CGFloat = 0.8
    static let diskColumnHeadPaddingBottom: CGFloat = 4

    // `.it{padding:6px 0 7px}`: a closed row is 6 + 24 + 3 + 17 + 4 + 2 + 6, so
    // the viewport is eight rows to the point.
    static let diskRowPaddingV: CGFloat = 6
    static let diskRowHeight: CGFloat = 62
    static let diskRowsShown = 8
    // `.act{height:24px}`
    static let diskActionHeight: CGFloat = 24
    // `.nm{gap:6px}`, `.nm span{font-size:13.5px;font-weight:600}`, `.sz{13px}`, `.age{12px}`
    static let diskNameGap: CGFloat = 6
    static let diskNameSize: CGFloat = 13.5
    static let diskSizeTextSize: CGFloat = 13
    static let diskAgeSize: CGFloat = 12
    // `.l2{gap:5px;margin:3px 0 0 13px;height:17px}`, `.l2 .why{font-size:11.5px}`
    static let diskIndent: CGFloat = 13
    static let diskLine2Top: CGFloat = 3
    static let diskLine2Height: CGFloat = 17
    static let diskLine2Gap: CGFloat = 5
    static let diskWhySize: CGFloat = 11.5
    // `.fill{height:2px;margin:4px 0 0 13px;background:rgba(255,255,255,.05)}`, `.fill i{opacity:.75}`
    static let diskFillHeight: CGFloat = 2
    static let diskFillTop: CGFloat = 4
    static let diskFillAlpha: Double = 0.75
    static let diskFillTrackAlpha: Double = 0.05
    // `.it.open{background:rgba(255,255,255,.035)}`
    static let diskOpenAlpha: Double = 0.035
    // `.skel{height:9px;border-radius:3px;background:rgba(255,255,255,.10)}`, `.sz .skel{width:44px}`
    static let diskSkeletonWidth: CGFloat = 44
    static let diskSkeletonHeight: CGFloat = 9
    static let diskSkeletonRadius: CGFloat = 3
    static let diskSkeletonAlpha: Double = 0.10

    // `.more{min-height:28px;gap:6px;margin-top:6px;border-radius:8px;font-size:12.5px}`
    static let diskMoreHeight: CGFloat = 28
    static let diskMoreGap: CGFloat = 6
    static let diskMoreTop: CGFloat = 6
    static let diskMoreRadius: CGFloat = 8
    static let diskMoreSize: CGFloat = 12.5
    static let diskMoreGlyph: CGFloat = 10

    // `.inside{margin:8px 0 0 13px;grid-template-columns:1fr 92px 62px;gap:5px 8px;font-size:12.5px}`,
    // `.inside .k code{11.5px}`, `.k small{11px}`, `.inside .bar{height:5px}`
    static let diskInsideTop: CGFloat = 8
    static let diskInsideGap: CGFloat = 5
    static let diskInsideBarWidth: CGFloat = 92
    static let diskInsideBarHeight: CGFloat = 5
    static let diskInsideBarRadius: CGFloat = 2
    static let diskInsideTrackAlpha: Double = 0.08
    static let diskInsideKeySize: CGFloat = 11.5
    static let diskInsideDetailSize: CGFloat = 11
    static let diskInsideValueSize: CGFloat = 12.5
    // `.facts{font-size:11.5px}`, `.rowacts{gap:6px}`
    static let diskFactsSize: CGFloat = 11.5
    static let diskRowActionsGap: CGFloat = 6

    // `.chip{font-size:9.5px;font-weight:700;letter-spacing:.06em;padding:1px 5px;border-radius:5px;
    // line-height:13px}`, `.chip.pend{border-style:dashed}`
    static let diskChipSize: CGFloat = 9.5
    static let diskChipTracking: CGFloat = 0.6
    static let diskChipPaddingH: CGFloat = 5
    static let diskChipHeight: CGFloat = 15
    static let diskChipRadius: CGFloat = 5
    static let diskChipBorder: CGFloat = 1
    static let diskChipDash: CGFloat = 2
}

extension V4 {
    // `.act{height:24px;border-radius:6px;font-size:11.5px;font-weight:600;background:rgba(255,255,255,.07)}`
    static let diskActionSize: CGFloat = 11.5
    static let diskActionRadius: CGFloat = 6
    static let diskActionFillAlpha: Double = 0.07

    // `.scrim{background:rgba(8,8,10,.55)}`, `.sheet{left:10px;right:10px;bottom:10px;
    // border-radius:12px;padding:14px 14px 12px;border:1px solid rgba(255,255,255,.16)}`
    static let diskScrimAlpha: Double = 0.55
    static let diskSheetInset: CGFloat = 10
    static let diskSheetRadius: CGFloat = 12
    static let diskSheetPaddingTop: CGFloat = 14
    static let diskSheetPaddingSide: CGFloat = 14
    static let diskSheetPaddingBottom: CGFloat = 12
    static let diskSheetBorderAlpha: Double = 0.16
    // `.sheet h4{font-size:15px;font-weight:700;gap:8px;margin:0 0 2px}`, `h4 svg{16px}`
    static let diskSheetTitleSize: CGFloat = 15
    static let diskSheetTitleGap: CGFloat = 8
    static let diskSheetGlyph: CGFloat = 16
    static let diskSheetTitleBottom: CGFloat = 2
    // `.sub2{font-size:12px;margin:0 0 10px}`
    static let diskSheetSubSize: CGFloat = 12
    static let diskSheetBlockGap: CGFloat = 10
    // `.checks{font-size:12.5px}`, `li{grid-template-columns:16px 1fr;gap:6px;padding:2px 0}`, `svg{13px}`
    static let diskCheckSize: CGFloat = 12.5
    static let diskCheckGlyphBox: CGFloat = 16
    static let diskCheckGlyph: CGFloat = 13
    static let diskCheckGap: CGFloat = 6
    static let diskCheckPaddingV: CGFloat = 2
    // `.runs{font:11.5px "SF Mono";background:rgba(0,0,0,.25);border-radius:6px;padding:6px 8px}`
    static let diskRunsSize: CGFloat = 11.5
    static let diskRunsRadius: CGFloat = 6
    static let diskRunsPaddingV: CGFloat = 6
    static let diskRunsPaddingH: CGFloat = 8
    static let diskRunsFillAlpha: Double = 0.25
    // `.sheet .btns{gap:8px}`
    static let diskSheetButtonGap: CGFloat = 8
}

extension V4 {
    // The activity log over the tab: its newest lines, the rest a scroll away in the log file.
    static let diskActivityShown = 8
}

extension V4 {
    // `.autoline .slot{width:74px;text-align:right}`: sized from the widest thing it holds ("next 59 min").
    static let diskAutoCleanSlot: CGFloat = 74
}

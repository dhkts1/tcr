import SwiftUI
import TcrBarCore

/// One account, as the mockup's Accounts panel draws it.
///
/// Two shapes, both cards — the group members are NOT bare rows. Measured, the
/// mockup gives each member a card: `rgba(255,255,255,.045)`, radius 8, ~42 pt
/// tall, 6 pt apart, inset inside the group's 8 pt padding. The pre-v4 panel drew
/// them as unfilled 29 pt rows whose text started flush against the group stroke.
///
///  - `.full`: name, pills and plan on one line, then one `.q` row per quota
///    window.
///  - `.compact`: the same one-line name row, and the state pill. What a card
///    inside a group draws, where the group's own legend already carries the
///    context a second line would repeat.
///
/// The trailing slot carries the account's own controls — the actions menu, and
/// `Re-login…` on a broken card. They used to be reachable by right-click ALONE
/// (`.contextMenu` was the card's only interaction), so every per-account
/// action — Re-login, Enable/Disable, Use as Control Account, Copy Access
/// Token, Mint Long-Lived Token, Delete Account, Remove from group, two of them
/// destructive — was unreachable from a keyboard, and a card reading NEEDS
/// RE-LOGIN offered no visible way to repair itself. The context menu stays as
/// the second route.
///
/// The pills are outlined, never filled, and the state pill agrees with the bars
/// below it: both are computed from the same ``FleetTally/Kind`` classifier, so a
/// card can no longer read OK over a 98 % bar.
struct AccountCard<Actions: View>: View {
    enum Shape {
        case full
        case compact
    }

    let account: Account
    var shape: Shape = .full
    let now: Date
    /// True when this account is the identity-bound control account
    /// (`tcr control --show`) — every quota figure the fleet draws is measured
    /// through it. Drawn as the card's own `CONTROL` pill rather than a
    /// standalone line above the tab: the pre-v4 line stated the fact once for
    /// the whole panel and required a reader to hold "which account" in their
    /// head while scanning the cards below it (review's card-pill ask).
    var isControl: Bool = false
    /// True in a fleet that also holds Codex accounts: the card's spoken label
    /// then says which provider a Claude account serves. A Codex card says so
    /// whatever this is, and a Claude-only fleet passes `false` and hears what
    /// it always did (``Account/cardSummaryLabel(now:isControl:namesProvider:)``).
    var namesProvider: Bool = false
    /// The Macs drawing on this account, from `tcr peer ls --json`'s `lentTo`
    ///, the LENDER's own file, so the line costs no wire call and says
    /// nothing a peer told us.
    ///
    /// Empty on an account inside no lease, which draws no line at all: that
    /// absence is how an operator tells the two states apart at a glance
    /// (decision row 13, and the mockup's scene 64 ledger).
    var lentTo: [PeerLentToEntry] = []
    /// Opens that Mac's sheet in Settings > Peers. The card's job is to say
    /// THAT the account is lent; how much is the sheet's.
    var onOpenLender: (String) -> Void = { _ in }
    /// Where this account's requests leave from, or `nil` when nothing
    /// reported it, which draws no row at all.
    ///
    /// Absent is the state every `tcr` in this tree is in: no read carries the
    /// account's `egress` keys yet. A picker defaulting to "This Mac" would be
    /// this panel asserting where traffic leaves, which is the one claim this
    /// control exists to make honestly.
    var exit: AccountExit? = nil
    /// The trusted Macs the picker may name.
    var exitPeers: [String] = []
    /// See ``AccountExitRow/peerRows``.
    var exitPeerRows: [PeerListDocument.PeerEntry] = []
    /// Still controls instead of a `Menu`, for `--render-states`.
    var snapshotMode: Bool = false
    var onChooseExit: (AccountExit.Route) -> Void = { _ in }
    var onToggleExitMust: (Bool) -> Void = { _ in }
    /// Lit from the strip (``V4Card/lit``): only a kept-open card is.
    var lit: Bool = false
    /// What the reset row's button does, or `nil` where nothing wires it (a
    /// render's bare card), which draws the button disabled so the row keeps its
    /// shape. See ``CardResetAction``.
    var reset: CardResetAction? = nil
    /// The re-login ``SignInAgainLink`` starts, on an account whose login ends soon.
    var onSignIn: () -> Void = {}
    /// The card's visible per-account controls — the actions menu, and the
    /// re-login button on a broken account. A closure so ``AccountCard`` stays
    /// free of the controllers those controls are wired to: they are built from
    /// the ONE definition in `AccountRow`, and a second copy for the v4 card
    /// would be a second thing to keep in step with `tcr`'s subcommands.
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        V4Card(lit: lit) {
            HStack(spacing: V4.pillGap) {
                // The informational half of the header is ONE accessibility
                // element. VoiceOver walked roughly eight stops per card before
                // this — name, each pill, the plan line, each bar — to reach a
                // card that, being a `.contain` container with no label of its
                // own, could not be focused or summarised at any of them.
                V4Row {
                    nameRow
                } trailing: {
                    HStack(spacing: V4.pillGap) {
                        // Drawn first: a designation, read before either state
                        // word, the same order ``cardSummaryLabel`` speaks it.
                        if isControl {
                            V4Pill(
                                text: "Control",
                                help: "Every quota figure on this panel is measured through "
                                    + "\(account.name).")
                        }
                        if let rotation = rotationPillText {
                            V4Pill(text: rotation, help: account.rotationHelp)
                        }
                        // Not drawn while the waiting pill below is showing:
                        // a card whose exit Mac is down must not also read
                        // green OK at a glance.
                        if exitWaitingPillText == nil {
                            V4Pill(text: statePillText, role: statePillRole, help: stateHelpText)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                // The actions sit OUTSIDE that element, so they stay their own
                // focusable children. Combining them in would have made the
                // card one stop and taken every per-account action with it.
                actions()
            }
            // An account must-locked to a down exit Mac must not read as
            // healthy on OK's word alone. Putting a third badge in the
            // header row beside OK, at the panel's real 372 pt width
            // (`V4.panelWidth`), crowds the account's own name off the row
            // entirely (`alice @example.com` clipped to `... M...`). Its own
            // line, right aligned under the header, keeps the pill the first
            // thing read after the name without taking the name's place.
            if let waiting = exitWaitingPillText {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    V4Pill(text: waiting, role: .warn, help: exitWaitingPillHelp)
                }
            }
            // What the account may use beyond its plan: the Cyber Verification Program and
            // the Mythos models. Its own line for the reason the waiting pill has one: the
            // header has no room for a third badge. Drawn only when there is something to
            // say, so the fleet's ordinary cards keep their height.
            if !accessPills.isEmpty {
                HStack(spacing: V4.pillGap) {
                    Spacer(minLength: 0)
                    ForEach(accessPills, id: \.text) { pill in
                        V4Pill(text: pill.text, role: pill.role, help: pill.help)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            // One row per window in BOTH shapes, which is what the comment
            // here has claimed since #248 while the code drew them in one.
            // `if shape == .full` read as if it were the density switch it
            // sits beside in every other token (`V4.compact`), but
            // ``Shape/compact`` means something else entirely: a card inside a
            // group box. So every grouped account drew its name, its pills and
            // NOTHING ELSE — no 5h, no 7d, no model-scoped window — while the
            // router was rotating on exactly those numbers. Seven of Gil's
            // eighteen accounts are in a group (Gil, 2026-09-13: "why i dont
            // see any fable?").
            //
            // Compact used to fold these onto a single dense line (the fix for
            // a measured +42 pt over its own two-row card) — Gil saw that line
            // and preferred readable bars, so it draws the same rows, just at
            // Compact's own tighter density tokens (`V4.quotaLabelWidth`,
            // `V4.quotaMarginTop`, `V4.barHeight`).
            VStack(alignment: .leading, spacing: 0) {
                // ``Account/cardRows``: one row per window, plus, on a
                // one-window Claude card with a Fable reading (Ultra), a row
                // with no bar that carries the Fable figure in the tail column.
                ForEach(Array(account.cardRows.enumerated()), id: \.offset) { _, row in
                    if let window = row.window.map(quotaWindow) {
                        QuotaRow(
                            label: window.label, value: window.value, tint: window.tint,
                            resetAtMs: window.resetAtMs, now: now,
                            trailing: trailingText(row.tail, window),
                            trailingReserved: trailingReserved,
                            trailingHelp: trailingHelp(row.tail, window),
                            trailingTint: trailingTint(row.tail),
                            barHelp: window.window == .sevenDay
                                ? ResetRowFacts.unknownNote(account) : nil)
                    } else {
                        QuotaTailRow(
                            trailing: rowTail(row.tail),
                            trailingHelp: trailingHelp(row.tail),
                            trailingTint: trailingTint(row.tail),
                            spoken: row.tail == .fable
                                ? account.fableWeeklySpokenLabel(now: now) : nil)
                    }
                }
                // A Codex plan that reports no usage window draws no row, and this
                // one line in its place says so, with its credits. `nil` on every
                // other card, Claude cards included, which draw nothing here.
                if let line = CodexCardFacts.noWindowsLine(account) {
                    Text(line.text)
                        .font(V4.font(V4.muteSize))
                        .foregroundStyle(Tok.mute)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(minHeight: V4.lineHeight(V4.muteSize), alignment: .leading)
                        .padding(.top, V4.quotaMarginTop)
                        .help(line.help)
                }
            }
            .frame(
                minHeight: CGFloat(CodexCardFacts.reservedQuotaRows(account))
                    * (V4.lineHeight(V4.dimSize) + V4.quotaMarginTop),
                alignment: .topLeading)
            // Option B's one line (Gil, 2026-11-16): the banked resets, the first
            // use-by, and a small Reset button. Drawn only for an account
            // holding at least one, so every other card keeps its height.
            if let resets = ResetRowFacts.row(account) {
                CardResetRow(row: resets, action: reset, snapshotMode: snapshotMode)
            }
            // A Codex request always leaves from this Mac, so a Codex card draws
            // no lease line, and in place of the exit picker one statement of
            // where its requests leave from (``AccountExit/statement(for:exit:)``).
            if account.availableActions.contains(.lentToLine) {
                if let line = PeerLease.lentToLine(lentTo) {
                    lentLine(line)
                }
            }
            if let exit {
                if let statement = AccountExit.statement(for: account, exit: exit) {
                    AccountExitStatement(text: statement)
                } else {
                    AccountExitRow(
                        account: account.name, exit: exit, peers: exitPeers,
                        peerRows: exitPeerRows,
                        snapshotMode: snapshotMode, onChoose: onChooseExit,
                        onToggleMust: onToggleExitMust)
                }
            }
        }
        // `.contain` WITH a label. Without one the container has no accessible
        // name, so it cannot take focus and a user arriving at the card is told
        // nothing about which account they have arrived at.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            account.cardSummaryLabel(now: now, isControl: isControl, namesProvider: namesProvider))
    }

    /// Decision row 13's line, under the meters: who is drawing on this
    /// account.
    ///
    /// **A control as well as a readout.** Pressing it opens the first named
    /// Mac's sheet, where the amounts and the Revoke live, which is the
    /// mockup's own behaviour for scene 64 and the reason this is a `Button`
    /// and not a `Text`. The chevron is what says so.
    ///
    /// It wears the reserved plaintext hue, because being inside a lease means
    /// another Mac may spend this account's allowance and read what it sends.
    /// The hue is a second channel: the sentence carries the meaning.
    private func lentLine(_ line: String) -> some View {
        Button {
            guard let first = lentTo.first?.peer else { return }
            onOpenLender(first)
        } label: {
            HStack(spacing: V4.pillGap) {
                Text(line)
                    .font(V4.font(V4.muteSize))
                    .foregroundStyle(Tok.unknown)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: V4.muteSize - 1, weight: .semibold))
                    .foregroundStyle(Tok.mute)
            }
            .padding(.top, V4.quotaMarginTop)
        }
        .buttonStyle(.plain)
        .help(
            "Another Mac may spend this account's allowance and reads what it sends. Opens "
                + "that Mac's sheet in Settings > Peers, where the amount and Revoke are."
        )
        .accessibilityLabel("\(line). Opens that Mac's settings sheet.")
    }

    /// Three pieces, ONE line, in BOTH shapes (`.name.acct` in the mockup):
    /// the local part at the name's usual weight, `@domain` at medium weight
    /// in ``Tok/dim`` — the ONLY piece allowed to truncate — then the plan in
    /// `mute`, never truncated. Split at the first `@`; ``Account/name`` may
    /// lack one, in which case the whole string is the local part and there
    /// is no domain span at all.
    ///
    /// Round 1 gave `.compact` a `ViewThatFits` that wrapped the plan onto a
    /// second line when the pair did not fit — that is what the mockup's own
    /// `henry1@example.com` / `Team Standard` two-line card shows, because
    /// round 1 did not restructure those two rows. Round 2 does: the card
    /// never grows a line for the plan, in either shape.
    ///
    /// WHICH piece gives way was decided on a render on 2026-09-13, the domain
    /// first and the plan never, and reopened by the owner on 2026-09-20 asking
    /// for the name's room back.
    ///
    /// The plan is now drawn whole or not at all: ``drawnPlanName`` measures
    /// the row before it is laid out, and a plan that cannot fit beside a
    /// handle at its floor is left off rather than cut down. The plan gave way
    /// by truncating for one commit in between, which on a grouped card drew
    /// `T` and taught a reader nothing about whether the plan was Team 5x or
    /// Team Standard.
    ///
    /// So the order, top to bottom, is the name, then the plan, then the
    /// handle. The name is the only piece that says WHICH account this card is;
    /// the handle is usually the same domain twice over, and half of one still
    /// reads as a domain.
    @ViewBuilder
    private var nameRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: V4.tabGap) {
            // NONE of these three takes `.fixedSize()`: that forces a view
            // to its ideal width regardless of what the row can actually
            // give it, which is the opposite of "never truncated": measured
            // on `01g-widest-row`, it overflowed the row's whole HStack and
            // corrupted the layout above it. `layoutPriority` is what orders
            // the three instead: `HStack` asks the lowest priority to shrink
            // first, so the handle gives way, then the plan, and the name
            // last.
            Text(localPart)
                .font(V4.font(V4.nameSize, .semibold))
                .tracking(V4.nameTracking)
                .foregroundStyle(Tok.ink)
                .lineLimit(1)
                .layoutPriority(1)
            if let domain, signInAgain.map({ fits($0, beside: domain) }) ?? true {
                Text(domain)
                    .font(V4.font(V4.nameSize, .medium))
                    .foregroundStyle(Tok.dim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
            }
            if let signInAgain {
                // In the plan's place, so the header keeps its size. Where the two do not fit
                // together the handle goes, and then a word and the end of the name, never the
                // day: the name is whole in this row's help.
                SignInAgainLink(text: signInAgain, account: account.name, action: onSignIn)
                    .fixedSize()
            } else if let plan = drawnPlanName {
                // ABOVE the handle, not below it. Being drawn at all already
                // means it fits beside a handle shrunk to its floor
                // (``drawnPlanName``), so the piece that has to give from here
                // is the handle. Left at the bottom of the order it was
                // squeezed first instead, and a plan this row had measured room
                // for still rendered as `T`.
                MuteText(text: plan)
                    .layoutPriority(0)
            }
        }
        .frame(minHeight: V4.lineHeight(V4.nameSize), alignment: .leading)
        .help(CodexCardFacts.nameHelp(account))
        .accessibilityValue(account.name)
    }

    /// The plan, or `nil` when this card has no room to draw it whole.
    ///
    /// ``NameRowFit`` holds the rule and the reason. What is decided here is
    /// only the width to hand it: ``nameRowWidth``. The `layoutPriority` order
    /// above still stands and does the rest, since a plan that fits may share
    /// a row with a handle that does not.
    private var drawnPlanName: String? {
        guard let plan = planName else { return nil }
        // A usage offer rides beside the plan, `Ultra · 2x`, and is what gives way
        // first: a card with no room for both still names its plan.
        let withPromo = account.usagePromo.map { "\(plan) · \($0.label)" }
        return [withPromo, plan].compactMap { $0 }.first { fits($0, beside: domain) }
    }

    /// Whether `plan`, or what is said in its place, fits whole beside the name and a handle
    /// shrunk to its floor.
    private func fits(_ plan: String, beside domain: String?) -> Bool {
        NameRowFit.drawsPlan(
            localPart: localPart, domain: domain, plan: plan, available: nameRowWidth,
            nameSize: V4.nameSize, planSize: V4.muteSize, gap: V4.tabGap)
    }

    private var signInAgain: String? {
        account.signInAgainText().flatMap {
            fits($0, beside: nil) ? $0 : account.signInAgainText(short: true)
        }
    }

    /// What the header leaves the name row, in points.
    ///
    /// Every term is a width the row can never take back: the panel's own side
    /// padding, the card's inset, the group box's padding on a card inside one,
    /// the pills this card will draw, the gaps between them, and the trailing
    /// controls. The controls are counted whether or not this card draws any,
    /// which over-reserves on the handful that pass an empty `actions` closure
    /// rather than under-reserving on every card that does not.
    ///
    /// A signed-out Codex card also reserves its visible `Re-login…` button
    /// (``Account/reservesReloginInNameRow``), so its plan is measured against
    /// the room the button really leaves and is dropped rather than squeezed.
    /// Every Claude card subtracts the menu alone, as it always has.
    private var nameRowWidth: CGFloat {
        let outer =
            V4.panelWidth - 2 * V4.panelPaddingSide
            // A member card sits inside `GroupBox`'s own side padding and
            // stroke, so it has that much less to spend than a loose one. This
            // is the second thing the card's shape decides, and the first that
            // is about width rather than about a word.
            - (shape == .compact ? 2 * (V4.groupPaddingSide + V4.groupStroke) : 0)
        let pills = pillWords.map(pillWidth)
        let block = pills.reduce(0, +) + V4.pillGap * CGFloat(max(pills.count - 1, 0))
        return outer - 2 * V4.cardInsetH - V4.rowGap - block - V4.pillGap
            - NameRowFit.actionsWidth(
                reservesRelogin: account.reservesReloginInNameRow, gap: V4.pillGap)
    }

    /// Exactly the pills ``body`` draws in the header's trailing slot, in the
    /// order it draws them, so the width reserved for them and the width they
    /// take cannot disagree.
    private var pillWords: [String] {
        var words: [String] = []
        if isControl { words.append("Control") }
        if let rotation = rotationPillText { words.append(rotation) }
        if exitWaitingPillText == nil { words.append(statePillText) }
        return words
    }

    /// The pills of the access line under the header, in draw order: `CVP · <level>` for a
    /// member of the Cyber Verification Program, `CVP ?` when Anthropic answered without
    /// saying (never drawn as "not a member"), and `Mythos` when the account may pick a
    /// Mythos model. Empty, and no line drawn, when the access read has not answered or
    /// found none of these.
    var accessPills: [(text: String, role: V4Pill.Role, help: String)] {
        guard let access = account.access else { return [] }
        var pills: [(text: String, role: V4Pill.Role, help: String)] = []
        if let cvp = access.cyberVerification {
            pills.append(
                (
                    text: cvp.level.map { "CVP · \($0)" } ?? "CVP",
                    role: .ok,
                    help: ([cvp.name] + cvp.lines).joined(separator: "\n")
                ))
        } else if access.programs == nil {
            pills.append(
                (
                    text: "CVP ?",
                    role: .neutral,
                    help: "Anthropic answered without listing this account's programs, the case "
                        + "Claude Code's /access shows as \"programs can't be shown\". "
                        + "It may or may not be in the Cyber Verification Program."
                ))
        }
        let mythos = access.mythosModels
        if !mythos.isEmpty {
            pills.append(
                (
                    text: "Mythos", role: .ok,
                    help: "Can pick " + mythos.joined(separator: ", ") + "."
                ))
        }
        return pills
    }

    /// One outlined pill: the word uppercased at the pill font, its tracking
    /// once per character, and the padding on both sides. The border is drawn
    /// inside and adds nothing.
    private func pillWidth(_ word: String) -> CGFloat {
        let text = word.uppercased()
        return NameRowFit.textWidth(text, size: V4.pillFontSize, weight: .bold)
            + V4.pillTracking * CGFloat(text.count) + 2 * V4.pillPaddingH
    }

    /// `"henry10"` — everything before the first `@`, or the whole name when
    /// it has none (``AccountName/localPart(_:)``, the rule the Sessions tab
    /// shortens by too).
    private var localPart: String { AccountName.localPart(account.name) }

    /// `"@example.com"`, `@` included so the split does not have to be undone
    /// by whatever draws it — or `nil` for a name with no `@` at all.
    private var domain: String? {
        guard let at = account.name.firstIndex(of: "@") else { return nil }
        return String(account.name[at...])
    }

    /// `Rotating` / `Group only` — ``Account/rotationLabel``, and nothing
    /// re-derived here.
    ///
    /// It used to be `!disabled && !isParkedByGroup && !isRejected`, which
    /// missed the dead-credential case entirely — a card read ROTATING beside
    /// NEEDS RE-LOGIN — and had no word for a reserved account at all.
    ///
    /// `"Rotating"` alone is dropped on a compact card, and `"Group only"` is
    /// not. A compact card is a card inside a group box, and what that box's
    /// legend says once for all of its members is whether the GROUP is parked —
    /// so repeating "rotating" per row is noise. It says nothing about the
    /// group being RESERVED, which is what "Group only" reports, and suppressing
    /// both left the one account the word describes with no word at all: the
    /// `research` group in `01-healthy` is reserved, and its member's card drew
    /// an unqualified OK.
    private var rotationPillText: String? {
        guard let rotation = account.rotation else { return nil }
        if shape == .compact, rotation == .rotating { return nil }
        return rotation.label
    }
    private var kind: FleetTally.Kind {
        FleetTally.Kind(account: account)
    }

    /// The header's second pill: `waiting for <peer>`, the same wording
    /// ``AccountExitRow`` draws under the picker, when this account is
    /// must-locked to a Mac that is down right now. `nil` on every other
    /// account, which draws no second pill at all.
    ///
    /// `nil` on a Codex card too, whatever its exit says: a Codex request always
    /// leaves from this Mac and never waits for another one, so the card keeps its
    /// state pill and draws its exit statement instead.
    private var exitWaitingPillText: String? {
        guard account.availableActions.contains(.exitPicker) else { return nil }
        return exit?.waitingPill(peers: exitPeerRows)
    }

    /// The sentence behind the waiting pill, the same one
    /// ``AccountExitRow`` attaches to its own waiting line.
    private var exitWaitingPillHelp: String {
        "This account is pinned to that Mac and may not use another address, so its "
            + "requests wait until it is back."
    }

    /// ``FleetTally/Kind/pillText(for:)``, kept under this name because the
    /// pill and the spoken label both read it, and a wiring test pins the
    /// pill's call by it. A refused Codex row reads `Refused`; every other
    /// row reads the register's own word.
    private var statePillText: String { kind.pillText(for: account.provider) }

    private var statePillRole: V4Pill.Role {
        switch kind {
        case .ok: return .ok
        case .near: return .warn
        case .spent, .needsRelogin, .rejected, .unreachable: return .bad
        case .unmeasured: return .info
        case .unknown, .disabled: return .neutral
        }
    }

    /// The sentence behind the state pill: ChatGPT's own reason on a Codex card
    /// where it has one (``CodexCardFacts/stateHelp(_:now:timeZone:home:)``), and
    /// ``Account/stateHelp`` everywhere else, every Claude card included.
    private var stateHelpText: String? {
        guard account.provider == .codex else { return account.stateHelp }
        return CodexCardFacts.stateHelp(account, now: now) ?? account.stateHelp
    }

    /// What a window row draws in the tail column. A Claude card keeps
    /// ``rowTail(_:)``; a Codex card draws that window's output tokens
    /// (``CodexCardFacts/tail(_:window:)``), since its plan is not billed per
    /// request and a dollar figure would be a claim nobody measured.
    private func trailingText(_ tail: Account.CardRowTail, _ window: QuotaWindowSpec) -> String? {
        guard account.provider == .codex else { return rowTail(tail) }
        return CodexCardFacts.tail(account, window: window.window)?.text
    }

    /// The tail's hover: the Claude card's own, or the Codex tail's, which names
    /// the window its tokens were counted in.
    private func trailingHelp(_ tail: Account.CardRowTail, _ window: QuotaWindowSpec) -> String? {
        guard account.provider == .codex else { return trailingHelp(tail) }
        return CodexCardFacts.tail(account, window: window.window)?.help
    }

    /// A Claude card's tail hover, by what the tail carries.
    private func trailingHelp(_ tail: Account.CardRowTail) -> String? {
        switch tail {
        case .usage: return usageTailHelp
        case .fable: return fableTrailingHelp
        case .none: return nil
        }
    }

    /// The tail's colour: the Fable figure's own wherever a Claude card draws it,
    /// and the ordinary mute everywhere else, every Codex tail included.
    private func trailingTint(_ tail: Account.CardRowTail) -> Color? {
        guard account.provider == .codex else { return tail == .fable ? fableTailTint : nil }
        return nil
    }

    /// Whether every row reserves the tail column, so all the bars keep one width:
    /// when any row the card draws has a tail.
    private var trailingReserved: Bool {
        guard account.provider == .codex else {
            return account.cardRows.contains { rowTail($0.tail) != nil }
        }
        return account.reportedWindows.contains {
            CodexCardFacts.tail(account, window: $0) != nil
        }
    }

    /// What the reserved right-hand column says, by what the row's tail carries
    /// (``Account/cardRows``). The plan name left the tail entirely in round 2 —
    /// it is visible in ``nameRow`` now, in both shapes, so a second copy here
    /// would say it twice.
    ///
    /// The first row carries the money and tokens. The row after it carries the
    /// Fable weekly figure (``Account/fableTailLabel``) when this account has
    /// one, which is where the pre-v4 card drew it too (Gil, 2026-09-13: "no like
    /// we had both … align it like we had before") — `nil`, an EMPTY column, for
    /// every account this window was never learned for. On an Ultra card that
    /// row has no bar (``QuotaTailRow``).
    private func rowTail(_ tail: Account.CardRowTail) -> String? {
        switch tail {
        case .usage: return usageTail
        case .fable: return account.fableTailLabel
        case .none: return nil
        }
    }

    /// The row-2 tail's colour: the Fable window's own tint
    /// (``Account/fableBarTintSource``) so a near-empty Fable window is still
    /// amber or red at a glance, never `quotaBarTintSource(for:)` — that
    /// function's old-server fallback borrows the composite `quotaState`,
    /// which for this window would be a reading of something else entirely.
    /// `nil` when there is no Fable figure — the column is empty, so there is
    /// nothing to tint.
    ///
    /// The tail is TEXT, so a healthy window takes ``Tok/ok``, not the
    /// fill-only ``Tok/okFill`` its bar's `fillColor` answers with.
    private var fableTailTint: Color? {
        guard account.sevenDayOi != nil else { return nil }
        let source = account.fableBarTintSource
        if case .state(.ok) = source { return Tok.ok }
        return source.fillColor
    }

    /// The Fable tail's hover text: the full ``Account/fableWeeklyLabel(now:)``,
    /// reset included — `"fable 72% · in 3d 18h"`, the mockup's own tail
    /// title, with no plan appended, since the plan is already visible in
    /// ``nameRow``. `nil` when the column is empty, matching what the row
    /// actually shows.
    private var fableTrailingHelp: String? {
        guard account.sevenDayOi != nil else { return nil }
        return account.fableWeeklyLabel(now: now)
    }

    /// `"Max 20x"` — the plan, on its own, for ``nameRow``.
    private var planName: String? {
        guard let plan = account.plan, !plan.isEmpty else { return nil }
        return plan
    }

    /// `"$540 · 1.5M"` — the mockup's own row-0 tail text, unabbreviated
    /// further: ``QuotaFormat/tokens(_:)`` already omits the `" out"` suffix,
    /// so nothing here needs to strip it.
    private var usageTail: String? {
        guard let usage = account.usage else { return nil }
        let bucket = usage.windowOrToday
        var parts: [String] = []
        if let cost = bucket.measuredCost {
            parts.append(QuotaFormat.usd(cost) + (bucket.unpricedRequests > 0 ? "+" : ""))
        }
        parts.append(QuotaFormat.tokens(bucket.outputTokens))
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The row-0 tail's hover: `"$540 · 1.5M output tokens this week"`, the
    /// mockup's own tail title — no plan, which is visible in ``nameRow``
    /// already and would otherwise say the same fact twice.
    private var usageTailHelp: String? {
        guard let usage = account.usage else { return nil }
        let bucket = usage.windowOrToday
        let span = usage.windowOrTodaySpan == .day ? "today" : "this week"
        var parts: [String] = []
        if let cost = bucket.measuredCost {
            // A partially priced bucket keeps its `+`: the figure is a floor.
            parts.append(QuotaFormat.usd(cost) + (bucket.unpricedRequests > 0 ? "+" : ""))
        }
        parts.append("\(QuotaFormat.tokens(bucket.outputTokens)) output tokens \(span)")
        if let limit = usage.spendLimitText { parts.append(limit) }
        return parts.joined(separator: " · ")
    }

    /// A window that gets a BAR ROW: the rolling session window or the
    /// weekly one, and only those two.
    ///
    /// `fable` is a SEPARATE window with a separate reset, gating Fable
    /// requests alone (`docs/cli.md`, "The weekly quota pair on `--json`"): a
    /// non-Fable request never checks it, and `held[]`/`quotaState` never
    /// reflect it — so it cannot be read off the `7d` bar beside it, and it
    /// gets no bar row of its own. It is drawn in the SAME trailing column as
    /// the cost figure (``rowTail(_:)``), on the 7d row, which is where the
    /// pre-v4 card drew it too (Gil, 2026-09-13: "no like we had both … align
    /// it like we had before"). A row costs every card a
    /// measured 21 pt; the tail column costs nothing extra, because it is
    /// already reserved for the figure above it.
    ///
    /// A card draws only the windows its plan reports (``Account/reportedWindows``),
    /// each labelled by its length: a Codex Pro plan's one weekly row, a Claude Ultra
    /// plan's one `7d` row, and no row at all for a Codex plan that reports none. A
    /// window the plan does not have is not a reading nobody took, so it gets no empty
    /// row. A plan that has not said draws both, `5h` and `7d`, as every Claude card
    /// always did. A one-window Claude card with a Fable reading still draws the
    /// figure, on a row with no bar under its one window (``Account/cardRows``).
    private func quotaWindow(_ window: Account.QuotaWindow) -> QuotaWindowSpec {
        QuotaWindowSpec(
            window: window, label: account.windowLabel(for: window),
            value: window == .fiveHour ? account.fiveHour : account.sevenDay,
            tint: account.quotaBarTintSource(for: window),
            resetAtMs: window == .fiveHour
                ? account.fiveHourResetAtMs : account.sevenDayResetAtMs)
    }
}

/// The reset row's button, wired by the card's host: the same confirm alert and the
/// same `CodexResetController` the account's menu items use
/// (`AccountRow.confirmRedeemReset()` for a Codex account, `confirmClaudeReset(_:)` for a
/// Claude one), so the button and the menu cannot become two ways to spend a reset.
struct CardResetAction {
    /// A reset is in flight on this account: the button reads "Resetting…" and is disabled.
    let pending: Bool
    /// The kinds a click can spend. One opens the confirm alert at once; several open a
    /// menu asking which.
    let choices: [ResetKind]
    /// Why no reset can be used right now although some are held (paused, waiting for
    /// the limit, not usable yet), shown as the disabled button's hover.
    let disabledReason: String?
    /// Opens the confirm alert for one kind. Nothing is spent unless the operator confirms.
    let redeem: (ResetKind) -> Void
}

/// Option B's row (`docs/design/codex-weekly-reset-mockup.html`, `docs/design/banked-resets.md`):
/// a hairline across the whole card, then one mute line, `1 weekly · 2 Fable · Dec 10`, and a
/// compact Reset button sized to its label at the line's right end. The hairline makes the
/// row the card's footer, so the bars' tail divider ends above it.
///
/// The date is never cut (Gil, 2026-11-16: "doesnt look that good" of a cut one): on a
/// narrow card the kinds give way, and the hover holds every kind in full. The button reads
/// "Resetting…" while a reset runs; it is disabled, and dimmed, while one is pending, when
/// no reset is usable now (its hover says why), or when no host wired it. With several kinds
/// held it is a menu: "Which reset do you want to use?", one item each.
private struct CardResetRow: View {
    let row: ResetRowFacts.Row
    let action: CardResetAction?
    let snapshotMode: Bool

    /// The button's padding and its dimmed alpha: the mockup's `.btn.sm`, about 20 pt tall.
    private static let insetH: CGFloat = 8
    private static let insetV: CGFloat = 2
    private static let disabledAlpha: Double = 0.45
    private static let runningLabel = "Resetting…"
    /// The gap between the hairline and the line under it.
    private static let ruleGap: CGFloat = 5

    private var pending: Bool { action?.pending ?? false }
    private var enabled: Bool {
        guard let action else { return false }
        return !action.pending && action.disabledReason == nil
    }
    private var buttonHelp: String {
        if let reason = action?.disabledReason { return reason }
        return "Spends one banked reset on this account, after you confirm."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.ruleGap) {
            Rectangle()
                .fill(Tok.cardLine)
                .frame(height: V4.panelBorderWidth)
                .padding(.horizontal, -V4.cardPaddingH)
            HStack(spacing: V4.pillGap) {
                HStack(spacing: 0) {
                    Text(row.kinds)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let date = row.date {
                        // Within a day of its use-by the date takes the warning ink
                        // (Gil, 2026-11-17). Same line, same height.
                        (Text(" · ")
                            + Text(date).foregroundColor(
                                row.soon ? Tok.near : row.autoUsed ? Tok.ok : Tok.mute))
                            .lineLimit(1)
                            .fixedSize()
                            .layoutPriority(1)
                    }
                }
                .font(V4.font(V4.muteSize))
                .foregroundStyle(Tok.mute)
                .help(row.help)
                Spacer(minLength: V4.pillGap)
                control
                    .disabled(!enabled)
                    .opacity(enabled ? 1 : Self.disabledAlpha)
                    .help(buttonHelp)
                    .accessibilityLabel("Redeem a reset")
            }
        }
        .padding(.top, V4.quotaMarginTop)
    }

    @ViewBuilder
    private var control: some View {
        let choices = action?.choices ?? []
        if choices.count > 1 && !snapshotMode {
            Menu {
                Section("Which reset do you want to use?") {
                    ForEach(choices, id: \.self) { kind in
                        Button(kind.noun.prefix(1).uppercased() + kind.noun.dropFirst()) {
                            action?.redeem(kind)
                        }
                    }
                }
            } label: {
                label
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        } else {
            Button {
                if let kind = choices.first { action?.redeem(kind) }
            } label: {
                label
            }
            .buttonStyle(V4PressStyle(cornerRadius: V4.buttonRadius))
        }
    }

    private var label: some View {
        // Its own width in each state. Reserving "Resetting…" for both cut the
        // line beside it on a card inside a group (`25k-claude-reset-row`); the
        // line is leading-aligned and the button trailing, so the label changing
        // moves nothing but where that line would cut.
        Text(pending ? Self.runningLabel : "Reset")
            .font(V4.font(V4.muteSize, .medium))
            .foregroundStyle(Tok.ink)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, Self.insetH)
            .padding(.vertical, Self.insetV)
            .background(
                RoundedRectangle(cornerRadius: V4.buttonRadius)
                    .fill(Tok.ink.opacity(V4.buttonFillAlpha))
            )
            .overlay(
                RoundedRectangle(cornerRadius: V4.buttonRadius)
                    .strokeBorder(Tok.cardLine, lineWidth: V4.panelBorderWidth)
            )
    }
}

/// The panel's account list, cut into real sections: one per named group, and
/// one per state band for the accounts in no group.
///
/// This reverses a decision the group plan made three times.
/// `docs/plans/account-groups-plan.md:44-55` (decision \#4, "Row chips, not list
/// sections") rejected sectioning on the grounds that a list cut by group must
/// either duplicate a row for a multi-membership account or invent a "primary"
/// group that the data does not have. The objection was correct and is not
/// retracted here — it is OVERRIDDEN, by Gil, this session, with the cost taken
/// deliberately: an account in two groups gets **two rows**, one under each
/// group heading, and there is no primary-group concept anywhere in this file.
/// The cost is that the row count in the panel is no longer the account count,
/// and an operator reading down the list will see the same email twice. That is
/// the price of not inventing a fact about which group an account "really"
/// belongs to.
///
/// The second decision, also Gil's: **a named group is one section, whatever
/// state its accounts are in.** Until 2027-01-01 it was cut by state, so one
/// group drew up to three boxes far apart; Gil: "can you remove the split
/// between parked and not parked? it separates the group and it's annoying".
/// State orders the rows inside the section, and the section sits where its
/// best row's state puts it. Only the accounts in no group are still cut by
/// state.
///
/// Everything here is pure: a `Fleet` in, an array out, no view state and
/// nothing read from the environment. It lives in the library rather than in
/// `FleetView` for the reason ``PanelHeight`` does — the test target links
/// `TcrBarCore` only, so a view-private helper is a helper nothing can test,
/// and grouping/ordering is exactly the kind of rule that silently drifts.

import Foundation

/// What an account can do for you right now.
///
/// Three bands, and the membership test is deliberately NOT
/// ``Account/displayOrder``. That key has seven values and answers "how far
/// down the list does this row go"; a heading needs a coarse answer an operator
/// can read as a sentence. `needsRelogin` and never-probed rows are LIVE here
/// even though `displayOrder` sinks them, because neither is known to be out of
/// tokens and neither was parked by the operator — putting them under "Out of
/// tokens" would state a quota fact this app has not measured, and putting them
/// under "Parked" would blame the operator for a broken credential.
public enum FleetBand: Int, CaseIterable, Equatable, Sendable, Comparable {
    /// Anything that is neither spent nor parked.
    case live = 0
    /// `quotaState == .spent` — the server says the tokens are gone.
    case outOfTokens = 1
    /// The operator took it out of rotation — `disabled` on the row itself, OR
    /// ``Account/isParkedByGroup``.
    ///
    /// Checked FIRST, exactly as ``Account/displayOrder`` checks `disabled`
    /// first: a parked account keeps reporting whatever quota it had when it
    /// left rotation, so a disabled row with a spent quota is parked, not out
    /// of tokens. Reading it the other way would put an operator decision under
    /// a heading that says "wait for the reset".
    ///
    /// **`isParkedByGroup` is in this test on purpose, and it is the one place
    /// this file goes past its brief** (which said the band was `disabled`).
    /// `tcr group park` does not set the account's own `disabled` flag — the
    /// two are deliberately distinct on the wire (`src/records/stats.rs:108-115`) — but
    /// it does block the account for EVERY request at account level
    /// (`Manager::parked_blocks`, `src/manager/mod.rs:8895-8899`). Classifying
    /// on `disabled` alone would file six accounts of a wholly-parked group
    /// under "Live" while the router sends them nothing, and "live" is the one
    /// word in this panel that must not be guessed: the panel exists to answer
    /// "what can serve me right now".
    case parked = 2

    /// Which band a row belongs to. The whole classification, in one place, so
    /// the section builder and any future caller cannot disagree about it.
    public init(_ account: Account) {
        if account.disabled || account.isParkedByGroup {
            self = .parked
        } else if account.quotaState == .spent {
            self = .outOfTokens
        } else {
            self = .live
        }
    }

    /// The heading text. `outOfTokens` says "Out of tokens" and not "Spent"
    /// because the panel's other spent-facing copy is a countdown to a reset,
    /// and a one-word heading that shares a name with ``QuotaState/spent``
    /// invites a reader to think the band IS that enum case — it is not; a
    /// disabled account can also be spent and lands elsewhere.
    public var title: String {
        switch self {
        case .live: return "Live"
        case .outOfTokens: return "Out of tokens"
        case .parked: return "Parked"
        }
    }

    public static func < (lhs: FleetBand, rhs: FleetBand) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// What a section is of: one group, or the absence of one.
///
/// `ungrouped` is a case rather than an empty string because the two are not
/// the same kind of thing and a string would let a group actually NAMED
/// "" or "Ungrouped" impersonate it.
public enum FleetGroupKey: Hashable, Sendable, Comparable {
    case named(String)
    /// No group label on the wire.
    ///
    /// **This collapses `groups == nil` and `groups == []` into one section, on
    /// purpose.** ``Account/groups`` keeps those distinct — `nil` is "this
    /// server is too old to report groups", `[]` is "reported, and there are
    /// none" — and that distinction stays on the account, where a future
    /// caller can still read it. It does not become a section, because the
    /// section list is a thing an operator ACTS on: against a `tcr` that
    /// predates the field, every row would land under a heading like "Groups
    /// not reported", which is a fact about the server's version rendered as if
    /// it were a property of the accounts, and no click in this panel resolves
    /// it. Both cases render as ungrouped, which is what ``Account/groupTags``
    /// already does with them.
    case ungrouped

    /// The heading text.
    public var title: String {
        switch self {
        case .named(let name): return name
        case .ungrouped: return "Ungrouped"
        }
    }

    /// A collision-free string for identity. Prefixed, so a group literally
    /// named `Ungrouped` cannot produce the same token as ``ungrouped`` — the
    /// exact way a by-name identity collapsed two different rows into one
    /// SwiftUI identity once already (``AccountRef``'s doc-comment has that
    /// story).
    public var token: String {
        switch self {
        case .named(let name): return "g:\(name)"
        case .ungrouped: return "u:"
        }
    }

    /// Named groups sort alphabetically; ungrouped sorts LAST within its band,
    /// because it is the fallback bucket and a reader scanning for a group
    /// heading should not have to step over the unlabelled pile first.
    public static func < (lhs: FleetGroupKey, rhs: FleetGroupKey) -> Bool {
        switch (lhs, rhs) {
        case (.named(let a), .named(let b)): return a < b
        case (.named, .ungrouped): return true
        case (.ungrouped, .named): return false
        case (.ungrouped, .ungrouped): return false
        }
    }
}

/// One account, as it appears under ONE group heading.
///
/// Not an `Account`: the same account is rendered more than once when it is in
/// more than one group, so the thing the view iterates cannot be identified by
/// the account alone. ``id`` is the composite (group, account) identity, and it
/// is a property HERE rather than something `FleetView` synthesises inline,
/// because a `ForEach` identity that collides does not crash — it silently
/// paints one row's data onto another, which is precisely the bug
/// ``AccountRef`` exists to document.
public struct FleetSectionRow: Identifiable, Equatable, Sendable {
    public let account: Account
    /// The group heading this row sits under.
    public let group: FleetGroupKey
    /// This row's own state, which in a named group need not be its section's.
    /// Derived from `account`, carried anyway so a caller holding a single row
    /// never has to re-derive it and cannot derive it differently.
    public let band: FleetBand
    /// True when this row is the identity-bound control account
    /// (`tcr control --show`, via `ControlAccountController`).
    public let isControl: Bool

    public init(account: Account, group: FleetGroupKey, band: FleetBand, isControl: Bool) {
        self.account = account
        self.group = group
        self.band = band
        self.isControl = isControl
    }

    /// Stable composite identity: group, then account.
    ///
    /// The separator is ASCII US (`0x1F`), not `|` or `/`: a group name is
    /// operator-typed and an account name already contains `/` on a fleet where
    /// one person holds two orgs (``AccountRef/displayHalves``), so any printable
    /// separator is a character that can appear on both sides of it and let two
    /// different (group, account) pairs produce one string.
    ///
    /// The band is deliberately NOT part of this. Band is a function of the
    /// account, so (group, account) is already unique across the whole list, and
    /// including it would mean a row's identity changes the moment an account
    /// runs out of tokens — SwiftUI would treat that as a delete plus an insert
    /// and animate a row that merely changed color.
    public var id: String { Self.id(group: group, accountID: account.id) }

    /// The ``id`` the row for `accountID` under `group` has, for a caller that
    /// must name a row before any exists (the render harness pinning a hover
    /// card). One construction, so the two cannot drift.
    public static func id(group: FleetGroupKey, accountID: String) -> String {
        "\(group.token)\u{1F}\(accountID)"
    }
}

/// One heading and the rows under it.
public struct FleetSection: Identifiable, Equatable, Sendable {
    /// The best state any row here is in, which places the section in the list.
    /// In the sections of accounts in no group it is every row's state.
    public let band: FleetBand
    public let group: FleetGroupKey
    /// Already ordered — the caller renders these in array order and derives
    /// nothing.
    public let rows: [FleetSectionRow]
    /// Whose list this section is in. The Accounts tab splits a fleet holding
    /// Codex accounts into one list per provider (``Fleet/accountsTabSectionsByProvider(pinning:expandedGroups:)``),
    /// and each of those sections holds that provider's rows alone.
    ///
    /// ``Fleet/sectionsInDisplayOrder(pinning:)`` tags every section `.anthropic`,
    /// whatever rows it holds: it is the one list of the legacy panel and of a
    /// fleet with no Codex row, and that tag keeps the key and the identity
    /// every section had before Codex accounts existed.
    public let provider: Provider

    public init(
        band: FleetBand, group: FleetGroupKey, rows: [FleetSectionRow],
        provider: Provider = .anthropic
    ) {
        self.band = band
        self.group = group
        self.rows = rows
        self.provider = provider
    }

    /// The group heading. The band heading is ``FleetBand/title`` and is drawn
    /// once per run of sections sharing a band — see ``isFirstOfBand`` on the
    /// array.
    public var title: String { group.title }

    /// Same construction rule as ``FleetSectionRow/id``, one level up. A named
    /// group's identity leaves the band out, so its box stays the same box when
    /// an account in it changes state. The accounts in no group draw one section
    /// per band, so there the band is what tells them apart.
    ///
    /// A Codex section's identity leads with `codex`: a group holding accounts
    /// of both providers is drawn once in each list, and the two boxes sit in
    /// one `ForEach`, where a shared identity paints one onto the other.
    public var id: String {
        let kind = group == .ungrouped ? "\(band.rawValue)" : "group"
        let id = "\(kind)\u{1F}\(group.token)"
        return provider == .codex ? "codex\u{1F}\(id)" : id
    }

    /// The key an operator's open group is stored under. The Claude box keeps
    /// the key it has always had, the group's ``FleetGroupKey/token``, so groups
    /// left open stay open once the fleet holds a Codex account; the Codex box
    /// gets its own, so opening one does not open the other.
    public var expansionKey: String {
        provider == .codex ? "codex:\(group.token)" : group.token
    }

    /// True when any row here is the control account — so a view can decorate
    /// the heading without walking `rows` itself.
    public var containsControl: Bool { rows.contains(where: \.isControl) }

    /// The server-resolved colour to stroke this section's outline in, or
    /// `nil` when there is nothing to draw: `.ungrouped`
    /// (the absence of an outline there IS the signal), OR a named group whose colour has
    /// not resolved (an older server, or the field genuinely absent).
    ///
    /// Both `nil` cases draw NOTHING, on purpose — this does NOT mirror
    /// ``GroupTag/background``'s neutral fallback, even though an earlier
    /// version of this property did. A chip stays informative without
    /// colour because it has legible text inside it; an outline is only the
    /// stroke, so a colourless one is a box that groups nothing while still
    /// competing for the eye. A neutral fallback here measured 2.56:1 dark /
    /// 2.23:1 light against the panel — visible enough to be clutter, not
    /// visible enough to read as a boundary — which is why an unresolved
    /// colour now answers the same as no group at all.
    ///
    /// Never invents a colour client-side — the same rule ``Account/groupTags``
    /// already follows for the per-row chip. Reads from the first row that
    /// has an answer rather than requiring every row to agree: `groupColors`
    /// is fleet-wide (every row of every account carries the same map, per
    /// its own doc-comment), so in practice they always agree, and this only
    /// guards against a pathological wire payload where they do not.
    public var outlineColor: GroupTagColor.RGB? {
        guard case .named(let name) = group else { return nil }
        for row in rows {
            if let hex = row.account.groupColors?[name], let rgb = GroupTagColor.parse(hex) {
                return rgb
            }
        }
        return nil
    }

    /// Whether the view should draw a group outline around this section at
    /// all — exactly when ``outlineColor`` resolves to a real colour. Kept
    /// as its own named property, rather than inlined at every call site, so
    /// the "draw or not" decision reads as one word and is unit-testable on
    /// its own: see the drawing rule's full reasoning on ``outlineColor``.
    public var isOutlined: Bool { outlineColor != nil }

    /// True for a NAMED group every one of whose rows is in
    /// ``FleetBand/parked`` — which, by ``FleetBand/init(_:)``, means every
    /// row here is either `disabled` or ``Account/isParkedByGroup``. Parked is
    /// the last band, so a section whose best row is parked holds no other.
    ///
    /// `.ungrouped` is never wholly parked, even when every row in it
    /// happens to be — there is no group name to legend it with and nothing
    /// for an operator to unpark by name, so the panel draws it exactly like
    /// any other ungrouped section.
    public var isWhollyParked: Bool { band == .parked && group != .ungrouped }

    /// How many rows are in the live band.
    private var liveCount: Int { rows.filter { $0.band == .live }.count }

    /// The legend drawn on a group's stroke, the name uppercased:
    ///
    ///  - `HENRY-TOKEN · PARKED · 5` when every account is parked;
    ///  - `ORCHARD · ACTIVE · 6` when every account is in the live band;
    ///  - `ORCHARD · 3 OF 6 ACTIVE` otherwise.
    ///
    /// The mixed form names no state but active. Counting the spent and the
    /// parked apart (`· 30 · 10 SPENT · 10 PARKED`) runs past the box's edge
    /// under a 17-letter name, and each row, or the tally of a closed group,
    /// says which state it is in. `FleetSectionsTests` measures the widest case.
    public var legendText: String {
        let name = title.uppercased()
        guard group != .ungrouped else { return "\(name) · \(rows.count)" }
        if isWhollyParked { return "\(name) · PARKED · \(rows.count)" }
        if liveCount == rows.count { return "\(name) · ACTIVE · \(rows.count)" }
        return "\(name) · \(liveCount) OF \(rows.count) ACTIVE"
    }

    /// Per-bucket counts for the rows inside this section, in the same fixed
    /// severity order ``Fleet/breakdown`` uses and built from the same
    /// ``FleetTally/Kind`` classifier — never a second one.
    ///
    /// Unlike the fleet-wide version this one KEEPS `.needsRelogin` and
    /// `.unmeasured`. There they were dropped because ``Fleet/capacitySummary``
    /// spells both out one line above; here the tally is the only thing drawn
    /// for a collapsed group, so dropping them would hide a dead credential
    /// behind a row of `ok`s.
    public var breakdown: [FleetTally] {
        var counts: [FleetTally.Kind: Int] = [:]
        for row in rows {
            counts[FleetTally.Kind(account: row.account), default: 0] += 1
        }
        let order: [FleetTally.Kind] = [
            .ok, .near, .spent, .unknown, .needsRelogin, .rejected, .unreachable, .unmeasured,
            .disabled,
        ]
        return order.compactMap { kind in
            guard let count = counts[kind], count > 0 else { return nil }
            return FleetTally(kind: kind, count: count)
        }
    }

    /// The tallies a closed group has to draw beside its summary line: ``breakdown``,
    /// less the `ok` count when the legend already counts the active accounts
    /// (`3 OF 6 ACTIVE`). ``closedLine(_:pillsAfter:)`` decides which of them fit.
    public var collapsedTallies: [FleetTally] {
        liveCount == rows.count ? breakdown : breakdown.filter { $0.kind != .ok }
    }

    /// `"2 refused"`: one of ``breakdown``'s tallies, in this section's words.
    ///
    /// A Codex row is refused by ChatGPT, not rejected by Anthropic, so a Codex
    /// box says the word its own lines and cards say. An account out of rotation
    /// is counted as `parked`, the word its own line says, in a box of either
    /// provider. Every other tally is ``FleetTally/label``.
    public func tallyLabel(_ tally: FleetTally) -> String {
        if tally.kind == .disabled { return "\(tally.count) parked" }
        if provider == .codex, tally.kind == .rejected { return "\(tally.count) refused" }
        return tally.label
    }

    /// What this section's accounts spent TODAY, or `nil` when not one of them
    /// was priced.
    ///
    /// ``UsageTotals/addCost(_:_:)`` is the adder, so an unpriced row does not
    /// silently count as zero — the same rule the per-account line follows.
    /// `today`, never ``UsageRow/windowOrToday``, because the label this feeds
    /// says "today" out loud.
    ///
    /// A Codex box never prints `$0.00`: tokens are the Codex default, and an
    /// account that served nothing today reports a measured zero, so a total
    /// that prints as `$0.00` (zero, or under half a cent) is `nil` there, and
    /// the box's line names its accounts alone. A Claude box is unchanged.
    public var todaySpend: Double? {
        var total: Double?
        for row in rows {
            total = UsageTotals.addCost(total, row.account.usage?.today.measuredCost)
        }
        if provider == .codex, let total, QuotaFormat.usd(total) == "$0.00" { return nil }
        return total
    }

    /// "6 accounts · $8.42 today" — the one line a collapsed group draws in
    /// place of its cards (`docs/design/panel-tabs-mockup.html`, the ORCHARD
    /// group). The spend clause is dropped entirely when ``todaySpend`` is
    /// `nil`; an unpriced group reads "6 accounts", never "$0.00 today".
    ///
    /// A mixed group with a spend reads "$8.42 today" alone: its legend and the
    /// button under the line both give the count, and its pills need the room.
    public var collapsedSummaryLine: String {
        let noun = rows.count == 1 ? "account" : "accounts"
        guard let spendText else { return "\(rows.count) \(noun)" }
        return liveCount == rows.count ? "\(rows.count) \(noun) · \(spendText)" : spendText
    }

    /// `"$8.42 today"`, or `nil` when there is no spend to print.
    private var spendText: String? {
        todaySpend.map { "\(QuotaFormat.usd($0)) today" }
    }

    /// What a closed group's line draws in the width `m` gives it, so that its
    /// text, and the money in it, is never cut. When the whole line does not fit,
    /// the account count goes first, then the pills in ``foldOrder``, one at a
    /// time. `pillsAfter` are the pills the view draws after the tallies
    /// (`Control`), which always stay.
    public func closedLine(_ m: ClosedGroupLine.Metrics, pillsAfter: [String] = [])
        -> ClosedGroupLine
    {
        var line = ClosedGroupLine(text: collapsedSummaryLine, tallies: collapsedTallies)
        func fits() -> Bool {
            m.width(text: line.text, pills: line.tallies.map(tallyLabel) + pillsAfter) <= m.room
        }
        if !fits(), let spendText { line.text = spendText }
        for kind in Self.foldOrder where !fits() {
            line.tallies.removeAll { $0.kind == kind }
        }
        return line
    }

    /// The order a closed group's pills give way in. The active states go first:
    /// the legend already counts those accounts. Of the rest, `parked` is the
    /// operator's own doing and `spent` is not, so `spent` goes last. A state that
    /// keeps the group open (``collapsesByDefault``) never reaches this line.
    private static let foldOrder: [FleetTally.Kind] = [
        .near, .unknown, .unmeasured, .ok, .disabled, .spent,
    ]

    /// "$12.30 today · worst 5h 18% · 7d 62% · fable 40%" — the FIRST of a
    /// wholly-parked section's own two header lines
    /// (`docs/design/panel-tabs-mockup.html`'s `.grpsum` lines under
    /// `HENRY-TOKEN · PARKED · 5`), which still draws its member cards rather
    /// than collapsing to one line — living beside ``collapsedSummaryLine``
    /// so the two additions cannot drift from the section's own rows.
    ///
    /// `worst` is the HIGHEST fraction any member reports for a window — the
    /// account closest to spent is the one an operator needs to see before
    /// opening the group, and a group is never LESS spent than its worst
    /// member. `fable` joins the other two only when at least one member
    /// carries that window at all (``Account/sevenDayOi``); every segment,
    /// including the spend clause, is dropped independently when every
    /// member's reading for it is `nil` — the same per-figure absence rule
    /// every other quota string in this codebase follows, applied here
    /// per-window instead of per-account.
    public var parkedStatsLine: String {
        var parts: [String] = []
        if let spend = todaySpend {
            parts.append("\(QuotaFormat.usd(spend)) today")
        }
        var worst: [String] = []
        if let fiveHour = worstFraction(\.fiveHour) {
            worst.append("5h \(QuotaFormat.percent(fiveHour))")
        }
        if let sevenDay = worstFraction(\.sevenDay) {
            worst.append("7d \(QuotaFormat.percent(sevenDay))")
        }
        if let fable = worstFraction(\.sevenDayOi) {
            worst.append("fable \(QuotaFormat.percent(fable))")
        }
        if !worst.isEmpty {
            parts.append("worst " + worst.joined(separator: " · "))
        }
        return parts.joined(separator: " · ")
    }

    /// The highest fraction any row reports for one window, ignoring members
    /// that never measured it — `nil` when NONE of them did, which is what
    /// tells ``parkedStatsLine`` to omit that window's segment entirely
    /// rather than claim a "worst" of a window nobody has a reading for.
    private func worstFraction(_ window: KeyPath<Account, Double?>) -> Double? {
        rows.compactMap { $0.account[keyPath: window] }.max()
    }

    /// The bordered button under a collapsed group: "Show 6 accounts in this
    /// group", the mockup's own wording. Says the whole count, not a
    /// remainder, because a collapsed group shows no cards at all — "show 6
    /// more" would imply six in addition to something visible.
    public var expandButtonLabel: String {
        "Show \(rows.count) \(rows.count == 1 ? "account" : "accounts") in this group"
    }

    /// True when this section should default to ONE summary line instead of a
    /// line per account: a named group of four or more, not wholly parked, with
    /// no account the operator has to act on.
    ///
    /// **Running out of tokens or being parked does not open the group, and a
    /// dead credential does.** Every account counts toward the four whatever its
    /// state, and a `near`, spent or parked one is counted in the
    /// legend or on the line itself, so an account changing between those states moves
    /// nothing else in the panel (Gil's rule). A rejected, unreachable or
    /// signed-out account needs its own line and menu, so one of those keeps the
    /// whole group open. Four is the mockup's own smallest collapsed group (six)
    /// rounded down to where a group stops being readable at a glance; below it
    /// the lines cost less height than the summary saves.
    public var collapsesByDefault: Bool {
        guard case .named = group, !isWhollyParked, rows.count >= 4 else { return false }
        return !rows.contains { row in
            switch FleetTally.Kind(account: row.account) {
            case .needsRelogin, .rejected, .unreachable: return true
            case .ok, .near, .spent, .unknown, .unmeasured, .disabled: return false
            }
        }
    }
}

extension Array where Element == FleetSection {
    /// Whether the section at `index` opens a new band — the view's cue to draw
    /// a band heading above it. Computed here so the render loop stays a plain
    /// `ForEach` over one array instead of a nested one over a dictionary,
    /// whose iteration order would be unordered by construction.
    public func isFirstOfBand(_ index: Int) -> Bool {
        guard indices.contains(index) else { return false }
        guard index > 0 else { return true }
        return self[index - 1].band != self[index].band
    }

    /// Whether the section at `index` should draw its group heading.
    ///
    /// A heading has to earn its line. Every one costs the panel its own height
    /// PLUS a gap, and `PanelHeight.visibleRowsHeight` charges the viewport for
    /// both, so a heading that carries no information is not free — it is a row
    /// of dead space in a panel whose whole design is a fight for height.
    ///
    /// The one case where it carries nothing: a band holding a single
    /// ``FleetGroupKey/ungrouped`` section. "LIVE / Ungrouped" tells a reader
    /// exactly what "LIVE" already told them. On a fleet with no groups
    /// configured at all that is every band, so the panel grew three heading
    /// rows and said nothing three times — caught by rendering the states and
    /// looking at them, not by any test.
    ///
    /// A single NAMED section still draws: "PARKED / henry-team" says which
    /// group was parked, which the band heading cannot. And an ungrouped
    /// section alongside a named one still draws, because there it is the thing
    /// that separates the two.
    public func drawsGroupHeading(at index: Int) -> Bool {
        guard indices.contains(index) else { return false }
        let section = self[index]
        guard section.group == .ungrouped else { return true }
        return filter { $0.band == section.band }.count > 1
    }

    /// Whether the band containing the section at `index` holds exactly one
    /// group section — the cue to skip the band heading entirely.
    ///
    /// "why parked ontop of it and henry token group name so on the side not
    /// some header" (Gil, 2026-09-12): a band heading stacked directly over
    /// a single group's own heading says the same thing twice — "PARKED"
    /// over "HENRY-TOKEN · PARKED · 5" restates the word the legend already
    /// carries. This mirrors ``drawsGroupHeading(at:)``'s single-ungrouped-
    /// section case one level up, and — unlike that one — applies to a
    /// single NAMED section too: a lone group's own heading (or legend)
    /// already says which group, which is everything the band heading over
    /// it would have said.
    public func soleGroupInBand(at index: Int) -> Bool {
        guard indices.contains(index) else { return false }
        let band = self[index].band
        return filter { $0.band == band }.count == 1
    }
}

extension Fleet {
    /// The whole account list as ordered sections.
    ///
    /// A named group is one section and the accounts in no group are one per
    /// state. Sections run by their best row's state (``FleetBand/live``,
    /// ``FleetBand/outOfTokens``, ``FleetBand/parked``), then alphabetically
    /// with ``FleetGroupKey/ungrouped`` last. Rows run by state, then by name.
    ///
    /// **By name, not by ``Account/displayOrder``**, and that is a real
    /// difference from ``rowsInDisplayOrder``: inside one band the remaining
    /// `displayOrder` spread is small and sorting by it would reorder a group's
    /// rows on every poll as quotas drift, which reads as flicker in a list
    /// whose headings are stable. Inside one state the operator is looking a
    /// name up, not ranking.
    ///
    /// `controlName` pins the control account to the front **of its own state in
    /// each section it appears in**, not to the front of the list the way
    /// ``rowsInDisplayOrder(pinning:)`` does. A global pin cannot survive
    /// sectioning: hoisting the control row above the first band heading would
    /// put a row outside every group it is in and outside the state band it
    /// belongs to, which is the "primary group" fiction under another name. It
    /// stays reachable instead — first of its state in its own section(s), and flagged
    /// by ``FleetSectionRow/isControl`` so the view can mark it wherever it
    /// lands. `nil` — no control account, or a build that cannot ask — orders
    /// everything strictly by name.
    ///
    /// An account in two groups yields two rows, and they are not de-duplicated;
    /// see this file's own header for the override that makes that correct.
    ///
    /// Every row, whatever its provider, as ``FleetSection/provider`` explains:
    /// this is the legacy panel's list, and the Accounts tab's for a fleet with
    /// no Codex row. A fleet holding Codex accounts is drawn one provider at a
    /// time, by the same rule (``FleetSection/sections(of:provider:pinning:)``).
    public func sectionsInDisplayOrder(pinning controlName: String? = nil) -> [FleetSection] {
        FleetSection.sections(of: accounts, provider: .anthropic, pinning: controlName)
    }
}

extension FleetSection {
    /// ``Fleet/sectionsInDisplayOrder(pinning:)``'s sections, built over
    /// `accounts` alone, each tagged with `provider`: the rule and its order are
    /// that function's, and it is the one place they are written.
    public static func sections(
        of accounts: [Account], provider: Provider, pinning controlName: String?
    ) -> [FleetSection] {
        // One entry per (section, account). An account in N groups
        // contributes N of them — the duplication IS the feature, so it happens
        // here, at the point where membership is read, rather than being undone
        // later by anything that looks like de-duplication.
        var groups: [String: [FleetSectionRow]] = [:]
        var loose: [FleetBand: [FleetSectionRow]] = [:]
        for account in accounts {
            let band = FleetBand(account)
            // `nil` and `[]` collapse here, and only here — see
            // ``FleetGroupKey/ungrouped`` for why the distinction stays on the
            // account instead of becoming a section.
            let names = account.groups ?? []
            let keys: [FleetGroupKey] =
                names.isEmpty ? [.ungrouped] : names.map { .named($0) }
            let row = { (key: FleetGroupKey) in
                FleetSectionRow(
                    account: account,
                    group: key,
                    band: band,
                    isControl: controlName != nil && account.name == controlName
                )
            }
            // `Set(keys)` — a wire array that repeats a group label must not
            // produce two identical rows under one heading, which would be a
            // duplicate SwiftUI identity rather than the deliberate duplication
            // across DIFFERENT headings above.
            for key in Set(keys) {
                switch key {
                case .named(let name): groups[name, default: []].append(row(key))
                case .ungrouped: loose[band, default: []].append(row(key))
                }
            }
        }

        // Empty bands are never emitted: the loop walks what the fleet actually
        // produced, not `FleetBand.allCases`, so a fleet with nothing spent draws
        // no "Out of tokens" heading over nothing.
        let named = groups.map { name, rows in
            FleetSection(
                band: rows.reduce(.parked) { min($0, $1.band) }, group: .named(name), rows: sortRows(rows),
                provider: provider)
        }
        let ungrouped = loose.map { band, rows in
            FleetSection(
                band: band, group: .ungrouped, rows: sortRows(rows), provider: provider)
        }
        return (named + ungrouped).sorted { ($0.band, $0.group) < ($1.band, $1.group) }
    }

    /// By state, then by name, with the control account first in its state. A
    /// single `sorted(by:)` on the triple rather than a partition, because the
    /// pin here is inside one section and there is no pre-existing relative order
    /// to preserve — unlike ``Fleet/rowsInDisplayOrder(pinning:)``, whose input is
    /// already sorted on three keys it must not disturb.
    private static func sortRows(_ rows: [FleetSectionRow]) -> [FleetSectionRow] {
        rows.sorted {
            ($0.band, $0.isControl ? 0 : 1, $0.account.name)
                < ($1.band, $1.isControl ? 0 : 1, $1.account.name)
        }
    }
}

/// The line a closed group draws in place of its accounts: its text, and the
/// tallies drawn as pills at the right.
public struct ClosedGroupLine: Equatable, Sendable {
    public fileprivate(set) var text: String
    public fileprivate(set) var tallies: [FleetTally]

    /// The sizes a panel draws the line at. Each panel passes its own tokens, so
    /// what is measured is what is drawn.
    public struct Metrics: Equatable, Sendable {
        /// The width inside the group's box.
        public let room: CGFloat
        public let textSize: CGFloat
        /// The least space between the text and the first pill.
        public let pillsGap: CGFloat
        /// The space between two pills.
        public let pillGap: CGFloat
        public let pillSize: CGFloat
        public let pillTracking: CGFloat
        public let pillPaddingH: CGFloat

        public init(
            room: CGFloat, textSize: CGFloat, pillsGap: CGFloat, pillGap: CGFloat,
            pillSize: CGFloat, pillTracking: CGFloat, pillPaddingH: CGFloat
        ) {
            self.room = room
            self.textSize = textSize
            self.pillsGap = pillsGap
            self.pillGap = pillGap
            self.pillSize = pillSize
            self.pillTracking = pillTracking
            self.pillPaddingH = pillPaddingH
        }

        /// The width `text` and `pills`, uppercased as a pill draws them, take.
        /// Each piece is rounded up, as layout may round it.
        public func width(text: String, pills: [String]) -> CGFloat {
            let words = AccountLineFit.textWidth(text, size: textSize, weight: .regular)
                .rounded(.up)
            guard !pills.isEmpty else { return words }
            let boxes = pills.map { pill -> CGFloat in
                let label = pill.uppercased()
                let drawn =
                    AccountLineFit.textWidth(label, size: pillSize, weight: .bold)
                    + pillTracking * CGFloat(label.count)
                return drawn.rounded(.up) + 2 * pillPaddingH
            }
            return words + pillsGap + boxes.reduce(0, +) + pillGap * CGFloat(pills.count - 1)
        }
    }
}

extension Array where Element == FleetSectionRow {
    /// A section's rows in the order the Accounts tab draws them: in each state
    /// the lines, then the cards (`isCard`). Per state, so a live account drawn
    /// as a card still comes before the spent and the parked ones. The tab and
    /// its strip both read this.
    public func inDrawOrder(isCard: (FleetSectionRow) -> Bool) -> [FleetSectionRow] {
        FleetBand.allCases.flatMap { band -> [FleetSectionRow] in
            let rows = filter { $0.band == band }
            return rows.filter { !isCard($0) } + rows.filter(isCard)
        }
    }
}

/// One provider's list on the Accounts tab: that provider's rows, in the tab's own order.
public struct ProviderSections: Equatable, Sendable {
    public let provider: Provider
    public let sections: [FleetSection]

    public init(provider: Provider, sections: [FleetSection]) {
        self.provider = provider
        self.sections = sections
    }
}

/// The head over one provider's list in a fleet holding both: the title `SectionHead`
/// uppercases, the provider's account count, and what VoiceOver says. Never tinted.
public struct ProviderSectionHead: Equatable, Sendable {
    public let provider: Provider
    /// The provider's accounts, not its rows: an account in two groups draws two lines and
    /// one strip segment, and is one account here. The head says nothing more on purpose.
    /// The strip above the list already says how much of each pool is ready and when the
    /// next account is back, and each band heading says when its first one returns; a
    /// third reading of the same pool is the repetition the panel's summary was cut down to
    /// avoid.
    public let accounts: Int

    public init(provider: Provider, accounts: Int) {
        self.provider = provider
        self.accounts = accounts
    }

    /// `Claude` or `Codex`; `SectionHead` draws it uppercased.
    public var title: String { provider == .codex ? "Codex" : "Claude" }

    /// `"· 4 accounts"`, `"· 1 account"`: drawn inline beside the title.
    public var unit: String { "· \(count)" }

    /// `"CLAUDE, 4 accounts"`: the head as VoiceOver reads it, without the dot the unit
    /// draws.
    public var spoken: String { "\(title.uppercased()), \(count)" }

    private var count: String { "\(accounts) \(accounts == 1 ? "account" : "accounts")" }
}

extension Fleet {
    /// Whether the tab draws a head over each list: only when there are two lists.
    public var drawsProviderHeads: Bool { holdsBothProviders }

    /// The head over `provider`'s list, or nil when the tab draws no heads.
    public func sectionHead(for provider: Provider) -> ProviderSectionHead? {
        guard drawsProviderHeads else { return nil }
        return ProviderSectionHead(
            provider: provider, accounts: accounts.filter { $0.provider == provider }.count)
    }
}

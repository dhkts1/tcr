import Foundation

// Decoders for `tcr status --json`.
//
// The wire format is a *bare JSON array*, one object per account. Every field
// name here is the camelCase key the CLI emits (src/verbs/cli/render.rs, the `"quotaState":`
// block); the Rust side owns that spelling, so this file is the one place that
// has to track it.
//
// Seven deliberate decisions:
//
//  1. Unknown enum payloads decode to an `.unknown(String)` case that carries the
//     raw text. A `quotaState` variant added on the Rust side must degrade to a
//     visible-but-unstyled label, never to a decode failure that blanks the panel.
//  2. `cacheHitRatio`, `probeError` and `lastStreamError` are genuinely `null` in
//     live output and are optional here. `cacheHitRatio` is null — never `0.0` —
//     when there is nothing to divide by, so an optional is the honest type: a
//     structural absence must not render as a measured zero.
//  3. The four quota fractions (`quota`, `fiveHour`, `sevenDay`, `sevenDayOi`)
//     are null too, on any account nothing has been learned about yet. The Rust
//     side says so outright: `gating_quota` (src/verbs/cli/render.rs) returns `None` "when
//     nothing has been learned yet". They were typed non-optional here because
//     the shape was derived from row `[0]` of a live read, where they happened to
//     be populated; the first never-probed account in the fleet then failed the
//     whole decode with `valueNotFound … Path: [2].quota`.
//  4. Rows decode *individually*. One unexpected null in one account used to
//     destroy all thirteen — a wildly disproportionate failure for a panel whose
//     entire job is to keep showing the fleet. A row that will not decode is
//     counted and surfaced (``Fleet/unreadable``), never silently dropped.
//  5. `cacheHitRatio` staying `null` is also how this file expects the divert
//     budget work to say "too little traffic to trust a ratio" — an account
//     that has taken a handful of requests can compute a real-looking 33% or
//     100% from one or two samples, and that is not a measurement, it is
//     noise wearing a percent sign. The Rust side (`src/verbs/cli/render.rs`) owns the
//     threshold that decides when there is enough traffic to say anything;
//     this file's contract is only that whatever it decides is "not enough"
//     arrives as `null`, same as a genuinely traffic-free account already
//     does. No second wire shape and no second Swift type: the existing
//     nil-means-absent idiom this file already carries end to end —
//     ``QuotaFormat/percent(_:)`` refusing to print `"0%"` for a nil input,
//     ``QuotaFormat/barFill(_:)`` drawing an explicit empty track instead of a
//     zero-width fill — already renders "we don't know" distinctly from "we
//     measured zero" for every caller of this type, with no view change
//     required. Introducing a second word for the same fact ("no signal"
//     beside "n/a") would teach an operator two labels to learn instead of
//     one, for a distinction (never-probed vs. probed-but-not-enough-data)
//     that changes nothing about what they should do next: wait for more
//     signal. If a future wire format needs to keep the *raw* ratio around
//     for diagnostics while still telling the client not to trust it (a
//     companion boolean/string rather than reusing `null`), that decode
//     lives here and should degrade the same way every other unrecognised
//     shape in this file does — never a thrown row.
//  6. The `usage` object (``UsageRow``) is optional at the row, and its
//     `costUsd` is optional inside, and the two nulls mean different things:
//     the row's null is "this account was not measured" — an older server, or
//     an offline read — while `costUsd`'s is "this traffic could not be
//     priced". `window` carries a third: "the server cannot name when this
//     quota window started". None of the three is a zero, and none of them
//     renders as one. Every counter INSIDE a bucket is non-optional, because
//     the Rust side writes all of them together or writes no bucket at all.
//  7. An absent `provider` is Anthropic, which every row was before the key
//     existed. A provider this build cannot name is the one key that costs its
//     row: the row is listed as unreadable, because the alternative is counting
//     another provider's account as Claude capacity. Every other Codex key is
//     optional, and absent means unknown.

/// How close an account is to its own switch threshold.
///
/// Rust spells these `ok` / `near` / `spent` (`quota_state_token`). `near` is a
/// held account that still has headroom; `spent` is fully consumed until reset.
public enum QuotaState: Equatable, Sendable {
    case ok
    case near
    case spent
    case unknown(String)

    public init(token: String) {
        switch token {
        case "ok": self = .ok
        case "near": self = .near
        case "spent": self = .spent
        default: self = .unknown(token)
        }
    }

    /// The raw wire token, round-tripped so an unknown variant is still displayable.
    public var token: String {
        switch self {
        case .ok: return "ok"
        case .near: return "near"
        case .spent: return "spent"
        case .unknown(let raw): return raw
        }
    }

    /// The state as a listener hears it, in the panel's prose register.
    ///
    /// Not ``token``. A quota row's spoken value is a sentence — "94% used,
    /// near the limit, resets in 47m" — and `"near"` on its own in that
    /// position parses as an adjective with nothing to modify. The same split
    /// ``FleetTally/Kind/phrase`` makes against ``FleetTally/Kind/token``, for
    /// the same reason: a pill has three characters to spend and a sentence has
    /// to survive being read out loud.
    ///
    /// `.ok` is "within limit" rather than "ok": the row's whole subject is a
    /// limit, and the listener has no green bar beside them to read it off.
    /// An `.unknown` token is spoken verbatim — this build cannot name it, and
    /// inventing a word for it is exactly what the pill refuses to do.
    public var spokenWord: String {
        switch self {
        case .ok: return "within limit"
        case .near: return "near the limit"
        case .spent: return "spent"
        case .unknown(let raw): return raw
        }
    }

    /// Ordering used to pick the worst account for the menu-bar glyph.
    public var severity: Int {
        switch self {
        case .ok: return 0
        case .unknown: return 1
        case .near: return 2
        case .spent: return 3
        }
    }
}

extension QuotaState: Decodable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self.init(token: raw)
    }
}

/// Why the server is holding an account out of rotation right now — its own
/// verdict, not one this app re-derives.
///
/// Rust spells these kebab-case (`src/records/stats.rs`'s `GateReason`, serialized by
/// `gate_reason_token`): `ok`, `hold`, `five-hour`, `seven-day`,
/// `fable-weekly`, `standard`, `login`, `rejected`, `disabled`, `reserved`,
/// `parked`, `refused`, `spend-limit`. The last is drawn from
/// ``UsageRow/spendLimit``, which carries the figures with it.
///
/// [`Self/refused`] is the short hold the server arms after upstream answered
/// 403 to this account's credential. Unlike `rejected` it self-frees when the
/// hold ends.
///
/// [`Self/rejected`] is the one the panel could not see before this existed,
/// and it is the reason the type does. Anthropic's own
/// `anthropic-ratelimit-unified-status: rejected` takes an account out of
/// selection (`src/manager/select/mod.rs`) while `snapshot.rs` rewrites `status`
/// only for `Throttled` — so a rejected row still reported `status: "active"`
/// and the panel drew it as eligible for traffic the router will never send it.
/// An earlier comment in `FleetView` claimed `tcr status --json` emitted no gate
/// field at all; it has emitted one since the wire crate landed, and this
/// decodes it.
///
/// `unknown` keeps a future variant readable rather than asserting a meaning
/// this build cannot support, exactly like ``QuotaState/unknown(_:)``.
public enum GateReason: Equatable, Sendable {
    case ok
    case rejected
    case refused
    case unknown(String)

    public init(token: String) {
        switch token {
        case "ok": self = .ok
        case "rejected": self = .rejected
        case "refused": self = .refused
        default: self = .unknown(token)
        }
    }

    /// The raw wire token, round-tripped so an unknown variant is displayable.
    public var token: String {
        switch self {
        case .ok: return "ok"
        case .rejected: return "rejected"
        case .refused: return "refused"
        case .unknown(let raw): return raw
        }
    }
}

extension GateReason: Decodable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self.init(token: raw)
    }
}

/// Where the numbers came from.
///
/// `offline` means no server answered, so every *counter* (requests, tokens,
/// cache hit ratio) is structurally zero rather than measured. The quota bars are
/// still real. The UI must label this; rendering a structural zero as a
/// measurement is the exact mistake the CLI documents at length.
public enum StatusSource: Equatable, Sendable {
    case live
    case offline
    case unknown(String)

    public init(token: String) {
        switch token {
        case "live": self = .live
        case "offline": self = .offline
        default: self = .unknown(token)
        }
    }

    public var token: String {
        switch self {
        case .live: return "live"
        case .offline: return "offline"
        case .unknown(let raw): return raw
        }
    }

    /// True when serving counters are structurally zero and must not be read as
    /// measurements.
    public var countersAreStructural: Bool { self != .live }
}

extension StatusSource: Decodable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self.init(token: raw)
    }
}

/// Health of the account's most recent quota probe.
///
/// Rust owns these tokens (`ProbeStatus::as_str`, src/records/probe.rs): `never`, `ok`,
/// `error`, `timeout`, `rate-limited`. They are enumerated here rather than
/// pattern-matched as strings so a variant this build has not seen lands in
/// ``unknown(_:)`` deliberately, instead of being mistaken for a good probe.
///
/// The distinction that matters to the capacity summary is ``never`` versus
/// everything else. `error`, `timeout` and `rate-limited` all *keep the
/// last-learned quota bar* — src/records/probe.rs:252-256 is explicit that a probe 429
/// leaves serving quota untouched — so those rows still carry a real
/// measurement. `never` means the account has never been probed at all (or is
/// not an OAuth account), and its `quotaState: "ok"` is a Rust `#[default]`,
/// not an observation.
public enum ProbeState: Equatable, Sendable {
    case never
    case ok
    case error
    case timeout
    case rateLimited
    case unknown(String)

    public init(token: String) {
        switch token {
        case "never": self = .never
        case "ok": self = .ok
        case "error": self = .error
        case "timeout": self = .timeout
        case "rate-limited": self = .rateLimited
        default: self = .unknown(token)
        }
    }

    /// The raw wire token, round-tripped so an unknown variant is still displayable.
    public var token: String {
        switch self {
        case .never: return "never"
        case .ok: return "ok"
        case .error: return "error"
        case .timeout: return "timeout"
        case .rateLimited: return "rate-limited"
        case .unknown(let raw): return raw
        }
    }

    /// True when this account has been probed at least once, so its numbers can
    /// be the result of an observation rather than of a default.
    ///
    /// An unrecognised token answers `false`: an unseen probe state is not
    /// evidence of anything, and understating capacity is the safe direction.
    public var hasBeenProbed: Bool {
        switch self {
        case .never, .unknown: return false
        case .ok, .error, .timeout, .rateLimited: return true
        }
    }

    /// The probe ran and came back without a usable reading.
    ///
    /// A strict subset of ``hasBeenProbed``, which is also true for `.ok`. The
    /// panel needs the distinction because "no quota reading" has two causes
    /// with two different remedies, and only one of them is what the UNMEASURED
    /// pill means. `Tok.unmeasured` is documented as *never probed* — the remedy
    /// is to wait for the first sweep. A probe that ran and errored is a
    /// different fact, and its remedy is to look at why; labelling it
    /// "unmeasured" tells the operator to wait for something that already
    /// happened.
    ///
    /// `.unknown` is deliberately NOT a failure. An unrecognised token is a
    /// state this build cannot name — which is what `Tok.unknown` exists for —
    /// and calling it a failure would assert an observation nobody made.
    public var isFailure: Bool {
        switch self {
        case .error, .timeout, .rateLimited: return true
        case .never, .ok, .unknown: return false
        }
    }
}

extension ProbeState: Decodable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self.init(token: raw)
    }
}

/// The upstream an account, or a session, serves.
///
/// Unlike every enum above, there is no `unknown` case, and that is deliberate: a provider
/// this build cannot name is not a state of a Claude account, so it never becomes one. See
/// decision 7 in this file's header.
public enum Provider: Equatable, Sendable {
    case anthropic
    case codex

    /// The wire token; `src/base/provider.rs` serialises the Rust enum lowercase.
    public var token: String {
        switch self {
        case .anthropic: return "anthropic"
        case .codex: return "codex"
        }
    }

    /// A row's `provider` value, read: absent is Anthropic, every row's provider before the key
    /// existed. A value this build cannot name throws, and costs the row.
    public static func decoding(_ token: String?) throws -> Provider {
        guard let token else { return .anthropic }
        switch token {
        case "anthropic": return .anthropic
        case "codex": return .codex
        default: throw UnknownProviderError(token: token)
        }
    }
}

/// Its description is the unreadable row's reason, word for word: `Fleet.decode` keeps
/// `"\(error)"`.
public struct UnknownProviderError: Error, Equatable, CustomStringConvertible {
    public let token: String
    public var description: String { "provider '\(token)' is newer than this TcrBar" }
}

/// A quota window a Codex plan reports, by the wire's name for it.
public enum QuotaWindowKind: String, Equatable, Sendable {
    case fiveHour
    case sevenDay

    /// The windows a plan reported, in wire order. An unknown name is dropped, never fatal.
    /// A list of nothing but unknown names is not the plan saying it has no window, so it
    /// reads as unknown (`nil`), never as `[]`.
    public static func decoding(_ names: [String]?) -> [QuotaWindowKind]? {
        guard let names else { return nil }
        let kinds = names.compactMap(QuotaWindowKind.init(rawValue:))
        return kinds.isEmpty && !names.isEmpty ? nil : kinds
    }
}

/// Banked resets, without credit identities. Nil is unknown, zero is a reported count.
public struct ResetCredits: Equatable, Sendable, Decodable {
    public let availableCount: UInt64
    public let earliestExpiryMs: Int64?

    public init(availableCount: UInt64, earliestExpiryMs: Int64? = nil) {
        self.availableCount = availableCount
        self.earliestExpiryMs = earliestExpiryMs
    }
}

/// What a banked reset refills, in Claude Code's words (the wire's `kind`).
public enum ResetKind: String, Equatable, Hashable, Sendable, CaseIterable, Comparable {
    case session
    case weekly
    case full
    case fable

    /// `5-hour reset`, `weekly reset`, `full reset`, `Fable reset`.
    public var noun: String {
        switch self {
        case .session: return "5-hour reset"
        case .weekly: return "weekly reset"
        case .full: return "full reset"
        case .fable: return "Fable reset"
        }
    }

    /// The word a card's line counts it by: `2 weekly`, `1 Fable`, `1 5-hour`.
    public var short: String {
        switch self {
        case .session: return "5-hour"
        case .weekly: return "weekly"
        case .full: return "full"
        case .fable: return "Fable"
        }
    }

    /// The wire's order, which the line follows: session, weekly, full, Fable.
    public static func < (lhs: ResetKind, rhs: ResetKind) -> Bool { lhs.rank < rhs.rank }

    private var rank: Int {
        switch self {
        case .session: return 0
        case .weekly: return 1
        case .full: return 2
        case .fable: return 3
        }
    }
}

/// The last banked reset tcr spent by itself on an account, because its use-by was under two
/// hours away (`autoReset`; Gil, 2026-11-17). The server keeps it a day. A kind or outcome
/// this build cannot name decodes as no record at all, never a guessed one.
public struct AutoReset: Equatable, Sendable, Decodable {
    public enum Outcome: String, Equatable, Sendable {
        case applied, needsLimit, notUsableYet, alreadyUsed, noneLeft, failed
    }

    public let kind: ResetKind
    public let atMs: Int64
    public let outcome: Outcome

    public init(kind: ResetKind, atMs: Int64, outcome: Outcome) {
        self.kind = kind
        self.atMs = atMs
        self.outcome = outcome
    }

    private enum CodingKeys: String, CodingKey { case kind, atMs, outcome }

    /// Decodes a record, or throws for one whose kind or outcome is unknown, which the
    /// account decoder turns into `nil` (`Account.autoReset`).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let kind = ResetKind(rawValue: try c.decode(String.self, forKey: .kind)),
            let outcome = Outcome(rawValue: try c.decode(String.self, forKey: .outcome))
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "an auto reset this build cannot name")
        }
        self.init(kind: kind, atMs: try c.decode(Int64.self, forKey: .atMs), outcome: outcome)
    }
}

/// A limited-time offer under which usage counts for less toward the limits, as
/// `usagePromo` carries it. The CLI decides who has it and when it ends
/// (`tcr_status_wire::usage_promo`), and sends no key once it is over.
public struct UsagePromo: Equatable, Sendable, Decodable {
    /// How many times further usage goes: at 2, a request counts half.
    public let multiplier: Int
    public let endsAtMs: Int64

    public init(multiplier: Int, endsAtMs: Int64) {
        self.multiplier = multiplier
        self.endsAtMs = endsAtMs
    }

    /// `"2x"`, drawn beside the plan.
    public var label: String { "\(multiplier)x" }

    /// `"2x until 4 Jan"`, the clause the Accounts tab's money line carries.
    public func untilDay(timeZone: TimeZone = .current) -> String {
        "\(label) until \(end("d MMM", timeZone))"
    }

    /// `"2x usage until 4 Jan at 02:00"`, in the reader's own time zone.
    public func detail(timeZone: TimeZone = .current) -> String {
        "\(label) usage until \(end("d MMM 'at' HH:mm", timeZone))"
    }

    private func end(_ pattern: String, _ timeZone: TimeZone) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = timeZone
        format.dateFormat = pattern
        return format.string(from: Date(timeIntervalSince1970: Double(endsAtMs) / 1000))
    }
}

/// A Claude account's banked limit resets, as `bankedResets` carries them: no grant ids.
/// `eligible == false` is Anthropic not saying what the account holds (e.g. reason
/// `surface`): unknown, never zero. A grant of a kind this build cannot name is dropped, so
/// a newer server never costs the row.
public struct BankedResets: Equatable, Sendable, Decodable {
    public let eligible: Bool
    public let reason: String?
    public let grants: [BankedReset]

    public init(eligible: Bool, reason: String? = nil, grants: [BankedReset] = []) {
        self.eligible = eligible
        self.reason = reason
        self.grants = grants
    }

    private enum CodingKeys: String, CodingKey { case eligible, reason, grants }

    private struct AnyGrant: Decodable {
        let grant: BankedReset?
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: BankedReset.CodingKeys.self)
            guard let kind = ResetKind(rawValue: try c.decode(String.self, forKey: .kind)) else {
                grant = nil
                return
            }
            grant = BankedReset(
                kind: kind, resetsLeft: try c.decode(UInt32.self, forKey: .resetsLeft),
                usableNow: try c.decodeIfPresent(Bool.self, forKey: .usableNow) ?? false,
                paused: try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false,
                requiresLimit: try c.decodeIfPresent(Bool.self, forKey: .requiresLimit) ?? false,
                endsAtMs: try c.decodeIfPresent(Int64.self, forKey: .endsAtMs))
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eligible = try c.decode(Bool.self, forKey: .eligible)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        grants = (try c.decodeIfPresent([AnyGrant].self, forKey: .grants) ?? []).compactMap(\.grant)
    }
}

/// One grant of banked resets.
public struct BankedReset: Equatable, Sendable {
    public let kind: ResetKind
    public let resetsLeft: UInt32
    public let usableNow: Bool
    public let paused: Bool
    /// Usable only once the window it refills is at its limit.
    public let requiresLimit: Bool
    public let endsAtMs: Int64?

    fileprivate enum CodingKeys: String, CodingKey {
        case kind, resetsLeft, usableNow, paused, requiresLimit, endsAtMs
    }

    public init(
        kind: ResetKind, resetsLeft: UInt32, usableNow: Bool = true, paused: Bool = false,
        requiresLimit: Bool = false, endsAtMs: Int64? = nil
    ) {
        self.kind = kind
        self.resetsLeft = resetsLeft
        self.usableNow = usableNow
        self.paused = paused
        self.requiresLimit = requiresLimit
        self.endsAtMs = endsAtMs
    }
}

/// A Codex account's ChatGPT credits, as the server last read them.
public struct CodexCredits: Equatable, Sendable, Decodable {
    public let hasCredits: Bool
    public let unlimited: Bool
    /// ChatGPT's own string (`"12.50"`), drawn as it came and never parsed.
    public let balance: String?

    public init(hasCredits: Bool, unlimited: Bool, balance: String? = nil) {
        self.hasCredits = hasCredits
        self.unlimited = unlimited
        self.balance = balance
    }
}

/// Whether tcr can pool the codex on this Mac, as the CLI works it out. It is the same on
/// every Codex row.
public struct CodexRoute: Equatable, Sendable, Decodable {
    /// `true` carries no ``code`` and no ``reason``.
    public let pooled: Bool
    /// Why it is not pooled, as a code.
    public let code: String?
    /// Why it is not pooled, in words.
    public let reason: String?
    /// The upstream Codex requests go to, set only when it is not the default one.
    public let upstream: String?

    public init(pooled: Bool, code: String? = nil, reason: String? = nil, upstream: String? = nil) {
        self.pooled = pooled
        self.code = code
        self.reason = reason
        self.upstream = upstream
    }
}

/// The Codex requests tcr refused or did not pool in the last ten minutes. It is the same on
/// every Codex row.
public struct CodexTraffic: Equatable, Sendable, Decodable {
    /// The 429s tcr itself answered a Codex request with in the last ten minutes.
    public let refused10m: Int
    /// The last of those refusals' error type.
    public let lastRefusal: String?
    /// When that last refusal was sent, in unix ms.
    public let lastRefusalAtMs: Int64?
    /// Requests relayed on the client's own credential, because they carried a routing
    /// header, in the last ten minutes.
    public let unpooled10m: Int

    public init(
        refused10m: Int, lastRefusal: String? = nil, lastRefusalAtMs: Int64? = nil,
        unpooled10m: Int
    ) {
        self.refused10m = refused10m
        self.lastRefusal = lastRefusal
        self.lastRefusalAtMs = lastRefusalAtMs
        self.unpooled10m = unpooled10m
    }
}

/// Rendering for the quota fractions.
///
/// Lives in the core rather than in the view because the *honesty* rule it
/// encodes — an absent measurement never renders as a number — is a property of
/// the data, and a view-private formatter cannot be tested.
public enum QuotaFormat {
    /// One summary-line phrase with its internal spaces made non-breaking, so
    /// a numbers line that overflows the panel wraps BETWEEN phrases and never
    /// inside one.
    ///
    /// Without it the line breaks at whichever space sits at the panel edge.
    /// The Tools tab rendered "... 5 err" on one line and "today - 31 timed
    /// out" on the next, which reads as if "today" qualified the timeouts.
    /// Only the " - " separator between phrases keeps ordinary spaces: that is
    /// the one place a break is wanted.
    public static func unbreakable(_ phrase: String) -> String {
        phrase.replacingOccurrences(of: " ", with: "\u{00A0}")
    }

    /// The label for a not-measured value. Matches what the CLI prints for the
    /// same case, and what `cacheHitRatio` has always rendered here.
    public static let notMeasured = "n/a"

    /// What a share nobody could compute prints as. Distinct from
    /// ``notMeasured``: the model's TRAFFIC was measured — it is only its cost,
    /// and therefore its share of a cost total, that this build cannot price.
    public static let unknownShare = "?"

    /// `0.42` → `"42%"`; `nil` → `"n/a"`.
    ///
    /// A nil fraction must never come back as `"0%"`. Zero is a measurement
    /// meaning "nothing spent"; nil means "nothing known", and the two lead an
    /// operator to opposite decisions.
    public static func percent(_ value: Double?) -> String {
        guard let value else { return notMeasured }
        return "\(Int((value * 100).rounded()))%"
    }

    /// ``percent(_:)`` for a share of a whole, where a positive value too small
    /// to round to one percent prints `"<1%"` rather than `"0%"`.
    ///
    /// The header names EVERY model now, so this case is no longer hypothetical:
    /// a fleet spending $5,000 on opus and $1.55 on haiku puts a 0.02% slice on
    /// the line, and `haiku-4-5 0%` claims the model served nothing today. It
    /// served; it is simply cheap. That is the same distinction ``percent(_:)``
    /// keeps between `nil` and zero, one level down — here both ends are
    /// measured, and the rounding is what would invent the zero.
    ///
    /// A share that IS zero still prints `"0%"`, because that is what it is.
    public static func share(_ value: Double?) -> String {
        guard let value else { return notMeasured }
        if value > 0 && (value * 100).rounded() == 0 { return "<1%" }
        return percent(value)
    }

    /// `102` → `"102"`; `nil` → `"n/a"`.
    ///
    /// The `Int` counterpart to ``percent(_:)``, for a serving counter that
    /// is a QUANTITY in its own right — `requests` on the wire, `null` on
    /// `source == "offline"` — same honesty rule, same reason: `nil` means
    /// "not measured right now", and defaulting it to `0` at the call site
    /// (`\(value ?? 0)`) would silently turn that absence into a claimed
    /// zero-traffic reading, the exact mistake this whole formatter family
    /// exists to rule out. It also exists so `FleetView.swift` never
    /// interpolates a raw `Int?` directly — Swift's default `Optional`
    /// interpolation prints `"Optional(102)"`, a warning-flagged bug that
    /// fires on the STATIC type regardless of whether the value is present,
    /// so `guard`-and-format here is not only the honest choice but the only
    /// one the compiler doesn't complain about.
    ///
    /// NOT used for `streamErrorCount`: that field is a MODIFIER on an error
    /// string already being displayed, not a quantity worth naming on its
    /// own, so its call site suppresses the count entirely on `nil` rather
    /// than printing `"n/a×"` — see the comment at that call site.
    public static func count(_ value: Int?) -> String {
        guard let value else { return notMeasured }
        return "\(value)"
    }

    /// `0.42` → `"$0.42"`; `12.4157` → `"$12.4"`; `120.4` → `"$120"`;
    /// `nil` → `"n/a"`.
    ///
    /// Decimals shrink as the number grows, so a cost keeps two useful figures
    /// at every size and never spends panel width on digits nobody reads: two
    /// decimals under `$10`, one under `$100`, none above. A whole fleet's day
    /// and one account's window go through the SAME formatter, so two costs in
    /// the panel can always be compared without checking how each was rounded.
    ///
    /// `nil` is `"n/a"` for the reason every formatter in this enum gives:
    /// `costUsd` is `null` on the wire when a bucket served requests and not
    /// one of them could be priced (`src/records/usage/mod.rs`'s `to_wire`), and `"$0.00"`
    /// would report "this traffic was free" about traffic nobody could price.
    /// A zero that IS measured still prints `"$0.00"` — that is a real reading.
    ///
    /// The band is chosen from the ROUNDED figure, not the raw one. Picking it
    /// first printed `"$100.0"` for `99.96` and `"$10.00"` for `9.996`: three
    /// useful figures, one more than this rule promises, on exactly the values
    /// that sit under a band's ceiling. ``bandAfterRounding(_:band:printedMagnitude:)``
    /// is that re-pass, shared with ``tokens(_:)``.
    public static func usd(_ value: Double?) -> String {
        guard let value else { return notMeasured }
        let decimals = bandAfterRounding(
            abs(value),
            band: usdDecimals(for:),
            printedMagnitude: { decimals, magnitude in
                Double(String(format: "%.\(decimals)f", magnitude)) ?? magnitude
            })
        return "$" + grouped(String(format: "%.\(decimals)f", value))
    }

    /// `24677` → `"24,677"` — a plain count, grouped. The Tools tab wrote
    /// `24677 calls` one line under its own header's `24,677`: the same number,
    /// twice, in two formats, on one screen.
    public static func count(_ value: Int) -> String {
        grouped(String(value))
    }

    /// `1190.4` → `"1,190.4"`: thousands separators on the integer part.
    ///
    /// The panel wrote `$1190` beside a mockup that writes `$1,190` — four
    /// digits is exactly where an amount stops being readable at a glance, and a
    /// fleet's weekly spend lives there. Grouped here, in the one formatter every currency figure on the
    /// panel goes through, rather than at the call sites that noticed.
    ///
    /// A literal `,`, not the locale's separator: every other figure this type
    /// prints is built with `String(format:)` and a `.` decimal point, so a
    /// locale-aware separator here would produce `1.190,4` in one half of the
    /// same line and `2.1s` in the other.
    static func grouped(_ formatted: String) -> String {
        let negative = formatted.hasPrefix("-")
        let body = negative ? String(formatted.dropFirst()) : formatted
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let integer = parts.first, integer.count > 3 else { return formatted }
        var digits: [Character] = []
        for (offset, character) in integer.reversed().enumerated() {
            if offset > 0, offset % 3 == 0 { digits.append(",") }
            digits.append(character)
        }
        let head = String(digits.reversed())
        let tail = parts.count > 1 ? "." + parts[1] : ""
        return (negative ? "-" : "") + head + tail
    }

    private static func usdDecimals(for magnitude: Double) -> Int {
        magnitude < 10 ? 2 : (magnitude < 100 ? 1 : 0)
    }

    /// The band a magnitude should PRINT at, chosen from the magnitude it has
    /// after being rounded at the band its raw magnitude selects.
    ///
    /// Both formatters below need this and each used to carry its own pass,
    /// which is how they drifted: ``usd(_:)`` re-picked its decimal count and
    /// ``tokens(_:)`` re-picked only its unit, so `tokens(9_999)` printed
    /// `"10.0k"` — three useful figures and five characters, the exact defect
    /// the re-pass exists to remove — while `usd(9.996)` printed `"$10.0"`
    /// correctly. One helper, one rule, one place to fix.
    ///
    /// `band` maps a magnitude to whatever the caller renders at: a decimal
    /// count for money, a unit-and-decimals pair for token counts.
    /// `printedMagnitude` maps a band back to the figure printing at that band
    /// would actually yield, which is what the second pass reads.
    ///
    /// ONE re-pass, not a loop: rounding can lift a figure across one band, and
    /// the figure it lifts to is exactly `1000` (or `10`, or `100`) of the next
    /// unit, which is never itself rounded up again.
    static func bandAfterRounding<Band>(
        _ magnitude: Double,
        band: (Double) -> Band,
        printedMagnitude: (Band, Double) -> Double
    ) -> Band {
        band(printedMagnitude(band(magnitude), magnitude))
    }

    /// `812` → `"812"`; `48_000` → `"48k"`; `1_240_000` → `"1.2M"`;
    /// `nil` → `"n/a"`.
    ///
    /// Token counts run to eight digits and the card has room for four, so a
    /// raw count truncates the line it sits on. One decimal below ten of a
    /// unit (`1.2k`, `1.2M`), none above it (`48k`, `12M`): the same
    /// two-useful-figures rule ``usd(_:)`` follows, for the same reason.
    ///
    /// `nil` → `"n/a"`, never `"0"`: an absent count is not a count of zero.
    ///
    /// BOTH the unit and the decimal count come from the ROUNDED figure, the
    /// same rule ``usd(_:)`` follows through the same
    /// ``bandAfterRounding(_:band:printedMagnitude:)`` pass. Taking either from
    /// the raw count broke the rule in its own way: the unit printed `"1000k"`
    /// for `999_950`, a unit one band below the figure it names, and the
    /// decimals printed `"10.0k"` for `9_999`, five characters and three
    /// useful figures on a line this function exists to keep to four and two.
    ///
    /// The ladder ends at `T`. A count that would round to `1000T` prints
    /// verbatim, because there is no named unit above it — that needs about
    /// 1e15 tokens in one bucket, and inventing a `P` for it would be a band
    /// nobody can read rather than a fix.
    public static func tokens(_ value: Int?) -> String {
        guard let value else { return notMeasured }
        let band = bandAfterRounding(
            abs(Double(value)),
            band: tokenBand(for:),
            printedMagnitude: { band, magnitude in
                let unit = magnitude / tokenBands[band.unit].divisor
                let printed = Double(String(format: "%.\(band.decimals)f", unit)) ?? unit
                return printed * tokenBands[band.unit].divisor
            })
        guard band.unit > 0 else { return "\(value)" }
        let unit = Double(value) / tokenBands[band.unit].divisor
        return String(format: "%.\(band.decimals)f", unit) + tokenBands[band.unit].suffix
    }

    private static let tokenBands: [(divisor: Double, suffix: String)] = [
        (1, ""), (1_000, "k"), (1_000_000, "M"), (1_000_000_000, "G"),
        (1_000_000_000_000, "T"),
    ]

    /// The largest unit this magnitude reaches, and the decimals that unit
    /// prints at — one below ten of the unit, none above, which is the
    /// two-useful-figures rule ``usd(_:)`` states.
    private static func tokenBand(for magnitude: Double) -> (unit: Int, decimals: Int) {
        var unit = 0
        while unit + 1 < tokenBands.count, magnitude >= tokenBands[unit + 1].divisor {
            unit += 1
        }
        return (unit, magnitude / tokenBands[unit].divisor < 10 ? 1 : 0)
    }

    /// `"claude-sonnet-4-5-20250929"` → `"sonnet-4-5"`;
    /// `"claude-opus-5"` → `"opus-5"`; anything else, verbatim.
    ///
    /// Two removals and no third: the `claude-` prefix, which every model in
    /// this fleet shares and which therefore distinguishes nothing, and a
    /// trailing eight-digit release date, which is the same model. What is
    /// left is the part a reader uses to tell one line from another. An id
    /// this rule does not recognise is printed unchanged rather than guessed
    /// at — a shortened name nobody can look up is worse than a long one.
    public static func modelLabel(_ id: String) -> String {
        var label = id
        if label.hasPrefix("claude-") { label.removeFirst("claude-".count) }
        if let dash = label.lastIndex(of: "-") {
            let tail = label[label.index(after: dash)...]
            if tail.count == 8 && tail.allSatisfy(\.isNumber) {
                label = String(label[..<dash])
            }
        }
        return label
    }

    /// `(3, "overloaded_error")` → `"3× overloaded_error"`;
    /// `(nil, "overloaded_error")` → `"overloaded_error"`;
    /// `(0, "overloaded_error")` → `nil` — nothing to render.
    ///
    /// Deliberately NOT ``count(_:)`` plus a literal `"×"`: a stream-error
    /// count is a MODIFIER on the error string already being displayed, not
    /// a quantity worth naming when it is absent. The error alone is the
    /// actionable fact regardless of how many times it happened, so an
    /// unmeasured count suppresses the multiplier — `"overloaded_error"` —
    /// rather than rendering ``count(_:)``'s `"n/a"` idiom here, which would
    /// read as the broken-English `"n/a× overloaded_error"` and say nothing
    /// `error` alone doesn't already say. Lives here, not inline in the
    /// view, for the same reason every formatter in this enum does: so the
    /// rendered string is a property of the model a test can assert on
    /// directly.
    ///
    /// `Int?` return, not `String`: a MEASURED zero is not a modifier on
    /// anything, it is proof the error has not recurred, and a `"0×
    /// overloaded_error"` line told an operator the opposite of the truth —
    /// the string reads as "this just happened", not "this stopped
    /// happening". The caller drops the whole line on `nil`, exactly the way
    /// it already drops the line when `lastStreamError` itself is absent.
    public static func streamErrorLabel(count: Int?, error: String) -> String? {
        guard let count else { return error }
        guard count > 0 else { return nil }
        return "\(count)× \(error)"
    }

    /// What the quota bar should draw for a fraction.
    ///
    /// The view routes through this rather than branching on the optional
    /// itself, so the rule that matters — a nil fraction is *never* the same
    /// drawing as `0.0` — is a property of the model and can be tested. A
    /// zero-width fill and an unmeasured account look identical on screen, and
    /// they mean opposite things. The fraction is *utilization*, so a zero-width
    /// fill is the most headroom there is — nothing spent — while the other
    /// account has simply never been asked.
    public enum BarFill: Equatable, Sendable {
        /// A real reading, clamped to `0...1` for drawing. The numeric label
        /// beside the bar still shows the unclamped figure.
        case measured(Double)
        /// No reading exists. Drawn as an explicit empty track, not as zero.
        case unmeasured
    }

    public static func barFill(_ value: Double?) -> BarFill {
        guard let value else { return .unmeasured }
        return .measured(min(max(value, 0), 1))
    }

    /// `"in 2h 14m"`, or nil when there is nothing to count down to.
    ///
    /// It read `"resets in 2h 14m"` until the card became one line per window.
    /// The caption now follows that window's own percentage (`5h 94% in 2h
    /// 14m`), where the only thing a countdown can count down to is the reset.
    /// The seven characters of `"resets "` are also 35 of the roughly 300pt
    /// that line has, and with them the counters beside it truncated to
    /// `102 req ·…` — a measured fact dropped for a word the context supplies.
    ///
    /// `nil` in → `nil` out — never a placeholder — the same house rule
    /// ``percent(_:)`` states above: an absent measurement never renders as
    /// a fabricated value. A reset at or before `now` also yields `nil`: the
    /// Rust side only ever sends future resets, but a wire value can age
    /// between poll and draw, so this formatter enforces the same "future
    /// only" rule the server already applies, rather than trusting the wire.
    /// Routes through ``HeldWindow/duration(minutes:)`` — the codebase's
    /// single answer to "how long" — instead of growing a second duration
    /// formatter. `now` is a required parameter, not a default, so every
    /// test stays deterministic.
    public static func resetCaption(resetAtMs: Int64?, now: Date) -> String? {
        guard let duration = durationUntilReset(resetAtMs: resetAtMs, now: now) else { return nil }
        return "in \(duration)"
    }

    /// `"resets 3h 2m"` — the quota grid's own trailing column
    /// (`docs/design/panel-tabs-mockup.html`'s `.q .resets`, panel-parity
    /// finding: "the quota grid's trailing column always `resets …`").
    ///
    /// A second formatter rather than a second caller of ``resetCaption``
    /// re-spelled at the call site: that string is shared with the Fable
    /// weekly caption (``Account/fableWeeklyLabel``), which sits after an
    /// unlabelled percentage ("fable 71% · in 4d 12h") where "resets" would
    /// read as a second, competing verb. The 5h/7d quota rows dropped the
    /// word entirely when the card went to one line per window (see
    /// ``resetCaption``'s own doc-comment on the width that cost); now that
    /// the spend figure that used to compete for the same row moved onto
    /// the account's plan line (`FleetView.designationsLine`), the row has
    /// the width back and the column can say what it means again — every
    /// row in the grid, the same word, so the column is one meaning.
    public static func resetsCaption(resetAtMs: Int64?, now: Date) -> String? {
        guard let duration = durationUntilReset(resetAtMs: resetAtMs, now: now) else { return nil }
        return "resets \(duration)"
    }

    /// `"94% used, near the limit, resets 47m"` — everything a quota row draws,
    /// as the one string its `accessibilityValue` speaks.
    ///
    /// The row's per-window verdict rides on HUE in pixels: the bar's fill and
    /// the reset caption both turn amber at the near threshold and red past it,
    /// and measured off the shipped build two rows with identical wording
    /// differed only by `#ffd16b` against `#94928d`. None of that reaches a
    /// listener, so the state word is spoken here.
    ///
    /// The reset countdown is the row's one actionable fact, and an
    /// `accessibilityLabel` that names the window overrode the combined
    /// children that used to carry it — so it was spoken by nobody at all.
    ///
    /// `state` is `nil` for a window nothing has measured, which is a different
    /// sentence, not a missing clause: `"never measured"` rather than a `"0%"`
    /// that reads as a reading.
    public static func spokenWindowValue(
        value: Double?, state: QuotaState?, resetAtMs: Int64?, now: Date
    ) -> String {
        var parts: [String] = []
        if value == nil && state == nil {
            parts.append("never measured")
        } else {
            parts.append("\(percent(value)) used")
            if let state { parts.append(state.spokenWord) }
        }
        if let caption = resetsCaption(resetAtMs: resetAtMs, now: now) { parts.append(caption) }
        return parts.joined(separator: ", ")
    }

    /// `300` → `"5h"`, `10080` → `"7d"`, `43200` → `"30d"`, `90` → `"90m"`: a quota
    /// window's label from its length in minutes.
    ///
    /// A ChatGPT plan says how long each of its windows is, and the label a row wears is
    /// the reset horizon the operator plans around: a 30-day window drawn as `7d` would
    /// read a month as a week. Whole days print as days, whole hours as hours, and
    /// anything else in minutes, so the label is always exact. The caller passes a
    /// positive length; a row without one keeps its fixed label
    /// (``Account/windowLabel(for:)``).
    public static func windowLabel(minutes: Int) -> String {
        if minutes % 1440 == 0 { return "\(minutes / 1440)d" }
        if minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }

    /// `"7d"` → `"7d window"`: what a quota row's label speaks as. One function, so a
    /// row whose label follows its window's length speaks that length too.
    public static func spokenWindowLabel(_ label: String) -> String {
        "\(label) window"
    }

    /// Shared guard: `nil` in → `nil` out, never a placeholder — the same
    /// house rule ``percent(_:)`` states above. A reset at or before `now`
    /// also yields `nil`: the Rust side only ever sends future resets, but a
    /// wire value can age between poll and draw, so this enforces the same
    /// "future only" rule the server already applies rather than trusting
    /// the wire. Routes through ``HeldWindow/duration(minutes:)`` — the
    /// codebase's single answer to "how long" — instead of growing a second
    /// duration formatter. `now` is a required parameter, not a default, so
    /// every test stays deterministic.
    private static func durationUntilReset(resetAtMs: Int64?, now: Date) -> String? {
        guard let resetAtMs else { return nil }
        let resetAt = Date(timeIntervalSince1970: Double(resetAtMs) / 1000)
        let seconds = resetAt.timeIntervalSince(now)
        guard seconds > 0 else { return nil }
        let minutes = Int((seconds / 60).rounded())
        guard minutes > 0 else { return nil }
        return HeldWindow.duration(minutes: minutes)
    }
}

/// One rate-limit window currently holding an account out of rotation.
public struct HeldWindow: Decodable, Equatable, Sendable {
    public let window: String
    public let minutesUntilReset: Int
    public let resetAtMs: Int64

    public init(window: String, minutesUntilReset: Int, resetAtMs: Int64) {
        self.window = window
        self.minutesUntilReset = minutesUntilReset
        self.resetAtMs = resetAtMs
    }

    /// The reset instant. `resetAtMs` is a real unix-millisecond timestamp.
    public var resetAt: Date {
        Date(timeIntervalSince1970: Double(resetAtMs) / 1000)
    }

    /// `"7d · resets Fri 15:00 · in 4d 12h"`, evaluated against the current
    /// clock. Views re-render often enough that reading `Date()` here is fine;
    /// every test goes through ``label(now:calendar:locale:timeZone:)``.
    public var countdownLabel: String { label(now: Date()) }

    /// Both halves of the answer: an absolute time answers *when*, a relative
    /// duration answers *how long*. Live horizons run to several days, where a
    /// bare `"in 108h 46m"` is correct and useless, and a bare `"Fri 15:00"`
    /// hides whether that is this Friday or the next one.
    ///
    /// `window` is rendered verbatim — `"7d"`, `"5h"`, or whatever the Rust side
    /// starts emitting. Nothing here pattern-matches it.
    public func label(
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let relative = Self.duration(minutes: minutesUntilReset)
        guard resetAtMs > 0 else { return "\(window) · in \(relative)" }
        let absolute = Self.absoluteResetLabel(
            resetAt: resetAt,
            now: now,
            calendar: calendar,
            locale: locale,
            timeZone: timeZone
        )
        return "\(window) · resets \(absolute) · in \(relative)"
    }

    /// `45m` under an hour, `2h 46m` under a day, `4d 12h` beyond it.
    ///
    /// The day tier exists because the fleet really does hold accounts out for
    /// 4-plus days: 6526 minutes rendered as `"108h 46m"` is arithmetic, not
    /// information. Precision drops one unit per tier on purpose — nobody plans
    /// around the minutes of a four-day wait.
    public static func duration(minutes: Int) -> String {
        if minutes <= 0 { return "now" }
        let days = minutes / 1440
        if days > 0 {
            let hours = (minutes % 1440) / 60
            return hours == 0 ? "\(days)d" : "\(days)d \(hours)h"
        }
        let hours = minutes / 60
        let rest = minutes % 60
        if hours == 0 { return "\(rest)m" }
        if rest == 0 { return "\(hours)h" }
        return "\(hours)h \(rest)m"
    }

    /// `17:00` today, `tomorrow 23:00` tomorrow, `Fri 15:00` beyond that.
    ///
    /// The clock format comes from the locale, so a 12-hour user sees `3:00 PM`;
    /// nothing here hardcodes `HH:mm`. Past a week a weekday name would wrap
    /// around and mislead — the live fleet's longest horizon is under five days,
    /// so that case is not reachable today, and the relative half of the label
    /// disambiguates it if it ever becomes so.
    public static func absoluteResetLabel(
        resetAt: Date,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        var cal = calendar
        cal.locale = locale
        cal.timeZone = timeZone

        let clock = resetAt.formatted(
            Date.FormatStyle(locale: locale, calendar: cal, timeZone: timeZone).hour().minute()
        )
        if cal.isDate(resetAt, inSameDayAs: now) { return clock }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: now),
            cal.isDate(resetAt, inSameDayAs: tomorrow)
        {
            return "tomorrow \(clock)"
        }
        let weekday = resetAt.formatted(
            Date.FormatStyle(locale: locale, calendar: cal, timeZone: timeZone)
                .weekday(.abbreviated)
        )
        return "\(weekday) \(clock)"
    }
}

/// One bucket of measured traffic — a day, a quota window, an hour, or one
/// model's share of the day (`docs/cli.md`, "The `usage` object on `--json`").
///
/// The four token dimensions are kept apart rather than folded into one number
/// because they bill at four different rates, so a single sum could not be
/// priced at all. That is the opposite of the row-level `inputTokens`, which is
/// the QUOTA counter and deliberately folds them together — see
/// ``Account/inputTokens``.
///
/// Every counter here is non-optional, unlike the row-level ones: the Rust side
/// writes all eight keys whenever it writes a bucket at all, so a missing key is
/// a shape this build does not know how to read, and `Fleet.decode` marking that
/// row unreadable is the honest outcome. `costUsd` is the ONE genuine null. The
/// one key outside those eight is ``reasoningTokens``, which the wire skips at
/// zero, so its absence reads as 0.
public struct UsageTotals: Decodable, Equatable, Sendable {
    public let requests: Int
    /// BASE input only — cache creation and cache reads are the two fields
    /// below, not folded in here.
    public let inputTokens: Int
    /// Tokens spent WRITING the cache, ALL of it — the 5-minute TTL plus the
    /// 1-hour one. The same quantity the row-level counter carries, so the two
    /// can be compared without knowing which TTL a session asked for.
    public let cacheCreationTokens: Int
    /// The part of ``cacheCreationTokens`` written at the 1-hour TTL. A SUBSET,
    /// never an addend: it is broken out because it bills at a different rate,
    /// and summing the two counts every long-TTL write twice.
    public let cacheCreation1hTokens: Int
    /// Tokens served FROM cache.
    public let cacheReadTokens: Int
    public let outputTokens: Int
    /// API list price for this bucket, in dollars — what the traffic WOULD have
    /// cost on the API, never a bill; these accounts are subscriptions.
    ///
    /// `null`, and `nil` here, when the bucket served requests and not one of
    /// them could be priced (`src/records/usage/mod.rs`'s `to_wire`). A bucket with some
    /// priced and some unpriced requests reports the partial sum, and
    /// ``unpricedRequests`` is how a reader knows it is partial. Never render
    /// a `nil` as `$0.00` — see ``QuotaFormat/usd(_:)``.
    ///
    /// A bucket that served NOTHING is `0.0`, not `null`: nothing served is a
    /// measured zero. Read it through ``measuredCost`` rather than directly,
    /// which applies that rule to an older proxy's `null` as well.
    public let costUsd: Double?
    /// Requests whose model has no published rate in this build, and which are
    /// therefore MISSING from ``costUsd``. Non-zero means the cost beside it is
    /// a floor, not a total.
    public let unpricedRequests: Int
    /// When this bucket started, unix milliseconds. Present only on
    /// `usage.window`, which is the only bucket whose start is a fact the
    /// server knows (Anthropic's own reset header), and on a Codex row's
    /// `usage.sevenDayWindow`, whose start the server knows from the weekly
    /// reset; `nil` on `today`, `lastHour` and every per-model bucket, whose
    /// spans are defined by their names.
    public let since: Int64?
    /// The reasoning tokens a Codex response reported, broken out of
    /// ``outputTokens``. 0 for every Anthropic bucket and for an older server,
    /// because the wire skips it at zero.
    public let reasoningTokens: Int

    public init(
        requests: Int,
        inputTokens: Int,
        cacheCreationTokens: Int,
        cacheCreation1hTokens: Int,
        cacheReadTokens: Int,
        outputTokens: Int,
        costUsd: Double?,
        unpricedRequests: Int,
        since: Int64? = nil,
        reasoningTokens: Int = 0
    ) {
        self.requests = requests
        self.inputTokens = inputTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.cacheCreation1hTokens = cacheCreation1hTokens
        self.cacheReadTokens = cacheReadTokens
        self.outputTokens = outputTokens
        self.costUsd = costUsd
        self.unpricedRequests = unpricedRequests
        self.since = since
        self.reasoningTokens = reasoningTokens
    }

    private enum CodingKeys: String, CodingKey {
        case requests, inputTokens, cacheCreationTokens, cacheCreation1hTokens, cacheReadTokens
        case outputTokens, costUsd, unpricedRequests, since, reasoningTokens
    }

    /// Hand-written for ``reasoningTokens`` alone, whose absence is 0. Every other key
    /// decodes exactly as the synthesised decoder did: `decode` for the seven counters,
    /// `decodeIfPresent` for `costUsd` and `since`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requests = try c.decode(Int.self, forKey: .requests)
        inputTokens = try c.decode(Int.self, forKey: .inputTokens)
        cacheCreationTokens = try c.decode(Int.self, forKey: .cacheCreationTokens)
        cacheCreation1hTokens = try c.decode(Int.self, forKey: .cacheCreation1hTokens)
        cacheReadTokens = try c.decode(Int.self, forKey: .cacheReadTokens)
        outputTokens = try c.decode(Int.self, forKey: .outputTokens)
        costUsd = try c.decodeIfPresent(Double.self, forKey: .costUsd)
        unpricedRequests = try c.decode(Int.self, forKey: .unpricedRequests)
        since = try c.decodeIfPresent(Int64.self, forKey: .since)
        reasoningTokens = try c.decodeIfPresent(Int.self, forKey: .reasoningTokens) ?? 0
    }

    /// Two buckets added, for summing rows into a fleet total.
    ///
    /// Cost follows the server's own rule (`src/records/usage/mod.rs`'s `Totals::add` and
    /// `to_wire`): a priced side plus an unpriced one is the PARTIAL sum, with
    /// ``unpricedRequests`` carrying the caveat, and the result is `nil` only
    /// when neither side had a price at all. Adding a `nil` as `0` would turn
    /// "nobody could price this" into "this was free". ``since`` is dropped: a
    /// sum of two buckets has no single start instant.
    public func adding(_ other: UsageTotals) -> UsageTotals {
        UsageTotals(
            requests: requests + other.requests,
            inputTokens: inputTokens + other.inputTokens,
            cacheCreationTokens: cacheCreationTokens + other.cacheCreationTokens,
            cacheCreation1hTokens: cacheCreation1hTokens + other.cacheCreation1hTokens,
            cacheReadTokens: cacheReadTokens + other.cacheReadTokens,
            outputTokens: outputTokens + other.outputTokens,
            costUsd: UsageTotals.addCost(costUsd, other.costUsd),
            unpricedRequests: unpricedRequests + other.unpricedRequests,
            since: nil,
            reasoningTokens: reasoningTokens + other.reasoningTokens
        )
    }

    /// `nil + nil == nil`; anything else is the sum of what was priced.
    public static func addCost(_ lhs: Double?, _ rhs: Double?) -> Double? {
        switch (lhs, rhs) {
        case (nil, nil): return nil
        case (let a?, let b?): return a + b
        case (let a?, nil): return a
        case (nil, let b?): return b
        }
    }

    /// Cache reads over everything that could have been an input token —
    /// base input, cache writes and cache reads. `nil` when that denominator is
    /// zero, the same honest-null rule ``Account/cacheHitRatio`` follows: no
    /// input means no ratio was measured, not a ratio of zero.
    ///
    /// ``cacheCreation1hTokens`` is NOT added: it is a subset of
    /// ``cacheCreationTokens``, not a second dimension beside it, and adding
    /// both counted every 1-hour cache write twice — which understated the hit
    /// rate on exactly the accounts using the long TTL.
    public var cacheHitRatio: Double? {
        let denominator = inputTokens + cacheCreationTokens + cacheReadTokens
        guard denominator > 0 else { return nil }
        return Double(cacheReadTokens) / Double(denominator)
    }

    /// The cost to RENDER for this bucket: ``costUsd`` when the server priced
    /// it, `0` when the bucket served nothing at all, and `nil` only when
    /// requests were served and none of them could be priced.
    ///
    /// A bucket with zero requests is a measured zero — nothing was served, so
    /// nothing was spent — and `"n/a"` is the token this panel reserves for
    /// "this traffic could not be priced". The two states must not look alike,
    /// and they did: the day accumulator holds the previous day until the first
    /// request of the new one lands, so every night between midnight and that
    /// request the header read `n/a today` about a fleet that was simply idle.
    ///
    /// The server now sends `0.0` for that case (`src/records/usage/mod.rs`, `Totals` with
    /// no requests), so this is also what keeps an OLDER proxy's `null` from
    /// reading as unpriceable traffic — the same forward-compat contract every
    /// other field here follows.
    public var measuredCost: Double? {
        if let costUsd { return costUsd }
        return requests == 0 ? 0 : nil
    }
}

/// An account's daily spending limit (`usage.spendLimit`), set by the owner in
/// the tcr config.
public struct SpendLimit: Decodable, Equatable, Sendable {
    public let limitUsd: Double
    /// The server's own verdict on today's spend: `ok`, `near` past 80%, or
    /// `reached`, when the account takes no new conversation until midnight on
    /// the server's machine. Kept as the wire token, so a later server's new
    /// state still decodes.
    public let state: String

    public var isNear: Bool { state == "near" }
    public var isReached: Bool { state == "reached" }
}

/// One account's measured spend — the `usage` object on its row.
///
/// `nil` on ``Account/usage`` means NOT MEASURED, never "spent nothing", and
/// the two causes are both ordinary: the row came from the offline path, where
/// there is no serving process to aggregate anything, or the proxy that
/// answered was built before this field existed — which is the routine state
/// here, since the binary on disk is rebuilt on merge while the live process
/// keeps serving until someone restarts it. `source` on the same row says
/// which. Synthesized `Decodable` calls `decodeIfPresent` for an `Optional`
/// property, so the older server's missing key yields `nil` rather than
/// throwing the whole row away — the same forward-compat contract `groups`
/// and the per-window states already follow.
public struct UsageRow: Decodable, Equatable, Sendable {
    /// The local calendar day of the machine the SERVER runs on.
    public let today: UsageTotals
    /// This account's current 5-hour quota window, read from Anthropic's own
    /// reset header. `nil` when that reset is unknown, because then the
    /// window's start cannot be named — a different fact from "the window is
    /// empty", and the card falls back to ``today`` rather than drawing a zero.
    public let window: UsageTotals?
    /// The trailing 60 minutes. Burn rate is `lastHour.costUsd` per hour, by
    /// definition — no division, no assumed span.
    public let lastHour: UsageTotals
    /// ``today``, split by model id. Keys are raw ids (`claude-opus-5`);
    /// ``QuotaFormat/modelLabel(_:)`` shortens them for display.
    public let todayByModel: [String: UsageTotals]
    /// On a Codex row with a known weekly reset, the current weekly window,
    /// whose `since` is when it started. Otherwise `nil`, and a tail falls back
    /// to ``today``.
    public let sevenDayWindow: UsageTotals?
    /// The daily spending limit the owner set for this account, held against
    /// ``today``. `nil` when there is none, and from an older server.
    public let spendLimit: SpendLimit?

    public init(
        today: UsageTotals,
        window: UsageTotals?,
        lastHour: UsageTotals,
        todayByModel: [String: UsageTotals],
        sevenDayWindow: UsageTotals? = nil,
        spendLimit: SpendLimit? = nil
    ) {
        self.today = today
        self.window = window
        self.lastHour = lastHour
        self.todayByModel = todayByModel
        self.sevenDayWindow = sevenDayWindow
        self.spendLimit = spendLimit
    }

    /// `"$41.20 of $50.00 daily limit"`, or `nil` with no limit. Traffic tcr has
    /// no price for is not in the figure, so a day with none priced reads
    /// `"Daily limit $50.00, spend not known"`, never `$0`.
    public var spendLimitText: String? {
        guard let spendLimit else { return nil }
        let limit = QuotaFormat.usd(spendLimit.limitUsd)
        guard let cost = today.measuredCost else {
            return "Daily limit \(limit), spend not known"
        }
        return "\(QuotaFormat.usd(cost)) of \(limit) daily limit"
    }

    /// The bucket the card's 5h line shows: this account's own quota window
    /// when the server could name its start, else the day. Never `nil` — a row
    /// that carries `usage` at all has a `today`.
    ///
    /// Read ``windowOrTodaySpan`` with it. The fallback is up to 24 hours of
    /// spend rendered beside a 5-hour percentage and a 5-hour countdown, and
    /// unmarked it reads as the window's — three times the true burn rate, late
    /// in the day. Every label built from this bucket says which span it is.
    public var windowOrToday: UsageTotals { window ?? today }

    /// Which span ``windowOrToday`` returned. `.day` is the fallback, and no
    /// string built from a `.day` bucket may say "window".
    public var windowOrTodaySpan: UsageSpan { window == nil ? .day : .window }

    /// The span a rendered figure covers — the discriminator that keeps a day
    /// figure from wearing the `5h` row's label.
    public enum UsageSpan: Equatable, Sendable {
        case window, day
    }
}

/// One account row of `tcr status --json`.
/// One tool call the proxy has observed on the wire — either still
/// `running` or one of a session's `slowest` (F1). The two arrays carry different halves of the
/// same fact: a running call has ``startedMs`` and no ``seconds`` yet, a
/// slowest call has ``seconds``/``endedMs`` and no ``startedMs`` — never
/// both, but modelled as one `Optional`-heavy type rather than two so the
/// Tools tab can pool them without a cast.
public struct ToolCall: Decodable, Equatable, Sendable {
    public let tool: String
    /// The first 120 characters of a Bash `input.command`, held in memory
    /// only (`panel-tabs.md` "Constraints"). `nil` for a non-Bash tool.
    public let commandHead: String?
    /// The wire's coarse Bash category — `wait`, `build`, `search`,
    /// `git-net`, `git-local`, `compound`, `other`
    /// (`crates/tcr-status-wire/src/lib.rs` `RunningToolRow::command_class`).
    /// `nil` for any non-Bash tool, and for a Bash call the classifier had no
    /// head to read. The TIMED OUT TODAY section groups on it, which is the
    /// only place this build reads it: a list of five commands is not a
    /// pattern, and the class is the pattern.
    public let commandClass: String?
    public let startedMs: Int64?
    public let endedMs: Int64?
    public let seconds: Double?
    /// The call's own timeout, in seconds, when the request that started it
    /// named one. A Codex call carries a timeout only when codex runs its
    /// one-shot `exec_command`, which managed requirements select. By default
    /// it has none: codex's default `exec_command` is the interactive one, and
    /// it takes no timeout. `nil` for every Claude call and from an older
    /// server. A Codex call without one draws no ring; a Claude `Bash` call,
    /// which never carries one, fills toward the Bash tool's own cap
    /// (``timeoutCap(bashTimeout:)``).
    public let timeoutSeconds: Int?

    /// Claude Code's Bash tool timeout, 600 s: the cap a Claude `Bash` call
    /// runs out of, since the wire names no timeout for any Claude call. The
    /// ring, the near-timeout count and the running list's sort all read this
    /// one figure, so none of them can measure a Bash call against a different
    /// one.
    public static let bashTimeoutSeconds: Double = 600

    /// The cap this call runs out of, in seconds, or `nil` when it has none
    /// this build knows: the call's own ``timeoutSeconds`` when the wire
    /// carries one above zero (a codex one-shot `exec_command`; a zero is sent
    /// as no timeout, and is read as none), else `bashTimeout` for a Claude
    /// `Bash` call, else nothing. An `Agent`, a `Read`, or a Codex call under
    /// codex's default interactive shell has no deadline, so it draws no ring
    /// and can never be "near" one.
    public func timeoutCap(bashTimeout: Double) -> Double? {
        if let own = timeoutSeconds, own > 0 { return Double(own) }
        return tool == "Bash" ? bashTimeout : nil
    }

    /// Does this call have a KNOWN cap it can run out of? A call that carries
    /// its own timeout does: on the wire that is only a codex call, and it
    /// runs out of that. A Claude `Bash` call does too, against Claude Code's
    /// 600 s Bash cap (``bashTimeoutSeconds``). Anything else, an `Agent`, a
    /// `Read`, or a Codex call with no timeout, has no deadline this build
    /// knows about, so it can never be "near" one.
    ///
    /// The running list's sort (``Fleet/toolsRunning``) and the row that draws
    /// its ring (`FleetView.runningToolItem`) both decide this through
    /// ``timeoutCap(bashTimeout:)``, so the two cannot re-derive it and
    /// disagree. Before this was hoisted here, `FleetView.swift:1729` was the
    /// only place that spelled `tool == "Bash"`, and the running list's own
    /// sort was a second place that would have needed the identical string.
    public var capped: Bool { timeoutCap(bashTimeout: 1) != nil }

    public init(
        tool: String,
        commandHead: String? = nil,
        commandClass: String? = nil,
        startedMs: Int64? = nil,
        endedMs: Int64? = nil,
        seconds: Double? = nil,
        timeoutSeconds: Int? = nil
    ) {
        self.tool = tool
        self.commandHead = commandHead
        self.commandClass = commandClass
        self.startedMs = startedMs
        self.endedMs = endedMs
        self.seconds = seconds
        self.timeoutSeconds = timeoutSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case tool, commandHead, commandClass, startedMs, endedMs, seconds, timeoutSeconds
    }

    /// Hand-written so a payload from a server built before `commandClass`
    /// existed decodes as "no class known" rather than as a parse failure that
    /// costs the whole session its row.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tool = try c.decode(String.self, forKey: .tool)
        commandHead = try c.decodeIfPresent(String.self, forKey: .commandHead)
        commandClass = try c.decodeIfPresent(String.self, forKey: .commandClass)
        startedMs = try c.decodeIfPresent(Int64.self, forKey: .startedMs)
        endedMs = try c.decodeIfPresent(Int64.self, forKey: .endedMs)
        seconds = try c.decodeIfPresent(Double.self, forKey: .seconds)
        timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds)
    }
}

/// One tool's aggregate within a session — the mockup's
/// `BY TOOL` bars, the wire's `ToolBucketRow`. `tool` is
/// the wire's raw `tool_use.name` (`"Bash"`, `"Agent"`, `"Read"`, …) — the
/// panel merges `Read`/`Grep`/`Glob`/`Edit` into one bucket, this type does
/// not, so the client-side merge stays visible and testable rather than
/// baked into the decode.
public struct ToolBucketRow: Decodable, Equatable, Sendable {
    public let tool: String
    public let calls: Int
    public let errors: Int
    public let secondsP50: Double?
    public let overOneMinute: Int

    public init(
        tool: String, calls: Int = 0, errors: Int = 0, secondsP50: Double? = nil,
        overOneMinute: Int = 0
    ) {
        self.tool = tool
        self.calls = calls
        self.errors = errors
        self.secondsP50 = secondsP50
        self.overOneMinute = overOneMinute
    }

    /// camelCase, because that is what the wire sends: every struct in
    /// `crates/tcr-status-wire/src/lib.rs` carries
    /// `#[serde(rename_all = "camelCase")]`, so the key is `secondsP50`.
    /// These two used to name `seconds_p50`/`over_one_minute` — keys no
    /// server has ever sent — which is why the panel's whole BY TOOL section
    /// was `nil` against a live proxy while every test passed: no test
    /// decoded this type from JSON at all. Positive control, 2026-09-13:
    /// `tcr sessions --json | python3 -c 'print(list(...["tools"]))'` prints
    /// `byTool`, `secondsP50`, `overOneMinute`.
    private enum CodingKeys: String, CodingKey {
        case tool, calls, errors, secondsP50, overOneMinute
    }
}

/// One `BY TOOL` row, pooled across the fleet — see ``Fleet/toolsByCategory``.
public struct ToolCategory: Identifiable, Equatable, Sendable {
    public let name: String
    public let calls: Int
    /// The mean of each contributing session's own p50 — see
    /// ``Fleet/toolsByCategory``'s doc-comment for why this is not a true
    /// fleet-wide median. `nil` when no session reported one for this
    /// category.
    public let medianSeconds: Double?

    public var id: String { name }

    public init(name: String, calls: Int, medianSeconds: Double?) {
        self.name = name
        self.calls = calls
        self.medianSeconds = medianSeconds
    }

    /// The whole `BY TOOL` section, as ONE line: "Bash 19,913 · Agent 412 ·
    /// Read/Grep/Edit 4,352 · median 2.1s".
    ///
    /// Three bars answered "which tool made the most calls", a question
    /// `docs/design/tools-tab.md` records nobody asking — and spent a card on
    /// it above the sections that answer the three questions an operator
    /// arrives with. The counts stay, in the space a footer takes.
    ///
    /// `median` is the p50 of the bucket the MEDIAN CALL falls in: sort every
    /// reported p50, walk the call counts, and take the bucket that crosses
    /// half of them. This build never sees a raw per-call duration, so a true
    /// fleet-wide median is not available — this is the closest statement the
    /// data supports, and it cannot be dragged by a 400-second Agent bucket
    /// of 200 calls the way a weighted mean can. Dropped entirely when no
    /// bucket reported a p50.
    public static func summaryLine(_ categories: [ToolCategory], medianSeconds: Double?)
        -> String
    {
        let counts = categories.map { "\($0.name) \(QuotaFormat.count($0.calls))" }
        guard let medianSeconds else { return counts.joined(separator: " · ") }
        let formatted =
            medianSeconds < 60
            ? String(format: "%.1fs", medianSeconds) : ToolCallLabel.duration(medianSeconds)
        return (counts + ["median \(formatted)"]).joined(separator: " · ")
    }
}

/// One row of `TIMED OUT TODAY` — a command class, how many of today's
/// timeouts it accounts for, and the calls behind the count.
///
/// `docs/design/tools-tab.md` question 3: "what keeps timing out, so the
/// CLASS of command gets fixed?" A count in the headline said 31 and named
/// nothing; a list of five commands is five anecdotes. The class is the unit
/// an operator can act on.
public struct ToolTimeoutClass: Identifiable, Equatable, Sendable {
    /// `wait`, `build`, `git-net`, `git-local`, `search`, `compound`,
    /// `other` — or a non-Bash tool's own name, which is how a timed-out
    /// `WebFetch` reaches this list.
    public let name: String
    public let count: Int
    /// The timed-out calls this row opens to show, each still carrying the
    /// session that made it. Empty when the server sent counts but no calls,
    /// which is a shorter row, never a wrong one.
    public let calls: [SessionToolEntry]

    public var id: String { name }

    public init(name: String, count: Int, calls: [SessionToolEntry] = []) {
        self.name = name
        self.count = count
        self.calls = calls
    }

    /// What the class means, for the three whose names do not say it. The
    /// rest go bare rather than take a gloss that repeats the word.
    public var caption: String? {
        switch name {
        case "wait": return "until / sleep loops"
        case "build": return "cargo · swift"
        case "git-net": return "push · fetch"
        default: return nil
        }
    }
}

/// A session's tool aggregate — the wire's `tools` object.
public struct SessionTools: Decodable, Equatable, Sendable {
    public let calls: Int
    public let errors: Int
    public let timeouts: Int
    public let running: [ToolCall]
    /// The ten slowest calls this session made today, longest first per the
    /// server; this build does not re-sort a
    /// single session's own list.
    public let slowest: [ToolCall]
    /// How many of this session's calls today ran over one minute —
    /// `docs/design/panel-tabs-mockup.html`'s "405 ran over 1m". `nil`, not
    /// `0`, against a server that does not send this key yet: the client
    /// only ever sees the top-10 `slowest`, so it cannot count this itself,
    /// and a `0` here would claim "measured none" about a question this
    /// build cannot answer. `Fleet.toolsOverOneMinute` carries the same
    /// nil-means-unknown rule through the fleet-wide sum.
    public let overOneMinute: Int?
    /// Per-tool aggregates — the wire's `by_tool`. Empty,
    /// not absent-means-error, against a server that doesn't send it yet:
    /// ``Fleet/toolsByCategory`` treats an empty array from EVERY session the
    /// same as "not one session reports this", and hides the `BY TOOL`
    /// section rather than drawing empty bars.
    public let byTool: [ToolBucketRow]
    /// How many of this session's calls timed out today, per command class —
    /// `{"wait": 12, "build": 9}`, and a non-Bash tool under its own name.
    /// Empty against a server that does not send it yet, and
    /// ``Fleet/toolsTimeoutClasses`` turns "empty from every session" into a
    /// hidden section rather than a card of zeroes.
    public let timeoutsByClass: [String: Int]
    /// The calls behind those counts — what a class row opens to show.
    public let timedOut: [ToolCall]

    public init(
        calls: Int = 0,
        errors: Int = 0,
        timeouts: Int = 0,
        running: [ToolCall] = [],
        slowest: [ToolCall] = [],
        overOneMinute: Int? = nil,
        byTool: [ToolBucketRow] = [],
        timeoutsByClass: [String: Int] = [:],
        timedOut: [ToolCall] = []
    ) {
        self.calls = calls
        self.errors = errors
        self.timeouts = timeouts
        self.running = running
        self.slowest = slowest
        self.overOneMinute = overOneMinute
        self.byTool = byTool
        self.timeoutsByClass = timeoutsByClass
        self.timedOut = timedOut
    }

    /// Every key camelCase, matching the wire's own `rename_all` — see
    /// ``ToolBucketRow``'s `CodingKeys` for what a snake_case key here cost.
    private enum CodingKeys: String, CodingKey {
        case calls, errors, timeouts, running, slowest, overOneMinute, byTool
        case timeoutsByClass, timedOut
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        calls = try c.decodeIfPresent(Int.self, forKey: .calls) ?? 0
        errors = try c.decodeIfPresent(Int.self, forKey: .errors) ?? 0
        timeouts = try c.decodeIfPresent(Int.self, forKey: .timeouts) ?? 0
        running = try c.decodeIfPresent([ToolCall].self, forKey: .running) ?? []
        slowest = try c.decodeIfPresent([ToolCall].self, forKey: .slowest) ?? []
        overOneMinute = try c.decodeIfPresent(Int.self, forKey: .overOneMinute)
        byTool = try c.decodeIfPresent([ToolBucketRow].self, forKey: .byTool) ?? []
        timeoutsByClass = try c.decodeIfPresent([String: Int].self, forKey: .timeoutsByClass) ?? [:]
        timedOut = try c.decodeIfPresent([ToolCall].self, forKey: .timedOut) ?? []
    }
}

/// One entry of ``Fleet/sessions`` — a session the proxy has seen in the
/// last hour, field-for-field the merged F1 wire's `SessionRow`
/// (`crates/tcr-status-wire/src/lib.rs` on `tcr#232`).
///
/// Lives on the proxy's `/_tcr/status` HTTP response (`StatusPayload.sessions`),
/// not on `tcr status --json`'s bare account array — see ``Fleet/sessions``'s
/// own doc-comment for why nothing here is wired to a live fetch yet.
/// `Decodable` so a future safe channel (or a test fixture) can build one from
/// JSON shaped exactly like that endpoint's.
public struct Session: Decodable, Equatable, Identifiable, Sendable {
    public let sessionId: String
    /// The row name this session is pinned to, or `nil` when the proxy has
    /// not attributed it to an account yet.
    public let account: String?
    public let model: String?
    public let firstSeenMs: Int64
    public let lastSeenMs: Int64
    public let requests: Int
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let tools: SessionTools
    /// Requests seen in each of the last 30 wall-clock minutes, oldest first
    /// — `SessionRow::req_per_minute`, the Sessions tab's sparkline. `nil`,
    /// not an all-zero series, when the server doesn't send it yet: a flat
    /// line at zero would claim a measured idle session, which an unmeasured
    /// one is not.
    ///
    /// **Keyed `reqPerMinute`, not `req_per_minute`.** The wire struct carries
    /// `#[serde(rename_all = "camelCase")]`
    /// (`crates/tcr-status-wire/src/lib.rs`, `SessionRow`), so the snake_case
    /// key this decoder was written against never appears in a real payload:
    /// it decoded `nil` from every live session while the Swift-constructed
    /// fixtures — which never go through JSON — drew their sparklines
    /// perfectly. Verified against that file on `feat/wire-2` (`e13e6f0`),
    /// and `SessionDecodingTests` now decodes the camelCase key so a rename
    /// back fails a test rather than a screen.
    public let reqPerMinute: [UInt16]?

    /// What this session's traffic cost, list-price equivalent —
    /// `SessionRow::cost_usd`. Optional HERE though the wire field is a plain
    /// `f64`: a server built before wire 2 sends no such key at all, and its
    /// sessions must keep decoding rather than throwing the whole tab away.
    /// `nil` draws no `$` clause; it is never read as zero.
    public let costUsd: Double?

    /// How long this session's prompt cache stays warm after its last request, in seconds
    /// (3600 or 300) — `SessionRow::cache_ttl_secs`, keyed `cacheTtlSecs`. `nil` when the
    /// session has not written the cache yet or the server predates the field; no clause is
    /// drawn then. See ``CacheCountdown``.
    public let cacheTtlSecs: Int?

    /// Which upstream this session talks to. Absent means Anthropic, and a
    /// provider this build cannot name makes the session's row unreadable: the
    /// rule account rows follow.
    public let provider: Provider
    /// The requests ``costUsd`` leaves out because they could not be priced. 0
    /// means every request was priced.
    public let unpricedRequests: Int
    /// The reasoning tokens a Codex session's responses reported. 0 for a Claude
    /// session and from an older server, because the wire skips it at zero.
    public let reasoningTokens: Int

    /// The dollars this session's priced requests cost: ``costUsd``, except `nil` for a
    /// Codex session none of whose requests could be priced (``unpricedRequests`` at least
    /// ``requests``).
    ///
    /// On the wire a Codex session's `costUsd` is `0.0` when nothing it sent was priced, and
    /// a ChatGPT plan bills no request, so that zero is not a measurement: drawn, it would
    /// read as a session that cost nothing. A partly priced Codex session keeps the dollars
    /// that were priced. A Claude session's cost means exactly what it always meant, a
    /// measured `0.0` included. Everything that prints or sums session dollars reads this.
    public var pricedCostUsd: Double? {
        if provider == .codex, unpricedRequests >= requests { return nil }
        return costUsd
    }

    /// A partial session cost is a lower bound; a rounded zero with unpriced
    /// requests carries no dollar claim.
    public var costLabel: String? {
        Self.formatCost(pricedCostUsd, isPartial: unpricedRequests > 0)
    }

    public static func formatCost(_ cost: Double?, isPartial: Bool) -> String? {
        guard let cost else { return nil }
        let label = QuotaFormat.usd(cost)
        if isPartial {
            guard cost > 0, label != QuotaFormat.usd(0) else { return nil }
            return label + "+"
        }
        return label
    }

    public var id: String { sessionId }

    public init(
        sessionId: String,
        account: String? = nil,
        model: String? = nil,
        firstSeenMs: Int64,
        lastSeenMs: Int64,
        requests: Int = 0,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        tools: SessionTools = SessionTools(),
        reqPerMinute: [UInt16]? = nil,
        costUsd: Double? = nil,
        cacheTtlSecs: Int? = nil,
        provider: Provider = .anthropic,
        unpricedRequests: Int = 0,
        reasoningTokens: Int = 0
    ) {
        self.sessionId = sessionId
        self.account = account
        self.model = model
        self.firstSeenMs = firstSeenMs
        self.lastSeenMs = lastSeenMs
        self.requests = requests
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.tools = tools
        self.reqPerMinute = reqPerMinute
        self.costUsd = costUsd
        self.cacheTtlSecs = cacheTtlSecs
        self.provider = provider
        self.unpricedRequests = unpricedRequests
        self.reasoningTokens = reasoningTokens
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, account, model, firstSeenMs, lastSeenMs, requests, inputTokens,
            outputTokens, cacheReadTokens, tools, reqPerMinute, costUsd, cacheTtlSecs
        case provider, unpricedRequests, reasoningTokens
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // First, for the same reason as an account row: a session of a provider this build
        // cannot name says exactly that.
        provider = try Provider.decoding(c.decodeIfPresent(String.self, forKey: .provider))
        sessionId = try c.decode(String.self, forKey: .sessionId)
        account = try c.decodeIfPresent(String.self, forKey: .account)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        firstSeenMs = try c.decode(Int64.self, forKey: .firstSeenMs)
        lastSeenMs = try c.decode(Int64.self, forKey: .lastSeenMs)
        requests = try c.decodeIfPresent(Int.self, forKey: .requests) ?? 0
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0
        cacheReadTokens = try c.decodeIfPresent(Int.self, forKey: .cacheReadTokens) ?? 0
        tools = try c.decodeIfPresent(SessionTools.self, forKey: .tools) ?? SessionTools()
        reqPerMinute = try c.decodeIfPresent([UInt16].self, forKey: .reqPerMinute)
        costUsd = try c.decodeIfPresent(Double.self, forKey: .costUsd)
        cacheTtlSecs = try c.decodeIfPresent(Int.self, forKey: .cacheTtlSecs)
        unpricedRequests = try c.decodeIfPresent(Int.self, forKey: .unpricedRequests) ?? 0
        reasoningTokens = try c.decodeIfPresent(Int.self, forKey: .reasoningTokens) ?? 0
    }
}

/// One ``ToolCall`` paired with the session that made it, for the Tools tab's
/// pooled-across-every-session views. Not on ``ToolCall`` itself: a call has
/// no notion of its own session, and duplicating the id onto every element of
/// ``SessionTools/running``/``SessionTools/slowest`` would be a second place
/// for the two to drift.
public struct SessionToolEntry: Identifiable, Equatable, Sendable {
    public let sessionId: String
    public let call: ToolCall
    /// The provider of the session that made the call. A Codex call files under the Codex
    /// tool buckets, and its row offers no Kill: tcr cannot match it to a codex process.
    public let provider: Provider

    public var id: String {
        "\(sessionId)|\(call.tool)|\(call.startedMs ?? 0)|\(call.endedMs ?? 0)|\(call.commandHead ?? "")"
    }

    public init(sessionId: String, call: ToolCall, provider: Provider = .anthropic) {
        self.sessionId = sessionId
        self.call = call
        self.provider = provider
    }

    /// Is this RUNNING call, as of `now`, inside the timeout warning band?
    ///
    /// The ONE expression both the Tools tab summary's "N near timeout" count
    /// (``Fleet/toolsNearTimeoutCount(now:timeoutSeconds:warnWithinSeconds:)``)
    /// and the RUNNING NOW row's own ring/tint read (`FleetView.runningToolItem`)
    /// — hoisted here after a defect in the panel's own mockup printed "3
    /// running, none near timeout" above three rows the mockup itself drew red,
    /// because the summary sentence recomputed the count by hand instead of
    /// reading what coloured the rows. A summary line that can disagree with the
    /// rows beneath it is worse than no summary line.
    ///
    /// The cap is ``ToolCall/timeoutCap(bashTimeout:)`` with `timeoutSeconds`
    /// as the Bash figure: the call's own timeout when the wire carries one
    /// (codex's calls), and Claude Code's 600 s Bash cap otherwise. So a codex
    /// call with 20 s left of its own 120 is near, where the Bash rule would
    /// call it calm.
    ///
    /// `false` for any call this build knows no cap for — an `Agent`, a `Read`
    /// or a Codex call with no timeout can never be "near" a timeout it does
    /// not have — and `false` for a call with no ``ToolCall/startedMs``,
    /// which has no elapsed time to compare against a deadline at all.
    public func isNearTimeout(now: Date, timeoutSeconds: Double, warnWithinSeconds: Double) -> Bool {
        guard let cap = call.timeoutCap(bashTimeout: timeoutSeconds), let startedMs = call.startedMs
        else { return false }
        let elapsed = max(
            0, now.timeIntervalSince(Date(timeIntervalSince1970: Double(startedMs) / 1000)))
        return (cap - elapsed) <= warnWithinSeconds
    }
}

public struct Account: Decodable, Equatable, Identifiable, Sendable {
    public let name: String
    public let priority: Int
    /// Free-form on the Rust side; displayed verbatim, never pattern-matched.
    public let status: String
    public let disabled: Bool

    /// The Rust side's `AccountStatus` (src/manager/mod.rs:182-198), decoded.
    /// `.other` keeps an unknown future variant readable instead of asserting a
    /// meaning this build cannot support.
    public enum AccountHealth: Equatable, Sendable {
        case active, throttled, needsRelogin
        case other(String)
    }

    /// Computed from `status`, exact match, lowercase — never a substitute for
    /// the raw field, which stays displayed verbatim elsewhere. `"error"` maps
    /// to `.needsRelogin` rather than to a case named after Rust's own word: an
    /// `error` account is what the UNMEASURED pill wears too, and the panel must
    /// not use one word to mean two different facts.
    public var health: AccountHealth {
        switch status.lowercased() {
        case "active": return .active
        case "throttled": return .throttled
        case "error": return .needsRelogin
        default: return .other(status)
        }
    }

    /// The gating window — the most-spent of `5h`, `7d`, `7d_oi`. `null` on the
    /// wire, and `nil` here, when nothing has been learned about this account
    /// yet. Never render it as `0`.
    public let quota: Double?
    public let quotaState: QuotaState
    public let fiveHour: Double?
    public let sevenDay: Double?
    public let sevenDayOi: Double?
    /// Per-window quota state, additive alongside `quotaState` (which stays the
    /// combined most-spent-of-both gating verdict). `nil` both when the wire
    /// field is absent — an older `tcr` this newer TcrBar talks to, same
    /// forward-compat contract every other field in this struct follows, see
    /// decision \#3 above — and when the window itself has no reading yet.
    /// Each key's `decodeIfPresent` line in `init(from:)` is what turns an
    /// absent key into `nil` rather than a failed row; a `nil` here falls
    /// back to the shared `quotaState` tint for that bar.
    public let fiveHourState: QuotaState?
    public let sevenDayState: QuotaState?
    /// The FABLE weekly window's own state (`src/verbs/cli/render.rs`'s `sevenDayOiState`),
    /// the companion to ``sevenDayOi`` that ``sevenDayState`` is to
    /// ``sevenDay``. Same threshold, same three words.
    ///
    /// `nil` both when the window has no reading and when the server predates
    /// the field — and unlike the two above, that second case is the ORDINARY
    /// one right now: ``sevenDayOi`` has been on the wire for far longer than
    /// this state word, so a live proxy routinely sends a Fable fraction with
    /// no state beside it. Nothing may fall back to the composite `quotaState`
    /// here the way ``effectiveQuotaState(for:)`` does for the other two: the
    /// composite is the most-spent of all three windows, so borrowing it would
    /// paint a Fable figure red because the 5-hour window is spent — the same
    /// overclaim ``quotaBarTintSource(for:)`` exists to prevent, one window
    /// over. A `nil` here means the Fable figure wears no state colour at all.
    public let sevenDayOiState: QuotaState?
    /// Each window's own reset instant, UNCONDITIONAL — carried whenever the
    /// window has a live reset, regardless of whether it is currently a
    /// binding hold (`held`, below, still gates on threshold and answers a
    /// different question). `nil` both when the wire field is absent — an
    /// older `tcr` this newer TcrBar talks to, same forward-compat contract
    /// every other field in this struct follows — and when there is no live
    /// reset to report (`src/verbs/cli/render.rs`'s `fiveHourResetAtMs`/`sevenDayResetAtMs`).
    public let fiveHourResetAtMs: Int64?
    public let sevenDayResetAtMs: Int64?
    /// The Fable weekly window's reset instant (`src/verbs/cli/render.rs`'s
    /// `sevenDayOiResetAtMs`), same unconditional shape as
    /// ``sevenDayResetAtMs``. `nil` when that reset has already elapsed with
    /// nothing learned since, when it was never learned, or when the server
    /// predates the field — three honest absences the wire collapses into one,
    /// and all three draw no caption.
    public let sevenDayOiResetAtMs: Int64?
    public let held: [HeldWindow]

    /// Pure serving counters. `null` on the wire — and `nil` here, NEVER `0` —
    /// on `source == .offline`: these four live in the SERVING process
    /// (`src/verbs/cli/status.rs`), so a fresh offline `Manager` has nothing to
    /// report about them, and `0` would read as "this account served nothing"
    /// rather than "not measured right now". Was `Int`, non-optional, until a
    /// synthesized `Decodable` threw `valueNotFound` on the very first offline
    /// row this shipped against — every account on the offline path failed to
    /// decode at once, exactly the failure mode decision #4 above exists to
    /// contain for one bad row, not for every row failing identically.
    /// `fetch_live_status` (Rust) falls back to `offline` on `NoAnswer`/
    /// `Unusable` too, not only `NoServer` — a slow or wedged proxy, i.e.
    /// precisely when an operator most needs the panel to say something.
    public let requests: Int?
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cacheReadTokens: Int?
    /// `null` when `inputTokens` is 0 — an absence, not a measured zero.
    public let cacheHitRatio: Double?

    /// What this account SPENT, as the proxy measured it while serving. `nil`
    /// means not measured — see ``UsageRow`` for the two ways that happens.
    /// Never read as zero: the panel draws nothing at all for a `nil` here.
    public let usage: UsageRow?

    public let probeStatus: ProbeState
    public let probeError: String?
    public let lastStreamError: String?
    /// Same offline-null idiom as ``requests`` and friends above, and the
    /// field the repo's own `src/verbs/cli/tests/render.rs` test
    /// (`offline_status_reports_null_not_zero_stream_errors`) was written to
    /// guard: `0` on an ERROR counter is an affirmative all-clear, so an
    /// unmeasured `0` here would publish "no truncated streams" about a
    /// process this build never spoke to. Already nullable on the wire before
    /// the four counters above joined it — was already the one field this
    /// struct decoded wrong.
    public let streamErrorCount: Int?

    public let source: StatusSource
    public let serverSha: String?
    public let serverDirty: Bool?

    /// Group labels (`src/records/stats.rs`'s `AccountSnapshot::groups`, carried onto
    /// the wire as `"groups"`, always an array — `[]` for an unlabelled
    /// account, never `null`). Optional here, deliberately, unlike the wire's
    /// own `[]`-never-`null` rule: an older `tcr` that predates the field
    /// omits the key outright, and this key's `decodeIfPresent` line in
    /// `init(from:)` turns that into `nil` instead of a throw on this whole
    /// row, the same failure mode decision \#3 above exists to prevent. `nil`
    /// means "this server did not report groups"; `[]` means "reported, and
    /// there are none" — both render as ungrouped, but the type keeps the
    /// distinction rather than collapsing it.
    public let groups: [String]?

    /// Which of this account's own `groups` are held out of the general
    /// pool (`src/records/stats.rs`'s reserved-group flag, carried onto the wire as
    /// `"reservedGroups"`, repeated per row exactly the way `"groups"`
    /// itself already is — not a group-scoped lookup). Optional for the same
    /// forward-compat reason `groups` is: a server built before this field
    /// existed omits the key, and that server's rows must keep decoding,
    /// which this key's `decodeIfPresent` line in `init(from:)` sees to.
    /// `nil` and `[]` both mean "nothing reserved" — this build has no server
    /// old enough to send `groups` but not this, but the two fields are
    /// decoded identically on principle.
    public let reservedGroups: [String]?

    /// Which of this account's own `groups` are PARKED (`tcr group park`,
    /// `groupSettings.<g>.parked`, carried on the wire as `"parkedGroups"`).
    /// Non-empty means the server holds this row out of rotation entirely —
    /// not merely out of the general pool, the way `reservedGroups` does.
    /// Optional for the same forward-compat reason `reservedGroups` is: a
    /// server built before parking existed sends no such key, and its rows must
    /// keep decoding. `nil` and `[]` both mean "nothing parked".
    public let parkedGroups: [String]?

    /// Which of this account's own `groups` have opted in to letting an
    /// explicit `--group` ask select the control account
    /// (`groupSettings.<g>.allowControlAccount`, carried on the wire as
    /// `"controlAllowedGroups"`). Repeated per row exactly the way `groups`
    /// and `reservedGroups` already are, and optional for the same
    /// forward-compat reason: a server built before the opt-in existed sends
    /// no such key, and its rows must keep decoding rather than throwing the
    /// panel back to a fabricated offline snapshot.
    public let controlAllowedGroups: [String]?

    /// Every fleet group mapped to its resolved colour (`"#32d74b"`), carried
    /// onto the wire as `"groupColors"`, repeated per row exactly like
    /// `groups` and `reservedGroups` are — not a group-scoped lookup this
    /// struct has any other source for. The SERVER resolves the colour, not
    /// this app: every client then agrees on what a group looks like, so
    /// nothing here is allowed to invent a colour when this dictionary lacks
    /// one — see ``GroupTag/background`` and ``AccountRow``'s chip, which
    /// fall back to a neutral token instead. Optional for the same
    /// forward-compat reason `groups` is: a server built before this field
    /// existed omits the key, and this key's `decodeIfPresent` line in
    /// `init(from:)` turns that into `nil` instead of a throw. `nil` when the
    /// wire key is absent, `[:]` when it is present and empty — both leave
    /// every group's ``GroupTag/background`` `nil`.
    public let groupColors: [String: String]?

    /// The customer-facing plan label the SERVER derived (`Max 20x`, `Team 5x`,
    /// `Team Standard`, …). Derived once, in Rust
    /// (`tcr_status_wire::plan_label`), and never re-derived here: a second
    /// implementation of the mapping is a second thing to get wrong, and the
    /// one guarantee this field exists to give is that every surface names a
    /// row's plan identically.
    ///
    /// `nil` for an account that has never been profiled, and for any server
    /// built before this key existed. Both render as no tag at all — never a
    /// guessed label, because the whole job of this field is telling two rows
    /// with the SAME NAME apart, and a fabricated one defeats it.
    public let plan: String?
    /// The usage offer running on the plan; `nil` when none is, or from an older CLI.
    public let usagePromo: UsagePromo?
    /// When this account's login ends for good, in its last week only. The CLI decides that
    /// (`tcr_status_wire::sign_in_again_by`), and sends no key before the week or after the end.
    public let signInAgainByMs: Int64?

    /// The three raw profile strings the label was derived FROM, kept for a
    /// reader that wants the provider's own vocabulary rather than English.
    /// Optional for the same forward-compat reason ``groups`` is.
    public let organizationType: String?
    public let rateLimitTier: String?
    public let seatTier: String?

    /// The org this account is scoped to — a fact to SHOW, not an address.
    ///
    /// It was briefly the only thing that let the panel address one of two rows
    /// sharing an email: without it, "Copy Access Token" failed with `'…' is
    /// ambiguous — matches 2 accounts`, because the command it built carried a
    /// name and nothing to narrow it by. Account names are unique now, so the
    /// name is the address and these are back to being ordinary facts about the
    /// row. `nil` from a server built before these keys existed.
    public let orgUuid: String?
    public let orgName: String?

    /// The verification programs this account is in and the models it may pick, read by the
    /// serving process from Anthropic's model selector (`tcr_status_wire::AccountAccess`).
    /// `nil` until that read answered, offline, and from an older server.
    public let access: AccountAccess?

    /// The SERVER's own reason this account is out of rotation, decoded from
    /// the wire's `gate` — see ``GateReason``. Optional for the same
    /// forward-compat reason every field above it is: a server built before the
    /// key existed omits it, and its rows must keep decoding.
    ///
    /// `nil` is not "in rotation" — it is "this server does not report a gate",
    /// which is why the row falls back to its old behaviour rather than
    /// claiming anything when this is absent.
    public let gate: GateReason?

    /// The server refused this login, independently of any full quota window.
    public var isRejected: Bool { gate == .rejected }

    /// A Codex row in a reserved group. A Codex session cannot ask for a group,
    /// so no Codex request can reach this account, whatever its quota says.
    public var isUnreachable: Bool { provider == .codex && gate == .unknown("reserved") }

    /// A Codex row the server holds because ChatGPT refused it: the `hold`
    /// gate while ``limitReachedType`` names the limit.
    ///
    /// The `hold` gate alone is not a refusal. The server arms the same gate
    /// for an ordinary 429 burst, a hold of 15 to 20 s, and that row reads as
    /// a held Claude row does, never as refused. `tcr`'s own TUI and doctor
    /// draw the same line on the same field. A refusal that ChatGPT named only
    /// in the response body carries no ``limitReachedType`` on the wire, so
    /// it reads as a plain hold too, until the server reports its kind.
    ///
    /// A refused Codex row has two causes, and this is one of them: a usage
    /// refusal. The other is ``isForbiddenHold``, ChatGPT answering 403. Both
    /// read as refused, and only the help sentence tells them apart. Neither
    /// is a quota window running out, which is spent.
    public var isRefusedHold: Bool {
        provider == .codex && gate == .unknown("hold") && limitReachedType != nil
    }

    /// A Codex row the server holds for a short while because ChatGPT
    /// answered its last request with 403 Forbidden: the `refused` gate.
    ///
    /// A refused Codex row has two causes, and this is one of them: an
    /// upstream 403. The other is ``isRefusedHold``, a usage refusal that
    /// names its limit. A Claude row with the same gate reads as it always
    /// has; that gate is decoded on every row, and only a Codex row reads it.
    public var isForbiddenHold: Bool { provider == .codex && gate == .refused }

    /// When every gate holding this account out lifts, in unix ms, on every
    /// row; `nil` when nothing holds it or nothing says when.
    public let freeAtMs: Int64?

    /// Which upstream this account serves. Absent on the wire means Anthropic;
    /// see decision 7 in this file's header.
    public let provider: Provider

    /// The quota windows the plan reported. `nil` is unknown, and draws both
    /// rows as before; `[]` is the plan saying it has none.
    public let quotaWindows: [QuotaWindowKind]?
    /// The length of the window in the 5-hour slot, in minutes, when the plan
    /// said.
    public let fiveHourWindowMinutes: Int?
    /// The same, for the weekly slot.
    public let sevenDayWindowMinutes: Int?
    /// ChatGPT's reason for refusing this account, verbatim; present exactly
    /// while the refusal stands, when its response header or probe named one.
    public let limitReachedType: String?
    /// Whether ChatGPT's spend control is reached; `false` when absent.
    public let spendControlReached: Bool
    /// The account's ChatGPT credits, once they were reported.
    public let credits: CodexCredits?
    public let resetCredits: ResetCredits?
    /// A Claude account's banked limit resets; `nil` when never read.
    public let bankedResets: BankedResets?
    /// The last reset tcr spent by itself on this account, within a day; `nil` otherwise.
    public let autoReset: AutoReset?
    /// The refresh error that signed this account out, verbatim. An absent
    /// reason is never drawn.
    public let loginError: String?
    /// The folder this account was imported from; `nil` for a login of tcr's
    /// own.
    public let codexHome: String?
    public let tokenSyncPending: Bool
    /// Whether tcr can pool codex. Computed by the CLI, and the same on every
    /// Codex row; `nil` from a CLI that predates it.
    public let codexRoute: CodexRoute?
    /// The Codex requests tcr refused or did not pool. The same on every Codex
    /// row; `nil` from an older server or CLI.
    public let codexTraffic: CodexTraffic?

    /// Explicit memberwise init, needed only because adding `fiveHourState`/
    /// `sevenDayState` after the struct already had test fixtures constructing
    /// it directly would otherwise force every one of them to grow two new
    /// arguments. Both default to `nil` — the same "no per-window reading"
    /// value the wire's absent-field case decodes to — so every pre-existing
    /// call site keeps compiling unchanged. Decoding is `init(from:)`, below,
    /// and never goes through this initializer.
    public init(
        name: String,
        priority: Int,
        status: String,
        disabled: Bool,
        quota: Double?,
        quotaState: QuotaState,
        fiveHour: Double?,
        sevenDay: Double?,
        sevenDayOi: Double?,
        fiveHourState: QuotaState? = nil,
        sevenDayState: QuotaState? = nil,
        sevenDayOiState: QuotaState? = nil,
        fiveHourResetAtMs: Int64? = nil,
        sevenDayResetAtMs: Int64? = nil,
        sevenDayOiResetAtMs: Int64? = nil,
        held: [HeldWindow],
        requests: Int?,
        inputTokens: Int?,
        outputTokens: Int?,
        cacheReadTokens: Int?,
        cacheHitRatio: Double?,
        probeStatus: ProbeState,
        probeError: String?,
        lastStreamError: String?,
        streamErrorCount: Int?,
        source: StatusSource,
        serverSha: String?,
        serverDirty: Bool?,
        groups: [String]? = nil,
        reservedGroups: [String]? = nil,
        parkedGroups: [String]? = nil,
        controlAllowedGroups: [String]? = nil,
        groupColors: [String: String]? = nil,
        usage: UsageRow? = nil,
        plan: String? = nil,
        organizationType: String? = nil,
        rateLimitTier: String? = nil,
        seatTier: String? = nil,
        orgUuid: String? = nil,
        orgName: String? = nil,
        access: AccountAccess? = nil,
        gate: GateReason? = nil,
        freeAtMs: Int64? = nil,
        provider: Provider = .anthropic,
        quotaWindows: [QuotaWindowKind]? = nil,
        fiveHourWindowMinutes: Int? = nil,
        sevenDayWindowMinutes: Int? = nil,
        limitReachedType: String? = nil,
        spendControlReached: Bool = false,
        credits: CodexCredits? = nil,
        resetCredits: ResetCredits? = nil,
        bankedResets: BankedResets? = nil,
        autoReset: AutoReset? = nil,
        loginError: String? = nil,
        codexHome: String? = nil,
        tokenSyncPending: Bool = false,
        codexRoute: CodexRoute? = nil,
        codexTraffic: CodexTraffic? = nil,
        usagePromo: UsagePromo? = nil,
        signInAgainByMs: Int64? = nil
    ) {
        self.name = name
        self.priority = priority
        self.status = status
        self.disabled = disabled
        self.quota = quota
        self.quotaState = quotaState
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.sevenDayOi = sevenDayOi
        self.fiveHourState = fiveHourState
        self.sevenDayState = sevenDayState
        self.sevenDayOiState = sevenDayOiState
        self.fiveHourResetAtMs = fiveHourResetAtMs
        self.sevenDayResetAtMs = sevenDayResetAtMs
        self.sevenDayOiResetAtMs = sevenDayOiResetAtMs
        self.held = held
        self.requests = requests
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheHitRatio = cacheHitRatio
        self.probeStatus = probeStatus
        self.probeError = probeError
        self.lastStreamError = lastStreamError
        self.streamErrorCount = streamErrorCount
        self.source = source
        self.serverSha = serverSha
        self.serverDirty = serverDirty
        self.groups = groups
        self.reservedGroups = reservedGroups
        self.parkedGroups = parkedGroups
        self.controlAllowedGroups = controlAllowedGroups
        self.groupColors = groupColors
        self.usage = usage
        self.plan = plan
        self.organizationType = organizationType
        self.rateLimitTier = rateLimitTier
        self.seatTier = seatTier
        self.orgUuid = orgUuid
        self.orgName = orgName
        self.access = access
        self.gate = gate
        self.freeAtMs = freeAtMs
        self.provider = provider
        self.quotaWindows = quotaWindows
        self.fiveHourWindowMinutes = fiveHourWindowMinutes
        self.sevenDayWindowMinutes = sevenDayWindowMinutes
        self.limitReachedType = limitReachedType
        self.spendControlReached = spendControlReached
        self.credits = credits
        self.resetCredits = resetCredits
        self.bankedResets = bankedResets
        self.autoReset = autoReset
        self.loginError = loginError
        self.codexHome = codexHome
        self.tokenSyncPending = tokenSyncPending
        self.codexRoute = codexRoute
        self.codexTraffic = codexTraffic
        self.usagePromo = usagePromo
        self.signInAgainByMs = signInAgainByMs
    }

    private enum CodingKeys: String, CodingKey {
        case name, priority, status, disabled, quota, quotaState, fiveHour, sevenDay, sevenDayOi
        case fiveHourState, sevenDayState, sevenDayOiState
        case fiveHourResetAtMs, sevenDayResetAtMs, sevenDayOiResetAtMs, held
        case requests, inputTokens, outputTokens, cacheReadTokens, cacheHitRatio, usage
        case probeStatus, probeError, lastStreamError, streamErrorCount, source, serverSha, serverDirty
        case groups, reservedGroups, parkedGroups, controlAllowedGroups, groupColors
        case plan, organizationType, rateLimitTier, seatTier, orgUuid, orgName, access, gate, freeAtMs
        case provider, quotaWindows, fiveHourWindowMinutes, sevenDayWindowMinutes
        case limitReachedType, spendControlReached, credits, loginError, codexHome, tokenSyncPending
        case resetCredits, bankedResets, autoReset
        case codexRoute, codexTraffic, usagePromo, signInAgainByMs
    }

    /// Hand-written, because three keys need what synthesis cannot express: a
    /// default and a throw (`provider`), dropping the names this build does not
    /// know (`quotaWindows`), and a `false` default (`spendControlReached`).
    ///
    /// Every older key decodes exactly as synthesis did: `decode` for the eight
    /// non-optional properties, and `decodeIfPresent` for the rest, so an absent
    /// optional key is still `nil` and never costs the row. A test pins each
    /// one (`CodexDecodeTests.testEveryPreExistingKeyStillReachesItsField`).
    /// Making a property optional no longer makes it tolerate a missing or
    /// `null` key on its own: change its line here to `decodeIfPresent` too,
    /// or the row still throws.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // First, so a row of a provider this build cannot name says exactly that, whatever else
        // about it this build cannot read.
        provider = try Provider.decoding(c.decodeIfPresent(String.self, forKey: .provider))
        name = try c.decode(String.self, forKey: .name)
        priority = try c.decode(Int.self, forKey: .priority)
        status = try c.decode(String.self, forKey: .status)
        disabled = try c.decode(Bool.self, forKey: .disabled)
        quota = try c.decodeIfPresent(Double.self, forKey: .quota)
        quotaState = try c.decode(QuotaState.self, forKey: .quotaState)
        fiveHour = try c.decodeIfPresent(Double.self, forKey: .fiveHour)
        sevenDay = try c.decodeIfPresent(Double.self, forKey: .sevenDay)
        sevenDayOi = try c.decodeIfPresent(Double.self, forKey: .sevenDayOi)
        fiveHourState = try c.decodeIfPresent(QuotaState.self, forKey: .fiveHourState)
        sevenDayState = try c.decodeIfPresent(QuotaState.self, forKey: .sevenDayState)
        sevenDayOiState = try c.decodeIfPresent(QuotaState.self, forKey: .sevenDayOiState)
        fiveHourResetAtMs = try c.decodeIfPresent(Int64.self, forKey: .fiveHourResetAtMs)
        sevenDayResetAtMs = try c.decodeIfPresent(Int64.self, forKey: .sevenDayResetAtMs)
        sevenDayOiResetAtMs = try c.decodeIfPresent(Int64.self, forKey: .sevenDayOiResetAtMs)
        held = try c.decode([HeldWindow].self, forKey: .held)
        requests = try c.decodeIfPresent(Int.self, forKey: .requests)
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .inputTokens)
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .outputTokens)
        cacheReadTokens = try c.decodeIfPresent(Int.self, forKey: .cacheReadTokens)
        cacheHitRatio = try c.decodeIfPresent(Double.self, forKey: .cacheHitRatio)
        usage = try c.decodeIfPresent(UsageRow.self, forKey: .usage)
        probeStatus = try c.decode(ProbeState.self, forKey: .probeStatus)
        probeError = try c.decodeIfPresent(String.self, forKey: .probeError)
        lastStreamError = try c.decodeIfPresent(String.self, forKey: .lastStreamError)
        streamErrorCount = try c.decodeIfPresent(Int.self, forKey: .streamErrorCount)
        source = try c.decode(StatusSource.self, forKey: .source)
        serverSha = try c.decodeIfPresent(String.self, forKey: .serverSha)
        serverDirty = try c.decodeIfPresent(Bool.self, forKey: .serverDirty)
        groups = try c.decodeIfPresent([String].self, forKey: .groups)
        reservedGroups = try c.decodeIfPresent([String].self, forKey: .reservedGroups)
        parkedGroups = try c.decodeIfPresent([String].self, forKey: .parkedGroups)
        controlAllowedGroups = try c.decodeIfPresent([String].self, forKey: .controlAllowedGroups)
        groupColors = try c.decodeIfPresent([String: String].self, forKey: .groupColors)
        plan = try c.decodeIfPresent(String.self, forKey: .plan)
        usagePromo = try c.decodeIfPresent(UsagePromo.self, forKey: .usagePromo)
        signInAgainByMs = try c.decodeIfPresent(Int64.self, forKey: .signInAgainByMs)
        organizationType = try c.decodeIfPresent(String.self, forKey: .organizationType)
        rateLimitTier = try c.decodeIfPresent(String.self, forKey: .rateLimitTier)
        seatTier = try c.decodeIfPresent(String.self, forKey: .seatTier)
        orgUuid = try c.decodeIfPresent(String.self, forKey: .orgUuid)
        orgName = try c.decodeIfPresent(String.self, forKey: .orgName)
        access = try c.decodeIfPresent(AccountAccess.self, forKey: .access)
        gate = try c.decodeIfPresent(GateReason.self, forKey: .gate)
        freeAtMs = try c.decodeIfPresent(Int64.self, forKey: .freeAtMs)
        quotaWindows = try QuotaWindowKind.decoding(
            c.decodeIfPresent([String].self, forKey: .quotaWindows))
        fiveHourWindowMinutes = try c.decodeIfPresent(Int.self, forKey: .fiveHourWindowMinutes)
        sevenDayWindowMinutes = try c.decodeIfPresent(Int.self, forKey: .sevenDayWindowMinutes)
        limitReachedType = try c.decodeIfPresent(String.self, forKey: .limitReachedType)
        spendControlReached =
            try c.decodeIfPresent(Bool.self, forKey: .spendControlReached) ?? false
        credits = try c.decodeIfPresent(CodexCredits.self, forKey: .credits)
        resetCredits = try c.decodeIfPresent(ResetCredits.self, forKey: .resetCredits)
        bankedResets = try c.decodeIfPresent(BankedResets.self, forKey: .bankedResets)
        autoReset = try? c.decodeIfPresent(AutoReset.self, forKey: .autoReset)
        loginError = try c.decodeIfPresent(String.self, forKey: .loginError)
        codexHome = try c.decodeIfPresent(String.self, forKey: .codexHome)
        tokenSyncPending = try c.decodeIfPresent(Bool.self, forKey: .tokenSyncPending) ?? false
        codexRoute = try c.decodeIfPresent(CodexRoute.self, forKey: .codexRoute)
        codexTraffic = try c.decodeIfPresent(CodexTraffic.self, forKey: .codexTraffic)
    }

    /// This row's identity — its name, which `tcr` guarantees is unique.
    ///
    /// The guarantee is the point. This was a live defect, not a theoretical
    /// one: two rows sharing an email in different orgs collapsed to one
    /// SwiftUI identity in
    /// `ForEach(…, id: \.element.id)`, so the panel painted the FIRST row's
    /// numbers on both and neither wore its own pill — while `tcr status
    /// --json` reported them correctly and differently. Every by-name
    /// dictionary in the panel (pending verdicts, failures, restart-needed)
    /// collided the same way, for the same reason.
    ///
    /// Delegates to ``AccountRef/id`` rather than restating the rule, so this
    /// row's SwiftUI identity and the key its verdict is stored under cannot
    /// drift apart — the drift being the bug itself.
    public var id: String { ref.id }

    /// Worst-first ordering key. A disabled account is not an alarm — it is an
    /// operator decision — so it sorts below a spent one. This does *not* drive
    /// the menu-bar glyph; see ``Fleet/capacityGlyphState``.
    ///
    /// `needsRelogin` is checked explicitly, not left to fall through to
    /// `quotaState.severity`: a broken account's `quotaState` is Rust's
    /// `#[default]` `"ok"` (the same default a never-probed account carries),
    /// so falling through would have scored it `1` — tied with `disabled`,
    /// the one case this property's own doc-comment names as deliberately
    /// NOT an alarm. A dead credential earns the opposite ranking: worse than
    /// `spent`, since a spent account recovers on its own reset and a broken
    /// one does not without operator action.
    public var severity: Int {
        if disabled { return 1 }
        if health == .needsRelogin { return QuotaState.spent.severity + 2 }
        return quotaState.severity + 1
    }

    /// Row order for the panel: what can serve you, first.
    ///
    /// Deliberately NOT ``severity``. That key answers "which single account is the
    /// worst news" for a glyph, and it collides here — `disabled` returns 1 and an
    /// `ok` account returns `quotaState.severity + 1`, which is also 1 — so sorting
    /// rows by it would interleave parked accounts with healthy ones.
    ///
    /// The panel is read to answer "what can serve right now", so usable accounts
    /// come first and the operator's own parked accounts sink to the bottom.
    /// `unmeasured` sits below `near` because an unprobed account is not capacity,
    /// and above `spent` because it is not known to be exhausted either.
    ///
    /// `needsRelogin` sits between `unknown` and `unmeasured`: it is actionable —
    /// there is a real remedy, a click away — so it belongs above the other
    /// non-serving rows and below anything that can still serve. `disabled` is
    /// checked FIRST: a parked account is an operator decision, not a request for
    /// action, so it always sinks to the bottom regardless of its health.
    public var displayOrder: Int {
        if disabled { return 6 }
        if health == .needsRelogin { return 3 }
        if !hasQuotaEvidence { return 4 }
        switch quotaState {
        case .ok: return 0
        case .near: return 1
        case .unknown: return 2
        case .spent: return 5
        }
    }

    /// The window with the soonest reset, when the account is held.
    public var soonestHold: HeldWindow? {
        held.min(by: { $0.minutesUntilReset < $1.minutesUntilReset })
    }

    /// True when this row's quota is something that was *observed*.
    ///
    /// Two conditions, and both are load-bearing:
    ///
    ///  - `quota != nil` — the CLI emits `null` "when nothing has been learned
    ///    yet" (src/verbs/cli/render.rs), so a nil gating quota is the absence of a
    ///    measurement, full stop.
    ///  - the account has been probed at least once. `ProbeStatus::Never` is
    ///    Rust's `#[default]` (src/records/probe.rs:243-245), and it arrives paired with
    ///    a `quotaState` of `"ok"` that is the *same* default rather than a
    ///    finding. A failed, timed-out or rate-limited probe still counts here:
    ///    those paths keep the last-learned bar.
    ///
    /// Anything else is an account we know nothing about, and the fleet must say
    /// so rather than assume the best.
    ///
    /// One Codex case is evidence with no quota at all: a plan that reported
    /// it has no usage window (``quotaWindows`` is `[]`). There is no figure to
    /// carry, so `quota` stays `nil` for good, and without this clause such an
    /// account would sit unmeasured forever and never count as capacity. Only
    /// a successful probe stores the empty list, and a failed, timed-out or
    /// rate-limited probe leaves it in place, the same way it leaves a Claude
    /// row's last bar, so the same `hasBeenProbed` test decides both. Only a
    /// Codex row carries ``quotaWindows``, so no Claude row's answer moves.
    public var hasQuotaEvidence: Bool {
        (quota != nil && probeStatus.hasBeenProbed)
            || (provider == .codex && quotaWindows == [] && probeStatus.hasBeenProbed)
    }

    /// In rotation *and* known to have headroom.
    ///
    /// The third clause is the one that is easy to omit and expensive to omit:
    /// an unmeasured account reports `quotaState == .ok` by default, so without
    /// it, enabling a never-probed account makes the fleet claim capacity that
    /// nothing has ever verified.
    ///
    /// The fourth clause exists for a credential that dies AFTER being
    /// probed, not before. `probe_account` (`src/manager/freshness/probing.rs`)
    /// early-returns on an `Error` row instead of clearing anything, and
    /// `refresh.rs:93-101` only ever sets `status` — so a rejected refresh
    /// token leaves the LAST-LEARNED `quota` and `probeStatus: .ok` sitting
    /// there unchanged. Without this clause `hasQuotaEvidence` stays true,
    /// `quotaState` reads whatever it last measured (often `.ok`), and the
    /// row reports READY for an account `src/manager/select/mod.rs`
    /// hard-excludes and will serve zero requests — the header could then
    /// read "1 of 1 ready · 1 need re-login" in the same frame, the panel
    /// contradicting itself.
    public var isReady: Bool {
        if provider == .codex, let gate, gate != .ok { return false }
        return !disabled && health != .needsRelogin && quotaState == .ok && hasQuotaEvidence
    }

    /// Which window a per-window quota state or bar belongs to.
    public enum QuotaWindow: Equatable, Sendable {
        case fiveHour
        case sevenDay
    }

    /// The windows this account's card draws a row for, in order.
    ///
    /// Both on a row whose plan has not said which windows it has (``quotaWindows``
    /// is `nil`, as on every Claude row but Ultra's): an unknown is drawn as the two
    /// rows the panel has always drawn, empty until measured. Otherwise exactly the
    /// windows the plan reported, on either provider, so a ChatGPT Pro plan or a
    /// Claude Ultra plan, neither of which has a 5-hour window, draws one weekly row
    /// rather than a 5-hour row of nothing, and a plan that reports none draws no row
    /// at all. A window the plan does not report is not a reading nobody took; it does
    /// not exist, and the row would claim it does.
    public var reportedWindows: [QuotaWindow] {
        guard let quotaWindows else { return [.fiveHour, .sevenDay] }
        var windows: [QuotaWindow] = []
        for kind in quotaWindows {
            let window: QuotaWindow = kind == .fiveHour ? .fiveHour : .sevenDay
            if !windows.contains(window) { windows.append(window) }
        }
        return windows
    }

    /// What a card row's right-hand tail column carries on a Claude card: the
    /// money and tokens, the Fable weekly figure (``fableTailLabel``), or nothing.
    public enum CardRowTail: Equatable, Sendable {
        case usage
        case fable
        case none
    }

    /// One row under a card's name: a window's bar, or no bar at all (`window`
    /// is `nil`), and what its tail column carries.
    public struct CardRow: Equatable, Sendable {
        public let window: QuotaWindow?
        public let tail: CardRowTail

        public init(window: QuotaWindow?, tail: CardRowTail) {
            self.window = window
            self.tail = tail
        }
    }

    /// The rows a card draws under its name, top to bottom: one per
    /// ``reportedWindows``, the first carrying the money tail and the one after
    /// it the Fable figure.
    ///
    /// A Claude plan with ONE window (Ultra, `quotaWindows: ["sevenDay"]`) has no
    /// second window row to hang the Fable figure on, so it gets a row with no bar
    /// whose tail is the figure, when the account has one. The figure then sits
    /// where it sits on a two-window card, one row under the money, and the card is
    /// as tall as a two-window one. Before this row existed the figure was tied to
    /// row index 1, which an Ultra card never draws, so no Ultra card showed it.
    ///
    /// A Codex card's tails are its own (`CodexCardFacts.tail`), so it never gets
    /// the extra row.
    public var cardRows: [CardRow] {
        let windows = reportedWindows
        var rows = windows.enumerated().map { index, window in
            CardRow(window: window, tail: index == 0 ? .usage : index == 1 ? .fable : .none)
        }
        if windows.count == 1, provider == .anthropic, sevenDayOi != nil {
            rows.append(CardRow(window: nil, tail: .fable))
        }
        return rows
    }

    /// Whether this account's card reserves its `Re-login…` button's width in the
    /// name row: a signed-out Codex account. Its card then measures the plan against
    /// the room the button really leaves, and drops it rather than squeezing it.
    ///
    /// Not a Claude card, though it draws the same button: reserving it there would
    /// move every signed-out Claude card's name, which the Claude panel keeps as it is.
    public var reservesReloginInNameRow: Bool {
        provider == .codex && health == .needsRelogin
    }

    /// `"5h"`, `"7d"`, or the length a Codex plan reported for that slot (`"30d"`).
    ///
    /// Only a Codex row reads its window's length: a Claude row's labels are fixed, and
    /// a row whose length is not on the wire keeps the fixed label too, as every row
    /// drew before lengths were reported.
    public func windowLabel(for window: QuotaWindow) -> String {
        let fixed = window == .fiveHour ? "5h" : "7d"
        guard provider == .codex else { return fixed }
        let minutes = window == .fiveHour ? fiveHourWindowMinutes : sevenDayWindowMinutes
        guard let minutes, minutes > 0 else { return fixed }
        return QuotaFormat.windowLabel(minutes: minutes)
    }

    /// The per-window state word when present, else the shared composite
    /// `quotaState`. NOT by itself the answer to "what should this window's
    /// bar look like" — `fiveHourState`/`sevenDayState` are `nil` both when
    /// this window genuinely has no reading AND when an older `tcr` never
    /// sent the field at all (`decodeIfPresent` collapses both), so on its
    /// own this function cannot tell "no reading, paint neutral" from "old
    /// server, borrow the composite state" and must not be called before
    /// that distinction is made — see ``quotaBarTintSource(for:)``, which
    /// makes it and is what callers outside this file should actually use.
    /// Kept internal-facing (not deprecated/removed) because
    /// `quotaBarTintSource(for:)` still needs exactly this fallback for the
    /// genuine old-server case: a fraction present, its state word absent.
    public func effectiveQuotaState(for window: QuotaWindow) -> QuotaState {
        switch window {
        case .fiveHour: return fiveHourState ?? quotaState
        case .sevenDay: return sevenDayState ?? quotaState
        }
    }

    /// What a window's bar should be tinted with — the answer
    /// `effectiveQuotaState(for:)` alone cannot give. `.unmeasured` when this
    /// window has NO reading (`fiveHour`/`sevenDay` fraction is `nil` — the
    /// same per-window fraction ``hasQuotaEvidence`` reads for the composite
    /// bar, populated on old and new wire alike), `.state` otherwise.
    ///
    /// This is the fix for a real bug: `FleetView`'s `fiveHourTint`/
    /// `sevenDayTint` used to call `effectiveQuotaState(for:)` directly, so
    /// an account whose 7-day window was genuinely spent and whose 5-hour
    /// window had never reported fell through `fiveHourState ?? quotaState`
    /// to the COMPOSITE (7d-driven) state and painted the empty 5h bar red —
    /// exactly the overclaim two-window tinting exists to prevent, and not
    /// exotic: `src/records/quota/mod.rs` populates the two windows independently from
    /// separate response headers, so one sitting at `None` while its sibling
    /// accumulates is ordinary. Proven with the `01d-unmeasured-window-proof`
    /// golden scene before the fix landed (the 5h outline rendered red) and
    /// pinned here by ``QuotaWindowStateTests``.
    public func quotaBarTintSource(for window: QuotaWindow) -> QuotaBarTintSource {
        let fraction: Double? = {
            switch window {
            case .fiveHour: return fiveHour
            case .sevenDay: return sevenDay
            }
        }()
        guard fraction != nil else { return .unmeasured }
        return .state(effectiveQuotaState(for: window))
    }

    /// What the card's 5h line shows on its right: `"$4.20 · 48k out"` — this
    /// account's spend and output tokens for its current quota window.
    ///
    /// `nil` when ``usage`` is `nil`, and the view then draws NOTHING there.
    /// That is the whole rule this property exists to hold: an account the
    /// proxy could not measure gets an empty slot, not a row of zeros, because
    /// `$0.00 · 0` beside a live account is a claim nobody made.
    ///
    /// Every figure carries its unit, because this slot sits in an HStack
    /// beside a percentage and a countdown: a bare `"900"` there reads as 900
    /// requests, 900 dollars or a second percentage. Tokens are `"48k out"`,
    /// never `"48k"`.
    ///
    /// Three markers, each for a fact the figure alone would hide:
    /// - `" today"` on the cost when the bucket is the DAY, which is the
    ///   fallback taken when the server cannot name this window's start
    ///   (``UsageRow/windowOrTodaySpan``). Unmarked, up to 24 hours of spend
    ///   reads as five hours' worth beside a 5h bar.
    /// - `"+"` after the cost when some of the bucket's requests could not be
    ///   priced — `"$5.61+"` is a floor, not a total. The header's `N unpriced`
    ///   clause cannot cover this: it is fleet-wide and computed from `today`.
    /// - the cost dropped entirely, never zeroed, when NOTHING in the bucket
    ///   could be priced; the token count is still a measurement and prints on
    ///   its own. A bucket that served nothing prints `$0.00` — see
    ///   ``UsageTotals/measuredCost`` — except on a Codex row, which never reads
    ///   `$0.00` (``drawnCost(_:)``).
    public var windowUsageLabel: String? {
        guard let usage else { return nil }
        let bucket = usage.windowOrToday
        let tokens = "\(QuotaFormat.tokens(bucket.outputTokens)) out"
        guard let cost = drawnCost(bucket) else { return spanned(tokens, usage) }
        let partial = bucket.unpricedRequests > 0 ? "+" : ""
        return "\(spanned(QuotaFormat.usd(cost) + partial, usage)) · \(tokens)"
    }

    /// The cost the usage label tells: ``UsageTotals/measuredCost``, except none on a
    /// Codex row whose figure prints as `$0.00`, an idle bucket or one priced under half
    /// a cent. A Codex surface never draws `$0.00`, which would claim the traffic was
    /// free, so that row's tokens are told alone. A Claude row's measured zero stays.
    private func drawnCost(_ bucket: UsageTotals) -> Double? {
        guard let cost = bucket.measuredCost else { return nil }
        if provider == .codex, QuotaFormat.usd(cost) == "$0.00" { return nil }
        return cost
    }

    /// `"$9.41 today"` for a day bucket, the figure unchanged for a window one.
    private func spanned(_ figure: String, _ usage: UsageRow) -> String {
        usage.windowOrTodaySpan == .day ? "\(figure) today" : figure
    }

    /// ``windowUsageLabel`` for VoiceOver, where `"·"` is punctuation and
    /// `"48k"` is not self-describing. Spoken as part of the row's combined
    /// label, for the same reason the pills are: a fact only a sighted user
    /// gets is half built.
    ///
    /// Carries the same three markers the drawn label does, in words: the span
    /// is `"today:"` rather than `"this window:"` on the day fallback, and a
    /// partially priced bucket is spoken as `"at least $5.61"`.
    public var windowUsageSpokenLabel: String? {
        guard let usage else { return nil }
        let bucket = usage.windowOrToday
        let span = usage.windowOrTodaySpan == .day ? "today" : "this window"
        let tokens = "\(QuotaFormat.tokens(bucket.outputTokens)) output tokens"
        guard bucket.measuredCost != nil else { return "\(span): \(tokens), cost not priced" }
        guard let cost = drawnCost(bucket) else { return "\(span): \(tokens)" }
        let spoken = QuotaFormat.usd(cost)
        let priced = bucket.unpricedRequests > 0 ? "at least \(spoken)" : spoken
        return "\(span): \(priced), \(tokens)"
    }

    /// What the Fable weekly window's bar is allowed to be tinted with.
    ///
    /// A sibling of ``quotaBarTintSource(for:)`` rather than a third
    /// ``QuotaWindow`` case, because the two differ in exactly the way that
    /// function's doc-comment warns about: `fiveHourState`/`sevenDayState`
    /// legitimately fall back to the composite `quotaState` for an old server
    /// that sent a fraction and no word, and ``sevenDayOiState`` may NEVER do
    /// that — the Fable window gates Fable requests only, so the composite
    /// state is not a weaker reading of it, it is a reading of something else.
    ///
    /// `.unmeasured` when there is no figure, which is also the case the card
    /// uses to draw no Fable row at all.
    public var fableBarTintSource: QuotaBarTintSource {
        guard sevenDayOi != nil else { return .unmeasured }
        guard let state = sevenDayOiState else { return .measuredWithoutState }
        return .state(state)
    }

    /// What the card's 7d line shows on its right: `"fable 71% · in 4d 12h"` —
    /// this account's FABLE weekly window, the third quota window the row
    /// otherwise never names.
    ///
    /// It is a separate window with a separate reset, gating Fable requests
    /// only (`docs/cli.md`, "The weekly quota pair on `--json`"): a non-Fable
    /// request never checks it, and `held[]`/`quotaState` never reflect it. So
    /// it cannot be read off the `7d` bar beside it, and until this slot
    /// existed the panel drew no Fable figure at all while the router was
    /// gating on one.
    ///
    /// `nil` — an EMPTY slot, never `"n/a"` — when ``sevenDayOi`` is `nil`: an
    /// older server, or an account this window has never been learned for. The
    /// same rule ``windowUsageLabel`` follows, and for the same reason: a
    /// figure nobody measured is absent, not zero and not a placeholder.
    ///
    /// The word `fable` carries the span the way `" today"` and `" out"` carry
    /// theirs on the 5h line — a bare `71%` in this slot would be read as the
    /// 7-day percentage beside it restated. The caption is ``sevenDayOiResetAtMs``
    /// through ``QuotaFormat/resetCaption(resetAtMs:now:)``, the same formatter
    /// and the same future-only rule the two window captions use; a window with
    /// no live reset prints the percentage alone.
    public var fableWeeklyLabel: String? { fableWeeklyLabel(now: Date()) }

    /// ``fableWeeklyLabel`` against an explicit clock, so a test is deterministic.
    public func fableWeeklyLabel(now: Date) -> String? {
        guard let sevenDayOi else { return nil }
        let figure = "fable \(QuotaFormat.percent(sevenDayOi))"
        guard let caption = QuotaFormat.resetCaption(resetAtMs: sevenDayOiResetAtMs, now: now)
        else { return figure }
        return "\(figure) · \(caption)"
    }

    /// `"fable 72%"` — the SAME figure as ``fableWeeklyLabel``, for the
    /// trailing column on the card's 7d row rather than a caption line under
    /// the bars (Gil, 2026-09-13: "no like we had both … align it like we had
    /// before").
    ///
    /// NEVER carries a reset caption, in round 1 or round 2. Round 1 tried
    /// showing one whenever it differed from the 7d row's own — measured
    /// against `V4.usageTailWidth` (88pt, hard-ceilinged at 96pt to protect
    /// the bar beside it): even the SHORTEST captioned form, `"fable 0% · in
    /// 1h"`, is already 86.4pt, and the round-1 bridge's own worked example,
    /// `"fable 72% · in 3d 18h"`, is 118.8pt — well past the ceiling. No width
    /// this column can safely take fits a caption, so it never draws one; the
    /// column stays 88pt and Gil approved the render this way 2026-09-13.
    ///
    /// ``fableWeeklyLabel`` is untouched and carries the reset in the tail's
    /// own hover, which has the room.
    public var fableTailLabel: String? {
        guard let sevenDayOi else { return nil }
        return "fable \(QuotaFormat.percent(sevenDayOi))"
    }

    /// ``fableWeeklyLabel`` for VoiceOver, spoken as part of the row's combined
    /// label for the same reason the spend figures are: a fact only a sighted
    /// user gets is half built.
    ///
    /// Names the window in words rather than the printed `"fable"` shorthand,
    /// and says `"used"` after the percentage — utilization and headroom are
    /// the same number read two opposite ways, and a spoken bare percentage has
    /// no bar beside it to disambiguate. The state word is spoken only when the
    /// server sent one (see ``sevenDayOiState``); silence there is the honest
    /// output, not an `"ok"` nobody measured.
    public func fableWeeklySpokenLabel(now: Date) -> String? {
        guard let sevenDayOi else { return nil }
        var spoken = "Fable weekly window: \(QuotaFormat.percent(sevenDayOi)) used"
        if let state = sevenDayOiState { spoken += ", \(state.token)" }
        if let caption = QuotaFormat.resetCaption(resetAtMs: sevenDayOiResetAtMs, now: now) {
            spoken += ", resets \(caption)"
        }
        return spoken
    }

    /// The row's serving counters, as a tooltip: `"102 requests served since
    /// this proxy started · 84% of their input tokens came from cache"`.
    ///
    /// They used to be printed on the 7d line, where the Fable window now sits.
    /// Moving them here is not a demotion of the numbers but of their PLACE: a
    /// running total since process start answers "has this account been used",
    /// which a reader consults once, while the Fable percentage is a live gate
    /// that changes what the router will do next and belongs in the column.
    ///
    /// Both figures say their span, which the one-line form could not afford
    /// to: `102 req` was a count with no window attached, and a reader who
    /// assumed "today" was wrong by however long the proxy had been up
    /// (`Manager.record_served`, `src/manager/snapshot.rs:23` — incremented per
    /// served request and never reset in-process).
    ///
    /// `nil` when the counters are STRUCTURAL — an offline read, where they are
    /// zero because nothing measured them — so the tooltip is absent rather
    /// than reporting a zero as a measurement. ``requests`` is `"n/a"` and
    /// ``cacheHitRatio`` `"n/a"` on their own nulls, the same idiom the printed
    /// line used.
    public func countersTooltip(countersAreStructural: Bool) -> String? {
        guard !countersAreStructural else { return nil }
        return "\(QuotaFormat.count(requests)) requests served since this proxy started · "
            + "\(QuotaFormat.percent(cacheHitRatio)) of their input tokens came from cache"
    }

    /// The row-level "change this account's groups" menu — derived purely
    /// from ``groups``, so a test can assert its shape without touching
    /// SwiftUI (rendered values and state rules live on the model, not in
    /// the view). One
    /// ``AccountGroupMenuAction/remove(group:)`` per membership,
    /// ``AccountGroupMenuAction/removeAll`` only once there is more than one
    /// membership to collapse — a single membership already has its own
    /// removal action, and a second control that does the exact same thing
    /// is noise, not a convenience — and ``AccountGroupMenuAction/addToGroup``
    /// always last. `[.addToGroup]` alone for an account in no group at all:
    /// the missing affordance this round exists to add, so an ungrouped
    /// account gets exactly the one action that applies to it.
    public var groupMenuActions: [AccountGroupMenuAction] {
        let sortedGroups = (groups ?? []).sorted()
        var actions: [AccountGroupMenuAction] = sortedGroups.map { .remove(group: $0) }
        if sortedGroups.count > 1 {
            actions.append(.removeAll)
        }
        actions.append(.addToGroup)
        return actions
    }

    /// The row's own tag list — the entire group-membership UI now that the
    /// dedicated group views are gone: there is no group view, a group is
    /// metadata on an account, shown as a small colored tag. Sorted
    /// alphabetically, same as ``groupMenuActions``, so an account in several
    /// groups renders the same tags in the same order on every poll — a
    /// stable order is the whole point of deriving this here rather than
    /// iterating the wire's own (unordered-in-practice) array in the view.
    /// `[]` for an ungrouped account: no "ungrouped" tag, no reserved space —
    /// the bridge is explicit that silence is correct here.
    public var groupTags: [GroupTag] {
        let reserved = Set(reservedGroups ?? [])
        let parked = Set(parkedGroups ?? [])
        return (groups ?? []).sorted().map { name in
            GroupTag(
                name: name,
                isReserved: reserved.contains(name),
                isParked: parked.contains(name),
                background: (groupColors?[name]).flatMap(GroupTagColor.parse)
            )
        }
    }

    /// Whether this account is out of rotation because one of its groups is
    /// parked — the panel's parked-by-group state, distinct from the row's own
    /// `disabled`.
    ///
    /// `contains`, deliberately not `allSatisfy`, and for the same reason
    /// ``servesGroupTrafficOnly`` gives: the server blocks the account when ANY
    /// of its groups is parked (`Manager::parked_blocks` — `groups.iter()
    /// .any(...)`), so an account in parked `codereview` plus plain `dev`
    /// serves nothing either.
    public var isParkedByGroup: Bool {
        groupTags.contains(where: \.isParked)
    }

    /// The parked groups this row actually carries, sorted — what the pill's
    /// help names so an operator learns WHICH group to unpark rather than
    /// hunting for it. Derived from ``groupTags`` rather than the raw wire
    /// array so it can never name a group the row is not in.
    public var parkedGroupNames: [String] {
        groupTags.filter(\.isParked).map(\.name)
    }

    /// Whether this account is held out of GENERAL rotation because at least one
    /// of its groups is reserved — the panel's "group only" state, and the
    /// reason it must not also claim to be "rotating".
    ///
    /// `contains`, deliberately not `allSatisfy`: the server blocks unrequested
    /// traffic when ANY group on the account is reserved
    /// (`Manager::reserved_blocks` — `groups.iter().any(...)`), so an account in
    /// reserved `codereview` plus plain `dev` serves no pool traffic either.
    /// Mirroring that with `allSatisfy` would label it "rotating" while the
    /// server sent it nothing, which is the misreading this whole state exists
    /// to end.
    ///
    /// Lives here rather than inline in the view so the rule is testable
    /// without standing up SwiftUI, and so there is one place to correct if the
    /// server's predicate ever changes.
    public var servesGroupTrafficOnly: Bool {
        groupTags.contains(where: \.isReserved)
    }

    /// Where this account stands with the pool, or `nil` when there is nothing
    /// to say. Whether the state is worth a PILL is ``RotationState/label``'s
    /// question, not this one: `.rotating` is a real state that draws no pill.
    ///
    /// `"Rotating"` means one thing — the pool is sending this account traffic
    /// right now — and it is the single most misreadable word on the panel,
    /// because every reason it is FALSE is invisible in the account's own quota
    /// numbers. So the ladder is exclusions first, in the order the pre-v4 row
    /// walks them (`FleetView.swift`'s `rotationPill`), and the claim last:
    ///
    ///  - disabled, or ``isParkedByGroup`` — the group's legend and the state
    ///    pill already say it; a second pill saying "Rotating" beside them is
    ///    the contradiction.
    ///  - `health == .needsRelogin` — a dead refresh token. The card used to
    ///    draw ROTATING beside NEEDS RE-LOGIN, which reads as "traffic is
    ///    landing here" over an account serving none, and an operator who reads
    ///    it does not re-login.
    ///  - ``isRejected`` — Anthropic's verdict. Nothing else on the row says
    ///    it: `disabled` is false, the status reads active, and the quota bars
    ///    can look perfectly healthy.
    ///  - ``servesGroupTrafficOnly`` — reserved, so it serves requests that ask
    ///    for its group and no pool traffic at all. `"Group only"`, the word
    ///    the pre-v4 row already uses. Not on a Codex row: no Codex request
    ///    carries a group, so a reserved Codex account serves nothing at all,
    ///    and `Group only` would claim it serves its group. Its state pill says
    ///    UNREACHABLE, which is the whole story, so it gets no second pill.
    ///
    /// Lives on the model rather than in the card so the two panels cannot
    /// drift into two different ladders, and so the rule is testable without
    /// standing up SwiftUI.
    ///
    /// A case, not the word: the card suppresses one of the two on a compact
    /// row, and deciding that by comparing against the string it is about to
    /// draw would break the moment the word changed.
    public var rotation: RotationState? {
        if disabled || isParkedByGroup { return nil }
        if health == .needsRelogin || isRejected { return nil }
        if servesGroupTrafficOnly { return provider == .codex ? nil : .groupOnly }
        return .rotating
    }

    /// What the pool-membership pill says, or `nil` when it draws none, which
    /// now includes the ordinary rotating account.
    public var rotationLabel: String? { rotation.flatMap(\.label) }

    /// The sentence behind this account's state pill — what the word means and,
    /// where there is one, the way out.
    ///
    /// A pill has ten characters. `PARKED` names a state without naming WHICH
    /// group is parked or that `tcr group unpark` puts it back, and the v4 card
    /// dropped the whole hover layer the pre-v4 row had written these sentences
    /// for. Lives on the model so the card and the row cannot end up saying two
    /// different things about one account, and so the remedy is testable
    /// without SwiftUI.
    ///
    /// `nil` where the word is already the whole sentence: `OK` and `NEAR` say
    /// what they mean and have no action attached.
    public var stateHelp: String? {
        if disabled {
            return "Out of the rotation — `tcr` sends this account no traffic. "
                + "`tcr enable \(name)` puts it back."
        }
        if isParkedByGroup {
            let groups = parkedGroupNames.joined(separator: ", ")
            let first = parkedGroupNames.first ?? ""
            return "Out of the rotation — every member of \(groups) is held back. "
                + "`tcr group unpark \(first)` puts them back, live."
        }
        if health == .needsRelogin {
            return "This account's refresh token was rejected. Re-login to repair it; "
                + "no sweep will."
        }
        if isRejected {
            if provider == .codex { return CodexCardFacts.stateHelp(self, now: Date()) }
            return "Anthropic has rejected this account, so the router will never "
                + "select it however healthy its quota looks."
        }
        if !hasQuotaEvidence {
            return "Nothing has been measured about this account yet — not a zero "
                + "reading, no reading at all."
        }
        return nil
    }

    /// The whole card in one sentence — what VoiceOver announces on arriving at
    /// it: `"alice@example.com, Max 20x, rotating, ok, 5h 12% used, 7d 30% used"`.
    ///
    /// The card is an `.accessibilityElement(children: .contain)` container, and
    /// a container with no label has no accessible name: it cannot take focus,
    /// and a user stepping through the panel is told nothing about which account
    /// they have reached. They then had to walk roughly eight stops — name, each
    /// pill, the plan line, each bar — to learn it.
    ///
    /// Built from the same properties the card draws, in the order it draws
    /// them, so the summary cannot claim something the card does not show.
    ///
    /// `isControl` is not a stored fact on `Account` — the control account is
    /// read from `tcr control --show`, a separate call this type never makes
    /// — so the caller passes it in, the same way ``FleetSectionRow/isControl``
    /// already does for the list.
    ///
    /// A Codex card says so after its name (`Codex account`), always: its plan
    /// reads `ChatGPT Pro` and no pill names the provider, so a listener would
    /// otherwise have nothing to go on. A Claude card says `Claude account` only
    /// when `namesProvider` is true, which the panel passes for a fleet that also
    /// holds Codex accounts; a Claude-only fleet hears exactly what it always did.
    ///
    /// A Codex card speaks the windows its plan reports, under the labels it draws
    /// them with, and says first when that is one window (`weekly window only`) or
    /// none (`no usage windows reported`), so a listener does not wait for a 5-hour
    /// reading that does not exist. Its credits come last, as the card shows them.
    public func cardSummaryLabel(
        now: Date, isControl: Bool = false, namesProvider: Bool = false
    ) -> String {
        var parts = [name]
        if provider == .codex {
            parts.append("Codex account")
        } else if namesProvider {
            parts.append("Claude account")
        }
        if let plan, !plan.isEmpty { parts.append(plan) }
        if let usagePromo { parts.append(usagePromo.detail()) }
        if isControl { parts.append("control account") }
        if let word = rotation?.label { parts.append(word.lowercased()) }
        parts.append(FleetTally.Kind(account: self).phrase(for: provider))
        if let signInAgain = signInAgainText() { parts.append(signInAgain) }
        var windows: [(label: String, value: Double?, state: QuotaState?, reset: Int64?)] = [
            (label: "5h", value: fiveHour, state: fiveHourState, reset: fiveHourResetAtMs),
            (label: "7d", value: sevenDay, state: sevenDayState, reset: sevenDayResetAtMs),
        ]
        if provider == .codex {
            let reported = reportedWindows
            if reported == [.sevenDay] {
                let label = windowLabel(for: .sevenDay)
                parts.append(label == "7d" ? "weekly window only" : "\(label) window only")
            } else if reported.isEmpty {
                parts.append("no usage windows reported")
            }
            windows = reported.map { window in
                window == .fiveHour
                    ? (
                        label: windowLabel(for: .fiveHour), value: fiveHour, state: fiveHourState,
                        reset: fiveHourResetAtMs
                    )
                    : (
                        label: windowLabel(for: .sevenDay), value: sevenDay, state: sevenDayState,
                        reset: sevenDayResetAtMs
                    )
            }
        }
        for window in windows {
            guard window.value != nil else { continue }
            parts.append(
                "\(window.label) "
                    + QuotaFormat.spokenWindowValue(
                        value: window.value, state: window.state, resetAtMs: window.reset,
                        now: now))
        }
        if sevenDayOi != nil {
            parts.append(
                "fable "
                    + QuotaFormat.spokenWindowValue(
                        value: sevenDayOi, state: sevenDayOiState,
                        resetAtMs: sevenDayOiResetAtMs, now: now))
        }
        if let credits = CodexCardFacts.creditsText(self) { parts.append(credits) }
        return parts.joined(separator: ", ")
    }

    /// ``cardSummaryLabel(now:)`` against the wall clock.
    public var cardSummaryLabel: String { cardSummaryLabel(now: Date()) }

    /// The sentence behind the pool-membership pill, for the one state that
    /// needs explaining: `Group only` is not a word an operator meets anywhere
    /// else.
    ///
    /// `nil` wherever ``RotationState/label`` is `nil`, `.rotating` included:
    /// a sentence behind a pill nothing draws is a sentence no hover can reach.
    public var rotationHelp: String? {
        switch rotation {
        case .groupOnly:
            let reserved = groupTags.filter(\.isReserved).map(\.name).joined(separator: ", ")
            return "Reserved for \(reserved): this account serves requests that ask for "
                + "that group, and no pool traffic at all."
        case .rotating, .none:
            return nil
        }
    }
}

/// What ``Account/rotation`` found: the two ways an account can stand with the
/// pool.
public enum RotationState: Equatable, Sendable {
    /// The pool is sending this account traffic right now.
    case rotating
    /// Reserved: it serves requests that ask for its group, and no pool
    /// traffic at all. ``Account/servesGroupTrafficOnly``.
    case groupOnly

    /// The pill's word, or `nil` for a state that draws no pill.
    ///
    /// `.rotating` draws none. Every exclusion above it in ``Account/rotation``
    /// already returns `nil`, so a card that carries no pool word is a card
    /// where the pool is sending traffic: the word was on every healthy card at
    /// once and so separated none of them, while taking a pill's width off the
    /// one thing that tells two cards apart, the name. Same reasoning the
    /// parked and re-login cases are already decided by, one step further: the
    /// pool sending traffic is the default, and the default is silent.
    ///
    /// `"Group only"` keeps its pill. It is the rarer state, it is the one an
    /// operator cannot infer from anything else on the card, and silence there
    /// would read as the default it is not.
    public var label: String? {
        switch self {
        case .rotating: return nil
        case .groupOnly: return "Group only"
        }
    }
}

/// One entry in ``Account/groupMenuActions``, the row-level context menu
/// that changes which groups an account belongs to — right-click on the
/// account itself, the affordance the bridge specifically asked for because
/// membership used to be reachable only from a section-header menu.
public enum AccountGroupMenuAction: Equatable, Hashable, Sendable {
    /// `tcr group rm <group> <account>` for exactly this one membership.
    case remove(group: String)
    /// One `tcr group rm <group> <account>` per current membership — there
    /// is no server-side "remove this account from every group" call, so
    /// the view issues the same single-membership command this case's
    /// sibling does, once per group.
    case removeAll
    /// Opens the "add to an existing group" submenu.
    case addToGroup
}

/// One colored tag on an account row (``Account/groupTags``) — the entire
/// group UI now that the deck cards, sections and Groups tab are gone.
public struct GroupTag: Equatable, Sendable, Identifiable {
    public let name: String
    /// Held out of the general pool. Must be legible WITHOUT relying on
    /// ``background`` alone — colour already carries the group's identity,
    /// so the view distinguishes a reserved tag by shape/glyph, not hue.
    public let isReserved: Bool
    /// Held out of rotation ENTIRELY — every member of this group, until an
    /// operator unparks it. Independent of ``isReserved``: a group can be
    /// both, and the view draws them as two separate cues because they are two
    /// separate facts.
    public let isParked: Bool
    /// The wire-resolved colour for this group, or `nil` when the server
    /// never sent one (older build, or this group missing from
    /// ``Account/groupColors``) — the view falls back to a neutral token
    /// rather than guessing a colour client-side.
    public let background: GroupTagColor.RGB?

    public init(
        name: String, isReserved: Bool, isParked: Bool = false,
        background: GroupTagColor.RGB?
    ) {
        self.name = name
        self.isReserved = isReserved
        self.isParked = isParked
        self.background = background
    }

    public var id: String { name }
}

/// Parsing and legibility for a server-resolved group colour. Kept pure and
/// `Foundation`-only (no `SwiftUI`/`AppKit` import) so it is testable from
/// this package without linking the view layer — the view converts
/// ``RGB`` to a `Color` at the last possible step.
public enum GroupTagColor {
    public struct RGB: Equatable, Sendable {
        /// 0...1, sRGB.
        public let red: Double
        public let green: Double
        public let blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }
    }

    /// `"#32d74b"` → an `RGB` in `0...1`. `nil` for anything that is not
    /// exactly `#` followed by six hex digits — a malformed wire value falls
    /// back to the neutral token at the call site rather than crashing or
    /// rendering black-on-black.
    public static func parse(_ hex: String) -> RGB? {
        var s = Substring(hex)
        guard s.hasPrefix("#") else { return nil }
        s = s.dropFirst()
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        return RGB(
            red: Double((value >> 16) & 0xff) / 255,
            green: Double((value >> 8) & 0xff) / 255,
            blue: Double(value & 0xff) / 255
        )
    }

    /// True when black text reads better than white on this background.
    ///
    /// WCAG's own relative-luminance formula (gamma-corrected sRGB channels,
    /// weighted 0.2126/0.7152/0.0722 for red/green/blue) crossed against the
    /// 0.5 midpoint recommended for exactly this text-on-background choice.
    /// An operator picks the hue, and this is what keeps an unlucky pick — a
    /// pale yellow, a near-white — from rendering unreadable text instead of
    /// choosing one fixed foreground and hoping.
    public static func isLight(_ rgb: RGB) -> Bool {
        func channel(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let luminance =
            0.2126 * channel(rgb.red) + 0.7152 * channel(rgb.green) + 0.0722 * channel(rgb.blue)
        return luminance > 0.5
    }
}

/// The two things a quota bar's fill/outline can honestly show: no reading
/// at all, or a real per-window state. Kept distinct from a bare
/// `QuotaState?` so a caller cannot accidentally collapse "unmeasured" into
/// some default `QuotaState` case — the type itself forces handling both.
public enum QuotaBarTintSource: Equatable, Sendable {
    case unmeasured
    case state(QuotaState)
    /// The window has a reading, and the server sent no state word for it —
    /// the Fable weekly window against a build that reports the figure but not
    /// its band (``Account/sevenDayOiState`` `nil`).
    ///
    /// Its own case rather than `.state(.unknown(""))` or a fall-through to
    /// the composite: the bar must DRAW, because something really was
    /// measured, and it must draw neutral, because borrowing `quotaState` here
    /// is the exact overclaim ``Account/quotaBarTintSource(for:)`` exists to
    /// prevent one window over. An empty `.unknown` token would also be spoken
    /// as an empty word.
    case measuredWithoutState
}

/// One bucket of the fleet breakdown line.
///
/// `disabled` is its own bucket rather than a quota state: an operator-disabled
/// account has a `quotaState` like any other, but counting it as `ok` would
/// inflate the capacity the fleet actually has. Every account lands in exactly
/// one bucket, so the buckets always sum to `accounts.count`.
public struct FleetTally: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case ok
        case near
        case spent
        case unknown
        /// The refresh token was rejected — `AccountHealth.needsRelogin`. Its
        /// own bucket, checked BEFORE `hasQuotaEvidence` in `init(account:)`:
        /// these accounts also have no quota reading, and folding them into
        /// `.unmeasured` would tell the operator to wait for a sweep that will
        /// never fix a dead credential.
        case needsRelogin
        /// Anthropic itself has rejected the account — ``Account/isRejected``,
        /// the server's own `gate == "rejected"`. Its own bucket for the same
        /// reason ``needsRelogin`` is one: the router will never select this
        /// account however healthy its quota reads, so counting its last-known
        /// `.ok` state as capacity is a claim the fleet cannot honour. The
        /// pre-v4 row has drawn this case since the `gate` key shipped
        /// (`FleetView.swift`'s rotation pill); the tally had no bucket for it,
        /// so the v4 card drew a lone green OK over it.
        case rejected
        /// Enabled, but nothing has ever been measured about it. Its own bucket
        /// because folding it into `ok` is precisely the overclaim this exists
        /// to stop, and folding it into `unknown` would conflate "a quota state
        /// this build cannot name" with "no quota state at all".
        case unmeasured
        case disabled
        /// A Codex account in a reserved group, ``Account/isUnreachable``. A
        /// Codex session cannot ask for a group, so no request can reach it,
        /// however healthy its quota reads. Counted on its own, never as ready
        /// and never as parked: the operator did not park it, and the remedy is
        /// to take it out of that group. Only a Codex row lands here.
        case unreachable

        public var token: String {
            switch self {
            case .ok: return "ok"
            case .near: return "near"
            case .spent: return "spent"
            case .unknown: return "unknown"
            case .needsRelogin: return "need re-login"
            case .rejected: return "rejected"
            case .unmeasured: return "unmeasured"
            case .disabled: return "disabled"
            case .unreachable: return "unreachable"
            }
        }

        /// The same bucket as a WORD, for the summary sentence: `9 ready`,
        /// `3 near limit`, `1 unmeasured`.
        ///
        /// Not ``token``, and not a rename of it: the panel says both, in two
        /// registers the mockup uses side by side. A pill inside a group is
        /// `5 OK` — three characters beside five other pills — while the
        /// sentence under the title is prose and has to survive being read out
        /// loud, where "ok" and "near" say less than "ready" and "near limit".
        /// `token` is also what a test and the pre-v4 panel assert on.
        public var phrase: String {
            switch self {
            case .ok: return "ready"
            case .near: return "near limit"
            case .spent: return "spent"
            case .unknown: return "unknown"
            case .needsRelogin: return "need re-login"
            case .rejected: return "rejected by Anthropic"
            case .unmeasured: return "unmeasured"
            case .disabled: return "parked"
            case .unreachable: return "unreachable"
            }
        }

        /// ``phrase`` for one provider's row. A refusal is worded as the
        /// provider's own: Anthropic rejects a Claude account, ChatGPT refuses
        /// a Codex one. Every other bucket reads the same for both.
        public func phrase(for provider: Provider) -> String {
            if self == .rejected, provider == .codex { return "refused by ChatGPT" }
            return phrase
        }

        /// The same bucket as the v4 account card's state PILL: `OK`, `Near`,
        /// `Needs re-login`.
        ///
        /// The third register, and like ``phrase`` not a rename of ``token``:
        /// a pill is a label in title case, so it says `Needs re-login` where
        /// the tally says `need re-login`, and `Parked` where ``token`` keeps
        /// `disabled`. It lives here beside the other two, rather than in the
        /// card, so a new case cannot be added to one register and left out
        /// of another, and so the words can be tested: the test target links
        /// this module only and cannot build the card.
        public var pillText: String {
            switch self {
            case .ok: return "OK"
            case .near: return "Near"
            case .spent: return "Spent"
            case .unknown: return "Unknown"
            case .needsRelogin: return "Needs re-login"
            case .rejected: return "Rejected"
            case .unmeasured: return "Unmeasured"
            case .disabled: return "Parked"
            case .unreachable: return "Unreachable"
            }
        }

        /// ``pillText`` for one provider's row: `Refused` on a refused Codex
        /// row, the word ChatGPT's own refusal earns, and this register's word
        /// everywhere else. One function, beside the register it extends, so
        /// the card and anything after it read one answer.
        public func pillText(for provider: Provider) -> String {
            if self == .rejected, provider == .codex { return "Refused" }
            return pillText
        }

        /// The bucket an *enabled* account's quota state falls into.
        init(quotaState: QuotaState) {
            switch quotaState {
            case .ok: self = .ok
            case .near: self = .near
            case .spent: self = .spent
            case .unknown: self = .unknown
            }
        }

        /// The bucket ANY account falls into, measurement included.
        ///
        /// On a Claude row the ladder is the pre-v4 rotation pill's own branch
        /// order (`FleetView.swift`'s `rotationPill`), because a card and a row
        /// looking at one account may not reach two verdicts. The Codex rungs
        /// sit among them, each tested only on a Codex row:
        ///
        ///  1. `disabled` — the operator's own decision, and the reason this
        ///     bucket exists at all: an account held out by hand still has a
        ///     `quotaState`, and counting it as `ok` inflates the capacity the
        ///     fleet has.
        ///  2. ``Account/isParkedByGroup`` — the SERVER holds it out because
        ///     one of its groups is parked. Same bucket, same word ("parked"),
        ///     because the operator faces the same fact: nothing lands here.
        ///     It used to fall through to the quota cases, so inside one box
        ///     legended PARKED two equally idle accounts read `OK` and
        ///     `PARKED`, and the headline counted the `OK` one as capacity.
        ///  3. `health == .needsRelogin` — a dead credential.
        ///  4. ``Account/isUnreachable`` — a Codex row in a reserved group,
        ///     which no Codex request can reach.
        ///  5. ``Account/isRejected`` — Anthropic's own verdict — or a refused
        ///     Codex row, for either of its two causes: a usage refusal that
        ///     names its limit (``Account/isRefusedHold``) or a 403
        ///     (``Account/isForbiddenHold``).
        ///  6. the quota state, or `.unmeasured` when nothing was ever probed.
        ///
        /// 3 to 5 sit ahead of `hasQuotaEvidence` deliberately: a broken,
        /// unreachable or refused account may have no quota reading either, and
        /// checking evidence first would land every one of them back in
        /// `.unmeasured` — telling the operator to wait for a sweep that will
        /// never fix any of those causes. 4 and the Codex half of 5
        /// start with the row's provider, so no Claude row moves.
        ///
        /// Public because the v4 account card (`PanelV4/AccountCard.swift`, a
        /// different module) draws its state pill from this and nothing else:
        /// the card's pill and the group's tally are then the same
        /// classification, which is the defect the pre-v4 card had — an OK pill
        /// over a 98% bar.
        public init(account: Account) {
            if account.disabled || account.isParkedByGroup {
                self = .disabled
            } else if account.health == .needsRelogin {
                self = .needsRelogin
            } else if account.isUnreachable {
                self = .unreachable

            } else if account.isRejected || account.isRefusedHold || account.isForbiddenHold {
                self = .rejected
            } else {
                self = account.hasQuotaEvidence ? Kind(quotaState: account.quotaState) : .unmeasured
            }
        }
    }

    public let kind: Kind
    public let count: Int

    public init(kind: Kind, count: Int) {
        self.kind = kind
        self.count = count
    }

    /// `"7 spent"` — the pill form, inside a group's tally row.
    public var label: String { "\(count) \(kind.token)" }

    /// `"9 ready"` — the sentence form, for the summary line under the title.
    public var sentenceLabel: String { "\(count) \(kind.phrase)" }
}

/// The decoded fleet, plus the facts that are properties of the *fetch* rather
/// than of any one account.
public struct Fleet: Equatable, Sendable {
    /// A row of the array that would not decode, kept so the panel can admit it
    /// exists. Carries its position and the decoder's own words — an operator
    /// who can see "row 2: valueNotFound … quota" can report a real bug; one who
    /// sees twelve accounts where there were thirteen cannot.
    public struct UnreadableRow: Equatable, Sendable {
        /// Zero-based index in the array `tcr status --json` emitted.
        public let index: Int
        public let message: String

        public init(index: Int, message: String) {
            self.index = index
            self.message = message
        }
    }

    public let accounts: [Account]
    /// Rows that failed to decode. Never dropped silently — see ``unreadableNotice``.
    public let unreadable: [UnreadableRow]

    /// Every session the proxy has seen in the last hour (F2 + F3).
    /// **Never populated by ``decode(_:)``** — see this property's own
    /// placement, a stored field rather than something read off ``accounts``.
    ///
    /// `sessions` does not ride `tcr status --json`, which is a bare array of
    /// accounts and has clients that depend on being exactly that. The merged
    /// F1 work (`tcr#232`) put the rows on the PROXY's own
    /// `/_tcr/status` HTTP response, behind the proxy api-key, and this app
    /// may never read that key or `~/.config/tcr.json` — see
    /// `CLAUDE.md`'s "No credentials, ever". So the channel is a second
    /// SHELL-OUT, the way every other fact in this app arrives: `tcr sessions
    /// --json` (`sessions()`, `src/verbs/cli/live_reads.rs`) prints `{"supported", "sessions"}`
    /// and ``StatusPoller`` folds it onto the fleet with ``withSessions(_:)``.
    public let sessions: [Session]
    /// Session rows that failed to decode, kept separate from account rows.
    public let unreadableSessions: [UnreadableRow]

    /// Where this read's ``sessions`` came from — or, when it has none, the
    /// reason, because the panel draws a different sentence for each. Not a
    /// bare `Bool`: "the bundled tcr is too old to ask", "the running server
    /// is too old to answer" and "the server answered, nothing is live" are
    /// three different things to tell an operator, and a `false` collapses
    /// them into one wrong one.
    public let sessionsChannel: SessionsChannel

    /// How hot the serving Mac runs and how hard its fans work, as the proxy
    /// read them through AppleSMC (`crates/tcr-smc`, `StatusPayload::heat`).
    /// Arrives on the same `tcr sessions --json` object as ``sessions``, and
    /// for the same reason: `tcr status --json` is a bare array of accounts
    /// with no place for a machine-wide fact. Nil when the proxy has no SMC to
    /// read, predates the key, or the sessions half of the poll failed.
    public let heat: HeatReading?

    /// What the proxy's fan controller is doing (``FanControl``), from the same
    /// object as ``heat``. Nil from a proxy that predates fan control, and when
    /// the object would not decode (logged once).
    public let fanControl: FanControl?

    /// Whether the CURRENT read populated ``sessions`` at all — distinct from
    /// an empty ``sessions``, which is also true of a server with nothing live
    /// right now. Derived from ``sessionsChannel`` rather than stored beside
    /// it: two fields saying one thing is two fields that can disagree.
    public var sessionsSupported: Bool { sessionsChannel == .live }

    /// The fixture/decode-shaped initializer, kept for every caller written
    /// before the channel existed. `sessionsSupported: true` means ``live``;
    /// `false` means nothing was asked (``notAttempted``), which is the truth
    /// for a `Fleet` built straight from ``decode(_:)`` or from a fixture.
    public init(
        accounts: [Account],
        unreadable: [UnreadableRow] = [],
        sessions: [Session] = [],
        sessionsSupported: Bool = false,
        unreadableSessions: [UnreadableRow] = []
    ) {
        self.init(
            accounts: accounts,
            unreadable: unreadable,
            sessions: sessions,
            sessionsChannel: sessionsSupported ? .live : .notAttempted,
            unreadableSessions: unreadableSessions)
    }

    public init(
        accounts: [Account],
        unreadable: [UnreadableRow] = [],
        sessions: [Session] = [],
        sessionsChannel: SessionsChannel,
        unreadableSessions: [UnreadableRow] = [],
        heat: HeatReading? = nil,
        fanControl: FanControl? = nil
    ) {
        self.accounts = accounts
        self.unreadable = unreadable
        self.sessions = sessions
        self.sessionsChannel = sessionsChannel
        self.unreadableSessions = unreadableSessions
        self.heat = heat
        self.fanControl = fanControl
    }

    /// What the `tcr sessions --json` half of a poll produced.
    ///
    /// Every case but ``live`` leaves ``sessions`` empty and
    /// ``sessionsSupported`` `false`, which is what keeps a failure of the
    /// SECOND call from ever poisoning the first: the fleet renders exactly as
    /// it did before this channel existed. The cases differ only in what the
    /// tab banner is allowed to SAY, and that is the point — the one sentence
    /// on screen used to blame the server for every one of them, including the
    /// case where the server is fine and the bundled `tcr` is the old half.
    public enum SessionsChannel: Equatable, Sendable {
        /// Nothing asked. A `Fleet` straight out of ``decode(_:)``, or a
        /// fixture.
        case notAttempted
        /// The bundled `tcr` has no `sessions` subcommand — clap refused the
        /// argument. The app is the old half here, not the proxy.
        case toolPredatesSessions
        /// `tcr sessions` ran and failed for some other reason (no server on
        /// the port, a rejected api-key, a wedged proxy). Carries the CLI's
        /// own stderr so an operator sees the real cause.
        case commandFailed(String)
        /// It exited 0 and printed something this build could not decode.
        case unreadable(String)
        /// It answered, and the running server's payload carried no `sessions`
        /// key at all — a proxy built before F1.
        case serverPredatesSessions
        /// A live read. ``sessions`` may still be empty: that is an idle
        /// proxy, and it gets its own sentence.
        case live
    }

    /// One `tcr sessions --json` read, decoded.
    public struct SessionsRead: Equatable, Sendable {
        public let sessions: [Session]
        public let channel: SessionsChannel
        /// Rows that would not decode, same rule ``decode(_:)`` follows for
        /// accounts: one bad row costs one row, never the tab.
        public let unreadable: [UnreadableRow]
        /// The document's `heat` object, see ``Fleet/heat``.
        public let heat: HeatReading?
        /// The document's `fanControl` object, see ``Fleet/fanControl``.
        public let fanControl: FanControl?

        public init(
            sessions: [Session] = [],
            channel: SessionsChannel,
            unreadable: [UnreadableRow] = [],
            heat: HeatReading? = nil,
            fanControl: FanControl? = nil
        ) {
            self.sessions = sessions
            self.channel = channel
            self.unreadable = unreadable
            self.heat = heat
            self.fanControl = fanControl
        }
    }

    /// Fold a sessions read onto this fleet. The accounts half is untouched by
    /// construction — the second call can only ever ADD.
    public func withSessions(_ read: SessionsRead) -> Fleet {
        Fleet(
            accounts: accounts,
            unreadable: unreadable,
            sessions: read.sessions,
            sessionsChannel: read.channel,
            unreadableSessions: read.unreadable,
            heat: read.heat,
            fanControl: read.fanControl)
    }

    /// The document's `heat` object, or nil when there is none. Every key of
    /// it is optional (``HeatReading``'s decoder), so only a `heat` that is
    /// not an object, or a key of the wrong type, fails here; that costs the
    /// heat clause and nothing else, the same containment the session rows
    /// get, and the line draws as it does with no SMC. The failure is logged,
    /// once per distinct message (``HeatDecodeLog``), so a bad object that
    /// arrives every poll is one line, not one every three seconds.
    static func decodeHeat(_ value: Any?, log: (String) -> Void = HeatDecodeLog.shared.once)
        -> HeatReading?
    {
        decodeMachineObject(value, named: "heat reading", log: log)
    }

    /// The document's `fanControl` object (``FanControl``), or nil when there
    /// is none. Same containment as ``decodeHeat(_:log:)``: one that will not
    /// decode is logged once and left out, and the popover then says the tcr
    /// cannot control fans rather than guessing at a state.
    static func decodeFanControl(
        _ value: Any?, log: (String) -> Void = HeatDecodeLog.shared.once
    ) -> FanControl? {
        decodeMachineObject(value, named: "fan control", log: log)
    }

    private static func decodeMachineObject<T: Decodable>(
        _ value: Any?, named name: String, log: (String) -> Void
    ) -> T? {
        guard let value else { return nil }
        guard JSONSerialization.isValidJSONObject(value) else {
            log("TcrBar: the poll's \(name) is not a JSON object; left out")
            return nil
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: value, options: [])
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            log("TcrBar: the poll's \(name) did not decode, so it is left out: \(error)")
            return nil
        }
    }

    /// Decode `{"supported": Bool, "sessions": [...]}` — `tcr sessions
    /// --json`'s document.
    ///
    /// Row-at-a-time for the same reason ``decode(_:)`` is: a single
    /// unexpected null in one session must not cost the other twenty-one.
    /// A body that is not that object throws, so the caller can say
    /// "unreadable" rather than draw an empty tab that reads as "nothing is
    /// running".
    public static func decodeSessions(_ data: Data) throws -> SessionsRead {
        let top = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        guard let object = top as? [String: Any] else {
            throw DecodingError.typeMismatch(
                [String: Any].self,
                DecodingError.Context(
                    codingPath: [],
                    debugDescription:
                        "tcr sessions --json emits a JSON object; got \(type(of: top))"
                )
            )
        }
        guard let supported = object["supported"] as? Bool else {
            throw DecodingError.keyNotFound(
                CodingKeys.supported,
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "no boolean `supported` key"
                )
            )
        }
        let heat = decodeHeat(object["heat"])
        let fanControl = decodeFanControl(object["fanControl"])
        guard supported else {
            return SessionsRead(
                channel: .serverPredatesSessions, heat: heat, fanControl: fanControl)
        }

        let rows = object["sessions"] as? [Any] ?? []
        let decoder = JSONDecoder()
        var sessions: [Session] = []
        var unreadable: [UnreadableRow] = []
        for (index, row) in rows.enumerated() {
            // Same guard ``decode(_:)`` carries: `data(withJSONObject:)`
            // raises an Objective-C exception on a fragment, which Swift
            // cannot catch.
            guard JSONSerialization.isValidJSONObject(row) else {
                unreadable.append(
                    UnreadableRow(index: index, message: "session row is not a JSON object"))
                continue
            }
            do {
                let rowData = try JSONSerialization.data(withJSONObject: row, options: [])
                sessions.append(try decoder.decode(Session.self, from: rowData))
            } catch {
                unreadable.append(UnreadableRow(index: index, message: "\(error)"))
            }
        }
        return SessionsRead(
            sessions: sessions, channel: .live, unreadable: unreadable, heat: heat,
            fanControl: fanControl)
    }

    private enum CodingKeys: String, CodingKey {
        case supported
    }

    /// The sentence the Sessions and Tools tabs show when there is no session
    /// data — one per ``SessionsChannel`` case, because the old single string
    /// ("This server predates sessions — update tcr.") was a guess that was
    /// wrong for three of the five.
    ///
    /// `nil` on ``live``: there is nothing to apologise for, and the tab
    /// either lists rows or draws its own idle sentence.
    public var sessionsUnavailableDetail: String? {
        switch sessionsChannel {
        case .live:
            return nil
        case .notAttempted, .serverPredatesSessions:
            return "This server predates sessions — update tcr."
        case .toolPredatesSessions:
            return "This copy of tcr predates sessions — update the app."
        case .commandFailed(let why):
            let trimmed = why.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "tcr sessions failed." }
            return "tcr sessions failed: \(trimmed)"
        case .unreadable(let why):
            let trimmed = why.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "tcr sessions printed something unreadable." }
            return "tcr sessions printed something unreadable: \(trimmed)"
        }
    }

    /// Decode the array **one row at a time**.
    ///
    /// `JSONDecoder().decode([Account].self, …)` is atomic: a single unexpected
    /// null anywhere in the array throws, and the panel loses the entire fleet.
    /// That is a wildly disproportionate blast radius for a read-only status
    /// display, and it is exactly what happened when one never-probed account
    /// arrived with `"quota": null`. Here each element is decoded on its own, so
    /// one bad row costs one row.
    ///
    /// Malformed *input* is still an error: a payload that is not a JSON array
    /// throws, so `StatusPoller` can keep saying "unreadable output" rather than
    /// reporting an empty fleet, which would read as "you have no accounts".
    public static func decode(_ data: Data) throws -> Fleet {
        let top = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        guard let rows = top as? [Any] else {
            throw DecodingError.typeMismatch(
                [Any].self,
                DecodingError.Context(
                    codingPath: [],
                    debugDescription:
                        "tcr status --json emits a bare JSON array; got \(type(of: top))"
                )
            )
        }

        let decoder = JSONDecoder()
        var accounts: [Account] = []
        var unreadable: [UnreadableRow] = []
        for (index, row) in rows.enumerated() {
            // `data(withJSONObject:)` raises an *Objective-C* exception on a
            // fragment, which Swift cannot catch — so ask first rather than
            // letting a row of `42` take the process down.
            guard JSONSerialization.isValidJSONObject(row) else {
                unreadable.append(
                    UnreadableRow(index: index, message: "row is not a JSON object")
                )
                continue
            }
            do {
                let rowData = try JSONSerialization.data(withJSONObject: row, options: [])
                accounts.append(try decoder.decode(Account.self, from: rowData))
            } catch {
                unreadable.append(UnreadableRow(index: index, message: "\(error)"))
            }
        }
        return Fleet(accounts: accounts, unreadable: unreadable)
    }

    /// How many rows `tcr` sent that this build could not read.
    public var unreadableCount: Int { unreadable.count }

    /// `"1 account unreadable"`, or `nil` when every row decoded. Shown in the
    /// panel: a skipped row must never be indistinguishable from an account that
    /// does not exist.
    public var unreadableNotice: String? {
        var parts: [String] = []
        if unreadableCount > 0 {
            let noun = unreadableCount == 1 ? "account" : "accounts"
            parts.append("\(unreadableCount) \(noun)")
        }
        if !unreadableSessions.isEmpty {
            let noun = unreadableSessions.count == 1 ? "session" : "sessions"
            parts.append("\(unreadableSessions.count) \(noun)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ") + " unreadable"
    }

    /// Every row carries the same `source`; take the first and say so.
    public var source: StatusSource { accounts.first?.source ?? .unknown("none") }

    public var serverSha: String? { accounts.first?.serverSha }
    public var serverDirty: Bool { accounts.first?.serverDirty ?? false }

    /// Whether any row is a Codex account, in any state: disabled, parked or
    /// broken included. Every Codex element the panel draws is gated on this,
    /// re-read on every poll. A fleet without one is Claude-only, and draws what
    /// it drew before Codex accounts existed.
    public var holdsCodex: Bool { accounts.contains { $0.provider == .codex } }
    /// Whether any row is an Anthropic account, in any state.
    public var holdsAnthropic: Bool { accounts.contains { $0.provider == .anthropic } }

    public var toolsTotalCalls: Int { sessions.reduce(0) { $0 + $1.tools.calls } }
    public var toolsTotalErrors: Int { sessions.reduce(0) { $0 + $1.tools.errors } }
    public var toolsTotalTimeouts: Int { sessions.reduce(0) { $0 + $1.tools.timeouts } }

    /// What every currently-live session has cost, summed — the Sessions
    /// summary's "$1,582 live" clause. Distinct from ``todayCost``: that sums
    /// every ACCOUNT's `usage.today`, including traffic from sessions that have
    /// already aged out of ``sessions``; this sums only the sessions the proxy
    /// still has open right now. `nil` only when not one live session could be
    /// priced — the same "never a fabricated zero" rule ``todayCost`` follows.
    /// Summed over ``Session/pricedCostUsd``, so an unpriced Codex session adds
    /// nothing.
    public var sessionsLiveCost: Double? {
        sessions.reduce(nil) { UsageTotals.addCost($0, $1.pricedCostUsd) }
    }

    public var sessionsLiveCostLabel: String? {
        Session.formatCost(sessionsLiveCost, isPartial: sessions.contains { $0.unpricedRequests > 0 })
    }

    /// How many distinct accounts the live sessions are attributed to, over how
    /// many accounts exist at all — the Sessions summary's "10/18 accounts".
    /// A session with no attributed account (``Session/account`` `nil`) does
    /// not count toward the numerator: it is not evidence that some particular
    /// account is active.
    public var sessionsDistinctAccountCount: Int {
        Set(sessions.compactMap(\.account)).count
    }

    /// `nil`, not `0`, when not one session reports ``SessionTools/overOneMinute``
    /// — against today's server, that is every session, and the Tools tab
    /// summary line drops its own clause rather than claim a measured zero.
    public var toolsOverOneMinute: Int? {
        let known = sessions.compactMap(\.tools.overOneMinute)
        guard !known.isEmpty else { return nil }
        return known.reduce(0, +)
    }

    /// One row per category — the mockup's `BY TOOL`
    /// list: Bash, Agent, and Read/Grep/Glob/Edit pooled as one bucket
    /// (the panel groups them), then codex's shell, edit and other calls,
    /// each bucket chosen by ``ToolCallLabel/category(forTool:provider:)``
    /// for the provider of the session that made the call. `nil` when
    /// not one session reports `byTool`, the same "silence over a fake zero"
    /// rule as ``toolsOverOneMinute``. The per-category median is the mean of
    /// each contributing session's own p50 — an approximation stated as one
    /// in ``ToolCategory/medianSeconds``'s own doc-comment, not a true
    /// fleet-wide median (this build never sees the raw per-call durations,
    /// only each session's already-reduced p50).
    public var toolsByCategory: [ToolCategory]? {
        let allBuckets = sessions.flatMap { session in
            session.tools.byTool.map { (provider: session.provider, row: $0) }
        }
        guard !allBuckets.isEmpty else { return nil }
        let grouped = Dictionary(grouping: allBuckets) {
            ToolCallLabel.category(forTool: $0.row.tool, provider: $0.provider)
        }
        return ToolCallLabel.categoryOrder.compactMap { name in
            guard let rows = grouped[name]?.map(\.row), !rows.isEmpty else { return nil }
            let calls = rows.reduce(0) { $0 + $1.calls }
            let medians = rows.compactMap(\.secondsP50)
            let median = medians.isEmpty ? nil : medians.reduce(0, +) / Double(medians.count)
            return ToolCategory(name: name, calls: calls, medianSeconds: median)
        }
    }

    /// The p50 of the bucket the median call falls in — the one figure the
    /// `BY TOOL` line ends with. See ``ToolCategory/summaryLine(_:medianSeconds:)``
    /// for why this and not a mean. `nil` when no bucket reported a p50.
    public var toolsMedianSeconds: Double? {
        let buckets = sessions.flatMap(\.tools.byTool)
            .compactMap { row -> (calls: Int, p50: Double)? in
                guard let p50 = row.secondsP50, row.calls > 0 else { return nil }
                return (row.calls, p50)
            }
            .sorted { $0.p50 < $1.p50 }
        let total = buckets.reduce(0) { $0 + $1.calls }
        guard total > 0 else { return nil }
        var seen = 0
        for bucket in buckets {
            seen += bucket.calls
            if Double(seen) >= Double(total) / 2 { return bucket.p50 }
        }
        return buckets.last?.p50
    }

    /// Today's timeouts by command class, biggest first — the
    /// `TIMED OUT TODAY` card. `nil`, never an empty array, when not one
    /// session reports ``SessionTools/timeoutsByClass``: against a server
    /// built before that field the section is HIDDEN, because a card reading
    /// "wait 0 · build 0" claims a measurement nobody made.
    ///
    /// Ties break on the class name so two polls carrying identical data draw
    /// the rows in identical order.
    public var toolsTimeoutClasses: [ToolTimeoutClass]? {
        var counts: [String: Int] = [:]
        for session in sessions {
            for (name, count) in session.tools.timeoutsByClass {
                counts[name, default: 0] += count
            }
        }
        guard !counts.isEmpty else { return nil }
        // A Bash call is filed under its class; anything else under its own
        // tool name, which is how a timed-out `WebFetch` reaches the card.
        let entries = sessions.flatMap { session in
            session.tools.timedOut.map {
                SessionToolEntry(sessionId: session.sessionId, call: $0, provider: session.provider)
            }
        }
        let calls = Dictionary(grouping: entries) { $0.call.commandClass ?? $0.call.tool }
        return
            counts
            .map { ToolTimeoutClass(name: $0.key, count: $0.value, calls: calls[$0.key] ?? []) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.name < rhs.name
            }
    }

    /// Every tool call currently running, pooled across every session, each
    /// nearest its own deadline first.
    /// `docs/design/tools-tab.md`'s first question is "is something stuck or
    /// about to time out" — but age alone answers a different question, since
    /// only a ``ToolCall/capped`` call HAS a timeout to be near. An
    /// `Agent` running two legitimate hours would otherwise outrank a `Bash`
    /// call thirty seconds from being killed and push it under the fold.
    ///
    /// So: capped calls first, nearest their own deadline first. A deadline is
    /// the call's start plus its cap (``ToolCall/timeoutCap(bashTimeout:)``,
    /// the expression the row's ring reads), so a codex call 20 s from its own
    /// 120 s timeout outranks a `Bash` call with nine minutes of its 600 s
    /// left, though the `Bash` call is older. Among calls that share a cap the
    /// deadline order is the age order, oldest first, and equal deadlines fall
    /// back to the start time. Uncapped calls with a known age follow, oldest
    /// first; a call with no `startedMs` has no elapsed time to rank at all
    /// and sorts LAST of all, capped or not — three tiers, not two, because a
    /// capped-but-ageless call is no more actionable than an uncapped one.
    public var toolsRunning: [SessionToolEntry] {
        // 0 = capped with a known age, 1 = uncapped with a known age,
        // 2 = age unknown.
        func tier(_ entry: SessionToolEntry) -> Int {
            guard entry.call.startedMs != nil else { return 2 }
            return entry.call.capped ? 0 : 1
        }
        // Non-nil for every call in tier 0: it has a start and a cap.
        func deadline(_ entry: SessionToolEntry) -> Double? {
            guard let startedMs = entry.call.startedMs,
                let cap = entry.call.timeoutCap(bashTimeout: ToolCall.bashTimeoutSeconds)
            else { return nil }
            return Double(startedMs) + 1000 * cap
        }
        return sessions.flatMap { session in
            session.tools.running.map {
                SessionToolEntry(sessionId: session.sessionId, call: $0, provider: session.provider)
            }
        }
        .sorted { lhs, rhs in
            let (lt, rt) = (tier(lhs), tier(rhs))
            if lt != rt { return lt < rt }
            if lt == 0, let ld = deadline(lhs), let rd = deadline(rhs), ld != rd { return ld < rd }
            return (lhs.call.startedMs ?? .max) < (rhs.call.startedMs ?? .max)
        }
    }

    /// How many of ``toolsRunning`` are inside the timeout warning band right
    /// now — the Tools tab summary's "N near timeout" clause, read through
    /// ``SessionToolEntry/isNearTimeout(now:timeoutSeconds:warnWithinSeconds:)``,
    /// the same predicate the RUNNING NOW row itself colours by. See that
    /// method's own doc-comment for the defect this sharing exists to prevent.
    public func toolsNearTimeoutCount(now: Date, timeoutSeconds: Double, warnWithinSeconds: Double)
        -> Int
    {
        toolsRunning.filter {
            $0.isNearTimeout(
                now: now, timeoutSeconds: timeoutSeconds, warnWithinSeconds: warnWithinSeconds)
        }.count
    }

    /// The ten slowest calls across every session, longest first. Each
    /// session already reports its own ten slowest, so pooling `N` sessions' lists and re-sorting before taking the
    /// top ten is correct without asking the server for more than ten per
    /// session.
    public var toolsSlowest: [SessionToolEntry] {
        let pooled = sessions.flatMap { session in
            session.tools.slowest.map {
                SessionToolEntry(sessionId: session.sessionId, call: $0, provider: session.provider)
            }
        }
        return Array(pooled.sorted { ($0.call.seconds ?? 0) > ($1.call.seconds ?? 0) }.prefix(10))
    }

    /// The account in the worst shape. Reporting only — the menu-bar glyph is
    /// driven by ``capacityGlyphState``, which is a fleet property, not a
    /// worst-member one.
    public var worst: Account? {
        accounts.max(by: { $0.severity < $1.severity })
    }

    public var enabledAccounts: [Account] { accounts.filter { !$0.disabled } }

    /// The accounts in the order the panel lists them: usable first, parked last.
    ///
    /// Ties break on `priority` so rotation order is preserved *within* a group —
    /// the grouping answers "can this serve me", the tiebreak keeps tcr's own
    /// preference visible. `name` is the final tiebreak purely so the list cannot
    /// reshuffle between two polls that carry identical data, which would read as
    /// flicker.
    public var rowsInDisplayOrder: [Account] {
        accounts.sorted {
            ($0.displayOrder, $0.priority, $0.name)
                < ($1.displayOrder, $1.priority, $1.name)
        }
    }

    /// ``rowsInDisplayOrder``, with the identity-bound control account (if any)
    /// pinned to the very front — above the rotation pool, ahead of even an
    /// otherwise-first `ok` row.
    ///
    /// `controlName` is not a field on ``Account``: the control account is read
    /// via `tcr control --show` (`ControlAccountController`), a source
    /// deliberately separate from `tcr status --json` — see that controller's
    /// doc-comment. So this takes the name as a parameter instead of reading it
    /// off the row, and the caller (`FleetView`) is the one place that already
    /// holds both a `Fleet` and a `ControlAccountController`.
    ///
    /// A **stable partition**, not a re-sort: everything that isn't the control
    /// row keeps the exact relative order ``rowsInDisplayOrder`` already gave
    /// it. `controlName == nil` — no control account set, or this build cannot
    /// ask (``ControlAccountController/unavailable``, which always pairs with a
    /// `nil` `current`) — leaves the order byte-identical to
    /// ``rowsInDisplayOrder``, which is the common case.
    public func rowsInDisplayOrder(pinning controlName: String?) -> [Account] {
        let ordered = rowsInDisplayOrder
        guard let controlName else { return ordered }
        let control = ordered.filter { $0.name == controlName }
        guard !control.isEmpty else { return ordered }
        let rest = ordered.filter { $0.name != controlName }
        return control + rest
    }

    // MARK: Capacity summary
    //
    // The panel lists every account, which answers "what is each one doing" but
    // not the question an operator actually opens it for: *can I work right
    // now, and if not, when*. These aggregates are that answer, and they live
    // here rather than in the view so they are unit-testable.

    /// Enabled accounts that are in rotation right now *and* have the
    /// measurement to prove it.
    ///
    /// Two ways to be excluded, and both are real:
    ///
    ///  - Disabled. A disabled account is never capacity, whatever its quota
    ///    says — its `quotaState` keeps reporting `ok` while it sits out of
    ///    rotation.
    ///  - Unmeasured. A never-probed account also reports `ok`, because that is
    ///    Rust's default for both fields, and its quota is `null`. It used to be
    ///    excluded only by being disabled, which made the exclusion an accident
    ///    of the operator's settings rather than a property of the evidence —
    ///    and the panel now has an Enable button. See ``Account/isReady``.
    public var readyCount: Int {
        enabledAccounts.filter(\.isReady).count
    }

    /// Enabled accounts nothing is known about. Reported next to `readyCount`
    /// rather than folded into it: "unknown" and "not ready" are different
    /// answers and lead to different next actions.
    ///
    /// EXCLUDES `needsReloginCount`. A broken account also has no quota
    /// reading, but "unmeasured" tells the operator to wait for a sweep that
    /// will never fix a dead credential — this must stay a property of the
    /// evidence a *live* account is missing, not a catch-all for "no reading".
    public var unmeasuredCount: Int {
        enabledAccounts.filter { !$0.hasQuotaEvidence && $0.health != .needsRelogin }.count
    }

    /// Enabled accounts whose refresh token was rejected — dead credentials,
    /// hard-excluded from selection (`src/manager/select/mod.rs`).
    /// Reported on the same footing as `unmeasuredCount`: both are reasons an
    /// account is not ready, but they lead to different remedies.
    ///
    /// That "not ready" claim is enforced by ``Account/isReady``'s own
    /// `health != .needsRelogin` clause, not merely implied by this count
    /// existing — a credential that dies AFTER being probed keeps its
    /// last-learned `quota` and `quotaState`, so without that clause on
    /// `isReady` an account counted here could ALSO count in `readyCount`,
    /// the exact contradiction ("1 of 1 ready · 1 need re-login") this whole
    /// change exists to rule out.
    public var needsReloginCount: Int {
        enabledAccounts.filter { $0.health == .needsRelogin }.count
    }

    /// The denominator of the headline: accounts that *could* serve.
    public var enabledCount: Int { enabledAccounts.count }

    /// Enabled accounts near their quota threshold — the same test
    /// ``capacityGlyphState`` and ``countsSentence`` both need, hoisted here so
    /// a future third caller (the Tools/Sessions tab's own "N in warning"
    /// clause) cannot spell it a third way.
    public var accountsNearLimitCount: Int {
        enabledAccounts.filter {
            $0.hasQuotaEvidence && $0.quotaState == .near && $0.health != .needsRelogin
        }.count
    }

    /// The soonest reset among the enabled accounts that are not ready — i.e.
    /// when the fleet next gets capacity back. `nil` when nothing is held.
    public var soonestRecovery: HeldWindow? {
        enabledAccounts
            .filter { !$0.isReady }
            .compactMap(\.soonestHold)
            .min(by: { $0.minutesUntilReset < $1.minutesUntilReset })
    }

    /// `"4 of 12 ready"`, or `"No capacity · next in 2h 48m"` when nothing is
    /// ready. Duration formatting is `HeldWindow`'s, never a second formatter.
    ///
    /// Unmeasured accounts get their own clause instead of being absorbed into
    /// either number. `"No capacity"` in front of an account nobody has ever
    /// probed is a claim the fleet cannot support, so that case says
    /// `"No confirmed capacity"` and names the count.
    public var capacitySummary: String {
        if enabledAccounts.isEmpty { return "No enabled accounts" }
        let unmeasured = unmeasuredCount > 0 ? " · \(unmeasuredCount) unmeasured" : ""
        let needsRelogin = needsReloginCount > 0 ? " · \(needsReloginCount) need re-login" : ""
        if readyCount > 0 { return "\(readyCount) of \(enabledCount) ready\(unmeasured)\(needsRelogin)" }
        if unmeasuredCount > 0 {
            guard let next = soonestRecovery else {
                return "No confirmed capacity\(unmeasured)\(needsRelogin)"
            }
            return "No confirmed capacity\(unmeasured)\(needsRelogin) · next in "
                + HeldWindow.duration(minutes: next.minutesUntilReset)
        }
        guard let next = soonestRecovery else { return "No capacity\(needsRelogin)" }
        return "No capacity\(needsRelogin) · next in \(HeldWindow.duration(minutes: next.minutesUntilReset))"
    }

    /// Which tint the capacity line wears. Near-binary: there is capacity, there
    /// is not, or — the case an unmeasured account creates — nobody knows.
    public var capacityState: QuotaState {
        if enabledAccounts.isEmpty { return .unknown("empty") }
        if readyCount > 0 { return .ok }
        return unmeasuredCount > 0 ? .unknown("unmeasured") : .spent
    }

    /// What the menu-bar glyph shows.
    ///
    /// This is *capacity*, not the worst member. A rotating pool is supposed to
    /// have spent accounts in it — that is the mechanism working, not a fault —
    /// so a worst-account-wins glyph sits at its most alarming setting
    /// permanently and stops meaning anything. Three states:
    ///
    ///  - any account ready → `ok`: work can proceed right now. "Ready" is
    ///    ``Account/isReady``, so a never-probed account can never turn the
    ///    glyph green — its `ok` is a default, and a green menu bar is a promise.
    ///  - none ready, at least one merely `near` → `near`: no capacity this
    ///    instant, but something is close rather than fully spent.
    ///  - none ready, none near, something unmeasured → `unknown`: claiming the
    ///    pool is *out* in front of an account nobody has probed would be a
    ///    certainty the fleet has not earned. `near` outranks it, matching
    ///    ``QuotaState/severity``, where a known-close account is worse news
    ///    than an unknown one.
    ///  - none ready, none near, everything measured → `spent`: the pool is out.
    ///
    /// A fleet with no *enabled* accounts is `unknown` rather than `spent`: an
    /// all-disabled fleet is an operator decision, and matches
    /// ``capacityState``'s treatment of the same case.
    public var capacityGlyphState: QuotaState {
        if enabledAccounts.isEmpty { return .unknown("empty") }
        if readyCount > 0 { return .ok }
        // `health != .needsRelogin` is load-bearing here too, not just on
        // `isReady`: a credential that dies AFTER being probed keeps its
        // LAST-LEARNED `quotaState`, which can be `.near` — Rust never resets
        // it, `probe_account` (`src/manager/freshness/probing.rs`) early-returns
        // on an `Error` row and `refresh.rs:93-101` only ever sets `status`.
        // Without the health check, a broken account that used to be close to
        // its threshold would amber the glyph for capacity that has since
        // gone to zero, not "close".
        if enabledAccounts.contains(where: {
            $0.hasQuotaEvidence && $0.quotaState == .near && $0.health != .needsRelogin
        }) {
            return .near
        }
        if unmeasuredCount > 0 { return .unknown("unmeasured") }
        return .spent
    }

    /// One sentence for the menu-bar tooltip: `"9 of 13 accounts ready · 3 near
    /// their limit · 1 unmeasured · 2 parked"`. Every clause names both a unit
    /// and its subject — never a bare number — and a clause with a zero count
    /// is dropped rather than printed as `"0 parked"`, which would read as
    /// news about a fleet with nothing to report (`docs/design/panel-tabs-
    /// review.md` finding 7, which flagged exactly this on the sibling tabs
    /// mockup: a summary that states a population without breaking down who
    /// is in each part of it).
    ///
    /// `nil` when there are no enabled accounts — the same condition that hides
    /// the menu-bar `ready/enabled` label — so the caller falls back to
    /// ``PollState/summary`` instead of a sentence with nothing to build on.
    ///
    /// "Near their limit" and "unmeasured" reuse this file's own existing
    /// severity predicates rather than inventing new ones: the near count is
    /// exactly ``capacityGlyphState``'s own `.near` test (`hasQuotaEvidence &&
    /// quotaState == .near && health != .needsRelogin` — the `health` clause
    /// matters here too, for the identical reason its doc-comment gives: a
    /// credential that died after being probed keeps its last-learned `.near`
    /// state), and the unmeasured count is ``unmeasuredCount`` unchanged.
    /// "Parked" is every account — enabled or not — that the panel itself
    /// already draws a `"parked"` pill for: disabled outright, or held out of
    /// general rotation by a parked group (``Account/isParkedByGroup``). A
    /// `sessions`/tools-running clause is deliberately absent: nothing on the
    /// wire carries that count yet, and a sentence must not print a number
    /// nobody measured.
    public var countsSentence: String? {
        guard !enabledAccounts.isEmpty else { return nil }
        let readyNoun = enabledCount == 1 ? "account" : "accounts"
        var clauses = ["\(readyCount) of \(enabledCount) \(readyNoun) ready"]

        if accountsNearLimitCount > 0 {
            clauses.append("\(accountsNearLimitCount) near their limit")
        }

        if unmeasuredCount > 0 {
            clauses.append("\(unmeasuredCount) unmeasured")
        }

        let parkedCount = accounts.filter { $0.disabled || $0.isParkedByGroup }.count
        if parkedCount > 0 {
            clauses.append("\(parkedCount) parked")
        }

        return clauses.joined(separator: " · ")
    }

    /// Per-bucket counts in fixed severity order, with empty buckets omitted so
    /// a healthy fleet reads just `"12 ok"`.
    ///
    /// The loop runs over EVERY account and lets ``FleetTally/Kind/init(account:)``
    /// place it, rather than over `enabledAccounts` with `counts[.disabled]`
    /// assigned afterwards. That assignment was the group-parked defect's second
    /// half: it OVERWROTE whatever the loop had put in `.disabled`, so an
    /// enabled account the server holds out of rotation could not be counted as
    /// parked however the classifier bucketed it.
    ///
    /// `.needsRelogin` and `.unmeasured` are excluded from the order: both are
    /// already named by ``capacitySummary`` (`"1 need re-login"`,
    /// `"1 unmeasured"`), and this tally used to name them a second time —
    /// the header line read `"1 of 2 ready · 1 need re-login · 1 ok · 1 need
    /// re-login"`. Every other bucket appears in `capacitySummary` only as a
    /// number folded into `readyCount`, never spelled out on its own, so it
    /// keeps its place here.
    public var breakdown: [FleetTally] {
        var counts: [FleetTally.Kind: Int] = [:]
        for account in accounts {
            counts[FleetTally.Kind(account: account), default: 0] += 1
        }
        let order: [FleetTally.Kind] = [
            .ok, .near, .spent, .unknown, .unreachable, .disabled,
        ]
        return order.compactMap { kind in
            guard let count = counts[kind], count > 0 else { return nil }
            return FleetTally(kind: kind, count: count)
        }
    }

    /// Every bucket, in the same severity order and with NOTHING omitted — the
    /// list the v4 summary line draws.
    ///
    /// ``breakdown`` drops `.unmeasured` and `.needsRelogin` because the pre-v4
    /// header prints ``capacitySummary`` immediately before it and that sentence
    /// already names them; printing them twice was a real defect. The v4 panel
    /// has no such second clause — its summary line IS the breakdown — so the
    /// same omission silently deletes an account from the count: a fleet of
    /// thirteen read "9 ready · 3 near limit" and the reader was left to notice
    /// the missing one. Two surfaces, two lists, one place each.
    ///
    /// `.rejected` is in this order and not in ``breakdown``'s for the same
    /// reason `.needsRelogin` is: the pre-v4 header names it in
    /// ``capacitySummary`` one line above, the v4 summary line has no such
    /// second clause.
    ///
    /// `.unreachable` is in both lists, because no sentence names it anywhere
    /// else. Only a Codex row is ever unreachable, so neither list moves for a
    /// fleet without one.
    public var sentenceBreakdown: [FleetTally] {
        var counts: [FleetTally.Kind: Int] = [:]
        for account in accounts {
            counts[FleetTally.Kind(account: account), default: 0] += 1
        }
        let order: [FleetTally.Kind] = [
            .ok, .near, .spent, .unknown, .unmeasured, .needsRelogin, .rejected, .unreachable,
            .disabled,
        ]
        return order.compactMap { kind in
            guard let count = counts[kind], count > 0 else { return nil }
            return FleetTally(kind: kind, count: count)
        }
    }

    /// `"4 ok · 1 near · 7 spent · 1 disabled"` — the same content as
    /// ``breakdown``, flattened for tests and for accessibility.
    public var breakdownLabel: String {
        breakdown.map(\.label).joined(separator: " · ")
    }

    // MARK: Usage summary
    //
    // What the fleet SPENT, summed from the rows that carry a measurement.
    // Every aggregate below skips a row whose `usage` is nil rather than
    // counting it as zero, and reports nil rather than 0 when no row could be
    // measured at all — the same rule `cacheHitRatio` and the offline counters
    // follow, and the reason the header draws no line against an older server
    // instead of a row of zeros.

    /// The rows the proxy actually measured. Sums below are over these only.
    public var measuredUsage: [UsageRow] { accounts.compactMap(\.usage) }

    /// True when at least one row carries a `usage` object. False against an
    /// older `tcr`, and against a fully offline read — the case where the panel
    /// must say nothing about spend rather than say zero.
    public var hasUsage: Bool { !measuredUsage.isEmpty }

    /// Today's cost across the fleet, in dollars. `nil` when no measured row
    /// could be priced at all — see ``UsageTotals/costUsd``. A fleet where some
    /// rows are priced and some are not reports the partial sum, and
    /// ``todayUnpricedRequests`` is how a reader knows it is partial.
    ///
    /// Summed through ``UsageTotals/measuredCost``, so a row that served
    /// nothing today adds a measured `0` rather than an absence. An idle fleet
    /// reports `$0.00`, which is what it spent; `n/a` here means the traffic
    /// could not be priced.
    public var todayCost: Double? {
        measuredUsage.reduce(nil) { UsageTotals.addCost($0, $1.today.measuredCost) }
    }

    /// The trailing hour's cost across the fleet — the burn rate, per hour by
    /// definition. Same nil rule as ``todayCost``, and the same measured-zero
    /// rule: an hour that served nothing is `$0.00/hr`.
    public var lastHourCost: Double? {
        measuredUsage.reduce(nil) { UsageTotals.addCost($0, $1.lastHour.measuredCost) }
    }

    /// Today's requests that are MISSING from ``todayCost`` because their model
    /// has no published rate in this build. `nil` — not `0` — when no row was
    /// measured, so "nothing unpriced" and "nothing measured" stay different
    /// answers.
    public var todayUnpricedRequests: Int? {
        guard hasUsage else { return nil }
        return measuredUsage.reduce(0) { $0 + $1.today.unpricedRequests }
    }

    /// The trailing hour's requests missing from ``lastHourCost``, the hour's
    /// own counterpart to ``todayUnpricedRequests``. Same `nil`-when-nothing-
    /// was-measured rule.
    ///
    /// It exists because `lastHour` is NOT a subset of `today`: the hour is the
    /// trailing 60 minutes and the day is the server's local calendar day, so
    /// across midnight the two share no traffic at all. Reading today's count
    /// to explain the hour's missing rate was the defect — at 00:30 every row's
    /// `today` is empty while the hour still holds the previous evening's
    /// traffic.
    public var lastHourUnpricedRequests: Int? {
        guard hasUsage else { return nil }
        return measuredUsage.reduce(0) { $0 + $1.lastHour.unpricedRequests }
    }

    /// The burn-rate segment of the header line: `"$3.10/hr"`, or
    /// `"12 unpriced this hour"` when the hour served requests and not one of
    /// them could be priced.
    ///
    /// The rate is dropped rather than printed as `"n/a/hr"`, which runs two
    /// tokens together and parses as a path — but dropping it ALONE left the
    /// header silent about why the burn rate had vanished, and the fleet-wide
    /// `N unpriced` clause could not cover it: that clause counts `today`, a
    /// bucket the hour is not part of across the server's local midnight.
    /// Whatever this segment says, it says it about the HOUR.
    ///
    /// `nil` when no row was measured at all — the whole line is absent then.
    /// Also `nil` for a shape this build has no words for: an hour with no
    /// price and no unpriced requests, which `Totals::to_wire` in `src/records/usage/mod.rs` cannot produce
    /// (a null cost means `unpriced_requests >= requests > 0`).
    public var burnRateSegment: String? {
        guard hasUsage else { return nil }
        if let hourly = lastHourCost { return "\(QuotaFormat.usd(hourly))/hr" }
        guard let unpriced = lastHourUnpricedRequests, unpriced > 0 else { return nil }
        return "\(unpriced) unpriced this hour"
    }

    /// Today's traffic per model, merged across accounts. Keys are raw model
    /// ids; ``QuotaFormat/modelLabel(_:)`` shortens them for display.
    public var todayByModel: [String: UsageTotals] {
        var merged: [String: UsageTotals] = [:]
        for row in measuredUsage {
            for (model, totals) in row.todayByModel {
                merged[model] = merged[model].map { $0.adding(totals) } ?? totals
            }
        }
        return merged
    }

    /// Today's cache hit rate across the fleet — reads over base input plus
    /// cache writes plus reads. `nil` when that denominator is zero, exactly as
    /// ``Account/cacheHitRatio`` is `null` on the wire when there was no input:
    /// no traffic means no ratio was measured, not a ratio of zero.
    public var todayCacheHitRatio: Double? {
        let today = measuredUsage.map(\.today)
        guard !today.isEmpty else { return nil }
        let reads = today.reduce(0) { $0 + $1.cacheReadTokens }
        // `cacheCreation1hTokens` is a SUBSET of `cacheCreationTokens`, not a
        // dimension beside it — see ``UsageTotals/cacheCreationTokens``.
        let denominator = today.reduce(0) {
            $0 + $1.inputTokens + $1.cacheCreationTokens + $1.cacheReadTokens
        }
        guard denominator > 0 else { return nil }
        return Double(reads) / Double(denominator)
    }

    // MARK: Usage, per provider
    //
    // A fleet holding both providers cannot draw one fleet-wide figure beside
    // Claude's spend: the cache ratio would fold Codex's cache into Claude's
    // prompt cache, and "N unpriced today" would count Codex requests, which no
    // price list covers, as a gap in Claude's dollars. Each figure below is the
    // whole-fleet one over one provider's rows, by the same code and with the
    // same nil-when-unmeasured rule.

    /// This fleet's rows of one provider, as a fleet of their own.
    private func rows(of provider: Provider) -> Fleet {
        Fleet(accounts: accounts.filter { $0.provider == provider })
    }

    /// ``measuredUsage`` over one provider's rows.
    public func measuredUsage(of provider: Provider) -> [UsageRow] {
        rows(of: provider).measuredUsage
    }

    /// ``hasUsage`` over one provider's rows.
    public func hasUsage(of provider: Provider) -> Bool { rows(of: provider).hasUsage }

    /// ``todayCost`` over one provider's rows.
    public func todayCost(of provider: Provider) -> Double? { rows(of: provider).todayCost }

    /// ``todayCacheHitRatio`` over one provider's rows.
    public func todayCacheHitRatio(of provider: Provider) -> Double? {
        rows(of: provider).todayCacheHitRatio
    }

    /// ``todayUnpricedRequests`` over one provider's rows.
    public func todayUnpricedRequests(of provider: Provider) -> Int? {
        rows(of: provider).todayUnpricedRequests
    }

    /// Today's output tokens over one provider's rows, the figure a Codex day is
    /// told in when it cannot be priced. `nil` when no row of that provider was
    /// measured, never `0`.
    public func todayOutputTokens(of provider: Provider) -> Int? {
        let usage = measuredUsage(of: provider)
        guard !usage.isEmpty else { return nil }
        return usage.reduce(0) { $0 + $1.today.outputTokens }
    }

    /// Whether one provider's day is priced through and through: it served
    /// requests, none of them unpriced, and the sum has a price. Only then is it
    /// told in dollars. A partly priced Codex day is told in tokens, never as a
    /// partial dollar figure, and never as `$0.00`.
    public func todayIsFullyPriced(of provider: Provider) -> Bool {
        let today = measuredUsage(of: provider).map(\.today)
        let requests = today.reduce(0) { $0 + $1.requests }
        let unpriced = today.reduce(0) { $0 + $1.unpricedRequests }
        return requests > 0 && unpriced == 0 && todayCost(of: provider) != nil
    }

    /// Today's traffic per model with the ids CANONICALIZED — the same map
    /// ``todayByModel`` returns, keyed on what a reader will see.
    ///
    /// ``QuotaFormat/modelLabel(_:)`` drops the `claude-` prefix and an
    /// eight-digit release tail, so `claude-opus-5` and
    /// `claude-opus-5-20250929` are ONE model wearing two ids — which is the
    /// ordinary state during a rollout, some sessions pinning the dated id and
    /// others the alias. Grouping on the raw id and shortening afterwards drew
    /// the same name twice and split its true share in half — and back when the
    /// header collapsed its tail to `"+N"`, that count included a model which
    /// does not exist.
    public var todayByModelLabel: [String: UsageTotals] {
        var merged: [String: UsageTotals] = [:]
        for (id, totals) in todayByModel {
            let label = QuotaFormat.modelLabel(id)
            merged[label] = merged[label].map { $0.adding(totals) } ?? totals
        }
        return merged
    }

    /// One model's slice of the header line, as three separable facts: which
    /// model, what share of the day it took, and whether that share is a floor.
    ///
    /// A tuple carried the first two until a label could be partly priceable
    /// (see ``todayModelShare``), at which point `share == nil` had to mean two
    /// different things. A named type keeps the three apart, and ``label`` is
    /// the one place that decides how they read.
    public struct ModelShare: Equatable, Sendable {
        /// Canonical, already through ``QuotaFormat/modelLabel(_:)``.
        public let model: String
        /// `nil` when nothing under this label could be priced — never `0`.
        public let share: Double?
        /// Some of this label's requests could not be priced, so ``share`` is a
        /// share of a PARTIAL cost.
        public let partial: Bool

        public init(model: String, share: Double?, partial: Bool) {
            self.model = model
            self.share = share
            self.partial = partial
        }

        /// `"opus-5 62%"`, `"opus-5 62%+"` when the cost behind it is a floor,
        /// `"haiku-4-5 <1%"` for a slice too small to round to a percent,
        /// `"sonnet-4-5 ?"` when nothing under it could be priced at all.
        public var label: String {
            guard let share else { return "\(model) \(QuotaFormat.unknownShare)" }
            return "\(model) \(QuotaFormat.share(share))\(partial ? "+" : "")"
        }
    }

    /// Each model's share of today, biggest first.
    ///
    /// Share is by COST among the models that have one, because cost is what
    /// the line beside it reports and a share computed in a different unit than
    /// the total it sits next to invites exactly the arithmetic a reader
    /// shouldn't have to do. When NOTHING today could be priced, share falls
    /// back to output tokens: the mix is still a fact worth showing, and saying
    /// so in tokens is honest where inventing a cost would not be.
    ///
    /// An unpriced model is LISTED, after the priced ones and ranked among
    /// themselves by output tokens, with a `nil` share the header renders as
    /// `"?"`. It used to be filtered out entirely, so a fleet running most of
    /// its traffic on a model this build has no rate for read as
    /// `opus-5 100%` — and, because the dropped model never reached
    /// `share.count`, the `"+N"` clause the header then used to say "there are
    /// more models" did not fire either. A model with traffic is never absent
    /// from this line; what is unknown about it is its cost, and `"?"` says
    /// exactly that. ``todayUnpricedRequests`` still says how much of the total
    /// is missing.
    ///
    /// A label can also be PARTLY priceable, which is the case a two-state
    /// answer hid. ``todayByModelLabel`` canonicalizes ids before grouping, so
    /// `claude-opus-5` and `claude-opus-5-20250929` merge — and if this build
    /// has a rate for one id and not the other, ``UsageTotals/adding(_:)``
    /// folds `(priced, nil)` into the priced value, giving the merged bucket a
    /// non-nil cost that lands it in the priced head with its unpriceable
    /// traffic invisible. `opus-5 100%` for a model whose traffic was only
    /// partly priceable is the same overclaim the `"?"` exists to remove, just
    /// relocated inside one label. ``ModelShare/partial`` carries it out, and
    /// the label prints `opus-5 62%+` — the same `"+"` the card's own cost
    /// wears for the same reason (``Account/windowUsageLabel``): a floor, not
    /// a total.
    public var todayModelShare: [ModelShare] {
        let byLabel = todayByModelLabel.filter { $0.value.requests > 0 }
        guard !byLabel.isEmpty else { return [] }
        // Biggest first; an exact tie breaks on the name so two polls carrying
        // identical data cannot reshuffle the line.
        func rank(_ entries: [(weight: Double, share: ModelShare)]) -> [ModelShare] {
            entries
                .sorted {
                    $0.weight == $1.weight
                        ? $0.share.model < $1.share.model : $0.weight > $1.weight
                }
                .map(\.share)
        }
        let priced = byLabel.filter { $0.value.costUsd != nil }
        let pricedTotal = priced.values.reduce(0.0) { $0 + ($1.costUsd ?? 0) }
        guard pricedTotal > 0 else {
            let total = byLabel.values.reduce(0) { $0 + $1.outputTokens }
            guard total > 0 else { return [] }
            // Share by output TOKENS here, and every token was counted — so no
            // label is a floor and none wears `"+"`, even though some of this
            // traffic has no price. What is partial in this branch is the unit,
            // which the doc-comment above owns, not any one label's figure.
            return rank(
                byLabel.map {
                    let share = Double($0.value.outputTokens) / Double(total)
                    return (
                        weight: share,
                        share: ModelShare(model: $0.key, share: share, partial: false)
                    )
                })
        }
        let head = rank(
            priced.map {
                let share = ($0.value.costUsd ?? 0) / pricedTotal
                return (
                    weight: share,
                    share: ModelShare(
                        model: $0.key, share: share,
                        partial: $0.value.unpricedRequests > 0)
                )
            })
        let tail = rank(
            byLabel.filter { $0.value.costUsd == nil }
                .map {
                    (
                        weight: Double($0.value.outputTokens),
                        // `"?"` already says the whole cost is unknown; a `"+"`
                        // beside it would qualify a figure that is not there.
                        share: ModelShare(model: $0.key, share: nil, partial: false)
                    )
                })
        return head + tail
    }

    /// `"$12.4 today · $3.10/hr · opus-5 62% · sonnet-5 38% · cache 96%"`, or
    /// `nil` when no row carries a measurement.
    ///
    /// `nil` is the whole point of the property: against an older `tcr`, or an
    /// offline read, there is nothing to say about spend and the header draws
    /// no line at all. A line of zeros would answer a question this build
    /// cannot answer.
    ///
    /// EVERY model is named, biggest share first. Two were named and the rest
    /// collapsed to `"+N"`, on the reasoning that a 380pt panel has no room for
    /// the third.
    ///
    /// What that bought was not the panel's height — the line already wraps,
    /// and `PanelHeight.headerOverflow` charges the wrap to the account list
    /// (floor 120pt) rather than to the bottom of the panel, so the panel is
    /// 520pt tall either way. It bought a few rows of account list. What it
    /// cost was the answer: `+2` names no model, sizes none, and cannot be
    /// clicked to expand, so a reader who wants the mix has to leave the panel
    /// to get it. A fleet running four models is the ordinary case here, and
    /// two of the four were being withheld to save two rows.
    ///
    /// An unpriced model is named with `"?"` where its percentage would go —
    /// see ``todayModelShare`` — and a slice too small to round to one percent
    /// prints `"<1%"` rather than `"0%"`, which is a claim of no traffic; see
    /// ``QuotaFormat/share(_:)``, which owns that.
    /// `" · N unpriced today"` is appended whenever requests are missing from
    /// the cost, so a partial total says it is partial rather than passing
    /// itself off as the whole. It names its span because the line can now
    /// carry the HOUR's unpriced count too (``burnRateSegment``), and two bare
    /// `N unpriced` clauses over different buckets would be unreadable.
    ///
    /// The rate is never printed as `"n/a/hr"`, which runs two tokens together
    /// and parses as a path, where every other `n/a` in this family stands
    /// alone as a word. An hour that could not be priced says so about the HOUR
    /// — see ``burnRateSegment``, which owns that choice — because the
    /// `N unpriced` clause below counts `today`, and the trailing hour is not
    /// part of the day across the server's local midnight. An hour that served
    /// nothing is `$0.00/hr`: a measurement, not an absence.
    public var usageSummaryLine: String? {
        guard hasUsage else { return nil }
        var parts = ["\(QuotaFormat.usd(todayCost)) today"]
        if let rate = burnRateSegment {
            parts.append(rate)
        }
        for entry in todayModelShare {
            parts.append(entry.label)
        }
        parts.append("cache \(QuotaFormat.percent(todayCacheHitRatio))")
        if let unpriced = todayUnpricedRequests, unpriced > 0 {
            parts.append("\(unpriced) unpriced today")
        }
        return parts.joined(separator: " · ")
    }

}

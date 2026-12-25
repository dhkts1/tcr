//! What the prompt cache cost, worked out from plain rows of token counts.
//!
//! This module takes [`Row`]s and gives a [`Report`]. It reads no file, knows no price table
//! and names nothing else in this crate, so any source of per-request token counts can feed it.
//!
//! # Following one conversation
//!
//! A client session holds several conversations at once: the main one and each subagent it
//! started. They take turns on the wire, so two neighbouring requests of one session usually
//! belong to different conversations, and reading the session as one sequence would show a
//! rebuild at every change of speaker. Two facts tell them apart:
//!
//! - **The conversation number**, when the row carries one ([`Row::conversation`]).
//! - **The exact cached length.** A request leaves `read + written` tokens in the cache, and the
//!   next request of the same conversation reads exactly that many. A row whose `read` equals
//!   what an earlier row of its session, model and account left behind continues that row. A
//!   single candidate within 1% is taken too: the client's last breakpoint moved.
//!
//! A row without a conversation number that continues nothing either opened a new conversation
//! or rebuilt an old one. The counts cannot say which, so its cause is [`Cause::NotKnown`].

use std::collections::HashMap;

use serde::Serialize;

/// The fewest tokens written again that count as a rebuild. A conversation that reads a little
/// less than it cached is ordinary: the client's last breakpoint moved.
pub const MIN_REBUILD_TOKENS: u64 = 10_000;

/// The size a fresh conversation is assumed to start at, for the payback figures.
pub const FRESH_START_TOKENS: u64 = 30_000;

/// The upper edges of the first two prompt-size bands, inclusive.
const BAND_EDGES: [u64; 2] = [100_000, 200_000];

const FIVE_MINUTES_MS: i64 = 5 * 60 * 1000;
const ONE_HOUR_MS: i64 = 60 * 60 * 1000;

/// The longest a request with this much output is taken to have run. A cache lives from the
/// start of the request that last used it and a row only says when a request finished, so
/// this bounds how far the two gaps can differ. 99.1% of 113,000 measured answers fit it.
const fn longest_run_ms(output: u64) -> i64 {
    30_000 + output as i64 * 50
}

/// One model's price, in USD per million tokens.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Rates {
    pub input: f64,
    pub output: f64,
    pub write_5m: f64,
    pub write_1h: f64,
    pub read: f64,
}

/// One served request.
#[derive(Debug, Clone, Copy)]
pub struct Row<'a> {
    /// When it finished, Unix milliseconds.
    pub at_ms: i64,
    pub session: Option<u64>,
    /// Which conversation of the session it belongs to, 0 being the main one. `None` when the
    /// source does not say.
    pub conversation: Option<u32>,
    /// Any number that differs between two accounts.
    pub account: usize,
    pub model: &'a str,
    /// Tokens neither read from the cache nor written to it.
    pub input: u64,
    pub write_5m: u64,
    pub write_1h: u64,
    pub read: u64,
    pub output: u64,
    /// `None` when no price covers the model.
    pub rates: Option<Rates>,
    /// Whether the source reports cache writes. A rebuild cannot be seen where it does not.
    pub shows_writes: bool,
    /// Whether the row is inside the reported period. A row before it only says what its
    /// conversation had already cached.
    pub counted: bool,
}

impl Row<'_> {
    const fn written(&self) -> u64 {
        self.write_5m + self.write_1h
    }

    /// The tokens this request left in the cache.
    const fn cached(&self) -> u64 {
        self.read + self.written()
    }

    const fn prompt(&self) -> u64 {
        self.cached() + self.input
    }

    fn cost(&self) -> Option<Parts> {
        let rates = self.rates?;
        Some(Parts {
            input: nanos(self.input, rates.input),
            // Each length is rounded on its own, as a price table bills it.
            writes: nanos(
                self.write_5m,
                if crate::broken_for("totals_equal_wraps") {
                    rates.write_1h
                } else {
                    rates.write_5m
                },
            ) + nanos(self.write_1h, rates.write_1h),
            reads: nanos(self.read, rates.read),
            output: nanos(self.output, rates.output),
        })
    }

    /// What writing `tokens` of this request's prompt cost beyond reading them, in
    /// nanodollars.
    fn rebuild_price(&self, tokens: u64) -> Option<u64> {
        let rates = self.rates?;
        let written = self.written();
        if written == 0 {
            return Some(0);
        }
        let write = (self.write_5m as f64 * rates.write_5m + self.write_1h as f64 * rates.write_1h)
            / written as f64;
        Some(nanos(
            tokens,
            if crate::broken_for("a_rebuild_is_priced_at_the_write_rate_less_the_read_rate") {
                write
            } else {
                (write - rates.read).max(0.0)
            },
        ))
    }
}

/// `tokens` at `usd_per_mtok`, in nanodollars.
fn nanos(tokens: u64, usd_per_mtok: f64) -> u64 {
    (tokens as f64 * usd_per_mtok * 1_000.0).round() as u64
}

fn usd(nanos: u64) -> f64 {
    nanos as f64 / 1e9
}

/// A cost split by what was billed, in nanodollars.
#[derive(Debug, Clone, Copy, Default)]
struct Parts {
    input: u64,
    writes: u64,
    reads: u64,
    output: u64,
}

impl Parts {
    const fn total(&self) -> u64 {
        self.input + self.writes + self.reads + self.output
    }

    const fn add(&mut self, other: &Self) {
        self.input += other.input;
        self.writes += other.writes;
        self.reads += other.reads;
        self.output += other.output;
    }
}

/// Where the money went, in USD.
#[derive(Debug, Clone, Copy, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Spend {
    pub total_usd: f64,
    pub cache_writes_usd: f64,
    pub cache_reads_usd: f64,
    pub output_usd: f64,
    pub fresh_input_usd: f64,
}

impl From<Parts> for Spend {
    fn from(parts: Parts) -> Self {
        Self {
            total_usd: usd(parts.total()),
            cache_writes_usd: usd(parts.writes),
            cache_reads_usd: usd(parts.reads),
            output_usd: usd(parts.output),
            fresh_input_usd: usd(parts.input),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SizeBand {
    To100k,
    To200k,
    Over200k,
}

impl SizeBand {
    const ALL: [Self; 3] = [Self::To100k, Self::To200k, Self::Over200k];

    const fn of(prompt: u64) -> Self {
        if prompt <= BAND_EDGES[0] {
            Self::To100k
        } else if prompt <= BAND_EDGES[1] {
            Self::To200k
        } else {
            Self::Over200k
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BandRow {
    pub prompt_size: SizeBand,
    pub requests: u64,
    pub cost_usd: f64,
}

/// Why a request wrote so much of its prompt to the cache.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Cause {
    /// The gap since the conversation's last request is longer than the cache lives. It comes
    /// before the other causes: that cache was gone whatever else changed.
    Idle,
    AccountChanged,
    ModelChanged,
    /// Reached by elimination: same account and model, in time, and still not read. A cache
    /// evicted early looks the same.
    PromptChanged,
    /// The prompt shrank to less than half and the longer one was never used again.
    Compacted,
    /// The first request seen of a conversation, or of a side request within one.
    Start,
    NotKnown,
}

impl Cause {
    pub const ALL: [Self; 7] = [
        Self::Idle,
        Self::AccountChanged,
        Self::ModelChanged,
        Self::PromptChanged,
        Self::Compacted,
        Self::Start,
        Self::NotKnown,
    ];

    pub const fn words(self) -> &'static str {
        match self {
            Self::Idle => "idle longer than the cache lives",
            Self::AccountChanged => "moved to another account",
            Self::ModelChanged => "the model changed",
            Self::PromptChanged => "probably an earlier part of the prompt changed",
            Self::Compacted => "compacted (normal)",
            Self::Start => "start of a conversation (normal)",
            Self::NotKnown => "not known (a new conversation or a rebuild)",
        }
    }

    /// Whether only a row that names its conversation can be given this cause.
    const fn needs_conversation(self) -> bool {
        !matches!(self, Self::Start | Self::NotKnown)
    }
}

/// Every large write with one cause. The figures are `None` when no row could have shown the
/// cause, which is not the same as none having it.
#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CauseRow {
    pub cause: Cause,
    pub count: Option<u64>,
    pub tokens: Option<u64>,
    /// What writing those tokens cost beyond reading them. For [`Cause::Start`] and
    /// [`Cause::NotKnown`] an upper bound of what was lost: those tokens may never have been
    /// cached before.
    pub cost_usd: Option<f64>,
    #[serde(skip_serializing_if = "is_zero")]
    pub unpriced: u64,
}

const fn is_zero(n: &u64) -> bool {
    *n == 0
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LargeWrite {
    pub at_ms: i64,
    pub session: Option<u64>,
    pub conversation: Option<u32>,
    pub model: String,
    pub cause: Cause,
    pub tokens: u64,
    pub cost_usd: Option<f64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Conversation {
    pub session: u64,
    /// 0 is the session's main conversation. Absent when the rows do not say, and then this
    /// is a run of requests that appear to continue one another, perhaps not all of them.
    pub conversation: Option<u32>,
    pub model: String,
    pub requests: u64,
    pub cost_usd: f64,
    #[serde(skip_serializing_if = "is_zero")]
    pub unpriced_requests: u64,
    /// Prompt tokens at its first request in the period, at its largest, and now.
    pub first_tokens: u64,
    pub largest_tokens: u64,
    pub now_tokens: u64,
    pub last_at_ms: i64,
    /// Reading the whole prompt from the cache once more, before any new text or output.
    pub next_request_usd: Option<f64>,
    /// The same request once the cache has expired. `None` too when no row said how long that
    /// cache lives.
    pub next_request_cold_usd: Option<f64>,
    /// In how many requests a fresh start has paid for itself ([`payback_requests`]).
    /// Always `None` for a subagent, which nobody can start afresh.
    pub fresh_start_pays_after: Option<u64>,
}

/// Everything the rows say.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Report {
    pub requests: u64,
    pub unpriced_requests: u64,
    pub spend: Spend,
    pub by_prompt_size: Vec<BandRow>,
    pub causes: Vec<CauseRow>,
    /// Requests from a source that reports cache writes.
    pub requests_showing_writes: u64,
    /// Those of them whose row names its conversation.
    pub requests_naming_conversation: u64,
    /// Highest cost first.
    pub conversations: Vec<Conversation>,
    /// Highest price first.
    pub large_writes: Vec<LargeWrite>,
}

/// After how many requests a fresh conversation of [`FRESH_START_TOKENS`] has cost less than
/// going on at `size` tokens. Going on reads `size` tokens a request. Starting fresh writes the
/// small prompt once, then reads it. New text and output cost the same either way and are left
/// out, as is the output spent on a handoff note. `None` when a fresh start never pays.
pub fn payback_requests(size: u64, rates: &Rates, one_hour: bool) -> Option<u64> {
    let write = if one_hour {
        rates.write_1h
    } else {
        rates.write_5m
    };
    let saved = size.checked_sub(FRESH_START_TOKENS)? as f64 * rates.read;
    if saved <= 0.0 {
        return None;
    }
    let extra = FRESH_START_TOKENS as f64 * (write - rates.read).max(0.0);
    Some(
        (extra / saved).floor() as u64
            + if crate::broken_for("a_fresh_start_pays_back_at_the_first_cheaper_request") {
                2
            } else {
                1
            },
    )
}

/// The part of a session whose cached lengths can be compared: one model on one account, in one
/// conversation when the row names it.
type CacheKey<'a> = (u64, Option<u32>, usize, &'a str);

/// Which cache lifetimes a chain's rows wrote.
#[derive(Clone, Copy, Default)]
struct Lives {
    short: bool,
    long: bool,
}

impl Lives {
    fn and(self, row: &Row<'_>) -> Self {
        Self {
            short: self.short || row.write_5m > 0,
            long: (self.long || row.write_1h > 0)
                && !(crate::broken_for(
                    "a_conversation_with_both_lifetimes_is_idle_only_after_the_longer",
                ) && row.write_5m > 0),
        }
    }

    /// The shortest and the longest the cache may live after a use. They differ when both
    /// lifetimes were written, or none was seen.
    fn bounds(self) -> (i64, i64) {
        match (self.short, self.long) {
            (true, false) => {
                if crate::broken_for("a_five_minute_cache_is_judged_by_five_minutes") {
                    (ONE_HOUR_MS, ONE_HOUR_MS)
                } else {
                    (FIVE_MINUTES_MS, FIVE_MINUTES_MS)
                }
            }
            (false, true) => (ONE_HOUR_MS, ONE_HOUR_MS),
            _ => (FIVE_MINUTES_MS, ONE_HOUR_MS),
        }
    }

    /// Whether a conversation's cache is written for an hour, `None` when no row said.
    const fn one_hour(self) -> Option<bool> {
        match (self.short, self.long) {
            (_, true) => Some(true),
            (true, false) => Some(false),
            (false, false) => None,
        }
    }
}

/// Whether a cache was still there when a later request started.
#[derive(Clone, Copy)]
enum Age {
    Alive,
    Expired,
    /// The gap is too close to the lifetime, or the lifetime is not known.
    NotKnown,
}

/// Whether what `last` left in the cache was still alive when `row` started.
fn age(row: &Row<'_>, last: &Row<'_>, lives: Lives) -> Age {
    let gap = row.at_ms - last.at_ms;
    let (shortest, longest) = lives.bounds();
    if gap
        - if crate::broken_for("a_long_answer_that_may_have_started_in_time_is_not_called_idle") {
            0
        } else {
            longest_run_ms(row.output)
        }
        > longest
        && !(crate::broken_for("an_idle_gap_longer_than_the_cache_lives_is_idle")
            || crate::broken_for(
                "a_partly_read_cache_is_idle_when_the_gap_is_longer_than_it_lives",
            ))
    {
        Age::Expired
    } else if gap
        + if crate::broken_for(
            "a_cache_that_may_have_died_during_a_long_answer_is_not_called_alive",
        ) {
            0
        } else {
            longest_run_ms(last.output)
        }
        <= shortest
    {
        Age::Alive
    } else {
        Age::NotKnown
    }
}

/// Whether a row becomes the state its conversation's next row is compared with.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Carry {
    Yes,
    /// It is a side request.
    No,
    /// It is much smaller than the conversation was, so it is one only once a later row
    /// continues it.
    IfContinued,
}

/// Requests that read one another's cache.
struct Chain {
    /// Which conversation its cost is filed under.
    talk: usize,
    /// What its newest row left in the cache.
    end: u64,
    lives: Lives,
    /// Its newest row.
    row: usize,
    /// The larger chain it takes over from once a later row continues it.
    replaces: Option<usize>,
}

struct Talk {
    session: u64,
    conversation: Option<u32>,
    requests: u64,
    cost: u64,
    unpriced: u64,
    first: u64,
    largest: u64,
    /// The newest row that carried the conversation itself, not a side request.
    now: Option<usize>,
    /// Whether its cache is written for an hour. `None` until a row says.
    one_hour: Option<bool>,
}

/// How each row sits among the ones before it.
#[derive(Clone, Copy)]
enum Link {
    /// Nothing cached, or no session to look in.
    None,
    Opens(usize),
    Continues(usize),
}

/// Tie every row to the chain it continues, or to a new one. Returns the links and, per chain,
/// the last row that continues it.
fn link_rows(rows: &[Row<'_>]) -> (Vec<Link>, Vec<usize>) {
    let mut ends: HashMap<(CacheKey<'_>, u64), usize> = HashMap::new();
    let mut by_key: HashMap<CacheKey<'_>, Vec<usize>> = HashMap::new();
    let mut newest_end: Vec<u64> = Vec::new();
    let mut last_row: Vec<usize> = Vec::new();
    let links = rows
        .iter()
        .enumerate()
        .map(|(index, row)| {
            let Some(session) = row.session else {
                return Link::None;
            };
            if row.cached() == 0 {
                return Link::None;
            }
            let key = (session, row.conversation, row.account, row.model);
            let unnamed = (session, None, row.account, row.model);
            let exact = (row.read > 0)
                .then(|| {
                    // A conversation served by an older build has no number in its earlier rows.
                    ends.get(&(key, row.read))
                        .or_else(|| {
                            ends.get(&(unnamed, row.read)).filter(|_| {
                                !crate::broken_for(
                                    "a_conversation_carries_over_from_lines_written_before_the_key",
                                )
                            })
                        })
                        .copied()
                })
                .flatten();
            // The one chain that cached at most 1% more than this row read: its last breakpoint
            // was not found again. Two such chains are no answer.
            let near = || {
                let mut close = by_key.get(&key)?.iter().copied().filter(|&chain| {
                    let end = newest_end[chain];
                    end >= row.read && (end - row.read) * 100 <= row.read
                });
                let found = close.next()?;
                close.next().is_none().then_some(found)
            };
            let link = exact.or_else(near).map_or_else(
                || {
                    let chain = newest_end.len();
                    newest_end.push(0);
                    last_row.push(index);
                    Link::Opens(chain)
                },
                Link::Continues,
            );
            if let Link::Opens(chain) | Link::Continues(chain) = link {
                newest_end[chain] = row.cached();
                last_row[chain] = index;
                ends.insert((key, row.cached()), chain);
                let peers = by_key.entry(key).or_default();
                if !peers.contains(&chain) {
                    peers.push(chain);
                }
            }
            link
        })
        .collect();
    (links, last_row)
}

/// What a row did to its conversation's cache.
struct Verdict {
    cause: Cause,
    tokens: u64,
}

/// The cause of a row that continues no earlier cache of its conversation, whose newest state
/// is `before`, left by `last`. `lives_on` says a later row still read `before`'s cache.
fn judge(row: &Row<'_>, last: &Row<'_>, before: &Chain, lives_on: bool) -> (Verdict, Carry) {
    let all = |cause| Verdict {
        cause,
        tokens: row.written(),
    };
    if last.prompt() < MIN_REBUILD_TOKENS {
        // What came before was too small to be the conversation itself.
        return (all(Cause::Start), Carry::Yes);
    }
    let same_model = last.model == row.model;
    if row.prompt() * 2 < last.prompt() {
        return if lives_on {
            (all(Cause::Start), Carry::No)
        } else if !same_model {
            // A side request, or a compaction that also changed the model.
            (
                all(Cause::NotKnown),
                if crate::broken_for("a_side_request_does_not_hide_a_move_to_another_account")
                    || crate::broken_for("a_side_request_does_not_shrink_an_idle_rebuild")
                {
                    Carry::Yes
                } else {
                    Carry::IfContinued
                },
            )
        } else if row.prompt() < MIN_REBUILD_TOKENS {
            (all(Cause::Compacted), Carry::IfContinued)
        } else {
            (
                all(Cause::Compacted),
                if crate::broken_for("a_prompt_that_shrank_for_good_was_compacted") {
                    Carry::No
                } else {
                    Carry::Yes
                },
            )
        };
    }
    let age = if lives_on {
        Age::Alive
    } else {
        age(row, last, before.lives)
    };
    let cause = match age {
        Age::Expired => Cause::Idle,
        Age::NotKnown => Cause::NotKnown,
        Age::Alive
            if last.account != row.account
                && !crate::broken_for(
                    "a_move_to_another_account_is_named_unless_the_cache_had_expired",
                ) =>
        {
            Cause::AccountChanged
        }
        // The cache it did not read was still good, so nothing was rebuilt for the
        // conversation; a large side request and a model tried once look the same here.
        Age::Alive if lives_on => Cause::NotKnown,
        Age::Alive
            if !same_model
                && !crate::broken_for(
                    "a_model_change_is_named_and_a_side_request_on_another_model_is_not_one",
                ) =>
        {
            Cause::ModelChanged
        }
        Age::Alive => Cause::PromptChanged,
    };
    let tokens = before.end.min(row.cached()).saturating_sub(row.read);
    (Verdict { cause, tokens }, Carry::Yes)
}

/// Work out the report. `rows` may come in any order.
pub fn analyze(rows: &mut [Row<'_>]) -> Report {
    rows.sort_by_key(|row| row.at_ms);
    let rows = &*rows;
    let (links, last_row) = link_rows(rows);

    let mut spend = Parts::default();
    let mut requests = 0;
    let mut unpriced_requests = 0;
    let mut showing = 0;
    let mut naming = 0;
    let mut bands = [(0u64, 0u64); 3];
    let mut causes = [(0u64, 0u64, 0u64, 0u64); Cause::ALL.len()];
    let mut large_writes: Vec<(u64, LargeWrite)> = Vec::new();

    let mut talks: Vec<Talk> = Vec::new();
    let mut chains: Vec<Option<Chain>> = std::iter::repeat_with(|| None)
        .take(last_row.len())
        .collect();
    // Each named conversation's current chain, and the sessions seen at all.
    let mut current: HashMap<(u64, u32), usize> = HashMap::new();
    let mut sessions: HashMap<u64, bool> = HashMap::new();

    for (index, row) in rows.iter().enumerate() {
        let cost = row.cost();
        if row.counted {
            requests += 1;
            unpriced_requests += u64::from(
                cost.is_none() && !crate::broken_for("unpriced_requests_are_not_shown_as_free"),
            );
            showing += u64::from(row.shows_writes);
            naming += u64::from(row.shows_writes && row.conversation.is_some());
            let band = &mut bands[SizeBand::of(row.prompt()) as usize];
            band.0 += 1;
            if let Some(cost) = &cost {
                spend.add(cost);
                band.1 += cost.total();
            }
        }

        let named = row.session.zip(
            if crate::broken_for("interleaved_conversations_are_not_rebuilds") {
                Some(0)
            } else {
                row.conversation
            },
        );
        let main = named.and_then(|key| current.get(&key).copied());
        // Whether an unnamed row of this session came earlier; `None` for a new session.
        let seen = row
            .session
            .and_then(|session| sessions.get(&session).copied());

        let (chain, mut verdict, carry) = match links[index] {
            Link::None => {
                let verdict = (row.session.is_none()).then(|| Verdict {
                    cause: Cause::NotKnown,
                    tokens: row.written(),
                });
                (None, verdict, Carry::No)
            }
            Link::Continues(chain) => {
                let before = chains[chain].as_ref();
                let verdict = before.map(|before| {
                    let last = &rows[before.row];
                    // It went back to an earlier point and wrote on from there. A named
                    // conversation did that itself; unnamed rows may be two of them.
                    let cause = match age(row, last, before.lives) {
                        _ if row.conversation.is_none() => Cause::NotKnown,
                        Age::Alive => Cause::PromptChanged,
                        Age::Expired => Cause::Idle,
                        Age::NotKnown => Cause::NotKnown,
                    };
                    let tokens = if row.prompt() * 2 < last.prompt() {
                        0
                    } else {
                        before.end.min(row.cached()).saturating_sub(row.read)
                    };
                    Verdict { cause, tokens }
                });
                let replaces = before.and_then(|before| before.replaces);
                let carries_on = main.is_none_or(|main| {
                    let size = chains[main]
                        .as_ref()
                        .map_or(0, |main| rows[main.row].prompt());
                    let took_over = !crate::broken_for(
                        "a_smaller_prompt_on_another_model_takes_over_when_it_is_continued",
                    ) && replaces == Some(main)
                        && last_row[main] < index
                        && row.prompt() >= MIN_REBUILD_TOKENS;
                    main == chain || row.prompt() * 2 >= size || took_over
                });
                let carry = if carries_on { Carry::Yes } else { Carry::No };
                (Some(chain), verdict, carry)
            }
            Link::Opens(chain) => {
                let before = main.and_then(|main| {
                    let before = chains[main].as_ref()?;
                    Some((before, last_row[main] > index))
                });
                let (verdict, carry) = if let Some((before, lives_on)) = before {
                    judge(row, &rows[before.row], before, lives_on)
                } else {
                    let cause = match (seen, row.conversation) {
                        (None, _) | (Some(false), Some(_)) => Cause::Start,
                        _ => {
                            if crate::broken_for(
                                "a_line_without_a_conversation_is_never_given_a_cause",
                            ) {
                                Cause::Start
                            } else {
                                Cause::NotKnown
                            }
                        }
                    };
                    let tokens = row.written();
                    (Verdict { cause, tokens }, Carry::Yes)
                };
                (Some(chain), Some(verdict), carry)
            }
        };
        if let Some(session) = row.session {
            *sessions.entry(session).or_insert(false) |= row.conversation.is_none();
        }

        verdict = verdict.filter(|v| row.counted && v.tokens >= MIN_REBUILD_TOKENS);
        if let Some(Verdict { cause, tokens }) = verdict {
            let price = row.rebuild_price(tokens);
            let total = &mut causes[cause as usize];
            total.0 += 1;
            total.1 += tokens;
            total.2 += price.unwrap_or(0);
            total.3 += u64::from(price.is_none());
            large_writes.push((
                price.unwrap_or(0),
                LargeWrite {
                    at_ms: row.at_ms,
                    session: row.session,
                    conversation: row.conversation,
                    model: row.model.to_string(),
                    cause,
                    tokens,
                    cost_usd: price.map(usd),
                },
            ));
        }

        // File the row under its conversation: the named one, or the chain it continues.
        let Some(session) = row.session else {
            continue;
        };
        let known = main
            .or(chain)
            .and_then(|chain| chains[chain].as_ref())
            .map(|chain| chain.talk);
        let talk = match (known, chain) {
            (Some(talk), _) => talk,
            // A request that cached nothing and names no conversation belongs to none.
            (None, None) => continue,
            (None, Some(_)) => {
                talks.push(Talk {
                    session,
                    conversation: row.conversation,
                    requests: 0,
                    cost: 0,
                    unpriced: 0,
                    first: 0,
                    largest: 0,
                    now: None,
                    one_hour: None,
                });
                talks.len() - 1
            }
        };
        let entry = &mut talks[talk];
        if let Some(chain) = chain {
            let before = chains[chain].as_ref();
            let lives = before.map_or_else(Lives::default, |before| before.lives);
            let lives = lives.and(row);
            let replaces = if carry == Carry::IfContinued {
                main
            } else {
                before.and_then(|before| before.replaces)
            };
            chains[chain] = Some(Chain {
                talk,
                end: row.cached(),
                lives,
                row: index,
                replaces,
            });
            if carry == Carry::Yes {
                // Also from a row before the period: the cache lives as long either way.
                entry.one_hour = lives.one_hour().or(entry.one_hour).map(|hour| {
                    hour && !crate::broken_for(
                        "a_conversation_that_only_read_is_priced_at_its_known_lifetime",
                    )
                });
                if let Some(key) = named {
                    current.insert(key, chain);
                }
            }
        }
        entry.conversation = entry.conversation.or(row.conversation);
        if row.counted {
            entry.requests += 1;
            match &cost {
                Some(cost) => entry.cost += cost.total(),
                None => entry.unpriced += 1,
            }
            if carry == Carry::Yes && chain.is_some() {
                if entry.now.is_none() {
                    entry.first = row.prompt();
                }
                entry.largest = entry.largest.max(row.prompt());
                entry.now = Some(index);
            }
        }
    }

    large_writes.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.at_ms.cmp(&b.1.at_ms)));
    talks.sort_by(|a, b| b.cost.cmp(&a.cost).then(a.session.cmp(&b.session)));
    Report {
        requests,
        unpriced_requests,
        spend: spend.into(),
        by_prompt_size: SizeBand::ALL
            .into_iter()
            .map(|prompt_size| {
                let (requests, cost) = bands[prompt_size as usize];
                BandRow {
                    prompt_size,
                    requests,
                    cost_usd: usd(cost),
                }
            })
            .collect(),
        causes: Cause::ALL
            .into_iter()
            .map(|cause| {
                let (count, tokens, cost, unpriced) = causes[cause as usize];
                let known = showing > 0 && (naming > 0 || !cause.needs_conversation())
                    || crate::broken_for("a_cause_nothing_could_show_is_not_a_zero");
                CauseRow {
                    cause,
                    count: known.then_some(count),
                    tokens: known.then_some(tokens),
                    cost_usd: known.then(|| usd(cost)),
                    unpriced,
                }
            })
            .collect(),
        requests_showing_writes: showing,
        requests_naming_conversation: naming,
        conversations: talks
            .iter()
            .filter_map(|talk| conversation(talk, rows))
            .collect(),
        large_writes: large_writes.into_iter().map(|(_, write)| write).collect(),
    }
}

/// One conversation as reported, or `None` when none of its own requests is in the period.
fn conversation(talk: &Talk, rows: &[Row<'_>]) -> Option<Conversation> {
    let last = &rows[talk.now?];
    let size = last.prompt();
    let at = |rate: f64| usd(nanos(size, rate));
    let known = last.rates.zip(talk.one_hour);
    let agent = talk.conversation.is_some_and(|number| number != 0);
    Some(Conversation {
        session: talk.session,
        conversation: talk.conversation,
        model: last.model.to_string(),
        requests: talk.requests,
        cost_usd: usd(talk.cost),
        unpriced_requests: talk.unpriced,
        first_tokens: talk.first,
        largest_tokens: talk.largest,
        now_tokens: size,
        last_at_ms: last.at_ms,
        next_request_usd: last.rates.map(|rates| at(rates.read)),
        next_request_cold_usd: known.map(|(rates, one_hour)| {
            at(if one_hour {
                rates.write_1h
            } else {
                rates.write_5m
            })
        }),
        fresh_start_pays_after: known
            .filter(|_| {
                !agent
                    || crate::broken_for(
                        "fresh_start_advice_names_its_assumption_and_skips_subagents",
                    )
            })
            .and_then(|(rates, one_hour)| payback_requests(size, &rates, one_hour)),
    })
}

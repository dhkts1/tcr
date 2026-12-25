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
//!   what an earlier row of its session, model and account left behind continues that row.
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
            Self::PromptChanged => "an earlier part of the prompt changed",
            Self::Compacted => "compacted (normal)",
            Self::Start => "start of a conversation (normal)",
            Self::NotKnown => "not known",
        }
    }
}

/// Every large write with one cause.
#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CauseRow {
    pub cause: Cause,
    pub count: u64,
    pub tokens: u64,
    /// What writing those tokens cost beyond reading them.
    pub cost_usd: f64,
    #[serde(skip_serializing_if = "is_zero")]
    pub unpriced: u64,
}

const fn is_zero(n: &u64) -> bool {
    *n == 0
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Rebuild {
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
    /// is a run of requests that provably continue one another, perhaps not all of them.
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
    /// The same request once the cache has expired.
    pub next_request_cold_usd: Option<f64>,
    /// In how many requests a fresh start has paid for itself ([`payback_requests`]).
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
    /// Requests whose row names its conversation.
    pub requests_naming_conversation: u64,
    /// Highest cost first.
    pub conversations: Vec<Conversation>,
    /// Highest price first.
    pub rebuilds: Vec<Rebuild>,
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

/// Requests that provably read one another's cache.
struct Chain {
    /// Which conversation its cost is filed under.
    talk: usize,
    /// What its newest row left in the cache.
    end: u64,
    prompt: u64,
    at_ms: i64,
    /// How long its cache lives after a use. `None` until a row of it writes.
    lives_ms: Option<i64>,
    account: usize,
    model_row: usize,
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
    one_hour: bool,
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
/// is `before`. `lives_on` says a later row still read `before`'s cache. Also says whether the
/// row carries the conversation on; a side request does not.
fn judge(row: &Row<'_>, model_before: &str, before: &Chain, lives_on: bool) -> (Verdict, bool) {
    let all = |cause| Verdict {
        cause,
        tokens: row.written(),
    };
    if before.prompt < MIN_REBUILD_TOKENS {
        // What came before was too small to be the conversation itself.
        return (all(Cause::Start), true);
    }
    let same_model = model_before == row.model;
    if row.prompt() * 2 < before.prompt {
        return if lives_on {
            (all(Cause::Start), false)
        } else if same_model {
            (
                all(Cause::Compacted),
                !crate::broken_for("a_prompt_that_shrank_for_good_was_compacted"),
            )
        } else {
            (all(Cause::NotKnown), true)
        };
    }
    let gap = row.at_ms - before.at_ms;
    let expired = !lives_on
        && gap
            > before.lives_ms.unwrap_or(ONE_HOUR_MS)
                * if crate::broken_for("an_idle_gap_longer_than_the_cache_lives_is_idle") {
                    2
                } else {
                    1
                };
    let cause = if expired {
        Cause::Idle
    } else if before.account != row.account
        && !crate::broken_for("a_move_to_another_account_is_named_unless_the_cache_had_expired")
    {
        Cause::AccountChanged
    } else if lives_on {
        // The cache it did not read was still good, so nothing was rebuilt for the
        // conversation; a large side request and a model tried once look the same here.
        Cause::NotKnown
    } else if before.lives_ms.is_none() && gap > FIVE_MINUTES_MS {
        // Whether that cache was still alive depends on a lifetime no row gave.
        Cause::NotKnown
    } else if !same_model
        && !crate::broken_for(
            "a_model_change_is_named_and_a_side_request_on_another_model_is_not_one",
        )
    {
        Cause::ModelChanged
    } else {
        Cause::PromptChanged
    };
    let tokens = before.end.min(row.cached()).saturating_sub(row.read);
    (Verdict { cause, tokens }, true)
}

/// Work out the report. `rows` may come in any order.
pub fn analyze(rows: &mut [Row<'_>]) -> Report {
    rows.sort_by_key(|row| row.at_ms);
    let rows = &*rows;
    let (links, last_row) = link_rows(rows);

    let mut spend = Parts::default();
    let mut requests = 0;
    let mut unpriced_requests = 0;
    let mut naming = 0;
    let mut bands = [(0u64, 0u64); 3];
    let mut causes = [(0u64, 0u64, 0u64, 0u64); Cause::ALL.len()];
    let mut rebuilds: Vec<(u64, Rebuild)> = Vec::new();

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
            naming += u64::from(row.conversation.is_some());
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

        let (chain, mut verdict, carries_on) = match links[index] {
            Link::None => {
                let verdict = (row.session.is_none()).then(|| Verdict {
                    cause: Cause::NotKnown,
                    tokens: row.written(),
                });
                (None, verdict, false)
            }
            Link::Continues(chain) => {
                let lost = chains[chain].as_ref().map_or(0, |before| {
                    if row.prompt() * 2 < before.prompt {
                        0
                    } else {
                        before.end.min(row.cached()).saturating_sub(row.read)
                    }
                });
                // It went back to an earlier point and wrote on from there. A named
                // conversation did that itself; unnamed rows may be two of them.
                let cause = if row.conversation.is_some() {
                    Cause::PromptChanged
                } else {
                    Cause::NotKnown
                };
                let carries_on = main.is_none_or(|main| {
                    main == chain
                        || chains[main]
                            .as_ref()
                            .is_none_or(|before| row.prompt() * 2 >= before.prompt)
                });
                let verdict = Verdict {
                    cause,
                    tokens: lost,
                };
                (Some(chain), Some(verdict), carries_on)
            }
            Link::Opens(chain) => {
                let before = main.and_then(|main| {
                    let before = chains[main].as_ref()?;
                    Some((before, last_row[main] > index))
                });
                let (verdict, carries_on) = if let Some((before, lives_on)) = before {
                    judge(row, rows[before.model_row].model, before, lives_on)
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
                    (Verdict { cause, tokens }, true)
                };
                (Some(chain), Some(verdict), carries_on)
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
            rebuilds.push((
                price.unwrap_or(0),
                Rebuild {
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
                    one_hour: false,
                });
                talks.len() - 1
            }
        };
        if let Some(chain) = chain {
            let lives_ms = if row.write_5m > 0 {
                Some(FIVE_MINUTES_MS)
            } else if row.write_1h > 0 {
                Some(ONE_HOUR_MS)
            } else {
                chains[chain].as_ref().and_then(|before| before.lives_ms)
            };
            chains[chain] = Some(Chain {
                talk,
                end: row.cached(),
                prompt: row.prompt(),
                at_ms: row.at_ms,
                lives_ms,
                account: row.account,
                model_row: index,
            });
            if carries_on && let Some(key) = named {
                current.insert(key, chain);
            }
        }
        let entry = &mut talks[talk];
        entry.conversation = entry.conversation.or(row.conversation);
        if row.counted {
            entry.requests += 1;
            match &cost {
                Some(cost) => entry.cost += cost.total(),
                None => entry.unpriced += 1,
            }
            if carries_on && chain.is_some() {
                if entry.now.is_none() {
                    entry.first = row.prompt();
                }
                entry.largest = entry.largest.max(row.prompt());
                entry.now = Some(index);
                if row.written() > 0 {
                    entry.one_hour = row.write_5m == 0;
                }
            }
        }
    }

    rebuilds.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.at_ms.cmp(&b.1.at_ms)));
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
                CauseRow {
                    cause,
                    count,
                    tokens,
                    cost_usd: usd(cost),
                    unpriced,
                }
            })
            .collect(),
        requests_naming_conversation: naming,
        conversations: talks
            .iter()
            .filter_map(|talk| conversation(talk, rows))
            .collect(),
        rebuilds: rebuilds.into_iter().map(|(_, rebuild)| rebuild).collect(),
    }
}

/// One conversation as reported, or `None` when none of its own requests is in the period.
fn conversation(talk: &Talk, rows: &[Row<'_>]) -> Option<Conversation> {
    let last = &rows[talk.now?];
    let size = last.prompt();
    let at = |rate: f64| usd(nanos(size, rate));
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
        next_request_cold_usd: last.rates.map(|rates| {
            at(if talk.one_hour {
                rates.write_1h
            } else {
                rates.write_5m
            })
        }),
        fresh_start_pays_after: last
            .rates
            .and_then(|rates| payback_requests(size, &rates, talk.one_hour)),
    })
}

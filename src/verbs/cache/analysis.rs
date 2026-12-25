//! What the prompt cache cost, worked out day by day from plain rows of token counts.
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

use std::collections::{BTreeMap, HashMap, HashSet};
use std::rc::Rc;

use serde::Serialize;

/// The fewest tokens written again that count as a rebuild. A conversation that reads a little
/// less than it cached is ordinary: the client's last breakpoint moved.
pub const MIN_REBUILD_TOKENS: u64 = 10_000;

/// The size a fresh conversation is assumed to start at, for the payback figures.
pub const FRESH_START_TOKENS: u64 = 30_000;

/// How long a silent conversation is remembered. One that goes on after this many days is
/// listed as a new one.
pub const CONTEXT_DAYS: u32 = 7;

/// The upper edges of the first two prompt-size bands, inclusive.
const BAND_EDGES: [u64; 2] = [100_000, 200_000];

const FIVE_MINUTES_MS: i64 = 5 * 60 * 1000;
const ONE_HOUR_MS: i64 = 60 * 60 * 1000;
const DAY_MS: i64 = 24 * ONE_HOUR_MS;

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
#[derive(Debug, Clone)]
pub struct Row {
    /// When it finished, Unix milliseconds.
    pub at_ms: i64,
    pub session: Option<u64>,
    /// Which conversation of the session it belongs to, 0 being the main one. `None` when the
    /// source does not say.
    pub conversation: Option<u32>,
    /// Any number that differs between two accounts.
    pub account: usize,
    pub model: Rc<str>,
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

impl Row {
    /// The conversation the row names.
    fn named(&self) -> Option<(u64, u32)> {
        self.session.zip(self.conversation)
    }

    fn key(&self) -> Option<CacheKey> {
        Some((
            self.session?,
            self.conversation,
            self.account,
            Rc::clone(&self.model),
        ))
    }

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
            writes: nanos(self.write_5m, rates.write_5m) + nanos(self.write_1h, rates.write_1h),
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
        Some(nanos(tokens, (write - rates.read).max(0.0)))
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
    /// The prompt shrank by more than a tenth on the same account and model, in time. When it
    /// shrank to less than half, a later row must also continue it.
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
    /// What writing those tokens cost beyond reading them. For [`Cause::Compacted`],
    /// [`Cause::Start`] and [`Cause::NotKnown`] an upper bound of what was lost: those tokens
    /// may never have been cached before.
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
    /// Only for a session's main conversation: nobody can start a subagent afresh, and a run
    /// that does not say what it is may be one.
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
    /// How many conversations and large writes there are, listed or not.
    pub conversations_total: usize,
    pub large_writes_total: usize,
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
    Some((extra / saved).floor() as u64 + 1)
}

/// The part of a session whose cached lengths can be compared: one model on one account, in one
/// conversation when the row names it.
type CacheKey = (u64, Option<u32>, usize, Rc<str>);

/// Which cache lifetimes a chain's rows wrote.
#[derive(Clone, Copy, Default)]
struct Lives {
    short: bool,
    long: bool,
}

impl Lives {
    const fn and(self, row: &Row) -> Self {
        Self {
            short: self.short || row.write_5m > 0,
            long: self.long || row.write_1h > 0,
        }
    }

    /// The shortest and the longest the cache may live after a use. They differ when both
    /// lifetimes were written, or none was seen.
    const fn bounds(self) -> (i64, i64) {
        match (self.short, self.long) {
            (true, false) => (FIVE_MINUTES_MS, FIVE_MINUTES_MS),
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
const fn age(row: &Row, last: &Row, lives: Lives) -> Age {
    let gap = row.at_ms - last.at_ms;
    let (shortest, longest) = lives.bounds();
    if gap - longest_run_ms(row.output) > longest {
        Age::Expired
    } else if gap + longest_run_ms(last.output) <= shortest {
        Age::Alive
    } else {
        Age::NotKnown
    }
}

/// The last time something was used: the row's place in the order, and when.
#[derive(Clone, Copy)]
struct Use {
    index: u64,
    at_ms: i64,
}

/// A cached length some row left behind.
struct End {
    chain: u64,
    /// The row that left it, or the last one that read it.
    used: Use,
}

/// The newest cached length of a chain, and when it was left.
struct Newest {
    end: u64,
    at_ms: i64,
}

/// Requests that read one another's cache, as far as they are filed.
struct Chain {
    number: u64,
    /// Which conversation its cost is filed under.
    talk: u64,
    lives: Lives,
    /// The row the next one is compared with.
    row: Row,
    index: u64,
}

/// The chains that are a named conversation itself, not a side request of it.
struct Current {
    newest: u64,
    /// The newest per model: a request is compared with the last one on its own model.
    by_model: HashMap<Rc<str>, u64>,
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
    now: Option<Row>,
    /// Whether its cache is written for an hour. `None` until a row says.
    one_hour: Option<bool>,
}

/// How a row sits among the ones before it.
#[derive(Clone, Copy)]
enum Link {
    /// Nothing cached, or no session to look in.
    None,
    Opens(u64),
    Continues(u64),
}

impl Link {
    const fn chain(self) -> Option<u64> {
        match self {
            Self::None => None,
            Self::Opens(chain) | Self::Continues(chain) => Some(chain),
        }
    }
}

struct Linked {
    index: u64,
    row: Row,
    link: Link,
}

/// What a row did to its conversation's cache.
struct Verdict {
    cause: Cause,
    tokens: u64,
}

/// The costliest items and how many there were. Only `limit` of them outlive a day.
struct Top<T> {
    limit: Option<usize>,
    items: Vec<(u64, T)>,
    total: usize,
}

impl<T> Top<T> {
    const fn new(limit: Option<usize>) -> Self {
        Self {
            limit,
            items: Vec::new(),
            total: 0,
        }
    }

    fn push(&mut self, cost: u64, item: T) {
        self.total += 1;
        self.items.push((cost, item));
    }

    /// Highest cost first, the earlier of two equals first.
    fn trim(&mut self) {
        self.items.sort_by_key(|item| std::cmp::Reverse(item.0));
        if let Some(limit) = self.limit {
            self.items.truncate(limit);
        }
    }

    fn into_items(mut self) -> Vec<T> {
        self.trim();
        self.items.into_iter().map(|(_, item)| item).collect()
    }
}

#[derive(Clone, Copy, Default)]
struct CauseTotal {
    count: u64,
    tokens: u64,
    cost: u64,
    unpriced: u64,
}

/// The totals over every counted row.
#[derive(Default)]
struct Totals {
    spend: Parts,
    requests: u64,
    unpriced: u64,
    showing: u64,
    naming: u64,
    bands: [(u64, u64); 3],
    causes: [CauseTotal; Cause::ALL.len()],
}

/// The report in the making, fed one day at a time.
///
/// Whether a row was the conversation itself often shows only in what came next, so a day's
/// rows are filed once the day after it has been linked. Nothing is kept of a conversation
/// silent for [`CONTEXT_DAYS`] but its totals, and those only while it is among the costliest,
/// so what is held depends on how busy a week is and not on how many days are read.
pub struct Analysis {
    rows: u64,
    ends: HashMap<(CacheKey, u64), End>,
    chains_of: HashMap<CacheKey, Vec<u64>>,
    newest: HashMap<u64, Newest>,
    next_chain: u64,
    /// The last row of each conversation on each model too large to be a passing request.
    large: HashMap<(u64, u32, Rc<str>), Use>,
    /// The newest day, linked and not filed.
    pending: Vec<Linked>,
    chains: HashMap<u64, Chain>,
    current: HashMap<(u64, u32), Current>,
    /// Whether an unnamed row of the session was seen, and when its last row was.
    sessions: HashMap<u64, (bool, i64)>,
    /// In the order they began, so that equal costs are listed the same way every time.
    talks: BTreeMap<u64, Talk>,
    next_talk: u64,
    totals: Totals,
    conversations: Top<Conversation>,
    large_writes: Top<LargeWrite>,
}

impl Analysis {
    /// `limit` is how many conversations and large writes to list, `None` being all of them.
    pub fn new(limit: Option<usize>) -> Self {
        Self {
            rows: 0,
            ends: HashMap::new(),
            chains_of: HashMap::new(),
            newest: HashMap::new(),
            next_chain: 0,
            large: HashMap::new(),
            pending: Vec::new(),
            chains: HashMap::new(),
            current: HashMap::new(),
            sessions: HashMap::new(),
            talks: BTreeMap::new(),
            next_talk: 0,
            totals: Totals::default(),
            conversations: Top::new(limit),
            large_writes: Top::new(limit),
        }
    }

    /// Take the next day's rows, in any order. Days come oldest first.
    pub fn add_day(&mut self, mut rows: Vec<Row>) {
        rows.sort_by_key(|row| row.at_ms);
        let newest = rows.last().map(|row| row.at_ms);
        let linked = rows.into_iter().map(|row| self.link(row)).collect();
        for item in std::mem::replace(&mut self.pending, linked) {
            self.file(item);
        }
        if let Some(now_ms) =
            newest.filter(|_| !crate::broken_for("a_longer_period_needs_no_more_memory"))
        {
            self.forget(now_ms);
        }
    }

    /// Tie a row to the chain it continues, or to a new one.
    fn link(&mut self, row: Row) -> Linked {
        let index = self.rows;
        self.rows += 1;
        let used = Use {
            index,
            at_ms: row.at_ms,
        };
        let Some(key) = row.key().filter(|_| row.cached() > 0) else {
            return Linked {
                index,
                row,
                link: Link::None,
            };
        };
        let found = self
            .continue_exact(&key, row.read, used)
            .or_else(|| self.continue_near(&key, row.read, used));
        let link = found.map_or_else(
            || {
                self.next_chain += 1;
                Link::Opens(self.next_chain)
            },
            Link::Continues,
        );
        if let Link::Opens(chain) | Link::Continues(chain) = link {
            let end = row.cached();
            self.newest.insert(
                chain,
                Newest {
                    end,
                    at_ms: row.at_ms,
                },
            );
            self.ends.insert((key.clone(), end), End { chain, used });
            let peers = self.chains_of.entry(key).or_default();
            if !peers.contains(&chain) {
                peers.push(chain);
            }
        }
        if let Some((session, conversation)) = row.named()
            && row.prompt() >= MIN_REBUILD_TOKENS
        {
            self.large
                .insert((session, conversation, Rc::clone(&row.model)), used);
        }
        Linked { index, row, link }
    }

    /// The chain that left exactly what this row read.
    fn continue_exact(&mut self, key: &CacheKey, read: u64, used: Use) -> Option<u64> {
        if read == 0 {
            return None;
        }
        // A conversation served by an older build has no number in its earlier rows.
        let unnamed = (key.0, None, key.2, Rc::clone(&key.3));
        for key in [key.clone(), unnamed] {
            if let Some(end) = self.ends.get_mut(&(key, read)) {
                end.used = used;
                return Some(end.chain);
            }
        }
        None
    }

    /// The one chain that cached at most 1% more than this row read: its last breakpoint was
    /// not found again. Two such chains are no answer.
    fn continue_near(&mut self, key: &CacheKey, read: u64, used: Use) -> Option<u64> {
        let mut close = self.chains_of.get(key)?.iter().copied().filter(|chain| {
            self.newest
                .get(chain)
                .is_some_and(|at| at.end >= read && (at.end - read) * 100 <= read)
        });
        let chain = close.next()?;
        if close.next().is_some() {
            return None;
        }
        let end = self.newest.get(&chain)?.end;
        if let Some(end) = self.ends.get_mut(&(key.clone(), end)) {
            end.used = used;
        }
        Some(chain)
    }

    /// Whether a row after `index` read what this row of `chain` left in the cache. A chain that
    /// only came to the same length, as a rebuild of an unchanged prompt does, did not read it.
    fn read_later(&self, chain: u64, row: &Row, index: u64) -> bool {
        row.key()
            .and_then(|key| self.ends.get(&(key, row.cached())))
            .is_some_and(|end| end.chain == chain && end.used.index > index)
    }

    /// Whether a row's conversation is on `model` again after `index`.
    fn returns_to(&self, row: &Row, model: &Rc<str>, index: u64) -> bool {
        row.named()
            .and_then(|(session, number)| self.large.get(&(session, number, Rc::clone(model))))
            .is_some_and(|last| last.index > index)
    }

    /// What a row that opens a chain is compared with: the conversation's last large request on
    /// the row's own model, else its last on any.
    fn compared_with(&self, row: &Row, current: &Current) -> Option<&Chain> {
        current
            .by_model
            .get(&row.model)
            .and_then(|chain| self.chains.get(chain))
            .filter(|chain| {
                chain.row.prompt() >= MIN_REBUILD_TOKENS
                    && !crate::broken_for(
                        "a_side_conversation_on_another_model_does_not_hide_a_move",
                    )
            })
            .or_else(|| self.chains.get(&current.newest))
    }

    /// The cause of a row, `before` being what it is compared with, and whether the row is the
    /// conversation itself and not a side request.
    fn judge(&self, item: &Linked, before: &Chain) -> (Verdict, bool) {
        let row = &item.row;
        let last = &before.row;
        let whole = |cause| Verdict {
            cause,
            tokens: row.written(),
        };
        let lost = |cause| Verdict {
            cause,
            tokens: last.cached().min(row.cached()).saturating_sub(row.read),
        };
        if matches!(item.link, Link::Opens(_)) && last.prompt() < MIN_REBUILD_TOKENS {
            // What came before was too small to be the conversation itself.
            return (whole(Cause::Start), true);
        }
        let much_smaller = row.prompt() * 2 < last.prompt();
        if row.conversation.is_none() {
            // Two conversations may share the start of a prompt, and nothing tells them apart.
            let mut verdict = lost(Cause::NotKnown);
            if much_smaller {
                verdict.tokens = 0;
            }
            return (verdict, true);
        }
        let lives_on = self.read_later(before.number, last, before.index);
        let continued = item
            .link
            .chain()
            .is_some_and(|chain| self.read_later(chain, row, item.index));
        let same_model = last.model == row.model;
        if much_smaller {
            if lives_on {
                return (whole(Cause::Start), false);
            }
            // Nobody went on from it: a side request, or a compaction too recent to tell.
            // Continued on another model it is the conversation, compacted or not.
            let cause = if continued && same_model {
                Cause::Compacted
            } else {
                Cause::NotKnown
            };
            return (
                whole(cause),
                continued
                    || crate::broken_for(
                        "a_small_side_request_on_the_same_model_does_not_hide_a_move",
                    )
                    || crate::broken_for("the_size_now_is_not_the_last_side_requests"),
            );
        }
        if !same_model
            && (lives_on
                || ((!continued || crate::broken_for("a_model_change_that_was_continued_is_one"))
                    && !crate::broken_for(
                        "a_large_side_request_on_another_model_does_not_hide_a_move",
                    )
                    && self.returns_to(row, &last.model, item.index)))
        {
            // The conversation went on without it, on the model it was on.
            return (lost(Cause::NotKnown), false);
        }
        let age = if lives_on {
            Age::Alive
        } else {
            age(row, last, before.lives)
        };
        let verdict = match age {
            Age::Expired => lost(Cause::Idle),
            Age::NotKnown => lost(Cause::NotKnown),
            Age::Alive if last.account != row.account => lost(Cause::AccountChanged),
            // The cache it did not read was still good, so nothing was rebuilt.
            Age::Alive if lives_on => lost(Cause::NotKnown),
            Age::Alive if !same_model => lost(Cause::ModelChanged),
            Age::Alive
                if row.prompt() * 10 < last.prompt() * 9
                    && !crate::broken_for("a_compaction_to_more_than_half_is_one") =>
            {
                whole(Cause::Compacted)
            }
            Age::Alive => lost(Cause::PromptChanged),
        };
        (verdict, true)
    }

    /// Whether a row that continues `chain` is the conversation, and not a side request going on.
    fn carries_on(&self, item: &Linked, chain: u64, current: &Current) -> bool {
        let row = &item.row;
        if current.by_model.get(&row.model) == Some(&chain) {
            return true;
        }
        self.chains.get(&current.newest).is_none_or(|newest| {
            let last = &newest.row;
            row.prompt() * 2 >= last.prompt()
                && (last.model == row.model || !self.returns_to(row, &last.model, item.index))
        })
    }

    /// The verdict on a row and whether it is its conversation's own.
    fn verdict(&self, item: &Linked) -> (Option<Verdict>, bool) {
        let row = &item.row;
        let current = row.named().and_then(|key| self.current.get(&key));
        let (chain, before) = match item.link {
            Link::None => {
                let verdict = row.session.is_none().then(|| Verdict {
                    cause: Cause::NotKnown,
                    tokens: row.written(),
                });
                return (verdict, false);
            }
            Link::Continues(chain) => (Some(chain), self.chains.get(&chain)),
            Link::Opens(_) => (
                None,
                current.and_then(|current| self.compared_with(row, current)),
            ),
        };
        let Some(before) = before else {
            // Whether an unnamed row of this session came earlier; `None` for a new session.
            let seen = row
                .session
                .and_then(|session| self.sessions.get(&session))
                .map(|(unnamed, _)| *unnamed);
            let cause = match (seen, row.conversation) {
                (None, _) | (Some(false), Some(_)) => Cause::Start,
                _ => Cause::NotKnown,
            };
            let tokens = row.written();
            return (Some(Verdict { cause, tokens }), true);
        };
        let (verdict, itself) = self.judge(item, before);
        let itself = itself
            && chain
                .zip(current)
                .is_none_or(|(chain, current)| self.carries_on(item, chain, current));
        (Some(verdict), itself)
    }

    /// Count a row and file it under its conversation: the named one, or the chain it continues.
    fn file(&mut self, item: Linked) {
        let cost = item.row.cost();
        let (verdict, itself) = self.verdict(&item);
        let Linked { index, row, link } = item;
        if row.counted {
            self.count(&row, cost.as_ref());
            if let Some(verdict) = verdict.filter(|v| v.tokens >= MIN_REBUILD_TOKENS) {
                self.count_write(&row, &verdict);
            }
        }

        let Some(session) = row.session else {
            return;
        };
        let seen = self.sessions.entry(session).or_insert((false, row.at_ms));
        *seen = (seen.0 || row.conversation.is_none(), row.at_ms);

        let chain = link.chain();
        let known = row
            .named()
            .and_then(|key| self.current.get(&key))
            .map(|current| current.newest)
            .or(chain)
            .and_then(|chain| self.chains.get(&chain))
            .map(|chain| chain.talk);
        let talk = match (known, chain) {
            (Some(talk), _) => talk,
            // A request that cached nothing and names no conversation belongs to none.
            (None, None) => return,
            (None, Some(_)) => {
                self.next_talk += 1;
                self.next_talk
            }
        };
        let entry = self.talks.entry(talk).or_insert_with(|| Talk {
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
        entry.conversation = entry.conversation.or(row.conversation);
        if row.counted {
            entry.requests += 1;
            match &cost {
                Some(cost) => entry.cost += cost.total(),
                None => entry.unpriced += 1,
            }
            if itself && chain.is_some() {
                if entry.now.is_none() {
                    entry.first = row.prompt();
                }
                entry.largest = entry.largest.max(row.prompt());
                entry.now = Some(row.clone());
            }
        }

        let Some(chain) = chain else {
            return;
        };
        let before = self.chains.get(&chain);
        let lives = before
            .map_or_else(Lives::default, |before| before.lives)
            .and(&row);
        if itself {
            // Also from a row before the period: the cache lives as long either way.
            entry.one_hour = lives.one_hour().or(entry.one_hour);
            if let Some(key) = row.named() {
                let current = self.current.entry(key).or_insert_with(|| Current {
                    newest: chain,
                    by_model: HashMap::new(),
                });
                current.newest = chain;
                current.by_model.insert(Rc::clone(&row.model), chain);
            }
        } else if before.is_some_and(|before| row.prompt() * 2 < before.row.prompt()) {
            // A side request that read the start of the conversation is not its newest state.
            return;
        }
        self.chains.insert(
            chain,
            Chain {
                number: chain,
                talk,
                lives,
                row,
                index,
            },
        );
    }

    /// Add a counted row to the totals.
    fn count(&mut self, row: &Row, cost: Option<&Parts>) {
        let totals = &mut self.totals;
        totals.requests += 1;
        totals.unpriced += u64::from(cost.is_none());
        totals.showing += u64::from(row.shows_writes);
        totals.naming += u64::from(row.shows_writes && row.conversation.is_some());
        let band = &mut totals.bands[SizeBand::of(row.prompt()) as usize];
        band.0 += 1;
        if let Some(cost) = cost {
            totals.spend.add(cost);
            band.1 += cost.total();
        }
    }

    /// Add a large write to its cause and to the list.
    fn count_write(&mut self, row: &Row, verdict: &Verdict) {
        let &Verdict { cause, tokens } = verdict;
        let price = row.rebuild_price(tokens);
        let total = &mut self.totals.causes[cause as usize];
        total.count += 1;
        total.tokens += tokens;
        total.cost += price.unwrap_or(0);
        total.unpriced += u64::from(price.is_none());
        self.large_writes.push(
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
        );
    }

    /// Drop what no later row can be compared with.
    fn forget(&mut self, now_ms: i64) {
        let recent = |at_ms: i64, days: u32| now_ms - at_ms < i64::from(days) * DAY_MS;
        // The rows still to be filed are at most a day old, and no cache lives that long.
        self.ends.retain(|_, end| recent(end.used.at_ms, 2));
        self.newest
            .retain(|_, newest| recent(newest.at_ms, CONTEXT_DAYS));
        self.large
            .retain(|_, last| recent(last.at_ms, CONTEXT_DAYS));
        self.sessions
            .retain(|_, (_, at_ms)| recent(*at_ms, CONTEXT_DAYS));
        let newest = &self.newest;
        self.chains.retain(|chain, _| newest.contains_key(chain));
        self.chains_of.retain(|_, chains| {
            chains.retain(|chain| newest.contains_key(chain));
            !chains.is_empty()
        });
        self.current.retain(|_, current| {
            current
                .by_model
                .retain(|_, chain| newest.contains_key(chain));
            newest.contains_key(&current.newest)
        });
        let live: HashSet<u64> = self.chains.values().map(|chain| chain.talk).collect();
        let talks = std::mem::take(&mut self.talks);
        for (number, talk) in talks {
            if live.contains(&number) {
                self.talks.insert(number, talk);
            } else {
                self.close(&talk);
            }
        }
        self.conversations.trim();
        self.large_writes.trim();
    }

    /// List a conversation nothing can be added to.
    fn close(&mut self, talk: &Talk) {
        if let Some(listed) = conversation(talk) {
            self.conversations.push(talk.cost, listed);
        }
    }

    /// How many entries are held.
    #[cfg(test)]
    pub fn held(&self) -> usize {
        self.ends.len()
            + self.chains_of.values().map(Vec::len).sum::<usize>()
            + self.newest.len()
            + self.large.len()
            + self.pending.len()
            + self.chains.len()
            + self
                .current
                .values()
                .map(|current| current.by_model.len())
                .sum::<usize>()
            + self.sessions.len()
            + self.talks.len()
            + self.conversations.items.len()
            + self.large_writes.items.len()
    }

    /// File what is left and work out the report.
    pub fn finish(mut self) -> Report {
        for item in std::mem::take(&mut self.pending) {
            self.file(item);
        }
        for talk in std::mem::take(&mut self.talks).into_values() {
            self.close(&talk);
        }
        let Totals {
            spend,
            requests,
            unpriced,
            showing,
            naming,
            bands,
            causes,
        } = self.totals;
        Report {
            requests,
            unpriced_requests: unpriced,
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
                    let total = causes[cause as usize];
                    let known = showing > 0 && (naming > 0 || !cause.needs_conversation());
                    CauseRow {
                        cause,
                        count: known.then_some(total.count),
                        tokens: known.then_some(total.tokens),
                        cost_usd: known.then(|| usd(total.cost)),
                        unpriced: total.unpriced,
                    }
                })
                .collect(),
            requests_showing_writes: showing,
            requests_naming_conversation: naming,
            conversations_total: self.conversations.total,
            large_writes_total: self.large_writes.total,
            conversations: self.conversations.into_items(),
            large_writes: self.large_writes.into_items(),
        }
    }
}

/// One conversation as reported, or `None` when none of its own requests is in the period.
fn conversation(talk: &Talk) -> Option<Conversation> {
    let last = talk.now.as_ref()?;
    let size = last.prompt();
    let at = |rate: f64| usd(nanos(size, rate));
    let known = last.rates.zip(talk.one_hour);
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
                talk.conversation == Some(0)
                    || crate::broken_for("a_run_without_a_conversation_gets_no_fresh_start_advice")
            })
            .and_then(|(rates, one_hour)| payback_requests(size, &rates, one_hour)),
    })
}

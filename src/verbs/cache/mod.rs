//! `tcr cache`: what the prompt cache cost, which conversations rebuilt it and why, and when
//! starting a fresh conversation is cheaper. Read from the usage ledger, offline, like
//! [`crate::verbs::wrap`], over the same UTC days, so the two totals agree.
//!
//! [`analysis`] does the work and knows nothing of tcr; this file reads the ledger into its
//! rows, prices them with [`crate::base::pricing`] and prints the answer.
//!
//! Causes rest on the ledger's `cv` key, which only requests served since it was added carry.
//! The report says from which day that is, so days without a cause never read as days without
//! a rebuild.

pub mod analysis;

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::rc::Rc;

use serde::Serialize;
use time::OffsetDateTime;

use self::analysis::{
    Analysis, CONTEXT_DAYS, Conversation, FRESH_START_TOKENS, MIN_REBUILD_TOKENS, Rates, Report,
    Row, SizeBand,
};
use crate::base::pricing::PricingTable;
use crate::records::usage::{self, LedgerLine};
use crate::verbs::wrap;

/// How many conversations and large writes to list. With `--session` every one is listed.
const TOP: usize = 10;

/// The sizes the fresh-start table prices.
const PAYBACK_SIZES: [u64; 4] = [100_000, 200_000, 400_000, 800_000];

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct PaybackRow {
    prompt_tokens: u64,
    after_requests: Option<u64>,
}

/// When a fresh start is cheaper, on the model of the costliest conversation.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct FreshStart {
    model: String,
    assumed_start_tokens: u64,
    rows: Vec<PaybackRow>,
}

/// The whole of `--json`'s output.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct CacheReport {
    days: u32,
    since: String,
    until: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    session: Option<u64>,
    /// The UTC day of the first request read that can show a rebuild and names its
    /// conversation. Before it, or with none, most rebuilds have no known cause.
    causes_known_from: Option<String>,
    fresh_start: Option<FreshStart>,
    malformed_lines: usize,
    #[serde(flatten)]
    report: Report,
}

fn rates(pricing: &PricingTable, line: &LedgerLine) -> Option<Rates> {
    let price = pricing.lookup(line.m.as_deref()?)?;
    Some(Rates {
        input: price.input,
        output: price.output,
        write_5m: price.cache_write_5m,
        write_1h: price.cache_write_1h,
        read: price.cache_read,
    })
}

/// Codex never reports a cache write, so a rebuild there cannot be seen.
const fn shows_writes(line: &LedgerLine) -> bool {
    line.p.is_none()
}

/// Turns ledger lines into rows, and keeps what the days have in common.
struct Reader<'a> {
    pricing: &'a PricingTable,
    /// The name and the org: one name can be two accounts, one per org.
    accounts: HashMap<(String, Option<String>), usize>,
    models: HashSet<Rc<str>>,
    /// When the first request finished that can show a rebuild and names its conversation.
    causes_known: Option<i64>,
}

impl Reader<'_> {
    fn row(&mut self, line: LedgerLine, counted: bool) -> Row {
        let shows_writes = shows_writes(&line);
        if shows_writes && line.cv.is_some() {
            self.causes_known = Some(self.causes_known.map_or(line.t, |first| first.min(line.t)));
        }
        let rates = rates(self.pricing, &line);
        let name = line.m.as_deref().unwrap_or("unknown");
        let known = self.models.get(name).cloned();
        let model = known.unwrap_or_else(|| {
            let new: Rc<str> = Rc::from(name);
            self.models.insert(Rc::clone(&new));
            new
        });
        let next = self.accounts.len();
        Row {
            at_ms: line.t,
            session: line.s,
            conversation: line.cv,
            account: *self.accounts.entry((line.a, line.g)).or_insert(next),
            model,
            input: line.i,
            write_5m: line.c5,
            write_1h: line.c1,
            read: line.r,
            output: line.o,
            rates,
            shows_writes,
            counted,
        }
    }
}

/// Build the report for the `days` UTC days ending at `now_ms`'s own, for every session or for
/// `session` alone.
///
/// The [`CONTEXT_DAYS`] before them are read for what conversations had already cached, so one
/// that began earlier is not taken for a new one. The lines of one day are in memory at a time.
fn build_report(
    dir: &Path,
    days: u32,
    now_ms: i64,
    pricing: &PricingTable,
    session: Option<u64>,
) -> CacheReport {
    let days = days.max(1);
    let today = usage::ledger_date(now_ms);
    let dates = wrap::dates_ending_at(today, days.saturating_add(CONTEXT_DAYS));
    let context = CONTEXT_DAYS as usize;
    let mut malformed_lines = 0;
    let mut reader = Reader {
        pricing,
        accounts: HashMap::new(),
        models: HashSet::new(),
        causes_known: None,
    };
    let mut analysis = Analysis::new(session.is_none().then_some(TOP));
    for (index, date) in dates.iter().enumerate() {
        let (day, malformed) = usage::parse_ledger_day(dir, *date);
        let counted = index >= context;
        if counted {
            malformed_lines += malformed;
        }
        analysis.add_day(
            day.into_iter()
                .filter(|line| session.is_none() || line.s == session)
                .map(|line| reader.row(line, counted))
                .collect(),
        );
    }
    let causes_known_from = reader
        .causes_known
        .map(|at_ms| usage::date_string(usage::ledger_date(at_ms)));
    let report = analysis.finish();

    let fresh_start = report.conversations.iter().find_map(|talk| {
        let price = pricing.lookup(&talk.model)?;
        let rates = Rates {
            input: price.input,
            output: price.output,
            write_5m: price.cache_write_5m,
            write_1h: price.cache_write_1h,
            read: price.cache_read,
        };
        Some(FreshStart {
            model: talk.model.clone(),
            assumed_start_tokens: FRESH_START_TOKENS,
            rows: PAYBACK_SIZES
                .into_iter()
                .map(|prompt_tokens| PaybackRow {
                    prompt_tokens,
                    after_requests: analysis::payback_requests(prompt_tokens, &rates, true),
                })
                .collect(),
        })
    });
    CacheReport {
        days,
        since: usage::date_string(dates[context]),
        until: usage::date_string(today),
        session,
        causes_known_from,
        fresh_start,
        malformed_lines,
        report,
    }
}

fn share(part: f64, whole: f64) -> String {
    if whole > 0.0 {
        format!("{:.0}%", part / whole * 100.0)
    } else {
        "n/a".to_string()
    }
}

/// `219386` as `219k`.
fn size(tokens: u64) -> String {
    format!("{}k", (tokens + 500) / 1000)
}

fn money(usd: Option<f64>) -> String {
    usd.map_or_else(|| "n/a".to_string(), |usd| format!("${usd:.2}"))
}

/// A cost that leaves out requests no price covers, which says so and never prints a zero
/// nobody measured.
fn cost(usd: f64, unpriced: u64, requests: u64) -> String {
    if unpriced == 0 {
        format!("${usd:.2}")
    } else if unpriced == requests {
        "n/a (no price)".to_string()
    } else {
        format!("${usd:.2} (+{unpriced} unpriced)")
    }
}

/// Which conversation of its session: `main`, `agent 1a2b3c4d`, or `?` when no row said.
fn speaker(conversation: Option<u32>) -> String {
    match conversation {
        None => "?".to_string(),
        Some(0) => "main".to_string(),
        Some(agent) => format!("agent {agent:08x}"),
    }
}

fn minute(at_ms: i64) -> String {
    let at =
        OffsetDateTime::from_unix_timestamp(at_ms / 1000).unwrap_or(OffsetDateTime::UNIX_EPOCH);
    format!(
        "{} {:02}:{:02}",
        usage::date_string(at.date()),
        at.hour(),
        at.minute()
    )
}

const fn band_words(band: SizeBand) -> &'static str {
    match band {
        SizeBand::To100k => "up to 100k tokens",
        SizeBand::To200k => "100k to 200k",
        SizeBand::Over200k => "over 200k",
    }
}

/// What the reader must know before reading a cause, or `None` when every request in the
/// period could be told apart.
fn causes_note(report: &CacheReport) -> Option<String> {
    let named = report.report.requests_naming_conversation;
    let all = report.report.requests_showing_writes;
    if named == all {
        return None;
    }
    let why = "A session's subagents share its number, so without that a rebuild cannot be told \
               from a new conversation, and it is listed as \"not known\".";
    Some(match &report.causes_known_from {
        None => format!(
            "Causes are not known for this period: no request in it names its conversation. tcr \
             records that from the day this version serves requests, when the client names it. \
             {why} This does not mean there were no rebuilds."
        ),
        Some(day) => format!(
            "Causes are known only from {day} (UTC), the first day a request names its \
             conversation; {named} of the {all} requests here do. The first five rows look only at \
             those {named}, and their shares are of all spend. {why} This does not mean there \
             were no rebuilds before it."
        ),
    })
}

/// What no cause can say, because the client never reports it.
fn codex_note(report: &CacheReport) -> Option<String> {
    let all = report.report.requests;
    let codex = all - report.report.requests_showing_writes;
    (codex > 0).then(|| {
        format!(
            "{codex} of the {all} requests are Codex's, which never reports a cache write: its \
             rebuilds cannot be seen here."
        )
    })
}

fn push_conversation(out: &mut String, talk: &Conversation) {
    out.push_str(&format!(
        "  session {} {} {}\n    requests={} cost={} size: first {}, largest {}, now {}\n",
        talk.session,
        speaker(talk.conversation),
        talk.model,
        talk.requests,
        cost(talk.cost_usd, talk.unpriced_requests, talk.requests),
        size(talk.first_tokens),
        size(talk.largest_tokens),
        size(talk.now_tokens),
    ));
    out.push_str(&format!(
        "    one more request={} (cache expired: {}){}\n",
        talk.next_request_usd
            .map_or_else(|| "n/a".to_string(), |usd| format!("${usd:.3}")),
        money(talk.next_request_cold_usd),
        talk.fresh_start_pays_after
            .map_or_else(String::new, |n| format!(
                "; a fresh start (from {}) pays back after {n} request(s)",
                size(FRESH_START_TOKENS)
            )),
    ));
}

fn render_text(report: &CacheReport) -> String {
    let inner = &report.report;
    let mut out = format!(
        "tcr cache: last {} day(s), {} to {} (UTC)\n",
        report.days, report.since, report.until
    );
    if let Some(session) = report.session {
        out.push_str(&format!("session {session} only\n"));
    }
    out.push('\n');
    if inner.requests == 0 {
        out.push_str("no requests in this period\n");
        return out;
    }

    let spend = &inner.spend;
    out.push_str(&format!(
        "requests={} cost={} (API list price; a subscription is not billed this)\n\n",
        inner.requests,
        cost(spend.total_usd, inner.unpriced_requests, inner.requests)
    ));
    out.push_str("where the money went:\n");
    for (name, usd) in [
        ("cache writes", spend.cache_writes_usd),
        ("cache reads", spend.cache_reads_usd),
        ("output", spend.output_usd),
        ("fresh input", spend.fresh_input_usd),
    ] {
        out.push_str(&format!(
            "  {name:<18} {:>4}  ${usd:.2}\n",
            share(usd, spend.total_usd)
        ));
    }
    out.push_str("\nby prompt size:\n");
    for band in &inner.by_prompt_size {
        out.push_str(&format!(
            "  {:<18} {:>4}  ${:.2} requests={}\n",
            band_words(band.prompt_size),
            share(band.cost_usd, spend.total_usd),
            band.cost_usd,
            band.requests
        ));
    }

    out.push_str(&format!(
        "\nlarge cache writes by cause ({} tokens or more; the cost is what the writes cost beyond \
         reading as many tokens):\n",
        size(MIN_REBUILD_TOKENS)
    ));
    out.push_str(
        "  A write that only adds new text to a cached conversation is not listed, so the shares do \
         not add up to all\n  cache writes.\n",
    );
    for note in [causes_note(report), codex_note(report)]
        .into_iter()
        .flatten()
    {
        out.push_str(&format!("  {note}\n"));
    }
    for row in &inner.causes {
        let words = row.cause.words();
        out.push_str(&match (row.cost_usd, row.count) {
            (Some(usd), Some(count)) => format!(
                "  {words:<47} {:>4}  {} count={count}\n",
                share(usd, spend.total_usd),
                cost(usd, row.unpriced, count)
            ),
            _ => format!("  {words:<47} not known\n"),
        });
    }
    out.push_str(
        "  The last three rows are an upper bound, not money that could have been saved: they may \
         price a whole write,\n  and a summary or a new conversation's prompt was never cached before.\n",
    );

    out.push_str(&format!(
        "\nconversations by cost ({} of {}):\n",
        inner.conversations.len(),
        inner.conversations_total
    ));
    if inner
        .conversations
        .iter()
        .any(|talk| talk.conversation.is_none())
    {
        out.push_str(
            "  ? marks a run of requests that appear to continue one another, in a session whose \
             requests do not\n  name their conversation. One conversation may be listed as \
             several runs.\n",
        );
    }
    for talk in &inner.conversations {
        push_conversation(&mut out, talk);
    }

    out.push_str(&format!(
        "\nlargest rebuilds and starts ({} of {}, times in UTC):\n",
        inner.large_writes.len(),
        inner.large_writes_total
    ));
    for write in &inner.large_writes {
        out.push_str(&format!(
            "  {} {} tokens={} {} session {} {} {}\n",
            minute(write.at_ms),
            money(write.cost_usd),
            size(write.tokens),
            write.cause.words(),
            write
                .session
                .map_or_else(|| "none".to_string(), |session| session.to_string()),
            speaker(write.conversation),
            write.model
        ));
    }

    if let Some(fresh) = &report.fresh_start {
        out.push_str(&format!(
            "\nwhen a fresh start is cheaper ({}):\n",
            fresh.model
        ));
        for row in &fresh.rows {
            out.push_str(&format!(
                "  at {:<5} after {} request(s)\n",
                size(row.prompt_tokens),
                row.after_requests
                    .map_or_else(|| "no number of".to_string(), |n| n.to_string())
            ));
        }
        out.push_str(&format!(
            "  Assumes the new conversation starts at {} tokens, written to the 1-hour cache once, \
             and that the old\n  one is still cached; once its cache has expired, a fresh start is \
             cheaper at the first request.\n  Leaves out new text and output, the same either \
             way, and the cost of writing a handoff note.\n",
            size(fresh.assumed_start_tokens)
        ));
    }
    if report.malformed_lines > 0 {
        out.push_str(&format!(
            "note: {} malformed ledger line(s) were skipped, not fatal\n",
            report.malformed_lines
        ));
    }
    out
}

/// Print the report, text or `--json`, reading `dir` for the ledger and `config_path` for
/// pricing overrides only.
pub fn print_report(
    dir: &Path,
    config_path: &Path,
    days: u32,
    session: Option<u64>,
    json: bool,
) -> anyhow::Result<()> {
    let pricing = wrap::pricing_table(config_path);
    let report = build_report(dir, days, crate::now_ms(), &pricing, session);
    if json {
        println!("{}", serde_json::to_string_pretty(&report)?);
    } else {
        print!("{}", render_text(&report));
    }
    Ok(())
}

#[cfg(test)]
mod tests;

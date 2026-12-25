//! Fixtures are day files written the way the ledger writes them, with the repo's fake
//! accounts, so each test covers the reading and the analysis together.

use time::macros::date;

use super::analysis::{Cause, payback_requests};
use super::*;

const MINUTE: i64 = 60_000;
/// 2026-09-10 12:00 UTC, inside the reported day.
const NOON: i64 = 1_789_041_600_000;
const ALICE: &str = "alice@example.com";
const BOB: &str = "bob@example.com";
const OPUS: &str = "claude-opus-5-6";
const SONNET: &str = "claude-sonnet-5-6";

#[derive(Clone, Copy)]
struct Line {
    minute: i64,
    account: &'static str,
    model: &'static str,
    session: u64,
    cv: Option<u32>,
    read: u64,
    write: u64,
}

/// A request of session 1's main conversation, on alice and Opus.
const fn main(minute: i64, read: u64, write: u64) -> Line {
    Line {
        minute,
        account: ALICE,
        model: OPUS,
        session: 1,
        cv: Some(0),
        read,
        write,
    }
}

fn json(line: &Line) -> String {
    let cv = line
        .cv
        .map_or_else(String::new, |cv| format!(r#""cv":{cv},"#));
    format!(
        r#"{{"t":{},"a":"{}","m":"{}","s":{},{cv}"i":2,"c5":0,"c1":{},"r":{},"o":100}}"#,
        NOON + line.minute * MINUTE,
        line.account,
        line.model,
        line.session,
        line.write,
        line.read
    )
}

fn write_day(dir: &Path, day: &str, lines: &[String]) {
    std::fs::write(dir.join(format!("{day}.jsonl")), lines.join("\n") + "\n").expect("write a day");
}

fn report(lines: &[Line]) -> CacheReport {
    let dir = tempfile::tempdir().expect("tempdir");
    write_day(
        dir.path(),
        "2026-09-10",
        &lines.iter().map(json).collect::<Vec<_>>(),
    );
    build_report(dir.path(), 1, NOON, &PricingTable::default(), None)
}

/// Every large write in time order.
fn causes(report: &CacheReport) -> Vec<(Cause, u64)> {
    let mut rebuilds: Vec<_> = report.report.rebuilds.iter().collect();
    rebuilds.sort_by_key(|rebuild| rebuild.at_ms);
    rebuilds
        .into_iter()
        .map(|rebuild| (rebuild.cause, rebuild.tokens))
        .collect()
}

#[test]
fn the_fixture_day_is_the_day_it_names() {
    assert_eq!(usage::ledger_date(NOON), date!(2026 - 09 - 10));
}

/// The totals are `tcr wrap`'s for the same days: a priced model with odd token counts, a
/// 5-minute write, an unpriced Codex line, a malformed line and a day outside the period.
#[test]
fn totals_equal_wraps() {
    let dir = tempfile::tempdir().expect("tempdir");
    let line = |t: i64, rest: &str| format!(r#"{{"t":{t},"a":"{ALICE}",{rest}}}"#);
    write_day(
        dir.path(),
        "2026-09-08",
        &[line(
            NOON - 2 * 1440 * MINUTE,
            r#""m":"claude-opus-5-6","s":1,"i":5,"c5":0,"c1":70000,"r":0,"o":9"#,
        )],
    );
    write_day(
        dir.path(),
        "2026-09-09",
        &[line(
            NOON - 1440 * MINUTE,
            r#""m":"claude-haiku-4-5-20251001","s":2,"i":13,"c5":1237,"c1":77,"r":991,"o":31"#,
        )],
    );
    write_day(
        dir.path(),
        "2026-09-10",
        &[
            line(
                NOON,
                r#""m":"claude-opus-5-6","s":1,"cv":0,"i":3,"c5":0,"c1":1111,"r":70000,"o":457"#,
            ),
            line(
                NOON,
                r#""p":"codex","m":"gpt-5.1-codex","s":3,"i":9,"c5":0,"c1":0,"r":7,"o":5"#,
            ),
            line(NOON, r#""m":null,"s":null,"i":9,"c5":0,"c1":0,"r":0,"o":5"#),
            "not json".to_string(),
        ],
    );
    let pricing = PricingTable::default();
    let cache = build_report(dir.path(), 2, NOON, &pricing, None);
    let wrap = wrap::build_report(dir.path(), 2, NOON, &pricing);
    let cents = |usd: f64| (usd * 1e9).round() as u64;
    assert!(wrap.totals.cost_usd > 0.0);
    assert_eq!(cache.report.requests, wrap.totals.requests);
    assert_eq!(
        cents(cache.report.spend.total_usd),
        cents(wrap.totals.cost_usd)
    );
    let bands: f64 = cache.report.by_prompt_size.iter().map(|b| b.cost_usd).sum();
    assert_eq!(cents(bands), cents(wrap.totals.cost_usd));
    assert_eq!(cache.malformed_lines, wrap.malformed_lines);
    assert_eq!(
        (cache.since, cache.until),
        (wrap.since, wrap.until),
        "the same days"
    );
}

/// Two subagents and the main conversation taking turns: each starts once, and nothing is
/// called a rebuild although neighbouring rows differ by 100k tokens.
#[test]
fn interleaved_conversations_are_not_rebuilds() {
    let agent = |cv: u32, minute, read, write| Line {
        cv: Some(cv),
        ..main(minute, read, write)
    };
    let report = report(&[
        main(0, 0, 200_000),
        agent(7, 1, 0, 60_000),
        agent(8, 2, 0, 40_000),
        main(3, 200_000, 1_000),
        agent(7, 4, 60_000, 12_000),
        agent(8, 5, 40_000, 500),
        main(6, 201_000, 1_000),
    ]);
    assert_eq!(
        causes(&report),
        [
            (Cause::Start, 200_000),
            (Cause::Start, 60_000),
            (Cause::Start, 40_000)
        ]
    );
    let mut sizes: Vec<_> = report
        .report
        .conversations
        .iter()
        .map(|talk| (talk.conversation, talk.requests, talk.now_tokens))
        .collect();
    sizes.sort_unstable();
    assert_eq!(
        sizes,
        [
            (Some(0), 3, 202_002),
            (Some(7), 2, 72_002),
            (Some(8), 2, 40_502)
        ]
    );
}

#[test]
fn an_idle_gap_longer_than_the_cache_lives_is_idle() {
    let report_at = |gap| causes(&report(&[main(0, 0, 100_000), main(gap, 0, 101_000)]));
    assert_eq!(report_at(61)[1], (Cause::Idle, 100_000));
    assert_eq!(
        report_at(59)[1],
        (Cause::PromptChanged, 100_000),
        "inside the hour the cache was alive"
    );
}

#[test]
fn a_move_to_another_account_is_named_unless_the_cache_had_expired() {
    let moved = |minute| Line {
        account: BOB,
        ..main(minute, 0, 101_000)
    };
    let cause = |minute| causes(&report(&[main(0, 0, 100_000), moved(minute)]))[1].0;
    assert_eq!(cause(2), Cause::AccountChanged);
    assert_eq!(cause(90), Cause::Idle, "that cache was gone anyway");
}

#[test]
fn a_model_change_is_named_and_a_side_request_on_another_model_is_not_one() {
    let sonnet = |minute, write| Line {
        model: SONNET,
        ..main(minute, 0, write)
    };
    assert_eq!(
        causes(&report(&[main(0, 0, 100_000), sonnet(1, 101_000)]))[1],
        (Cause::ModelChanged, 100_000)
    );
    let side = report(&[
        main(0, 0, 100_000),
        sonnet(1, 15_000),
        main(2, 100_000, 500),
    ]);
    assert_eq!(causes(&side)[1], (Cause::Start, 15_000));
    let talk = &side.report.conversations[0];
    assert_eq!(
        (talk.requests, talk.now_tokens),
        (3, 100_502),
        "the side request is paid for by its conversation and is not its size"
    );
}

#[test]
fn a_prompt_that_shrank_for_good_was_compacted() {
    let report = report(&[
        main(0, 0, 300_000),
        main(1, 0, 40_000),
        main(2, 40_000, 2_000),
        main(3, 10_000, 33_000),
    ]);
    assert_eq!(
        causes(&report),
        [
            (Cause::Start, 300_000),
            (Cause::Compacted, 40_000),
            (Cause::PromptChanged, 32_000)
        ],
        "after a compaction the smaller prompt is the one compared with"
    );
    let talk = &report.report.conversations[0];
    assert_eq!(
        (talk.first_tokens, talk.largest_tokens, talk.now_tokens),
        (300_002, 300_002, 43_002)
    );
}

/// Without `cv`, a request that continues no earlier one may be a new subagent, so no cause
/// is given; one that does is still tied to its conversation by the exact cached length.
#[test]
fn a_line_without_a_conversation_is_never_given_a_cause() {
    let old = |line: Line| Line { cv: None, ..line };
    let report = report(&[
        old(main(0, 0, 100_000)),
        old(main(1, 0, 60_000)),
        old(main(2, 100_000, 12_000)),
        old(main(200, 0, 113_000)),
    ]);
    assert_eq!(
        causes(&report),
        [
            (Cause::Start, 100_000),
            (Cause::NotKnown, 60_000),
            (Cause::NotKnown, 113_000)
        ]
    );
    assert_eq!(report.report.conversations.len(), 3);
    assert_eq!(report.causes_known_from, None);
    let text = render_text(&report);
    assert!(text.contains("no request in it names its conversation"));
    assert!(text.contains("does not mean there were no rebuilds"));
}

/// The first request with a `cv` in a session older than the key continues the conversation it
/// was, and the report names that day.
#[test]
fn a_conversation_carries_over_from_lines_written_before_the_key() {
    let dir = tempfile::tempdir().expect("tempdir");
    let old = Line {
        cv: None,
        ..main(-1440, 0, 100_000)
    };
    write_day(dir.path(), "2026-09-09", &[json(&old)]);
    let day = [
        json(&main(-1430, 100_000, 1_000)),
        json(&main(0, 0, 102_000)),
        json(&Line {
            cv: Some(5),
            ..main(1, 0, 50_000)
        }),
    ];
    write_day(dir.path(), "2026-09-10", &day);
    let report = build_report(dir.path(), 2, NOON, &PricingTable::default(), None);
    assert_eq!(
        causes(&report),
        [
            (Cause::Start, 100_000),
            (Cause::Idle, 101_000),
            (Cause::NotKnown, 50_000)
        ],
        "an agent first seen in such a session may have begun before the key"
    );
    assert_eq!(report.causes_known_from.as_deref(), Some("2026-09-09"));
    let text = render_text(&report);
    assert!(text.contains("known only from 2026-09-09"), "{text}");
    assert!(text.contains("3 of the 4 requests"), "{text}");
}

/// A conversation begun before the period is not a new one, and only the period is counted.
#[test]
fn days_before_the_period_are_context_and_not_counted() {
    let dir = tempfile::tempdir().expect("tempdir");
    write_day(
        dir.path(),
        "2026-09-07",
        &[json(&main(-3 * 1440, 0, 100_000))],
    );
    write_day(dir.path(), "2026-09-10", &[json(&main(0, 0, 100_500))]);
    let report = build_report(dir.path(), 1, NOON, &PricingTable::default(), None);
    assert_eq!(report.report.requests, 1);
    assert_eq!(causes(&report), [(Cause::Idle, 100_000)]);
}

/// A rebuild costs what writing the tokens cost beyond reading them: on Opus 5.6, $8.00 less
/// $0.20 a million.
#[test]
fn a_rebuild_is_priced_at_the_write_rate_less_the_read_rate() {
    let report = report(&[main(0, 0, 1_000_000), main(90, 0, 1_000_000)]);
    let idle = &report.report.causes[Cause::Idle as usize];
    assert_eq!((idle.cause, idle.count), (Cause::Idle, 1));
    assert!((idle.cost_usd - 7.80).abs() < 1e-9, "{}", idle.cost_usd);
}

/// The count is the first at which the fresh conversation is the cheaper one, checked by
/// adding up both ways of going on.
#[test]
fn a_fresh_start_pays_back_at_the_first_cheaper_request() {
    let rates = Rates {
        input: 4.0,
        output: 20.0,
        write_5m: 5.0,
        write_1h: 8.0,
        read: 0.2,
    };
    let fresh = FRESH_START_TOKENS as f64;
    for size in [100_000, 200_000, 400_000] {
        let n = payback_requests(size, &rates, true).expect("a larger prompt pays back");
        let stay = |n: u64| n as f64 * size as f64 * rates.read;
        let start = |n: u64| fresh * rates.write_1h + (n - 1) as f64 * fresh * rates.read;
        assert!(start(n) < stay(n), "{size} at {n}");
        assert!(n == 1 || start(n - 1) >= stay(n - 1), "{size} at {n} - 1");
    }
    assert_eq!(payback_requests(200_000, &rates, true), Some(7));
    assert_eq!(payback_requests(FRESH_START_TOKENS, &rates, true), None);
}

#[test]
fn one_session_lists_all_of_its_own_and_nothing_else() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut lines: Vec<String> = (0..15)
        .map(|cv| {
            json(&Line {
                cv: Some(cv),
                ..main(i64::from(cv), 0, 50_000)
            })
        })
        .collect();
    lines.push(json(&Line {
        session: 2,
        ..main(0, 0, 90_000)
    }));
    write_day(dir.path(), "2026-09-10", &lines);
    let build = |session| build_report(dir.path(), 1, NOON, &PricingTable::default(), session);
    let one = build(Some(1));
    assert_eq!(one.report.requests, 15);
    assert_eq!(one.report.conversations.len(), 15);
    assert_eq!(one.report.rebuilds.len(), 15);
    let all = build(None);
    assert_eq!(all.report.requests, 16);
    assert_eq!(all.report.conversations.len(), TOP);
    assert_eq!(all.conversations_total, 16);
    assert_eq!(
        causes_note(&all),
        None,
        "every request names its conversation"
    );
}

/// Traffic no price covers is counted and never shown as a zero cost.
#[test]
fn unpriced_requests_are_not_shown_as_free() {
    let report = report(&[Line {
        model: "gpt-5.1-codex",
        ..main(0, 0, 50_000)
    }]);
    assert_eq!(report.report.unpriced_requests, 1);
    let text = render_text(&report);
    assert!(text.contains("requests=1 cost=n/a (no price)"), "{text}");
}

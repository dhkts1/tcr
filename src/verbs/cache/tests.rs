//! Fixtures are day files written the way the ledger writes them, with the repo's fake
//! accounts, so each test covers the reading and the analysis together.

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
    /// Written to the 5-minute cache; `write` is the 1-hour one.
    short: u64,
    output: u64,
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
        short: 0,
        output: 100,
    }
}

fn json(line: &Line) -> String {
    let cv = line
        .cv
        .map_or_else(String::new, |cv| format!(r#""cv":{cv},"#));
    format!(
        r#"{{"t":{},"a":"{}","m":"{}","s":{},{cv}"i":2,"c5":{},"c1":{},"r":{},"o":{}}}"#,
        NOON + line.minute * MINUTE,
        line.account,
        line.model,
        line.session,
        line.short,
        line.write,
        line.read,
        line.output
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
    let mut writes: Vec<_> = report.report.large_writes.iter().collect();
    writes.sort_by_key(|write| write.at_ms);
    writes
        .into_iter()
        .map(|write| (write.cause, write.tokens))
        .collect()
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
        // Large enough to be listed, were it not tied to the line before it.
        json(&main(-1430, 100_000, 12_000)),
        json(&main(0, 0, 113_000)),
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
            (Cause::Idle, 112_000),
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
    assert_eq!((idle.cause, idle.count), (Cause::Idle, Some(1)));
    let cost = idle.cost_usd.expect("a named rebuild has a cost");
    assert!((cost - 7.80).abs() < 1e-9, "{cost}");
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
    assert_eq!(one.report.large_writes.len(), 15);
    let all = build(None);
    assert_eq!(all.report.requests, 16);
    assert_eq!(all.report.conversations.len(), TOP);
    assert_eq!(all.report.conversations_total, 16);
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

/// A cause nothing could have shown is "not known", in the text and in the JSON. A zero there
/// would read as a measurement. A Codex line names its conversation and can show no rebuild,
/// so it does not count as one that could.
#[test]
fn a_cause_nothing_could_show_is_not_a_zero() {
    let dir = tempfile::tempdir().expect("tempdir");
    let old = Line {
        cv: None,
        ..main(0, 0, 100_000)
    };
    let codex = format!(
        r#"{{"t":{NOON},"a":"{BOB}","p":"codex","m":"gpt-5.1-codex","s":3,"cv":0,"i":9,"c5":0,"c1":0,"r":7,"o":5}}"#
    );
    write_day(dir.path(), "2026-09-10", &[json(&old), codex]);
    let report = build_report(dir.path(), 1, NOON, &PricingTable::default(), None);
    let value = serde_json::to_value(&report).expect("json");
    let counts: Vec<Option<u64>> = value["causes"]
        .as_array()
        .expect("the causes")
        .iter()
        .map(|row| row["count"].as_u64())
        .collect();
    assert_eq!(counts, [None, None, None, None, None, Some(1), Some(0)]);
    assert!(value["causes"][0]["costUsd"].is_null());
    assert_eq!(
        report.causes_known_from, None,
        "a Codex line shows no cause"
    );
    let text = render_text(&report);
    let idle = text
        .lines()
        .find(|line| line.contains("idle longer"))
        .expect("the idle row");
    assert!(idle.ends_with("  not known"), "{idle}");
    assert!(text.contains("1 of the 2 requests are Codex's"), "{text}");
}

/// Once some requests name their conversation, the table says how many it looked at, and the
/// row for the rest does not pass for waste.
#[test]
fn a_partly_named_period_says_how_many_requests_the_causes_cover() {
    let report = report(&[
        main(0, 0, 100_000),
        Line {
            session: 2,
            cv: None,
            ..main(1, 0, 100_000)
        },
    ]);
    assert_eq!(report.report.causes[Cause::Idle as usize].count, Some(0));
    let text = render_text(&report);
    assert!(text.contains("1 of the 2 requests here do"), "{text}");
    assert!(text.contains("look only at those 1"), "{text}");
    assert!(
        text.contains("not known (a new conversation or a rebuild)"),
        "{text}"
    );
    assert!(text.contains("an upper bound, not money"), "{text}");
}

/// A small request on another model finishing first on the new account must not become the
/// conversation, or the real rebuild behind it reads as a normal start.
#[test]
fn a_side_request_does_not_hide_a_move_to_another_account() {
    let on_bob = |line: Line| Line {
        account: BOB,
        ..line
    };
    let side = Line {
        model: SONNET,
        ..main(1, 0, 5_000)
    };
    let moved = report(&[
        main(0, 0, 200_000),
        on_bob(side),
        on_bob(main(2, 0, 202_000)),
    ]);
    assert_eq!(causes(&moved)[1..], [(Cause::AccountChanged, 200_000)]);
}

/// Nor may one just before an idle spell, or the rebuild is priced at the side request's size.
#[test]
fn a_side_request_does_not_shrink_an_idle_rebuild() {
    let side = Line {
        model: SONNET,
        ..main(1, 0, 15_000)
    };
    let idle = report(&[main(0, 0, 200_000), side, main(90, 0, 201_000)]);
    assert_eq!(
        causes(&idle)[1..],
        [(Cause::NotKnown, 15_000), (Cause::Idle, 200_000)]
    );
}

/// The small request is the conversation after all once a later one continues it.
#[test]
fn a_smaller_prompt_on_another_model_takes_over_when_it_is_continued() {
    let sonnet = |minute, read, write| Line {
        model: SONNET,
        ..main(minute, read, write)
    };
    let report = report(&[
        main(0, 0, 200_000),
        sonnet(1, 0, 40_000),
        sonnet(2, 40_000, 2_000),
        sonnet(90, 0, 43_000),
    ]);
    assert_eq!(causes(&report)[2], (Cause::Idle, 42_000));
    assert_eq!(report.report.conversations[0].now_tokens, 43_002);
}

/// The cause of the second of two requests on a 5-minute cache, each given as the minute it
/// finished and its output tokens.
fn five_minute_cause(first: (i64, u64), second: (i64, u64)) -> Cause {
    let short = |(minute, output), write| Line {
        short: write,
        output,
        ..main(minute, 0, 0)
    };
    causes(&report(&[short(first, 100_000), short(second, 101_000)]))[1].0
}

#[test]
fn a_five_minute_cache_is_judged_by_five_minutes() {
    assert_eq!(five_minute_cause((0, 100), (2, 100)), Cause::PromptChanged);
    assert_eq!(five_minute_cause((0, 100), (6, 100)), Cause::Idle);
}

/// A cache lives from the start of the request that used it, and a line says when a request
/// finished. The first ran for minutes, so its cache may have died within a 3-minute gap.
#[test]
fn a_cache_that_may_have_died_during_a_long_answer_is_not_called_alive() {
    assert_eq!(five_minute_cause((0, 4_000), (3, 100)), Cause::NotKnown);
}

/// The other direction: the second ran for minutes, so it may have started in time.
#[test]
fn a_long_answer_that_may_have_started_in_time_is_not_called_idle() {
    assert_eq!(five_minute_cause((0, 100), (6, 3_000)), Cause::NotKnown);
}

/// One 5-minute write in a 1-hour conversation, as a web search makes, does not make its cache
/// a 5-minute one.
#[test]
fn a_conversation_with_both_lifetimes_is_idle_only_after_the_longer() {
    let cause = |minute| {
        let search = Line {
            short: 2_000,
            ..main(1, 100_000, 0)
        };
        causes(&report(&[
            main(0, 0, 100_000),
            search,
            main(minute, 0, 103_000),
        ]))[1]
            .0
    };
    assert_eq!(cause(3), Cause::PromptChanged);
    assert_eq!(cause(21), Cause::NotKnown);
    assert_eq!(cause(90), Cause::Idle);
}

/// Reading only an early part of what was cached is judged by the gap too: the shared start of
/// a prompt can outlive the rest of it.
#[test]
fn a_partly_read_cache_is_idle_when_the_gap_is_longer_than_it_lives() {
    let back_to_start = |minute| {
        causes(&report(&[
            main(0, 0, 50_000),
            main(1, 50_000, 50_000),
            main(minute, 50_000, 51_000),
        ]))[1]
    };
    assert_eq!(back_to_start(3), (Cause::PromptChanged, 50_000));
    assert_eq!(back_to_start(100), (Cause::Idle, 50_000));
}

/// The main conversation and a subagent, each 200k on the 1-hour cache, which wrote before the
/// period and only read within it.
fn read_only_period() -> CacheReport {
    let dir = tempfile::tempdir().expect("tempdir");
    let agent = |line: Line| Line {
        cv: Some(7),
        ..line
    };
    let before = [
        json(&main(-725, 0, 200_000)),
        json(&agent(main(-724, 0, 200_000))),
    ];
    write_day(dir.path(), "2026-09-09", &before);
    let day = [
        json(&main(-700, 200_000, 0)),
        json(&agent(main(-699, 200_000, 0))),
    ];
    write_day(dir.path(), "2026-09-10", &day);
    build_report(dir.path(), 1, NOON, &PricingTable::default(), None)
}

/// A conversation that wrote nothing in the period is priced at the lifetime its earlier lines
/// gave: 200k at $8.00 a million, not at the 5-minute $5.00.
#[test]
fn a_conversation_that_only_read_is_priced_at_its_known_lifetime() {
    let report = read_only_period();
    for talk in &report.report.conversations {
        let cold = talk.next_request_cold_usd.expect("the lifetime is known");
        assert!((cold - 1.60).abs() < 0.001, "{cold}");
    }
}

/// The advice names the size it assumes, and nobody can start a subagent afresh.
#[test]
fn fresh_start_advice_names_its_assumption_and_skips_subagents() {
    let report = read_only_period();
    let mut advice: Vec<_> = report
        .report
        .conversations
        .iter()
        .map(|talk| (talk.conversation, talk.fresh_start_pays_after))
        .collect();
    advice.sort_unstable();
    assert_eq!(advice, [(Some(0), Some(7)), (Some(7), None)]);
    let text = render_text(&report);
    let line = "; a fresh start (from 30k) pays back after 7 request(s)";
    assert_eq!(text.matches(line).count(), 1, "{text}");
}

/// A summary often leaves half of a prompt or more, and the shared start of it is still read.
#[test]
fn a_compaction_to_more_than_half_is_one() {
    let report = report(&[main(0, 0, 314_000), main(1, 32_000, 142_000)]);
    assert_eq!(causes(&report)[1], (Cause::Compacted, 142_000));
}

/// A large request on another model finishing first is not the conversation changing its model,
/// and does not hide the account move behind it.
#[test]
fn a_large_side_request_on_another_model_does_not_hide_a_move() {
    let fable = |line: Line| Line {
        model: "claude-fable-5-2",
        ..line
    };
    let report = report(&[
        fable(main(0, 0, 595_000)),
        main(1, 0, 322_000),
        Line {
            account: BOB,
            ..fable(main(2, 0, 586_000))
        },
    ]);
    assert_eq!(
        causes(&report)[1..],
        [(Cause::NotKnown, 322_000), (Cause::AccountChanged, 586_000)]
    );
}

/// The same for a small one on the conversation's own model.
#[test]
fn a_small_side_request_on_the_same_model_does_not_hide_a_move() {
    let on_bob = |line: Line| Line {
        account: BOB,
        ..line
    };
    let report = report(&[
        main(0, 0, 200_000),
        on_bob(main(1, 0, 15_000)),
        on_bob(main(2, 0, 201_000)),
    ]);
    assert_eq!(
        causes(&report)[1..],
        [(Cause::NotKnown, 15_000), (Cause::AccountChanged, 200_000)]
    );
}

/// A conversation that went on after changing its model did change it, although the old model
/// was used again hours later.
#[test]
fn a_model_change_that_was_continued_is_one() {
    let sonnet = |minute, read, write| Line {
        model: SONNET,
        ..main(minute, read, write)
    };
    let report = report(&[
        main(0, 0, 300_000),
        sonnet(2, 0, 311_000),
        sonnet(3, 311_000, 1_000),
        main(300, 0, 40_000),
    ]);
    assert_eq!(causes(&report)[1], (Cause::ModelChanged, 300_000));
}

/// The size and the model the advice is worked out from are the conversation's own.
#[test]
fn the_size_now_is_not_the_last_side_requests() {
    let report = report(&[
        main(0, 0, 200_000),
        main(1, 0, 15_000),
        Line {
            model: SONNET,
            ..main(2, 0, 16_000)
        },
    ]);
    let talk = &report.report.conversations[0];
    assert_eq!((talk.model.as_str(), talk.now_tokens), (OPUS, 200_002));
}

/// A run that does not say what it is may be a subagent.
#[test]
fn a_run_without_a_conversation_gets_no_fresh_start_advice() {
    let report = report(&[Line {
        cv: None,
        ..main(0, 0, 200_000)
    }]);
    let talk = &report.report.conversations[0];
    assert!(talk.next_request_cold_usd.is_some(), "the rest is known");
    assert_eq!(talk.fresh_start_pays_after, None);
}

/// What is held depends on how busy the days are and not on how many there were, and what was
/// dropped is still counted.
#[test]
fn a_longer_period_needs_no_more_memory() {
    const PER_DAY: u64 = 12;
    let row = |day: i64, talk: u64, turn: u64| Row {
        at_ms: NOON + day * 1440 * MINUTE + turn as i64 * MINUTE,
        session: Some(day as u64 * PER_DAY + talk),
        conversation: Some(0),
        account: 0,
        model: Rc::from(OPUS),
        input: 2,
        write_5m: 0,
        write_1h: 20_000,
        read: turn * 20_000,
        output: 100,
        rates: None,
        shows_writes: true,
        counted: true,
    };
    let mut analysis = Analysis::new(Some(TOP));
    let mut held = Vec::new();
    for day in 0..60 {
        let rows = (0..PER_DAY).flat_map(|talk| (0..3).map(move |turn| row(day, talk, turn)));
        analysis.add_day(rows.collect());
        held.push(analysis.held());
    }
    assert_eq!(held[59], held[20], "{held:?}");
    let report = analysis.finish();
    assert_eq!(report.requests, 60 * PER_DAY * 3);
    assert_eq!(report.conversations_total as u64, 60 * PER_DAY);
    assert_eq!(report.large_writes_total as u64, 60 * PER_DAY);
    assert_eq!(report.large_writes.len(), TOP);
}

/// Even one that took a second turn: the next request is compared with the last on its model.
#[test]
fn a_side_conversation_on_another_model_does_not_hide_a_move() {
    let sonnet = |minute, read, write| Line {
        model: SONNET,
        ..main(minute, read, write)
    };
    let report = report(&[
        main(0, 0, 595_000),
        sonnet(1, 0, 322_000),
        sonnet(2, 322_000, 1_000),
        Line {
            account: BOB,
            ..main(3, 0, 586_000)
        },
    ]);
    assert_eq!(causes(&report)[2], (Cause::AccountChanged, 586_000));
}

/// The second cause when a 300k conversation goes on from a much smaller prompt, which a third
/// request then continues.
fn shrunk_cause(minute: i64, account: &'static str) -> (Cause, u64) {
    let on = |line: Line| Line { account, ..line };
    causes(&report(&[
        main(0, 0, 300_000),
        on(main(minute, 0, 120_000)),
        on(main(minute + 1, 120_000, 500)),
    ]))[1]
}

/// The cache was gone before the prompt shrank to under half of it.
#[test]
fn a_much_smaller_prompt_after_a_long_silence_is_idle() {
    assert_eq!(shrunk_cause(180, ALICE), (Cause::Idle, 120_000));
}

#[test]
fn a_much_smaller_prompt_on_another_account_is_a_move() {
    assert_eq!(shrunk_cause(2, BOB), (Cause::AccountChanged, 120_000));
}

/// A request late on the day does not make tcr forget what one early on it goes on from.
#[test]
fn a_conversation_silent_for_less_than_seven_days_is_remembered() {
    let dir = tempfile::tempdir().expect("tempdir");
    let began = main(-7 * 1440 + 660, 0, 100_000);
    write_day(dir.path(), "2026-09-03", &[json(&began)]);
    let late = Line {
        session: 2,
        ..main(700, 0, 50_000)
    };
    let day = [json(&main(-700, 0, 101_000)), json(&late)];
    write_day(dir.path(), "2026-09-10", &day);
    let report = build_report(dir.path(), 1, NOON, &PricingTable::default(), None);
    assert_eq!(causes(&report)[0], (Cause::Idle, 100_000));
}

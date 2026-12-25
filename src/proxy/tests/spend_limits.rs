//! The daily spending limits (`spendLimits`) on live traffic: what a refused session sees, which
//! conversations keep their account, and what a restart or an edit of the config changes.
//!
//! Every turn the stub upstream answers costs exactly $2.00 at list price.

use super::*;
use crate::base::config::{DailyUsd, SpendLimits};
use crate::records::probe::{Usage, UsageBucket, WindowReading};
use std::path::{Path, PathBuf};

const SESSION_REFUSED: &str = "tcr: this session reached its daily spending limit: $4.00 of $3.00 \
     today. Raise spendLimits.sessionDailyUsd in the tcr config to go on; no restart is needed.";

fn no_account_words(gates: &str) -> String {
    format!(
        "tcr: no account can take this request: {gates}. Raise spendLimits in the tcr config to \
         go on; no restart is needed. The count starts again at midnight on the machine tcr runs \
         on."
    )
}

/// One turn's answer: a million input tokens on `claude-sonnet-5`.
fn two_dollar_turn() -> String {
    stub::reply(
        "200 OK",
        "application/json",
        r#"{"usage":{"input_tokens":1000000,"output_tokens":0}}"#,
    )
}

fn usd(amount: f64) -> DailyUsd {
    DailyUsd::try_from(amount).expect("a valid limit")
}

fn session_limit(amount: f64) -> SpendLimits {
    SpendLimits {
        session_daily_usd: Some(usd(amount)),
        ..SpendLimits::default()
    }
}

fn account_limit(amount: f64, hard: bool) -> SpendLimits {
    SpendLimits {
        account_daily_usd: Some(usd(amount)),
        hard,
        ..SpendLimits::default()
    }
}

/// A fleet under `limits` whose upstream answers every request with [`two_dollar_turn`], and
/// the count of requests that upstream was sent.
async fn limited_fleet(
    names: &[&str],
    limits: SpendLimits,
) -> (Arc<Manager>, Arc<std::sync::atomic::AtomicUsize>) {
    let (upstream, sends) = spawn_counted_upstream(vec![Some(two_dollar_turn())]).await;
    let manager = fleet_configured(upstream, names, |config| {
        config.spend_limits = limits.into();
    });
    (manager, sends)
}

/// One request of session `user` on `path`, as a real client session sends it.
async fn ask(
    manager: &Arc<Manager>,
    path: &str,
    user: &str,
    headers: &[(&str, &str)],
) -> (StatusCode, HeaderMap, String) {
    use tower::ServiceExt as _;
    let mut builder = Request::builder()
        .method(Method::POST)
        .uri(path)
        .header("content-type", "application/json");
    for (name, value) in headers {
        builder = builder.header(*name, *value);
    }
    let mut req = builder
        .body(Body::from(thinking_turn_body(user, &[])))
        .expect("build request");
    req.extensions_mut().insert(ClientAddr(loopback_peer()));
    req.extensions_mut().insert(SessionKey(1));
    let response = app(Arc::clone(manager))
        .oneshot(req)
        .await
        .expect("router response");
    let (status, headers) = (response.status(), response.headers().clone());
    (status, headers, body_text(response).await)
}

async fn turn(manager: &Arc<Manager>, user: &str) -> (StatusCode, HeaderMap, String) {
    ask(manager, "/v1/messages", user, &[]).await
}

/// A turn that must be served.
async fn served_turn(manager: &Arc<Manager>, user: &str) {
    let (status, _, body) = turn(manager, user).await;
    assert_eq!(status, StatusCode::OK, "{user}: {body}");
}

/// How many requests each account served, in rotation order.
fn served(manager: &Manager) -> Vec<u64> {
    manager
        .snapshot(OffsetDateTime::now_utc())
        .accounts
        .iter()
        .map(|account| account.requests)
        .collect()
}

/// The refusal a client shows once and does not send again: 402, no `retry-after`, `words`.
fn assert_refused(answer: &(StatusCode, HeaderMap, String), words: &str) {
    let (status, headers, body) = answer;
    assert_eq!(*status, StatusCode::PAYMENT_REQUIRED, "{body}");
    assert!(
        !headers.contains_key("retry-after"),
        "waiting does not lift a limit"
    );
    let body: Value = serde_json::from_str(body).expect("a JSON error body");
    assert_eq!(
        body,
        serde_json::json!({
            "type": "error",
            "error": {"type": "billing_error", "message": words},
        })
    );
}

/// With no limit set a session goes on past any amount, its answers are the upstream's own
/// bytes, and neither the status row nor the saved config mentions a limit.
#[tokio::test]
async fn with_no_limit_nothing_changes() {
    let (manager, sends) = limited_fleet(&["alice"], SpendLimits::default()).await;
    for _ in 0..4 {
        let (status, _, body) = turn(&manager, "session-1").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(
            body,
            r#"{"usage":{"input_tokens":1000000,"output_tokens":0}}"#
        );
    }
    assert_eq!(sends.load(Ordering::SeqCst), 4);

    let snapshot = manager.snapshot(OffsetDateTime::now_utc());
    let usage = snapshot.accounts[0].usage.as_ref().expect("a usage row");
    assert_eq!(usage.today.cost_usd, Some(8.0), "the positive control");
    assert_eq!(usage.spend_limit, None);
    assert!(
        !serde_json::to_string(usage)
            .expect("serialize")
            .contains("spendLimit")
    );
    let config = serde_json::to_string(&dummy_config(None, "http://127.0.0.1:1"));
    assert!(!config.expect("serialize").contains("spendLimits"));
}

/// A session past its limit gets the sentence and nothing is sent upstream for it. Another
/// session, a token count and a request relayed from another Mac still go through.
#[tokio::test]
async fn a_session_at_its_limit_is_refused_in_words() {
    let (manager, sends) = limited_fleet(&["alice"], session_limit(3.0)).await;
    let sent = || sends.load(Ordering::SeqCst);
    served_turn(&manager, "session-1").await;
    served_turn(&manager, "session-1").await;

    for _ in 0..2 {
        assert_refused(&turn(&manager, "session-1").await, SESSION_REFUSED);
    }
    assert_eq!(sent(), 2, "a refused turn never reaches the upstream");

    served_turn(&manager, "session-2").await;
    let (status, _, body) = ask(&manager, "/v1/messages/count_tokens", "session-1", &[]).await;
    assert_eq!(status, StatusCode::OK, "counting tokens is free: {body}");
    let relayed = [(RELAYED_HEADER_NAME, "1")];
    let (status, _, body) = ask(&manager, "/v1/messages", "session-1", &relayed).await;
    assert_eq!(status, StatusCode::OK, "another Mac's session: {body}");
    assert_eq!(sent(), 5);
}

/// An account at its limit takes no new conversation, the conversation already on it goes on
/// there, and with every account at its limit a new one is refused in words.
#[tokio::test]
async fn a_soft_limit_stops_new_conversations_only() {
    let (manager, sends) = limited_fleet(&["alice", "bob"], account_limit(1.0, false)).await;
    served_turn(&manager, "session-1").await;
    let home = served(&manager)
        .iter()
        .position(|&requests| requests == 1)
        .expect("one account served session-1");
    served_turn(&manager, "session-2").await;
    assert_eq!(served(&manager), [1, 1], "the second went to the other one");

    assert_refused(
        &turn(&manager, "session-3").await,
        &no_account_words("2 at the daily spending limit"),
    );
    assert_eq!(sends.load(Ordering::SeqCst), 2);

    served_turn(&manager, "session-1").await;
    served_turn(&manager, "session-1").await;
    assert_eq!(served(&manager)[home], 3, "session-1 stayed on its account");

    let snapshot = manager.snapshot(OffsetDateTime::now_utc());
    let row = &snapshot.accounts[home];
    assert_eq!(row.gate, GateReason::SpendLimit);
    assert!(
        row.free_at.is_some_and(|at| at > OffsetDateTime::now_utc()),
        "the row says when the limit ends"
    );
    let limit = row.usage.as_ref().and_then(|usage| usage.spend_limit);
    assert_eq!(
        limit,
        Some(tcr_status_wire::SpendLimitRow {
            limit_usd: 1.0,
            state: tcr_status_wire::SpendLimitState::Reached,
        })
    );
}

/// A hard limit moves the conversation off its account, and refuses it once no account is left.
#[tokio::test]
async fn a_hard_limit_moves_a_warm_conversation_and_then_stops_it() {
    let (manager, _) = limited_fleet(&["alice", "bob"], account_limit(3.0, true)).await;
    for _ in 0..4 {
        served_turn(&manager, "session-1").await;
    }
    assert_eq!(served(&manager), [2, 2], "it moved at the limit");
    assert_refused(
        &turn(&manager, "session-1").await,
        &no_account_words("2 at the daily spending limit"),
    );
}

/// A free request served by an account at its limit leaves no pin there, or the session's next
/// paid request would pass as a conversation already on it.
#[tokio::test]
async fn a_token_count_opens_no_way_past_the_limit() {
    let (manager, _) = limited_fleet(&["alice"], account_limit(1.0, false)).await;
    served_turn(&manager, "session-1").await;

    let (status, _, body) = ask(&manager, "/v1/messages/count_tokens", "session-2", &[]).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_refused(
        &turn(&manager, "session-2").await,
        &no_account_words("1 at the daily spending limit"),
    );
}

/// A locked account honours its limit too: a new conversation is refused, the one on it goes on.
#[tokio::test]
async fn a_locked_account_at_its_limit_refuses_a_new_conversation() {
    let (upstream, _) = spawn_counted_upstream(vec![Some(two_dollar_turn())]).await;
    let manager = fleet_configured(upstream, &["alice", "bob"], |config| {
        config.spend_limits = account_limit(1.0, false).into();
        config.lock_account = Some("alice".to_string());
    });
    served_turn(&manager, "session-1").await;
    served_turn(&manager, "session-1").await;
    assert_eq!(served(&manager), [2, 0], "the lock holds");
    assert_refused(
        &turn(&manager, "session-2").await,
        &no_account_words("1 at the daily spending limit"),
    );
}

/// The conversation on an account at its limit waits out that account's short upstream hold as
/// it always did, with a 429 the client retries. It is not told that its day is over.
#[tokio::test]
async fn a_short_hold_on_a_limited_account_is_still_a_wait() {
    let (manager, _) = limited_fleet(&["alice"], account_limit(1.0, false)).await;
    served_turn(&manager, "session-1").await;
    manager.mark_rate_limited(0, 45);

    let (status, headers, body) = turn(&manager, "session-1").await;
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS, "{body}");
    let wait: i64 = headers["retry-after"]
        .to_str()
        .expect("ASCII")
        .parse()
        .expect("seconds");
    assert!((1..=45).contains(&wait), "timed on the hold: {wait}");
    assert!(
        body.contains("the account this conversation is on is briefly unavailable"),
        "{body}"
    );
    assert_refused(
        &turn(&manager, "session-2").await,
        &no_account_words("1 at the daily spending limit"),
    );
}

/// The refusal is never retried, so one account a wait brings back keeps a new conversation on
/// the usual 429: a hold however long, or a quota window.
#[tokio::test]
async fn an_account_a_wait_brings_back_keeps_the_429() {
    type PutOut = fn(&Manager, usize);
    let cases: [(&str, PutOut); 4] = [
        ("a 45 s hold", |manager, idx| {
            manager.mark_rate_limited(idx, 45);
        }),
        ("the hold after a 403", Manager::mark_refused),
        ("an hour's hold", |manager, idx| {
            manager.mark_rate_limited(idx, 3_600);
        }),
        ("a quota window", |manager, idx| {
            manager.apply_usage(
                idx,
                &Usage {
                    five_hour: WindowReading::Unread,
                    seven_day: Some(UsageBucket {
                        utilization: Some(0.99),
                        reset_at_ms: Some(crate::now_ms() + 2 * 3_600_000),
                    }),
                    seven_day_oi: None,
                    extra_usage_usd: None,
                    codex: None,
                    claude_resets: None,
                },
            );
        }),
    ];
    for (name, put_out) in cases {
        let (upstream, sends) = spawn_counted_upstream(vec![Some(two_dollar_turn())]).await;
        let manager = fleet_configured(upstream, &["alice", "bob"], |config| {
            config.spend_limits = account_limit(1.0, false).into();
            // Off, or a window over the threshold is served by the revalidation pass.
            config
                .extra
                .insert("revalidationServe".to_string(), Value::Bool(false));
        });
        served_turn(&manager, "session-1").await;
        let other = served(&manager)
            .iter()
            .position(|&requests| requests == 0)
            .expect("an idle account");
        put_out(&manager, other);

        let (status, _, body) = turn(&manager, "session-2").await;
        assert_eq!(status, StatusCode::TOO_MANY_REQUESTS, "{name}: {body}");
        assert_eq!(sends.load(Ordering::SeqCst), 1, "{name}");
    }
}

/// An upstream refusal that names no window ends with its hold: the account is picked again
/// after it, so a new conversation keeps the 429 meanwhile.
#[tokio::test]
async fn an_account_rejected_with_no_reset_is_still_a_wait() {
    let (upstream, sends) = spawn_counted_upstream(vec![
        Some(two_dollar_turn()),
        Some(raw_429_rejected(3_600)),
        Some(two_dollar_turn()),
    ])
    .await;
    let manager = fleet_configured(upstream, &["alice", "bob"], |config| {
        config.spend_limits = account_limit(1.0, false).into();
    });
    served_turn(&manager, "session-1").await;
    assert_eq!(served(&manager), [1, 0], "alice is at her limit");

    let (status, _, body) = turn(&manager, "session-2").await;
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS, "{body}");
    assert_eq!(sends.load(Ordering::SeqCst), 2, "bob was asked and refused");
    let snapshot = manager.snapshot(OffsetDateTime::now_utc());
    assert_eq!(snapshot.accounts[1].gate, GateReason::Rejected);

    manager.clear_rate_limited(1);
    served_turn(&manager, "session-2").await;
    assert_eq!(sends.load(Ordering::SeqCst), 3, "bob, once the hold ended");
}

/// A group's reserved member is not reserved against that group, so its hold is still a wait
/// for a request that asks for the group.
#[tokio::test]
async fn a_held_member_of_the_asked_group_is_still_a_wait() {
    let (upstream, _) = spawn_counted_upstream(vec![Some(two_dollar_turn())]).await;
    let manager = fleet_configured(upstream, &["alice", "bob"], |config| {
        config.spend_limits = account_limit(1.0, false).into();
        config.accounts[1].groups = Some(vec!["vault".to_string(), "work".to_string()]);
        config.group_settings.insert(
            "vault".to_string(),
            config::GroupSettings {
                reserved: true,
                ..Default::default()
            },
        );
        config.group_settings.insert(
            "work".to_string(),
            config::GroupSettings {
                spill_to_pool: true,
                ..Default::default()
            },
        );
    });
    served_turn(&manager, "session-1").await;
    assert_eq!(served(&manager), [1, 0], "bob is reserved");
    manager.mark_rate_limited(1, 3_600);

    let group = [(GROUP_HEADER_NAME, "work")];
    let (status, _, body) = ask(&manager, "/v1/messages", "session-2", &group).await;
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS, "{body}");
    assert_refused(
        &turn(&manager, "session-3").await,
        &no_account_words("1 reserved for another group, 1 at the daily spending limit"),
    );
}

/// A strict group's request can use only that group's members, so with them all at their
/// limit it is refused, however free the rest of the fleet is.
#[tokio::test]
async fn a_strict_group_is_refused_when_its_members_are_at_their_limit() {
    let (upstream, _) = spawn_counted_upstream(vec![Some(two_dollar_turn())]).await;
    let manager = fleet_configured(upstream, &["alice", "bob"], |config| {
        config.spend_limits = account_limit(1.0, false).into();
        config.accounts[0].groups = Some(vec!["work".to_string()]);
    });
    let group = [(GROUP_HEADER_NAME, "work")];
    let (status, _, body) = ask(&manager, "/v1/messages", "session-1", &group).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_refused(
        &ask(&manager, "/v1/messages", "session-2", &group).await,
        &no_account_words("1 at the daily spending limit"),
    );
    served_turn(&manager, "session-3").await;
    assert_eq!(served(&manager), [1, 1], "no group asked for: bob is free");
}

/// alice, at her limit with `session-1` on her, and bob, the one member of the strict group
/// `work`.
async fn home_outside_the_strict_group() -> Arc<Manager> {
    let (upstream, _) = spawn_counted_upstream(vec![Some(two_dollar_turn())]).await;
    let manager = fleet_configured(upstream, &["alice", "bob"], |config| {
        config.spend_limits = account_limit(1.0, false).into();
        config.accounts[1].groups = Some(vec!["work".to_string()]);
    });
    served_turn(&manager, "session-1").await;
    assert_eq!(served(&manager), [1, 0], "session-1 is on alice");
    manager
}

/// A conversation that asks strictly for a group its own account is not in cannot go on using
/// that account, so with the whole group at its limit it is told so.
#[tokio::test]
async fn a_strict_group_without_the_home_account_is_refused_at_its_limit() {
    let manager = home_outside_the_strict_group().await;
    let group = [(GROUP_HEADER_NAME, "work")];
    let (status, _, body) = ask(&manager, "/v1/messages", "session-2", &group).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(served(&manager), [1, 1], "bob is at his limit too");

    assert_refused(
        &ask(&manager, "/v1/messages", "session-1", &group).await,
        &no_account_words("1 at the daily spending limit"),
    );
}

/// The same conversation waits out a short hold on the group's member inside the request: the
/// wait is timed on the account that can serve it, not on its own.
#[tokio::test]
async fn a_strict_group_without_the_home_account_waits_for_its_member() {
    let manager = home_outside_the_strict_group().await;
    manager.mark_rate_limited(1, 1);

    let group = [(GROUP_HEADER_NAME, "work")];
    let (status, _, body) = ask(&manager, "/v1/messages", "session-1", &group).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(served(&manager), [1, 1], "bob served it");
}

/// A conversation with account-bound history stays on its account past a soft limit. A hard
/// one warns it once and moves it.
#[tokio::test]
async fn bound_history_stays_past_a_soft_limit_and_moves_at_a_hard_one() {
    for hard in [false, true] {
        let (manager, _) = limited_fleet(&["alice", "bob"], account_limit(1.0, hard)).await;
        served_turn(&manager, "session-1").await;
        let body = thinking_turn_body("session-1", &["sig_fake_from_before"]);
        let (status, bytes) = drive_conversation(Arc::clone(&manager), &body).await;
        if hard {
            assert_eq!(status, StatusCode::TOO_MANY_REQUESTS, "{bytes:?}");
            let words = String::from_utf8_lossy(&bytes);
            assert!(words.contains("at the daily spending limit"), "{words}");
            let (status, bytes) = drive_conversation(Arc::clone(&manager), &body).await;
            assert_eq!(status, StatusCode::OK, "{bytes:?}");
            assert_eq!(served(&manager), [1, 1], "the retry moved it");
        } else {
            assert_eq!(status, StatusCode::OK, "{bytes:?}");
            assert_eq!(served(&manager), [2, 0], "it stayed");
        }
    }
}

/// alice and bob on a config file the proxy reloads, each with an account UUID, so a renamed
/// row is still the same account. The first of the pair is picked first.
async fn fleet_on_file(tag: &str, limits: SpendLimits) -> (Arc<Manager>, Config, PathBuf) {
    let (upstream, _) = spawn_counted_upstream(vec![Some(two_dollar_turn())]).await;
    let path = control_config_path(tag);
    let config = Config {
        upstream: format!("http://{upstream}"),
        spend_limits: limits.into(),
        ..two_account_config(None)
    };
    config::save(&path, &config).expect("write the test config");
    let manager = Manager::with_live_refresher(config.clone(), Some(path.clone()));
    (manager, config, path)
}

/// Write `config` as an owner's edit: past the file system's timestamp step.
fn edit_file(path: &Path, config: &Config) {
    std::thread::sleep(Duration::from_millis(20));
    config::save(path, config).expect("write the test config");
}

fn named_limit(name: &str, amount: f64) -> SpendLimits {
    SpendLimits {
        accounts: [(name.to_string(), usd(amount))].into(),
        ..SpendLimits::default()
    }
}

/// An account renamed while tcr runs, along with its key under `spendLimits.accounts`, is
/// still held to its own limit.
#[tokio::test]
async fn a_renamed_account_keeps_its_own_limit() {
    let limits = named_limit("alice@example.com", 1.0);
    let (manager, mut config, path) = fleet_on_file("spend-rename", limits).await;
    served_turn(&manager, "session-1").await;
    served_turn(&manager, "session-2").await;
    assert_eq!(served(&manager), [1, 1], "alice is at her limit");

    config.accounts[0].name = "carol@example.com".to_string();
    config.spend_limits = named_limit("carol@example.com", 1.0).into();
    edit_file(&path, &config);
    served_turn(&manager, "session-3").await;
    assert_eq!(served(&manager), [1, 2], "still held out");
    let snapshot = manager.snapshot(OffsetDateTime::now_utc());
    assert_eq!(snapshot.accounts[0].gate, GateReason::SpendLimit);
    std::fs::remove_file(&path).log_debug("removing a test config");
}

/// A session limit lowered below what the session has spent, or added beside an account limit,
/// stops that session's very next request.
#[tokio::test]
async fn a_lowered_session_limit_stops_the_next_request() {
    for (tag, before) in [
        ("spend-lowered", session_limit(100.0)),
        ("spend-added", account_limit(100.0, false)),
    ] {
        let (manager, mut config, path) = fleet_on_file(tag, before).await;
        served_turn(&manager, "session-1").await;
        served_turn(&manager, "session-1").await;

        config.spend_limits = session_limit(3.0).into();
        edit_file(&path, &config);
        assert_refused(&turn(&manager, "session-1").await, SESSION_REFUSED);
        std::fs::remove_file(&path).log_debug("removing a test config");
    }
}

/// An account removed from the file is gone until someone adds it back, so the refusal is
/// about the ones left and counts only them.
#[tokio::test]
async fn a_removed_account_leaves_the_limits_to_the_rest() {
    let limits = account_limit(1.0, false);
    let (manager, mut config, path) = fleet_on_file("spend-removed", limits).await;
    served_turn(&manager, "session-1").await;

    config.accounts.remove(1);
    edit_file(&path, &config);
    assert_refused(
        &turn(&manager, "session-2").await,
        &no_account_words("1 at the daily spending limit"),
    );
    std::fs::remove_file(&path).log_debug("removing a test config");
}

/// A `spendLimits` block that does not read refuses nothing and stops nothing: tcr starts,
/// takes the rest of the file, and status says which key and which limits are in force.
#[tokio::test]
async fn a_spend_block_that_does_not_read_is_set_aside_alone() {
    let (upstream, _) = spawn_counted_upstream(vec![Some(two_dollar_turn())]).await;
    let path = control_config_path("spend-unread");
    let config = Config {
        upstream: format!("http://{upstream}"),
        ..two_account_config(None)
    };
    let write = |spend: Value, group: &str| {
        std::thread::sleep(Duration::from_millis(20));
        let mut doc = serde_json::to_value(&config).expect("serialize");
        doc["spendLimits"] = spend;
        doc["accounts"][1]["groups"] = serde_json::json!([group]);
        std::fs::write(&path, doc.to_string()).expect("write the test config");
    };
    let status_says = async |manager: &Arc<Manager>| {
        let peer = Some(loopback_peer());
        let (_, _, body) = status_request(Arc::clone(manager), Method::GET, peer, None).await;
        let body: Value = serde_json::from_slice(&body).expect("a status document");
        body["spendLimitsError"].as_str().map(str::to_string)
    };

    write(serde_json::json!({"sessionDailyUsd": 0}), "one");
    let loaded = config::load(&path).expect("tcr starts");
    let manager = Manager::with_live_refresher(loaded, Some(path.clone()));
    served_turn(&manager, "session-1").await;
    served_turn(&manager, "session-1").await;
    let said = status_says(&manager).await.expect("status names it");
    assert!(said.starts_with("spendLimits.sessionDailyUsd: "), "{said}");
    assert!(said.ends_with("; no spending limit is in force"), "{said}");

    write(serde_json::json!({"sessionDailyUsd": 3}), "one");
    // The status read takes the edit up: a session limit that did not exist a request ago is
    // checked before selection, where the reload is.
    assert_eq!(status_says(&manager).await, None);
    assert_eq!(
        turn(&manager, "session-1").await.0,
        StatusCode::PAYMENT_REQUIRED
    );

    write(serde_json::json!({"sessionDailyUSD": 100}), "two");
    assert_eq!(
        turn(&manager, "session-1").await.0,
        StatusCode::PAYMENT_REQUIRED
    );
    let said = status_says(&manager).await.expect("status names it");
    assert!(said.starts_with("spendLimits.sessionDailyUSD: "), "{said}");
    assert!(
        said.ends_with("; the limits read before stay in force"),
        "{said}"
    );
    let snapshot = manager.snapshot(OffsetDateTime::now_utc());
    assert_eq!(snapshot.accounts[1].groups, ["two"], "the other edit");
    std::fs::remove_file(&path).log_debug("removing a test config");
}

/// The day's count outlives the process: a new one over the same ledger refuses the same
/// session and holds the same account out.
#[tokio::test]
async fn a_restart_keeps_the_days_count() {
    let ledger = tempfile::tempdir().expect("scratch dir");
    let limits = SpendLimits {
        session_daily_usd: Some(usd(3.0)),
        ..account_limit(4.0, false)
    };
    let (before, _) = limited_fleet(&["alice"], limits.clone()).await;
    before.attach_usage_ledger(ledger.path().to_path_buf(), 29);
    served_turn(&before, "session-1").await;
    served_turn(&before, "session-1").await;
    assert_eq!(
        before.shutdown_usage_ledger(Duration::from_secs(5)),
        crate::records::usage::LedgerShutdown::Flushed
    );

    // The positive control: without the ledger a new process starts at zero.
    let (empty, _) = limited_fleet(&["alice"], limits.clone()).await;
    served_turn(&empty, "session-1").await;

    let (after, sends) = limited_fleet(&["alice"], limits).await;
    after.attach_usage_ledger(ledger.path().to_path_buf(), 29);
    assert_refused(&turn(&after, "session-1").await, SESSION_REFUSED);
    assert_refused(
        &turn(&after, "session-2").await,
        &no_account_words("1 at the daily spending limit"),
    );
    assert_eq!(sends.load(Ordering::SeqCst), 0);
}

/// Raising either limit in the config file lets the very next request through, in the same
/// process, and setting one takes effect the same way.
#[tokio::test]
async fn an_edited_limit_applies_without_a_restart() {
    let (upstream, _) = spawn_counted_upstream(vec![Some(two_dollar_turn())]).await;
    let path = control_config_path("spend-limits");
    let with = |limits: SpendLimits| Config {
        spend_limits: limits.into(),
        ..dummy_config(None, &format!("http://{upstream}"))
    };
    let edit = |limits: SpendLimits| {
        // Past the file system's timestamp step, so the edit moves the mtime.
        std::thread::sleep(Duration::from_millis(20));
        config::save(&path, &with(limits)).expect("write the test config");
    };
    config::save(&path, &with(session_limit(3.0))).expect("write the test config");
    let manager = Manager::with_live_refresher(with(session_limit(3.0)), Some(path.clone()));

    served_turn(&manager, "session-1").await;
    served_turn(&manager, "session-1").await;
    assert_refused(&turn(&manager, "session-1").await, SESSION_REFUSED);
    edit(session_limit(100.0));
    served_turn(&manager, "session-1").await;

    edit(account_limit(5.0, false));
    assert_refused(
        &turn(&manager, "session-2").await,
        &no_account_words("1 at the daily spending limit"),
    );
    edit(SpendLimits::default());
    served_turn(&manager, "session-2").await;
    std::fs::remove_file(&path).log_debug("removing a test config");
}

/// Traffic tcr has no price for is never stopped on a number nobody measured, and the status
/// row says the spend is not known.
#[tokio::test]
async fn unpriced_traffic_is_never_refused() {
    let limits = SpendLimits {
        session_daily_usd: Some(usd(0.01)),
        ..account_limit(0.01, true)
    };
    let (manager, _) = limited_fleet(&["alice"], limits).await;
    for _ in 0..3 {
        let body = thinking_turn_body_for("an-unpriced-model", "session-1", &[]);
        let (status, bytes) = drive_conversation(Arc::clone(&manager), &body).await;
        assert_eq!(status, StatusCode::OK, "{bytes:?}");
    }
    let snapshot = manager.snapshot(OffsetDateTime::now_utc());
    let usage = snapshot.accounts[0].usage.as_ref().expect("a usage row");
    assert_eq!(usage.today.unpriced_requests, 3, "the positive control");
    assert_eq!(usage.today.cost_usd, None);
    assert_eq!(
        usage.spend_limit.map(|limit| limit.state),
        Some(tcr_status_wire::SpendLimitState::Ok)
    );
}

/// Codex reads its own envelope, and a 400 ends its turn.
#[tokio::test]
async fn a_codex_refusal_is_in_codex_words() {
    let refused = spend_refusal(Provider::Codex, "the words".to_string());
    assert_eq!(refused.status(), StatusCode::BAD_REQUEST);
    assert!(!refused.headers().contains_key("retry-after"));
    assert_eq!(
        body_json(refused).await,
        serde_json::json!({"error": {"type": "billing_error", "message": "the words"}})
    );
}

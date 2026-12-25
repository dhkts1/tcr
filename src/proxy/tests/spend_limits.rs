//! The daily spending limits (`spendLimits`) on live traffic: what a refused session sees, which
//! conversations keep their account, and what a restart or an edit of the config changes.
//!
//! Every turn the stub upstream answers costs exactly $2.00 at list price.

use super::*;
use crate::base::config::{DailyUsd, SpendLimits};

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
    let manager = fleet_configured(upstream, names, |config| config.spend_limits = limits);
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
    assert_eq!(sends.load(std::sync::atomic::Ordering::SeqCst), 4);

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
    let sent = || sends.load(std::sync::atomic::Ordering::SeqCst);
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
    assert_eq!(sends.load(std::sync::atomic::Ordering::SeqCst), 2);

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
        config.spend_limits = account_limit(1.0, false);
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
    assert_eq!(sends.load(std::sync::atomic::Ordering::SeqCst), 0);
}

/// Raising either limit in the config file lets the very next request through, in the same
/// process, and setting one takes effect the same way.
#[tokio::test]
async fn an_edited_limit_applies_without_a_restart() {
    let (upstream, _) = spawn_counted_upstream(vec![Some(two_dollar_turn())]).await;
    let path = control_config_path("spend-limits");
    let with = |limits: SpendLimits| Config {
        spend_limits: limits,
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

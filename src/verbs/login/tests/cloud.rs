//! `tcr login` against a fake token and profile server and a fake browser: one page that serves
//! messages and cloud machines, and the account that keeps a longer login for messages.

use std::sync::Mutex;

use axum::extract::{Json, State};
use axum::http::{HeaderMap, StatusCode};
use serde_json::{Value, json};

use super::*;
use crate::test_support::{loopback, stub_upstream};

const ALICE: &str = "11111111-1111-1111-1111-111111111111";
const ORG: &str = "33333333-3333-3333-3333-333333333333";
const DAY_MS: i64 = 24 * 60 * 60 * 1000;

/// What the fake server was sent, and the status it answers to the token `at-held`.
struct Fake {
    exchanges: Mutex<Vec<Value>>,
    held: StatusCode,
}

/// The token endpoint: it grants the lifetime it is asked for.
async fn token(State(fake): State<Arc<Fake>>, Json(body): Json<Value>) -> Json<Value> {
    let expires_in = body["expires_in"].clone();
    fake.exchanges.lock().unwrap().push(body);
    Json(json!({
        "access_token": "at-new", "refresh_token": "rt-new", "expires_in": expires_in,
    }))
}

/// The profile endpoint: every token is alice's.
async fn profile(
    State(fake): State<Arc<Fake>>,
    headers: HeaderMap,
) -> Result<Json<Value>, StatusCode> {
    if headers["authorization"] == "Bearer at-held" && fake.held != StatusCode::OK {
        return Err(fake.held);
    }
    Ok(Json(json!({
        "account": { "uuid": ALICE, "email": "alice@example.com" },
        "organization": { "uuid": ORG, "name": "Example Org" },
    })))
}

/// One finished login: what it returned, the lines a machine caller read, the scopes its page
/// asked for, the exchanges, and the folder of its config.
struct Ran {
    result: anyhow::Result<String>,
    lines: Vec<Value>,
    scopes: String,
    exchanges: Vec<Value>,
    dir: tempfile::TempDir,
    /// The accounts of the running proxy, if there was one.
    proxy: Option<Arc<crate::manager::Manager>>,
}

/// What a login finds, and how it is asked for.
#[derive(Default)]
struct Setup {
    accounts: Value,
    no_cloud: bool,
    /// What Anthropic answers to the token `at-held`.
    held: StatusCode,
    /// `--account`.
    account: Option<&'static str>,
    /// A proxy runs, and has given up its first account.
    gave_up: bool,
    /// The one login of `tcr-cloud.json`.
    saved: Option<Value>,
}

impl Ran {
    fn events(&self) -> Vec<&str> {
        let events = self.lines.iter().map(|line| line["event"].as_str());
        events.map(Option::unwrap).collect()
    }

    fn file(&self, name: &str) -> Option<Value> {
        let text = std::fs::read_to_string(self.dir.path().join(name)).ok()?;
        Some(serde_json::from_str(&text).unwrap())
    }

    /// The one account of the pool.
    fn account(&self) -> Value {
        let config = self.file("tcr.json").unwrap();
        assert_eq!(config["accounts"].as_array().unwrap().len(), 1, "{config}");
        config["accounts"][0].clone()
    }
}

/// The parameter `key` of `url`.
fn parameter(url: &str, key: &str) -> String {
    let (_, query) = url.split_once('?').unwrap();
    form_urlencoded::parse(query.as_bytes())
        .find(|(name, _)| name == key)
        .map_or_default(|(_, value)| value.into_owned())
}

/// Approve the page at `url`, as the browser does.
fn approve(url: &str) {
    let back = parameter(url, "redirect_uri");
    let state = parameter(url, "state");
    tokio::spawn(async move {
        loopback::client()
            .get(format!("{back}?code=fake-code&state={state}"))
            .send()
            .await
            .log_debug("calling the test callback");
    });
}

/// `tcr login --non-interactive` on a config that holds `accounts`, where Anthropic answers
/// `held` to the token `at-held`.
async fn login_over(accounts: Value, cloud: bool, held: StatusCode) -> Ran {
    login_with(Setup {
        accounts,
        no_cloud: !cloud,
        held,
        ..Setup::default()
    })
    .await
}

async fn login_with(setup: Setup) -> Ran {
    let Setup {
        accounts,
        no_cloud,
        held,
        account,
        gave_up,
        saved,
    } = setup;
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("tcr.json");
    let (listener, live) = loopback::listener().await;
    let port = if gave_up { live } else { DEAD_PORT };
    let seed = json!({ "proxy": { "port": port }, "accounts": accounts }).to_string();
    std::fs::write(&config, &seed).unwrap();
    if let Some(saved) = saved {
        let file = json!({ "version": 1, "logins": [saved] }).to_string();
        std::fs::write(dir.path().join("tcr-cloud.json"), file).unwrap();
    }
    let proxy = gave_up.then(|| {
        let proxy = serve_live_proxy(listener, &seed, Some(config.clone()));
        proxy.mark_error(0);
        proxy
    });
    let fake = Arc::new(Fake {
        exchanges: Mutex::default(),
        held,
    });
    let app = axum::Router::new()
        .route("/token", axum::routing::post(token))
        .route("/profile", axum::routing::get(profile))
        .with_state(Arc::clone(&fake));
    let base = stub_upstream::http(app).url();
    let server = SignInServer {
        token_url: &format!("{base}/token"),
        profile_url: &format!("{base}/profile"),
        wait: Duration::from_secs(60),
    };
    let options = LoginOptions {
        cloud: !no_cloud,
        account,
        ..LoginOptions::default()
    };
    let (mut lines, mut scopes) = (Vec::new(), String::new());
    let result = login_at(server, &config, options, LoginUi::Machine, &mut |event| {
        if let LoginEvent::Browser { url } = event {
            scopes = parameter(url, "scope");
            approve(url);
        }
        lines.push(serde_json::from_str(&event.line()).unwrap());
    })
    .await;
    let exchanges = fake.exchanges.lock().unwrap().clone();
    Ran {
        result,
        lines,
        scopes,
        exchanges,
        dir,
        proxy,
    }
}

/// Alice's account with the login `at-held`, good for `days` more.
fn held_for(days: i64) -> Value {
    json!([{
        "name": "alice@example.com", "accountUuid": ALICE, "orgUuid": ORG,
        "accessToken": "at-held", "refreshToken": "rt-held",
        "expiresAt": crate::now_ms() + days * DAY_MS,
    }])
}

/// One page, one exchange, one login: it is the account's in the pool, with what it was granted,
/// `tcr cloud` uses it from there, and no second copy is written.
#[tokio::test]
async fn one_page_signs_an_account_in_for_messages_and_cloud_machines() {
    let ran = login_over(json!([]), true, StatusCode::OK).await;
    assert_eq!(ran.result.as_ref().unwrap(), "alice@example.com");
    assert_eq!(ran.events(), ["browser", "waiting", "saved"]);
    assert_eq!(
        ran.scopes,
        "user:inference user:profile user:file_upload user:sessions:claude_code"
    );
    assert_eq!(ran.exchanges.len(), 1);
    assert_eq!(ran.exchanges[0]["expires_in"], 2_592_000);

    let account = ran.account();
    assert_eq!(account["accessToken"], "at-new");
    assert_eq!(account["loginTerms"]["scopes"], ran.scopes);
    assert_eq!(account["loginTerms"]["endsAt"], account["expiresAt"]);
    assert!(ran.file("tcr-cloud.json").is_none());

    let file = CloudStore::beside(&ran.dir.path().join("tcr.json"))
        .read()
        .unwrap();
    let usable = file.usable();
    assert_eq!(usable.len(), 1);
    assert_eq!(usable[0].name, "alice@example.com");
    assert_eq!(usable[0].access_token, "at-new");
}

/// Signing in again never shortens what an account has: messages keep the year-long login, and
/// the new one is saved for cloud machines. So it is for a setup token, which has no refresh
/// token, may not read profiles and is good all the same.
#[tokio::test]
async fn a_longer_login_stays_for_messages_and_the_new_one_is_for_machines() {
    for held in [StatusCode::OK, StatusCode::FORBIDDEN] {
        let mut accounts = held_for(200);
        if held == StatusCode::FORBIDDEN {
            accounts[0]["refreshToken"] = Value::Null;
        }
        let ran = login_over(accounts, true, held).await;
        assert_eq!(ran.result.as_ref().unwrap(), "alice@example.com");
        assert_eq!(ran.events(), ["browser", "waiting", "notice", "saved"]);
        let text = ran.lines[2]["text"].as_str().unwrap();
        let day = |days: i64| day_of(crate::now_ms() + days * DAY_MS);
        assert_eq!(
            text,
            format!(
                "'alice@example.com' keeps its login for messages, which lasts until {}. The new \
                 one is for its cloud machines, until {}.",
                day(200),
                day(30)
            )
        );
        let account = ran.account();
        assert_eq!(account["accessToken"], "at-held");
        assert_eq!(
            account["loginTerms"],
            json!({ "endsAt": account["expiresAt"] })
        );
        let saved = ran.file("tcr-cloud.json").unwrap();
        assert_eq!(saved["logins"][0]["name"], "alice@example.com");
        assert_eq!(saved["logins"][0]["accessToken"], "at-new");
        assert_eq!(saved["logins"][0]["longLived"], true);
    }
}

/// A login that ends sooner is replaced, and so is a longer one that Anthropic refuses: signing
/// in again is how a dead account is mended. Only a setup token has a reason to be answered 403.
#[tokio::test]
async fn a_shorter_or_a_refused_login_is_replaced() {
    for (days, held) in [
        (3, StatusCode::OK),
        (200, StatusCode::UNAUTHORIZED),
        (200, StatusCode::FORBIDDEN),
    ] {
        let ran = login_over(held_for(days), true, held).await;
        assert_eq!(ran.events(), ["browser", "waiting", "saved"]);
        assert_eq!(ran.account()["accessToken"], "at-new");
        assert!(ran.file("tcr-cloud.json").is_none());
    }
}

/// `--no-cloud` is the login of before: messages alone, for a year, whatever it replaces.
#[tokio::test]
async fn no_cloud_is_a_login_for_messages_for_a_year() {
    let ran = login_over(held_for(200), false, StatusCode::OK).await;
    assert_eq!(ran.scopes, OAUTH_SCOPES);
    assert_eq!(ran.exchanges[0]["expires_in"], 31_536_000);
    assert_eq!(ran.events(), ["browser", "waiting", "saved"]);
    let account = ran.account();
    assert_eq!(account["accessToken"], "at-new");
    assert_eq!(account["loginTerms"]["scopes"], OAUTH_SCOPES);
    assert!(ran.file("tcr-cloud.json").is_none());
    let store = CloudStore::beside(&ran.dir.path().join("tcr.json"));
    assert!(store.read().unwrap().usable().is_empty());
}

/// A running proxy that gave the account up takes it back when its longer login is kept: nobody
/// would tell it otherwise, and the row would ask for a sign-in for ever.
#[tokio::test]
async fn a_kept_login_brings_the_account_back_in_a_running_proxy() {
    let ran = login_with(Setup {
        accounts: held_for(200),
        gave_up: true,
        ..Setup::default()
    })
    .await;
    assert_eq!(ran.result.as_ref().unwrap(), "alice@example.com");
    assert_eq!(ran.events(), ["browser", "waiting", "notice", "saved"]);
    let proxy = ran.proxy.as_ref().unwrap();
    assert_eq!(
        proxy.account_status(0),
        Some(crate::manager::AccountStatus::Active)
    );
    let account = ran.account();
    assert_eq!(account["accessToken"], "at-held");
    assert_eq!(account["expiresAt"], account["loginTerms"]["endsAt"]);
    let saved = ran.file("tcr-cloud.json").unwrap();
    assert_eq!(saved["logins"][0]["accessToken"], "at-new");
}

/// A page approved as another account than `--account` names saves nothing, in neither file.
#[tokio::test]
async fn a_page_approved_as_another_account_saves_nothing() {
    for days in [3, 200] {
        let mut accounts = held_for(days);
        accounts.as_array_mut().unwrap().push(json!({
            "name": "bob@example.com", "accountUuid": "22222222-2222-2222-2222-222222222222",
            "orgUuid": ORG, "accessToken": "at-bob", "refreshToken": "rt-bob",
            "expiresAt": crate::now_ms() + DAY_MS / 2,
        }));
        let ran = login_with(Setup {
            accounts: accounts.clone(),
            account: Some("bob@example.com"),
            ..Setup::default()
        })
        .await;
        assert!(ran.result.is_err());
        assert!(!ran.events().contains(&"saved"));
        assert_eq!(ran.file("tcr.json").unwrap()["accounts"], accounts);
        assert!(ran.file("tcr-cloud.json").is_none());
    }
}

/// `--no-cloud` takes the place of a login that has cloud machines: that one goes on for them, and
/// a line says so. One that Anthropic refuses is not worth keeping.
#[tokio::test]
async fn no_cloud_keeps_the_login_it_replaces_for_cloud_machines() {
    let mut accounts = held_for(20);
    accounts[0]["loginTerms"] = json!({
        "scopes": "user:inference user:sessions:claude_code",
        "endsAt": accounts[0]["expiresAt"],
    });
    let ends = accounts[0]["expiresAt"].as_i64().unwrap();
    let ran = login_over(accounts.clone(), false, StatusCode::OK).await;
    assert_eq!(ran.events(), ["browser", "waiting", "notice", "saved"]);
    assert_eq!(
        ran.lines[2]["text"].as_str().unwrap(),
        format!(
            "'alice@example.com' keeps its login for cloud machines, until {}. The new one is for \
             messages.",
            day_of(ends)
        )
    );
    assert_eq!(ran.account()["accessToken"], "at-new");
    let saved = ran.file("tcr-cloud.json").unwrap();
    assert_eq!(saved["logins"][0]["accessToken"], "at-held");
    assert_eq!(saved["logins"][0]["expiresAt"], ends);
    assert_eq!(saved["logins"][0]["longLived"], true);

    let ran = login_over(accounts, false, StatusCode::UNAUTHORIZED).await;
    assert_eq!(ran.events(), ["browser", "waiting", "saved"]);
    assert!(ran.file("tcr-cloud.json").is_none());
}

/// It does not shorten what is saved for cloud machines: a login that ends later stays, unless
/// Anthropic has refused it.
#[tokio::test]
async fn no_cloud_leaves_a_later_login_for_cloud_machines() {
    for (refused, kept) in [(false, "at-later"), (true, "at-held")] {
        let mut accounts = held_for(20);
        accounts[0]["loginTerms"] = json!({
            "scopes": "user:sessions:claude_code", "endsAt": accounts[0]["expiresAt"],
        });
        let later = crate::now_ms() + 28 * DAY_MS;
        let ends = if refused {
            accounts[0]["expiresAt"].as_i64().unwrap()
        } else {
            later
        };
        let ran = login_with(Setup {
            accounts,
            no_cloud: true,
            saved: Some(json!({
                "name": "alice", "accountUuid": ALICE, "orgUuid": ORG, "accessToken": "at-later",
                "refreshToken": "rt-later", "expiresAt": later, "longLived": true,
                "refused": refused,
            })),
            ..Setup::default()
        })
        .await;
        let text = ran.lines[2]["text"].as_str().unwrap();
        assert!(text.contains(&format!("until {}", day_of(ends))), "{text}");
        let saved = ran.file("tcr-cloud.json").unwrap();
        assert_eq!(saved["logins"].as_array().unwrap().len(), 1);
        assert_eq!(saved["logins"][0]["accessToken"], kept);
        assert_eq!(saved["logins"][0]["expiresAt"], ends);
        assert_eq!(ran.account()["accessToken"], "at-new");
    }
}

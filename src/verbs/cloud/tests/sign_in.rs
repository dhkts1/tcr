//! The logins `tcr login` keeps in the pool, `tcr cloud login --all`, and when a login asks for a
//! new sign-in.

use super::*;
use crate::base::config::{self, CLOUD_SCOPE, Config};
use crate::verbs::login::LeftOut;

const DAY_MS: i64 = 24 * 60 * 60 * 1000;

/// A Claude account of `tcr.json` whose login may have cloud machines and ends in `days`.
fn pooled(name: &str, account: &str, org: &str, days: i64) -> Value {
    let ends_at = crate::now_ms() + days * DAY_MS;
    json!({
        "name": name, "accountUuid": account, "orgUuid": org,
        "accessToken": format!("at-{name}"), "refreshToken": format!("rt-{name}"),
        "expiresAt": ends_at,
        "loginTerms": { "scopes": format!("user:inference {CLOUD_SCOPE}"), "endsAt": ends_at },
    })
}

/// A Claude account whose login is for messages alone.
fn messages_only(name: &str, account: &str, org: &str) -> Value {
    json!({ "name": name, "accountUuid": account, "orgUuid": org, "accessToken": "at-year" })
}

/// Write `accounts` as the pool of `bench`, and read it as the verbs do.
fn write_pool(bench: &Bench, accounts: &Value) -> Config {
    let text = json!({ "accounts": accounts }).to_string();
    std::fs::write(bench.config(), text).unwrap();
    config::load(&bench.config()).unwrap()
}

/// The login of the pool is used where it is: with its name, its token and its source, and
/// nothing of it in tcr's own file.
#[tokio::test]
async fn a_login_of_the_pool_is_used_and_stays_where_it_is() {
    let bench = Bench::new(&[]).await;
    write_pool(
        &bench,
        &json!([
            pooled("alice", "a", "org-a", 30),
            messages_only("bob", "b", "org-b"),
        ]),
    );
    bench.give(
        "alice",
        vec![session("cse_one00001", "anthropic_cloud", "running", LATE)],
    );
    let reply = bench.cloud().accounts().await.unwrap();
    let rows: Vec<&str> = reply.out.lines().skip(1).collect();
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert!(
        rows[0].starts_with("alice") && rows[0].ends_with("  tcr login"),
        "{rows:?}"
    );
    assert!(
        rows[0].contains("  linked  Default  "),
        "its set-up: {rows:?}"
    );
    let started = bench.cloud().start("x", &[], None, None, None, false).await;
    assert!(started.unwrap().out.contains("Account: alice"));
    assert!(!bench.calls_of("at-alice").is_empty());
    // The fake names its launchers by the access token, so look for the other one.
    assert_eq!(files_with(bench.dir.path(), "rt-alice"), ["tcr.json"]);

    let store = CloudStore::beside(&bench.config());
    let limit = Duration::from_secs(5);
    let used = use_of(&store, || Ok(bench.cloud()), limit).await.unwrap();
    assert_eq!((used.accounts, used.working), (1, 1));
}

/// tcr cloud never renews a login of the pool: that is the proxy's, and a refresh token works
/// once. One that has run out names the command, by the account's name in the pool.
#[tokio::test]
async fn a_login_of_the_pool_is_never_renewed_here() {
    let bench = Bench::new(&[]).await;
    write_pool(&bench, &json!([pooled("alice", "a", "org-a", -1)]));
    let why = bench.cloud().client_for("alice").await.err().unwrap();
    assert_eq!(exit_code(&why), LOGIN);
    assert_eq!(
        why.to_string(),
        "the login of 'alice' has run out: run `tcr login --account alice`"
    );
    assert_eq!(bench.world().called(" POST /token"), 0);
}

/// An account with a login in both places is one account, under the name it had here. The pool's
/// login is used, and this file's once that one has ended.
#[tokio::test]
async fn an_account_with_both_logins_is_one_row() {
    let bench = Bench::new(&[("alice", "a")]).await;
    let usable = |days: i64| {
        write_pool(
            &bench,
            &json!([pooled("alice@example.com", "a", "org-of-alice", days)]),
        );
        let file = bench.cloud().store.read().unwrap();
        let all = file.usable().into_iter();
        all.map(|login| (login.name.clone(), login.access_token.clone()))
            .collect::<Vec<_>>()
    };
    let alice = |token: &str| vec![("alice".to_string(), token.to_string())];
    assert_eq!(usable(30), alice("at-alice@example.com"));
    assert_eq!(usable(-1), alice("at-alice"));
}

/// Run `--all` over `config`, with `ends` as how each login ended, in order. Gives the answer, the
/// lines said, and the accounts asked for.
async fn all(
    bench: &Bench,
    config: &Config,
    ends: Vec<anyhow::Result<String>>,
) -> (Reply, Vec<String>, Vec<String>) {
    let (mut said, mut asked) = (Vec::new(), Vec::new());
    let mut ends = ends.into_iter();
    let reply = bench
        .cloud()
        .sign_in_each(
            config,
            |line| said.push(line.to_string()),
            async |name: String| {
                asked.push(name);
                ends.next().expect("an account too many was asked for")
            },
        )
        .await
        .unwrap();
    assert!(ends.next().is_none(), "an account was not asked for");
    (reply, said, asked)
}

/// Every Claude account without a login for cloud machines gets its page, one person's
/// organizations each their own; Enter leaves one out; and the outcome is listed.
#[tokio::test]
async fn all_goes_through_the_accounts_without_a_login_for_machines() {
    let bench = Bench::new(&[("alice", "a")]).await;
    let config = write_pool(
        &bench,
        &json!([
            messages_only("alice@example.com", "a", "org-of-alice"),
            messages_only("alice@example.com/second", "a", "org-second"),
            pooled("bob@example.com", "b", "org-b", 30),
            pooled("carol@example.com", "c", "org-c", 3),
            messages_only("dave@example.com", "d", "org-d"),
            { "name": "erin@example.com", "provider": "codex", "accessToken": "at",
              "accountUuid": "user-e", "orgUuid": "workspace-e" },
        ]),
    );
    let ends = vec![
        Ok("alice@example.com/second".to_string()),
        Err(LeftOut.into()),
        Err(anyhow!("Login timed out after 2 minutes")),
    ];
    let (reply, said, asked) = all(&bench, &config, ends).await;
    assert_eq!(
        asked,
        [
            "alice@example.com/second",
            "carol@example.com",
            "dave@example.com"
        ]
    );
    assert!(
        said[0].starts_with("Account 1 of 3: alice@example.com/second. "),
        "{said:?}"
    );
    assert_eq!(
        reply.out,
        "Signed in:\n  alice@example.com/second\nSkipped:\n  carol@example.com: left out\n  \
         dave@example.com: Login timed out after 2 minutes"
    );
    assert_eq!(reply.code, 1, "one failed");
}

#[tokio::test]
async fn all_has_nothing_to_do_when_every_account_has_a_login_for_machines() {
    let bench = Bench::new(&[]).await;
    let config = write_pool(
        &bench,
        &json!([pooled("bob@example.com", "b", "org-b", 30)]),
    );
    let (reply, said, _) = all(&bench, &config, Vec::new()).await;
    assert!(said.is_empty());
    assert!(
        reply.out.starts_with("No account needs a sign-in"),
        "{}",
        reply.out
    );

    let config = write_pool(&bench, &json!([pooled("bob@example.com", "b", "org-b", 3)]));
    let (reply, ..) = all(&bench, &config, vec![Err(LeftOut.into())]).await;
    assert_eq!(reply.code, 0, "leaving one out is no failure");
}

/// A refused renewal is remembered: `accounts` names the account and the command and still shows
/// the others, and `--all` asks for that account again and for no other.
#[tokio::test]
async fn a_refused_renewal_names_the_account_and_all_asks_for_it_again() {
    let bench = Bench::new(&[("alice", "a"), ("bob", "b")]).await;
    let store = bench.cloud().store;
    store
        .update(|file| file.logins[0].expires_at = 1)
        .await
        .unwrap();
    bench
        .world()
        .spent_refresh_tokens
        .insert("rt-alice".to_string());
    let reply = bench.cloud().accounts().await.unwrap();
    assert_eq!(reply.code, LOGIN);
    let notes = reply.notes.join("\n");
    assert!(
        notes.contains("the cloud login 'alice'") && notes.contains("`tcr cloud login --all`"),
        "{notes}"
    );
    let logins = store.read().unwrap().logins;
    let refused: Vec<bool> = logins.iter().map(|login| login.refused).collect();
    assert_eq!(refused, [true, false]);

    let config = write_pool(
        &bench,
        &json!([
            messages_only("alice@example.com", "a", "org-of-alice"),
            messages_only("bob@example.com", "b", "org-of-bob"),
        ]),
    );
    let ends = vec![Ok("alice@example.com".to_string())];
    let (_, _, asked) = all(&bench, &config, ends).await;
    assert_eq!(asked, ["alice@example.com"]);
}

/// A login for 30 days says by when to sign in again, in its last week only, wherever it is kept.
/// One that is renewed every 8 hours ends at no known time, so its `expires_at` says nothing.
#[tokio::test]
async fn accounts_says_by_when_to_sign_in_again_in_the_last_week() {
    let bench = Bench::new(&[("alice", "a"), ("bob", "b"), ("carol", "c")]).await;
    let ends = crate::now_ms() + 3 * DAY_MS;
    bench
        .cloud()
        .store
        .update(|file| {
            file.logins[0].long_lived = true;
            file.logins[0].expires_at = ends;
            file.logins[1].long_lived = true;
            file.logins[1].expires_at = ends + 5 * DAY_MS;
        })
        .await
        .unwrap();
    write_pool(&bench, &json!([pooled("dave", "d", "org-d", 3)]));
    let out = bench.cloud().accounts().await.unwrap().out;
    let rows: Vec<&str> = out.lines().skip(1).collect();
    let day = day_of(ends);
    assert!(
        rows[0].ends_with(&format!("  tcr cloud login, sign in again by {day}")),
        "{out}"
    );
    assert!(rows[1].ends_with("  tcr cloud login"), "{out}");
    assert!(rows[2].ends_with("  tcr cloud login"), "{out}");
    assert!(
        rows[3].ends_with(&format!("  tcr login, sign in again by {day}")),
        "{out}"
    );
}

/// A login that could be renewed after all is refused no longer.
#[tokio::test]
async fn a_renewed_login_is_refused_no_longer() {
    let bench = Bench::new(&[("alice", "a")]).await;
    let store = bench.cloud().store;
    store
        .update(|file| {
            file.logins[0].expires_at = 1;
            file.logins[0].refused = true;
        })
        .await
        .unwrap();
    assert!(bench.cloud().client_for("alice").await.is_ok());
    let login = store.read().unwrap().logins.remove(0);
    assert!(!login.refused);
}

/// A login for 30 days that has ended is not renewed: its refresh token is dead. The verbs and
/// `tcr status` say at once what to run.
#[tokio::test]
async fn an_ended_login_for_thirty_days_is_not_renewed() {
    let bench = Bench::new(&[("alice", "a")]).await;
    let store = bench.cloud().store;
    store
        .update(|file| {
            file.logins[0].expires_at = crate::now_ms() - 1;
            file.logins[0].long_lived = true;
        })
        .await
        .unwrap();
    let words = "the cloud login 'alice' has run out: run `tcr cloud login --all`";
    let why = bench.cloud().client_for("alice").await.err().unwrap();
    assert_eq!((why.to_string().as_str(), exit_code(&why)), (words, LOGIN));
    let limit = Duration::from_secs(5);
    let used = use_of(&store, || Ok(bench.cloud()), limit).await.unwrap();
    assert_eq!(used.error.unwrap(), format!("alice: {words}"));
    assert!(bench.world().calls.is_empty(), "nothing is asked");

    // A few minutes before the end it is used as it is.
    store
        .update(|file| file.logins[0].expires_at = crate::now_ms() + 60_000)
        .await
        .unwrap();
    assert!(bench.cloud().client_for("alice").await.is_ok());
    assert_eq!(bench.world().called(" POST /token"), 0);
}

/// Anthropic can refuse a login long before its end. The error names the command, and `--all`
/// asks for that account again and for no other.
#[tokio::test]
async fn a_saved_login_refused_before_its_end_names_its_command_and_all_finds_it() {
    let bench = Bench::new(&[("alice", "a"), ("bob", "b")]).await;
    bench.world().refused.insert("at-alice".to_string());
    let reply = bench.cloud().accounts().await.unwrap();
    assert_eq!(reply.code, LOGIN);
    let notes = reply.notes.join("\n");
    assert!(
        notes.contains("sign in to 'alice' again with `tcr cloud login --all`"),
        "{notes}"
    );
    let config = write_pool(
        &bench,
        &json!([
            messages_only("alice@example.com", "a", "org-of-alice"),
            messages_only("bob@example.com", "b", "org-of-bob"),
        ]),
    );
    let ends = vec![Ok("alice@example.com".to_string())];
    let (_, _, asked) = all(&bench, &config, ends).await;
    assert_eq!(asked, ["alice@example.com"]);
}

/// The same for a login of the pool, with the command of the pool. A login saved for the same
/// account goes on in its place, at once and from then on.
#[tokio::test]
async fn a_refused_login_of_the_pool_gives_way_to_a_saved_one() {
    let bench = Bench::new(&[]).await;
    let config = write_pool(&bench, &json!([pooled("alice", "a", "org-a", 20)]));
    bench.world().refused.insert("at-alice".to_string());
    let reply = bench.cloud().accounts().await.unwrap();
    assert_eq!(reply.code, LOGIN);
    let notes = reply.notes.join("\n");
    assert!(
        notes.contains("sign in again with `tcr login --account alice`"),
        "{notes}"
    );
    let ends = vec![Err(LeftOut.into())];
    let (_, _, asked) = all(&bench, &config, ends).await;
    assert_eq!(asked, ["alice"]);

    let save = |file: &mut CloudFile| {
        let mut saved = file_login("alice", "a", "org-a");
        saved.access_token = "at-fresh".to_string();
        file.save_login(saved);
    };
    bench.cloud().store.update(save).await.unwrap();
    bench.world().calls.clear();
    let reply = bench.cloud().accounts().await.unwrap();
    assert_eq!(reply.code, 0, "{:?}", reply.notes);
    assert!(
        bench.calls_of("at-alice").is_empty(),
        "it is known to be refused"
    );

    // One that is refused only now: the call is made again with the saved login.
    write_pool(&bench, &json!([pooled("alice", "a", "org-a", 25)]));
    let reply = bench.cloud().accounts().await.unwrap();
    assert_eq!(reply.code, 0, "{:?}", reply.notes);
    assert!(!bench.calls_of("at-alice").is_empty());

    // A new login of the pool is used again.
    bench.world().refused.clear();
    write_pool(&bench, &json!([pooled("alice", "a", "org-a", 30)]));
    let file = bench.cloud().store.read().unwrap();
    assert_eq!(file.usable()[0].access_token, "at-alice");
}

/// A login saved here, good for an hour.
fn file_login(name: &str, account: &str, org: &str) -> CloudLogin {
    CloudLogin {
        name: name.to_string(),
        account_uuid: account.to_string(),
        org_uuid: Some(org.to_string()),
        org_name: None,
        access_token: format!("at-{name}"),
        refresh_token: format!("rt-{name}"),
        expires_at: crate::now_ms() + 3_600_000,
        long_lived: false,
        refused: false,
        pool_row: None,
    }
}

/// Anthropic answers 401 to an account without GitHub too. Its login is fine.
#[tokio::test]
async fn a_missing_github_connection_is_no_refused_login() {
    let bench = Bench::new(&[("alice", "a")]).await;
    bench.world().no_github.insert(
        "at-alice".to_string(),
        (401, "Connect your GitHub account first"),
    );
    let repos = [repo("owner/repo")];
    let start = bench
        .cloud()
        .start("x", &repos, None, None, None, false)
        .await;
    assert_eq!(exit_code(&start.unwrap_err()), GITHUB);
    assert!(!bench.cloud().store.read().unwrap().logins[0].refused);
}

/// The terms say when a sign-in ends, but not the token the proxy renewed since, and not one that
/// an older tcr put in their place.
#[tokio::test]
async fn the_terms_hold_only_for_the_token_they_came_with() {
    let bench = Bench::new(&[]).await;
    let now = crate::now_ms();
    let mut renewed = pooled("alice", "a", "org-a", 3);
    renewed["expiresAt"] = json!(now + 6 * 60 * 60 * 1000);
    let mut replaced = pooled("bob", "b", "org-b", 3);
    replaced["expiresAt"] = json!(now + 200 * DAY_MS);
    write_pool(&bench, &json!([renewed, replaced]));
    let out = bench.cloud().accounts().await.unwrap().out;
    let rows: Vec<&str> = out.lines().skip(1).collect();
    assert_eq!(rows.len(), 1, "{out}");
    assert!(
        rows[0].starts_with("alice") && rows[0].ends_with("  tcr login"),
        "{out}"
    );
}

//! `tcr cloud`: Claude cloud machines (claude.ai/code sessions) on any account signed in for it.
//!
//! A machine runs on Anthropic's side and is paid by the account that started it; nothing here
//! goes through the proxy. An account is one that `tcr cloud login` saved, or the one Claude Code
//! is signed in with on this Mac ([`MacLogin`]), which is read and never saved.
//!
//! The work is split by what it acts on: [`machines`] lists, sends to, stops and closes machines,
//! [`log`] reads one, [`start`] starts one on the account with the most room, and [`launchers`]
//! holds the launchers a start fires.
//!
//! Every verb returns a [`Reply`] and prints nothing, except `log`, which hands over its text as
//! it arrives because `--follow` runs for as long as the machine does.

use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use anyhow::{Context as _, anyhow, bail};
use futures::future::join_all;
use serde_json::Value;
use tcr_status_wire::CloudUse;
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

use self::log::NoPlace;
use self::machines::{Fleet, Listing, Reach};
use crate::base::identity::mint_name;
use crate::clients::claude_code_login::read_login_for_launch;
use crate::clients::cloud::{API_BASE, CloudClient, CloudError, CloudId};
use crate::clients::mac_login::{MacAccount, MacLogin, MacLoginError};
use crate::clients::oauth::{
    OAuthError, Profile, TOKEN_ENDPOINT, Tokens, is_expiring_soon, refresh_access_token_at,
};
use crate::stores::cloud::{
    Action, ActionLine, CloudFile, CloudLogin, CloudStore, NoLogin, Outcome, SeenTask,
    StartedMachine, places_key,
};

mod launchers;
mod log;
mod look;
mod machines;
mod start;
#[cfg(test)]
mod tests;
mod wait;

pub use launchers::{NewLauncher, Repo};
pub use machines::MachineId;

/// The longest between a start and the time its machine was created, clocks apart included.
const START_TAKES_MS: i64 = 2 * 60 * 1000;

/// How long an organization is passed over after it had no place for a machine. Its answer names no
/// time, only "a few minutes".
const NO_PLACE_MS: i64 = 5 * 60 * 1000;

/// The longest task kept of a machine.
const TASK_CHARS: usize = 80;

/// How long `tcr status` waits for the session lists.
const STATUS_WAIT: Duration = Duration::from_secs(3);

/// Exit code: the machine is closed, or there is none.
const GONE: i32 = 10;
/// Exit code: the machine was not done, or did not stop, within the time given.
const BUSY: i32 = 11;
/// Exit code: every account is at its start limit, or a message was dropped because its
/// organization has too many machines at work.
const AT_LIMIT: i32 = 12;
/// Exit code: no such cloud login, or Anthropic refuses it.
const LOGIN: i32 = 13;
/// Exit code: the account has no GitHub connection, which a start with a repository needs.
const GITHUB: i32 = 14;

/// An error with an exit code of its own.
#[derive(Debug, thiserror::Error)]
#[error("{why}")]
struct Coded {
    code: i32,
    why: String,
}

fn coded(code: i32, why: String) -> anyhow::Error {
    Coded { code, why }.into()
}

/// The exit code for `why`: 1 unless it is one of the kinds a script can act on.
pub fn exit_code(why: &anyhow::Error) -> i32 {
    if let Some(coded) = why.downcast_ref::<Coded>() {
        return coded.code;
    }
    if why.is::<DeadLogin>() || why.is::<NoLogin>() {
        return LOGIN;
    }
    if let Some(why) = why.downcast_ref() {
        return mac_code(why);
    }
    if why.is::<start::AllAtLimit>() {
        return AT_LIMIT;
    }
    match why.downcast_ref() {
        Some(CloudError::Refused { status: 401, .. }) => LOGIN,
        Some(CloudError::Refused { status: 409, .. }) => BUSY,
        _ => 1,
    }
}

/// [`exit_code`] for the login of this Mac. That Anthropic did not say whose it is can pass by
/// itself, so it does not ask for a sign-in.
const fn mac_code(why: &MacLoginError) -> i32 {
    match why {
        MacLoginError::Unnamed(_) => 1,
        _ => LOGIN,
    }
}

/// An error of a call about one machine, where a 404 means that there is no such machine. On a list
/// it would mean that the API changed, so [`exit_code`] does not read it that way.
fn about_machine(why: CloudError) -> anyhow::Error {
    if matches!(why, CloudError::Refused { status: 404, .. }) {
        return coded(GONE, why.to_string());
    }
    why.into()
}

/// An error of a call that saves or fires a launcher. Without a GitHub connection Anthropic answers
/// 401 to one with a repository. The sign-in is fine then, and another one would change nothing.
fn about_launcher(why: CloudError) -> anyhow::Error {
    if !why.is_github_missing() {
        return why.into();
    }
    coded(
        GITHUB,
        format!(
            "connect GitHub for this account: open https://claude.ai/code as it, choose this \
             login's organization there and connect GitHub. The cloud login itself is fine. {why}"
        ),
    )
}

/// One exit code for several results: 0 when all are 0, the code the failures share, else 1.
fn shared_code(codes: impl IntoIterator<Item = i32>) -> i32 {
    codes
        .into_iter()
        .filter(|code| *code != 0)
        .reduce(|one, other| if one == other { one } else { 1 })
        .unwrap_or(0)
}

/// What a verb has to say.
#[derive(Debug, Default)]
pub struct Reply {
    /// For stdout.
    pub out: String,
    /// For stderr, one line each.
    pub notes: Vec<String>,
    /// The exit code. Not 0 when part of the work failed, though `out` holds the rest.
    pub code: i32,
}

impl Reply {
    fn of(out: impl Into<String>) -> Self {
        Self {
            out: out.into(),
            ..Self::default()
        }
    }

    fn json(value: &Value) -> anyhow::Result<Self> {
        Ok(Self::of(serde_json::to_string_pretty(value)?))
    }
}

/// Where an account's login comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Source {
    Saved,
    ThisMac,
}

impl Source {
    const fn words(self) -> &'static str {
        match self {
            Self::Saved => "tcr cloud login",
            Self::ThisMac => "this Mac",
        }
    }
}

/// One account the verbs can act as.
#[derive(Clone, Debug)]
struct Account {
    name: String,
    account_uuid: String,
    org_uuid: Option<String>,
    /// What its machines at work are counted by ([`places_key`]).
    places_key: String,
    source: Source,
}

impl Account {
    fn saved(login: &CloudLogin) -> Self {
        Self {
            name: login.name.clone(),
            account_uuid: login.account_uuid.clone(),
            org_uuid: login.org_uuid.clone(),
            places_key: places_key(
                &login.account_uuid,
                login.org_uuid.as_deref(),
                login.org_name.as_deref(),
            ),
            source: Source::Saved,
        }
    }
}

/// The verbs, over one store and one API.
pub struct Cloud {
    store: CloudStore,
    /// The login Claude Code holds on this Mac.
    mac: Arc<MacLogin>,
    /// The account of `mac`, once it was read and when no saved login is of the same one. Kept for
    /// the whole run, so its name cannot pass to a login that is saved meanwhile.
    mac_account: OnceLock<Account>,
    /// Whether it was said that `mac` cannot be used.
    mac_told: AtomicBool,
    http: reqwest::Client,
    api_base: String,
    token_endpoint: String,
    /// Between two looks at a machine that is being stopped or followed.
    poll: Duration,
    /// Between two looks at the machines `wait` waits for.
    wait_poll: Duration,
    /// How long a stop waits for the machine to confirm it.
    stop_wait: Duration,
    /// How long a send looks whether its message was dropped.
    send_wait: Duration,
}

/// A login whose refresh token Anthropic no longer takes. Its own type because a start that
/// chooses its own account passes over one.
#[derive(Debug, thiserror::Error)]
#[error(
    "Anthropic no longer accepts the cloud login '{0}': run `tcr cloud login` and sign in as it"
)]
struct DeadLogin(String);

impl Cloud {
    /// The live API, and the logins beside `config_file`.
    pub fn new(config_file: &Path) -> anyhow::Result<Self> {
        // No ambient proxy: inside a `tcr run` shell it is tcr itself, which would put one of its
        // pool accounts on the request.
        let http = crate::base::http_client::builder()
            .no_proxy()
            .build()
            .context("building the HTTP client")?;
        Ok(Self {
            store: CloudStore::beside(config_file),
            mac: Arc::new(MacLogin::new(&http, API_BASE, read_login_for_launch)),
            mac_account: OnceLock::new(),
            mac_told: AtomicBool::new(false),
            http,
            api_base: API_BASE.to_string(),
            token_endpoint: TOKEN_ENDPOINT.to_string(),
            poll: Duration::from_secs(2),
            wait_poll: Duration::from_secs(10),
            stop_wait: Duration::from_secs(30),
            send_wait: Duration::from_secs(10),
        })
    }

    /// Sign an account in through the browser and save it for the other verbs.
    pub async fn login(&self) -> anyhow::Result<Reply> {
        let (tokens, profile) = crate::verbs::login::cloud_sign_in().await?;
        let name = self.save_login(tokens, profile).await?;
        Ok(Reply::of(format!("Saved the cloud login '{name}'.")))
    }

    async fn save_login(&self, tokens: Tokens, profile: Profile) -> anyhow::Result<String> {
        let (Some(name), Some(account_uuid)) = (profile.email, profile.account_uuid) else {
            bail!("Anthropic did not say whose login this is, so it was not saved; sign in again");
        };
        let refresh_token = tokens
            .refresh_token
            .context("the sign-in brought no refresh token")?;
        let login = CloudLogin {
            name,
            account_uuid,
            org_uuid: profile.org_uuid,
            org_name: profile.org_name,
            access_token: tokens.access_token,
            refresh_token,
            expires_at: tokens.expires_at_ms,
        };
        self.store.update(|file| file.save_login(login)).await
    }

    /// Every login, its machines, its starts in the past hour, and its limit if it is at one.
    pub async fn accounts(&self) -> anyhow::Result<Reply> {
        let fleet = self.fleet(self.logins(None).await?, Reach::Recent).await?;
        let file = self.store.read()?;
        let now = crate::now_ms();
        let accounts = self.accounts_in(&file);
        let listed = listed_starts(&accounts, &fleet, now);
        let mut rows = vec![row([
            "ACCOUNT",
            "WORKING",
            "WITH HELPERS",
            "OPEN",
            "STARTS (1H)",
            "AT ITS LIMIT UNTIL",
            "LOGIN",
        ])];
        for login in &accounts {
            let silent = fleet.failed(&login.name);
            let count = fleet.count(&login.name);
            let shown = |count: usize| {
                if silent {
                    "?".to_string()
                } else {
                    count.to_string()
                }
            };
            // The count is the person's, so one login of theirs that is silent leaves it open.
            let known = starts(&file, &listed, &login.account_uuid, now);
            let mut theirs = accounts
                .iter()
                .filter(|other| other.account_uuid == login.account_uuid);
            let starts = match (theirs.any(|other| fleet.failed(&other.name)), known) {
                (true, 0) => "?".to_string(),
                (true, _) => format!("{known}+"),
                (false, _) => known.to_string(),
            };
            rows.push(vec![
                login.name.clone(),
                shown(count.working),
                shown(count.helpers),
                shown(count.open),
                starts,
                file.benched(&login.account_uuid, now)
                    .map_or_else(|| "-".to_string(), |until| clock(until, now)),
                login.source.words().to_string(),
            ]);
        }
        let mut notes = fleet.notes();
        for login in &accounts {
            if let Some(until) = file.benched(&login.places_key, now) {
                notes.push(format!(
                    "{}: its organization had no place for a machine, so until {} a start goes \
                     there only when no other account can take it",
                    login.name,
                    clock(until, now)
                ));
            }
        }
        Ok(Reply {
            out: table(&rows),
            notes,
            code: fleet.code(),
        })
    }

    /// Keep what was learned on the way: tasks by machine, and refusals by login. The verb that
    /// learned it goes on without, so a file that cannot be written is a warning.
    async fn remember(&self, tasks: Vec<(String, String)>, no_place: Vec<(String, NoPlace)>) {
        let now = crate::now_ms();
        let full: Vec<(String, i64)> = no_place
            .into_iter()
            .filter(|(_, refusal)| refusal.organization)
            .map(|(login, refusal)| (login, refusal.at_ms.unwrap_or(now) + NO_PLACE_MS))
            .filter(|(_, until)| *until > now)
            .collect();
        if tasks.is_empty() && full.is_empty() {
            return;
        }
        let saved = self
            .store
            .update(|file| {
                for (id, task) in tasks {
                    file.tasks.insert(id, SeenTask { task, at_ms: now });
                }
                for (login, until) in full {
                    let Ok(key) = self.account_in(file, &login).map(|one| one.places_key) else {
                        // It was removed meanwhile.
                        continue;
                    };
                    let known = file.benched_until.entry(key).or_insert(until);
                    *known = until.max(*known);
                }
            })
            .await;
        if let Err(why) = saved {
            eprintln!("[tcr] warning: what the machines said was not kept: {why:#}");
        }
    }

    /// Add a line to the action record. The action itself is done by now, so a record that cannot
    /// be written is a warning and not its failure.
    async fn record(
        &self,
        action: Action,
        account: &str,
        machine: Option<&CloudId>,
        outcome: Outcome,
    ) {
        let line = ActionLine {
            t: crate::now_ms(),
            account: account.to_string(),
            machine: machine.map(ToString::to_string),
            action,
            outcome,
        };
        if let Err(why) = self.store.record(&line).await {
            eprintln!("[tcr] warning: the cloud action record was not written: {why:#}");
        }
    }

    /// The machines of every login in `file`, for `tcr status`.
    async fn count_use(&self, file: &CloudFile, limit: Duration) -> CloudUse {
        let asked = file
            .logins
            .iter()
            .map(|login| self.sessions_within(file, &login.name, limit));
        let answers = join_all(asked).await;
        let mut cloud = CloudUse::default();
        let mut errors = Vec::new();
        for (login, answer) in file.logins.iter().zip(answers) {
            match answer {
                Ok(listing) => {
                    let (working, open) = machines::working_and_open(&listing.sessions);
                    cloud.accounts += 1;
                    cloud.partial |= listing.is_partial();
                    cloud.working += working;
                    cloud.open += open;
                }
                Err(why) => {
                    let why = one_line(&format!("{why:#}"), 120);
                    errors.push(format!("{}: {why}", login.name));
                }
            }
        }
        cloud.error = (!errors.is_empty()).then(|| errors.join("; "));
        cloud
    }

    /// The sessions of `login`, if they arrive within `limit`.
    ///
    /// It never refreshes a token: the limit could cut a refresh off after Anthropic has spent
    /// the old token and before the new one is saved, and the login would be dead.
    async fn sessions_within(
        &self,
        file: &CloudFile,
        login: &str,
        limit: Duration,
    ) -> anyhow::Result<Listing> {
        let Some(client) = self.fresh_client(file, login)? else {
            bail!("its sign-in needs renewing, which `tcr cloud machines` does");
        };
        tokio::time::timeout(limit, machines::all_sessions(&client, Reach::Brief))
            .await
            .map_err(|_| anyhow!("no answer within {limit:?}"))?
            .map_err(anyhow::Error::from)
    }

    /// The environments a machine can start in.
    pub async fn environments(&self, account: Option<&str>, json: bool) -> anyhow::Result<Reply> {
        let client = self.client_for(&self.one_login(account).await?).await?;
        let body = client.get("/v1/environment_providers").await?;
        if json {
            return Reply::json(&body);
        }
        let mut rows = vec![row(["ID", "NAME", "KIND", "STATE"])];
        for environment in list(&body, "environments") {
            rows.push(row(["environment_id", "name", "kind", "state"]
                .map(|key| environment[key].as_str().unwrap_or("-"))));
        }
        Ok(Reply::of(table(&rows)))
    }

    /// The login `account` names, or the only one there is.
    async fn one_login(&self, account: Option<&str>) -> anyhow::Result<String> {
        let names = self.logins(account).await?;
        match names.as_slice() {
            [only] => Ok(only.clone()),
            several => Err(anyhow!(
                "there are several cloud logins; name one with --account: {}",
                several.join(", ")
            )),
        }
    }

    /// The login `account` names, or all of them. Never empty.
    ///
    /// The login of this Mac is read unless `account` names a saved one. When it cannot be used,
    /// that is an error only if nothing else is left.
    async fn logins(&self, account: Option<&str>) -> anyhow::Result<Vec<String>> {
        let file = self.store.read()?;
        if let Some(name) = account
            && file.login(name).is_ok()
        {
            return Ok(vec![name.to_string()]);
        }
        let no_mac = match self.mac.account().await {
            Ok(mac) => {
                self.take_mac(&file, &mac);
                None
            }
            Err(why) => Some(why),
        };
        let names: Vec<String> = self
            .accounts_in(&file)
            .into_iter()
            .map(|one| one.name)
            .collect();
        if names.is_empty() {
            return Err(no_logins(&no_mac.unwrap_or(MacLoginError::Absent)));
        }
        if let Some(why) = &no_mac {
            self.tell(why);
        }
        match account {
            None => Ok(names),
            Some(name) if names.iter().any(|one| one == name) => Ok(vec![name.to_string()]),
            Some(name) => Err(NoLogin(format!(
                "no cloud login is called '{name}'; there is {}. `tcr cloud login` adds one",
                names.join(", ")
            ))
            .into()),
        }
    }

    /// Count the account of this Mac among the others, unless a saved login is of the same one:
    /// that one is used then, because tcr can renew it.
    fn take_mac(&self, file: &CloudFile, mac: &MacAccount) {
        let (org_uuid, org_name) = (mac.org_uuid.as_deref(), mac.org_name.as_deref());
        let is_saved = |login: &CloudLogin| login.is_of(&mac.account_uuid, org_uuid, org_name);
        if file.logins.iter().any(is_saved) {
            return;
        }
        self.mac_account.get_or_init(|| {
            let taken = file.logins.iter().map(|login| login.name.clone()).collect();
            Account {
                name: mint_name(&mac.email, org_name, org_uuid, &taken),
                account_uuid: mac.account_uuid.clone(),
                org_uuid: mac.org_uuid.clone(),
                places_key: places_key(&mac.account_uuid, org_uuid, org_name),
                source: Source::ThisMac,
            }
        });
    }

    /// The saved logins, then the one of this Mac if [`Self::logins`] has found it. It stands last
    /// so that a start, which takes the first of equals, prefers an account other than the Mac's.
    fn accounts_in(&self, file: &CloudFile) -> Vec<Account> {
        let saved = file.logins.iter().map(Account::saved);
        saved.chain(self.mac_account.get().cloned()).collect()
    }

    fn account_in(&self, file: &CloudFile, name: &str) -> anyhow::Result<Account> {
        match self.mac_account.get().filter(|mac| mac.name == name) {
            Some(mac) => Ok(mac.clone()),
            None => file.login(name).map(Account::saved),
        }
    }

    /// Say once why the login of this Mac is left out. Not being signed in is no news.
    fn tell(&self, why: &MacLoginError) {
        if *why != MacLoginError::Absent && !self.mac_told.swap(true, Ordering::Relaxed) {
            eprintln!("[tcr] warning: {why}. Going on without it.");
        }
    }

    /// The login that started a machine, if it is signed in now. A name alone does not say: Claude
    /// Code can be signed in to another organization of the same person since.
    async fn owner(&self, file: &CloudFile, started: &StartedMachine) -> Option<String> {
        let find = || {
            self.accounts_in(file).into_iter().find(|one| {
                one.name == started.login
                    && (started.org_uuid.is_none() || started.org_uuid == one.org_uuid)
            })
        };
        if let Some(owner) = find() {
            return Some(owner.name);
        }
        // Without any login the caller's own look for one fails, and says so.
        self.logins(None).await.ok()?;
        find().map(|owner| owner.name)
    }

    /// Why a machine that no login has may still be there, if there is a reason to think so.
    async fn may_be_hidden(&self, started: Option<&StartedMachine>) -> Option<String> {
        let started = started.map(|started| {
            format!(
                "it was started on {}, which is not signed in here now",
                started.login
            )
        });
        let no_mac = self.mac.account().await.err();
        let no_mac = no_mac.filter(|why| *why != MacLoginError::Absent);
        let whys: Vec<String> = started
            .into_iter()
            .chain(no_mac.map(|why| why.to_string()))
            .collect();
        (!whys.is_empty()).then(|| whys.join("; "))
    }

    /// The API as `login`, unless its token in `file` is about to expire.
    fn fresh_client(&self, file: &CloudFile, login: &str) -> anyhow::Result<Option<CloudClient>> {
        let login = file.login(login)?;
        let fresh = !is_expiring_soon(Some(login.expires_at), crate::now_ms());
        Ok(fresh.then(|| CloudClient::new(&self.http, &self.api_base, &login.access_token)))
    }

    /// The API as `login`, with a token that is good for at least five more minutes.
    ///
    /// A refresh happens under the store's lock and starts by reading the file again: of two
    /// processes that find the same token expired, the second finds the first one's new token.
    ///
    /// The token of this Mac's login is read and never refreshed ([`MacLogin`]).
    async fn client_for(&self, login: &str) -> anyhow::Result<CloudClient> {
        if self.mac_account.get().is_some_and(|mac| mac.name == login) {
            let token = self.mac.token(None).await?;
            return Ok(CloudClient::as_mac(
                &self.http,
                &self.api_base,
                &token,
                &self.mac,
            ));
        }
        if let Some(client) = self.fresh_client(&self.store.read()?, login)? {
            return Ok(client);
        }
        let mut locked = self.store.lock().await?;
        if let Some(client) = self.fresh_client(&locked.file, login)? {
            return Ok(client);
        }
        let spent = locked.file.login(login)?.refresh_token.clone();
        let tokens = match refresh_access_token_at(&self.http, &spent, &self.token_endpoint).await {
            Ok(tokens) => tokens,
            Err(OAuthError::AuthRejected { .. }) => {
                return Err(DeadLogin(login.to_string()).into());
            }
            Err(OAuthError::Transient(why)) => bail!(
                "could not refresh the cloud login '{login}': {}",
                why.replace(&spent, "[token]")
            ),
        };
        let client = CloudClient::new(&self.http, &self.api_base, &tokens.access_token);
        if let Some(row) = locked.file.logins.iter_mut().find(|row| row.name == login) {
            row.access_token = tokens.access_token;
            row.refresh_token = tokens.refresh_token.unwrap_or(spent);
            row.expires_at = tokens.expires_at_ms;
        }
        locked.save()?;
        Ok(client)
    }
}

/// What every verb says when there is no login at all, with `why` there is none on this Mac.
fn no_logins(why: &MacLoginError) -> anyhow::Error {
    let text = match why {
        MacLoginError::Absent => "no cloud login yet: sign in to Claude Code on this Mac, or run \
                                  `tcr cloud login`"
            .to_string(),
        why => format!("no cloud login: {why}. Or run `tcr cloud login`"),
    };
    coded(mac_code(why), text)
}

/// What `tcr status` says about cloud machines. `None` with no saved login beside `config_file`,
/// and then nothing is asked and nothing is written. The login of this Mac is not counted: reading
/// it can open a Keychain dialog, and TcrBar runs status every few seconds.
pub(crate) async fn in_use(config_file: &Path) -> Option<CloudUse> {
    let store = CloudStore::beside(config_file);
    use_of(&store, || Cloud::new(config_file), STATUS_WAIT).await
}

/// [`in_use`] over `store`. `cloud` builds the HTTP client, which is worth its cost only when a
/// login has to be asked.
async fn use_of(
    store: &CloudStore,
    cloud: impl FnOnce() -> anyhow::Result<Cloud>,
    limit: Duration,
) -> Option<CloudUse> {
    let unknown = |why: &anyhow::Error| {
        Some(CloudUse {
            error: Some(format!("{why:#}")),
            ..CloudUse::default()
        })
    };
    let file = match store.read() {
        Ok(file) => file,
        Err(why) => return unknown(&why),
    };
    if file.logins.is_empty() {
        return None;
    }
    let now = crate::now_ms();
    if let Some(recent) = store.recent_use(now) {
        return Some(recent);
    }
    let count = match cloud() {
        Ok(cloud) => cloud.count_use(&file, limit).await,
        Err(why) => return unknown(&why),
    };
    if let Err(why) = store.save_use(now, &count) {
        tracing::warn!(error = %why, "the cloud count was not kept for the next status");
    }
    Some(count)
}

/// The machines launchers started in the past hour: by account UUID, then by machine, when it was
/// created.
type Listed = HashMap<String, BTreeMap<String, i64>>;

/// [`Listed`] from the launchers' lists, whoever fired them: a machine another tool started counts
/// like one of tcr's.
fn listed_starts(accounts: &[Account], fleet: &Fleet, now_ms: i64) -> Listed {
    let mut listed = Listed::new();
    for login in accounts {
        listed
            .entry(login.account_uuid.clone())
            .or_default()
            .extend(fleet.launched(&login.name, now_ms));
    }
    listed
}

/// The starts in the past hour to hold against `account_uuid`: the machines listed and the starts
/// tcr recorded, each once. A start that brought no id, because it is still being made or its
/// answer was lost, is taken for a listed machine that tcr cannot name and that was created within
/// [`START_TAKES_MS`] of it.
fn starts(file: &CloudFile, listed: &Listed, account_uuid: &str, now_ms: i64) -> usize {
    let mut machines = listed.get(account_uuid).cloned().unwrap_or_default();
    let mut unnamed = Vec::new();
    for start in file.starts_last_hour(account_uuid, now_ms) {
        match &start.machine {
            Some(id) => {
                machines.insert(id.clone(), start.at_ms);
            }
            None => unnamed.push(start.at_ms),
        }
    }
    let mut strange: Vec<i64> = machines
        .iter()
        .filter(|(id, _)| !file.machines.contains_key(*id))
        .map(|(_, at)| *at)
        .collect();
    let mut count = machines.len();
    for at in unnamed {
        match strange
            .iter()
            .position(|created| (created - at).abs() <= START_TAKES_MS)
        {
            Some(same) => {
                strange.swap_remove(same);
            }
            None => count += 1,
        }
    }
    count
}

/// The time under `key`, in epoch milliseconds.
fn time_at(body: &Value, key: &str) -> Option<i64> {
    let at = OffsetDateTime::parse(body[key].as_str()?, &Rfc3339).ok()?;
    Some((at.unix_timestamp_nanos() / 1_000_000) as i64)
}

/// The array under `key`, or nothing.
fn list<'a>(body: &'a Value, key: &str) -> &'a [Value] {
    body[key].as_array().map_or_default(Vec::as_slice)
}

/// The id under `key`, when it is there and safe in a request path.
fn id_at(body: &Value, key: &str) -> Option<CloudId> {
    body[key].as_str()?.parse().ok()
}

/// One table row of cleaned cells.
fn row<const N: usize>(cells: [&str; N]) -> Vec<String> {
    cells.map(|cell| one_line(cell, 60)).to_vec()
}

/// Columns two spaces apart, each as wide as its widest cell, with no trailing spaces.
fn table(rows: &[Vec<String>]) -> String {
    let columns = rows.iter().map(Vec::len).max().unwrap_or(0);
    let widest = |column: usize| {
        rows.iter()
            .filter_map(|row| row.get(column))
            .map(|cell| cell.chars().count())
            .max()
            .unwrap_or(0)
    };
    let widths: Vec<usize> = (0..columns).map(widest).collect();
    rows.iter()
        .map(|row| {
            let line: String = row
                .iter()
                .zip(widths.iter().copied())
                .map(|(cell, width)| format!("{cell:<width$}  "))
                .collect();
            line.trim_end().to_string()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// `text` on one line of at most `max` characters. Control characters become spaces: titles and
/// logs come from a machine that ran somebody's code, and an escape sequence must not reach the
/// terminal.
fn one_line(text: &str, max: usize) -> String {
    let spaced: String = text
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect();
    let line = spaced.split_whitespace().collect::<Vec<_>>().join(" ");
    if line.chars().count() <= max {
        return line;
    }
    let cut: String = line.chars().take(max.saturating_sub(1)).collect();
    format!("{cut}…")
}

/// The first words of a task, as they are kept and shown.
fn task_words(text: &str) -> String {
    // Before the cut, which could leave half a key that no longer looks like one.
    one_line(&blank_keys(text), TASK_CHARS)
}

/// How the keys people paste into a task begin: those of Anthropic and `OpenAI`, GitHub, Slack and
/// AWS.
const KEY_STARTS: [&str; 6] = ["sk-", "ghp_", "gho_", "github_pat_", "xox", "AKIA"];

/// `text` on one line, with `[key]` for each word that looks like a key, and for what follows
/// `Bearer`.
fn blank_keys(text: &str) -> String {
    let mut after_bearer = false;
    let words: Vec<&str> = text
        .split(|c: char| c.is_whitespace() || c.is_control())
        .filter(|word| !word.is_empty())
        .map(|word| {
            let blank = after_bearer || holds_key(word);
            after_bearer = word
                .trim_end_matches(|c: char| !c.is_alphanumeric())
                .to_lowercase()
                .ends_with("bearer");
            if blank { "[key]" } else { word }
        })
        .collect();
    words.join(" ")
}

/// Whether a key begins in `word`: at its start, or after a sign such as `=` or a quote. The `sk-`
/// of `task-list` is none.
fn holds_key(word: &str) -> bool {
    KEY_STARTS.iter().any(|start| {
        word.match_indices(start).any(|(at, _)| {
            let before = word[..at].chars().next_back();
            before.is_none_or(|c| !c.is_alphanumeric())
        })
    })
}

/// `text` with its line breaks and no other control characters, for the same reason.
fn printable(text: &str) -> String {
    text.chars()
        .filter(|c| matches!(c, '\n' | '\t') || !c.is_control())
        .collect()
}

/// A length of time as `1h2m`, `13m27s` or `8s`, rounded up to the second.
fn length(ms: i64) -> String {
    let seconds = ms.max(0).saturating_add(999) / 1000;
    let (hours, minutes, seconds) = (seconds / 3600, seconds / 60 % 60, seconds % 60);
    match (hours, minutes) {
        (0, 0) => format!("{seconds}s"),
        (0, _) => format!("{minutes}m{seconds}s"),
        _ => format!("{hours}h{minutes}m"),
    }
}

/// The length `text` starts with, as `13m27s`, `30m` or `1h`, in milliseconds.
fn leading_length(text: &str) -> Option<i64> {
    let mut total: i64 = 0;
    let mut number: Option<i64> = None;
    for c in text.chars() {
        if let Some(digit) = c.to_digit(10) {
            let tens = number.unwrap_or(0).saturating_mul(10);
            number = Some(tens.saturating_add(i64::from(digit)));
            continue;
        }
        let unit = match c {
            'h' => 3_600_000,
            'm' => 60_000,
            's' => 1000,
            _ => break,
        };
        total = total.saturating_add(number.take()?.saturating_mul(unit));
    }
    (total > 0).then_some(total)
}

/// A time limit as typed: `90s`, `30m`, `1h30m`.
pub fn parse_length(text: &str) -> Result<Duration, String> {
    let whole = text.ends_with(['h', 'm', 's'])
        && text
            .chars()
            .all(|c| c.is_ascii_digit() || matches!(c, 'h' | 'm' | 's'));
    leading_length(text)
        .filter(|_| whole)
        .map(|ms| Duration::from_millis(ms.unsigned_abs()))
        .ok_or_else(|| "give a time such as 90s, 30m or 1h30m".to_string())
}

/// A moment to come, as `14:03 UTC (in 13m27s)`.
fn clock(at_ms: i64, now_ms: i64) -> String {
    let wait = length(at_ms - now_ms);
    OffsetDateTime::from_unix_timestamp(at_ms / 1000).map_or_else(
        |_| format!("in {wait}"),
        |at| format!("{:02}:{:02} UTC (in {wait})", at.hour(), at.minute()),
    )
}

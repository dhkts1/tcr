//! `tcr cloud`: Claude cloud machines (claude.ai/code sessions) on any account signed in for it.
//!
//! A machine runs on Anthropic's side and is paid by the account that started it; nothing here
//! goes through the proxy. An account is one that `tcr login` or `tcr cloud login` signed in, or the one Claude Code
//! is signed in with on this Mac ([`MacLogin`]), which is read and never saved.
//!
//! The work is split by what it acts on: [`machines`] lists, sends to, stops and closes machines,
//! [`log`] reads one, [`start`] starts one on the account with the most room, and [`launchers`]
//! holds the launchers a start fires, made in one of the [`environments`].
//!
//! Every verb returns a [`Reply`] and prints nothing, except `log`, which hands over its text as
//! it arrives because `--follow` runs for as long as the machine does.

use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use anyhow::{Context as _, anyhow, bail};
use futures::FutureExt as _;
use futures::future::{join, join_all};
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
    OAuthError, TOKEN_ENDPOINT, is_expired, is_expiring_soon, refresh_access_token_at,
};
use crate::stores::cloud::{
    Action, ActionLine, CloudFile, CloudLogin, CloudStore, LockedCloud, NoLogin, Outcome, SeenTask,
    StartedMachine, places_key,
};
use crate::verbs::login::day_of;

mod environments;
mod launchers;
mod log;
mod look;
mod machines;
mod sign_in;
mod start;
#[cfg(test)]
mod tests;
mod wait;

pub use environments::{BaseUrl, NewEnvironment, SecretHeader};
pub use launchers::{NewLauncher, Repo};
pub use machines::{MachineId, Only};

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
    if why.is::<DeadLogin>() || why.is::<EndedLogin>() || why.is::<NoLogin>() {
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

/// [`exit_code`] for the login of this Mac: [`LOGIN`] when only the person can mend it, by a sign-in
/// or by opening Claude Code. The rest can pass by itself.
const fn mac_code(why: &MacLoginError) -> i32 {
    match why {
        MacLoginError::Absent | MacLoginError::NoScope | MacLoginError::Stale => LOGIN,
        MacLoginError::Switched | MacLoginError::Unread(_) | MacLoginError::Unnamed(_) => 1,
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
    /// `tcr login`: the login the pool serves messages with.
    Pool,
    ThisMac,
}

impl Source {
    const fn words(self) -> &'static str {
        match self {
            Self::Saved => "tcr cloud login",
            Self::Pool => "tcr login",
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
            source: match login.pool_row {
                Some(_) => Source::Pool,
                None => Source::Saved,
            },
        }
    }

    /// What is kept for this person in this organization.
    fn member_key(&self) -> String {
        format!("{} {}", self.account_uuid, self.places_key)
    }

    /// Whether `started` was made with this login. A name can pass to another organization.
    fn has_started(&self, started: &StartedMachine) -> bool {
        self.name == started.login
            && (started.org_uuid.is_none() || started.org_uuid == self.org_uuid)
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
    /// The saved login that is dead and that `mac`, of the same account, stands in for.
    replaced: OnceLock<String>,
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
    "Anthropic no longer accepts the cloud login '{0}': run `tcr cloud login --all`, which asks for \
     every one that needs it, or `tcr cloud login` and sign in as it"
)]
struct DeadLogin(String);

/// A login that has run out and that is not renewed here.
#[derive(Debug, thiserror::Error)]
enum EndedLogin {
    /// One of the pool. Nothing renews one that ended; the proxy, while it runs, renews the others.
    #[error("the login of '{0}' has run out: run `tcr login --account {0}`")]
    Pool(String),
    /// One for 30 days that is saved for cloud machines. Its refresh token is dead by then.
    #[error("the cloud login '{0}' has run out: run `tcr cloud login --all`")]
    Saved(String),
}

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
            replaced: OnceLock::new(),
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

    /// Every login, its machines, its starts in the past hour, its limit if it is at one, and how it
    /// is set up.
    pub async fn accounts(&self) -> anyhow::Result<Reply> {
        let (fleet, mut setups) = join(self.fleet(None, Reach::Recent), self.setups()).await;
        let fleet = fleet?;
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
            "GITHUB",
            "NEW LAUNCHERS IN",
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
            let setup = setups.remove(&login.name);
            let [github, environment] = setup.unwrap_or_default().cells();
            rows.push(vec![
                login.name.clone(),
                shown(count.working),
                shown(count.helpers),
                shown(count.open),
                starts,
                file.benched(&login.account_uuid, now)
                    .map_or_else(|| "-".to_string(), |until| clock(until, now)),
                github,
                environment,
                login_words(login, &file, now),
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
                    let seen = SeenTask {
                        task,
                        at_ms: now,
                        without_prompt: true,
                    };
                    file.tasks.insert(id, seen);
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
            .usable()
            .into_iter()
            .map(|login| self.sessions_within(file, &login.name, limit));
        let answers = join_all(asked).await;
        let mut cloud = CloudUse::default();
        let mut errors = Vec::new();
        for (login, answer) in file.usable().into_iter().zip(answers) {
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
        let no_mac = self.find_mac(&file).await.err();
        let names: Vec<String> = self
            .accounts_in(&file)
            .into_iter()
            .map(|one| one.name)
            .collect();
        if names.is_empty() {
            return Err(no_logins(&no_mac.unwrap_or(MacLoginError::Absent)));
        }
        let Some(name) = account else {
            if let Some(why) = &no_mac {
                self.tell(why);
            }
            return Ok(names);
        };
        if names.iter().any(|one| one == name) {
            return Ok(vec![name.to_string()]);
        }
        match no_mac.filter(|why| *why != MacLoginError::Absent) {
            // It may be the one that was named.
            Some(why) => Err(coded(
                mac_code(&why),
                format!("no saved cloud login is called '{name}', and {why}"),
            )),
            None => Err(NoLogin(format!(
                "no cloud login is called '{name}'; there is {}. `tcr cloud login` adds one",
                names.join(", ")
            ))
            .into()),
        }
    }

    /// The name of this Mac's account, counted among the others from here on. `None` when a saved
    /// login is of the same one: that one is used then, because tcr can renew it.
    async fn find_mac(&self, file: &CloudFile) -> Result<Option<String>, MacLoginError> {
        match self.mac.account().await {
            Ok(mac) if file.usable().iter().any(|login| is_saved_as(login, &mac)) => Ok(None),
            Ok(mac) => {
                self.take_mac(file, &mac);
                Ok(self.mac_account.get().map(|mac| mac.name.clone()))
            }
            Err(why) => match self.mac_account.get() {
                // Found before, so what is asked of it fails under its name.
                Some(mac) => Ok(Some(mac.name.clone())),
                None => Err(why),
            },
        }
    }

    fn take_mac(&self, file: &CloudFile, mac: &MacAccount) {
        let (org_uuid, org_name) = (mac.org_uuid.as_deref(), mac.org_name.as_deref());
        self.mac_account.get_or_init(|| {
            let usable = file.usable().into_iter();
            let taken = usable.map(|login| login.name.clone()).collect();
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
        let saved = file.usable().into_iter().map(|login| {
            let mut one = Account::saved(login);
            if self.replaced.get() == Some(&one.name) {
                one.source = Source::ThisMac;
            }
            one
        });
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
            self.accounts_in(file)
                .into_iter()
                .find(|one| one.has_started(started))
        };
        if let Some(owner) = find() {
            return Some(owner.name);
        }
        // Without any login the caller's own look for one fails, and says so.
        self.logins(None).await.ok()?;
        find().map(|owner| owner.name)
    }

    /// Why the machine `id` may be there though none of the logins asked has it, with the exit code
    /// of that. `None` when it is gone: a script starts the task of such a machine again.
    /// `account` is the only login asked, if one was named.
    async fn may_be_hidden(
        &self,
        file: &CloudFile,
        id: &MachineId,
        account: Option<&str>,
    ) -> Option<(i32, String)> {
        let signed_in = self.accounts_in(file);
        let was_asked = |one: &Account| account.is_none_or(|name| name == one.name);
        let mut recorded = file
            .machines
            .iter()
            .filter(|(machine, _)| id.begins(machine))
            .map(|(_, started)| started)
            .peekable();
        let is_recorded = recorded.peek().is_some();
        let elsewhere = recorded.find(|started| {
            !signed_in
                .iter()
                .any(|one| was_asked(one) && one.has_started(started))
        });
        if is_recorded && elsewhere.is_none() {
            return None;
        }
        // A login that was named is saved or was identified, so the Mac's hides nothing then.
        let no_mac = match account {
            Some(_) => None,
            None => self.mac.account().await.err(),
        };
        let no_mac = no_mac.filter(|why| match why {
            MacLoginError::Absent => false,
            // It has started no machine, unless the record says so.
            MacLoginError::NoScope => elsewhere.is_some(),
            _ => true,
        });
        let elsewhere = elsewhere.map(|started| {
            let login = &started.login;
            let organization = if signed_in.iter().any(|one| one.name == *login) {
                " in another organization"
            } else {
                ""
            };
            let state = match (account, &no_mac) {
                (Some(_), _) => ", which was not asked",
                (None, None) => ", which is not signed in here now",
                // It may be the login that `no_mac` is about.
                (None, Some(_)) => "",
            };
            format!("it was started on {login}{organization}{state}")
        });
        let code = no_mac.as_ref().map_or(LOGIN, mac_code);
        let whys: Vec<String> = elsewhere
            .into_iter()
            .chain(no_mac.map(|why| why.to_string()))
            .collect();
        (!whys.is_empty()).then(|| (code, whys.join("; ")))
    }

    /// Whether calls as `login` are made with the login of this Mac.
    fn is_mac(&self, login: &str) -> bool {
        self.mac_account.get().is_some_and(|mac| mac.name == login)
            || self.replaced.get().is_some_and(|name| name == login)
    }

    async fn mac_client(&self) -> Result<CloudClient, MacLoginError> {
        let token = self.mac.token(None).await?;
        Ok(CloudClient::as_mac(
            &self.http,
            &self.api_base,
            &token,
            &self.mac,
        ))
    }

    /// The API as the login of this Mac, if that is of the same account as `dead`, a saved one that
    /// Anthropic no longer takes.
    async fn stand_in(&self, dead: &CloudLogin) -> Option<CloudClient> {
        let mac = self.mac.account().await.ok()?;
        if !is_saved_as(dead, &mac) {
            return None;
        }
        let client = self.mac_client().await.ok()?;
        self.replaced.get_or_init(|| dead.name.clone());
        Some(client)
    }

    /// The API as `login`, unless its token in `file` is about to expire and tcr can renew it here.
    fn fresh_client(&self, file: &CloudFile, login: &str) -> anyhow::Result<Option<CloudClient>> {
        let login = file.login(login)?;
        let now = crate::now_ms();
        // Renewing a login of the pool is the proxy's work, and its refresh token is spent once.
        let renewable = login.pool_row.is_none() && !login.long_lived;
        if renewable {
            // One that was refused may have a refresh token that still works.
            let fresh = !login.refused && !is_expiring_soon(Some(login.expires_at), now);
            return Ok(fresh.then(|| self.client_of(login, None)));
        }
        if is_expired(Some(login.expires_at), now) {
            return Err(match &login.pool_row {
                Some(row) => EndedLogin::Pool(row.clone()),
                None => EndedLogin::Saved(login.name.clone()),
            }
            .into());
        }
        let saved = file.logins.iter().find(|saved| {
            login.pool_row.is_some()
                && saved.name == login.name
                && !saved.refused
                && !is_expiring_soon(Some(saved.expires_at), now)
        });
        let next = saved.map(|saved| self.client_of(saved, None));
        Ok(Some(self.client_of(login, next)))
    }

    /// The API as `login`, as it stands. When Anthropic refuses it that is kept, for
    /// `tcr cloud login --all` to find, and `next` goes on, the API as another login of the account.
    fn client_of(&self, login: &CloudLogin, next: Option<CloudClient>) -> CloudClient {
        let mend = match &login.pool_row {
            Some(row) => format!("sign in again with `tcr login --account {row}`"),
            None => format!(
                "sign in to '{}' again with `tcr cloud login --all`",
                login.name
            ),
        };
        let (store, refused) = (self.store.clone(), login.clone());
        let note = move || {
            let (store, refused) = (store.clone(), refused.clone());
            let noted = async move {
                let noted = store.update(|file| file.note_refused(&refused)).await;
                if let Err(why) = noted {
                    eprintln!("[tcr] warning: the refused cloud login was not recorded: {why:#}");
                }
            };
            noted.boxed()
        };
        CloudClient::new(&self.http, &self.api_base, &login.access_token)
            .when_refused(mend, note, next)
    }

    /// The API as `login`, with a token that is good for at least five more minutes.
    ///
    /// A refresh happens under the store's lock and starts by reading the file again: of two
    /// processes that find the same token expired, the second finds the first one's new token.
    ///
    /// The token of this Mac's login is read and never refreshed ([`MacLogin`]).
    async fn client_for(&self, login: &str) -> anyhow::Result<CloudClient> {
        if self.is_mac(login) {
            return Ok(self.mac_client().await?);
        }
        let file = self.store.read()?;
        // Nothing renews a login for 30 days, so the one of this Mac is asked before it fails.
        let is_dead = |one: &&CloudLogin| {
            let ended = is_expired(Some(one.expires_at), crate::now_ms());
            one.pool_row.is_none() && one.long_lived && (one.refused || ended)
        };
        if let Some(dead) = file.login(login).ok().filter(is_dead)
            && let Some(client) = self.stand_in(dead).await
        {
            return Ok(client);
        }
        if let Some(client) = self.fresh_client(&file, login)? {
            return Ok(client);
        }
        let mut locked = self.store.lock().await?;
        if self.is_mac(login) {
            return Ok(self.mac_client().await?);
        }
        if let Some(client) = self.fresh_client(&locked.file, login)? {
            return Ok(client);
        }
        let spent = locked.file.login(login)?.refresh_token.clone();
        let tokens = match refresh_access_token_at(&self.http, &spent, &self.token_endpoint).await {
            Ok(tokens) => tokens,
            Err(OAuthError::AuthRejected { .. }) => {
                mark_refused(&mut locked, login);
                // Under the lock still, so that calls at the same time ask for one refresh.
                let stand_in = self.stand_in(locked.file.login(login)?).await;
                return stand_in.ok_or_else(|| DeadLogin(login.to_string()).into());
            }
            Err(OAuthError::Transient(why)) => bail!(
                "could not refresh the cloud login '{login}': {}",
                why.replace(&spent, "[token]")
            ),
        };
        let mut renewed = locked.file.login(login)?.clone();
        renewed.access_token.clone_from(&tokens.access_token);
        let client = self.client_of(&renewed, None);
        if let Some(row) = locked.file.logins.iter_mut().find(|row| row.name == login) {
            row.access_token = tokens.access_token;
            row.refresh_token = tokens.refresh_token.unwrap_or(spent);
            row.expires_at = tokens.expires_at_ms;
            row.refused = false;
        }
        locked.save()?;
        Ok(client)
    }
}

/// Keep that Anthropic refused to renew `login`, for `tcr cloud login --all` to find. The caller
/// says so itself, so a file that cannot be written is a warning.
fn mark_refused(locked: &mut LockedCloud, login: &str) {
    let row = locked.file.logins.iter_mut().find(|row| row.name == login);
    let Some(row) = row.filter(|row| !row.refused) else {
        return;
    };
    row.refused = true;
    if let Err(why) = locked.save() {
        eprintln!("[tcr] warning: the refused cloud login was not recorded: {why:#}");
    }
}

/// The LOGIN cell of `login`: where it comes from, and by when to sign in again if that is soon.
fn login_words(login: &Account, file: &CloudFile, now_ms: i64) -> String {
    let words = login.source.words();
    let tcrs = file.login(&login.name).ok();
    let ends = tcrs
        .filter(|_| login.source != Source::ThisMac)
        .and_then(|login| login.ends_soon(now_ms));
    match ends {
        Some(ends) => format!("{words}, sign in again by {}", day_of(ends)),
        None => words.to_string(),
    }
}

/// Whether the saved `login` is of the same account and organization as the one of this Mac.
fn is_saved_as(login: &CloudLogin, mac: &MacAccount) -> bool {
    login.is_of(
        &mac.account_uuid,
        mac.org_uuid.as_deref(),
        mac.org_name.as_deref(),
    )
}

/// What every verb says when there is no login at all, with `why` there is none on this Mac.
fn no_logins(why: &MacLoginError) -> anyhow::Error {
    let text = match why {
        MacLoginError::Absent => "no cloud login yet: sign in to Claude Code on this Mac, or run \
                                  `tcr login`, or `tcr cloud login --all` for the accounts tcr has"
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
    if file.usable().is_empty() {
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

/// How the keys people paste into a task begin: those of Anthropic and `OpenAI`, GitHub, GitLab,
/// Slack, AWS and Google, and a JSON web token.
const KEY_STARTS: [&str; 12] = [
    "sk-",
    "ghp_",
    "gho_",
    "ghs_",
    "ghu_",
    "github_pat_",
    "glpat-",
    "xox",
    "AKIA",
    ASIA,
    "AIza",
    "eyJ",
];

/// The one start that is a word too.
const ASIA: &str = "ASIA";

/// The fewest letters and digits in a row that no word or name of a branch has with a digit in it.
const KEY_RUN: usize = 16;

/// `text` on one line, with `[key]` for each word that looks like a key, and for what follows
/// `Bearer`.
fn blank_keys(text: &str) -> String {
    let mut after_bearer = false;
    let words: Vec<&str> = text
        .split(|c: char| c.is_whitespace() || c.is_control())
        .filter(|word| !word.is_empty())
        .map(|word| {
            // A sign by itself, as in `Bearer : x`, is not what follows.
            if !word.contains(char::is_alphanumeric) {
                return word;
            }
            let blank = after_bearer || holds_bearer(word) || holds_key(word);
            after_bearer = word
                .trim_end_matches(|c: char| !c.is_alphanumeric())
                .to_lowercase()
                .ends_with("bearer");
            if blank { "[key]" } else { word }
        })
        .collect();
    words.join(" ")
}

/// Whether `word` has both `Bearer` and its key, as `Bearer:x`, `Bearer=x` or `Bearer%20x`. A
/// `bearer-token` is a word.
fn holds_bearer(word: &str) -> bool {
    let word = word.to_ascii_lowercase();
    word.match_indices("bearer").any(|(at, bearer)| {
        let rest = &word[at + bearer.len()..];
        rest.find(char::is_alphanumeric)
            .is_some_and(|key| rest[..key].contains([':', '=', '%']))
    })
}

/// Whether a key begins in `word`: at its start or after a sign such as `=` or a quote, and
/// anywhere if it is as long as keys are. The `sk-` of `task-list` is none.
fn holds_key(word: &str) -> bool {
    KEY_STARTS.iter().any(|start| {
        word.match_indices(start).any(|(at, _)| {
            (*start != ASIA && ends_apart(&word[..at])) || is_long_key(&word[at + start.len()..])
        })
    })
}

/// Whether what comes after `before` is a word of its own: after nothing, a sign, or a sign that
/// is written out, as `%3D` or a `\n` of two characters.
fn ends_apart(before: &str) -> bool {
    let Some(last) = before.chars().next_back() else {
        return true;
    };
    !last.is_alphanumeric()
        || matches!(before.as_bytes(), [.., b'%', high, low]
            if high.is_ascii_hexdigit() && low.is_ascii_hexdigit())
        || [r"\n", r"\r", r"\t"]
            .iter()
            .any(|sign| before.ends_with(sign))
}

/// Whether `rest`, as far as it can be of one key, has [`KEY_RUN`] letters and digits in a row.
fn is_long_key(rest: &str) -> bool {
    let end = rest.find(|c: char| !c.is_ascii_alphanumeric() && !matches!(c, '_' | '-'));
    rest[..end.unwrap_or(rest.len())]
        .split(['_', '-'])
        .any(|run| run.len() >= KEY_RUN && run.contains(|c: char| c.is_ascii_digit()))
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

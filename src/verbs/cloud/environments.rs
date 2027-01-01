//! Environments: where an account's machines run, and who pays for their model calls.
//!
//! In the environment every account has, a machine calls Anthropic and its account pays. One made
//! here sends those calls to an address of the person's own, a relay in front of the local tcr for
//! instance, with a header that says who it is, and whoever answers there picks who pays.
//!
//! The header is a key. It goes to Anthropic in the one request that makes the environment and
//! nowhere else: tcr does not print, log or save it, and the client keeps back an error that
//! repeats it. What a machine prints is another matter: its log can show its variables.

use std::collections::HashMap;
use std::str::FromStr;
use std::time::Duration;

use anyhow::{Context as _, anyhow, bail};
use futures::future::{join, join_all};
use reqwest::header::HeaderName;
use serde_json::{Value, json};

use super::{Cloud, Reply, id_at, list, one_line, row, table};
use crate::clients::cloud::{CloudClient, CloudError, CloudId};
use crate::stores::cloud::CloudFile;

const LIST: &str = "/v1/environment_providers";

const CREATE: &str = "/v1/environment_providers/cloud/create";

/// How long `accounts` waits for what it shows of an account's set-up.
const SETUP_WAIT: Duration = Duration::from_secs(10);

/// The address machines send their model calls to: a host, and a port and a path if it has them.
#[derive(Clone, Debug)]
pub struct BaseUrl {
    url: String,
    host: String,
}

impl FromStr for BaseUrl {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        let url = reqwest::Url::parse(text).map_err(|why| format!("not an address: {why}"))?;
        if url.scheme() != "https" {
            return Err("give an https address: a key travels with each call".to_string());
        }
        let extra = !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some();
        if extra {
            return Err("give a host and a path only; a key goes into the header file".to_string());
        }
        let host = url.host_str().ok_or("the address has no host")?.to_string();
        Ok(Self {
            // Claude Code adds its own `/v1/…`.
            url: url.as_str().trim_end_matches('/').to_string(),
            host,
        })
    }
}

/// The header a machine sends with each model call. No `Debug`: its value is a key.
pub struct SecretHeader {
    name: String,
    value: String,
}

impl SecretHeader {
    /// From the text of a file with one line, `Name: value`. No error quotes the text.
    pub fn read(text: &str) -> anyhow::Result<Self> {
        let mut lines = text.lines().filter(|line| !line.trim().is_empty());
        let (Some(line), None) = (lines.next(), lines.next()) else {
            bail!("the header file must hold one line, `Name: value`");
        };
        let (name, value) = line
            .split_once(':')
            .context("the line of the header file is not `Name: value`")?;
        let (name, value) = (name.trim(), value.trim());
        if HeaderName::from_bytes(name.as_bytes()).is_err() {
            bail!("what stands before the colon in the header file is not a header's name");
        }
        if value.is_empty() || !value.chars().all(|c| c == ' ' || c.is_ascii_graphic()) {
            bail!("the value in the header file is empty or has characters a header cannot have");
        }
        Ok(Self {
            name: name.to_string(),
            value: value.to_string(),
        })
    }
}

/// What `tcr cloud environment create` was given.
pub struct NewEnvironment {
    pub name: String,
    pub base_url: BaseUrl,
    pub header: SecretHeader,
}

/// One environment of an account.
struct Environment {
    id: CloudId,
    name: String,
    is_active: bool,
}

/// Where new launchers of an account are made.
enum Choice<'a> {
    /// In the one that was chosen, or in the only one there is.
    In(&'a Environment),
    /// There are several and none was chosen.
    Open,
    /// The one that was chosen is not active any more.
    Lost(&'a CloudId),
    /// There is none.
    Nowhere,
}

impl<'a> Choice<'a> {
    fn of(environments: &'a [Environment], preferred: Option<&'a CloudId>) -> Self {
        let active: Vec<&Environment> = environments.iter().filter(|one| one.is_active).collect();
        if let Some(id) = preferred {
            let chosen = active.into_iter().find(|one| one.id == *id);
            return chosen.map_or(Self::Lost(id), Self::In);
        }
        match active.as_slice() {
            [] => Self::Nowhere,
            [only] => Self::In(only),
            _ => Self::Open,
        }
    }
}

/// What `accounts` shows of an account's set-up. `None` is not known.
#[derive(Default)]
pub(super) struct Setup {
    github: Option<bool>,
    environment: Option<String>,
}

impl Setup {
    pub(super) fn cells(&self) -> [String; 2] {
        let github = match self.github {
            Some(true) => "linked",
            Some(false) => "not linked",
            None => "?",
        };
        let environment = self.environment.as_deref().unwrap_or("?");
        [github.to_string(), one_line(environment, 40)]
    }
}

impl Cloud {
    /// `tcr cloud environments`: those a machine can start in, and the one new launchers use. What
    /// is set in them can be a key, so `json` does not show it.
    pub async fn environments(&self, account: Option<&str>, json: bool) -> anyhow::Result<Reply> {
        let login = self.one_login(account).await?;
        let body = self.client_for(&login).await?.get(LIST).await?;
        if json {
            return Reply::json(&without_secrets(body));
        }
        let environments = read(&body);
        let preferred = self.preferred(&login)?;
        let used = match Choice::of(&environments, preferred.as_ref()) {
            Choice::In(one) => Some(one.id.as_str()),
            _ => None,
        };
        let mut rows = vec![row(["ID", "NAME", "KIND", "STATE", "NEW LAUNCHERS"])];
        for environment in list(&body, "environments") {
            let cell = |key: &str| environment[key].as_str().unwrap_or("-");
            let id = cell("environment_id");
            rows.push(row([
                id,
                cell("name"),
                cell("kind"),
                cell("state"),
                if used == Some(id) { "here" } else { "-" },
            ]));
        }
        Ok(Reply::of(table(&rows)))
    }

    /// `tcr cloud environment create`. New launchers of the account are made in it from then on.
    pub async fn create_environment(
        &self,
        new: NewEnvironment,
        account: Option<&str>,
    ) -> anyhow::Result<Reply> {
        let login = self.one_login(account).await?;
        let client = self.client_for(&login).await?;
        let named = |environments: Vec<Environment>| {
            let mut active = environments.into_iter().filter(|one| one.is_active);
            active.find(|one| one.name == new.name)
        };
        // No route is known that deletes one, and a create whose answer was lost may be repeated.
        if let Some(there) = named(read(&client.get(LIST).await?)) {
            bail!(
                "{login} has an environment '{}' already, {id}: give another name, or use it with \
                 `tcr cloud environment use {id}`",
                one_line(&new.name, 60),
                id = there.id
            );
        }
        let client = client.hiding(&new.header.value);
        let answer = client
            .post(
                CREATE,
                &json!({
                    "name": new.name,
                    "kind": "anthropic_cloud",
                    "description": format!("Made by tcr. Model calls go to {}.", new.base_url.host),
                    "config": {
                        "environment_type": "anthropic",
                        "cwd": "/home/user",
                        "init_script": null,
                        "environment": {
                            "ANTHROPIC_BASE_URL": new.base_url.url,
                            "ANTHROPIC_CUSTOM_HEADERS":
                                format!("{}: {}", new.header.name, new.header.value),
                        },
                        "languages": [],
                        "network_config": {
                            "allowed_hosts": [new.base_url.host],
                            "allow_default_hosts": true,
                        },
                    },
                }),
            )
            .await?;
        // The answer holds the header, so it is not shown when it does not read.
        let id = match id_at(&answer, "environment_id") {
            Some(id) => id,
            None => named(read(&client.get(LIST).await?))
                .map(|one| one.id)
                .context(
                    "the environment was made, but Anthropic did not say its id: find it with \
                     `tcr cloud environments` and choose it with `tcr cloud environment use ID`",
                )?,
        };
        self.prefer(&login, &id).await.with_context(|| {
            format!("{id} was made; choose it with `tcr cloud environment use {id}`")
        })?;
        Ok(Reply::of(format!(
            "Account:     {login}\nEnvironment: {id}\nFrom now on `tcr cloud start` uses launchers \
             in it on this account."
        )))
    }

    /// `tcr cloud environment use ID`: make the account's new launchers there.
    pub async fn use_environment(
        &self,
        id: &CloudId,
        account: Option<&str>,
    ) -> anyhow::Result<Reply> {
        let login = self.one_login(account).await?;
        let environments = read(&self.client_for(&login).await?.get(LIST).await?);
        let Choice::In(chosen) = Choice::of(&environments, Some(id)) else {
            bail!(
                "{login} has no active environment {id}:\n{}",
                lines(&environments)
            );
        };
        self.prefer(&login, id).await?;
        Ok(Reply::of(format!(
            "From now on `tcr cloud start` uses launchers in {id} ({}) on {login}.",
            one_line(&chosen.name, 60)
        )))
    }

    /// The environment chosen for `login`.
    pub(super) fn preferred(&self, login: &str) -> anyhow::Result<Option<CloudId>> {
        let file = self.store.read()?;
        let key = self.account_in(&file, login)?.member_key();
        let id = file.environments.get(&key).map(|id| id.parse::<CloudId>());
        id.transpose().map_err(|why| anyhow!(why))
    }

    async fn prefer(&self, login: &str, id: &CloudId) -> anyhow::Result<()> {
        self.store
            .update(|file| {
                let key = self.account_in(file, login)?.member_key();
                file.environments.insert(key, id.to_string());
                Ok(())
            })
            .await?
    }

    /// The set-up of every account, by name, while their machines are being listed. What cannot be
    /// learned is left open: the lists say what is wrong with a login.
    pub(super) async fn setups(&self) -> HashMap<String, Setup> {
        let file = match self.store.read() {
            Ok(file) => file,
            Err(why) => {
                tracing::warn!(error = %why, "the set-up of the cloud accounts was not read");
                return HashMap::new();
            }
        };
        let saved = join_all(
            file.usable()
                .into_iter()
                .map(|login| self.setup_of(&file, &login.name)),
        );
        let mac = async {
            // Why there is none is said with the lists, which ask for it at the same time.
            let login = self.find_mac(&file).await.ok()??;
            let setup = self.setup_of(&file, &login).await;
            Some((login, setup))
        };
        let (saved, mac) = join(saved, mac).await;
        let names = file.usable().into_iter().map(|login| login.name.clone());
        names.zip(saved).chain(mac).collect()
    }

    async fn setup_of(&self, file: &CloudFile, login: &str) -> Setup {
        let client = match self.client_for(login).await {
            // A refusal of these routes must not make the Mac's login count as run out.
            Ok(client) => client.without_second_try(),
            Err(why) => {
                tracing::warn!(error = %why, login, "its set-up was not asked for");
                return Setup::default();
            }
        };
        let ask = async |path: String| {
            let answer = tokio::time::timeout(SETUP_WAIT, client.get(&path)).await;
            match answer {
                Ok(Ok(body)) => Some(body),
                Ok(Err(why)) => {
                    tracing::warn!(error = %why, login, path, "no answer about its set-up");
                    None
                }
                Err(_) => {
                    tracing::warn!(login, path, "no answer about its set-up in time");
                    None
                }
            }
        };
        let account = self.account_in(file, login).ok();
        let organization = account.and_then(|one| one.org_uuid?.parse::<CloudId>().ok());
        let github = async {
            let path = format!(
                "/api/oauth/organizations/{}/sync/github/auth",
                organization?
            );
            ask(path).await?["is_authenticated"].as_bool()
        };
        let environment = async {
            let environments = read(&ask(LIST.to_string()).await?);
            let preferred = self.preferred(login).ok()?;
            Some(match Choice::of(&environments, preferred.as_ref()) {
                Choice::In(one) => one.name.clone(),
                Choice::Open => "none chosen".to_string(),
                Choice::Lost(id) => format!("{id} is gone"),
                Choice::Nowhere => "none".to_string(),
            })
        };
        let (github, environment) = join(github, environment).await;
        Setup {
            github,
            environment,
        }
    }
}

/// The environment to make a launcher in.
pub(super) async fn environment_for(
    client: &CloudClient,
    preferred: Option<&CloudId>,
) -> anyhow::Result<CloudId> {
    let environments = read(&client.get(LIST).await?);
    match Choice::of(&environments, preferred) {
        Choice::In(one) => Ok(one.id.clone()),
        Choice::Nowhere => Err(anyhow!(
            "this account has no active cloud environment: open https://claude.ai/code as it once"
        )),
        Choice::Lost(id) => Err(lost(id, &environments)),
        Choice::Open => Err(anyhow!(
            "this account has several environments; choose one with `tcr cloud environment use ID`, \
             or make the launcher with `tcr cloud launcher create --environment ID`:\n{}",
            lines(&environments)
        )),
    }
}

/// Another one could have the account pay for what the person wants paid elsewhere.
fn lost(chosen: &CloudId, environments: &[Environment]) -> anyhow::Error {
    anyhow!(
        "the environment chosen for this account, {chosen}, is not active any more; choose with \
         `tcr cloud environment use ID` one of:\n{}",
        lines(environments)
    )
}

/// The environments of one account, as a start needs them.
pub(super) struct Places(Result<Vec<Environment>, CloudError>);

impl Places {
    pub(super) async fn ask(client: &CloudClient) -> Self {
        let answer = client.get(LIST).await.map(|body| read(&body));
        if let Err(why) = &answer {
            tracing::warn!(error = %why, "the environments of a cloud account were not read");
        }
        Self(answer)
    }

    /// Refuse when `chosen` is not active, or that was not learned.
    pub(super) fn require(self, chosen: &CloudId) -> anyhow::Result<Self> {
        let environments = self.0?;
        match Choice::of(&environments, Some(chosen)) {
            Choice::In(_) => Ok(Self(Ok(environments))),
            _ => Err(lost(chosen, &environments)),
        }
    }

    /// Where a machine of a launcher in `environment` runs, and whether that is as `chosen`.
    pub(super) fn describe(
        &self,
        environment: Option<&CloudId>,
        chosen: Option<&CloudId>,
    ) -> String {
        let name = |id: &CloudId| {
            let mut known = self.0.iter().flatten();
            known
                .find(|one| one.id == *id)
                .map_or_else(|| id.to_string(), |one| one_line(&one.name, 60))
        };
        let which = match chosen {
            None => "none is chosen".to_string(),
            Some(chosen) if environment == Some(chosen) => "the chosen one".to_string(),
            Some(chosen) => format!("not the chosen one, {}", name(chosen)),
        };
        let place = environment.map_or_else(|| "not known".to_string(), name);
        format!("{place} ({which})")
    }
}

/// The environments of a list.
fn read(body: &Value) -> Vec<Environment> {
    let rows = list(body, "environments").iter();
    rows.filter_map(|one| {
        Some(Environment {
            id: id_at(one, "environment_id")?,
            name: one["name"].as_str().unwrap_or("-").to_string(),
            is_active: one["state"] == "active",
        })
    })
    .collect()
}

/// The active ones, a line each.
fn lines(environments: &[Environment]) -> String {
    let active = environments.iter().filter(|one| one.is_active);
    let lines: Vec<String> = active
        .map(|one| format!("  {}  {}", one.id, one_line(&one.name, 60)))
        .collect();
    lines.join("\n")
}

/// `body` with `[hidden]` for what an environment sets: the value of each variable, and the script
/// that runs first.
pub(super) fn without_secrets(mut body: Value) -> Value {
    hide_secrets(&mut body);
    body
}

fn hide_secrets(body: &mut Value) {
    match body {
        Value::Object(fields) => {
            for (key, value) in fields {
                match value {
                    value if key != "environment" && key != "init_script" => hide_secrets(value),
                    Value::Object(variables) => {
                        for variable in variables.values_mut() {
                            *variable = json!("[hidden]");
                        }
                    }
                    Value::Null => {}
                    other => *other = json!("[hidden]"),
                }
            }
        }
        Value::Array(items) => items.iter_mut().for_each(hide_secrets),
        _ => {}
    }
}

//! Launchers: what a machine is started from. It names the repositories, the environment, the
//! model and the standing prompt, and a start fires it with the task as text.
//!
//! Creating a launcher attaches every connector the account has (mail, chat) unless the next call
//! clears them, so [`Cloud::create_on`] always makes both calls, and [`Launcher::ready`] is asked
//! before every start. A launcher is created disabled: it runs when fired and never by itself.

use std::collections::BTreeSet;
use std::fmt;
use std::str::FromStr;

use anyhow::{Context as _, anyhow, bail};
use serde_json::{Value, json};

use super::environments::{environment_for, without_secrets};
use super::{Cloud, Reply, about_launcher, id_at, list, one_line, row, table};
use crate::clients::cloud::{CloudClient, CloudError, CloudId};

const DEFAULT_MODEL: &str = "claude-opus-5-6";

/// How [`PROMPT`] begins. An older tcr kept it for the task of a machine.
pub(super) const PROMPT_START: &str = "Your task is the text that came with this run";

const PROMPT: &str = "Your task is the text that came with this run: carry it out. If no text came \
    with it, reply exactly NO-TASK. Send no notification and post nothing anywhere.";

/// A GitHub repository as `owner/repo`, in lower case: GitHub ignores case in both.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Repo(String);

impl FromStr for Repo {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        let part = |part: &str| {
            !matches!(part, "" | "." | "..")
                && part
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        };
        match text.split_once('/') {
            Some((owner, name)) if part(owner) && part(name) => Ok(Self(text.to_lowercase())),
            _ => Err("give a repository as OWNER/REPO".to_string()),
        }
    }
}

impl fmt::Display for Repo {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// What `tcr cloud launcher create` was given.
pub struct NewLauncher {
    pub repos: Vec<Repo>,
    pub name: Option<String>,
    pub model: Option<String>,
    pub environment: Option<CloudId>,
}

/// The part of a launcher tcr reads.
pub(super) struct Launcher {
    pub(super) id: CloudId,
    pub(super) name: String,
    enabled: bool,
    /// `None` when the answer does not say.
    pub(super) repos: Option<BTreeSet<Repo>>,
    /// Where its machines run. `None` when the answer does not say.
    pub(super) environment: Option<CloudId>,
    /// How many connectors it has; `None` when the answer does not say.
    connectors: Option<usize>,
}

impl Launcher {
    pub(super) fn read(body: &Value) -> Option<Self> {
        // One launcher comes bare from a list and under `trigger` from some answers.
        let body = body.get("trigger").unwrap_or(body);
        Some(Self {
            id: id_at(body, "id")?,
            name: body["name"].as_str().unwrap_or_default().to_string(),
            enabled: body["enabled"] == true,
            repos: repos_in(&body["session_request"]["config"]["sources"]),
            environment: id_at(&body["job_config"]["ccr"], "environment_id"),
            connectors: body["mcp_connections"].as_array().map(Vec::len),
        })
    }

    /// Refuse a launcher that has connectors, or does not say that it has none: a machine it
    /// starts could read mail or post to chat.
    pub(super) fn ready(&self) -> anyhow::Result<()> {
        match self.connectors {
            Some(0) => Ok(()),
            Some(count) => Err(anyhow!(
                "launcher {id} has {count} connectors, so it was not started. Clear them with \
                 `tcr cloud launcher update {id} --body '{{\"clear_mcp_connections\":true}}'`",
                id = self.id
            )),
            None => Err(anyhow!(
                "Anthropic's answer does not say whether launcher {} has connectors, so it was \
                 not started",
                self.id
            )),
        }
    }

    /// Refuse a launcher that does not name `chosen`, the environment the account's machines are to
    /// run in: in another one somebody else pays for them.
    fn must_be_in(&self, chosen: &CloudId) -> anyhow::Result<()> {
        match &self.environment {
            Some(is) if is == chosen => Ok(()),
            Some(is) => Err(anyhow!(
                "launcher {} runs its machines in environment {is}, and not in {chosen} as it is \
                 to, so it is not used",
                self.id
            )),
            None => Err(anyhow!(
                "Anthropic's answer does not say whether launcher {} runs its machines in \
                 environment {chosen} as it is to, so it is not used",
                self.id
            )),
        }
    }

    fn cells(&self) -> Vec<String> {
        let repos = self.repos.as_ref().map_or_else(
            || "?".to_string(),
            |repos| {
                repos
                    .iter()
                    .map(|r| r.0.as_str())
                    .collect::<Vec<_>>()
                    .join(" ")
            },
        );
        vec![
            self.id.to_string(),
            one_line(&self.name, 60),
            if repos.is_empty() {
                "-".to_string()
            } else {
                repos
            },
            if self.enabled { "on" } else { "off" }.to_string(),
            self.connectors
                .map_or_else(|| "?".to_string(), |count| count.to_string()),
        ]
    }
}

/// The repositories of a `sources` list, or `None` when there is no list.
pub(super) fn repos_in(sources: &Value) -> Option<BTreeSet<Repo>> {
    Some(sources.as_array()?.iter().filter_map(repo_of).collect())
}

/// The repository of one entry of `sources`.
fn repo_of(source: &Value) -> Option<Repo> {
    let url = source["url"].as_str()?;
    let path = url.strip_prefix("https://github.com/")?;
    path.strip_suffix(".git").unwrap_or(path).parse().ok()
}

fn launcher_table(launchers: &[Launcher]) -> String {
    let mut rows = vec![row([
        "ID",
        "NAME",
        "REPOSITORIES",
        "SCHEDULE",
        "CONNECTORS",
    ])];
    rows.extend(launchers.iter().map(Launcher::cells));
    table(&rows)
}

/// The name of the launcher `tcr cloud start` keeps for `repos`. It is how that launcher is told
/// from one a person made for the same repositories, with a prompt of its own.
fn kept_name(repos: &BTreeSet<Repo>) -> String {
    if repos.is_empty() {
        return "tcr: no repository".to_string();
    }
    let names: Vec<&str> = repos.iter().map(|repo| repo.0.as_str()).collect();
    format!("tcr: {}", names.join(", "))
}

impl Cloud {
    /// `tcr cloud launcher list`.
    pub async fn launchers(&self, account: Option<&str>, json: bool) -> anyhow::Result<Reply> {
        let client = self.client_for(&self.one_login(account).await?).await?;
        let body = client.get("/v1/code/triggers").await?;
        if json {
            return Reply::json(&without_secrets(body));
        }
        let launchers: Vec<Launcher> = list(&body, "data")
            .iter()
            .filter_map(Launcher::read)
            .collect();
        let mut reply = Reply::of(launcher_table(&launchers));
        if body["has_more"] == true {
            reply
                .notes
                .push("there are more launchers than these".to_string());
        }
        Ok(reply)
    }

    /// `tcr cloud launcher get ID`.
    pub async fn launcher(
        &self,
        id: &CloudId,
        account: Option<&str>,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let (_, body) = self.launcher_owner(id, account).await?;
        launcher_reply(&body, json)
    }

    /// `tcr cloud launcher update ID --body JSON`: a partial update, sent as given.
    pub async fn update_launcher(
        &self,
        id: &CloudId,
        change: &Value,
        account: Option<&str>,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let (login, _) = self.launcher_owner(id, account).await?;
        let client = self.client_for(&login).await?;
        let body = client
            .post(&format!("/v1/code/triggers/{id}"), change)
            .await
            .map_err(about_launcher)?;
        launcher_reply(&body, json)
    }

    /// `tcr cloud launcher create`. Without a name it is the launcher `start` keeps for these
    /// repositories, so one that is there already is shown and no second one is made.
    pub async fn create_launcher(
        &self,
        new: NewLauncher,
        account: Option<&str>,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let login = self.one_login(account).await?;
        let client = self.client_for(&login).await?;
        let preferred = self.preferred(&login)?;
        let preferred = preferred.as_ref();
        if new.name.is_some() {
            return launcher_reply(&create_on(&client, new, preferred).await?, json);
        }
        let _creating = self.store.lock_creation().await?;
        let repos: BTreeSet<Repo> = new.repos.iter().cloned().collect();
        let wanted = new.environment.as_ref().or(preferred);
        let Some(kept) = find_kept(&client, &repos, wanted).await? else {
            return launcher_reply(&create_on(&client, new, preferred).await?, json);
        };
        if let Some(wanted) = wanted {
            kept.must_be_in(wanted)?;
        }
        let path = format!("/v1/code/triggers/{}", kept.id);
        let mut reply = launcher_reply(&client.get(&path).await?, json)?;
        reply.notes.push(format!(
            "{} was there already and is unchanged; `tcr cloud launcher update` changes it, and \
             --name makes another",
            kept.id
        ));
        Ok(reply)
    }

    /// The launcher `tcr cloud start` keeps on this account for exactly `repos` in the `preferred`
    /// environment: the one there is, or a new one. Read from the API just now, connectors included.
    pub(super) async fn kept_launcher(
        &self,
        client: &CloudClient,
        repos: &BTreeSet<Repo>,
        preferred: Option<&CloudId>,
    ) -> anyhow::Result<Launcher> {
        let mut kept = find_kept(client, repos, preferred).await?;
        if kept.is_none() {
            let _creating = self.store.lock_creation().await?;
            // Another start may have created it while this one waited.
            kept = find_kept(client, repos, preferred).await?;
            if kept.is_none() {
                let new = NewLauncher {
                    repos: repos.iter().cloned().collect(),
                    name: None,
                    model: None,
                    environment: None,
                };
                let body = create_on(client, new, preferred).await?;
                kept = Launcher::read(&body);
            }
        }
        let launcher = kept.context("the new launcher does not read back")?;
        let launcher = if launcher.connectors == Some(0) {
            launcher
        } else {
            // tcr made it, so what it still has came with a create whose second call never landed.
            clear_connectors(client, &launcher.id).await?;
            read_launcher(client, &launcher.id).await?
        };
        if let Some(chosen) = preferred {
            launcher.must_be_in(chosen)?;
        }
        Ok(launcher)
    }

    /// Which login has launcher `id`, and the launcher. Each login in turn is asked, since an id
    /// does not say whose it is.
    pub(super) async fn launcher_owner(
        &self,
        id: &CloudId,
        account: Option<&str>,
    ) -> anyhow::Result<(String, Value)> {
        let path = format!("/v1/code/triggers/{id}");
        let mut silent = Vec::new();
        for login in self.logins(account).await? {
            let answer = match self.client_for(&login).await {
                Ok(client) => client.get(&path).await.map_err(anyhow::Error::from),
                Err(why) => Err(why),
            };
            match answer {
                Ok(body) => return Ok((login, body)),
                Err(why) if is_not_found(&why) => {}
                Err(why) => silent.push(format!("{login}: {why:#}")),
            }
        }
        if silent.is_empty() {
            bail!("no cloud login has a launcher {id}");
        }
        bail!(
            "launcher {id} was not found, and not every account answered:\n  {}",
            silent.join("\n  ")
        );
    }
}

/// Create a launcher, clear the connectors that come with it, and read it back. Without an
/// environment of its own it goes in the `preferred` one, or in the only one there is.
async fn create_on(
    client: &CloudClient,
    new: NewLauncher,
    preferred: Option<&CloudId>,
) -> anyhow::Result<Value> {
    let repos: BTreeSet<Repo> = new.repos.into_iter().collect();
    let wanted = new.environment.clone().or_else(|| preferred.cloned());
    let environment = match new.environment {
        Some(environment) => environment,
        None => environment_for(client, preferred).await?,
    };
    let sources: Vec<Value> = repos
        .iter()
        .map(|repo| {
            json!({ "type": "git_repository", "url": format!("https://github.com/{}", repo.0) })
        })
        .collect();
    let created = client
        .post(
            "/v1/code/triggers",
            &json!({
                "name": new.name.unwrap_or_else(|| kept_name(&repos)),
                "enabled": false,
                "session_request": {
                    "environment_id": environment.as_str(),
                    "config": {
                        "model": new.model.as_deref().unwrap_or(DEFAULT_MODEL),
                        "allowed_tools": ["Bash", "Read", "Write", "Edit", "Glob", "Grep"],
                        "sources": sources,
                    },
                    "events": [{ "payload": {
                        "type": "user",
                        "message": { "role": "user", "content": PROMPT },
                    }}],
                },
            }),
        )
        .await
        .map_err(about_launcher)?;
    let launcher =
        Launcher::read(&created).context("Anthropic's answer to the create names no launcher")?;
    clear_connectors(client, &launcher.id).await?;
    let path = format!("/v1/code/triggers/{}", launcher.id);
    let body = client.get(&path).await?;
    if let Some(wanted) = wanted {
        let launcher = Launcher::read(&body).context("the new launcher does not read back")?;
        launcher.must_be_in(&wanted)?;
    }
    Ok(body)
}

fn is_not_found(why: &anyhow::Error) -> bool {
    matches!(
        why.downcast_ref::<CloudError>(),
        Some(CloudError::Refused { status: 404, .. })
    )
}

fn launcher_reply(body: &Value, json: bool) -> anyhow::Result<Reply> {
    if json {
        return Reply::json(&without_secrets(body.clone()));
    }
    let launcher = Launcher::read(body).context("Anthropic's answer names no launcher")?;
    Ok(Reply::of(launcher_table(&[launcher])))
}

/// Launcher `id` as it is now.
pub(super) async fn read_launcher(client: &CloudClient, id: &CloudId) -> anyhow::Result<Launcher> {
    let body = client.get(&format!("/v1/code/triggers/{id}")).await?;
    Launcher::read(&body).with_context(|| format!("launcher {id} does not read"))
}

async fn clear_connectors(client: &CloudClient, id: &CloudId) -> anyhow::Result<()> {
    client
        .post(
            &format!("/v1/code/triggers/{id}"),
            &json!({ "clear_mcp_connections": true }),
        )
        .await
        .with_context(|| format!("launcher {id} still has the account's connectors"))?;
    Ok(())
}

/// The kept launcher for `repos` in this account's list, read whole. With `environment` it is the
/// one there, or else one that does not say where it is: the caller refuses that, and a second one
/// beside it could not be told from it or be deleted.
async fn find_kept(
    client: &CloudClient,
    repos: &BTreeSet<Repo>,
    environment: Option<&CloudId>,
) -> anyhow::Result<Option<Launcher>> {
    let name = kept_name(repos);
    let body = client.get("/v1/code/triggers").await?;
    let named = list(&body, "data")
        .iter()
        .filter_map(Launcher::read)
        .filter(|launcher| launcher.name == name);
    let mut unplaced = None;
    for listed in named {
        let launcher = read_launcher(client, &listed.id).await?;
        // Somebody may have edited its repositories since.
        let fits = launcher.repos.as_ref().is_none_or(|has| has == repos);
        if !fits {
            continue;
        }
        match (environment, &launcher.environment) {
            (Some(wanted), Some(is)) if wanted != is => {}
            (Some(_), None) => unplaced = unplaced.or(Some(launcher)),
            _ => return Ok(Some(launcher)),
        }
    }
    if unplaced.is_some() {
        return Ok(unplaced);
    }
    if body["has_more"] == true {
        bail!(
            "this account has more launchers than one list shows, and '{name}' is not among them; \
             name one with --launcher rather than have another created, since none can be deleted"
        );
    }
    Ok(None)
}

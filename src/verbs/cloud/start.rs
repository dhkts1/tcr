//! `tcr cloud start`: fire a launcher with a task, on the account with the most room.
//!
//! Anthropic allows 30 starts an hour from one launcher and 100 from one account, and answers 429
//! past either with the time to wait. Apart from that an organization has room for so many machines
//! at work at once; a start past it is accepted and waits. The account furthest from either limit
//! goes first ([`Room`]). One that answers 429 is set aside until the time it named, and the next
//! one is tried, each once.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::time::Duration;

use anyhow::anyhow;
use futures::future::join;
use serde_json::{Value, json};

use super::environments::Places;
use super::launchers::{Repo, read_launcher};
use super::machines::{Fleet, Reach};
use super::{
    Account, Cloud, Listed, Reply, START_TAKES_MS, about_launcher, clock, coded, exit_code, id_at,
    leading_length, listed_starts, machines, one_line, shared_code, starts, task_words,
};
use crate::clients::cloud::{CloudError, CloudId};
use crate::stores::cloud::{Action, CloudFile, Outcome, Start, StartedMachine};

/// Added to the time a 429 names, which was about a minute too short in practice.
const SPARE_WAIT_MS: i64 = 90 * 1000;

/// How long a limit is taken to last when the answer names no time.
const UNNAMED_WAIT_MS: i64 = 10 * 60 * 1000;

/// A start counted for a login before it is made, so that starts running at once spread out.
struct Reserved {
    login: String,
    start: Start,
    /// Whether its organization had no place for a machine a few minutes ago.
    full: bool,
}

/// Starts an hour that Anthropic allows one person.
const STARTS_AN_HOUR: usize = 100;

/// Machines at work at once in one organization. Not documented: one was seen to refuse more at
/// 28 to 30. Only the choice between accounts rests on it.
const MACHINES_AT_ONCE: usize = 28;

/// What the lists of the accounts to choose from say of the room each has.
#[derive(Default)]
struct Room {
    /// Starts in the past hour, by person.
    listed: Listed,
    /// Machines at work, helpers' included, by [`Account::places_key`].
    at_work: HashMap<String, BTreeSet<String>>,
    /// Every machine on the lists.
    seen: HashSet<String>,
}

impl Room {
    fn read(accounts: &[Account], fleet: &Fleet, now_ms: i64) -> Self {
        let mut at_work: HashMap<String, BTreeSet<String>> = HashMap::new();
        for login in accounts {
            at_work
                .entry(login.places_key.clone())
                .or_default()
                .extend(fleet.at_work(&login.name));
        }
        Self {
            listed: listed_starts(accounts, fleet, now_ms),
            at_work,
            seen: fleet.machines.iter().map(|m| m.id.to_string()).collect(),
        }
    }

    /// How close `login` is to a limit: the larger of its two shares, then both together. Both are
    /// over the product of the limits, so they compare as whole numbers.
    fn used(
        &self,
        file: &CloudFile,
        accounts: &[Account],
        login: &Account,
        now_ms: i64,
    ) -> (usize, usize) {
        // Starts made since the lists were read, or that they do not show yet.
        let fresh = file
            .starts
            .iter()
            .filter(|start| start.at_ms > now_ms - START_TAKES_MS)
            .filter(|start| {
                let unseen = |id: &String| !self.seen.contains(id);
                start.machine.as_ref().is_none_or(unseen)
            })
            .filter(|start| {
                accounts
                    .iter()
                    .any(|one| one.name == start.login && one.places_key == login.places_key)
            })
            .count();
        let at_work = self.at_work.get(&login.places_key).map_or(0, BTreeSet::len) + fresh;
        let started = starts(file, &self.listed, &login.account_uuid, now_ms);
        let (machines, starts) = (at_work * STARTS_AN_HOUR, started * MACHINES_AT_ONCE);
        (machines.max(starts), machines + starts)
    }
}

/// How far down the order of accounts one is: whether its organization is full, then
/// [`Room::used`].
type Rank = (bool, (usize, usize));

/// No account can start a machine before `first_ms`.
#[derive(Debug, thiserror::Error)]
#[error(
    "no cloud account can start a machine now: the limit is reached. The first is free at {free_at}:\n{lines}"
)]
pub(super) struct AllAtLimit {
    first_ms: i64,
    free_at: String,
    lines: String,
}

/// How one login's try went.
enum Try {
    Started {
        id: CloudId,
        body: Value,
        /// [`Places::describe`] of its environment.
        environment: String,
    },
    /// Its launcher or its account is at its limit until then.
    Limited {
        until_ms: i64,
        /// Whether Anthropic said so just now, and not at an earlier start.
        asked: bool,
    },
    /// The launcher was fired and the answer does not say what came of it.
    Unsure(anyhow::Error),
}

impl Cloud {
    /// `tcr cloud start "task"`. With `max_wait`, a start no account is free for waits for the
    /// first that will be, if that is no longer off than `max_wait` from the beginning.
    pub async fn start(
        &self,
        task: &str,
        repos: &[Repo],
        launcher: Option<&CloudId>,
        account: Option<&str>,
        max_wait: Option<Duration>,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let latest_ms =
            max_wait.map(|wait| crate::now_ms().saturating_add(wait.as_millis() as i64));
        loop {
            let why = match self.start_once(task, repos, launcher, account, json).await {
                Ok(reply) => return Ok(reply),
                Err(why) => why,
            };
            let Some(limit) = why
                .downcast_ref::<AllAtLimit>()
                .filter(|limit| latest_ms.is_some_and(|latest| limit.first_ms <= latest))
            else {
                return Err(why);
            };
            let now = crate::now_ms();
            eprintln!(
                "[tcr] every account is at its limit; waiting until {}",
                clock(limit.first_ms, now)
            );
            let ms = limit.first_ms.saturating_sub(now).max(0).unsigned_abs();
            tokio::time::sleep(Duration::from_millis(ms)).await;
        }
    }

    async fn start_once(
        &self,
        task: &str,
        repos: &[Repo],
        launcher: Option<&CloudId>,
        account: Option<&str>,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let repos: BTreeSet<Repo> = repos.iter().cloned().collect();
        let mut fleet = None;
        let mut candidates = match launcher {
            Some(id) => vec![self.launcher_owner(id, account).await?.0],
            // Several to choose from, whatever the login of this Mac turns out to be.
            None if account.is_none() && self.store.read()?.usable().len() > 1 => {
                let listed = self.fleet(None, Reach::Recent).await?;
                if let Some(why) = &listed.no_mac {
                    self.tell(why);
                }
                fleet.insert(listed).logins.clone()
            }
            None => self.logins(account).await?,
        };
        // Accounts passed over, with the reason.
        let mut errors: Vec<(String, anyhow::Error)> = Vec::new();
        // With one login there is nothing to choose between.
        let room = if candidates.len() > 1 {
            let mut fleet = match fleet {
                Some(fleet) => fleet,
                None => self.fleet(None, Reach::Recent).await?,
            };
            // An account that does not answer has an unknown number of starts, not none.
            errors.append(&mut fleet.failures);
            candidates.retain(|login| !errors.iter().any(|(failed, _)| failed == login));
            Room::read(
                &self.accounts_in(&self.store.read()?),
                &fleet,
                crate::now_ms(),
            )
        } else {
            Room::default()
        };
        let mut left = candidates;
        let mut notes = Vec::new();
        // Each login that cannot start one now, and when it can.
        let mut waits: Vec<(String, i64)> = Vec::new();
        while let Some(reserved) = self.reserve(&mut left, &mut waits, &room).await? {
            let login = reserved.login.clone();
            let result = self.try_on(&reserved, task, &repos, launcher).await;
            let (machine, outcome) = match &result {
                Ok(Try::Started { id, .. }) => (Some(id), Outcome::Ok),
                Ok(Try::Limited { .. }) => (None, Outcome::Limited),
                Ok(Try::Unsure(_)) | Err(_) => (None, Outcome::Failed),
            };
            if !matches!(result, Ok(Try::Limited { asked: false, .. })) {
                self.record(Action::Start, &login, machine, outcome).await;
            }
            match result {
                Ok(Try::Started {
                    id,
                    body,
                    environment,
                }) => {
                    if reserved.full {
                        notes.push(format!(
                            "the organization of {login} had too many machines at work a few \
                             minutes ago, so this one may have to wait for a place"
                        ));
                    }
                    let out = if json {
                        notes.push(format!("started on {login}, in environment {environment}"));
                        serde_json::to_string_pretty(&body)?
                    } else {
                        format!(
                            "Account: {login}\nEnvironment: {environment}\nMachine: {id}\n\
                             Watch:   {}\nIt waits for a place while its organization has too many \
                             machines at work; `tcr cloud machines` shows that.",
                            machines::link(&id)
                        )
                    };
                    notes.extend(passed_over(&errors));
                    return Ok(Reply {
                        out,
                        notes,
                        code: 0,
                    });
                }
                Ok(Try::Limited { until_ms, .. }) => {
                    self.release(&reserved).await?;
                    notes.push(format!(
                        "{login} is at its limit until {}",
                        clock(until_ms, crate::now_ms())
                    ));
                    waits.push((login, until_ms));
                }
                // The machine may be running, so its start stays counted, and trying the next
                // account could start a second one.
                Ok(Try::Unsure(why)) => {
                    return Err(why.context(format!(
                        "a machine may have started on {login}; look at `tcr cloud machines` \
                         before you start it again"
                    )));
                }
                Err(why) => {
                    self.release(&reserved).await?;
                    errors.push((login, why));
                }
            }
        }
        let now = crate::now_ms();
        let Some(first) = waits.iter().map(|(_, until)| *until).min() else {
            if errors.len() == 1
                && let Some((login, why)) = errors.pop()
            {
                return Err(why.context(format!("starting a machine on {login}")));
            }
            return Err(coded(
                shared_code(errors.iter().map(|(_, why)| exit_code(why))),
                format!(
                    "no cloud account can start a machine:\n  {}",
                    passed_over(&errors).join("\n  ")
                ),
            ));
        };
        let mut lines: Vec<String> = waits
            .iter()
            .map(|(login, until)| format!("  {login} until {}", clock(*until, now)))
            .collect();
        lines.extend(passed_over(&errors).iter().map(|line| format!("  {line}")));
        Err(AllAtLimit {
            first_ms: first,
            free_at: clock(first, now),
            lines: lines.join("\n"),
        }
        .into())
    }

    /// Take the login with the most room out of `left` and count one start for it. One whose
    /// organization had no place a few minutes ago comes after all others: a start there is
    /// accepted, and waits. A login whose account is at its start limit moves from `left` to
    /// `waits` instead.
    async fn reserve(
        &self,
        left: &mut Vec<String>,
        waits: &mut Vec<(String, i64)>,
        room: &Room,
    ) -> anyhow::Result<Option<Reserved>> {
        if left.is_empty() {
            return Ok(None);
        }
        let now = crate::now_ms();
        let mut locked = self.store.lock().await?;
        let accounts = self.accounts_in(&locked.file);
        let mut best: Option<(Rank, Reserved)> = None;
        for login in std::mem::take(left) {
            let account = self.account_in(&locked.file, &login)?;
            let account_uuid = account.account_uuid.clone();
            if let Some(until) = locked.file.benched(&account_uuid, now) {
                waits.push((login, until));
                continue;
            }
            let full = locked.file.benched(&account.places_key, now).is_some();
            let rank = (full, room.used(&locked.file, &accounts, &account, now));
            let start = Start {
                account_uuid,
                login: login.clone(),
                at_ms: now,
                machine: None,
            };
            left.push(login.clone());
            if best.as_ref().is_none_or(|(least, _)| rank < *least) {
                best = Some((rank, Reserved { login, start, full }));
            }
        }
        let Some((_, reserved)) = best else {
            return Ok(None);
        };
        left.retain(|login| *login != reserved.login);
        locked.file.starts.push(reserved.start.clone());
        locked.save()?;
        Ok(Some(reserved))
    }

    /// Uncount a start that was not made.
    async fn release(&self, reserved: &Reserved) -> anyhow::Result<()> {
        self.store
            .update(|file| {
                if let Some(index) = file.starts.iter().position(|s| *s == reserved.start) {
                    file.starts.remove(index);
                }
            })
            .await
    }

    /// Fire the launcher on the login `reserved` is for, and remember the machine or the limit.
    async fn try_on(
        &self,
        reserved: &Reserved,
        task: &str,
        repos: &BTreeSet<Repo>,
        launcher: Option<&CloudId>,
    ) -> anyhow::Result<Try> {
        let login = reserved.login.as_str();
        let client = self.client_for(login).await?;
        let chosen = self.preferred(login)?;
        let chosen = chosen.as_ref();
        let found = async {
            match launcher {
                Some(id) => read_launcher(&client, id).await,
                None => self.kept_launcher(&client, repos, chosen).await,
            }
        };
        let (found, mut places) = join(found, Places::ask(&client)).await;
        // A launcher the person named runs where it runs, and the answer says where.
        if let (None, Some(chosen)) = (launcher, chosen) {
            places = places.require(chosen)?;
        }
        let has = launcher.is_none().then_some(repos);
        let launcher = found?;
        let file = self.store.read()?;
        if let Some(until_ms) = file.benched(launcher.id.as_str(), crate::now_ms()) {
            return Ok(Try::Limited {
                until_ms,
                asked: false,
            });
        }
        launcher.ready()?;
        let org_uuid = self.account_in(&file, login)?.org_uuid;
        let path = format!("/v1/code/triggers/{}/run", launcher.id);
        match client.post(&path, &json!({ "text": task })).await {
            Ok(body) => {
                let Some(id) = id_at(&body, "session_id") else {
                    return Ok(Try::Unsure(anyhow!(
                        "the answer names no machine: {}",
                        one_line(&body.to_string(), 300)
                    )));
                };
                let machine = StartedMachine {
                    login: login.to_string(),
                    launcher: launcher.id.to_string(),
                    task: task_words(task),
                    at_ms: crate::now_ms(),
                    org_uuid,
                    repos: has
                        .or(launcher.repos.as_ref())
                        .map(|repos| repos.iter().map(ToString::to_string).collect()),
                };
                let saved = self
                    .store
                    .update(|file| {
                        // From here on it is the same start as the machine in the list.
                        if let Some(start) = file.starts.iter_mut().find(|s| **s == reserved.start)
                        {
                            start.machine = Some(id.to_string());
                        }
                        file.machines.insert(id.to_string(), machine);
                    })
                    .await;
                if let Err(why) = saved {
                    eprintln!("[tcr] warning: {id} runs, but tcr did not note it: {why:#}");
                }
                let environment = places.describe(launcher.environment.as_ref(), chosen);
                Ok(Try::Started {
                    id,
                    body,
                    environment,
                })
            }
            Err(CloudError::Refused {
                status: 429,
                message,
                retry_after,
                ..
            }) => {
                let wait_ms = named_wait(&message)
                    .or_else(|| retry_after.map(|seconds| seconds.saturating_mul(1000)))
                    .unwrap_or(UNNAMED_WAIT_MS);
                let until_ms = crate::now_ms()
                    .saturating_add(wait_ms)
                    .saturating_add(SPARE_WAIT_MS);
                let key = if names_the_launcher(&message) {
                    launcher.id.to_string()
                } else {
                    reserved.start.account_uuid.clone()
                };
                self.store
                    .update(|file| file.benched_until.insert(key, until_ms))
                    .await?;
                Ok(Try::Limited {
                    until_ms,
                    asked: true,
                })
            }
            // A 5xx can come from a gateway that gave up on a start that went through.
            Err(why @ CloudError::Refused { status: ..500, .. }) => Err(about_launcher(why)),
            Err(why) => Ok(Try::Unsure(why.into())),
        }
    }
}

/// One line for each account a start passed over.
fn passed_over(errors: &[(String, anyhow::Error)]) -> Vec<String> {
    errors
        .iter()
        .map(|(login, why)| format!("{login} was passed over: {why:#}"))
        .collect()
}

/// Whether a 429 is about the launcher ("This scheduled task has been fired too many times") and
/// not the account behind it. Another organization of the same person can then still start one.
fn names_the_launcher(message: &str) -> bool {
    let message = message.to_lowercase();
    ["scheduled task", "routine", "trigger"]
        .iter()
        .any(|word| message.contains(&format!("this {word}")))
}

/// The wait a 429 names, as in "Try again in 13m27s.", in milliseconds.
fn named_wait(message: &str) -> Option<i64> {
    let (_, rest) = message.split_once("ry again in ")?;
    leading_length(rest)
}

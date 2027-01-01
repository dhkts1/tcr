//! `tcr cloud wait`: block until machines are finished, helpers included.

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::time::Instant;

use super::look::THOROUGH;
use super::machines::{Fleet, Machine, MachineId, Only, Reach, State, TOO_MANY_HELP};
use super::{
    AT_LIMIT, BUSY, Cloud, GONE, LOGIN, Reply, coded, exit_code, length, printable, shared_code,
};
use crate::clients::cloud::CloudId;
use crate::stores::cloud::{Action, Outcome};

/// How long the lists can lag behind a start or a message.
const LAG_MS: i64 = 2 * 60 * 1000;

impl Cloud {
    /// Wait until every machine in `ids`, or with `any` the first of them, has nothing more to
    /// do by itself: finished, failed, closed, stopped for an answer, or with its message dropped.
    /// Prints each one that has, with the last thing it said.
    ///
    /// With `only` it is the machines that are at work as this begins. What the same launcher
    /// finished before is no news.
    ///
    /// Each look is one call a machine. The events of one that is not at work are read as well:
    /// they have to bear out that no helper runs, and only they tell of a dropped message.
    pub async fn wait(
        &self,
        ids: &[MachineId],
        only: Option<&Only>,
        account: Option<&str>,
        any: bool,
        timeout: Duration,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let deadline = Instant::now() + timeout;
        let mut watched: BTreeMap<CloudId, String> = BTreeMap::new();
        // What is wrong with machines of `only` that are not waited for.
        let mut beside = 0;
        let fleet = match only {
            Some(only) => {
                let (fleet, rest) = self.at_work_of(only, account).await?;
                if fleet.machines.is_empty() {
                    let out = if json {
                        "[]".to_string()
                    } else {
                        format!("no machine of {only} is at work")
                    };
                    return Ok(Reply { out, ..rest });
                }
                beside = rest.code;
                for note in rest.notes {
                    eprintln!("[tcr] warning: {note}");
                }
                let machines = fleet.machines.iter();
                watched.extend(machines.map(|m| (m.id.clone(), m.login.clone())));
                fleet
            }
            None => self.fleet_for(ids, account).await?,
        };
        for id in ids {
            let machine = fleet.pick(id)?;
            machine.cloud("wait for")?;
            watched.insert(machine.id.clone(), machine.login.clone());
        }
        let asked: Vec<(String, CloudId)> = watched
            .iter()
            .map(|(id, login)| (login.clone(), id.clone()))
            .collect();
        let mut fleet = fleet;
        // Right after a message a machine can still show the failure it is to recover from.
        let mut failed_before: BTreeSet<CloudId> = BTreeSet::new();
        loop {
            // A sign-in that is gone does not come back by waiting. Anything else may, and the
            // login of this Mac does when Claude Code is opened.
            if let Some(at) = fleet.failures.iter().position(|(login, why)| {
                watched.values().any(|l| l == login)
                    && exit_code(why) == LOGIN
                    && !self.is_mac(login)
            }) {
                return Err(fleet.failures.swap_remove(at).1);
            }
            let gone = asked.iter().find(|(login, id)| {
                !fleet.machines.iter().any(|m| m.id == *id)
                    && !fleet.failures.iter().any(|(silent, _)| silent == login)
            });
            if let Some((_, id)) = gone {
                return Err(coded(GONE, format!("{id} is no longer there")));
            }
            self.look_at(&mut fleet, THOROUGH, |m| {
                watched.contains_key(&m.id)
                    && !matches!(
                        m.state,
                        State::Working | State::HelpersRunning | State::Closed
                    )
            })
            .await;
            let settled: Vec<&Machine> = fleet
                .machines
                .iter()
                .filter(|m| watched.contains_key(&m.id) && m.state.code().is_some())
                .filter(|m| m.state != State::Failed || failed_before.contains(&m.id))
                .collect();
            if settled.len() == watched.len() || (any && !settled.is_empty()) {
                let mut reply = report(&settled, fleet.notes(), any, json)?;
                // With `any`, one that has finished is all that was asked for.
                if !any || reply.code != 0 {
                    reply.code = shared_code([reply.code, beside]);
                }
                return Ok(reply);
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                let names: Vec<String> = watched
                    .keys()
                    .filter(|id| !settled.iter().any(|m| m.id == **id))
                    .map(ToString::to_string)
                    .collect();
                return Err(coded(
                    BUSY,
                    format!(
                        "not finished after {}: {}{}",
                        length(timeout.as_millis() as i64),
                        names.join(", "),
                        fleet
                            .notes()
                            .iter()
                            .map(|note| format!("\n  {note}"))
                            .collect::<String>()
                    ),
                ));
            }
            failed_before = fleet
                .machines
                .iter()
                .filter(|m| m.state == State::Failed)
                .map(|m| m.id.clone())
                .collect();
            tokio::time::sleep(self.wait_poll.min(left)).await;
            fleet = Fleet::default();
            self.mac.look_again().await;
            self.look_up(&asked, &mut fleet).await;
        }
    }

    /// The machines of `only` that are at work, and what there is to say of the others: those that
    /// were left out, need an answer, or may be at work. Its code is not 0 when there are such, and
    /// never [`GONE`], on which a script starts a task again. A wait ends with that only when a
    /// machine it waited for was closed meanwhile.
    async fn at_work_of(
        &self,
        only: &Only,
        account: Option<&str>,
    ) -> anyhow::Result<(Fleet, Reply)> {
        let mut fleet = self.fleet(account, Reach::Sure).await?;
        let listed: BTreeSet<CloudId> = fleet.machines.iter().map(|m| m.id.clone()).collect();
        fleet.keep_only(only)?;
        fleet.machines.retain(|m| m.cloud("wait for").is_ok());
        self.look_at(&mut fleet, THOROUGH, |m| m.state == State::Idle)
            .await;
        let mut notes = fleet.notes();
        let mut codes = vec![fleet.code(), i32::from(fleet.lacks_some())];
        for machine in &fleet.machines {
            let code = match machine.state {
                State::NeedsAnswer => BUSY,
                State::NotRun => AT_LIMIT,
                State::Idle | State::Unknown(_) => 1,
                _ => continue,
            };
            codes.push(code);
            notes.push(format!("{}: {}", machine.named(), machine.state.words()));
        }
        for name in self.given_work_lately(only, account, &fleet, &listed)? {
            codes.push(1);
            notes.push(format!(
                "{name}: tcr gave it work less than {} ago, which the list may not show yet; wait \
                 for it by its ID",
                length(LAG_MS)
            ));
        }
        fleet.machines.retain(Machine::is_at_work);
        let rest = Reply {
            notes,
            code: shared_code(codes),
            ..Reply::default()
        };
        Ok((fleet.machines_alone(), rest))
    }
}

impl Cloud {
    /// The machines of `only` that tcr started or sent a message in the last [`LAG_MS`] and that no
    /// list shows at it: `fleet` has them at rest, or they are not among the `listed`.
    fn given_work_lately(
        &self,
        only: &Only,
        account: Option<&str>,
        fleet: &Fleet,
        listed: &BTreeSet<CloudId>,
    ) -> anyhow::Result<BTreeSet<String>> {
        let file = self.store.read()?;
        let mut names = BTreeSet::new();
        for line in self.store.recent_actions(crate::now_ms() - LAG_MS)? {
            let gave_work = matches!(line.action, Action::Start | Action::Send)
                && line.outcome != Outcome::Limited;
            let asked = account.is_none_or(|name| name == line.account);
            let Some(id) = line.machine.filter(|_| gave_work && asked) else {
                continue;
            };
            if let Some(machine) = fleet.machines.iter().find(|m| m.id.as_str() == id) {
                if matches!(machine.state, State::Finished | State::Failed) {
                    names.insert(machine.named());
                }
                continue;
            }
            // On a list, and not one that `only` means.
            if listed.iter().any(|one| one.as_str() == id) {
                continue;
            }
            // Of one that tcr did not start, nothing says that it is not meant.
            let can_be = file.machines.get(&id).is_none_or(|started| match only {
                Only::Launcher(launcher) => started.launcher == launcher.as_str(),
                Only::Repo(repo) => {
                    let repos = started.repos.as_ref();
                    repos.is_none_or(|repos| repos.contains(&repo.to_string()))
                }
            });
            if can_be {
                names.insert(id);
            }
        }
        Ok(names)
    }
}

impl State {
    /// The exit code of waiting for a machine in this state, or `None` while it is worth waiting.
    const fn code(&self) -> Option<i32> {
        match self {
            Self::Finished => Some(0),
            Self::Failed => Some(1),
            Self::Closed => Some(GONE),
            Self::NeedsAnswer => Some(BUSY),
            Self::NotRun => Some(AT_LIMIT),
            Self::Waiting
            | Self::Working
            | Self::HelpersRunning
            | Self::Idle
            | Self::Unknown(_) => None,
        }
    }
}

fn report(
    settled: &[&Machine],
    notes: Vec<String>,
    any: bool,
    json: bool,
) -> anyhow::Result<Reply> {
    let codes: Vec<i32> = settled.iter().filter_map(|m| m.state.code()).collect();
    let code = if any && codes.contains(&0) {
        0
    } else {
        shared_code(codes)
    };
    // What it said last was no answer to a message that was dropped.
    let text = |m: &Machine| match m.state {
        State::NotRun => Some(format!("The newest message did not run: {TOO_MANY_HELP}.")),
        _ => m.said.clone(),
    };
    let out = if json {
        let rows: Vec<Value> = settled
            .iter()
            .map(|m| {
                json!({
                    "id": m.id.as_str(),
                    "account": m.login,
                    "state": m.state.words(),
                    "text": text(m),
                })
            })
            .collect();
        serde_json::to_string_pretty(&rows)?
    } else {
        let lines: Vec<String> = settled
            .iter()
            .map(|m| {
                let said = text(m).as_deref().map_or_default(printable);
                format!("{} {}\n{said}", m.id, m.state.words())
            })
            .collect();
        lines.join("\n\n")
    };
    Ok(Reply { out, notes, code })
}

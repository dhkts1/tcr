//! `tcr cloud wait`: block until machines are finished, helpers included.

use std::collections::BTreeSet;
use std::time::Duration;

use serde_json::{Value, json};
use tokio::time::Instant;

use super::look::THOROUGH;
use super::machines::{Machine, MachineId, State};
use super::{BUSY, Cloud, GONE, LOGIN, Reply, coded, exit_code, printable, shared_code};
use crate::clients::cloud::CloudId;

impl Cloud {
    /// Wait until every machine in `ids`, or with `any` the first of them, has nothing more to
    /// do by itself: finished, failed, closed, or stopped for an answer. Prints each one that
    /// has, with the last thing it said.
    ///
    /// Each look is one list call an account. Only a machine whose main thread rests is read
    /// further, because only its events say whether helpers still run.
    pub async fn wait(
        &self,
        ids: &[MachineId],
        account: Option<&str>,
        any: bool,
        timeout: Duration,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let deadline = Instant::now() + timeout;
        let fleet = self.fleet_for(ids, account).await?;
        let mut watched: BTreeSet<CloudId> = BTreeSet::new();
        let mut logins: BTreeSet<String> = BTreeSet::new();
        for id in ids {
            let machine = fleet.pick(id)?;
            machine.cloud("wait for")?;
            watched.insert(machine.id.clone());
            logins.insert(machine.login.clone());
        }
        let logins: Vec<String> = logins.into_iter().collect();
        let mut fleet = fleet;
        loop {
            // A sign-in that is gone does not come back by waiting; anything else may.
            if let Some(at) = fleet
                .failures
                .iter()
                .position(|(login, why)| logins.contains(login) && exit_code(why) == LOGIN)
            {
                return Err(fleet.failures.swap_remove(at).1);
            }
            self.look_at(&mut fleet, THOROUGH, |m| {
                watched.contains(&m.id) && m.state != State::Working && m.state != State::Closed
            })
            .await;
            let settled: Vec<&Machine> = fleet
                .machines
                .iter()
                .filter(|m| watched.contains(&m.id) && m.state.code().is_some())
                .collect();
            if settled.len() == watched.len() || (any && !settled.is_empty()) {
                return report(&settled, fleet.notes(), any, json);
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                let names: Vec<String> = watched
                    .iter()
                    .filter(|id| !settled.iter().any(|m| m.id == **id))
                    .map(ToString::to_string)
                    .collect();
                return Err(coded(
                    BUSY,
                    format!(
                        "not finished after {}: {}{}",
                        super::length(timeout.as_millis() as i64),
                        names.join(", "),
                        fleet
                            .notes()
                            .iter()
                            .map(|note| format!("\n  {note}"))
                            .collect::<String>()
                    ),
                ));
            }
            tokio::time::sleep(self.wait_poll.min(left)).await;
            fleet = self.fleet(logins.clone()).await?;
        }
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
            Self::Working | Self::HelpersRunning | Self::Idle | Self::Unknown(_) => None,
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
    let out = if json {
        let rows: Vec<Value> = settled
            .iter()
            .map(|m| {
                json!({
                    "id": m.id.as_str(),
                    "account": m.login,
                    "state": m.state.words(),
                    "text": m.said,
                })
            })
            .collect();
        serde_json::to_string_pretty(&rows)?
    } else {
        let lines: Vec<String> = settled
            .iter()
            .map(|m| {
                let said = m.said.as_deref().map_or_default(printable);
                format!("{} {}\n{said}", m.id, m.state.words())
            })
            .collect();
        lines.join("\n\n")
    };
    Ok(Reply { out, notes, code })
}

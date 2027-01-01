//! Machines: `tcr cloud machines`, `send`, `stop` and `close`, and finding the one an id means.
//!
//! An account's session list also holds sessions that run on somebody's own computer under
//! Remote Control. Only a row whose `environment_kind` is [`CLOUD_KIND`] is a machine: the table
//! leaves the others out, and `send`, `stop` and `close` refuse them.

use std::collections::HashSet;
use std::str::FromStr;

use anyhow::{anyhow, bail};
use futures::future::join_all;
use serde_json::{Value, json};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};
use tokio::time::Instant;

use super::look::{GLANCE, Look, THOROUGH, Turn, next_page};
use super::{
    BUSY, Cloud, GONE, Reply, about_machine, coded, exit_code, id_at, length, list, one_line, row,
    shared_code, table,
};
use crate::clients::cloud::{CloudClient, CloudError, CloudId};
use crate::stores::cloud::{Action, Outcome, START_WINDOW_MS, StartedMachine};

/// `environment_kind` of a session on Anthropic's machines. Remote Control says `bridge`.
const CLOUD_KIND: &str = "anthropic_cloud";

/// The session list is read at most this many pages deep: 2,000 sessions an account.
const MAX_PAGES: usize = 20;

/// Messages of one `send --file` on their way at the same time.
const SENDS_AT_ONCE: usize = 4;

/// The longest `last_said` of `tcr cloud machines --json`.
const SAID_CHARS: usize = 200;

/// The fewest characters of an id the table shows.
const SHORT_ID_CHARS: usize = 8;

/// An id as typed: full (`cse_…` or `session_…`), a claude.ai/code link, or the start of one.
/// Held without its prefix, because the API says `cse_` where the website says `session_`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MachineId(String);

impl FromStr for MachineId {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        let text = text.trim();
        let text = text.split(['?', '#']).next().unwrap_or(text);
        let last = text
            .trim_end_matches('/')
            .rsplit('/')
            .next()
            .unwrap_or(text);
        let id: CloudId = last.parse()?;
        let bare = bare(id.as_str());
        if bare.is_empty() {
            return Err(format!("'{last}' names no machine"));
        }
        Ok(Self(bare.to_string()))
    }
}

impl MachineId {
    /// The id as the API spells it, if this is the whole of it.
    pub(super) fn as_api_id(&self) -> String {
        format!("cse_{}", self.0)
    }
}

/// An id without `cse_` or `session_`.
fn bare(id: &str) -> &str {
    id.strip_prefix("cse_")
        .or_else(|| id.strip_prefix("session_"))
        .unwrap_or(id)
}

/// The page a person opens to watch `id`.
pub(super) fn link(id: &CloudId) -> String {
    format!("https://claude.ai/code/session_{}", bare(id.as_str()))
}

/// What a machine is doing.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum State {
    Working,
    /// The main thread rests, and helpers it started still run.
    HelpersRunning,
    /// The turn has ended and no helper runs.
    Finished,
    /// The main thread rests, and whether helpers run is not known. Never taken for finished.
    Idle,
    NeedsAnswer,
    Failed,
    Closed,
    /// Words this tcr does not know, as the service sent them. Never taken for finished either.
    Unknown(String),
}

impl State {
    /// From the service's own `status`, `worker_status` and `status_bucket`, which never say that
    /// a machine is finished ([`super::look`]).
    pub(super) fn read(session: &Value) -> Self {
        let [status, worker, bucket] =
            ["status", "worker_status", "status_bucket"].map(|key| session[key].as_str());
        let any = |words: &[&str]| {
            [status, worker, bucket]
                .into_iter()
                .flatten()
                .any(|word| words.contains(&word))
        };
        if any(&["archived", "closed", "deleted"]) {
            Self::Closed
        } else if any(&["requires_action", "needs_input", "blocked"]) {
            Self::NeedsAnswer
        } else if worker == Some("running") {
            Self::Working
        } else if any(&["failed", "error"]) {
            Self::Failed
        } else if any(&["idle", "completed", "review_ready"]) {
            Self::Idle
        } else if any(&["running", "working", "pending", "starting"]) {
            Self::Working
        } else {
            let words: Vec<&str> = [status, worker, bucket].into_iter().flatten().collect();
            Self::Unknown(words.join("/"))
        }
    }

    pub(super) fn words(&self) -> String {
        match self {
            Self::Working => "working".to_string(),
            Self::HelpersRunning => "helpers running".to_string(),
            Self::Finished => "finished".to_string(),
            Self::Idle => "idle (helpers unknown)".to_string(),
            Self::NeedsAnswer => "needs an answer".to_string(),
            Self::Failed => "failed".to_string(),
            Self::Closed => "closed".to_string(),
            Self::Unknown(words) if words.is_empty() => "unknown".to_string(),
            Self::Unknown(words) => format!("unknown ({words})"),
        }
    }
}

/// One session of one login.
pub(super) struct Machine {
    pub(super) login: String,
    pub(super) id: CloudId,
    pub(super) state: State,
    is_cloud: bool,
    /// Whether this tcr started it.
    ours: bool,
    task: String,
    created_ms: Option<i64>,
    last_ms: Option<i64>,
    /// How many helpers run, when its events were read and say so.
    helpers: Option<usize>,
    /// The last text it wrote, when its events were read.
    pub(super) said: Option<String>,
    launcher: Option<String>,
    raw: Value,
}

impl Machine {
    /// `started` is what tcr remembers of it, when tcr started it.
    fn read(login: &str, started: Option<&StartedMachine>, raw: &Value) -> Option<Self> {
        let time = |key: &str| {
            let at = OffsetDateTime::parse(raw[key].as_str()?, &Rfc3339).ok()?;
            Some((at.unix_timestamp_nanos() / 1_000_000) as i64)
        };
        Some(Self {
            login: login.to_string(),
            id: id_at(raw, "id")?,
            state: State::read(raw),
            is_cloud: raw["environment_kind"] == CLOUD_KIND,
            ours: started.is_some(),
            task: started
                .map(|machine| machine.task.as_str())
                .or_else(|| raw["title"].as_str())
                .unwrap_or("-")
                .to_string(),
            created_ms: time("created_at"),
            last_ms: time("last_event_at").or_else(|| time("created_at")),
            helpers: None,
            said: None,
            launcher: raw["trigger_id"]
                .as_str()
                .map(str::to_string)
                .or_else(|| started.map(|machine| machine.launcher.clone())),
            raw: raw.clone(),
        })
    }

    /// Take in what its events say.
    pub(super) fn settle(&mut self, look: Look) {
        if self.state == State::Idle {
            self.state = match (look.turn, look.helpers) {
                // A message just sent is in the log before the list says the machine woke.
                (Turn::Asked, _) => State::Working,
                (_, Some(1..)) => State::HelpersRunning,
                (Turn::Ended, Some(0)) => State::Finished,
                _ => State::Idle,
            };
        }
        self.helpers = look.helpers;
        self.said = look.said;
    }

    /// One object of `tcr cloud machines --json`.
    fn to_json(&self) -> Value {
        json!({
            "id": self.id.as_str(),
            "account": self.login,
            "launcher": self.launcher,
            "created": self.raw["created_at"],
            "last_event": self.raw["last_event_at"],
            "state": self.state.words(),
            "helpers_running": self.helpers,
            "last_said": self.said.as_deref().map(|said| one_line(said, SAID_CHARS)),
            "started_by": started_by(self),
            "task": self.task,
        })
    }

    /// `id (task, on login)`, for a message about this machine.
    pub(super) fn named(&self) -> String {
        format!(
            "{} ({}, on {})",
            self.id,
            one_line(&self.task, 60),
            self.login
        )
    }

    /// Refuse what is not a cloud machine. `verb` is what was asked of it.
    pub(super) fn cloud(&self, verb: &str) -> anyhow::Result<()> {
        if !self.is_cloud {
            bail!(
                "{} is not a cloud machine: it runs on a computer of its own, so tcr does not {verb} it",
                self.named()
            );
        }
        Ok(())
    }

    /// Refuse what is not an open cloud machine.
    fn open_cloud(&self, verb: &str) -> anyhow::Result<()> {
        self.cloud(verb)?;
        if self.state == State::Closed {
            return Err(coded(GONE, format!("{} is closed", self.named())));
        }
        Ok(())
    }
}

/// One login's machines, counted.
#[derive(Clone, Copy, Default)]
pub(super) struct Count {
    pub(super) working: usize,
    pub(super) open: usize,
    /// Created in the past hour, by tcr or by anything else.
    pub(super) recent: usize,
}

/// What each login's session list said.
pub(super) struct Fleet {
    pub(super) machines: Vec<Machine>,
    /// Logins that did not answer, with the reason.
    pub(super) failures: Vec<(String, anyhow::Error)>,
    /// Machines whose events could not be read, as [`Machine::named`] names them.
    pub(super) unread: Vec<(String, anyhow::Error)>,
    /// Logins with more sessions than [`MAX_PAGES`] holds.
    cut: Vec<String>,
}

impl Fleet {
    /// The cloud machines of `login`.
    pub(super) fn count(&self, login: &str, now_ms: i64) -> Count {
        let mut count = Count::default();
        for machine in &self.machines {
            if machine.login != login || !machine.is_cloud {
                continue;
            }
            count.working += usize::from(machine.state == State::Working);
            count.open += usize::from(machine.state != State::Closed);
            count.recent += usize::from(
                machine
                    .created_ms
                    .is_some_and(|at| at > now_ms - START_WINDOW_MS),
            );
        }
        count
    }

    /// The one session `id` means. A whole id wins over being the start of another.
    pub(super) fn pick(&self, id: &MachineId) -> anyhow::Result<&Machine> {
        let starting: Vec<&Machine> = self
            .machines
            .iter()
            .filter(|m| bare(m.id.as_str()).starts_with(&id.0))
            .collect();
        if let Some(whole) = starting
            .iter()
            .copied()
            .find(|m| bare(m.id.as_str()) == id.0)
        {
            return Ok(whole);
        }
        // A login that did not answer may hold another match, or the only one.
        if let Some((login, why)) = self.failures.first() {
            return Err(coded(
                exit_code(why),
                format!(
                    "'{}' cannot be settled while the account {login} does not answer: {why:#}",
                    id.0
                ),
            ));
        }
        if let (Some(login), 0 | 1) = (self.cut.first(), starting.len()) {
            bail!(
                "'{}' cannot be settled: {login} has more sessions than were read; give the whole \
                 id of one of its newest",
                id.0
            );
        }
        match starting.as_slice() {
            [] => Err(coded(
                GONE,
                format!("no machine has an id that starts with '{}'", id.0),
            )),
            [one] => Ok(one),
            several => {
                let lines: Vec<String> =
                    several.iter().map(|m| format!("  {}", m.named())).collect();
                Err(anyhow!(
                    "'{}' matches {} machines; give more of the id:\n{}",
                    id.0,
                    several.len(),
                    lines.join("\n")
                ))
            }
        }
    }

    /// The exit code the failures come to.
    pub(super) fn code(&self) -> i32 {
        let failed = self.failures.iter().chain(&self.unread);
        shared_code(failed.map(|(_, why)| exit_code(why)))
    }

    /// The failures and cuts, as notes.
    pub(super) fn notes(&self) -> Vec<String> {
        let failed = self
            .failures
            .iter()
            .map(|(login, why)| format!("{login}: {why:#}"));
        let unread = self
            .unread
            .iter()
            .map(|(machine, why)| format!("{machine}: its events were not read: {why:#}"));
        let cut = self
            .cut
            .iter()
            .map(|login| format!("{login}: has more sessions than were read"));
        failed.chain(unread).chain(cut).collect()
    }
}

impl Cloud {
    /// The session lists of `logins`, fetched at the same time.
    pub(super) async fn fleet(&self, logins: Vec<String>) -> anyhow::Result<Fleet> {
        let started = self.store.read()?.machines;
        let answers = join_all(logins.iter().map(|login| self.sessions_of(login))).await;
        let mut fleet = Fleet {
            machines: Vec::new(),
            failures: Vec::new(),
            unread: Vec::new(),
            cut: Vec::new(),
        };
        for (login, answer) in logins.into_iter().zip(answers) {
            match answer {
                Ok((rows, whole)) => {
                    fleet.machines.extend(rows.iter().filter_map(|raw| {
                        let started = raw["id"].as_str().and_then(|id| started.get(id));
                        Machine::read(&login, started, raw)
                    }));
                    if !whole {
                        fleet.cut.push(login);
                    }
                }
                Err(why) => fleet.failures.push((login, why)),
            }
        }
        Ok(fleet)
    }

    async fn sessions_of(&self, login: &str) -> anyhow::Result<(Vec<Value>, bool)> {
        let client = self.client_for(login).await?;
        Ok(all_sessions(&client).await?)
    }

    /// The lists that can hold `ids`: one login's when it is named or known to have started them
    /// all, else every login's.
    pub(super) async fn fleet_for(
        &self,
        ids: &[MachineId],
        account: Option<&str>,
    ) -> anyhow::Result<Fleet> {
        let file = self.store.read()?;
        let owners: Option<HashSet<&str>> = ids
            .iter()
            .map(|id| {
                let owner = file.machines.get(&id.as_api_id())?;
                file.login(&owner.login).ok().map(|l| l.name.as_str())
            })
            .collect();
        let logins = match owners {
            Some(owners) if account.is_none() => owners.into_iter().map(str::to_string).collect(),
            _ => self.logins(account)?,
        };
        self.fleet(logins).await
    }

    /// `tcr cloud machines`: one table over the logins, newest activity first. Each open machine
    /// costs one small read beside the lists.
    pub async fn machines(
        &self,
        account: Option<&str>,
        all: bool,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let mut fleet = self.fleet(self.logins(account)?).await?;
        let ids: Vec<String> = fleet
            .machines
            .iter()
            .map(|m| bare(m.id.as_str()).to_string())
            .collect();
        fleet
            .machines
            .retain(|m| m.is_cloud && (all || m.state != State::Closed));
        fleet.machines.sort_by_key(|m| std::cmp::Reverse(m.last_ms));
        self.look_at(&mut fleet, GLANCE, |m| m.state != State::Closed)
            .await;
        let out = if json {
            let rows: Vec<Value> = fleet.machines.iter().map(Machine::to_json).collect();
            serde_json::to_string_pretty(&rows)?
        } else if fleet.machines.is_empty() {
            let open = if all { "" } else { "open " };
            format!("No {open}cloud machines.")
        } else {
            let now = crate::now_ms();
            let mut rows = vec![row([
                "ACCOUNT",
                "ID",
                "STATE",
                "STARTED BY",
                "TASK",
                "LAST ACTIVITY",
            ])];
            for machine in &fleet.machines {
                let last = machine
                    .last_ms
                    .map_or_else(|| "-".to_string(), |at| format!("{} ago", length(now - at)));
                rows.push(row([
                    &machine.login,
                    shortest(bare(machine.id.as_str()), &ids),
                    &machine.state.words(),
                    started_by(machine),
                    &machine.task,
                    &last,
                ]));
            }
            table(&rows)
        };
        Ok(Reply {
            out,
            notes: fleet.notes(),
            code: fleet.code(),
        })
    }

    /// `tcr cloud send`: a message to a machine. An idle one wakes with its files and history.
    pub async fn send(
        &self,
        id: &MachineId,
        text: &str,
        account: Option<&str>,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let fleet = self.fleet_for(std::slice::from_ref(id), account).await?;
        let machine = fleet.pick(id)?;
        machine.open_cloud("send to")?;
        let sent = self.send_to(machine, text).await;
        self.note_action(Action::Send, machine, &sent).await;
        let body = sent?;
        if json {
            return Reply::json(&body);
        }
        Ok(Reply::of(format!(
            "Sent to {}.\nFollow it: tcr cloud log {} --follow",
            machine.named(),
            machine.id
        )))
    }

    /// `tcr cloud send --file`: one message a line, `id TAB text`. One result line a message, in
    /// the file's order. A line that does not read refuses the file before anything is sent; a
    /// machine that refuses its message does not keep the others from theirs.
    pub async fn send_lines(
        &self,
        lines: &str,
        account: Option<&str>,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let messages = read_messages(lines)?;
        let ids: Vec<MachineId> = messages.iter().map(|(id, _)| id.clone()).collect();
        let fleet = self.fleet_for(&ids, account).await?;
        let mut picked = HashSet::new();
        for id in &ids {
            if let Ok(machine) = fleet.pick(id)
                && !picked.insert(machine.id.as_str())
            {
                // Sent at the same time, two messages could arrive in either order.
                bail!("two lines are for {}; nothing was sent", machine.named());
            }
        }
        let mut results: Vec<anyhow::Result<()>> = Vec::new();
        for some in messages.chunks(SENDS_AT_ONCE) {
            let sends = some
                .iter()
                .map(|(id, text)| self.send_picked(&fleet, id, text));
            results.extend(join_all(sends).await);
        }
        let code = shared_code(
            results
                .iter()
                .map(|result| result.as_ref().err().map_or(0, exit_code)),
        );
        let said = ids.iter().zip(&results).map(|(id, result)| {
            let full = fleet
                .pick(id)
                .map_or_else(|_| id.as_api_id(), |machine| machine.id.to_string());
            let why = result
                .as_ref()
                .err()
                .map(|why| one_line(&format!("{why:#}"), 200));
            (full, why)
        });
        let out = if json {
            let rows: Vec<Value> = said
                .map(|(id, why)| json!({ "id": id, "ok": why.is_none(), "error": why }))
                .collect();
            serde_json::to_string_pretty(&rows)?
        } else {
            let lines: Vec<String> = said
                .map(|(id, why)| format!("{id}\t{}", why.as_deref().unwrap_or("ok")))
                .collect();
            lines.join("\n")
        };
        Ok(Reply {
            out,
            notes: fleet.notes(),
            code,
        })
    }

    async fn send_picked(&self, fleet: &Fleet, id: &MachineId, text: &str) -> anyhow::Result<()> {
        let machine = fleet.pick(id)?;
        machine.open_cloud("send to")?;
        let sent = self.send_to(machine, text).await;
        self.note_action(Action::Send, machine, &sent).await;
        sent.map(|_| ())
    }

    async fn send_to(&self, machine: &Machine, text: &str) -> anyhow::Result<Value> {
        let client = self.client_for(&machine.login).await?;
        let message = json!({
            "type": "user",
            "uuid": new_uuid()?,
            "session_id": machine.id.as_str(),
            "parent_tool_use_id": null,
            "message": { "role": "user", "content": text },
        });
        post_event(&client, &machine.id, message)
            .await
            .map_err(|why| match why {
                CloudError::Refused {
                    status: ..500, ..
                } => about_machine(why),
                unsure => anyhow::Error::from(unsure).context(format!(
                    "the message may have arrived; look at `tcr cloud log {}` before you send it again",
                    machine.id
                )),
            })
    }

    /// Put what was done to `machine` in the action record.
    async fn note_action<T>(&self, action: Action, machine: &Machine, done: &anyhow::Result<T>) {
        let outcome = match done {
            Ok(_) => Outcome::Ok,
            Err(why) => match why.downcast_ref() {
                Some(CloudError::Refused { status: 429, .. }) => Outcome::Limited,
                _ => Outcome::Failed,
            },
        };
        self.record(action, &machine.login, Some(&machine.id), outcome)
            .await;
    }

    /// `tcr cloud stop`: interrupt the current work. Says stopped only once the machine has
    /// confirmed it, by answering the request or by ending its turn.
    pub async fn stop(&self, id: &MachineId, account: Option<&str>) -> anyhow::Result<Reply> {
        let fleet = self.fleet_for(std::slice::from_ref(id), account).await?;
        let machine = fleet.pick(id)?;
        machine.open_cloud("stop")?;
        let stopped = self.stop_machine(machine).await;
        self.note_action(Action::Stop, machine, &stopped).await;
        stopped
    }

    /// Ask, then wait for the machine's own word.
    async fn stop_machine(&self, machine: &Machine) -> anyhow::Result<Reply> {
        let client = self.client_for(&machine.login).await?;
        let request_id = new_uuid()?;
        let asked = post_event(
            &client,
            &machine.id,
            json!({
                "type": "control_request",
                "request_id": request_id,
                "uuid": new_uuid()?,
                "session_id": machine.id.as_str(),
                "request": { "subtype": "interrupt" },
            }),
        )
        .await
        .map_err(about_machine)?;
        let asked_at = sequence(&asked["results"][0]);
        let deadline = Instant::now() + self.stop_wait;
        let path = format!("/v1/code/sessions/{}/events?limit=50", machine.id);
        // The request is out, so a failed look is retried until the deadline rather than
        // reported as a failed stop.
        let mut trouble = None;
        while Instant::now() < deadline {
            tokio::time::sleep(self.poll).await;
            match client.get(&path).await {
                Ok(body) => {
                    trouble = None;
                    for event in list(&body, "data") {
                        match confirms(event, &request_id, asked_at) {
                            Some(true) => {
                                return Ok(Reply::of(format!(
                                    "Stopped {}. It is still open: `tcr cloud send` gives it new work.",
                                    machine.named()
                                )));
                            }
                            Some(false) => bail!("{} refused to stop", machine.named()),
                            None => {}
                        }
                    }
                }
                Err(err) => trouble = Some(err),
            }
        }
        let why = trouble.map_or_default(|err| format!(" (the last look failed: {err})"));
        Err(coded(
            BUSY,
            format!(
                "asked {} to stop, and it has not confirmed after {}{why}; look at `tcr cloud log {}`",
                machine.named(),
                length(self.stop_wait.as_millis() as i64),
                machine.id
            ),
        ))
    }

    /// `tcr cloud close ID...`. Every id is settled before the first machine is closed.
    pub async fn close(&self, ids: &[MachineId], account: Option<&str>) -> anyhow::Result<Reply> {
        let fleet = self.fleet_for(ids, account).await?;
        let mut chosen: Vec<&Machine> = Vec::new();
        for id in ids {
            let machine = fleet.pick(id)?;
            machine.open_cloud("close")?;
            if !chosen.iter().any(|m| m.id == machine.id) {
                chosen.push(machine);
            }
        }
        Ok(self.archive(&chosen).await)
    }

    /// `tcr cloud close --idle`: the finished machines. One whose helpers run, or may, is left
    /// open. `confirm` is shown the list.
    pub async fn close_idle(
        &self,
        account: Option<&str>,
        confirm: impl FnOnce(&str) -> anyhow::Result<bool>,
    ) -> anyhow::Result<Reply> {
        let mut fleet = self.fleet(self.logins(account)?).await?;
        self.look_at(&mut fleet, THOROUGH, |m| {
            m.is_cloud && m.state == State::Idle
        })
        .await;
        let idle: Vec<&Machine> = fleet
            .machines
            .iter()
            .filter(|m| m.is_cloud && m.state == State::Finished)
            .collect();
        let mut reply = if idle.is_empty() {
            Reply::of("No finished cloud machines.")
        } else {
            let lines: Vec<String> = idle.iter().map(|m| format!("  {}", m.named())).collect();
            if confirm(&format!(
                "Finished machines to close: {}\n{}",
                idle.len(),
                lines.join("\n")
            ))? {
                self.archive_finished(&idle).await
            } else {
                Reply::of("Closed nothing.")
            }
        };
        reply.notes.extend(fleet.notes());
        reply.code = shared_code([reply.code, fleet.code()]);
        Ok(reply)
    }

    async fn archive_one(&self, machine: &Machine) -> anyhow::Result<()> {
        let client = self.client_for(&machine.login).await?;
        let path = format!("/v1/code/sessions/{}/archive", machine.id);
        client
            .post(&path, &json!({}))
            .await
            .map_err(about_machine)?;
        Ok(())
    }

    /// What `machine` is doing now, from a new list and a thorough look.
    pub(super) async fn state_now(&self, machine: &Machine) -> anyhow::Result<State> {
        let mut fleet = self.fleet(vec![machine.login.clone()]).await?;
        if let Some((_, why)) = fleet.failures.pop() {
            return Err(why);
        }
        self.look_at(&mut fleet, THOROUGH, |m| {
            m.id == machine.id && m.state == State::Idle
        })
        .await;
        if let Some((_, why)) = fleet.unread.pop() {
            return Err(why.context("its events were not read"));
        }
        fleet
            .machines
            .into_iter()
            .find(|m| m.id == machine.id)
            .map(|m| m.state)
            .ok_or_else(|| coded(GONE, "it is no longer listed".to_string()))
    }

    /// Close each of `machines` that is still finished. The list was shown to a person, who may
    /// have taken a while, and a message or a helper's report can wake a machine at any time.
    async fn archive_finished(&self, machines: &[&Machine]) -> Reply {
        let mut all = Reply::default();
        let mut closed = Vec::new();
        for machine in machines {
            let one = match self.state_now(machine).await {
                Ok(State::Finished) => self.archive(std::slice::from_ref(machine)).await,
                Ok(state) => Reply {
                    notes: vec![format!(
                        "{} is left as it is: it is {} now",
                        machine.named(),
                        state.words()
                    )],
                    ..Reply::default()
                },
                Err(why) => Reply {
                    notes: vec![format!("{} is not closed: {why:#}", machine.named())],
                    code: exit_code(&why),
                    ..Reply::default()
                },
            };
            if !one.out.is_empty() {
                closed.push(one.out);
            }
            all.notes.extend(one.notes);
            all.code = shared_code([all.code, one.code]);
        }
        all.out = closed.join("\n");
        all
    }

    /// Close each machine; one that fails does not keep the rest open.
    async fn archive(&self, machines: &[&Machine]) -> Reply {
        let mut closed = Vec::new();
        let mut notes = Vec::new();
        let mut codes = Vec::new();
        for machine in machines {
            let result = self.archive_one(machine).await;
            self.note_action(Action::Close, machine, &result).await;
            match result {
                Ok(()) => closed.push(format!("Closed {}.", machine.named())),
                Err(why) => {
                    notes.push(format!("{} is not closed: {why:#}", machine.named()));
                    codes.push(exit_code(&why));
                }
            }
        }
        Reply {
            out: closed.join("\n"),
            notes,
            code: shared_code(codes),
        }
    }
}

/// The messages of a `send --file`, and the number of the first line that is not one.
fn read_messages(lines: &str) -> anyhow::Result<Vec<(MachineId, &str)>> {
    let mut messages = Vec::new();
    for (index, line) in lines.lines().enumerate() {
        if line.trim().is_empty() {
            continue;
        }
        let number = index + 1;
        let Some((id, text)) = line
            .split_once('\t')
            .filter(|(_, text)| !text.trim().is_empty())
        else {
            bail!("line {number} is not an id, a tab and a message; nothing was sent");
        };
        let id = id
            .parse::<MachineId>()
            .map_err(|why| anyhow!("line {number}: {why}; nothing was sent"))?;
        messages.push((id, text));
    }
    if messages.is_empty() {
        bail!("there is no message to send");
    }
    Ok(messages)
}

/// Who started `machine`, as the table says it.
const fn started_by(machine: &Machine) -> &'static str {
    if machine.ours { "tcr" } else { "elsewhere" }
}

/// Every session of the account behind `client`, and whether that is all of them.
pub(super) async fn all_sessions(client: &CloudClient) -> Result<(Vec<Value>, bool), CloudError> {
    let mut rows = Vec::new();
    // A session that moves up while the pages are read is on two of them.
    let mut seen = HashSet::new();
    let mut cursor = String::new();
    for _ in 0..MAX_PAGES {
        let path = format!("/v1/code/sessions?limit=100{cursor}");
        let body = client.get(&path).await?;
        for session in list(&body, "data") {
            if seen.insert(session["id"].to_string()) {
                rows.push(session.clone());
            }
        }
        match next_page(&body) {
            Some(next) => cursor = next,
            None => return Ok((rows, true)),
        }
    }
    Ok((rows, false))
}

/// The cloud machines among `sessions` that are working, and that are open.
pub(super) fn working_and_open(sessions: &[Value]) -> (u64, u64) {
    let (mut working, mut open) = (0, 0);
    for session in sessions {
        if session["environment_kind"] == CLOUD_KIND {
            let state = State::read(session);
            working += u64::from(state == State::Working);
            open += u64::from(state != State::Closed);
        }
    }
    (working, open)
}

/// Add one event to a session.
async fn post_event(
    client: &CloudClient,
    id: &CloudId,
    payload: Value,
) -> Result<Value, CloudError> {
    let path = format!("/v1/code/sessions/{id}/events");
    let body = json!({ "events": [{ "payload": payload }] });
    client.post(&path, &body).await
}

/// An event's place in its session. The API sends it as a string.
fn sequence(event: &Value) -> Option<u64> {
    let number = &event["sequence_num"];
    number
        .as_u64()
        .or_else(|| number.as_str().and_then(|text| text.parse().ok()))
}

/// Whether `event` settles the stop asked as `request_id` at sequence `asked_at`: `Some(true)`
/// for the machine's own yes or for a turn that ended after the request, `Some(false)` for a no.
fn confirms(event: &Value, request_id: &str, asked_at: Option<u64>) -> Option<bool> {
    let payload = &event["payload"];
    match event["event_type"].as_str()? {
        "control_response" => {
            let response = &payload["response"];
            let ours = payload["request_id"] == request_id || response["request_id"] == request_id;
            ours.then(|| response["subtype"] != "error" && payload["subtype"] != "error")
        }
        "result" => (sequence(event)? > asked_at?).then_some(true),
        _ => None,
    }
}

/// A random version 4 UUID.
fn new_uuid() -> anyhow::Result<String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|err| anyhow!("no random bytes for an id: {err}"))?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let n = u128::from_be_bytes(bytes);
    Ok(format!(
        "{:08x}-{:04x}-{:04x}-{:04x}-{:012x}",
        n >> 96,
        (n >> 80) & 0xffff,
        (n >> 64) & 0xffff,
        (n >> 48) & 0xffff,
        n & 0xffff_ffff_ffff
    ))
}

/// The shortest start of `id`, from [`SHORT_ID_CHARS`] up, that no other id in `ids` shares.
fn shortest<'a>(id: &'a str, ids: &[String]) -> &'a str {
    (SHORT_ID_CHARS..id.len())
        .filter_map(|end| id.get(..end))
        .find(|start| ids.iter().filter(|other| other.starts_with(*start)).count() <= 1)
        .unwrap_or(id)
}

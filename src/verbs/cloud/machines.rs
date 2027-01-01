//! Machines: `tcr cloud machines`, `send`, `stop` and `close`, and finding the one an id means.
//!
//! Anthropic's plain session list leaves out every session that a launcher started, and says
//! nothing about it. So an account's machines are the lists of each of its launchers together with
//! the plain one ([`all_sessions`]). The plain one is mostly sessions that run on somebody's own
//! computer under Remote Control. Only a row whose `environment_kind` is [`CLOUD_KIND`] is a
//! machine: the table leaves the others out, and `send`, `stop` and `close` refuse them.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::fmt;
use std::str::FromStr;

use anyhow::{anyhow, bail};
use futures::future::{join, join_all, try_join};
use serde_json::{Value, json};
use tokio::time::Instant;

use super::launchers::{Launcher, Repo, repos_in};
use super::log::not_run;
use super::look::{AT_ONCE, GLANCE, Look, THOROUGH, Turn, next_page, wants_task};
use super::{
    AT_LIMIT, BUSY, Cloud, GONE, Reply, about_machine, blank_keys, coded, exit_code, id_at, length,
    list, mac_code, one_line, row, shared_code, table, time_at,
};
use crate::clients::cloud::{CloudClient, CloudError, CloudId};
use crate::clients::mac_login::MacLoginError;
use crate::stores::cloud::{Action, CloudFile, Outcome, START_WINDOW_MS};

/// `environment_kind` of a session on Anthropic's machines. Remote Control says `bridge`.
const CLOUD_KIND: &str = "anthropic_cloud";

/// One list is read at most this many pages deep: 2,000 sessions.
const MAX_PAGES: usize = 20;

const MAX_SESSIONS: usize = MAX_PAGES * 100;

/// The plain list is read back to sessions quiet for this many days, unless all are asked for. It
/// is sorted by last activity, and most of it is old Remote Control sessions.
const QUIET_DAYS: i64 = 3;

const QUIET_MS: i64 = QUIET_DAYS * 24 * 60 * 60 * 1000;

/// Launchers of one account whose lists are read at the same time.
const LISTS_AT_ONCE: usize = 10;

/// What to say of a message that was dropped for want of a place.
pub(super) const TOO_MANY_HELP: &str = "its organization has too many machines at work at once. \
    Send it again in a few minutes";

/// Messages of one `send --file` on their way at the same time.
const SENDS_AT_ONCE: usize = 4;

/// The longest `last_said` of `tcr cloud machines --json`.
const SAID_CHARS: usize = 200;

/// The length of a whole id, without its prefix.
const WHOLE_ID_CHARS: usize = 24;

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

    /// Whether the session `full` has this id, or one that starts with it.
    pub(super) fn begins(&self, full: &str) -> bool {
        bare(full).starts_with(&self.0)
    }

    const fn is_whole(&self) -> bool {
        self.0.len() >= WHOLE_ID_CHARS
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

/// The machines `--launcher` or `--repo` limits a verb to.
#[derive(Clone, Debug)]
pub enum Only {
    /// Those this launcher started.
    Launcher(CloudId),
    /// Those that have this repository, alone or beside others.
    Repo(Repo),
}

impl fmt::Display for Only {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Launcher(id) => write!(f, "launcher {id}"),
            Self::Repo(repo) => write!(f, "{repo}"),
        }
    }
}

/// What a machine is doing.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum State {
    /// Started or woken while its organization had too many machines at work: it runs nothing yet.
    Waiting,
    Working,
    /// The main thread rests, and helpers it started still run.
    HelpersRunning,
    /// The turn has ended and no helper runs.
    Finished,
    /// Its newest message was dropped, because its organization had too many at work.
    NotRun,
    /// The main thread rests, and whether helpers run is not known. Never taken for finished.
    Idle,
    NeedsAnswer,
    Failed,
    Closed,
    /// Words this tcr does not know, as the service sent them. Never taken for finished either.
    Unknown(String),
}

impl State {
    /// From the service's own `status`, `worker_status` and `status_bucket`. The worker's is the
    /// main thread's alone; the bucket is `working` while helpers run and `review_ready` once all
    /// is done. [`Machine::settle`] holds that against the events where it matters.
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
        } else if bucket == Some("working") && worker.is_some_and(is_unspecified) {
            Self::Waiting
        } else if bucket == Some("working") && worker == Some("idle") {
            Self::HelpersRunning
        } else if bucket == Some("review_ready") && worker == Some("idle") {
            Self::Finished
        } else if any(&["idle", "completed", "review_ready"]) {
            Self::Idle
        } else if any(&["running", "working", "pending", "starting"]) {
            Self::Working
        } else {
            let words: Vec<&str> = [status, worker, bucket].into_iter().flatten().collect();
            Self::Unknown(one_line(&words.join("/"), 60))
        }
    }

    /// Whether a machine in this state holds one of its organization's places, or is next to.
    pub(super) const fn is_at_work(&self) -> bool {
        matches!(self, Self::Waiting | Self::Working | Self::HelpersRunning)
    }

    pub(super) fn words(&self) -> String {
        match self {
            Self::Waiting => "waiting for a place".to_string(),
            Self::Working => "working".to_string(),
            Self::HelpersRunning => "helpers running".to_string(),
            Self::Finished => "finished".to_string(),
            Self::NotRun => "message not run".to_string(),
            Self::Idle => "idle (helpers unknown)".to_string(),
            Self::NeedsAnswer => "needs an answer".to_string(),
            Self::Failed => "failed".to_string(),
            Self::Closed => "closed".to_string(),
            Self::Unknown(words) if words.is_empty() => "unknown".to_string(),
            Self::Unknown(words) => format!("unknown ({words})"),
        }
    }
}

/// Whether `worker_status` says only that no worker has reported.
fn is_unspecified(worker: &str) -> bool {
    matches!(worker, "WORKER_STATUS_UNSPECIFIED" | "unspecified")
}

/// One session of one login.
pub(super) struct Machine {
    pub(super) login: String,
    pub(super) id: CloudId,
    pub(super) state: State,
    is_cloud: bool,
    /// Whether this tcr started it.
    ours: bool,
    pub(super) task: String,
    /// Whether `task` is the task, and not the title, which a launcher's name can be, or the prompt
    /// of the launcher.
    task_known: bool,
    created_ms: Option<i64>,
    last_ms: Option<i64>,
    /// How many helpers run, when its events were read and say so.
    helpers: Option<usize>,
    /// The last text it wrote, when its events were read.
    pub(super) said: Option<String>,
    launcher: Option<String>,
    /// What it was started with, by its own row: its launcher can have been edited since. `None`
    /// when the row does not say.
    repos: Option<BTreeSet<Repo>>,
    raw: Value,
}

impl Machine {
    /// `file` is what tcr remembers, of this machine too if tcr started it or learned its task.
    fn read(login: &str, file: &CloudFile, raw: &Value) -> Option<Self> {
        let id = id_at(raw, "id")?;
        let started = file.machines.get(id.as_str());
        let seen = file.tasks.get(id.as_str());
        let task = started
            .map(|machine| &machine.task)
            .or_else(|| seen.map(|seen| &seen.task));
        Some(Self {
            login: login.to_string(),
            id,
            state: State::read(raw),
            is_cloud: raw["environment_kind"] == CLOUD_KIND,
            ours: started.is_some(),
            task_known: started.is_some() || seen.is_some_and(|seen| seen.without_prompt),
            // The title of a machine from the website is made of its task.
            task: blank_keys(
                task.map(String::as_str)
                    .or_else(|| raw["title"].as_str())
                    .unwrap_or("-"),
            ),
            created_ms: time_at(raw, "created_at"),
            last_ms: time_at(raw, "last_event_at").or_else(|| time_at(raw, "created_at")),
            helpers: None,
            said: None,
            launcher: raw["trigger_id"]
                .as_str()
                .map(str::to_string)
                .or_else(|| started.map(|machine| machine.launcher.clone())),
            repos: repos_in(&raw["config"]["sources"]),
            raw: raw.clone(),
        })
    }

    /// Take in what its events say. Where they and the service disagree, the one that has the
    /// machine at work is believed: a finished machine may be closed.
    pub(super) fn settle(&mut self, look: Look) {
        let state = match (&self.state, look.turn, look.helpers) {
            (State::Closed | State::Working, ..) => None,
            _ if look.not_run.is_some() => Some(State::NotRun),
            // A turn just begun is in the log before the list says the machine woke.
            (State::Idle | State::Finished, Turn::Asked, _) => Some(State::Working),
            (State::Idle | State::Finished | State::Failed, _, Some(1..)) => {
                Some(State::HelpersRunning)
            }
            (State::Idle, Turn::Ended, Some(0)) => Some(State::Finished),
            _ => None,
        };
        if let Some(state) = state {
            self.state = state;
        }
        // Where the service says that helpers run, a log that shows none has not shown them yet.
        self.helpers = look
            .helpers
            .filter(|count| *count > 0 || self.state != State::HelpersRunning);
        self.said = look.said;
        // The list gives the main thread's last activity. The log has the helpers' as well.
        let newest = look
            .last_event
            .and_then(|at| Some((time_at(&json!({ "at": at }), "at")?, at)))
            .filter(|(ms, _)| self.last_ms.is_none_or(|last| last < *ms));
        if let Some((ms, at)) = newest {
            self.last_ms = Some(ms);
            self.raw["last_event_at"] = json!(at);
        }
    }

    /// Whether it is a cloud machine at work.
    pub(super) const fn is_at_work(&self) -> bool {
        self.is_cloud && self.state.is_at_work()
    }

    /// Whether its task is not known: what there is can be the launcher's name or prompt.
    pub(super) const fn lacks_task(&self) -> bool {
        self.is_cloud && self.launcher.is_some() && !self.task_known
    }

    /// Take `task` for its task, if that was not known.
    pub(super) fn learn_task(&mut self, task: &str) -> bool {
        if !self.lacks_task() {
            return false;
        }
        self.task = task.to_string();
        self.task_known = true;
        true
    }

    /// Its events could not be read, so nothing bears out that it is finished.
    pub(super) fn doubt(&mut self) {
        if self.state == State::Finished {
            self.state = State::Idle;
        }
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
    /// At rest themselves, with helpers that run.
    pub(super) helpers: usize,
    pub(super) open: usize,
}

/// What a login's lists left out.
struct Cut {
    what: String,
    /// Whether machines that a launcher started are among it.
    launchers: bool,
    /// Whether all of it was quiet for days.
    quiet: bool,
}

impl Listing {
    /// Whether the sessions are not all there are.
    pub(super) const fn is_partial(&self) -> bool {
        !self.cuts.is_empty()
    }
}

impl Cut {
    fn plain(end: &End) -> Option<Self> {
        let what = match end {
            End::Whole => return None,
            End::Quiet => format!(
                "sessions that no launcher started and that were quiet for more than {QUIET_DAYS} \
                 days were not read; `tcr cloud machines --all` reads them"
            ),
            End::Full => format!(
                "only the newest {MAX_SESSIONS} sessions that no launcher started were read"
            ),
        };
        Some(Self {
            what,
            launchers: false,
            quiet: matches!(end, End::Quiet),
        })
    }

    fn of_launcher(end: &End, launcher: &CloudId) -> Option<Self> {
        let what = match end {
            End::Whole => return None,
            End::Quiet => format!(
                "machines of launcher {launcher} quiet for more than {QUIET_DAYS} days were not read"
            ),
            End::Full => {
                format!("only the newest {MAX_SESSIONS} machines of launcher {launcher} were read")
            }
        };
        Some(Self {
            what,
            launchers: true,
            quiet: matches!(end, End::Quiet),
        })
    }
}

/// The sessions of one login, and what was not read of them.
#[derive(Default)]
pub(super) struct Listing {
    pub(super) sessions: Vec<Value>,
    launchers: Vec<Launcher>,
    cuts: Vec<Cut>,
}

/// What each login's session lists said.
#[derive(Default)]
pub(super) struct Fleet {
    pub(super) machines: Vec<Machine>,
    /// The launchers of each login.
    launchers: Vec<(String, Launcher)>,
    /// Open machines that [`Self::keep_only`] left out because their repositories are not known.
    unsaid: usize,
    /// Logins that did not answer, with the reason.
    pub(super) failures: Vec<(String, anyhow::Error)>,
    /// Machines whose events could not be read, as [`Machine::named`] names them.
    pub(super) unread: Vec<(String, anyhow::Error)>,
    /// What was not read, by login.
    cuts: Vec<(String, Cut)>,
    /// Ids that an account not asked may have, with the exit code and the reason to think so.
    hidden: Vec<(MachineId, (i32, String))>,
    /// The logins asked for their lists.
    pub(super) logins: Vec<String>,
    /// Why the lists of this Mac's account are missing, when its login could not be used.
    pub(super) no_mac: Option<MacLoginError>,
}

impl Fleet {
    /// The cloud machines of `login`.
    pub(super) fn count(&self, login: &str) -> Count {
        let mut count = Count::default();
        for machine in &self.machines {
            if machine.login != login || !machine.is_cloud {
                continue;
            }
            count.working += usize::from(machine.state == State::Working);
            count.helpers += usize::from(machine.state == State::HelpersRunning);
            count.open += usize::from(machine.state != State::Closed);
        }
        count
    }

    /// The machines of `login` that fill its organization, by id.
    pub(super) fn at_work(&self, login: &str) -> impl Iterator<Item = String> {
        self.machines
            .iter()
            .filter(move |m| m.login == login && m.is_at_work())
            .map(|m| m.id.to_string())
    }

    /// When each machine was created that a launcher of `login` started in the past hour, by id.
    pub(super) fn launched(&self, login: &str, now_ms: i64) -> BTreeMap<String, i64> {
        self.machines
            .iter()
            .filter(|m| m.login == login && m.launcher.is_some())
            .filter_map(|m| Some((m.id.to_string(), m.created_ms?)))
            .filter(|(_, at)| *at > now_ms - START_WINDOW_MS)
            .collect()
    }

    /// The one session `id` means. A whole id wins over being the start of another.
    pub(super) fn pick(&self, id: &MachineId) -> anyhow::Result<&Machine> {
        let starting: Vec<&Machine> = self
            .machines
            .iter()
            .filter(|m| id.begins(m.id.as_str()))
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
        // What a plain list leaves out was not started by a launcher and is old, so it does not
        // stand in the way of a machine that was found.
        let doubt = self.cuts.iter().find(|(_, cut)| match starting.len() {
            0 => true,
            1 => cut.launchers,
            _ => false,
        });
        if let Some((login, cut)) = doubt {
            bail!(
                "'{}' cannot be settled: on {login}, {}. A whole id is found without the list",
                id.0,
                cut.what
            );
        }
        let hidden = self.hidden.iter().find(|(hidden, _)| hidden == id);
        match (starting.as_slice(), hidden) {
            ([], Some((_, (code, why)))) => Err(coded(
                *code,
                format!("no account that was asked has '{}': {why}", id.0),
            )),
            ([], None) => Err(coded(
                GONE,
                format!("no machine has an id that starts with '{}'", id.0),
            )),
            ([one], _) => Ok(one),
            (several, _) => {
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

    /// Whether machines that can be at work are not among these.
    pub(super) fn lacks_some(&self) -> bool {
        self.unsaid > 0 || self.cuts.iter().any(|(_, cut)| !cut.quiet)
    }

    /// The machines, without what is left to say of the rest.
    pub(super) fn machines_alone(self) -> Self {
        Self {
            machines: self.machines,
            ..Self::default()
        }
    }

    /// Drop every machine that is not one `only` means. A launcher that no account has is an
    /// error: a mistyped id would else read as one with no machines.
    pub(super) fn keep_only(&mut self, only: &Only) -> anyhow::Result<()> {
        match only {
            Only::Launcher(id) => {
                // The rest of the plain list was started by no launcher.
                self.cuts.retain(|(_, cut)| cut.launchers);
                let having = self.launchers.iter().find(|(_, one)| one.id == *id);
                let owner = having.map(|(login, _)| login.clone());
                let all_answered =
                    self.failures.is_empty() && self.no_mac.is_none() && self.cuts.is_empty();
                if let Some(owner) = owner {
                    // It is one account's, so the trouble of the others hides none of its machines.
                    self.failures.retain(|(login, _)| *login == owner);
                    self.cuts.retain(|(login, _)| *login == owner);
                    self.no_mac = None;
                } else if all_answered {
                    bail!("no cloud account that was asked has a launcher {id}");
                }
                self.machines
                    .retain(|m| m.launcher.as_deref() == Some(id.as_str()));
            }
            Only::Repo(repo) => {
                let unsaid = &mut self.unsaid;
                self.machines.retain(|m| {
                    let open = m.is_cloud && m.state != State::Closed;
                    *unsaid += usize::from(m.repos.is_none() && open);
                    m.repos.as_ref().is_some_and(|repos| repos.contains(repo))
                });
            }
        }
        Ok(())
    }

    /// `machines` under the launcher that started each, with a count each.
    fn by_launcher(&self, machines: &[&Machine]) -> String {
        let mut groups: BTreeMap<(&str, Option<&str>), Vec<&Machine>> = BTreeMap::new();
        for &machine in machines {
            let key = (machine.login.as_str(), machine.launcher.as_deref());
            groups.entry(key).or_default().push(machine);
        }
        let mut lines = Vec::new();
        for ((login, launcher), machines) in &groups {
            let head = launcher.map_or_else(
                || "no launcher".to_string(),
                |id| {
                    let mut known = self.launchers.iter();
                    let known = known.find(|(whose, one)| whose == login && one.id.as_str() == id);
                    known.map_or_else(
                        || id.to_string(),
                        |(_, one)| format!("{} ({id})", one_line(&blank_keys(&one.name), 60)),
                    )
                },
            );
            lines.push(format!("  {head} on {login}: {}", machines.len()));
            lines.extend(machines.iter().map(|m| format!("    {}", m.named())));
        }
        if groups.len() > 1 {
            lines.push(
                "`--launcher ID` or `--repo OWNER/REPO` limits this to one of them.".to_string(),
            );
        }
        lines.join("\n")
    }

    /// Whether `login` did not answer.
    pub(super) fn failed(&self, login: &str) -> bool {
        self.failures.iter().any(|(silent, _)| silent == login)
    }

    /// The exit code the failures come to.
    pub(super) fn code(&self) -> i32 {
        let failed = self.failures.iter().chain(&self.unread);
        // A login that was never one for cloud machines has none that could be missing.
        let no_mac = self.no_mac.iter();
        let no_mac = no_mac.filter(|why| **why != MacLoginError::NoScope);
        shared_code(
            failed
                .map(|(_, why)| exit_code(why))
                .chain(no_mac.map(mac_code)),
        )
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
            .cuts
            .iter()
            .map(|(login, cut)| format!("{login}: {}", cut.what));
        let no_mac = self
            .no_mac
            .iter()
            .map(|why| format!("{why}; its machines are not shown"));
        let unsaid = (self.unsaid > 0).then(|| {
            let machines = counted(self.unsaid, "open machine");
            format!("left out: {machines} with no repository known")
        });
        failed
            .chain(unread)
            .chain(cut)
            .chain(no_mac)
            .chain(unsaid)
            .collect()
    }
}

impl Cloud {
    /// The sessions of the login `account` names, or of all, fetched at the same time, as far as
    /// `reach` says. Whose the login of this Mac is gets asked meanwhile, and then for its lists.
    pub(super) async fn fleet(&self, account: Option<&str>, reach: Reach) -> anyhow::Result<Fleet> {
        let file = self.store.read()?;
        let (logins, all) = if account.is_some() || file.usable().is_empty() {
            (self.logins(account).await?, false)
        } else {
            (
                file.usable()
                    .into_iter()
                    .map(|one| one.name.clone())
                    .collect(),
                true,
            )
        };
        let lists = join_all(logins.iter().map(|login| self.sessions_of(login, reach)));
        let (answers, mac) = join(lists, async {
            if !all {
                return Ok(None);
            }
            let Some(login) = self.find_mac(&file).await? else {
                return Ok(None);
            };
            let answer = self.sessions_of(&login, reach).await;
            Ok::<_, MacLoginError>(Some((login, answer)))
        })
        .await;
        let mut fleet = Fleet {
            logins: logins.clone(),
            ..Fleet::default()
        };
        let mut answers: Vec<_> = logins.into_iter().zip(answers).collect();
        match mac {
            Ok(Some((login, answer))) => {
                fleet.logins.push(login.clone());
                answers.push((login, answer));
            }
            Ok(None) | Err(MacLoginError::Absent) => {}
            Err(why) => fleet.no_mac = Some(why),
        }
        for (login, answer) in answers {
            match answer {
                Ok(listing) => {
                    let machines = listing.sessions.iter();
                    fleet
                        .machines
                        .extend(machines.filter_map(|raw| Machine::read(&login, &file, raw)));
                    let cuts = listing.cuts.into_iter().map(|cut| (login.clone(), cut));
                    fleet.cuts.extend(cuts);
                    let launchers = listing.launchers.into_iter();
                    fleet
                        .launchers
                        .extend(launchers.map(|one| (login.clone(), one)));
                }
                Err(why) => fleet.failures.push((login, why)),
            }
        }
        Ok(fleet)
    }

    async fn sessions_of(&self, login: &str, reach: Reach) -> anyhow::Result<Listing> {
        let client = self.client_for(login).await?;
        Ok(all_sessions(&client, reach).await?)
    }

    /// Machine `id` of `login` as it is now, without any list, or `None` when `login` has none
    /// such.
    pub(super) async fn machine_at(
        &self,
        login: &str,
        id: &CloudId,
    ) -> anyhow::Result<Option<Machine>> {
        let client = self.client_for(login).await?;
        let body = match client.get(&format!("/v1/code/sessions/{id}")).await {
            Ok(body) => body,
            Err(CloudError::Refused { status: 404, .. }) => return Ok(None),
            Err(why) => return Err(why.into()),
        };
        // What a list gives as a row lies one level down here.
        let mut session = body.get("response_shape").unwrap_or(&body).clone();
        if !session.is_object() {
            bail!("Anthropic's answer about {id} does not read as a session");
        }
        session["id"] = json!(id.as_str());
        Ok(Machine::read(login, &self.store.read()?, &session))
    }

    /// Ask each login in `asked` for the machine beside it and add what is there to `fleet`.
    pub(super) async fn look_up(&self, asked: &[(String, CloudId)], fleet: &mut Fleet) {
        for some in asked.chunks(AT_ONCE) {
            let answers = join_all(some.iter().map(|(login, id)| self.machine_at(login, id))).await;
            for ((login, id), answer) in some.iter().zip(answers) {
                match answer {
                    Ok(Some(machine)) if !fleet.machines.iter().any(|m| m.id == *id) => {
                        fleet.machines.push(machine);
                    }
                    Ok(_) => {}
                    Err(why) => {
                        if !fleet.failures.iter().any(|(silent, _)| silent == login) {
                            fleet.failures.push((login.clone(), why));
                        }
                    }
                }
            }
        }
    }

    /// What can hold `ids`. A whole id is asked for by itself, of the login known to have started
    /// it or else of every login. Only the start of an id needs the lists, and since a list can lack
    /// a machine, each one tcr recorded that it fits and that no list has is asked for as well.
    pub(super) async fn fleet_for(
        &self,
        ids: &[MachineId],
        account: Option<&str>,
    ) -> anyhow::Result<Fleet> {
        let file = self.store.read()?;
        let mut logins = Vec::new();
        let mut asked = Vec::new();
        let mut short = Vec::new();
        for id in ids {
            let full = id.as_api_id();
            let started = file.machines.get(&full);
            let owner = match started.filter(|_| account.is_none()) {
                Some(started) => self.owner(&file, started).await,
                None => None,
            };
            if started.is_none() && !id.is_whole() {
                short.push(id);
                continue;
            }
            if owner.is_none() && logins.is_empty() {
                logins = self.logins(account).await?;
            }
            let full: CloudId = full.parse().map_err(|why: String| anyhow!(why))?;
            match owner {
                Some(owner) => asked.push((owner, full)),
                None => asked.extend(logins.iter().map(|login| (login.clone(), full.clone()))),
            }
        }
        let mut fleet = if short.is_empty() {
            Fleet::default()
        } else {
            self.fleet(account, Reach::Sure).await?
        };
        for (full, started) in &file.machines {
            let listed = fleet.machines.iter().any(|m| m.id.as_str() == full);
            if listed || !short.iter().any(|id| id.begins(full)) {
                continue;
            }
            let owner = self.owner(&file, started).await;
            if let Some(owner) = owner.filter(|one| account.is_none_or(|name| name == one)) {
                let full: CloudId = full.parse().map_err(|why: String| anyhow!(why))?;
                asked.push((owner, full));
            }
        }
        self.look_up(&asked, &mut fleet).await;
        for id in ids {
            if fleet.machines.iter().any(|m| id.begins(m.id.as_str())) {
                continue;
            }
            let why = self.may_be_hidden(&file, id, account).await;
            fleet.hidden.extend(why.map(|why| (id.clone(), why)));
        }
        Ok(fleet)
    }

    /// `tcr cloud machines`: one table over the logins, newest activity first. The lists say all
    /// the table shows, but for the last activity of helpers, a task not learned yet, and a bucket
    /// that settles nothing. With `json` each open machine costs one small read more, for its
    /// helpers and its last words.
    pub async fn machines(
        &self,
        account: Option<&str>,
        only: Option<&Only>,
        all: bool,
        json: bool,
    ) -> anyhow::Result<Reply> {
        let reach = if all { Reach::All } else { Reach::Recent };
        let mut fleet = self.fleet(account, reach).await?;
        let ids: Vec<String> = fleet
            .machines
            .iter()
            .map(|m| bare(m.id.as_str()).to_string())
            .collect();
        if let Some(only) = only {
            fleet.keep_only(only)?;
        }
        fleet
            .machines
            .retain(|m| m.is_cloud && (all || m.state != State::Closed));
        self.look_at(&mut fleet, GLANCE, |m| {
            matches!(m.state, State::Idle | State::HelpersRunning)
                || wants_task(m)
                || (json && m.state != State::Closed)
        })
        .await;
        fleet.machines.sort_by_key(|m| std::cmp::Reverse(m.last_ms));
        let out = if json {
            let rows: Vec<Value> = fleet.machines.iter().map(Machine::to_json).collect();
            serde_json::to_string_pretty(&rows)?
        } else if fleet.machines.is_empty() {
            let open = if all { "" } else { "open " };
            format!("No {open}cloud machines{}.", of_only(only))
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
        let mut notes = fleet.notes();
        // What one launcher started is on the account that has it, and that one was asked.
        if account.is_none() && !matches!(only, Some(Only::Launcher(_))) {
            notes.extend(self.started_out_of_sight()?);
        }
        Ok(Reply {
            out,
            notes,
            code: fleet.code(),
        })
    }

    /// A note for each account on which tcr started machines in the last days and that is not
    /// signed in now.
    fn started_out_of_sight(&self) -> anyhow::Result<Vec<String>> {
        let file = self.store.read()?;
        let signed_in = self.accounts_in(&file);
        let since = crate::now_ms() - QUIET_MS;
        let mut missing: BTreeMap<&str, usize> = BTreeMap::new();
        for started in file.machines.values().filter(|one| one.at_ms > since) {
            if !signed_in.iter().any(|one| one.has_started(started)) {
                *missing.entry(&started.login).or_default() += 1;
            }
        }
        let notes = missing.into_iter().map(|(login, count)| {
            format!(
                "tcr started {} on {login} in the last {QUIET_DAYS} days, with a login that is not \
                 here now: not shown, and may still run",
                counted(count, "machine")
            )
        });
        Ok(notes.collect())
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
        let sent = match self.send_to(machine, text).await {
            Ok(body) => {
                let deadline = Instant::now() + self.send_wait;
                let begun = self.begun(machine, &body, deadline).await;
                begun.map(|begun| (body, begun))
            }
            Err(why) => Err(why),
        };
        self.note_action(Action::Send, machine, &sent).await;
        let (body, begun) = sent?;
        let mut reply = if json {
            Reply::json(&body)?
        } else {
            Reply::of(format!(
                "Sent to {}.\nFollow it: tcr cloud log {} --follow",
                machine.named(),
                machine.id
            ))
        };
        if !begun {
            reply.notes.push(
                "It has not begun to work on it yet. If its organization has too many machines at \
                 work, `tcr cloud wait` and `tcr cloud log --follow` say so."
                    .to_string(),
            );
        }
        Ok(reply)
    }

    /// `tcr cloud send --file`: one message a line, `id TAB text`. One result line a message, in
    /// the file's order. A line that does not read refuses the file before anything is sent; a
    /// machine that refuses its message does not keep the others from theirs. The logs are looked
    /// at once all are sent, so the whole file waits for its machines once.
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
        let mut posted: Vec<anyhow::Result<(&Machine, Value)>> = Vec::new();
        for some in messages.chunks(SENDS_AT_ONCE) {
            let sends = some
                .iter()
                .map(|(id, text)| self.send_picked(&fleet, id, text));
            posted.extend(join_all(sends).await);
        }
        let deadline = Instant::now() + self.send_wait;
        let mut begun: Vec<anyhow::Result<bool>> = Vec::new();
        for some in posted.chunks(AT_ONCE) {
            let looks = some.iter().map(|sent| self.begun_if_sent(sent, deadline));
            begun.extend(join_all(looks).await);
        }
        let results: Vec<anyhow::Result<()>> = posted
            .into_iter()
            .zip(begun)
            .map(|(sent, begun)| sent.and_then(|_| begun.map(|_| ())))
            .collect();
        for (id, result) in ids.iter().zip(&results) {
            if let Ok(machine) = fleet.pick(id)
                && machine.open_cloud("send to").is_ok()
            {
                self.note_action(Action::Send, machine, result).await;
            }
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

    async fn send_picked<'a>(
        &self,
        fleet: &'a Fleet,
        id: &MachineId,
        text: &str,
    ) -> anyhow::Result<(&'a Machine, Value)> {
        let machine = fleet.pick(id)?;
        machine.open_cloud("send to")?;
        Ok((machine, self.send_to(machine, text).await?))
    }

    /// [`Self::begun`] for one result of [`Self::send_picked`]. Of a message that was not sent
    /// there is nothing to learn.
    async fn begun_if_sent(
        &self,
        sent: &anyhow::Result<(&Machine, Value)>,
        deadline: Instant,
    ) -> anyhow::Result<bool> {
        match sent {
            Ok((machine, body)) => self.begun(machine, body, deadline).await,
            Err(_) => Ok(false),
        }
    }

    /// Whether `machine` has begun on the message that `sent` answers, as far as its log says by
    /// `deadline`. Anthropic accepts a message for an account with too many machines at work and
    /// then drops it, which only the log tells: that is the error here.
    async fn begun(
        &self,
        machine: &Machine,
        sent: &Value,
        deadline: Instant,
    ) -> anyhow::Result<bool> {
        // A machine at work has its place.
        if matches!(machine.state, State::Working | State::HelpersRunning) {
            return Ok(true);
        }
        let Some(asked_at) = sequence(&sent["results"][0]) else {
            return Ok(false);
        };
        loop {
            match self.logged_after(machine, asked_at).await {
                Ok(events) => {
                    if let Some(refusal) = not_run(&events) {
                        let refused = vec![(machine.login.clone(), refusal)];
                        self.remember(Vec::new(), refused).await;
                        return Err(coded(
                            AT_LIMIT,
                            format!(
                                "the message to {} did not run: {TOO_MANY_HELP}",
                                machine.named()
                            ),
                        ));
                    }
                    let begun = |event: &Value| {
                        matches!(event["event_type"].as_str(), Some("assistant" | "result"))
                    };
                    if events.iter().any(begun) {
                        return Ok(true);
                    }
                }
                // The message is on its way, so a failed look is not a failed send.
                Err(why) => tracing::warn!(
                    error = %why, machine = %machine.id,
                    "could not look whether the machine began on the message"
                ),
            }
            if Instant::now() >= deadline {
                return Ok(false);
            }
            tokio::time::sleep(self.poll).await;
        }
    }

    /// The events of `machine` after the one numbered `after`, newest first.
    async fn logged_after(&self, machine: &Machine, after: u64) -> anyhow::Result<Vec<Value>> {
        let client = self.client_for(&machine.login).await?;
        let path = format!("/v1/code/sessions/{}/events?limit=50", machine.id);
        let body = client.get(&path).await?;
        let newer = list(&body, "data")
            .iter()
            .filter(|event| sequence(event).is_some_and(|number| number > after));
        Ok(newer.cloned().collect())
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
                _ if exit_code(why) == AT_LIMIT => Outcome::Limited,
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
    /// open. `confirm` is shown the list, by launcher: an account can hold the machines of several
    /// people and projects.
    pub async fn close_idle(
        &self,
        account: Option<&str>,
        only: Option<&Only>,
        confirm: impl FnOnce(&str) -> anyhow::Result<bool>,
    ) -> anyhow::Result<Reply> {
        let mut fleet = self.fleet(account, Reach::Sure).await?;
        if let Some(only) = only {
            fleet.keep_only(only)?;
        }
        self.look_at(&mut fleet, THOROUGH, |m| {
            m.is_cloud && matches!(m.state, State::Idle | State::Finished)
        })
        .await;
        let idle: Vec<&Machine> = fleet
            .machines
            .iter()
            .filter(|m| m.is_cloud && m.state == State::Finished)
            .collect();
        let mut reply = if idle.is_empty() {
            Reply::of(format!("No finished cloud machines{}.", of_only(only)))
        } else if confirm(&format!(
            "Finished machines to close: {}\n{}",
            idle.len(),
            fleet.by_launcher(&idle)
        ))? {
            self.archive_finished(&idle).await
        } else {
            Reply::of("Closed nothing.")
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

    /// What `machine` is doing now, from a new answer about it and a thorough look.
    async fn state_now(&self, machine: &Machine) -> anyhow::Result<State> {
        let mut fleet = Fleet::default();
        let now = self.machine_at(&machine.login, &machine.id).await?;
        fleet.machines.extend(now);
        self.look_at(&mut fleet, THOROUGH, |m| {
            matches!(m.state, State::Idle | State::Finished)
        })
        .await;
        if let Some((_, why)) = fleet.unread.pop() {
            return Err(why.context("its events were not read"));
        }
        fleet
            .machines
            .pop()
            .map(|m| m.state)
            .ok_or_else(|| coded(GONE, "it is no longer there".to_string()))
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

/// ` of …` for what `only` limits a verb to, and nothing without it.
fn of_only(only: Option<&Only>) -> String {
    only.map_or_default(|only| format!(" of {only}"))
}

/// `1 machine` or `2 machines`.
fn counted(count: usize, what: &str) -> String {
    let s = if count == 1 { "" } else { "s" };
    format!("{count} {what}{s}")
}

/// Who started `machine`, as the table says it.
const fn started_by(machine: &Machine) -> &'static str {
    if machine.ours { "tcr" } else { "elsewhere" }
}

/// How much of the lists is read. Back to sessions quiet for [`QUIET_DAYS`] and no further are:
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Reach {
    /// All of them.
    Brief,
    /// The plain one.
    Recent,
    /// The plain one. The first page of a list with several is then read again: a session that
    /// became active meanwhile moved there from a page not read yet. For what an id or a close
    /// rests on.
    Sure,
    /// None.
    All,
}

/// The sessions of the account behind `client`, each once: what its launchers started, and the
/// plain list, which holds the rest.
pub(super) async fn all_sessions(
    client: &CloudClient,
    reach: Reach,
) -> Result<Listing, CloudError> {
    let quiet = crate::now_ms() - QUIET_MS;
    let plain = (reach != Reach::All).then_some(quiet);
    let launched = (reach == Reach::Brief).then_some(quiet);
    let (mut listing, (plain, end)) = try_join(
        launched_sessions(client, launched, reach),
        read_list(client, "", plain, reach),
    )
    .await?;
    listing.sessions.extend(plain);
    listing.cuts.extend(Cut::plain(&end));
    // A session that moves while the pages of a list are read can be on two of them.
    let mut seen = HashSet::new();
    listing
        .sessions
        .retain(|session| seen.insert(session["id"].to_string()));
    Ok(listing)
}

/// What every launcher of the account started: one list a launcher.
async fn launched_sessions(
    client: &CloudClient,
    since_ms: Option<i64>,
    reach: Reach,
) -> Result<Listing, CloudError> {
    let mut listing = Listing::default();
    let (launchers, whole) = all_launchers(client).await?;
    if !whole {
        listing.cuts.push(Cut {
            what: "the list of launchers is longer than was read, and the machines of the others \
                   are missing"
                .to_string(),
            launchers: true,
            quiet: false,
        });
    }
    for some in launchers.chunks(LISTS_AT_ONCE) {
        let queries: Vec<String> = some
            .iter()
            .map(|launcher| format!("&trigger_id={}", launcher.id))
            .collect();
        let lists = join_all(
            queries
                .iter()
                .map(|query| read_list(client, query, since_ms, reach)),
        )
        .await;
        for (launcher, answer) in some.iter().zip(lists) {
            let (sessions, end) = answer?;
            listing.sessions.extend(sessions);
            listing.cuts.extend(Cut::of_launcher(&end, &launcher.id));
        }
    }
    listing.launchers = launchers;
    Ok(listing)
}

/// The account's launchers, and whether those are all.
async fn all_launchers(client: &CloudClient) -> Result<(Vec<Launcher>, bool), CloudError> {
    let mut launchers = Vec::new();
    let mut cursor = String::new();
    for _ in 0..MAX_PAGES {
        let path = format!("/v1/code/triggers?limit=100{cursor}");
        let body = client.get(&path).await?;
        launchers.extend(list(&body, "data").iter().filter_map(Launcher::read));
        match next_page(&body) {
            Some(next) => cursor = next,
            None => return Ok((launchers, body["has_more"] != true)),
        }
    }
    Ok((launchers, false))
}

/// Where the reading of a list ended.
enum End {
    /// At its end.
    Whole,
    /// At sessions quiet since before the time asked for.
    Quiet,
    /// At [`MAX_PAGES`].
    Full,
}

/// One session list, newest activity first, and its first page once more for [`Reach::Sure`].
/// `since_ms` and `query` are [`read_pages`]'.
async fn read_list(
    client: &CloudClient,
    query: &str,
    since_ms: Option<i64>,
    reach: Reach,
) -> Result<(Vec<Value>, End), CloudError> {
    let (sessions, pages, end) = read_pages(client, query, since_ms).await?;
    if pages == 1 || reach != Reach::Sure {
        return Ok((sessions, end));
    }
    let body = client
        .get(&format!("/v1/code/sessions?limit=100{query}"))
        .await?;
    // First, so that of a session read twice the newer row is kept.
    let mut all = list(&body, "data").to_vec();
    all.extend(sessions);
    Ok((all, end))
}

/// The pages of one session list, and how many they were. With `since_ms` it ends after the first
/// page that reaches back further. `query` is added to the address.
async fn read_pages(
    client: &CloudClient,
    query: &str,
    since_ms: Option<i64>,
) -> Result<(Vec<Value>, usize, End), CloudError> {
    let mut sessions: Vec<Value> = Vec::new();
    let mut cursor = String::new();
    for page in 1..=MAX_PAGES {
        let path = format!("/v1/code/sessions?limit=100{query}{cursor}");
        let body = client.get(&path).await?;
        sessions.extend_from_slice(list(&body, "data"));
        let Some(next) = next_page(&body) else {
            return Ok((sessions, page, End::Whole));
        };
        cursor = next;
        let oldest = sessions
            .last()
            .and_then(|last| time_at(last, "last_event_at"));
        if let (Some(since), Some(oldest)) = (since_ms, oldest)
            && oldest < since
        {
            return Ok((sessions, page, End::Quiet));
        }
    }
    Ok((sessions, MAX_PAGES, End::Full))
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

//! `tcr-cloud.json`: the logins `tcr cloud` uses, and what it remembers about the machines it
//! started.
//!
//! A file of its own, never part of `tcr.json`: a running server writes the config back from its
//! own view of it, and an older one would drop these rows.
//!
//! A login in `tcr.json` that may have cloud machines, which is what `tcr login` makes, is kept
//! there alone. It is read along with this file ([`CloudFile::usable`]) and never written here, and
//! renewing it is the proxy's work.
//!
//! Every write goes through [`CloudStore::lock`], which takes an advisory lock and then reads the
//! file again. A cloud token that is renewed lives 8 hours and its refresh token works once, so a process
//! that refreshed from a copy it read before the lock could spend a token another process had
//! already rotated, and the login would be dead.

use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::io::Write as _;
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::{Path, PathBuf};

use anyhow::{Context as _, anyhow, bail};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::base::config::{Account, LoginTerms};
use crate::base::identity::{mint_name, org_key_of};
use crate::clients::oauth::normalize_expires_at;
use crate::stores::cache_file::{CacheRead, Layout, read_cache, write_cache};

const VERSION: u32 = 1;

/// How long `tcr status` shows one count. TcrBar runs `tcr status --json` every three seconds,
/// and each count asks Anthropic, for every login, for its launchers, for the list of each of them
/// and for the plain list: a dozen requests or more.
const USE_FRESH_MS: i64 = 60 * 1000;

/// Anthropic counts machine starts over the past hour.
pub const START_WINDOW_MS: i64 = 60 * 60 * 1000;

/// How long a started machine is remembered. After that `tcr cloud machines` says it was started
/// elsewhere.
const SESSION_KEPT_MS: i64 = 90 * 24 * 60 * 60 * 1000;

/// How long a line of the action record is kept: the usage ledger's default,
/// `usageRetentionDays`.
const RECORD_KEPT_MS: i64 = 90 * 24 * 60 * 60 * 1000;

/// One account signed in for cloud machines. No `Debug`: it holds live tokens.
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CloudLogin {
    pub name: String,
    pub account_uuid: String,
    #[serde(default)]
    pub org_uuid: Option<String>,
    #[serde(default)]
    pub org_name: Option<String>,
    pub access_token: String,
    pub refresh_token: String,
    /// Epoch milliseconds.
    pub expires_at: i64,
    /// Whether it ends at `expires_at`: a sign-in for 30 days, whose refresh token is dead by
    /// then. One of an older tcr is renewed every 8 hours instead, and does not say how long.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub long_lived: bool,
    /// Whether Anthropic refused it, or its last renewal. It is asked again all the same.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub refused: bool,
    /// The name of its account in `tcr.json`, for a login that is kept there.
    #[serde(skip)]
    pub pool_row: Option<String>,
}

impl CloudLogin {
    /// The login of a row of `tcr.json`, if it may have cloud machines. It goes by the row's name.
    pub fn of_row(row: Account) -> Option<Self> {
        let terms = row
            .settled_login_terms(crate::now_ms())
            .filter(LoginTerms::covers_cloud)?;
        let expires_at = row.expires_at.map_or_default(normalize_expires_at);
        Some(Self {
            name: row.name.clone(),
            account_uuid: row.account_uuid?,
            org_uuid: row.org_uuid,
            org_name: row.org_name,
            access_token: row.access_token,
            refresh_token: row.refresh_token.unwrap_or_default(),
            expires_at,
            // A token that was renewed before the end is one of 8 hours.
            long_lived: terms.ends_at.is_some_and(|ends_at| expires_at >= ends_at),
            refused: false,
            pool_row: Some(row.name),
        })
    }

    /// Whether it is a login of this account in this organization.
    pub fn is_of(
        &self,
        account_uuid: &str,
        org_uuid: Option<&str>,
        org_name: Option<&str>,
    ) -> bool {
        self.account_uuid == account_uuid
            && org_key_of(self.org_uuid.as_deref(), self.org_name.as_deref())
                == org_key_of(org_uuid, org_name)
    }

    /// When it ends, if that is known and within a week or past.
    pub fn ends_soon(&self, now_ms: i64) -> Option<i64> {
        let soon = self.expires_at - now_ms <= tcr_status_wire::SIGN_IN_AGAIN_MS;
        (self.long_lived && soon).then_some(self.expires_at)
    }

    /// Whether the person has to sign in again for it to go on.
    pub fn needs_sign_in(&self, now_ms: i64) -> bool {
        self.refused || self.ends_soon(now_ms).is_some()
    }
}

/// One machine start. Counted by account UUID, because Anthropic's hourly limit belongs to the
/// person: two organizations of one person are two logins and one count.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Start {
    pub account_uuid: String,
    /// The login it was made with. Machines at work count by its organization.
    #[serde(default)]
    pub login: String,
    pub at_ms: i64,
    /// The machine it brought. `None` while it is being made, and when its answer was lost.
    #[serde(default)]
    pub machine: Option<String>,
}

/// Which login started a machine, and what it was asked to do.
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StartedMachine {
    pub login: String,
    pub launcher: String,
    pub task: String,
    pub at_ms: i64,
    /// The organization of `login`, whose name can pass to another: Claude Code may be signed in
    /// to a second organization of the same person. Not in rows of an older tcr.
    #[serde(default)]
    pub org_uuid: Option<String>,
    /// Its repositories, each as `owner/repo`. `None` when they are not known.
    #[serde(default)]
    pub repos: Option<Vec<String>>,
}

/// The task of a machine something else started, as its log said.
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SeenTask {
    pub task: String,
    pub at_ms: i64,
    /// Whether `task` was read without the launcher's own prompt. Not in rows of an older tcr, which
    /// could take that prompt for the task; those are read again once.
    #[serde(default)]
    pub without_prompt: bool,
}

/// What tcr did to a machine.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Action {
    Start,
    Send,
    Stop,
    Close,
}

/// How it went.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Outcome {
    Ok,
    /// The launcher or the account was at its hourly limit, or the account had too many machines at
    /// work.
    #[serde(rename = "429")]
    Limited,
    Failed,
}

/// One line of `tcr-cloud-actions.jsonl`. It never holds the text of a task or a message.
#[derive(Debug, Serialize, Deserialize)]
pub struct ActionLine {
    /// Epoch milliseconds.
    pub t: i64,
    pub account: String,
    /// `None` for a start that brought no machine.
    pub machine: Option<String>,
    pub action: Action,
    pub outcome: Outcome,
}

/// The whole file.
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CloudFile {
    version: u32,
    /// The logins saved here.
    #[serde(default)]
    pub logins: Vec<CloudLogin>,
    /// Those of `tcr.json`. One of an account that is saved here too goes by the name it has here.
    #[serde(skip)]
    pool: Vec<CloudLogin>,
    /// Those of the pool that Anthropic refused: the name of the row, and when the login ends,
    /// which tells it from the one that replaces it.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    refused_pool: BTreeMap<String, i64>,
    #[serde(default)]
    pub starts: Vec<Start>,
    /// An account UUID, a launcher id or a [`places_key`], and the epoch millisecond
    /// its limit ends.
    #[serde(default)]
    pub benched_until: BTreeMap<String, i64>,
    /// The environment chosen for new launchers, by id. Not in the login's own row, which a new
    /// sign-in replaces and the login of this Mac does not have. The key is the person's with the
    /// organization's, because an environment belongs to one member.
    #[serde(default)]
    pub environments: BTreeMap<String, String>,
    /// By full session id.
    #[serde(default)]
    pub machines: BTreeMap<String, StartedMachine>,
    /// By full session id, for machines that are not in `machines`.
    #[serde(default)]
    pub tasks: BTreeMap<String, SeenTask>,
}

impl Default for CloudFile {
    fn default() -> Self {
        Self {
            version: VERSION,
            logins: Vec::new(),
            pool: Vec::new(),
            refused_pool: BTreeMap::new(),
            starts: Vec::new(),
            benched_until: BTreeMap::new(),
            environments: BTreeMap::new(),
            machines: BTreeMap::new(),
            tasks: BTreeMap::new(),
        }
    }
}

/// What machines at work are counted by, and what is benched when there is no place for one: the
/// organization. Without one, which no sign-in has shown yet, the person.
pub fn places_key(account_uuid: &str, org_uuid: Option<&str>, org_name: Option<&str>) -> String {
    format!(
        "places:{}",
        org_key_of(org_uuid, org_name).unwrap_or(account_uuid)
    )
}

impl CloudFile {
    /// Every login the verbs can use, one for each account and organization: the one of `tcr.json`
    /// until it ends or is refused, and else the one saved here.
    pub fn usable(&self) -> Vec<&CloudLogin> {
        let now = crate::now_ms();
        let in_pool = |saved: &CloudLogin| {
            self.pool
                .iter()
                .find(|pool| pool.name == saved.name && pool.expires_at > now && !pool.refused)
        };
        let saved = self
            .logins
            .iter()
            .map(|saved| in_pool(saved).unwrap_or(saved));
        let is_saved = |pool: &&CloudLogin| self.logins.iter().any(|one| one.name == pool.name);
        saved
            .chain(self.pool.iter().filter(|pool| !is_saved(pool)))
            .collect()
    }

    /// The login called exactly `name`, of [`Self::usable`].
    pub fn login(&self, name: &str) -> anyhow::Result<&CloudLogin> {
        self.usable()
            .into_iter()
            .find(|login| login.name == name)
            .ok_or_else(|| NoLogin(format!("no cloud login is called '{name}'")).into())
    }

    /// Keep that Anthropic refused `login`, unless another has taken its place meanwhile.
    pub fn note_refused(&mut self, login: &CloudLogin) {
        if let Some(row) = &login.pool_row {
            self.refused_pool.insert(row.clone(), login.expires_at);
            return;
        }
        let mut saved = self.logins.iter_mut();
        if let Some(saved) = saved.find(|one| one.access_token == login.access_token) {
            saved.refused = true;
        }
    }

    /// Starts in the past hour by the person `account_uuid` names, over all their logins.
    pub fn starts_last_hour(
        &self,
        account_uuid: &str,
        now_ms: i64,
    ) -> impl Iterator<Item = &Start> {
        self.starts
            .iter()
            .filter(move |s| s.account_uuid == account_uuid && s.at_ms > now_ms - START_WINDOW_MS)
    }

    /// When the limit on `key` (an account UUID or a launcher id) ends, if it has not yet.
    pub fn benched(&self, key: &str, now_ms: i64) -> Option<i64> {
        self.benched_until
            .get(key)
            .copied()
            .filter(|until| *until > now_ms)
    }

    /// Add `new`, or put it in place of the login of the same account and organization, which
    /// keeps its name. Returns the name it is saved under.
    pub fn save_login(&mut self, mut new: CloudLogin) -> String {
        let same = |old: &CloudLogin| {
            old.is_of(
                &new.account_uuid,
                new.org_uuid.as_deref(),
                new.org_name.as_deref(),
            )
        };
        if let Some(index) = self.logins.iter().position(same) {
            new.name.clone_from(&self.logins[index].name);
            let name = new.name.clone();
            self.logins[index] = new;
            return name;
        }
        let taken = self.logins.iter().map(|l| l.name.clone()).collect();
        new.name = mint_name(
            &new.name,
            new.org_name.as_deref(),
            new.org_uuid.as_deref(),
            &taken,
        );
        let name = new.name.clone();
        self.logins.push(new);
        name
    }

    /// Drop what no longer says anything: starts past the hour, ended limits, old machines.
    fn prune(&mut self, now_ms: i64) {
        self.starts
            .retain(|start| start.at_ms > now_ms - START_WINDOW_MS);
        self.benched_until.retain(|_, until| *until > now_ms);
        self.refused_pool.retain(|_, ends_at| *ends_at > now_ms);
        self.machines
            .retain(|_, machine| machine.at_ms > now_ms - SESSION_KEPT_MS);
        self.tasks
            .retain(|_, seen| seen.at_ms > now_ms - SESSION_KEPT_MS);
    }
}

/// The login asked for is not there. Its own type because it has its own exit code.
#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct NoLogin(pub String);

/// The count `tcr status` last took.
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SavedUse {
    version: u32,
    at_ms: i64,
    cloud: tcr_status_wire::CloudUse,
}

/// The logins of the config at `path` that may have cloud machines. Where `file` has one of the same
/// account, they go by its name.
///
/// Read off the document and not with [`crate::base::config::load`], which mends what it finds.
fn pool_logins(path: &Path, file: &CloudFile) -> anyhow::Result<Vec<CloudLogin>> {
    let saved = &file.logins;
    let shown = path.display();
    let text = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(err) => return Err(err).with_context(|| format!("reading {shown}")),
    };
    // Only the position, as in `CloudStore::read`: serde can quote a token.
    let document: Value = serde_json::from_str(&text).map_err(|err| {
        anyhow!(
            "{shown} is not JSON (line {}, column {})",
            err.line(),
            err.column()
        )
    })?;
    let mut taken: HashSet<String> = saved.iter().map(|login| login.name.clone()).collect();
    let mut logins: Vec<CloudLogin> = Vec::new();
    let rows = document["accounts"].as_array().into_iter().flatten();
    for row in rows.filter(|row| row.get("loginTerms").is_some()) {
        let row: Account = Account::deserialize(row)
            .map_err(|_| anyhow!("an account in {shown} does not read as one"))?;
        let Some(mut login) = CloudLogin::of_row(row) else {
            continue;
        };
        let (org_uuid, org_name) = (login.org_uuid.as_deref(), login.org_name.as_deref());
        let same = saved
            .iter()
            .find(|one| one.is_of(&login.account_uuid, org_uuid, org_name));
        login.refused = file.refused_pool.get(&login.name) == Some(&login.expires_at);
        login.name = match same {
            Some(same) => same.name.clone(),
            None => mint_name(&login.name, org_name, org_uuid, &taken),
        };
        taken.insert(login.name.clone());
        logins.push(login);
    }
    Ok(logins)
}

/// The file beside one config.
#[derive(Clone)]
pub struct CloudStore {
    config_path: PathBuf,
    path: PathBuf,
    record_path: PathBuf,
    use_path: PathBuf,
    lock_path: PathBuf,
    create_lock_path: PathBuf,
}

/// The file as read under the lock, which is held until this is dropped.
pub struct LockedCloud {
    pub file: CloudFile,
    path: PathBuf,
    _lock: fs::File,
}

impl LockedCloud {
    /// Write the file: atomic, `0600`, flushed to the disk, because a lost rotated refresh token
    /// is a lost login.
    pub fn save(&mut self) -> anyhow::Result<()> {
        self.file.prune(crate::now_ms());
        let json = serde_json::to_string_pretty(&self.file)?;
        crate::base::config::write_atomic(&self.path, &json)
            .with_context(|| format!("writing {}", self.path.display()))
    }
}

impl CloudStore {
    /// The store beside `config_file`.
    pub fn beside(config_file: &Path) -> Self {
        Self {
            config_path: config_file.to_path_buf(),
            path: crate::base::paths::cloud_file(config_file),
            record_path: crate::base::paths::cloud_record_file(config_file),
            use_path: crate::base::paths::cloud_use_file(config_file),
            lock_path: crate::base::paths::cloud_lock_file(config_file),
            create_lock_path: crate::base::paths::cloud_create_lock_file(config_file),
        }
    }

    /// The file now, with the logins of the config beside it.
    pub fn read(&self) -> anyhow::Result<CloudFile> {
        let mut file = self.read_saved()?;
        file.pool = pool_logins(&self.config_path, &file)?;
        Ok(file)
    }

    /// The file itself. A missing one is an empty one; one that does not read is an error, so the
    /// credentials in it are never written over.
    fn read_saved(&self) -> anyhow::Result<CloudFile> {
        let path = self.path.display();
        let text = match fs::read_to_string(&self.path) {
            Ok(text) => text,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                return Ok(CloudFile::default());
            }
            Err(err) => return Err(err).with_context(|| format!("reading {path}")),
        };
        // Only the position: serde's own message can quote the value it choked on, and the values
        // here are tokens.
        let file: CloudFile = serde_json::from_str(&text).map_err(|err| {
            anyhow!(
                "{path} does not read as tcr's cloud logins (line {}, column {})",
                err.line(),
                err.column()
            )
        })?;
        if file.version != VERSION {
            bail!(
                "{path} has format version {}, and this tcr reads {VERSION}",
                file.version
            );
        }
        Ok(file)
    }

    /// Take the writers' lock, then read the file.
    pub async fn lock(&self) -> anyhow::Result<LockedCloud> {
        let lock = lock_file(self.lock_path.clone()).await?;
        Ok(LockedCloud {
            file: self.read()?,
            path: self.path.clone(),
            _lock: lock,
        })
    }

    /// One change to the file, under the lock.
    pub async fn update<T>(&self, change: impl FnOnce(&mut CloudFile) -> T) -> anyhow::Result<T> {
        let mut locked = self.lock().await?;
        let out = change(&mut locked.file);
        locked.save()?;
        Ok(out)
    }

    /// The count `tcr status` took within the last minute, if there is one.
    pub fn recent_use(&self, now_ms: i64) -> Option<tcr_status_wire::CloudUse> {
        match read_cache::<SavedUse>(&self.use_path, VERSION) {
            CacheRead::Read(saved) => (0..USE_FRESH_MS)
                .contains(&(now_ms - saved.at_ms))
                .then_some(saved.cloud),
            CacheRead::Missing | CacheRead::Degraded(_) => None,
        }
    }

    /// Keep `cloud` for [`Self::recent_use`]. It takes no lock: two writers at once each leave a
    /// whole and recent count.
    pub fn save_use(&self, now_ms: i64, cloud: &tcr_status_wire::CloudUse) -> anyhow::Result<()> {
        let saved = SavedUse {
            version: VERSION,
            at_ms: now_ms,
            cloud: cloud.clone(),
        };
        write_cache(&self.use_path, &saved, Layout::Compact)
            .with_context(|| format!("writing {}", self.use_path.display()))
    }

    /// Add `line` to the action record, and drop the lines older than [`RECORD_KEPT_MS`]. Takes the
    /// writers' lock, so never call it while holding one.
    pub async fn record(&self, line: &ActionLine) -> anyhow::Result<()> {
        let _lock = lock_file(self.lock_path.clone()).await?;
        let path = &self.record_path;
        let old = match fs::read_to_string(path) {
            Ok(text) => text,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => String::new(),
            Err(err) => return Err(err).with_context(|| format!("reading {}", path.display())),
        };
        let cutoff = line.t - RECORD_KEPT_MS;
        let expired =
            |line: &str| serde_json::from_str::<ActionLine>(line).is_ok_and(|line| line.t < cutoff);
        let new = serde_json::to_string(line)?;
        // Lines are in time order, so an unexpired first one means there is nothing to drop.
        if old.lines().next().is_some_and(expired) {
            let mut kept: Vec<&str> = old.lines().filter(|line| !expired(line)).collect();
            kept.push(&new);
            return crate::base::config::write_atomic(path, &(kept.join("\n") + "\n"))
                .with_context(|| format!("writing {}", path.display()));
        }
        fs::OpenOptions::new()
            .append(true)
            .create(true)
            .mode(0o600)
            .open(path)
            .and_then(|mut file| file.write_all(format!("{new}\n").as_bytes()))
            .with_context(|| format!("writing {}", path.display()))
    }

    /// The lines of the action record from `since_ms` on.
    pub fn recent_actions(&self, since_ms: i64) -> anyhow::Result<Vec<ActionLine>> {
        let text = match fs::read_to_string(&self.record_path) {
            Ok(text) => text,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(err) => {
                return Err(err).with_context(|| format!("reading {}", self.record_path.display()));
            }
        };
        let lines = text
            .lines()
            .filter_map(|line| serde_json::from_str::<ActionLine>(line).ok());
        Ok(lines.filter(|line| line.t >= since_ms).collect())
    }

    /// Held while a launcher is created, so starts running at once do not each create one: a
    /// launcher cannot be deleted. Released when the returned handle drops.
    pub async fn lock_creation(&self) -> anyhow::Result<fs::File> {
        lock_file(self.create_lock_path.clone()).await
    }
}

/// An exclusive advisory lock on `path`, waited for off the async workers.
async fn lock_file(path: PathBuf) -> anyhow::Result<fs::File> {
    tokio::task::spawn_blocking(move || {
        if let Some(dir) = path.parent().filter(|dir| !dir.as_os_str().is_empty()) {
            fs::create_dir_all(dir)?;
        }
        let file = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(&path)?;
        file.lock()?;
        Ok::<_, std::io::Error>(file)
    })
    .await
    .context("the lock task stopped")?
    .context("locking the cloud logins")
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::PermissionsExt as _;

    use super::*;

    fn login(name: &str, account: &str, org: &str) -> CloudLogin {
        CloudLogin {
            name: name.to_string(),
            account_uuid: account.to_string(),
            org_uuid: Some(org.to_string()),
            org_name: Some(format!("Org {org}")),
            access_token: format!("at-{name}"),
            refresh_token: format!("rt-{name}"),
            expires_at: 1,
            long_lived: false,
            refused: false,
            pool_row: None,
        }
    }

    #[tokio::test]
    async fn the_file_sits_beside_the_config_and_only_its_owner_reads_it() {
        let dir = tempfile::tempdir().unwrap();
        let store = CloudStore::beside(&dir.path().join("other.json"));
        store
            .update(|file| file.save_login(login("alice@example.com", "a", "1")))
            .await
            .unwrap();
        let path = dir.path().join("tcr-cloud.json");
        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        assert_eq!(store.read().unwrap().logins.len(), 1);
    }

    #[test]
    fn a_second_login_replaces_its_own_row_and_no_other() {
        let mut file = CloudFile::default();
        assert_eq!(
            file.save_login(login("alice@example.com", "a", "1")),
            "alice@example.com"
        );
        assert_eq!(
            file.save_login(login("alice@example.com", "a", "2")),
            "alice@example.com/org-2"
        );
        let mut again = login("alice@example.com", "a", "2");
        again.access_token = "at-new".to_string();
        assert_eq!(file.save_login(again), "alice@example.com/org-2");
        let tokens: Vec<&str> = file
            .logins
            .iter()
            .map(|l| l.access_token.as_str())
            .collect();
        assert_eq!(tokens, ["at-alice@example.com", "at-new"]);
    }

    /// A row of an older tcr reads, and a sign-in asks for a new one in its last week.
    #[test]
    fn a_login_needs_a_sign_in_when_it_was_refused_or_ends_within_a_week() {
        const DAY_MS: i64 = 24 * 60 * 60 * 1000;
        let old = r#"{"name":"a","accountUuid":"u","accessToken":"at","refreshToken":"rt",
            "expiresAt":1}"#;
        let mut login: CloudLogin = serde_json::from_str(old).unwrap();
        assert!(!login.needs_sign_in(0));
        login.long_lived = true;
        login.expires_at = 8 * DAY_MS;
        assert!(!login.needs_sign_in(0));
        assert_eq!(login.ends_soon(DAY_MS), Some(8 * DAY_MS));
        assert!(login.needs_sign_in(DAY_MS));
        login.long_lived = false;
        login.refused = true;
        assert!(login.needs_sign_in(0));
    }

    /// The record grows by a line, drops what is past its age, and stays its owner's alone.
    #[tokio::test]
    async fn the_action_record_is_bounded_by_age() {
        let dir = tempfile::tempdir().unwrap();
        let store = CloudStore::beside(&dir.path().join("tcr.json"));
        let line = |t: i64| ActionLine {
            t,
            account: "alice@example.com".to_string(),
            machine: None,
            action: Action::Start,
            outcome: Outcome::Limited,
        };
        let path = dir.path().join("tcr-cloud-actions.jsonl");
        store.record(&line(1)).await.unwrap();
        store.record(&line(2)).await.unwrap();
        assert_eq!(
            fs::read_to_string(&path).unwrap().lines().next().unwrap(),
            r#"{"t":1,"account":"alice@example.com","machine":null,"action":"start","outcome":"429"}"#
        );
        store.record(&line(RECORD_KEPT_MS + 2)).await.unwrap();
        let times: Vec<i64> = fs::read_to_string(&path)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str::<ActionLine>(line).unwrap().t)
            .collect();
        assert_eq!(times, [2, RECORD_KEPT_MS + 2]);
        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }

    /// serde's message for a value of the wrong type quotes the value.
    #[test]
    fn a_damaged_file_is_refused_without_quoting_it() {
        let dir = tempfile::tempdir().unwrap();
        let store = CloudStore::beside(&dir.path().join("tcr.json"));
        fs::write(
            dir.path().join("tcr-cloud.json"),
            r#"{"version":1,"logins":"hidden-value"}"#,
        )
        .unwrap();
        let Err(err) = store.read() else {
            panic!("a damaged file must not read as an empty one");
        };
        let shown = format!("{err:?}");
        assert!(shown.contains("line 1"), "{shown}");
        assert!(!shown.contains("hidden-value"), "{shown}");
    }
}

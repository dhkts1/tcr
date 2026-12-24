//! `tcr setup claude-desktop`: the Claude Mac app on the tcr pool.
//!
//! # What the app offers
//!
//! Signed in to claude.ai, the app keeps chats and projects on Anthropic's
//! servers under one account, so nothing there can be pooled. The app also has
//! a third-party inference mode ("3P" in its own files) that sends every model
//! call to a gateway URL and keeps chats, projects and memory on this Mac, in
//! `~/Library/Application Support/Claude-3p`. This module selects that mode and
//! names tcr as the gateway. The two modes keep separate data, so the claude.ai
//! side is untouched and comes back with `--remove`.
//!
//! # The files, as the app reads them (checked against Claude 19.56994.1)
//!
//! - `configLibrary/_meta.json`: `{appliedId, entries: [{id, name}]}`. The app
//!   uses the entry `appliedId` names and nothing else.
//! - `configLibrary/<id>.json`: one configuration, a flat object of keys. The
//!   app moves the gateway key into the macOS keychain on its next launch and
//!   leaves a sealed value in the file, so the key read back is not the key
//!   written.
//! - `claude_desktop_config.json`: `deploymentMode` is `"1p"` once somebody
//!   chose the claude.ai sign-in, and that choice beats a local configuration.
//!
//! # `x-api-key`, not the app's default
//!
//! The app sends its key as a bearer token unless told otherwise. tcr relays a
//! request that brings its own bearer under that bearer on every path that is
//! not inference (`relay_mode` in `src/proxy/mod.rs`), so the model list would
//! be asked for with tcr's request key: a 401, and the key sent to Anthropic.
//! As `x-api-key` the same key is recognised as tcr's and never forwarded.

use std::path::{Path, PathBuf};

use serde::Serialize;
use serde_json::{Map, Value, json};

use super::{
    Change, FileChange, Homes, SetupError, proxy_base_url, read_optional, routes_to_port,
    write_file,
};

/// The id of tcr's own entry. Fixed, so that a later run, `--remove` and
/// `status` all recognise the entry without a marker in a file the app
/// rewrites. The app takes any id matching `[a-f0-9-]{36}`; `746372` is `tcr`.
pub const ENTRY_ID: &str = "74637200-0000-4000-8000-746372746372";

/// What the app's configuration window calls the entry.
const ENTRY_NAME: &str = "tcr";

/// The app's preference domain, which names an administrator's managed file.
const MANAGED_PLIST: &str = "com.anthropic.claudefordesktop.plist";

/// Where macOS keeps the preferences an administrator manages.
pub const MANAGED_PREFERENCES: &str = "/Library/Managed Preferences";

/// The app's data folder in third-party mode.
pub fn data_dir(homes: &Homes) -> PathBuf {
    homes
        .home
        .join("Library")
        .join("Application Support")
        .join("Claude-3p")
}

fn library(homes: &Homes) -> PathBuf {
    data_dir(homes).join("configLibrary")
}

fn meta_path(homes: &Homes) -> PathBuf {
    library(homes).join("_meta.json")
}

fn entry_path(homes: &Homes, id: &str) -> PathBuf {
    library(homes).join(format!("{id}.json"))
}

/// A JSON object file, or `None` when the file is absent.
fn read_object(path: &Path) -> Result<Option<Map<String, Value>>, SetupError> {
    let Some(text) = read_optional(path)? else {
        return Ok(None);
    };
    let malformed = |why: String| SetupError::Malformed {
        path: path.to_path_buf(),
        why,
    };
    match serde_json::from_str(&text) {
        Ok(Value::Object(object)) => Ok(Some(object)),
        Ok(_) => Err(malformed("is not a JSON object".to_string())),
        Err(error) => Err(malformed(format!("not readable as JSON: {error}"))),
    }
}

fn write_object(path: &Path, object: &Map<String, Value>) -> Result<(), SetupError> {
    write_file(path, &format!("{:#}\n", Value::Object(object.clone())))
}

/// The library index, checked once here: the applied id, the entries, and
/// whatever else the app keeps beside them, which is written back as it was.
struct Library {
    applied: Option<String>,
    entries: Vec<Value>,
    rest: Map<String, Value>,
}

fn entry_id(entry: &Value) -> Option<&str> {
    entry.get("id")?.as_str()
}

impl Library {
    fn read(path: &Path) -> Result<Self, SetupError> {
        let mut rest = read_object(path)?.unwrap_or_default();
        let applied = match rest.remove("appliedId") {
            Some(Value::String(id)) if !id.is_empty() => Some(id),
            _ => None,
        };
        let entries = match rest.remove("entries") {
            None => Vec::new(),
            Some(Value::Array(entries)) => entries,
            Some(other) => {
                return Err(SetupError::Malformed {
                    path: path.to_path_buf(),
                    why: format!("entries is {other}, which is not a list"),
                });
            }
        };
        Ok(Self {
            applied,
            entries,
            rest,
        })
    }

    fn is_tcrs(&self) -> bool {
        self.applied.as_deref() == Some(ENTRY_ID)
    }

    fn name_of(&self, id: &str) -> String {
        self.entries
            .iter()
            .find(|entry| entry_id(entry) == Some(id))
            .and_then(|entry| entry.get("name")?.as_str())
            .unwrap_or(id)
            .to_string()
    }

    fn write(self, path: &Path) -> Result<(), SetupError> {
        let mut object = self.rest;
        object.insert(
            "appliedId".to_string(),
            Value::String(self.applied.unwrap_or_default()),
        );
        object.insert("entries".to_string(), Value::Array(self.entries));
        write_object(path, &object)
    }
}

/// The gateway URL in a configuration: the flat key, or the nested spelling the
/// app's second schema version uses.
fn base_url_of(entry: &Map<String, Value>) -> Option<&str> {
    entry
        .get("inferenceGatewayBaseUrl")
        .or_else(|| entry.get("inference")?.get("baseUrl"))?
        .as_str()
}

/// The managed-preferences file that decides the app's configuration, if this
/// Mac has one: for the whole machine, or for any one user.
fn managed_file(root: &Path) -> Result<Option<PathBuf>, SetupError> {
    let machine = root.join(MANAGED_PLIST);
    if machine.exists() {
        return Ok(Some(machine));
    }
    let io = |source| SetupError::Io {
        path: root.to_path_buf(),
        source,
    };
    let listing = match std::fs::read_dir(root) {
        Ok(listing) => listing,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(source) => return Err(io(source)),
    };
    for user in listing {
        let file = user.map_err(io)?.path().join(MANAGED_PLIST);
        if file.exists() {
            return Ok(Some(file));
        }
    }
    Ok(None)
}

/// Point the Claude app at this proxy. `managed` is [`MANAGED_PREFERENCES`],
/// passed in so a test never reads the real one.
///
/// Refuses, writing nothing, when an administrator manages the app or when the
/// applied configuration is one tcr did not write. An applied configuration
/// that is empty (the app makes one when its configuration window is opened)
/// is nobody's choice, so tcr's goes in beside it.
pub fn install(
    homes: &Homes,
    port: u16,
    key: &str,
    managed: &Path,
) -> Result<FileChange, SetupError> {
    if !homes.macos {
        return Err(SetupError::DesktopNotMac);
    }
    if let Some(path) = managed_file(managed)? {
        return Err(SetupError::DesktopManaged { path });
    }
    let index = meta_path(homes);
    let mut library = Library::read(&index)?;
    if let Some(applied) = library.applied.as_deref().filter(|id| *id != ENTRY_ID) {
        let path = entry_path(homes, applied);
        if read_object(&path)?.is_some_and(|entry| !entry.is_empty()) {
            return Err(SetupError::DesktopConfigured {
                name: library.name_of(applied),
                path,
            });
        }
    }
    let preferences = data_dir(homes).join("claude_desktop_config.json");
    let chosen = read_object(&preferences)?;

    let path = entry_path(homes, ENTRY_ID);
    let before = read_object(&path)?;
    // Keys the user added to tcr's entry in the app (an MCP server, a model
    // list) stay. The app's nested schema cannot take flat keys, so an entry in
    // that form is written anew.
    let mut entry = before
        .clone()
        .filter(|entry| !entry.contains_key("inference") && !entry.contains_key("$schemaVersion"))
        .unwrap_or_default();
    entry.insert("inferenceProvider".to_string(), json!("gateway"));
    entry.insert(
        "inferenceGatewayBaseUrl".to_string(),
        json!(proxy_base_url(port)),
    );
    entry.insert("inferenceGatewayApiKey".to_string(), json!(key));
    entry.insert("inferenceGatewayAuthScheme".to_string(), json!("x-api-key"));
    // The app's own import of claude.ai chats and projects, off by default. An
    // answer already there is the user's.
    entry
        .entry("claudeAiImport")
        .or_insert_with(|| json!({ "enabled": true }));

    let change = match &before {
        Some(before) if *before == entry && library.is_tcrs() => Change::Unchanged,
        Some(_) => Change::Updated,
        None => Change::Added,
    };
    write_object(&path, &entry)?;
    if !library
        .entries
        .iter()
        .any(|entry| entry_id(entry) == Some(ENTRY_ID))
    {
        library
            .entries
            .push(json!({ "id": ENTRY_ID, "name": ENTRY_NAME }));
    }
    library.applied = Some(ENTRY_ID.to_string());
    // The index goes last: until it names the entry, the app ignores the entry.
    library.write(&index)?;
    if let Some(mut chosen) =
        chosen.filter(|chosen| chosen.get("deploymentMode") == Some(&json!("1p")))
    {
        chosen.insert("deploymentMode".to_string(), json!("3p"));
        write_object(&preferences, &chosen)?;
    }
    Ok(FileChange { path, change })
}

/// Take tcr's entry back out, so the app opens on claude.ai again. Every other
/// configuration stays, and so do the chats and projects made in this mode:
/// they exist nowhere else.
pub fn remove(homes: &Homes) -> Result<FileChange, SetupError> {
    if !homes.macos {
        return Err(SetupError::DesktopNotMac);
    }
    let index = meta_path(homes);
    let path = entry_path(homes, ENTRY_ID);
    let mut library = Library::read(&index)?;
    let listed = library.entries.len();
    library
        .entries
        .retain(|entry| entry_id(entry) != Some(ENTRY_ID));
    let was_applied = library.is_tcrs();
    if was_applied {
        library.applied = None;
    }
    // The index first, for the reason install writes it last.
    if was_applied || library.entries.len() != listed {
        library.write(&index)?;
    }
    match std::fs::remove_file(&path) {
        Ok(()) => Ok(FileChange {
            path,
            change: Change::Removed,
        }),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(FileChange {
            path,
            change: if was_applied {
                Change::Removed
            } else {
                Change::Unchanged
            },
        }),
        Err(source) => Err(SetupError::Io { path, source }),
    }
}

/// The Claude app's route as its files stand.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DesktopRouteStatus {
    /// tcr's entry is the applied one and names this proxy.
    pub installed: bool,
    pub path: PathBuf,
    /// The gateway tcr's entry names, when that entry is applied.
    pub base_url: Option<String>,
    /// Why the files could not be read, when they could not.
    pub problem: Option<String>,
}

pub fn status(homes: &Homes, port: u16) -> DesktopRouteStatus {
    let path = entry_path(homes, ENTRY_ID);
    let read = Library::read(&meta_path(homes)).and_then(|library| {
        if !library.is_tcrs() {
            return Ok(None);
        }
        Ok(read_object(&path)?
            .as_ref()
            .and_then(base_url_of)
            .map(str::to_string))
    });
    match read {
        Ok(base_url) => DesktopRouteStatus {
            installed: base_url
                .as_deref()
                .is_some_and(|url| routes_to_port(url, port)),
            path,
            base_url,
            problem: None,
        },
        Err(error) => DesktopRouteStatus {
            installed: false,
            path,
            base_url: None,
            problem: Some(error.to_string()),
        },
    }
}

#[cfg(test)]
mod tests;

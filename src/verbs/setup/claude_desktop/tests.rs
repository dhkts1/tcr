//! Against a scratch home and a scratch managed-preferences folder: nothing
//! here reads the real `~/Library` or `/Library`.

use super::*;

const PORT: u16 = 4567;
const KEY: &str = "0123456789abcdef";
const OTHER: &str = "11111111-1111-4111-8111-111111111111";

struct Scratch {
    _dir: tempfile::TempDir,
    homes: Homes,
    managed: PathBuf,
}

fn scratch() -> Scratch {
    let dir = tempfile::tempdir().expect("scratch home");
    let homes = Homes {
        home: dir.path().join("home"),
        zdotdir: None,
        xdg_config: None,
        macos: true,
    };
    let managed = dir.path().join("managed");
    Scratch {
        _dir: dir,
        homes,
        managed,
    }
}

impl Scratch {
    fn install(&self) -> Result<FileChange, SetupError> {
        install(&self.homes, PORT, KEY, &self.managed)
    }

    fn json(&self, path: &Path) -> Value {
        let text = std::fs::read_to_string(path)
            .unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
        serde_json::from_str(&text).expect("JSON")
    }

    fn put(&self, path: &Path, value: &Value) {
        write_file(path, &value.to_string()).expect("seed a file");
    }

    /// Seed a library whose applied configuration is `OTHER` with `entry`.
    fn seed_other(&self, entry: &Value) {
        self.put(
            &meta_path(&self.homes),
            &json!({ "appliedId": OTHER, "entries": [{ "id": OTHER, "name": "Work" }] }),
        );
        self.put(&entry_path(&self.homes, OTHER), entry);
    }

    fn preferences(&self) -> PathBuf {
        data_dir(&self.homes).join("claude_desktop_config.json")
    }
}

#[test]
fn install_names_this_proxy_as_the_applied_gateway() {
    let s = scratch();
    let change = s.install().expect("install");
    assert_eq!(change.change, Change::Added);
    assert_eq!(
        s.json(&change.path),
        json!({
            "inferenceProvider": "gateway",
            "inferenceGatewayBaseUrl": "http://127.0.0.1:4567",
            "inferenceGatewayApiKey": KEY,
            "inferenceGatewayAuthScheme": "x-api-key",
            "claudeAiImport": { "enabled": true },
        })
    );
    assert_eq!(
        s.json(&meta_path(&s.homes)),
        json!({ "appliedId": ENTRY_ID, "entries": [{ "id": ENTRY_ID, "name": "tcr" }] })
    );
    assert!(status(&s.homes, PORT).installed);
    assert!(
        !status(&s.homes, PORT + 1).installed,
        "another port is another proxy"
    );
}

/// The app reads an entry only when its id matches `[a-f0-9-]{36}`.
#[test]
fn the_entry_id_is_one_the_app_accepts() {
    assert_eq!(ENTRY_ID.len(), 36);
    assert!(
        ENTRY_ID
            .chars()
            .all(|c| matches!(c, 'a'..='f' | '0'..='9' | '-'))
    );
}

/// The entry holds tcr's request key.
#[test]
fn the_entry_is_readable_by_its_owner_only() {
    use std::os::unix::fs::PermissionsExt as _;
    let s = scratch();
    let path = s.install().expect("install").path;
    let mode = std::fs::metadata(path).expect("stat").permissions().mode();
    assert_eq!(mode & 0o777, 0o600);
}

#[test]
fn a_second_install_adds_no_second_entry_and_follows_the_port() {
    let s = scratch();
    s.install().expect("install");
    assert_eq!(s.install().expect("again").change, Change::Unchanged);
    let moved = install(&s.homes, PORT + 1, KEY, &s.managed).expect("new port");
    assert_eq!(moved.change, Change::Updated);
    assert!(status(&s.homes, PORT + 1).installed);
    let entries = s.json(&meta_path(&s.homes))["entries"].clone();
    assert_eq!(entries.as_array().map(Vec::len), Some(1));
}

#[test]
fn what_the_user_added_to_tcrs_entry_survives_a_second_install() {
    let s = scratch();
    let path = s.install().expect("install").path;
    let mut entry = s.json(&path);
    entry["inferenceModels"] = json!(["claude-opus-5-6"]);
    entry["claudeAiImport"] = json!({ "enabled": false });
    entry["inferenceGatewayApiKey"] = json!("sealed-by-the-app");
    s.put(&path, &entry);
    s.install().expect("again");
    let after = s.json(&path);
    assert_eq!(after["inferenceModels"], json!(["claude-opus-5-6"]));
    assert_eq!(after["claudeAiImport"], json!({ "enabled": false }));
    assert_eq!(after["inferenceGatewayApiKey"], json!(KEY));
}

#[test]
fn a_configuration_tcr_did_not_write_is_refused_and_left_alone() {
    let s = scratch();
    let theirs = json!({ "inferenceProvider": "bedrock", "inferenceBedrockRegion": "us-east-1" });
    s.seed_other(&theirs);
    let before = s.json(&meta_path(&s.homes));
    let error = s.install().expect_err("refused").to_string();
    assert!(error.contains("\"Work\""), "names it: {error}");
    assert_eq!(s.json(&meta_path(&s.homes)), before);
    assert_eq!(s.json(&entry_path(&s.homes, OTHER)), theirs);
    assert!(!entry_path(&s.homes, ENTRY_ID).exists());
}

#[test]
fn an_empty_configuration_is_nobodys_choice_and_stays_beside_tcrs() {
    let s = scratch();
    s.seed_other(&json!({}));
    s.install().expect("install");
    let meta = s.json(&meta_path(&s.homes));
    assert_eq!(meta["appliedId"], json!(ENTRY_ID));
    assert_eq!(meta["entries"].as_array().map(Vec::len), Some(2));
}

#[test]
fn an_administrators_configuration_is_refused() {
    for file in [MANAGED_PLIST.to_string(), format!("alice/{MANAGED_PLIST}")] {
        let s = scratch();
        write_file(&s.managed.join(&file), "").expect("seed the plist");
        assert!(
            matches!(s.install(), Err(SetupError::DesktopManaged { .. })),
            "{file}"
        );
        assert!(!data_dir(&s.homes).exists(), "nothing was written: {file}");
    }
}

/// Choosing the claude.ai sign-in once makes the app ignore a local
/// configuration, so installing has to take that choice back.
#[test]
fn an_earlier_claude_ai_choice_is_switched_and_the_rest_of_the_file_kept() {
    let s = scratch();
    s.put(
        &s.preferences(),
        &json!({ "deploymentMode": "1p", "mcpServers": { "x": {} } }),
    );
    s.install().expect("install");
    assert_eq!(
        s.json(&s.preferences()),
        json!({ "deploymentMode": "3p", "mcpServers": { "x": {} } })
    );
}

#[test]
fn remove_takes_out_only_tcrs_entry_and_keeps_the_chats() {
    let s = scratch();
    s.seed_other(&json!({}));
    s.install().expect("install");
    let chat = data_dir(&s.homes).join("local-agent-mode-sessions/chat.json");
    s.put(&chat, &json!({ "title": "kept" }));

    let removed = remove(&s.homes).expect("remove");
    assert_eq!(removed.change, Change::Removed);
    assert!(!entry_path(&s.homes, ENTRY_ID).exists());
    assert_eq!(
        s.json(&meta_path(&s.homes)),
        json!({ "appliedId": "", "entries": [{ "id": OTHER, "name": "Work" }] })
    );
    assert_eq!(s.json(&chat), json!({ "title": "kept" }));
    assert!(!status(&s.homes, PORT).installed);
    assert_eq!(remove(&s.homes).expect("again").change, Change::Unchanged);
}

/// After the user applied another configuration in the app, `--remove` must
/// not switch that one off.
#[test]
fn remove_leaves_another_applied_configuration_applied() {
    let s = scratch();
    s.install().expect("install");
    let mut meta = s.json(&meta_path(&s.homes));
    meta["appliedId"] = json!(OTHER);
    s.put(&meta_path(&s.homes), &meta);
    remove(&s.homes).expect("remove");
    assert_eq!(s.json(&meta_path(&s.homes))["appliedId"], json!(OTHER));
}

#[test]
fn remove_with_nothing_installed_creates_nothing() {
    let s = scratch();
    assert_eq!(remove(&s.homes).expect("remove").change, Change::Unchanged);
    assert!(!data_dir(&s.homes).exists());
}

#[test]
fn an_unreadable_index_is_an_error_and_is_not_replaced() {
    let s = scratch();
    let index = meta_path(&s.homes);
    write_file(&index, "{ not json").expect("seed");
    assert!(matches!(s.install(), Err(SetupError::Malformed { .. })));
    assert_eq!(std::fs::read_to_string(&index).expect("read"), "{ not json");
    assert!(status(&s.homes, PORT).problem.is_some());
}

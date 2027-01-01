//! The built `tcr cloud` reads the login Claude Code holds, from the file
//! `TCR_CLAUDE_CODE_CREDENTIALS` names. Every login here ends before a request: one is not there,
//! one lacks the scope and one has expired. What tcr does with a good one is tested against a fake
//! of Anthropic's API in `src/verbs/cloud/tests.rs`.

use crate::tcr_env;

const ACCESS: &str = "at-fake-mac-access";
const REFRESH: &str = "rt-fake-mac-refresh";

/// `tcr cloud accounts` with `login` as Claude Code's: its exit code and its stderr.
fn accounts(login: Option<&str>) -> (Option<i32>, String) {
    let home = tempfile::tempdir().expect("a scratch HOME");
    let credentials = home.path().join("claude.json");
    if let Some(login) = login {
        std::fs::write(&credentials, login).expect("writing the made-up login");
    }
    let config = home.path().join("tcr.json");
    let output = tcr_env::tcr(home.path())
        .env("TCR_CLAUDE_CODE_CREDENTIALS", &credentials)
        .args(["cloud", "accounts", "--config"])
        .arg(&config)
        .output()
        .expect("running tcr");
    assert!(!config.with_file_name("tcr-cloud.json").exists());
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    for secret in [ACCESS, REFRESH] {
        assert!(!stderr.contains(secret), "{stderr}");
    }
    (output.status.code(), stderr)
}

fn login(scopes: &str, expires_at: i64) -> String {
    format!(
        r#"{{"claudeAiOauth": {{"accessToken": "{ACCESS}", "refreshToken": "{REFRESH}",
            "expiresAt": {expires_at}, "scopes": [{scopes}]}}}}"#
    )
}

#[test]
fn with_no_login_at_all_both_ways_to_one_are_named() {
    let (code, stderr) = accounts(None);
    assert_eq!(code, Some(13), "{stderr}");
    assert!(stderr.contains("sign in to Claude Code"), "{stderr}");
    assert!(stderr.contains("tcr cloud login"), "{stderr}");
}

#[test]
fn a_login_of_the_mac_without_the_scope_says_so() {
    let (code, stderr) = accounts(Some(&login(r#""user:inference""#, 4_102_444_800_000)));
    assert_eq!(code, Some(13), "{stderr}");
    assert!(stderr.contains("lacks the scope"), "{stderr}");
}

#[test]
fn an_expired_login_of_the_mac_says_to_open_claude_code() {
    let (code, stderr) = accounts(Some(&login(r#""user:sessions:claude_code""#, 1)));
    assert_eq!(code, Some(13), "{stderr}");
    assert!(stderr.contains("open Claude Code once"), "{stderr}");
}

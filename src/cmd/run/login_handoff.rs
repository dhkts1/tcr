//! Hand a headless `claude` the login it already owns, so a slow Keychain read
//! cannot end the run with "Not logged in · Please run /login".
//!
//! `claude` reads its login from the macOS Keychain at startup and gives up on
//! that read after a few seconds. On a loaded Mac the read misses that limit
//! although the login is valid, and a `-p` run then exits before it has sent the
//! proxy a single request. tcr's own read waits longer
//! ([`tcr::clients::claude_code_login`]), so `tcr run` does the read and passes
//! the result on. Measured on Claude Code 2.1.355 with every Keychain read made
//! to fail: without this, "Not logged in"; with it, the run answers.
//!
//! The scopes travel with the token on purpose. A token alone is taken as
//! `user:inference` only, and `claude` then drops every claude.ai connector.
//!
//! Headless runs only. A handed-over token cannot be refreshed by the session
//! holding it, so an interactive session would lose its connectors when the
//! token expires, hours in. That session keeps reading the Keychain itself.
//!
//! `claude` removes both variables from the environment of the shells, hooks
//! and MCP servers it starts (same version, measured).

use std::process::Command;

use tcr::clients::claude_code_login::ClaudeCodeLogin;

const TOKEN_ENV: &str = "CLAUDE_CODE_OAUTH_TOKEN";
const SCOPES_ENV: &str = "CLAUDE_CODE_OAUTH_SCOPES";

/// A login closer to its expiry than this is left to `claude`, which can
/// refresh it; a handed-over one would expire during the run.
const MIN_LIFETIME_MS: i64 = 60 * 60 * 1000;

/// Any of these, set by the caller, already decides how `claude` signs in (or,
/// for `CLAUDE_CONFIG_DIR`, which Keychain item it reads), so tcr stays out.
const CALLER_DECIDES: [&str; 8] = [
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    TOKEN_ENV,
    "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR",
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
    "CLAUDE_CONFIG_DIR",
];

/// Whether this launch is one tcr should read the login for.
pub(super) fn wanted(args: &[String], env: &dyn Fn(&str) -> Option<String>) -> bool {
    let headless = args
        .iter()
        .take_while(|arg| *arg != "--")
        .any(|arg| arg == "-p" || arg == "--print");
    headless
        && !CALLER_DECIDES
            .iter()
            .any(|name| env(name).is_some_and(|value| !value.is_empty()))
}

/// Give `cmd` the login, when it is complete and lives long enough.
pub(super) fn apply(cmd: &mut Command, login: &ClaudeCodeLogin, now_ms: i64) {
    let outlives_the_run = login
        .expires_at
        .is_some_and(|expiry| expiry.saturating_sub(now_ms) >= MIN_LIFETIME_MS);
    if !outlives_the_run || login.scopes.is_empty() {
        return;
    }
    cmd.env(TOKEN_ENV, &login.access_token);
    cmd.env(SCOPES_ENV, login.scopes.join(" "));
}

//! Tests of which launches get Claude Code's own login handed over, and what they get.

use tcr::clients::claude_code_login::ClaudeCodeLogin;

use crate::cmd::run::login_handoff::{apply, wanted};
use crate::cmd::test_support::{env_changes, inherited};

const NOW: i64 = 1_789_000_000_000;
const HOUR: i64 = 60 * 60 * 1000;

fn args(list: &[&str]) -> Vec<String> {
    list.iter().map(ToString::to_string).collect()
}

fn login(expires_at: Option<i64>, scopes: &[&str]) -> ClaudeCodeLogin {
    ClaudeCodeLogin {
        access_token: "at-fake".to_string(),
        refresh_token: Some("rt-fake".to_string()),
        expires_at,
        subscription_type: None,
        scopes: args(scopes),
    }
}

#[test]
fn only_a_headless_launch_is_handed_the_login() {
    let nothing = inherited(&[]);
    assert!(wanted(&args(&["-p", "hi"]), &nothing));
    assert!(wanted(&args(&["--model", "haiku", "--print"]), &nothing));
    assert!(!wanted(&args(&[]), &nothing));
    assert!(!wanted(&args(&["--resume"]), &nothing));
    assert!(
        !wanted(&args(&["--", "-p"]), &nothing),
        "after `--` it is prompt text, not a flag"
    );
}

#[test]
fn a_caller_who_chose_the_sign_in_keeps_it() {
    let headless = args(&["-p", "hi"]);
    for name in [
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "CLAUDE_CODE_OAUTH_TOKEN",
        "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR",
        "CLAUDE_CODE_USE_BEDROCK",
        "CLAUDE_CODE_USE_VERTEX",
        "CLAUDE_CODE_USE_FOUNDRY",
        "CLAUDE_CONFIG_DIR",
    ] {
        assert!(!wanted(&headless, &inherited(&[(name, "set")])), "{name}");
        assert!(
            wanted(&headless, &inherited(&[(name, "")])),
            "an empty {name} counts as unset"
        );
    }
}

/// The token without its scopes signs in but silently drops every claude.ai connector.
#[test]
fn the_token_never_travels_without_its_scopes() {
    let mut cmd = std::process::Command::new("claude");
    apply(
        &mut cmd,
        &login(
            Some(NOW + 2 * HOUR),
            &["user:inference", "user:mcp_servers"],
        ),
        NOW,
    );
    let env = env_changes(&cmd);
    assert_eq!(
        env.get("CLAUDE_CODE_OAUTH_TOKEN"),
        Some(&Some("at-fake".to_string()))
    );
    assert_eq!(
        env.get("CLAUDE_CODE_OAUTH_SCOPES"),
        Some(&Some("user:inference user:mcp_servers".to_string()))
    );

    let mut cmd = std::process::Command::new("claude");
    apply(&mut cmd, &login(Some(NOW + 2 * HOUR), &[]), NOW);
    assert!(env_changes(&cmd).is_empty(), "no scopes, no handoff");
}

#[test]
fn a_login_near_or_past_its_expiry_is_left_for_claude_to_refresh() {
    for expires_at in [None, Some(NOW - 1), Some(NOW + HOUR - 1)] {
        let mut cmd = std::process::Command::new("claude");
        apply(&mut cmd, &login(expires_at, &["user:inference"]), NOW);
        assert!(env_changes(&cmd).is_empty(), "{expires_at:?}");
    }
}

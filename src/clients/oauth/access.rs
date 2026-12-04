//! What one account may use: its verification programs and selectable models.
//!
//! The same request Claude Code's `/access` command makes, read from Claude Code 2.1.336:
//! `GET /api/model_selector/cc?programs=1` with the account's OAuth bearer. The reply's
//! `member_programs` lists each program as a name and the lines shown under it, and
//! `model_selector_state[].thinking_by_model[].id` lists the models the account may pick.
//! Shapes and the measurements behind them: [`tcr_status_wire::AccountAccess`].

use serde::Deserialize;
use tcr_status_wire::{AccountAccess, MemberProgram};

use super::OAUTH_USAGE_BETA;

/// Model-selector endpoint, asked with `programs=1` so it lists the account's programs.
const ACCESS_URL: &str = "https://api.anthropic.com/api/model_selector/cc?programs=1";

/// The `anthropic-client-platform` Claude Code's CLI sends. Without it the endpoint
/// answers 200 and leaves `member_programs` out for every account (measured 2026-12-04).
const CLIENT_PLATFORM: &str = "claude_code_cli";

/// Fetch `access_token`'s programs and models from the model selector (`ACCESS_URL`).
///
/// `None` when the request did not complete, came back non-2xx or did not parse: the
/// caller learns nothing and may ask again. A 200 without `member_programs` is
/// `Some` with `programs: None`, the endpoint declining to say.
pub async fn fetch_access(access_token: &str) -> Option<AccountAccess> {
    fetch_access_at(ACCESS_URL, access_token).await
}

/// [`fetch_access`] against an explicit URL, so a test can point it at a local fake.
pub async fn fetch_access_at(url: &str, access_token: &str) -> Option<AccountAccess> {
    let client = crate::base::http_client::builder()
        .no_proxy()
        .build()
        .inspect_err(|e| tracing::warn!(error = %e, "access read: could not build the HTTP client"))
        .ok()?;
    let response = client
        .get(url)
        .header("Authorization", format!("Bearer {access_token}"))
        .header("anthropic-beta", OAUTH_USAGE_BETA)
        .header("anthropic-client-platform", CLIENT_PLATFORM)
        .header(
            reqwest::header::USER_AGENT,
            crate::records::probe::CLAUDE_CODE_USER_AGENT,
        )
        .send()
        .await
        .inspect_err(|e| tracing::debug!(error = %e, "access read: request failed"))
        .ok()?;
    let status = response.status();
    if !status.is_success() {
        tracing::debug!(status = status.as_u16(), "access read: non-2xx");
        return None;
    }
    let body: AccessResponse = response
        .json()
        .await
        .inspect_err(|e| tracing::debug!(error = %e, "access read: body did not parse"))
        .ok()?;
    Some(body.into_access())
}

#[derive(Debug, Deserialize)]
pub(crate) struct AccessResponse {
    #[serde(default)]
    model_selector_state: Vec<SelectorState>,
    #[serde(default)]
    member_programs: Option<Vec<ProgramWire>>,
}

#[derive(Debug, Deserialize)]
struct SelectorState {
    #[serde(default)]
    thinking_by_model: Vec<ModelEntry>,
}

#[derive(Debug, Deserialize)]
struct ModelEntry {
    id: String,
}

#[derive(Debug, Deserialize)]
struct ProgramWire {
    name: String,
    #[serde(default)]
    lines: Vec<LineWire>,
}

#[derive(Debug, Deserialize)]
struct LineWire {
    text: String,
}

impl AccessResponse {
    pub(crate) fn into_access(self) -> AccountAccess {
        let mut models: Vec<String> = Vec::new();
        for id in self
            .model_selector_state
            .into_iter()
            .flat_map(|s| s.thinking_by_model)
            .map(|m| m.id)
        {
            if !models.contains(&id) {
                models.push(id);
            }
        }
        AccountAccess {
            programs: self.member_programs.map(|programs| {
                programs
                    .into_iter()
                    .map(|p| MemberProgram {
                        name: p.name,
                        lines: p.lines.into_iter().map(|l| l.text).collect(),
                    })
                    .collect()
            }),
            models,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(body: &str) -> AccountAccess {
        serde_json::from_str::<AccessResponse>(body)
            .expect("fixture parses")
            .into_access()
    }

    #[test]
    fn a_member_reads_its_program_level_and_mythos_models() {
        let access = parse(
            r#"{"model_selector_state":[{"id":"cc","thinking_by_model":[
                {"id":"claude-opus-5-5"},{"id":"claude-mythos-5-2"},{"id":"claude-mythos-5-1"}]}],
               "resolution":"token_org",
               "member_programs":[{"name":"Cyber Verification Program","lines":[
                 {"text":"Defense Access. SOC and incident response.","variant":"neutral"},
                 {"text":"Doesn't apply to Fable 5.2.","variant":"muted"}]}]}"#,
        );
        let cvp = access.cyber_verification().expect("in the program");
        assert_eq!(cvp.level(), Some("Defense Access"));
        assert_eq!(
            access.mythos_models().collect::<Vec<_>>(),
            ["claude-mythos-5-2", "claude-mythos-5-1"]
        );
    }

    #[test]
    fn an_empty_list_is_none_and_a_missing_key_is_unknown() {
        let none = parse(r#"{"model_selector_state":[],"member_programs":[]}"#);
        assert_eq!(none.programs, Some(vec![]));
        assert!(none.cyber_verification().is_none());

        let unknown = parse(r#"{"model_selector_state":[]}"#);
        assert_eq!(unknown.programs, None);
    }
}

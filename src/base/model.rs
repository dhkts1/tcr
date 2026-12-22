//! Per-model request classification for routing (Fable-aware account selection).
//!
//! tcr tracks a single model-scoped quota bucket — the weekly `7d_oi` window,
//! which on current plans is the **Fable** weekly cap. To gate it we need two
//! dependency-free primitives:
//!   - [`is_fable_model`] — does a model id name a Fable model?
//!   - [`parse_request_model`] — what model (if any) does a request body ask for?
//!
//! Model routing (a `routes[]`/glob table, per-account `models`, a Sonnet
//! bucket) is deliberately out of scope: tcr has exactly one
//! model-scoped bucket, so a single Fable predicate is the whole surface.

use serde::Deserialize;

/// Case-insensitive substring test for "fable" — the Rust port of the JS
/// `/fable/i.test(model)`. Any model id containing "fable" (in any case) is a
/// Fable model, so `claude-fable-5` and `CLAUDE-FABLE` both match while
/// `claude-opus-4-6` and the empty string do not.
pub fn is_fable_model(model: &str) -> bool {
    model.to_ascii_lowercase().contains("fable")
}

/// The stable families a launcher names an Anthropic model by, in the order the routing
/// document lists them ([`crate::proxy::routing`]).
pub const FAMILIES: [&str; 4] = ["fable", "opus", "sonnet", "haiku"];

/// The family of `model`: the first of [`FAMILIES`] it names, matched as a case-insensitive
/// substring the way [`is_fable_model`] matches, so a dated or suffixed id still counts.
/// `None` for an id that names none of them: an unknown id invents no family.
pub fn family(model: &str) -> Option<&'static str> {
    let model = model.to_ascii_lowercase();
    FAMILIES.into_iter().find(|family| model.contains(family))
}

/// Whether the API keeps a `thinking` block of this model only inside the organization that
/// minted it: Claude Opus 5.6, Sonnet 5.6, Sonnet 5.5 and Haiku 5.5. Matched the way
/// [`is_fable_model`] matches, as a case-insensitive substring, so a dated or suffixed id
/// still counts.
///
/// Opus 5.6 and Sonnet 5.6 are here on Anthropic's word, not a measurement: the Claude
/// Opus 5.6 migration guide (read 2026-12-22) says their blocks work only in the account
/// that made them, or one linked to it, and that a mismatch is dropped with a 200. For
/// Sonnet 5.5, which the same guide gives the same rule, "account" measured as the
/// organization.
///
/// Measured 2026-10-10 by replaying a thinking block minted on one account, unchanged, on
/// another, with the `thinking-binding-controls-2026-08-01` beta and
/// `prefix_mismatch_behavior: "drop_block"`:
///
/// - Sonnet 5.5 (two runs) and Haiku 5.5 (one run): kept on another seat in the minting
///   account's organization, DROPPED on an account in another organization, reason
///   `end_user_binding_mismatch`.
/// - Opus 5.5 (two runs): kept on both. So it is `false` here.
///
/// Without the beta, which is what Claude Code sends, every one of those requests is a plain 200,
/// so a drop is silent: no 400, nothing for the client to recover from. Every other model is
/// unmeasured and answers `false`; Anthropic's docs say earlier models' blocks are unaffected.
pub fn thinking_is_org_bound(model: &str) -> bool {
    let model = model.to_ascii_lowercase();
    [
        "claude-opus-5-6",
        "claude-sonnet-5-6",
        "claude-sonnet-5-5",
        "claude-haiku-5-5",
    ]
    .iter()
    .any(|bound| model.contains(bound))
}

/// The top-level `model` key of a request body, if present. Only the ROOT `model`
/// is read — a `model` nested inside message content is never the request's target
/// model. Mirrors the `parse_non_streamed_response` parse pattern in `proxy.rs`: a lenient
/// `serde_json` peek that yields `None` on non-JSON or a missing/absent key.
/// The request path reads this answer through [`crate::records::request_body::RequestBody`], which
/// finds it in its one walk; this is the definition that walk is tested against.
pub fn parse_request_model(body: &[u8]) -> Option<String> {
    serde_json::from_slice::<ModelPeek>(body)
        .ok()
        .and_then(|p| p.model)
}

/// Minimal shape that reads only the top-level `model` field, ignoring everything
/// else in the body.
#[derive(Deserialize)]
struct ModelPeek {
    #[serde(default)]
    model: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn is_fable_model_is_case_insensitive() {
        assert!(is_fable_model("claude-fable-5"));
        assert!(is_fable_model("CLAUDE-FABLE"));
        assert!(!is_fable_model("claude-opus-4-6"));
        assert!(!is_fable_model(""));
    }

    #[test]
    fn thinking_is_org_bound_names_the_account_bound_models_only() {
        assert!(thinking_is_org_bound("claude-opus-5-6"));
        assert!(thinking_is_org_bound("claude-sonnet-5-6"));
        assert!(thinking_is_org_bound("CLAUDE-OPUS-5-6[1m]"));
        assert!(thinking_is_org_bound("claude-sonnet-5-5"));
        assert!(thinking_is_org_bound("claude-haiku-5-5"));
        assert!(thinking_is_org_bound("CLAUDE-SONNET-5-5"));
        assert!(!thinking_is_org_bound("claude-opus-5-5"));
        assert!(!thinking_is_org_bound("claude-fable-5-1"));
        assert!(!thinking_is_org_bound("claude-sonnet-5"));
        assert!(!thinking_is_org_bound(""));
    }

    #[test]
    fn parse_request_model_reads_top_level_model() {
        let body = br#"{"model":"claude-fable-5","messages":[]}"#;
        assert_eq!(
            parse_request_model(body),
            Some("claude-fable-5".to_string())
        );
    }

    #[test]
    fn parse_request_model_ignores_nested_model() {
        // A `model` buried inside message content is NOT the request's target.
        let body = br#"{"messages":[{"role":"user","content":{"model":"claude-fable-5"}}]}"#;
        assert_eq!(parse_request_model(body), None);
    }

    #[test]
    fn parse_request_model_none_when_absent() {
        let body = br#"{"messages":[]}"#;
        assert_eq!(parse_request_model(body), None);
    }

    #[test]
    fn parse_request_model_none_on_non_json() {
        assert_eq!(parse_request_model(b"not json at all"), None);
    }

    /// The family a launcher reads in the routing document: one of four, matched the way
    /// `is_fable_model` matches, and none invented for an id that names none of them.
    #[test]
    fn family_names_the_four_families_and_invents_none() {
        assert_eq!(FAMILIES, ["fable", "opus", "sonnet", "haiku"]);
        assert_eq!(family("claude-fable-5-1"), Some("fable"));
        assert_eq!(family("CLAUDE-OPUS-5-5"), Some("opus"));
        assert_eq!(family("claude-sonnet-5-5"), Some("sonnet"));
        assert_eq!(family("claude-haiku-5-5"), Some("haiku"));
        assert_eq!(family("gpt-5.1-codex"), None);
        assert_eq!(family(""), None);
        for id in ["claude-fable-5-1", "CLAUDE-FABLE", "claude-opus-4-6", ""] {
            assert_eq!(family(id) == Some("fable"), is_fable_model(id), "{id}");
        }
    }
}

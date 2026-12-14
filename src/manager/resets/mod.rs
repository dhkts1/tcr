//! Banked-reset spends: the operator's Codex and Claude claims, and the tick that spends an
//! expiring one by itself. `auto` is the only part other modules run; the claims are reached
//! through the `Manager` methods and the response types `crate::manager` re-exports.

pub mod auto;
pub(in crate::manager) mod claude;
pub(in crate::manager) mod codex;

/// The client both claims send on, held by the manager for its life
/// ([`crate::manager::Manager`]'s `reset_client`) and rebuilt after a Mac sleep, so a claim
/// reuses a pooled connection rather than opening its own. `None`, logged, when it cannot be
/// built.
///
/// `no_proxy`, because tcr is the proxy an ambient `HTTPS_PROXY` points at, and no redirects,
/// because a claim spends a grant and must reach the origin it was addressed to or nothing.
/// Each claim sets its own 10 s deadline on the request ([`CLAIM_TIMEOUT`]).
pub(in crate::manager) fn reset_client() -> Option<reqwest::Client> {
    crate::base::http_client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .inspect_err(|e| tracing::warn!(error = %e, "could not build the reset-claim HTTP client"))
        .ok()
}

/// How long one claim request may take, set per request on [`reset_client`]'s client.
pub(in crate::manager) const CLAIM_TIMEOUT: std::time::Duration =
    std::time::Duration::from_secs(10);

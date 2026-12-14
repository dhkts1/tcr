//! Each account's upstream HTTP client: when it is retired and rebuilt. How one is built,
//! [`build_serving_client`], is in `manager::upstream_client`.

use crate::manager::*;

/// Upstream sends after which an account's HTTP client is retired and rebuilt,
/// dropping its pooled h2 connection so the next send opens a fresh one.
///
/// Anthropic's edge eventually drains a long-lived h2 connection, and the
/// settings in [`build_serving_client`] — `http2_keep_alive_while_idle` plus a
/// 300s pool idle timeout — are deliberately chosen to keep ONE connection warm
/// forever, so nothing retired it. Measured over one day's live log (2026-08-27,
/// n=2136 `Reset(_, PROTOCOL_ERROR, Remote)` transport failures), the resets are
/// concentrated by connection age, not by concurrency:
///
/// | stream id at reset | share |
/// |---|---|
/// | 1-99 (fresh connection) | 6.8% |
/// | 100-999 | 21.5% |
/// | 1000-4999 | 5.9% |
/// | 5000-9999 | 21.9% |
/// | 10000+ | 43.9% |
///
/// Median 9699, max 17449 — roughly 8700 requests multiplexed onto one socket.
/// h2 client-initiated stream ids advance by 2, so N serves reaches stream id
/// ~2N: 500 keeps a connection under ~1000, below the p25 of the observed reset
/// distribution, while still amortising the handshake over 500 requests.
///
/// Retiring a connection is CHEAP and must not be confused with rotating an
/// account. It costs one TCP+TLS handshake (~100-300ms, the cost
/// [`build_serving_client`]'s keep-alive settings exist to avoid); it does NOT
/// cost a prompt-cache miss, because Anthropic's prompt cache is keyed on the
/// account and prefix server-side and has nothing to do with which socket the
/// bytes arrived on. Account rotation is the expensive one (measured 5-10x the
/// quota of a warm serve), and it is exactly what this constant exists to make
/// rarer.
pub(in crate::manager) const MAX_SERVES_PER_CONNECTION: u32 = 500;

/// The one upstream client every account sends through when
/// [`crate::base::config::Config::shared_upstream_pool`] is on, and its age.
///
/// The serve budget is counted HERE, fleet-wide, not per account: the
/// [`MAX_SERVES_PER_CONNECTION`] ceiling is about how many streams one h2
/// connection has carried, and with one pool every account's sends land on the
/// same connection. A per-account counter would retire the shared connection
/// every time ANY account reached 500, after a few dozen serves on average.
pub(in crate::manager) struct SharedUpstream {
    http: Arc<reqwest::Client>,
    serves_since_build: u32,
}

impl SharedUpstream {
    pub(in crate::manager) fn new(http1_only: bool) -> Self {
        Self {
            http: build_serving_client(http1_only),
            serves_since_build: 0,
        }
    }

    pub(in crate::manager) fn client(&self) -> Arc<reqwest::Client> {
        Arc::clone(&self.http)
    }

    /// Count one send on the shared client and claim its recycle when the budget
    /// is spent. Resetting the counter IS the claim, the same exclusivity rule as
    /// the per-account counter in [`Manager::enter_in_flight_at`].
    pub(in crate::manager) const fn count_serve(&mut self) -> bool {
        self.serves_since_build = self.serves_since_build.saturating_add(1);
        if self.serves_since_build >= MAX_SERVES_PER_CONNECTION {
            self.serves_since_build = 0;
            true
        } else {
            false
        }
    }

    fn replace(&mut self, fresh: Arc<reqwest::Client>) {
        self.http = fresh;
        self.serves_since_build = 0;
    }
}

/// Why [`Manager::recycle_client`] is retiring one account's client, so its
/// log line names the cause instead of always claiming a spent serve budget.
/// A sleep retires every account at once and logs its own line
/// (`Manager::retire_every_client_after_sleep`), so it is not a variant here.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::manager) enum RecycleReason {
    /// The client carried [`MAX_SERVES_PER_CONNECTION`] sends.
    ServeBudget,
    /// An HTTP/2 stream reset left the pooled connection open and broken.
    StreamReset,
}

impl Manager {
    /// Give EVERY account a fresh HTTP client after the machine slept for
    /// `slept`, not just the one about to send: the sleep outlasted every
    /// pooled connection's idle life on the server side, and none of the pools
    /// can tell (see [`crate::clients::wake`]). Each account's next send then opens a
    /// new connection instead of failing once on a dead one and retrying.
    ///
    /// Same rules as [`Self::recycle_client`]: in-flight requests keep their
    /// own `Arc` of the old client, and the replacements are built with no lock
    /// held. An account appended between the count and the swap already came
    /// with a fresh client of its own, so it is left alone. Each swapped
    /// account's serve-budget counter restarts, since it counts serves on the
    /// CURRENT client.
    ///
    /// The one INFO line per wake is here; nothing logs per request.
    ///
    /// With the shared pool on, the one shared client is all there is to
    /// retire: the per-account clients are never sent through, so rebuilding
    /// them would cost TLS setup for nothing.
    pub(in crate::manager) fn retire_every_client_after_sleep(&self, slept: std::time::Duration) {
        if let Some(shared) = &self.shared_upstream {
            let fresh = build_serving_client(self.http1_only());
            shared
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .replace(fresh);
            tracing::info!(
                slept_secs = slept.as_secs(),
                clients_retired = 1,
                shared_upstream_pool = true,
                "the machine slept; retiring the shared pooled upstream connection, \
                 which the sleep most likely closed while the pool's idle timers stood still"
            );
            return;
        }
        let count = self
            .accounts
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .len();
        let http1_only = self.http1_only();
        let fresh: Vec<_> = (0..count)
            .map(|_| build_serving_client(http1_only))
            .collect();
        let retired = {
            let mut accounts = self
                .accounts
                .write()
                .unwrap_or_else(PoisonError::into_inner);
            let mut retired = 0usize;
            for (account, http) in accounts.iter_mut().zip(fresh) {
                account.http = http;
                account.serves_since_client_build = 0;
                retired += 1;
            }
            retired
        };
        tracing::info!(
            slept_secs = slept.as_secs(),
            clients_retired = retired,
            "the machine slept; retiring every account's pooled upstream connection, \
             which the sleep most likely closed while the pool's idle timers stood still"
        );
    }

    /// Recycle account `idx`'s client after an HTTP/2 stream reset, before the
    /// proxy's same-account retry sends on it again.
    ///
    /// An h2 stream reset (`RST_STREAM`) fails one stream; the connection
    /// itself stays open and pooled, unlike a connection-level death, which
    /// reqwest evicts from the pool as part of raising the error. Left alone,
    /// every retry and every rotation would keep checking out that same
    /// broken connection, the live incident this exists to fix: 477
    /// stream-reset failures across every account over 11 minutes, cured only
    /// by a full process restart, because nothing in the ladder ever swapped
    /// the connection out. This is [`Self::recycle_client`] with
    /// [`RecycleReason::StreamReset`], so its one log line names the reset
    /// rather than a serve budget that was never spent.
    ///
    /// `failed` is the client the reset stream was sent on. The per-account
    /// path does not read it and recycles exactly as it always has. The shared
    /// path does: there, one network fault resets streams from many accounts at
    /// once, and each of their requests reports it here. Only a report against
    /// the CURRENT shared client swaps it; a report against a client someone
    /// already retired is a no-op, because its retry will check out the fresh
    /// one anyway. So a storm of N resets costs one new connection, not N
    /// handshakes that each throw away the connection the last one just opened.
    pub fn recycle_client_after_reset(&self, idx: usize, failed: &Arc<reqwest::Client>) {
        if self.shared_upstream.is_some() {
            self.recycle_shared_client(idx, RecycleReason::StreamReset, Some(failed));
            return;
        }
        self.recycle_client(idx, RecycleReason::StreamReset);
    }

    /// Whether every account sends through one shared client
    /// ([`crate::base::config::Config::shared_upstream_pool`]), as the RUNNING
    /// process read it at boot.
    ///
    /// What changes when it is on: every account's sends share one hyper pool,
    /// so to one origin they ride ONE h2 connection (hyper keys a pooled
    /// connection on scheme and authority only), with one keep-alive ping
    /// stream, one TLS handshake per retirement and one serve budget. What does
    /// not change: retiring that client never tears down a stream already in
    /// flight on it. Each send holds its own `Arc` of the client it checked
    /// out, and hyper's h2 connection task keeps the connection running while
    /// any stream on it is open (`hyper` `proto/h2/client.rs`, `ConnTask`: the
    /// pool handle dropping starts a graceful close, not a reset). That is the
    /// same property the per-account recycle relies on today; the difference
    /// is only that the streams riding the retired connection belong to many
    /// accounts instead of one. A connection-LEVEL death (GOAWAY with an error,
    /// a TCP reset, a keep-alive timeout) still fails every stream on it, which
    /// with this on means every account's, the trade a trial of this measures.
    pub const fn shared_upstream_pool(&self) -> bool {
        self.shared_upstream.is_some()
    }

    /// Swap the shared client for a fresh one, logged against the account
    /// whose send asked for it. `only_if_current`, when given, makes the swap
    /// conditional on the shared client still being that one (see
    /// [`Self::recycle_client_after_reset`]). Built with no lock held, the
    /// same rule as [`Self::recycle_client`]; the accounts lock is read for
    /// the name BEFORE the shared lock is taken, so the two are never nested.
    pub(in crate::manager) fn recycle_shared_client(
        &self,
        idx: usize,
        reason: RecycleReason,
        only_if_current: Option<&Arc<reqwest::Client>>,
    ) {
        let Some(shared) = &self.shared_upstream else {
            return;
        };
        let account = self.account_name(idx);
        let fresh = build_serving_client(self.http1_only());
        {
            let mut shared = shared.lock().unwrap_or_else(PoisonError::into_inner);
            if only_if_current.is_some_and(|failed| !Arc::ptr_eq(failed, &shared.http)) {
                return;
            }
            shared.replace(fresh);
        }
        let account = account.as_deref().unwrap_or("?");
        match reason {
            RecycleReason::ServeBudget => tracing::info!(
                account_index = idx,
                account,
                serves = MAX_SERVES_PER_CONNECTION,
                shared_upstream_pool = true,
                "retiring the upstream connection after its serve budget — \
                 a fresh h2 connection costs a handshake, not a prompt-cache miss"
            ),
            RecycleReason::StreamReset => tracing::info!(
                account_index = idx,
                account,
                shared_upstream_pool = true,
                "retiring the upstream connection after an HTTP/2 stream reset, \
                 the connection survives the reset, so the retry needs a fresh one"
            ),
        }
    }

    /// Retire account `idx`'s HTTP client and give it a fresh one, dropping the
    /// pooled h2 connection that has now carried [`MAX_SERVES_PER_CONNECTION`]
    /// sends before Anthropic's edge drains it out from under us.
    ///
    /// Requests already in flight are untouched. Each holds its own
    /// `Arc<reqwest::Client>` clone, taken by [`Self::http_client`] before the
    /// send, so the OLD client — and the connection carrying their streams —
    /// stays alive until the last of them finishes and drops the final `Arc`.
    /// Only sends selected after this point get the new pool. That is the whole
    /// reason this swaps an `Arc` instead of reaching into the existing client.
    ///
    /// The replacement is built with NEITHER lock held, matching
    /// [`Self::add_or_update_account`]'s Added path and for the same reason: a
    /// panic in [`build_serving_client`] (which tests inject) must not poison
    /// `self.accounts`.
    ///
    /// `reason` is the caller's, and picks the one log line this writes: the
    /// line used to claim a spent serve budget for every recycle, including
    /// the stream-reset one.
    pub(in crate::manager) fn recycle_client(&self, idx: usize, reason: RecycleReason) {
        let fresh = build_serving_client(self.http1_only());
        let mut accounts = self
            .accounts
            .write()
            .unwrap_or_else(PoisonError::into_inner);
        let Some(account) = accounts.get_mut(idx) else {
            // Stale index: accounts are appended, never removed, so this is not
            // reachable on the live path — same rationale as `http_client`.
            return;
        };
        account.http = fresh;
        match reason {
            RecycleReason::ServeBudget => tracing::info!(
                account_index = idx,
                account = %account.name,
                serves = MAX_SERVES_PER_CONNECTION,
                "retiring the upstream connection after its serve budget — \
                 a fresh h2 connection costs a handshake, not a prompt-cache miss"
            ),
            RecycleReason::StreamReset => tracing::info!(
                account_index = idx,
                account = %account.name,
                "retiring the upstream connection after an HTTP/2 stream reset, \
                 the connection survives the reset, so the retry needs a fresh one"
            ),
        }
    }
}

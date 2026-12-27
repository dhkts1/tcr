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
///
/// Cheap only while new connections open. The connection being retired is OLD, not
/// broken, so it stays in use until its replacement has answered once
/// ([`Manager::replace_client_when_open`]). It used to be dropped first: on
/// 2026-12-27, with the host's new connections timing out, that took one account
/// from serving normally to 723 connect failures in nine minutes, three times
/// right after a retirement, while accounts still holding their old connection
/// had none.
pub(in crate::manager) const MAX_SERVES_PER_CONNECTION: u32 = 500;

/// Upstream sends to wait before trying again when a retired connection's
/// replacement could not be opened. A tenth of the budget: soon enough that the
/// connection stays far below the ages where resets concentrate, and rare enough
/// that an unreachable upstream is not probed on every send.
pub(in crate::manager) const SERVES_BETWEEN_OPENING_ATTEMPTS: u32 = 50;

/// How long a replacement connection may take to open and answer its first
/// request. Nobody waits on it, so it is the connect timeout plus room to answer.
const OPENING_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(15);

/// Prove `client` holds an open connection to `origin`, leaving it in the pool.
///
/// The request carries no credential and names no account. Any HTTP answer will do,
/// and both origins answer this one with a 404.
async fn open_connection(client: &reqwest::Client, origin: &str) -> reqwest::Result<()> {
    client
        .head(format!("{}/", origin.trim_end_matches('/')))
        .timeout(OPENING_TIMEOUT)
        .send()
        .await
        .map(drop)
}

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
            http: build_shared_serving_client(http1_only),
            serves_since_build: 0,
        }
    }

    pub(in crate::manager) fn client(&self) -> Arc<reqwest::Client> {
        Arc::clone(&self.http)
    }

    /// Count one send on the shared client and claim its recycle when the budget
    /// is spent. Resetting the counter IS the claim, the same exclusivity rule as
    /// the per-account counter in [`Manager::claim_send`].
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

/// Why [`Manager::install_client`] is replacing one account's client, so its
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
    /// At once, unlike [`Self::replace_client_when_open`]: these connections are
    /// most likely dead, so there is nothing worth keeping until the new ones open.
    ///
    /// Same rules as [`Self::install_client`]: in-flight requests keep their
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
            let fresh = build_shared_serving_client(self.http1_only());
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
    /// the connection out. The swap happens at once, because the connection it
    /// replaces is broken: the retry needs a fresh one, not the old one kept
    /// alive until a fresh one answers.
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
        let only_if_current = self.shared_upstream_pool().then_some(failed);
        let fresh = self.fresh_client();
        self.install_client(idx, fresh, RecycleReason::StreamReset, only_if_current);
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

    /// An unopened client of the kind this process sends through.
    fn fresh_client(&self) -> Arc<reqwest::Client> {
        if self.shared_upstream_pool() {
            build_shared_serving_client(self.http1_only())
        } else {
            build_serving_client(self.http1_only())
        }
    }

    /// Every origin account `idx`'s client sends to: its own provider's, or, for the
    /// shared client, each provider that has an account.
    fn origins_behind_client(&self, idx: usize) -> Vec<String> {
        let accounts = self.accounts.read().unwrap_or_else(PoisonError::into_inner);
        let mut origins: Vec<String> = Vec::new();
        for (i, account) in accounts.iter().enumerate() {
            if i != idx && (account.removed || !self.shared_upstream_pool()) {
                continue;
            }
            let origin = self.upstream_for(account.provider);
            if !origins.iter().any(|seen| seen == origin) {
                origins.push(origin.to_string());
            }
        }
        origins
    }

    /// Replace the client behind account `idx`, whose connection has carried
    /// [`MAX_SERVES_PER_CONNECTION`] sends, before Anthropic's edge drains it out
    /// from under us. The replacement opens in the background and takes over only
    /// once it has answered; until then every send stays on the current client.
    ///
    /// Requests already in flight are untouched. Each holds its own
    /// `Arc<reqwest::Client>` clone, taken by [`Self::http_client`] before the
    /// send, so the OLD client, and the connection carrying their streams, stays
    /// alive until the last of them finishes and drops the final `Arc`.
    ///
    /// Called at most once per spent budget: claiming the budget resets its counter.
    pub(in crate::manager) fn replace_client_when_open(self: &Arc<Self>, idx: usize) {
        let Some(current) = self.http_client(idx) else {
            // Stale index: accounts are appended, never removed, so this is not
            // reachable on the live path, same rationale as `http_client`.
            return;
        };
        let runtime = match tokio::runtime::Handle::try_current() {
            Ok(runtime) => runtime,
            Err(err) => {
                // Every production send runs on the runtime; a test driving this
                // from a plain thread keeps its client.
                tracing::debug!(error = %err, "no runtime to open a replacement upstream connection on");
                self.postpone_replacement(idx, &current);
                return;
            }
        };
        let manager = Arc::clone(self);
        runtime.spawn(async move {
            let fresh = manager.fresh_client();
            for origin in manager.origins_behind_client(idx) {
                if let Err(err) = open_connection(&fresh, &origin).await {
                    let account = manager.account_name(idx);
                    tracing::warn!(
                        account_index = idx,
                        account = account.as_deref().unwrap_or("?"),
                        retry_after_serves = SERVES_BETWEEN_OPENING_ATTEMPTS,
                        error = ?err,
                        "could not open a replacement upstream connection; \
                         keeping the one in use"
                    );
                    manager.postpone_replacement(idx, &current);
                    return;
                }
            }
            manager.install_client(idx, fresh, RecycleReason::ServeBudget, Some(&current));
        });
    }

    /// Make the client behind account `idx` due for replacement again after
    /// [`SERVES_BETWEEN_OPENING_ATTEMPTS`] more sends, unless something else has
    /// already replaced `current`, whose successor has a budget of its own.
    fn postpone_replacement(&self, idx: usize, current: &Arc<reqwest::Client>) {
        let serves = MAX_SERVES_PER_CONNECTION - SERVES_BETWEEN_OPENING_ATTEMPTS;
        if let Some(shared) = &self.shared_upstream {
            let mut shared = shared.lock().unwrap_or_else(PoisonError::into_inner);
            if Arc::ptr_eq(current, &shared.http) {
                shared.serves_since_build = serves;
            }
            return;
        }
        let mut accounts = self
            .accounts
            .write()
            .unwrap_or_else(PoisonError::into_inner);
        if let Some(account) = accounts.get_mut(idx)
            && Arc::ptr_eq(current, &account.http)
        {
            account.serves_since_client_build = serves;
        }
    }

    /// Put `fresh` behind account `idx` (behind every account, with the shared pool
    /// on) and start its serve budget at zero. With `only_if_current`, do nothing
    /// when that client has already been replaced: a stream reset can retire the
    /// connection while its replacement is still opening, and several requests can
    /// report one fault on the shared client.
    ///
    /// Takes a BUILT client because [`build_serving_client`] can panic (which tests
    /// inject), and a panic with either lock held would poison it. The accounts lock
    /// is read for the name before the shared lock is taken, so the two never nest.
    ///
    /// `reason` picks the one log line this writes.
    fn install_client(
        &self,
        idx: usize,
        fresh: Arc<reqwest::Client>,
        reason: RecycleReason,
        only_if_current: Option<&Arc<reqwest::Client>>,
    ) {
        let account = self.account_name(idx);
        let replaced = |now: &Arc<reqwest::Client>| {
            only_if_current.is_some_and(|expected| !Arc::ptr_eq(expected, now))
        };
        if let Some(shared) = &self.shared_upstream {
            let mut shared = shared.lock().unwrap_or_else(PoisonError::into_inner);
            if replaced(&shared.http) {
                return;
            }
            shared.replace(fresh);
        } else {
            let mut accounts = self
                .accounts
                .write()
                .unwrap_or_else(PoisonError::into_inner);
            let Some(row) = accounts.get_mut(idx) else {
                // Stale index, same rationale as `replace_client_when_open`.
                return;
            };
            if replaced(&row.http) {
                return;
            }
            row.http = fresh;
            row.serves_since_client_build = 0;
        }
        let account = account.as_deref().unwrap_or("?");
        let shared_upstream_pool = self.shared_upstream_pool();
        match reason {
            RecycleReason::ServeBudget => tracing::info!(
                account_index = idx,
                account,
                serves = MAX_SERVES_PER_CONNECTION,
                shared_upstream_pool,
                "retiring the upstream connection after its serve budget — \
                 its replacement is already open"
            ),
            RecycleReason::StreamReset => tracing::info!(
                account_index = idx,
                account,
                shared_upstream_pool,
                "retiring the upstream connection after an HTTP/2 stream reset, \
                 the connection survives the reset, so the retry needs a fresh one"
            ),
        }
    }
}

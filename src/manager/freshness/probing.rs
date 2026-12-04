//! `Manager` probing methods, split verbatim from `mod.rs`.

use crate::manager::*;

const PROBE_MAX_RETRY_AFTER_SECS: u64 = 7 * 24 * 60 * 60;

/// Consecutive 5xx probe reads, counted separately from every other failure
/// kind, that escalate an account's probe health from the benign `RateLimited`
/// to the visible `ProbeStatus::UpstreamDown`. Mirrors
/// `PROBE_FAILURES_BEFORE_WARMING_UNPROBED` in shape (three is a hiccup, not a
/// verdict) but must stay its own counter: a 429 self-clears and must never
/// feed this, or a benign self-throttle would get painted with the same
/// "endpoint is down" signal a sustained 5xx run is.
pub(crate) const SUSTAINED_5XX_THRESHOLD: u32 = 3;

/// A snapshot for rechecking identity after awaits; never formatted or logged.
#[derive(Clone, PartialEq, Eq)]
pub(in crate::manager) struct BoundAccount {
    name: String,
    provider: crate::base::provider::Provider,
    account: Option<String>,
    org: Option<String>,
    org_name: Option<String>,
}

impl BoundAccount {
    pub(in crate::manager) fn of(row: &AccountRuntime) -> Self {
        Self {
            name: row.name.clone(),
            provider: row.provider,
            account: row.account_uuid.clone(),
            org: row.org_uuid.clone(),
            org_name: row.org_name.clone(),
        }
    }
}

impl Manager {
    /// The identity row `idx` holds now, or `None` once it is removed.
    pub(in crate::manager) fn bound_account(&self, idx: usize) -> Option<BoundAccount> {
        self.accounts
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .get(idx)
            .filter(|row| !row.removed)
            .map(BoundAccount::of)
    }

    /// Whether row `idx` still holds the identity `identity` was taken from.
    pub(in crate::manager) fn is_still_bound(&self, idx: usize, identity: &BoundAccount) -> bool {
        self.bound_account(idx).as_ref() == Some(identity)
    }

    pub(in crate::manager) fn usage_gate(&self, idx: usize) -> Option<Arc<AsyncMutex<()>>> {
        self.bound_account(idx)?;
        let mut gates = self
            .usage_gates
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        Some(Arc::clone(
            gates
                .entry(idx)
                .or_insert_with(|| Arc::new(AsyncMutex::new(()))),
        ))
    }
}

impl Manager {
    /// Record the health of account `idx`'s most recent probe. A failing probe
    /// stamps a visible status + message (never a silently-frozen bar), while an
    /// `Ok` probe clears any prior error.
    ///
    /// Also keeps the run of consecutive failures that bounds keep-warm's wait for
    /// quota evidence, and — on the sweep that crosses
    /// [`PROBE_FAILURES_BEFORE_WARMING_UNPROBED`] — says once, greppably, that
    /// keep-warm is giving up on waiting for this account.
    pub fn record_probe(
        &self,
        idx: usize,
        status: ProbeStatus,
        error: Option<String>,
        retry_after_secs: Option<u64>,
    ) {
        let gave_up_waiting = {
            let mut accounts = self
                .accounts
                .write()
                .unwrap_or_else(PoisonError::into_inner);
            let Some(account) = accounts.get_mut(idx) else {
                return;
            };
            account.probe_status = status;
            account.probe_error = error;
            // "Running" is a transient in-flight marker; only a terminal outcome
            // updates the last-probe timestamp the TUI ages against.
            if status != ProbeStatus::Never {
                account.last_probe_ms = Some(crate::now_ms());
            }
            match status {
                // A read succeeded — `apply_usage` has already latched
                // `quota_known` on this path, and the run of failures is over.
                ProbeStatus::Ok => {
                    account.consecutive_probe_failures = 0;
                    account.probe_retry_after_ms = None;
                    false
                }
                // Not a terminal outcome; it says nothing either way.
                ProbeStatus::Never => false,
                ProbeStatus::Error
                | ProbeStatus::Timeout
                | ProbeStatus::RateLimited
                | ProbeStatus::UpstreamDown => {
                    account.consecutive_probe_failures =
                        account.consecutive_probe_failures.saturating_add(1);
                    if status == ProbeStatus::RateLimited
                        && let Some(seconds) = retry_after_secs
                    {
                        let delay = seconds.min(PROBE_MAX_RETRY_AFTER_SECS) as i64 * 1000;
                        account.probe_retry_after_ms = Some(crate::now_ms().saturating_add(delay));
                    }
                    // The CROSSING probe only, so a probe that stays broken logs
                    // once rather than every cadence. An account whose quota we did
                    // read has nothing to give up on.
                    !account.quota_known
                        && account.consecutive_probe_failures
                            == PROBE_FAILURES_BEFORE_WARMING_UNPROBED
                }
            }
        };
        if gave_up_waiting {
            let name = self.account_name(idx).unwrap_or_default();
            tracing::warn!(
                account = %name,
                index = idx,
                failed_probes = PROBE_FAILURES_BEFORE_WARMING_UNPROBED,
                "keep-warm: proceeding without quota evidence — this account's probe has failed every time and absence of evidence is not evidence of a live 5h window"
            );
            // Same edge-triggered wake `apply_usage` fires when the gate opens the
            // other way: without it the account waits out a whole `warmupSeconds`
            // after becoming eligible.
            self.warm_wake.notify_one();
        }
    }

    /// Track SUSTAINED (not merely occasional) 5xx reads from the usage
    /// endpoint, kept separately from `consecutive_probe_failures`: that counter
    /// is bumped by every failure kind alike, so folding 5xx into it would let a
    /// 429 and a real outage contribute to the same signal. A 429 self-clears
    /// and must reset this counter to `0`, same as a success does. Returns the
    /// count AFTER this update, so the caller compares it to
    /// [`SUSTAINED_5XX_THRESHOLD`] in the same breath.
    fn note_5xx_probe(&self, idx: usize, is_5xx: bool) -> u32 {
        let mut accounts = self
            .accounts
            .write()
            .unwrap_or_else(PoisonError::into_inner);
        let Some(account) = accounts.get_mut(idx) else {
            return 0;
        };
        account.consecutive_5xx_probes = if is_5xx {
            account.consecutive_5xx_probes.saturating_add(1)
        } else {
            0
        };
        account.consecutive_5xx_probes
    }

    /// The OAuth account indices eligible for a usage probe: an OAuth account with a
    /// refresh token that is not disabled, plus any `Error` row whose RECOVERY
    /// backoff has elapsed.
    ///
    /// Errored rows were previously excluded outright, on the reasoning that "a probe's
    /// successful refresh would flip an `Error` row back to `Active`, silently
    /// re-inserting it into rotation". That reasoning no longer holds, and its premise
    /// has since been removed on both sides:
    /// - `Error` now arises ONLY from a REJECTED refresh (the `AuthRejected` arm), or
    ///   from a request-level 401 on a row with NO refresh token — one that never
    ///   reaches this filter anyway. A request-level 401 on a refreshable row no
    ///   longer condemns it (that was rotation churn falsely sidelining healthy
    ///   accounts — fixed 2026-07-17), and the port-takeover singleton removed
    ///   token-wars, the main source of *transient* rejections.
    /// - Recovery requires a **successful refresh**, which a genuinely dead
    ///   credential cannot produce — so a re-probe can only ever revive a row that was
    ///   never actually dead. The feared "silently re-insert a dead account" is
    ///   unreachable: a dead token re-rejects and the backoff doubles.
    ///
    /// Excluding them outright made `Error` a life sentence: nothing probes or selects
    /// an errored row, and only a refresh clears it — so one transient rejection
    /// sidelined a healthy account until restart (observed live 2026-07-17).
    ///
    /// One narrow exception on top of "disabled is skipped": the CONTROL account
    /// (`self.control_idx`) is probeable even while `disabled`. It is
    /// deliberately kept out of the inference rotation (`disabled=true`) so it
    /// never burns its own quota, but it is still an identity-bound account
    /// whose usage must stay visible — see the module doc at the top of
    /// `manager/mod.rs`'s `control_idx` field. Errored/rejected accounts are
    /// NOT included in this exception: a control account that is also dead
    /// still needs a live refresh before anything probes it, same as any other
    /// row.
    pub fn probeable_indices(&self) -> Vec<usize> {
        let now_ms = crate::now_ms();
        let accounts = self.accounts.read().unwrap_or_else(PoisonError::into_inner);
        let control = *self
            .control_idx
            .read()
            .unwrap_or_else(PoisonError::into_inner);
        accounts
            .iter()
            .enumerate()
            .filter(|(idx, a)| {
                a.account_type.is_oauth()
                    && a.refresh_token.is_some()
                    && (!a.disabled || control == Some(*idx))
                    && (a.status != AccountStatus::Error
                        || cooldown_elapsed(a.error_retry_after_ms, now_ms))
                    && a.probe_retry_after_ms.is_none_or(|until| now_ms >= until)
            })
            .map(|(idx, _)| idx)
            .collect()
    }

    /// Probe **every** OAuth account's quota once, sequentially, spaced
    /// [`crate::records::probe::PROBE_SPACING`] apart.
    ///
    /// This is the ONE-SHOT "refresh everything now" sweep, and it is still what
    /// `tcr accounts --probe` / `tcr status`'s offline fallback need: a caller
    /// with no server behind it wants every row filled before it renders, not a
    /// schedule. The *background* refresh no longer goes through here — since
    /// every account fired inside one `N * 350ms` window on an exact period,
    /// which is the fleet synchronization [`crate::manager::schedule`] exists to remove.
    /// The server drives [`Self::probe_account`] per account on independent
    /// random schedules instead.
    pub async fn probe_all(&self) {
        let idxs = self.probeable_indices();
        let last = idxs.len().saturating_sub(1);
        for (i, idx) in idxs.into_iter().enumerate() {
            self.probe_account(idx).await;
            // Space the calls so a fleet sweep never bursts the usage endpoint
            // into its own 429 — the burst was what painted a false "error" on
            // every row. Sequential + spaced stays well inside the cadence.
            if i < last {
                tokio::time::sleep(crate::records::probe::PROBE_SPACING).await;
            }
        }
    }

    /// Probe one account: ensure its token is fresh, read usage, and on a `401`
    /// force-refresh and retry exactly once. Success folds the usage into the
    /// account's windows; any failure is recorded as visible probe health.
    pub async fn probe_account(&self, idx: usize) {
        let Some(gate) = self.usage_gate(idx) else {
            return;
        };
        let _guard = gate.lock().await;
        self.probe_account_unlocked(idx).await;
    }

    /// The one probe implementation, called only while owning the row's usage gate.
    /// True means this call applied usage, not merely that a previous probe succeeded.
    pub(in crate::manager) async fn probe_account_unlocked(&self, idx: usize) -> bool {
        let Some(identity) = self.bound_account(idx) else {
            return false;
        };
        // An `Error` row only reaches here once its recovery backoff elapsed (see
        // `probeable_indices`). `Error` means "the refresh token was rejected", so the
        // only meaningful recovery test is to attempt a refresh: success runs
        // `apply_refresh`, which clears Error→Active and the backoff — proving the row
        // was never dead. Anything else leaves it errored; a rejection already grew the
        // backoff (a transient failure deliberately did not), so just stand down.
        // Short-circuit: a healthy row never pays for the forced refresh.
        if self.account_status(idx) == Some(AccountStatus::Error)
            && !self.ensure_fresh_force(idx).await
        {
            return false;
        }
        self.ensure_fresh(idx).await;
        let Some(token) = self.access_token(idx) else {
            return false;
        };
        let Some(credential) = self.probe_credential(idx, token) else {
            return false;
        };

        if !self.is_still_bound(idx, &identity) {
            return false;
        }
        let result = self.prober.probe(credential).await;
        let result = match result {
            Err(err) if err.status == Some(401) => {
                // Token rejected: force a refresh and retry once with the new one.
                if !self.is_still_bound(idx, &identity) {
                    return false;
                }
                self.ensure_fresh_force(idx).await;
                if !self.is_still_bound(idx, &identity) {
                    return false;
                }
                match self
                    .access_token(idx)
                    .and_then(|fresh| self.probe_credential(idx, fresh))
                {
                    Some(credential) => self.prober.probe(credential).await,
                    None => Err(err),
                }
            }
            other => other,
        };

        self.backfill_plan_if_unknown(idx).await;
        self.learn_access_if_unknown(idx).await;

        if !self.is_still_bound(idx, &identity) {
            return false;
        }
        match result {
            Ok(usage) => {
                self.apply_usage(idx, &usage);
                // A Codex probe names the account's ChatGPT plan; keep the row's plan current.
                if let Some(plan) = usage.codex.as_ref().and_then(|f| f.plan_type.as_deref()) {
                    self.record_codex_plan(idx, plan).await;
                }
                // A successful read is first-hand evidence the endpoint is up —
                // clear any run of 5xx reads the same way a 429's self-clearing
                // resets it below.
                self.note_5xx_probe(idx, false);
                self.record_probe(idx, ProbeStatus::Ok, None, None);
                true
            }
            Err(err) => {
                let msg = err.message.to_lowercase();
                let is_timeout = msg.contains("timed out") || msg.contains("timeout");
                let is_5xx = matches!(err.status, Some(s) if (500..=599).contains(&s));
                // A failing probe never blanks the last-learned bar (no apply_usage
                // on this path), so the only question is how loud to be. Soften only
                // ENDPOINT-side failures where the credential is provably fine: a 429
                // (the usage endpoint throttling the probe itself) reads as a benign,
                // self-clearing `RateLimited`, never the false fleet-wide "error" a
                // bursted sweep used to paint — and it always stays `RateLimited`
                // regardless of how many in a row, because a 429 is tcr's own
                // self-throttle tripping the endpoint's burst limit and clears the
                // moment the burst ends. A 5xx is different: one or two is still the
                // same benign, self-clearing `RateLimited` a 429 gets, but a SUSTAINED
                // run — `SUSTAINED_5XX_THRESHOLD` consecutive reads — is first-hand
                // evidence the endpoint itself is down, not self-throttling, and must
                // escalate to its own visible `UpstreamDown` rather than keep hiding
                // behind the benign label forever. A TRANSPORT failure (no HTTP
                // status, not a timeout — connection refused, DNS/TLS, a proxy-env
                // regression) stays a visible `Error` from the first read: a
                // persistent one is a real connectivity problem and must NOT hide
                // behind a benign label (probe health is first-class — masking it
                // defeats the point).
                let consecutive_5xx = self.note_5xx_probe(idx, is_5xx);
                let status = match err.status {
                    Some(429) => ProbeStatus::RateLimited,
                    Some(s) if (500..=599).contains(&s) => {
                        if consecutive_5xx >= SUSTAINED_5XX_THRESHOLD {
                            ProbeStatus::UpstreamDown
                        } else {
                            ProbeStatus::RateLimited
                        }
                    }
                    Some(_) => ProbeStatus::Error,
                    None if is_timeout => ProbeStatus::Timeout,
                    None => ProbeStatus::Error,
                };
                self.record_probe(idx, status, Some(err.message), err.retry_after_secs);
                false
            }
        }
    }

    /// What [`Self::probe_account`] hands the prober for account `idx`: `access_token`, plus
    /// the provider that picks the usage endpoint and the account id a Codex probe sends as
    /// its `chatgpt-account-id`.
    ///
    /// `None` for a row that no longer exists, and the probe stands down. Without the row there
    /// is no provider to pick the endpoint by, and the default one, Anthropic, would receive
    /// the bearer whichever provider issued it. No row can vanish today (nothing shrinks the
    /// account vector), so this closes a path rather than fixing one.
    pub(in crate::manager) fn probe_credential(
        &self,
        idx: usize,
        access_token: String,
    ) -> Option<crate::records::probe::ProbeCredential> {
        let provider = self.provider(idx)?;
        let account_id = match provider {
            crate::base::provider::Provider::Anthropic => self.account_uuid(idx),
            crate::base::provider::Provider::Codex => self.codex_account_id(idx),
        };
        Some(crate::records::probe::ProbeCredential {
            provider,
            access_token,
            account_id,
        })
    }

    /// Learn account `idx`'s verification programs and selectable models ONCE per process,
    /// with the token the probe loop already holds, and keep them on the runtime row only.
    ///
    /// Not persisted: program membership is granted and revoked on Anthropic's side, so a
    /// restart asking again is the refresh. Like [`Self::backfill_plan_if_unknown`], a read
    /// that learns nothing writes nothing and fails nothing, and is asked again on the next
    /// probe; one that answers is never asked again in this process, so the steady state is
    /// zero extra requests.
    async fn learn_access_if_unknown(&self, idx: usize) {
        match self.provider(idx) {
            Some(crate::base::provider::Provider::Anthropic) => {}
            Some(crate::base::provider::Provider::Codex) | None => return,
        }
        let (name, token) = {
            let accounts = self.accounts.read().unwrap_or_else(PoisonError::into_inner);
            let Some(account) = accounts.get(idx) else {
                return;
            };
            if account.access.is_some() || account.access_token.is_empty() {
                return;
            }
            (account.name.clone(), account.access_token.clone())
        };
        let prober = {
            let guard = self
                .plan_prober
                .read()
                .unwrap_or_else(PoisonError::into_inner);
            guard.clone()
        };
        let Some(access) = prober.access(token).await else {
            return;
        };
        // Re-resolve under the write lock and match on NAME, for the reason
        // `backfill_plan_if_unknown` gives: the await released every lock.
        let mut accounts = self
            .accounts
            .write()
            .unwrap_or_else(PoisonError::into_inner);
        let Some(account) = accounts.get_mut(idx).filter(|a| a.name == name) else {
            return;
        };
        tracing::info!(
            account = %account.name,
            programs = ?access.programs.as_ref().map(|p| p.iter().map(|p| p.name.as_str()).collect::<Vec<_>>()),
            mythos = access.mythos_models().next().is_some(),
            "learned this account's programs from the model selector"
        );
        account.access = Some(access);
    }

    /// Learn account `idx`'s plan ONCE, from the profile endpoint, using the
    /// token the probe loop already has in hand — then record it on the runtime
    /// row and persist it through [`config::save_plan`].
    ///
    /// This exists because the fields it fills are new and the fleet is not: an
    /// account logged in before they existed carries none of them, and asking
    /// an operator to re-authenticate every account in a browser to learn a
    /// label is not a plan. The probe loop is the right host — it already runs
    /// per account on a cadence, already holds a fresh token, and already
    /// tolerates a network failure.
    ///
    /// Three properties this must have, all of them things it would be easy to
    /// get wrong:
    ///
    /// 1. **It runs once per account, not once per probe.** The `is_some` gate
    ///    is on `organization_type` — an account that has one is done, and the
    ///    steady state after the first sweep is zero extra HTTP calls forever.
    ///    Without the gate this is an extra request per account per cadence,
    ///    which is exactly the fingerprintable chatter the randomized schedule
    ///    exists to remove. One exception, bounded to one request per account
    ///    per process: a row with a plan but no `plan_display_name` is asked
    ///    once more (`AccountRuntime::plan_display_name_asked`), because that
    ///    field arrived after the fleet was profiled (2026-11-01) and a Team
    ///    org's profile never carries it, so "absent" alone cannot stop asking.
    /// 2. **A failure records nothing and fails nothing.** No probe status is
    ///    written on this path at all: a profile fetch that could not reach the
    ///    endpoint says nothing about the account's quota or its credential, and
    ///    painting a red probe on a healthy account over a cosmetic label would
    ///    be the worse bug by far. The account simply still has no plan, so the
    ///    next probe asks again.
    /// 3. **The durable write is surgical.** `config::save_plan` re-reads the
    ///    document from disk and touches only these keys on only this row —
    ///    never a whole-`Config` save of the server's boot-time snapshot, which
    ///    is the clobber `save_disabled`'s doc-comment names. A write failure is
    ///    logged and dropped: the runtime row still carries the plan for this
    ///    process's lifetime, so the panel shows it now and the write is retried
    ///    on the next restart.
    async fn backfill_plan_if_unknown(&self, idx: usize) {
        // A Codex account's plan is a claim in its id token, read when the codex CLI's login is
        // imported. The profile endpoint asked below is Anthropic's and has no Codex twin:
        // asking it would only hand a Codex bearer to the wrong provider.
        match self.provider(idx) {
            Some(crate::base::provider::Provider::Anthropic) => {}
            Some(crate::base::provider::Provider::Codex) | None => return,
        }
        let (already_known, token) = {
            let accounts = self.accounts.read().unwrap_or_else(PoisonError::into_inner);
            let Some(account) = accounts.get(idx) else {
                return;
            };
            (
                account.organization_type.is_some()
                    && (account.plan_display_name.is_some() || account.plan_display_name_asked),
                account.access_token.clone(),
            )
        };
        if already_known || token.is_empty() {
            return;
        }

        let prober = {
            let guard = self
                .plan_prober
                .read()
                .unwrap_or_else(PoisonError::into_inner);
            guard.clone()
        };
        let plan = prober.plan(token).await;
        if plan.is_empty() {
            return;
        }

        // Re-resolve the row under the write lock: the await above released
        // every lock, and an account can be added or removed through
        // `add_or_update_account` in that window. Matching on NAME rather than
        // trusting `idx` is what keeps a concurrent removal from stamping one
        // account's plan onto another's row.
        let target = {
            let mut accounts = self
                .accounts
                .write()
                .unwrap_or_else(PoisonError::into_inner);
            let Some(account) = accounts.get_mut(idx) else {
                return;
            };
            // A profile read answered: whatever it said about the display name stands
            // for this process.
            account.plan_display_name_asked = true;
            if plan.organization_type.is_some() {
                account
                    .organization_type
                    .clone_from(&plan.organization_type);
            }
            if plan.rate_limit_tier.is_some() {
                account.rate_limit_tier.clone_from(&plan.rate_limit_tier);
            }
            if plan.seat_tier.is_some() {
                account.seat_tier.clone_from(&plan.seat_tier);
            }
            if plan.plan_display_name.is_some() {
                account
                    .plan_display_name
                    .clone_from(&plan.plan_display_name);
            }
            tracing::info!(
                account = %account.name,
                organization_type = ?account.organization_type,
                rate_limit_tier = ?account.rate_limit_tier,
                seat_tier = ?account.seat_tier,
                plan_display_name = ?account.plan_display_name,
                "learned this account's plan from the profile endpoint"
            );
            // The identity probe `save_plan` locates the on-disk row by. Built
            // from the row's own stored identity, exactly like
            // `Manager::persist_replaced` does, so the two orgs of one email
            // resolve to different entries rather than tying. It carries the
            // row's provider too: `identity::same_identity` never matches a row
            // of the other provider.
            crate::base::identity::probe(
                account.provider,
                &account.name,
                account.account_uuid.clone(),
                account.org_uuid.clone(),
                account.org_name.clone(),
            )
        };

        self.persist_probed_plan(target, plan).await;
    }

    /// Keep Codex account `idx`'s ChatGPT plan current from its usage probe's `plan_type`: when
    /// it differs from the row's `organization_type`, record it on the runtime row and write that
    /// one key to the config through [`config::save_plan`].
    ///
    /// The usage probe names the currently served plan on every cadence; an id token's claim
    /// dates from its last login or refresh. Taking the probe's reading shows a Plus-to-Pro
    /// upgrade without requiring another import.
    ///
    /// The write is surgical for the reason [`config::save_disabled`] names: the server's
    /// `Config` is a boot-time snapshot, so writing it whole would revert every setting changed
    /// while the proxy ran. Only `organizationType` is passed; the other two plan keys are
    /// `None`, which `save_plan` leaves untouched. An unchanged plan writes nothing, and a write
    /// that fails is logged and dropped, as [`Self::backfill_plan_if_unknown`] does: the runtime
    /// row carries the plan for this process's life, and the next start probes it again.
    async fn record_codex_plan(&self, idx: usize, plan_type: &str) {
        let target = {
            let mut accounts = self
                .accounts
                .write()
                .unwrap_or_else(PoisonError::into_inner);
            let Some(account) = accounts.get_mut(idx) else {
                return;
            };
            match account.provider {
                crate::base::provider::Provider::Anthropic => return,
                crate::base::provider::Provider::Codex => {}
            }
            if account.organization_type.as_deref() == Some(plan_type) {
                return;
            }
            let previous = account.organization_type.replace(plan_type.to_string());
            tracing::info!(
                account = %account.name,
                previous_plan = ?previous,
                plan = plan_type,
                "the usage probe reports a different ChatGPT plan; recording it"
            );
            // The identity probe `save_plan` locates the on-disk row by, built from the row's
            // own stored identity (provider included), as the backfill builds it.
            crate::base::identity::probe(
                account.provider,
                &account.name,
                account.account_uuid.clone(),
                account.org_uuid.clone(),
                account.org_name.clone(),
            )
        };

        self.persist_probed_plan(
            target,
            crate::records::probe::Plan {
                organization_type: Some(plan_type.to_string()),
                ..Default::default()
            },
        )
        .await;
    }

    /// Persist either provider's probed plan without a config lock wait, file read or fsync
    /// blocking a Tokio worker. The same writer lock still covers the complete surgical save.
    async fn persist_probed_plan(
        &self,
        target: config::Account,
        plan: crate::records::probe::Plan,
    ) {
        let Some(path) = self.config_path.clone() else {
            return;
        };
        let config_write = Arc::clone(&self.config_write);
        let name = target.name.clone();
        if let Err(error) = tokio::task::spawn_blocking(move || {
            // INV1: taken after releasing accounts, and held across the whole read,
            // modify, sync and rename. The async worker waits on neither it nor disk.
            let _writing = config_write.lock().unwrap_or_else(PoisonError::into_inner);
            match config::save_plan(
                &path,
                &target,
                plan.organization_type.as_deref(),
                plan.rate_limit_tier.as_deref(),
                plan.seat_tier.as_deref(),
                plan.plan_display_name.as_deref(),
            ) {
                Ok(config::PlanWrite::Updated | config::PlanWrite::Unchanged) => {}
                Ok(outcome) => tracing::warn!(
                    account = %target.name, %outcome,
                    "learned this account's plan but could not persist it — it will be \
                     re-fetched after a restart"
                ),
                Err(error) => tracing::warn!(
                    account = %target.name, %error,
                    "learned this account's plan but could not persist it — it will be \
                     re-fetched after a restart"
                ),
            }
        })
        .await
        {
            tracing::warn!(account = %name, %error, "the plan persistence task did not finish");
        }
    }

    /// Swap in a different [`PlanProber`] — the test seam for
    /// [`Self::backfill_plan_if_unknown`], which otherwise reaches the real
    /// profile endpoint. Not a runtime knob: call it before the manager serves
    /// anything.
    pub fn set_plan_prober(&self, prober: Arc<dyn PlanProber>) {
        *self
            .plan_prober
            .write()
            .unwrap_or_else(PoisonError::into_inner) = prober;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::base::log_err::LogErr as _;

    struct NoNetwork;

    impl TokenRefresher for NoNetwork {
        fn refresh(&self, _: crate::base::provider::Provider, _: String) -> oauth::RefreshFuture {
            panic!("a plan probe must not need a refresh");
        }
    }

    impl UsageProber for NoNetwork {
        fn probe(
            &self,
            credential: crate::records::probe::ProbeCredential,
        ) -> crate::records::probe::ProbeFuture {
            let codex = match credential.provider {
                crate::base::provider::Provider::Anthropic => None,
                crate::base::provider::Provider::Codex => {
                    Some(crate::records::codex_probe::CodexProbeFacts {
                        plan_type: Some("pro".into()),
                        ..Default::default()
                    })
                }
            };
            Box::pin(async move {
                Ok(Usage {
                    codex,
                    ..Default::default()
                })
            })
        }
    }

    impl AccountWarmer for NoNetwork {
        fn warm(&self, _: String, _: String) -> crate::clients::warmer::WarmFuture {
            panic!("a plan probe must not warm an account");
        }
    }

    impl PlanProber for NoNetwork {
        fn plan(&self, _: String) -> crate::records::probe::PlanFuture {
            Box::pin(async {
                crate::records::probe::Plan {
                    organization_type: Some("claude_team".into()),
                    ..Default::default()
                }
            })
        }
    }

    async fn assert_plan_persistence_does_not_block(provider: crate::base::provider::Provider) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        let mut account = serde_json::json!({
            "name": "alice@example.com",
            "type": "oauth",
            "provider": provider,
            "accessToken": "fixture-access",
            "refreshToken": "fixture-refresh",
            "expiresAt": 4_102_444_800_000_i64,
            "priority": 0,
        });
        let expected_plan = match provider {
            crate::base::provider::Provider::Anthropic => "claude_team",
            crate::base::provider::Provider::Codex => {
                account["organizationType"] = serde_json::json!("plus");
                account["accountUuid"] = serde_json::json!("11111111-1111-4111-8111-111111111111");
                "pro"
            }
        };
        std::fs::write(
            &path,
            serde_json::json!({ "accounts": [account] }).to_string(),
        )
        .unwrap();
        let manager = Manager::new(
            config::load(&path).unwrap(),
            Arc::new(NoNetwork),
            Arc::new(NoNetwork),
            Arc::new(NoNetwork),
            Some(path.clone()),
        );
        manager.set_plan_prober(Arc::new(NoNetwork));

        // Another config writer can stall on a slow disk. Keep its lock until the async
        // heartbeat runs; the watchdog releases it if a regression blocks this worker.
        let holder_manager = Arc::clone(&manager);
        let still_held = Arc::new(AtomicBool::new(true));
        let holder_flag = Arc::clone(&still_held);
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let holder = std::thread::spawn(move || {
            let writing = holder_manager.config_write.lock().unwrap();
            ready_tx.send(()).unwrap();
            release_rx
                .recv_timeout(std::time::Duration::from_secs(2))
                .log_debug("waiting for the test to release the config lock");
            holder_flag.store(false, Ordering::SeqCst);
            drop(writing);
        });
        ready_rx
            .recv_timeout(std::time::Duration::from_secs(2))
            .unwrap();
        let ((), responsive) = tokio::join!(manager.probe_account(0), async {
            tokio::task::yield_now().await;
            let responsive = still_held.load(Ordering::SeqCst);
            release_tx
                .send(())
                .log_debug("releasing the config lock holder");
            responsive
        });
        holder.join().unwrap();
        assert!(
            responsive,
            "{provider:?} plan persistence blocked the async runtime"
        );
        let saved: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(saved["accounts"][0]["organizationType"], expected_plan);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn codex_plan_persistence_does_not_block_the_async_runtime() {
        assert_plan_persistence_does_not_block(crate::base::provider::Provider::Codex).await;
    }

    #[tokio::test(flavor = "current_thread")]
    async fn profile_plan_persistence_does_not_block_the_async_runtime() {
        assert_plan_persistence_does_not_block(crate::base::provider::Provider::Anthropic).await;
    }
}

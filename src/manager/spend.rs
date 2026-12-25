//! The daily spending limits (`spendLimits`, [`crate::base::config::SpendLimits`]) against what
//! the usage ledger counted today.
//!
//! An account's place against its limit is a [`SpendMark`] on its runtime row, written after each
//! recorded request and read by the selection gates with the rest of the row, so picking an
//! account reads no file and takes no lock it did not already hold. A session's spend is one map
//! lookup in the usage tracker. A mark names the local midnight it ends at, so a new day needs
//! nobody to clear it.
//!
//! Only priced traffic counts. A request the pricing table has no rate for adds nothing, so an
//! account or a session is never stopped on a figure nobody measured.

use tcr_status_wire::{SpendLimitRow, SpendLimitState};

use super::*;
use crate::base::config::{DailyUsd, SpendLimits};
use crate::records::usage::{SessionSpend, UsageRecord, next_local_midnight_ms};

/// The share of a limit, in percent, at which tcr warns.
const NEAR_PERCENT: u128 = 80;

/// Where `spent` stands against `limit`, both in billionths of a dollar.
fn state_of(spent_nanos: u64, limit: DailyUsd) -> SpendLimitState {
    let limit_nanos = limit.nanos();
    if spent_nanos >= limit_nanos {
        SpendLimitState::Reached
    } else if u128::from(spent_nanos) * 100 >= u128::from(limit_nanos) * NEAR_PERCENT {
        SpendLimitState::Near
    } else {
        SpendLimitState::Ok
    }
}

/// One account's spend against its daily limit, for one local day.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct SpendMark {
    limit: DailyUsd,
    /// `spendLimits.hard` when the mark was written.
    hard: bool,
    spent_nanos: u64,
    /// The local midnight that ends the day the spend belongs to.
    until_ms: i64,
}

impl SpendMark {
    fn state(self, now_ms: i64) -> SpendLimitState {
        if now_ms < self.until_ms {
            state_of(self.spent_nanos, self.limit)
        } else {
            SpendLimitState::Ok
        }
    }

    /// When the limit stops holding the account out, while it does.
    fn held_until_ms(self, now_ms: i64) -> Option<i64> {
        (self.state(now_ms) == SpendLimitState::Reached).then_some(self.until_ms)
    }
}

impl AccountRuntime {
    /// When the daily limit stops holding this account out of new picks; `None` when it does not.
    pub(super) fn spend_held_until_ms(&self, now_ms: i64) -> Option<i64> {
        self.spend.and_then(|mark| mark.held_until_ms(now_ms))
    }

    /// Whether the limit stops the conversations already on this account too.
    pub(super) fn spend_held_hard(&self, now_ms: i64) -> bool {
        self.spend
            .is_some_and(|mark| mark.hard && mark.held_until_ms(now_ms).is_some())
    }

    /// The name the account's own limit is looked up by: the one the config gives it now,
    /// which a rename while tcr runs sets apart from [`Self::name`].
    pub(super) fn limit_name(&self) -> &str {
        self.config_name.as_deref().unwrap_or(&self.name)
    }

    /// The limit as the status row carries it; `None` without one.
    pub(super) fn spend_limit_row(&self, now_ms: i64) -> Option<SpendLimitRow> {
        self.spend.map(|mark| SpendLimitRow {
            limit_usd: mark.limit.usd(),
            state: mark.state(now_ms),
        })
    }

    /// Write this account's mark, and log once when it moves up a state. A day's spend only
    /// grows, so of two figures for the same day the larger stands: two requests that finish
    /// together may reach here in either order.
    pub(super) fn mark_spend(
        &mut self,
        limit: DailyUsd,
        hard: bool,
        spent_nanos: u64,
        until_ms: i64,
        now_ms: i64,
    ) {
        let before = self.spend;
        let mark = match before {
            // A later day is already marked: the clock moved back, or a record arrived late.
            // Its day and spend stand, under the limit now in force.
            Some(held) if held.until_ms > until_ms => SpendMark {
                limit,
                hard,
                ..held
            },
            _ => SpendMark {
                limit,
                hard,
                spent_nanos: before
                    .filter(|mark| mark.until_ms == until_ms)
                    .map_or(spent_nanos, |mark| mark.spent_nanos.max(spent_nanos)),
                until_ms,
            },
        };
        self.spend = Some(mark);
        let was = before.map_or(SpendLimitState::Ok, |mark| mark.state(now_ms));
        let state = mark.state(now_ms);
        if state > was {
            tracing::warn!(
                account = %self.name,
                spent_usd = mark.spent_nanos as f64 / 1e9,
                limit_usd = limit.usd(),
                hard,
                "{}",
                match state {
                    SpendLimitState::Reached if hard =>
                        "spending limit: account reached its daily limit; new conversations and \
                         those on it go elsewhere",
                    SpendLimitState::Reached =>
                        "spending limit: account reached its daily limit; new conversations go elsewhere",
                    SpendLimitState::Near | SpendLimitState::Ok =>
                        "spending limit: account is past 80% of its daily limit",
                }
            );
        }
    }
}

/// A session at its daily limit, for the sentence that refuses it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct SessionOverLimit {
    pub(crate) spent_usd: f64,
    pub(crate) limit_usd: f64,
}

impl Manager {
    /// The limits now in force, one version of the config file.
    pub(super) fn spend_limits(&self) -> Arc<SpendLimits> {
        Arc::clone(
            &self
                .spend_limits
                .read()
                .unwrap_or_else(PoisonError::into_inner),
        )
    }

    /// Take `fresh`'s limits. A block that does not read changes none of them. Returns the line
    /// the reload log prints when the limits, or why they were not read, differ; the caller
    /// then rewrites the marks ([`Self::mark_spend_of_every_account`]).
    pub(super) fn adopt_spend_limits(&self, fresh: &Config) -> Option<String> {
        let why = fresh.spend_limits.unread().map(str::to_string);
        let mut changed = {
            let mut unread = self
                .spend_limits_unread
                .write()
                .unwrap_or_else(PoisonError::into_inner);
            let changed = *unread != why;
            *unread = why;
            changed
        };
        if let Some(fresh) = fresh.spend_limits.limits() {
            let mut limits = self
                .spend_limits
                .write()
                .unwrap_or_else(PoisonError::into_inner);
            if **limits != *fresh {
                *limits = Arc::new(fresh.clone());
                changed = true;
            }
        }
        changed.then(|| "spendLimits changed".to_string())
    }

    /// What `tcr status` and the log say while the config's `spendLimits` does not read: the
    /// key, and which limits are in force meanwhile. `None` while it reads.
    pub(crate) fn spend_limits_unread(&self) -> Option<String> {
        let why = self
            .spend_limits_unread
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()?;
        let meanwhile = if *self.spend_limits() == SpendLimits::default() {
            "no spending limit is in force"
        } else {
            "the limits read before stay in force"
        };
        Some(format!("{why}; {meanwhile}"))
    }

    /// Say what in the limits cannot take effect: an account name that is on no account, and a
    /// session limit without the session keys it counts by. Called when limits are taken up, at
    /// boot and on a reload.
    pub(super) fn warn_of_dead_spend_limits(&self) {
        if let Some(line) = self.spend_limits_unread() {
            tracing::warn!("spendLimits was not read: {line}");
        }
        let limits = self.spend_limits();
        let known: HashSet<String> = self
            .accounts
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
            .map(|account| account.limit_name().to_string())
            .collect();
        for name in limits.accounts.keys().filter(|name| !known.contains(*name)) {
            tracing::warn!(
                account = %name,
                "spendLimits.accounts names an account that is not configured; its limit does nothing"
            );
        }
        if limits.session_daily_usd.is_some() && !self.session_affinity_enabled() {
            tracing::warn!(
                "spendLimits.sessionDailyUsd does nothing while sessionAffinity is off: tcr tells \
                 sessions apart by their affinity key"
            );
        }
    }

    /// Rewrite every account's mark from the limits in force and today's ledger totals: after a
    /// reload changed either side, and after the ledger was replayed.
    pub(super) fn mark_spend_of_every_account(&self, now_ms: i64) {
        let limits = self.spend_limits();
        // Read before the accounts lock is taken: the usage locks are never waited on under it.
        let spent: Vec<u64> = if limits.limits_accounts() {
            (0..self.account_count())
                .map(|idx| self.usage.today_cost_nanos(idx, now_ms))
                .collect()
        } else {
            Vec::new()
        };
        let until_ms = next_local_midnight_ms(now_ms);
        let mut accounts = self
            .accounts
            .write()
            .unwrap_or_else(PoisonError::into_inner);
        // The limits as they stand under the lock, as in `note_spend`.
        let limits = self.spend_limits();
        for (idx, account) in accounts.iter_mut().enumerate() {
            match limits.for_account(account.limit_name()) {
                Some(limit) => {
                    let spent = spent.get(idx).copied().unwrap_or(0);
                    account.mark_spend(limit, limits.hard, spent, until_ms, now_ms);
                }
                None => account.spend = None,
            }
        }
    }

    /// Hold one recorded request against the limits. With none set this reads the limits and
    /// returns.
    pub(super) fn note_spend(
        &self,
        idx: usize,
        record: &UsageRecord,
        session: Option<SessionSpend>,
    ) {
        let limits = self.spend_limits();
        if limits.limits_accounts() {
            let spent = self.usage.today_cost_nanos(idx, record.ts_ms);
            let until_ms = next_local_midnight_ms(record.ts_ms);
            let mut accounts = self
                .accounts
                .write()
                .unwrap_or_else(PoisonError::into_inner);
            // Read again under the lock: a reload that finished meanwhile has written its own
            // marks, and the limit it replaced must not come back over them.
            let limits = self.spend_limits();
            if let Some(account) = accounts.get_mut(idx)
                && let Some(limit) = limits.for_account(account.limit_name())
            {
                account.mark_spend(limit, limits.hard, spent, until_ms, record.ts_ms);
            }
        }
        if let (Some(limit), Some(spend), Some(key)) =
            (limits.session_daily_usd, session, record.session)
        {
            let state = state_of(spend.after_nanos, limit);
            if state > state_of(spend.before_nanos, limit) {
                tracing::warn!(
                    session = %short_session_id(key),
                    spent_usd = spend.after_nanos as f64 / 1e9,
                    limit_usd = limit.usd(),
                    "spending limit: a session's spend today is {} its daily limit",
                    if state == SpendLimitState::Reached { "at" } else { "past 80% of" }
                );
            }
        }
    }

    /// `Some` when the session `key` has spent its daily limit. While any limit is set it takes
    /// up an edited config first, so the request sent right after the owner raises, lowers or
    /// adds the session limit is held to the new one. With none set it reads no file, and the
    /// selection's own reload takes a first limit up one request later.
    pub(crate) fn session_over_limit(&self, key: u64, now_ms: i64) -> Option<SessionOverLimit> {
        let limits = self.spend_limits();
        if limits.session_daily_usd.is_none() && !limits.limits_accounts() {
            return None;
        }
        let before = limits.session_daily_usd?;
        if state_of(self.usage.session_cost_nanos(key, now_ms), before) != SpendLimitState::Reached
        {
            return None;
        }
        self.reload_groups_if_changed();
        let limit = self.spend_limits().session_daily_usd?;
        let spent = self.usage.session_cost_nanos(key, now_ms);
        (state_of(spent, limit) == SpendLimitState::Reached).then_some(SessionOverLimit {
            spent_usd: spent as f64 / 1e9,
            limit_usd: limit.usd(),
        })
    }

    /// Whether the daily limit refuses `session` on the locked account `idx`. The lock skips
    /// every other gate, so it asks this itself. A session that spent something today, or is
    /// pinned to the account, is a conversation already on it, and only `hard` stops it.
    pub(super) fn spend_limit_refuses_lock(
        &self,
        idx: usize,
        session: Option<u64>,
        now_ms: i64,
    ) -> bool {
        let held = self.account(idx, |account| {
            account
                .spend_held_until_ms(now_ms)
                .map(|_| account.spend_held_hard(now_ms))
        });
        match held.flatten() {
            None => false,
            Some(true) => true,
            Some(false) => session.is_none_or(|key| {
                self.usage.session_cost_nanos(key, now_ms) == 0
                    && self.affinity_pin(key) != Some(idx)
            }),
        }
    }

    /// The account `session` may go on using although that account is at its daily limit: its
    /// pinned account, or the locked one. `None` when the session has no such account, the
    /// account is not at its limit, the account is gone for another reason, or it is outside
    /// `strict_group`, whose members alone may serve the request. While it answers `Some`, a
    /// request that finds no account is waiting for this one, not for the fleet.
    pub(crate) fn spend_held_home(
        &self,
        provider: crate::base::provider::Provider,
        session: Option<u64>,
        group: Option<&str>,
        strict_group: Option<&str>,
        now_ms: i64,
    ) -> Option<usize> {
        let home = match self.locked_account_for(provider) {
            Some(locked) => {
                (!self.spend_limit_refuses_lock(locked, session, now_ms)).then_some(locked)?
            }
            None => self.affinity_pin(session?)?,
        };
        let groups = self.groups();
        let warm = self.warm_window(session);
        self.account(home, |account| {
            account.provider == provider
                && strict_group.is_none_or(|g| !g.is_empty())
                && account.spend_held_until_ms(now_ms).is_some()
                && Self::account_hard_ok(
                    account,
                    now_ms,
                    group,
                    &groups.reserved,
                    &groups.parked,
                    warm,
                )
        })
        .and_then(|waits| waits.then_some(home))
    }

    /// Whether the daily limits are why a new request of `group` on `path` finds no account
    /// today: every account it could use is out for the day
    /// ([`Self::gone_for_the_day`]), at least one of them at its limit, and none frees within
    /// `wait`. The refusal is never retried, so one account that a wait brings back keeps the
    /// request off it. `Some` is the count of accounts out by the gate holding each, for the
    /// sentence.
    ///
    /// Asked of [`Self::routing_candidates_in`], the filters the picks themselves run, so an
    /// account another pass would serve in a moment is never called out for the day.
    pub(crate) fn spend_limits_refuse(
        &self,
        now: OffsetDateTime,
        is_fable: bool,
        path: &str,
        strict_group: Option<&str>,
        group: Option<&str>,
        wait: time::Duration,
    ) -> Option<BTreeMap<GateReason, usize>> {
        let provider = crate::base::provider::Provider::of_path(path);
        if !provider.path_spends(path) || !self.spend_limits().limits_accounts() {
            return None;
        }
        let found = self.routing_candidates_in(now, is_fable, path, strict_group, group);
        let soon = found.free_at.is_some_and(|at| at - now <= wait);
        (found.pass.is_none()
            && !soon
            && !found.may_return
            && found.gated.contains_key(&GateReason::SpendLimit))
        .then_some(found.gated)
    }
}

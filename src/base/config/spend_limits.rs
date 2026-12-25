//! `spendLimits`: how much one account, and one client session, may spend in a local day.
//!
//! Absent means no limit. The amounts are list-price US dollars, the same figures the usage
//! ledger shows, and are checked once, here: every later step reads a [`DailyUsd`].

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

/// A daily amount in US dollars: finite, and at least one billionth of a dollar, the unit the
/// usage ledger counts in.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "f64", into = "f64")]
pub struct DailyUsd(f64);

impl TryFrom<f64> for DailyUsd {
    type Error = String;

    fn try_from(usd: f64) -> Result<Self, Self::Error> {
        let amount = Self(usd);
        if usd.is_finite() && amount.nanos() > 0 {
            Ok(amount)
        } else {
            Err(format!(
                "spendLimits: a daily limit must be above 0 dollars, got {usd}; \
                 leave the key out for no limit"
            ))
        }
    }
}

impl From<DailyUsd> for f64 {
    fn from(amount: DailyUsd) -> Self {
        amount.0
    }
}

impl DailyUsd {
    pub const fn usd(self) -> f64 {
        self.0
    }

    /// The amount in the ledger's unit, billionths of a dollar.
    pub fn nanos(self) -> u64 {
        (self.0 * 1e9).round() as u64
    }
}

/// The config's `spendLimits` block. A key it does not know is an error, because a misspelled
/// limit would otherwise read as no limit.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct SpendLimits {
    /// The limit of every account that [`Self::accounts`] does not name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account_daily_usd: Option<DailyUsd>,
    /// One account's own limit, by the account's name.
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub accounts: BTreeMap<String, DailyUsd>,
    /// The limit of every client session.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_daily_usd: Option<DailyUsd>,
    /// Whether an account at its limit also stops the conversations already on it. Off, they
    /// stay, since a move rebuilds their prompt cache.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub hard: bool,
}

impl SpendLimits {
    pub(super) fn is_default(&self) -> bool {
        *self == Self::default()
    }

    /// Whether any account can have a limit.
    pub fn limits_accounts(&self) -> bool {
        self.account_daily_usd.is_some() || !self.accounts.is_empty()
    }

    pub fn for_account(&self, name: &str) -> Option<DailyUsd> {
        self.accounts.get(name).copied().or(self.account_daily_usd)
    }
}

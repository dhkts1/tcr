//! `spendLimits`: how much one account, and one client session, may spend in a local day.
//!
//! Absent means no limit. The amounts are list-price US dollars, the same figures the usage
//! ledger shows, and are checked once, here: every later step reads a [`DailyUsd`].

use std::collections::BTreeMap;

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;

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
                "a daily limit must be above 0 dollars, got {usd}; \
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

/// The `spendLimits` key as the config file holds it. A block tcr cannot read is set aside by
/// itself: the rest of the file is taken up, and a save writes the block back as it was.
#[derive(Debug, Clone, PartialEq)]
pub enum SpendBlock {
    Read(SpendLimits),
    /// `why` names the key that could not be read.
    Unread {
        raw: Value,
        why: String,
    },
}

impl Default for SpendBlock {
    fn default() -> Self {
        Self::Read(SpendLimits::default())
    }
}

impl From<SpendLimits> for SpendBlock {
    fn from(limits: SpendLimits) -> Self {
        Self::Read(limits)
    }
}

impl<'de> Deserialize<'de> for SpendBlock {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = Value::deserialize(deserializer)?;
        Ok(match SpendLimits::deserialize(&raw) {
            Ok(limits) => Self::Read(limits),
            Err(err) => Self::Unread {
                why: why_unread(&raw, &err),
                raw,
            },
        })
    }
}

impl Serialize for SpendBlock {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Read(limits) => limits.serialize(serializer),
            Self::Unread { raw, .. } => raw.serialize(serializer),
        }
    }
}

/// `err` with the key it is about in front: the first key of the block that does not read on
/// its own.
fn why_unread(raw: &Value, err: &serde_json::Error) -> String {
    let key = raw.as_object().and_then(|block| {
        block.iter().find_map(|(key, value)| {
            let alone = Value::Object(std::iter::once((key.clone(), value.clone())).collect());
            SpendLimits::deserialize(&alone).is_err().then_some(key)
        })
    });
    match key {
        Some(key) => format!("spendLimits.{key}: {err}"),
        None => format!("spendLimits: {err}"),
    }
}

impl SpendBlock {
    pub(super) fn is_default(&self) -> bool {
        matches!(self, Self::Read(limits) if *limits == SpendLimits::default())
    }

    /// The limits the file sets; `None` when the block could not be read.
    pub const fn limits(&self) -> Option<&SpendLimits> {
        match self {
            Self::Read(limits) => Some(limits),
            Self::Unread { .. } => None,
        }
    }

    /// Why the block could not be read; `None` when it was.
    pub fn unread(&self) -> Option<&str> {
        match self {
            Self::Read(_) => None,
            Self::Unread { why, .. } => Some(why),
        }
    }
}

impl SpendLimits {
    /// Whether any account can have a limit.
    pub fn limits_accounts(&self) -> bool {
        self.account_daily_usd.is_some() || !self.accounts.is_empty()
    }

    pub fn for_account(&self, name: &str) -> Option<DailyUsd> {
        self.accounts.get(name).copied().or(self.account_daily_usd)
    }
}

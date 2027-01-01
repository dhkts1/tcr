//! Environments: where an account's machines run, and who pays for their model calls.

use std::str::FromStr;

use anyhow::bail;

use super::{Cloud, Reply};
use crate::clients::cloud::CloudId;

/// The address machines send their model calls to.
#[derive(Clone, Debug)]
pub struct BaseUrl;

impl FromStr for BaseUrl {
    type Err = String;

    fn from_str(_: &str) -> Result<Self, Self::Err> {
        Ok(Self)
    }
}

/// The header a machine sends with each model call. No `Debug`: its value is a key.
pub struct SecretHeader;

impl SecretHeader {
    /// From the text of a file with one line, `Name: value`. No error quotes the text.
    pub fn read(_: &str) -> anyhow::Result<Self> {
        Ok(Self)
    }
}

/// What `tcr cloud environment create` was given.
pub struct NewEnvironment {
    pub name: String,
    pub base_url: BaseUrl,
    pub header: SecretHeader,
}

impl Cloud {
    /// `tcr cloud environment create`.
    pub async fn create_environment(
        &self,
        _new: NewEnvironment,
        _account: Option<&str>,
    ) -> anyhow::Result<Reply> {
        bail!("tcr makes no environment yet")
    }

    /// `tcr cloud environment use ID`: make the account's new launchers there.
    pub async fn use_environment(
        &self,
        _id: &CloudId,
        _account: Option<&str>,
    ) -> anyhow::Result<Reply> {
        bail!("tcr chooses no environment yet")
    }
}

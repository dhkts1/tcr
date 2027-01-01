//! Claude Code's own login on this Mac, as one more account for `tcr cloud`.
//!
//! tcr reads it and never renews it: a refresh token works once, so a renewal here would sign
//! Claude Code out. It is read at each run and held in memory only. A token that has expired, or
//! that Anthropic refuses, is read once more, because Claude Code may have renewed it; after that
//! only opening Claude Code helps, and [`MacLogin::look_again`] finds that out.
//!
//! Whose login it is comes from Anthropic's answer for the token, not from a file on this Mac:
//! limits are counted by account, and a file can be left over from another sign-in.

use std::sync::Arc;
use std::time::Duration;

use tokio::sync::Mutex;

use super::claude_code_login::ClaudeCodeLogin;
use super::oauth::{ProfileFetchError, is_expired, try_fetch_profile_at};

/// What a login must be allowed to do before Anthropic's cloud routes take it.
const SCOPE: &str = crate::base::config::CLOUD_SCOPE;

const PROFILE_PATH: &str = "/api/oauth/profile";

/// How long Anthropic has to say whose the login is. The other accounts wait for it.
const PROFILE_WAIT: Duration = Duration::from_secs(10);

/// Where the login is read from. It may block for as long as a Keychain dialog is open.
type Read = dyn Fn() -> anyhow::Result<Option<ClaudeCodeLogin>> + Send + Sync;

/// Whose login it is.
#[derive(Clone, Debug)]
pub struct MacAccount {
    pub email: String,
    pub account_uuid: String,
    pub org_uuid: Option<String>,
    pub org_name: Option<String>,
}

/// Why the login cannot be used. No text in it comes from the login itself.
#[derive(Clone, Debug, PartialEq, Eq, thiserror::Error)]
pub enum MacLoginError {
    #[error("Claude Code is not signed in on this Mac")]
    Absent,
    #[error(
        "the Claude Code login of this Mac does not cover cloud machines (it lacks the scope \
         user:sessions:claude_code): sign in to Claude Code again"
    )]
    NoScope,
    #[error(
        "the Claude Code login of this Mac has run out: open Claude Code once, it renews its login"
    )]
    Stale,
    #[error("Claude Code on this Mac was signed in to another account meanwhile: run this again")]
    Switched,
    #[error("the Claude Code login of this Mac could not be read: {0}")]
    Unread(String),
    #[error("Anthropic did not say whose the Claude Code login of this Mac is ({0})")]
    Unnamed(String),
}

/// A login that worked when it was read. No `Debug`: it holds a live token.
#[derive(Clone)]
struct Known {
    token: String,
    /// Epoch milliseconds.
    expires_at: Option<i64>,
    account: MacAccount,
}

/// The login, read when it is first asked for. No `Debug`: it holds a live token.
pub struct MacLogin {
    read: Arc<Read>,
    http: reqwest::Client,
    api_base: String,
    held: Mutex<Held>,
}

/// What is known of the login so far.
#[derive(Default)]
struct Held {
    now: Option<Result<Known, MacLoginError>>,
    /// Whose it was at first. This run goes on as nobody else.
    account: Option<MacAccount>,
    /// The last token found to be of no more use.
    spent: Option<String>,
}

impl MacLogin {
    /// `read` is [`super::claude_code_login::read_login_for_launch`], or a made-up login in a
    /// test. `api_base` is where the profile route answers.
    pub fn new(
        http: &reqwest::Client,
        api_base: &str,
        read: impl Fn() -> anyhow::Result<Option<ClaudeCodeLogin>> + Send + Sync + 'static,
    ) -> Self {
        Self {
            read: Arc::new(read),
            http: http.clone(),
            api_base: api_base.to_string(),
            held: Mutex::default(),
        }
    }

    /// Whose login it is.
    pub async fn account(&self) -> Result<MacAccount, MacLoginError> {
        Ok(self.known(None).await?.account)
    }

    /// Its access token. `refused` is one that Anthropic just answered 401 to.
    pub async fn token(&self, refused: Option<&str>) -> Result<String, MacLoginError> {
        Ok(self.known(refused).await?.token)
    }

    /// Forget that the login had run out or was another account's, so the next call reads it anew.
    /// For a verb that waits. A Keychain that refused is not asked again: each time could open a
    /// dialog.
    pub async fn look_again(&self) {
        let mut held = self.held.lock().await;
        if let Some(Err(MacLoginError::Stale | MacLoginError::Switched)) = held.now {
            held.now = None;
        }
    }

    /// The login held, read anew when its token has run out or is `refused`. Calls made at the
    /// same time share one read, and a login found useless stays so until [`Self::look_again`].
    async fn known(&self, refused: Option<&str>) -> Result<Known, MacLoginError> {
        let mut held = self.held.lock().await;
        let spent = match &held.now {
            Some(Ok(known))
                if refused != Some(known.token.as_str())
                    && !is_expired(known.expires_at, crate::now_ms()) =>
            {
                return Ok(known.clone());
            }
            Some(Err(why)) => return Err(why.clone()),
            Some(Ok(known)) => Some(known.token.clone()),
            None => held.spent.clone(),
        };
        let mut now = self.load(spent.clone()).await;
        let switched = match (&held.account, &now) {
            (Some(first), Ok(new)) => !same_account(first, &new.account),
            _ => false,
        };
        if switched {
            now = Err(MacLoginError::Switched);
        }
        held.spent = spent;
        // A renewed login whose owner Anthropic did not name this time may be named the next.
        if held.account.is_none() || !matches!(now, Err(MacLoginError::Unnamed(_))) {
            held.now = Some(now.clone());
        }
        if let Ok(known) = &now {
            held.account = Some(known.account.clone());
        }
        now
    }

    /// Read a login with another token than `spent`. Without `spent` nothing was read before, and
    /// a login that has run out is read a second time.
    async fn load(&self, mut spent: Option<String>) -> Result<Known, MacLoginError> {
        loop {
            let last = spent.is_some();
            let login = self.read().await?;
            let fresh = !is_expired(login.expires_at, crate::now_ms())
                && spent.as_ref() != Some(&login.access_token);
            if fresh && let Some(account) = self.whose(&login.access_token).await? {
                return Ok(Known {
                    token: login.access_token,
                    expires_at: login.expires_at,
                    account,
                });
            }
            if last {
                return Err(MacLoginError::Stale);
            }
            spent = Some(login.access_token);
        }
    }

    async fn read(&self) -> Result<ClaudeCodeLogin, MacLoginError> {
        let read = Arc::clone(&self.read);
        let login = tokio::task::spawn_blocking(move || read())
            .await
            .map_err(|_| MacLoginError::Unread("the read stopped".to_string()))?
            .map_err(|why| MacLoginError::Unread(format!("{why:#}")))?
            .ok_or(MacLoginError::Absent)?;
        if login.scopes.iter().any(|scope| scope == SCOPE) {
            Ok(login)
        } else {
            Err(MacLoginError::NoScope)
        }
    }

    /// Whose `token` is, or `None` when Anthropic refuses it.
    async fn whose(&self, token: &str) -> Result<Option<MacAccount>, MacLoginError> {
        let url = format!("{}{PROFILE_PATH}", self.api_base);
        let unnamed = |why: &str| MacLoginError::Unnamed(why.to_string());
        let asked = try_fetch_profile_at(&self.http, &url, token);
        let answer = tokio::time::timeout(PROFILE_WAIT, asked)
            .await
            .unwrap_or(Err(ProfileFetchError::Transport));
        match answer {
            Ok(profile) => match (profile.email, profile.account_uuid) {
                (Some(email), Some(account_uuid)) => Ok(Some(MacAccount {
                    email,
                    account_uuid,
                    org_uuid: profile.org_uuid,
                    org_name: profile.org_name,
                })),
                _ => Err(unnamed("the answer names no account")),
            },
            Err(ProfileFetchError::Status(401)) => Ok(None),
            Err(ProfileFetchError::Status(status)) => Err(unnamed(&format!("HTTP {status}"))),
            Err(ProfileFetchError::Transport) => Err(unnamed("no answer")),
        }
    }
}

fn same_account(one: &MacAccount, other: &MacAccount) -> bool {
    one.account_uuid == other.account_uuid && one.org_uuid == other.org_uuid
}

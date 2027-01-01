//! Anthropic's cloud-machine API: the calls Claude Code's `RemoteTrigger` tool and the
//! claude.ai/code page make, as the account whose token it is given.
//!
//! Measured 2027-01-01 with a real login. The token names the organization, so no organization
//! header is sent. The `anthropic-beta` values decide the route: without them, or with
//! `oauth-2025-04-20` beside them, the launcher routes answer 404. What an account has linked is
//! asked under `oauth-2025-04-20` alone, and an environment was made under the one of its own.

use std::fmt;
use std::str::FromStr;
use std::sync::Arc;
use std::time::Duration;

use futures::future::BoxFuture;
use reqwest::Method;
use serde_json::Value;
use tokio::sync::OnceCell;

use super::mac_login::{MacLogin, MacLoginError};

/// Where the API answers.
pub const API_BASE: &str = "https://api.anthropic.com";

const BETA: &str = "ccr-triggers-2026-01-30,ccr-byoc-2025-07-29";

/// The `anthropic-beta` value the route at `path` was measured with.
fn beta(path: &str) -> &'static str {
    if path.starts_with("/api/oauth/") {
        "oauth-2025-04-20"
    } else if path.starts_with("/v1/environment_providers/cloud/") {
        "ccr-byoc-2025-07-29"
    } else {
        BETA
    }
}

/// No call here streams, so one that takes this long has stalled.
const TIMEOUT: Duration = Duration::from_secs(60);

/// The longest piece of an unstructured error body worth showing.
const ERROR_TEXT_CHARS: usize = 300;

/// An id that is safe to put in a request path: letters, digits, `_` and `-`.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct CloudId(String);

impl CloudId {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl FromStr for CloudId {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        let plain = |c: char| c.is_ascii_alphanumeric() || matches!(c, '_' | '-');
        if text.is_empty() || !text.chars().all(plain) {
            return Err(format!(
                "'{}' is not an id: letters, digits, _ and - only",
                text.escape_debug()
            ));
        }
        Ok(Self(text.to_string()))
    }
}

impl fmt::Display for CloudId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Why a call brought nothing back.
#[derive(Debug, thiserror::Error)]
pub enum CloudError {
    /// No answer, so whether the request took effect is not known.
    #[error("no answer from Anthropic")]
    NoAnswer(#[source] reqwest::Error),
    #[error("Anthropic answered HTTP {status}: {message} (request id: {request_id})")]
    Refused {
        status: u16,
        message: String,
        request_id: String,
        /// `retry-after`, in seconds.
        retry_after: Option<i64>,
    },
    #[error("Anthropic's answer was not JSON")]
    NotJson(#[source] serde_json::Error),
}

impl CloudError {
    /// Whether it says that the account has no GitHub connection. Anthropic answers 401 to that as
    /// to a refused login. Only the words of the answer tell the two apart, and they or the status
    /// can change.
    pub fn is_github_missing(&self) -> bool {
        let Self::Refused {
            status: 400..500,
            message,
            ..
        } = self
        else {
            return false;
        };
        let words = message.to_lowercase();
        words.contains("github") && words.contains("connect")
    }

    fn is_login_refused(&self) -> bool {
        matches!(self, Self::Refused { status: 401, .. }) && !self.is_github_missing()
    }

    /// A 401 to a login tcr keeps, with `mend` the command that signs it in again. It comes first,
    /// so that it is there when the error is cut.
    fn of_login(self, mend: &str) -> Self {
        match self {
            Self::Refused {
                status: 401,
                message,
                request_id,
                retry_after,
            } => Self::Refused {
                status: 401,
                message: format!("{mend}. It said: {message}"),
                request_id,
                retry_after,
            },
            other => other,
        }
    }

    /// A 401 to the login of this Mac, with `why` nothing more can be done about it here.
    fn of_mac(self, why: &MacLoginError) -> Self {
        match self {
            Self::Refused {
                status: 401,
                message,
                request_id,
                retry_after,
            } => Self::Refused {
                status: 401,
                message: format!("{message}; {why}"),
                request_id,
                retry_after,
            },
            other => other,
        }
    }
}

/// `text` with a space for each control character: an error is printed to a terminal, and a code in
/// it would act there.
fn plain(text: &str) -> String {
    text.chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect()
}

/// As many characters of a secret as an error may repeat.
const ECHO_CHARS: usize = 8;

/// Whether `text` repeats a piece of `secret`, which is ASCII. An error can quote it cut or escaped,
/// so a piece is enough.
fn echoes(text: &str, secret: &str) -> bool {
    let piece = ECHO_CHARS.min(secret.len()).max(1);
    let mut pieces = secret.as_bytes().windows(piece);
    pieces.any(|piece| std::str::from_utf8(piece).is_ok_and(|piece| text.contains(piece)))
}

/// What is done when Anthropic refuses a login tcr keeps.
struct OnRefused {
    /// What signs it in again, for a person.
    mend: String,
    /// Keeps that it was refused.
    note: Box<dyn Fn() -> BoxFuture<'static, ()> + Send + Sync>,
    /// The API as another login of the same account.
    next: Option<Box<CloudClient>>,
    /// Set once it was refused and that is kept. Calls refused at the same time all wait for it: the
    /// first to answer can have the others given up, and with them the note.
    noted: OnceCell<()>,
}

/// One account's view of the API. No `Debug`: it holds the access token.
pub struct CloudClient {
    http: reqwest::Client,
    base: String,
    token: String,
    /// What is sent in a body and must not come back in an error.
    hidden: Option<String>,
    /// Where `token` came from, when it is the login Claude Code holds on this Mac.
    mac: Option<Arc<MacLogin>>,
    on_refused: Option<OnRefused>,
}

impl CloudClient {
    /// `base` is [`API_BASE`], or a local fake in a test.
    pub fn new(http: &reqwest::Client, base: &str, token: &str) -> Self {
        Self {
            http: http.clone(),
            base: base.to_string(),
            token: token.to_string(),
            hidden: None,
            mac: None,
            on_refused: None,
        }
    }

    /// The API as Claude Code's login on this Mac, whose token `token` is.
    pub fn as_mac(http: &reqwest::Client, base: &str, token: &str, mac: &Arc<MacLogin>) -> Self {
        Self {
            mac: Some(Arc::clone(mac)),
            ..Self::new(http, base, token)
        }
    }

    /// This client, which runs `note` when Anthropic refuses the login, goes on as `next` if there
    /// is one, and else names `mend`.
    pub fn when_refused(
        self,
        mend: String,
        note: impl Fn() -> BoxFuture<'static, ()> + Send + Sync + 'static,
        next: Option<Self>,
    ) -> Self {
        Self {
            on_refused: Some(OnRefused {
                mend,
                note: Box::new(note),
                next: next.map(Box::new),
                noted: OnceCell::new(),
            }),
            ..self
        }
    }

    /// This client, which keeps back the message of an error that repeats a piece of `secret`.
    pub fn hiding(mut self, secret: &str) -> Self {
        self.hidden = Some(secret.to_string());
        if let Some(on_refused) = &mut self.on_refused {
            let next = on_refused.next.take();
            on_refused.next = next.map(|next| Box::new(next.hiding(secret)));
        }
        self
    }

    /// This client, which takes a 401 as it is. Otherwise one can mean for every other call that
    /// the login has run out.
    pub fn without_second_try(self) -> Self {
        Self {
            mac: None,
            on_refused: None,
            ..self
        }
    }

    pub async fn get(&self, path: &str) -> Result<Value, CloudError> {
        self.call(Method::GET, path, None).await
    }

    pub async fn post(&self, path: &str, body: &Value) -> Result<Value, CloudError> {
        self.call(Method::POST, path, Some(body)).await
    }

    /// One call. tcr does not renew the login of this Mac, so when Anthropic refuses its token the
    /// login is read again, and the call is made once more if Claude Code has renewed it. A 401
    /// did nothing, so that holds for a `POST` too.
    async fn call(
        &self,
        method: Method,
        path: &str,
        body: Option<&Value>,
    ) -> Result<Value, CloudError> {
        if let Some(on_refused) = &self.on_refused {
            return self.call_as_kept(on_refused, method, path, body).await;
        }
        let first = self.send(method.clone(), path, body, &self.token).await;
        let refused = first.as_ref().is_err_and(CloudError::is_login_refused);
        let Some(mac) = self.mac.as_ref().filter(|_| refused) else {
            return first;
        };
        let (answer, why) = match mac.token(Some(&self.token)).await {
            Ok(token) => (
                self.send(method, path, body, &token).await,
                MacLoginError::Stale,
            ),
            Err(why) => (first, why),
        };
        answer.map_err(|error| {
            if error.is_login_refused() {
                error.of_mac(&why)
            } else {
                error
            }
        })
    }

    /// [`Self::call`] as a login tcr keeps. A 401 did nothing, so the other login of the account
    /// can make the call again.
    async fn call_as_kept(
        &self,
        on_refused: &OnRefused,
        method: Method,
        path: &str,
        body: Option<&Value>,
    ) -> Result<Value, CloudError> {
        let next = on_refused.next.as_deref();
        if let Some(next) = next
            && on_refused.noted.initialized()
        {
            return Box::pin(next.call(method, path, body)).await;
        }
        let first = self.send(method.clone(), path, body, &self.token).await;
        if !first.as_ref().is_err_and(CloudError::is_login_refused) {
            return first;
        }
        on_refused.noted.get_or_init(|| (on_refused.note)()).await;
        match next {
            Some(next) => Box::pin(next.call(method, path, body)).await,
            None => first.map_err(|error| error.of_login(&on_refused.mend)),
        }
    }

    async fn send(
        &self,
        method: Method,
        path: &str,
        body: Option<&Value>,
        token: &str,
    ) -> Result<Value, CloudError> {
        let mut request = self
            .http
            .request(method, format!("{}{path}", self.base))
            .header("Authorization", format!("Bearer {token}"))
            .header("anthropic-version", "2023-06-01")
            .header("anthropic-beta", beta(path))
            .timeout(TIMEOUT);
        if let Some(body) = body {
            request = request.json(body);
        }
        let response = request.send().await.map_err(CloudError::NoAnswer)?;
        let status = response.status();
        let retry_after = crate::base::http_client::parse_retry_after(response.headers());
        let header_id = response
            .headers()
            .get("request-id")
            .and_then(|value| value.to_str().ok())
            .map(str::to_string);
        let text = response.text().await.map_err(CloudError::NoAnswer)?;
        if status.is_success() {
            return serde_json::from_str(&text).map_err(CloudError::NotJson);
        }
        let body: Value = serde_json::from_str(&text).unwrap_or_default();
        let message = body["error"]["message"].as_str().unwrap_or(&text);
        // Before the cut, so a token the error echoes cannot survive it in part.
        let message = plain(&message.replace(token, "[token]"));
        let message = match &self.hidden {
            Some(secret) if echoes(&message, secret) => {
                "its message repeats the secret that was sent, so it is not shown".to_string()
            }
            _ => message,
        };
        Err(CloudError::Refused {
            status: status.as_u16(),
            message: message.chars().take(ERROR_TEXT_CHARS).collect(),
            request_id: header_id
                .or_else(|| body["request_id"].as_str().map(plain))
                .unwrap_or_else(|| "none given".to_string()),
            retry_after,
        })
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicBool, Ordering};

    use super::*;
    use crate::test_support::{loopback, stub_upstream};

    /// Calls made together are given up at the first error, which must not come before the refusal
    /// is kept: nobody would then finish that.
    #[tokio::test]
    async fn a_refusal_is_kept_before_any_call_answers() {
        let refuse = || async { axum::http::StatusCode::UNAUTHORIZED };
        let base = stub_upstream::http(axum::Router::new().fallback(refuse)).url();
        let kept = Arc::new(AtomicBool::new(false));
        let keep = Arc::clone(&kept);
        let note = move || -> BoxFuture<'static, ()> {
            let keep = Arc::clone(&keep);
            Box::pin(async move {
                tokio::time::sleep(Duration::from_millis(300)).await;
                keep.store(true, Ordering::Relaxed);
            })
        };
        let client = CloudClient::new(&loopback::client(), &base, "at-made-up").when_refused(
            "sign in again".to_string(),
            note,
            None,
        );
        let calls = futures::future::try_join(client.get("/one"), client.get("/two"));
        let why = calls.await.unwrap_err();
        assert!(why.to_string().contains("sign in again"), "{why}");
        assert!(kept.load(Ordering::Relaxed));
    }
}

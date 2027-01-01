//! Cloud machines in a login: what a finished sign-in is, the row of `tcr-cloud.json` it can
//! become, and the account that keeps a longer login for messages.

use super::*;

/// A finished sign-in: the credential, whose it is, and what it was granted.
pub(crate) struct SignedIn {
    pub(crate) tokens: Tokens,
    pub(crate) profile: Profile,
    pub(crate) terms: config::LoginTerms,
}

/// The sign-in behind `tcr cloud login`. The caller saves it in `tcr-cloud.json`, never in the
/// config.
pub(crate) async fn cloud_sign_in() -> anyhow::Result<CloudLogin> {
    let page = Page {
        grant: CLOUD_GRANT,
        hint: None,
        on_enter: OnEnter::Nothing,
    };
    let SignedIn {
        tokens,
        profile,
        terms,
    } = sign_in(LIVE, page, LoginUi::Terminal, &mut |_| {}).await?;
    cloud_login(None, tokens, profile, &terms)
}

/// The row of `tcr-cloud.json` a sign-in becomes, called `name`, or by its email without one.
fn cloud_login(
    name: Option<&str>,
    tokens: Tokens,
    profile: Profile,
    terms: &config::LoginTerms,
) -> anyhow::Result<CloudLogin> {
    let name = name.map(str::to_string).or(profile.email);
    let (Some(name), Some(account_uuid)) = (name, profile.account_uuid) else {
        bail!("Anthropic did not say whose login this is, so it was not saved; sign in again");
    };
    Ok(CloudLogin {
        name,
        account_uuid,
        org_uuid: profile.org_uuid,
        org_name: profile.org_name,
        access_token: tokens.access_token,
        refresh_token: tokens
            .refresh_token
            .context("the sign-in brought no refresh token")?,
        expires_at: tokens.expires_at_ms,
        long_lived: terms.ends_at.is_some(),
        refused: false,
        pool_row: None,
    })
}

/// The row of `config` that is this account and holds a login for messages which outlasts
/// `tokens`. One that Anthropic no longer takes is not kept: signing in again is how it is mended.
pub(super) async fn held_longer<'a>(
    server: SignInServer<'_>,
    config: &'a Config,
    profile: &Profile,
    tokens: &Tokens,
) -> Option<&'a Account> {
    let row = row_of(config, profile)?;
    let ends_at = row.expires_at.map(normalize_expires_at);
    if ends_at <= Some(tokens.expires_at_ms) {
        return None;
    }
    (!is_refused(server, row).await).then_some(row)
}

/// The row of `config` that is this account.
fn row_of<'a>(config: &'a Config, profile: &Profile) -> Option<&'a Account> {
    config.identity_row(&crate::base::identity::probe(
        crate::base::provider::Provider::Anthropic,
        profile.email().unwrap_or_default(),
        profile.account_uuid.clone(),
        profile.org_uuid.clone(),
        profile.org_name.clone(),
    ))
}

/// Whether Anthropic refuses the login `row` holds.
async fn is_refused(server: SignInServer<'_>, row: &Account) -> bool {
    let Some(client) = crate::clients::oauth::account_read_client() else {
        return false;
    };
    let asked = try_fetch_profile_at(&client, server.profile_url, &row.access_token).await;
    match asked {
        Err(ProfileFetchError::Status(401)) => true,
        // A setup token, which has no refresh token, may not read profiles. Any other login may.
        Err(ProfileFetchError::Status(403)) => row.refresh_token.is_some(),
        // No answer says nothing about it.
        Ok(_) | Err(ProfileFetchError::Status(_) | ProfileFetchError::Transport) => false,
    }
}

/// Before a login for messages alone takes the place of the one this account has: save that one in
/// `tcr-cloud.json` if it has cloud machines, unless a login that ends later is saved there
/// already. The sentence that says so.
pub(super) async fn keep_for_machines(
    server: SignInServer<'_>,
    config_path: &Path,
    config: &Config,
    profile: &Profile,
) -> anyhow::Result<Option<String>> {
    let Some(row) = row_of(config, profile) else {
        return Ok(None);
    };
    let Some(mut login) = CloudLogin::of_row(row.clone()) else {
        return Ok(None);
    };
    let has_ended = login.expires_at <= crate::now_ms();
    if (login.long_lived && has_ended) || is_refused(server, row).await {
        return Ok(None);
    }
    login.pool_row = None;
    let until = CloudStore::beside(config_path)
        .update(|file| {
            let later = file.logins.iter().find(|saved| {
                let (org_uuid, org_name) = (login.org_uuid.as_deref(), login.org_name.as_deref());
                saved.is_of(&login.account_uuid, org_uuid, org_name)
                    && !saved.refused
                    && saved.expires_at > login.expires_at.max(i64::MAX)
            });
            let kept = later.unwrap_or(&login);
            let until = kept.long_lived.then_some(kept.expires_at);
            if later.is_none() {
                file.save_login(login);
            }
            until
        })
        .await?;
    let until = until.map_or_default(|at| format!(", until {}", day_of(at)));
    Ok(Some(format!(
        "'{}' keeps its login for cloud machines{until}. The new one is for messages.",
        row.name
    )))
}

/// Save a sign-in for cloud machines alone, beside the longer login `row` holds. The sentence that
/// says so.
pub(super) async fn keep_for_messages(
    config_path: &Path,
    row: &Account,
    tokens: Tokens,
    profile: Profile,
    terms: &config::LoginTerms,
) -> anyhow::Result<String> {
    let login = cloud_login(Some(&row.name), tokens, profile, terms)?;
    let end = login.expires_at;
    CloudStore::beside(config_path)
        .update(|file| file.save_login(login))
        .await?;
    let kept = row.expires_at.map_or_default(normalize_expires_at);
    Ok(format!(
        "'{}' keeps its login for messages, which lasts until {}. The new one is for its cloud \
         machines, until {}.",
        row.name,
        day_of(kept),
        day_of(end)
    ))
}

/// The day of `at_ms` where this Mac is, as `2027-01-31`. TcrBar names the same one.
pub(crate) fn day_of(at_ms: i64) -> String {
    crate::records::usage::local_day(at_ms).to_string()
}

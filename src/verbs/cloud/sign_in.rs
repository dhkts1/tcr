//! Signing accounts in for cloud machines: one, or each account of the pool that needs it.

use crate::base::config::{self, Config};
use crate::base::identity::probe;
use crate::base::provider::Provider;
use crate::verbs::login::{LeftOut, LoginOptions, LoginUi, cloud_sign_in, login, one_line_reason};

use super::*;

impl Cloud {
    /// Sign an account in through the browser and save it for the other verbs.
    pub async fn login(&self) -> anyhow::Result<Reply> {
        let new = cloud_sign_in().await?;
        let name = self.store.update(|file| file.save_login(new)).await?;
        Ok(Reply::of(format!("Saved the cloud login '{name}'.")))
    }

    /// Sign in the Claude accounts of the pool in `config_file` that have no login for cloud
    /// machines, or one that needs a new sign-in, one page after the other. Each is a
    /// `tcr login --account`, so an account with a longer login for messages keeps it. `say`
    /// shows a line at once.
    pub async fn login_all(
        &self,
        config_file: &Path,
        say: impl FnMut(&str),
    ) -> anyhow::Result<Reply> {
        let config = config::load(config_file)
            .with_context(|| format!("reading the accounts in {}", config_file.display()))?;
        self.sign_in_each(&config, say, async |name: String| {
            let options = LoginOptions {
                account: Some(&name),
                cloud: true,
                can_leave_out: true,
                ..LoginOptions::default()
            };
            login(config_file, options, LoginUi::Terminal).await
        })
        .await
    }

    /// [`Self::login_all`] over `config`, where `sign_in` is the login of the account it is given
    /// the name of.
    pub(super) async fn sign_in_each(
        &self,
        config: &Config,
        mut say: impl FnMut(&str),
        mut sign_in: impl AsyncFnMut(String) -> anyhow::Result<String>,
    ) -> anyhow::Result<Reply> {
        let waiting = without_cloud_login(config, &self.store.read()?);
        if waiting.is_empty() {
            return Ok(Reply::of(
                "No account needs a sign-in: every Claude account of the pool has a login for \
                 cloud machines.",
            ));
        }
        let (mut done, mut skipped) = (Vec::new(), Vec::new());
        let mut code = 0;
        for (index, row) in waiting.iter().enumerate() {
            let organization = row
                .org_name
                .as_ref()
                .map_or_else(String::new, |org| format!(", organization {org}"));
            say(&format!(
                "Account {} of {}: {}{organization}. Approve the page as this one; Enter leaves it \
                 out.",
                index + 1,
                waiting.len(),
                row.name
            ));
            let why = match sign_in(row.name.clone()).await {
                Ok(_) => {
                    done.push(format!("  {}", row.name));
                    continue;
                }
                Err(why) => {
                    if !why.is::<LeftOut>() {
                        code = 1;
                    }
                    one_line_reason(&why)
                }
            };
            say(&format!("{}: {why}", row.name));
            skipped.push(format!("  {}: {why}", row.name));
        }
        let mut lines = Vec::new();
        for (title, accounts) in [("Signed in:", done), ("Skipped:", skipped)] {
            if !accounts.is_empty() {
                lines.push(title.to_string());
                lines.extend(accounts);
            }
        }
        Ok(Reply {
            out: lines.join("\n"),
            notes: Vec::new(),
            code,
        })
    }
}

/// The Claude rows of `config` for which `file` has no login that goes on by itself. One person
/// in two organizations is two rows.
fn without_cloud_login<'a>(config: &'a Config, file: &CloudFile) -> Vec<&'a config::Account> {
    let now = crate::now_ms();
    let good: Vec<&config::Account> = file
        .usable()
        .into_iter()
        .filter(|login| !login.needs_sign_in(now))
        .filter_map(|login| {
            config.identity_row(&probe(
                Provider::Anthropic,
                &login.name,
                Some(login.account_uuid.clone()),
                login.org_uuid.clone(),
                login.org_name.clone(),
            ))
        })
        .collect();
    let claude = config
        .accounts
        .iter()
        .filter(|row| row.provider.is_anthropic());
    claude
        .filter(|row| !good.iter().any(|one| std::ptr::eq(*one, *row)))
        .collect()
}

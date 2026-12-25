//! Separate shell-tool routing from the model client's proxy. Private launchers
//! restore nested agents; their scripts contain no proxy values or request keys.
//! The helper directory is named by a hash of everything its scripts depend on,
//! so launches with the same setup share one and nothing needs removing.
use std::collections::BTreeMap;
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::Context;
use sha2::{Digest as _, Sha256};

const PROXIES: [&str; 6] = [
    "HTTPS_PROXY",
    "https_proxy",
    "HTTP_PROXY",
    "http_proxy",
    "ALL_PROXY",
    "all_proxy",
];
const CAS: [&str; 2] = ["NODE_EXTRA_CA_CERTS", "CODEX_CA_CERTIFICATE"];
/// What the nested-`claude` launcher resets to the pool when it was inherited
/// rather than set on the command.
const NESTED_CLAUDE_KEYS: [&str; 3] = ["HTTPS_PROXY", "https_proxy", "NODE_EXTRA_CA_CERTS"];

fn quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

fn path_text(path: &Path) -> anyhow::Result<&str> {
    path.to_str()
        .context("agent helper paths must be valid UTF-8")
}

/// What a launch reads from the machine it runs on: the environment it inherits
/// (which also names `HOME` and `CODEX_HOME`, so the Codex config file to read)
/// and tcr's own CA path. Production uses [`Host::current`]; a test passes its
/// own, so a test run inside a `tcr run` session never sees that session's proxy.
pub(crate) struct Host<'a> {
    pub env: &'a dyn Fn(&str) -> Option<String>,
    pub own_ca: PathBuf,
}

fn process_env(name: &str) -> Option<String> {
    std::env::var(name).ok()
}

impl Host<'static> {
    /// This process's environment and tcr's minted CA path.
    pub(crate) fn current() -> Self {
        Self {
            env: &process_env,
            own_ca: tcr::base::tls::minted_ca_path(),
        }
    }
}

fn inherited(cmd: &Command, name: &str, host: &Host<'_>) -> Option<String> {
    match cmd.get_envs().find(|(key, _)| *key == name) {
        Some((_, value)) => value.map(|v| v.to_string_lossy().into_owned()),
        None => (host.env)(name),
    }
}

/// Resolve PATH without re-entering an outer session's tcr launchers. Retain
/// npm symlinks: their parent directory is meaningful to the executable.
pub(crate) fn executable(name: &Path) -> Option<PathBuf> {
    resolve(name, false)
}

/// [`executable`] for a tool launcher to exec: a `PATH` search also passes over
/// cmux's CLI shims, which would run the launcher again. An explicit path is kept.
/// When a shim is the only `name` on `PATH` (cmux's custom binary path setting, where
/// the shim runs a binary `PATH` does not hold), pin the shim, as before: the shim does
/// not loop then, and without a launcher a nested agent would leave the pool.
fn launcher_target(name: &Path) -> Option<PathBuf> {
    resolve(name, true).or_else(|| executable(name))
}

fn resolve(name: &Path, past_cmux_shims: bool) -> Option<PathBuf> {
    let path = if name.components().count() > 1 || name.is_absolute() {
        name.to_path_buf()
    } else {
        std::env::split_paths(&std::env::var_os("PATH")?)
            .map(|dir| dir.join(name))
            .find(|p| {
                tcr::clients::codex_local::is_executable_file(p)
                    && !tcr::clients::codex_local::is_tool_launcher(p)
                    && !(past_cmux_shims && tcr::clients::codex_local::is_cmux_shim(p))
            })?
    };
    tcr::clients::codex_local::is_executable_file(&path)
        .then(|| std::path::absolute(path).ok())
        .flatten()
}

/// The shell `shell-prefix` names on macOS.
const MACOS_SHELL: &str = "/bin/bash";

/// The first line of `shell-prefix`, which runs before every tool command.
///
/// On macOS `/bin/sh` only starts `/bin/bash` in POSIX mode, so naming that shell
/// directly runs the same shell with one program start fewer. `/bin/dash` would save
/// the start too, but it drops environment names that are not shell identifiers, such
/// as an exported bash function. Anywhere else, or without that shell, it is `/bin/sh`.
fn prefix_first_line(macos: bool, is_executable: impl Fn(&Path) -> bool) -> String {
    if macos && is_executable(Path::new(MACOS_SHELL)) {
        format!("#!{MACOS_SHELL} --posix")
    } else {
        "#!/bin/sh".into()
    }
}

fn publish(path: &Path, contents: &str) -> anyhow::Result<()> {
    let parent = path.parent().context("helper must have a parent")?;
    let mut file = tempfile::NamedTempFile::new_in(parent)?;
    file.as_file()
        .set_permissions(std::fs::Permissions::from_mode(0o700))?;
    file.write_all(contents.as_bytes())?;
    file.persist(path)?;
    Ok(())
}

fn model_port(cmd: &Command, host: &Host<'_>) -> Option<u16> {
    reqwest::Url::parse(&inherited(cmd, "HTTPS_PROXY", host)?)
        .ok()?
        .port_or_known_default()
}

fn caller_env(port: Option<u16>, host: &Host<'_>) -> BTreeMap<String, String> {
    PROXIES
        .iter()
        .chain(CAS.iter())
        .filter_map(|key| {
            let value = (host.env)(key)?;
            // Strip only our own CA; caller bundles remain part of the shell env.
            if (CAS.contains(key) && Path::new(&value) == host.own_ca)
                || (PROXIES.contains(key)
                    && port.is_some_and(|port| tcr::verbs::doctor::points_at_tcr(&value, port)))
            {
                return None;
            }
            Some(((*key).to_string(), value))
        })
        .collect()
}

/// Preserve explicit config-file set entries. CLI arguments appended by the
/// caller can override these defaults again. This reads, never edits, Codex's file.
fn codex_policy(cmd: &Command, host: &Host<'_>) -> BTreeMap<String, String> {
    let mut values = caller_env(model_port(cmd, host), host);
    let nonempty = |name| (host.env)(name).filter(|v| !v.is_empty());
    let file = nonempty("CODEX_HOME")
        .map(|home| PathBuf::from(home).join("config.toml"))
        .or_else(|| nonempty("HOME").map(|home| PathBuf::from(home).join(".codex/config.toml")));
    if let Some(file) = file
        && let Ok(text) = std::fs::read_to_string(file)
        && let Ok(document) = text.parse::<toml_edit::DocumentMut>()
        && let Some(set) = document
            .get("shell_environment_policy")
            .and_then(|p| p.get("set"))
            .and_then(toml_edit::Item::as_table_like)
    {
        for (key, item) in set.iter() {
            if let Some(value) = item.as_str() {
                values.insert(key.to_string(), value.to_string());
            }
        }
    }
    for key in PROXIES.iter().chain(CAS.iter()) {
        values.entry((*key).to_string()).or_default();
    }
    values
}

pub(crate) fn apply_codex_shell_policy(cmd: &mut Command, host: &Host<'_>) -> Vec<String> {
    let values = codex_policy(cmd, host);
    for key in PROXIES.iter().chain(CAS.iter()) {
        let value = values.get(*key).cloned().unwrap_or_default();
        cmd.args([
            "-c",
            &format!(
                "shell_environment_policy.set.{key}={}",
                serde_json::Value::String(value)
            ),
        ]);
    }
    vec!["[tcr] shell tools use the caller's proxy and CA settings; nested codex on PATH uses the current pool checks".into()]
}

/// Apply after model routing, before explicit CLI arguments.
pub(crate) fn apply(
    cmd: &mut Command,
    claude: &Path,
    config: &Path,
    claude_shell: bool,
) -> anyhow::Result<Vec<String>> {
    let claude = launcher_target(claude);
    let tcr = std::env::current_exe()?.canonicalize()?;
    let config = std::path::absolute(config)?;
    let codex_bin = tcr::clients::codex_local::find_codex_for_launcher()
        .ok()
        .and_then(|found| executable(&found.path));
    let host = Host::current();
    let helper_parent = std::path::absolute(tcr::base::paths::cache_dir().root().join("tool-env"))?;
    let original = |key: &str, saved: &str| {
        inherited(cmd, key, &host)
            .filter(|v| !v.is_empty())
            .and_then(|value| {
                if tcr::clients::codex_local::is_tool_launcher(Path::new(&value))
                    || Path::new(&value).starts_with(&helper_parent)
                {
                    (host.env)(saved).filter(|v| !v.is_empty())
                } else {
                    Some(value)
                }
            })
    };
    let prefix = original("CLAUDE_CODE_SHELL_PREFIX", "TCR_TOOL_ORIGINAL_PREFIX");
    // Claude splits a prefix at the last " -". Treating the whole string as an
    // executable breaks every shell command. Refuse unsupported flag syntax
    // before starting the agent rather than silently changing its meaning.
    anyhow::ensure!(
        !claude_shell
            || !prefix
                .as_ref()
                .is_some_and(|p| p.contains(" -") && !Path::new(p).is_file()),
        "CLAUDE_CODE_SHELL_PREFIX with flags is not supported by tcr's shell routing; use an executable wrapper script instead"
    );
    let env_file = original("CLAUDE_ENV_FILE", "TCR_TOOL_ORIGINAL_ENV_FILE");
    cmd.env(
        "TCR_TOOL_ORIGINAL_PREFIX",
        prefix.as_deref().unwrap_or_default(),
    );
    cmd.env(
        "TCR_TOOL_ORIGINAL_ENV_FILE",
        env_file.as_deref().unwrap_or_default(),
    );
    let shell = inherited(cmd, "CLAUDE_CODE_SHELL", &host)
        .or_else(|| inherited(cmd, "SHELL", &host))
        .filter(|s| {
            matches!(
                Path::new(s).file_name().and_then(|v| v.to_str()),
                Some("bash" | "zsh")
            )
        })
        .unwrap_or_else(|| "/bin/bash".into());
    let caller = caller_env(model_port(cmd, &host), &host);
    let parent = std::path::absolute(tcr::base::paths::cache_dir().root().join("tool-env"))?;
    private_dir(&parent)?;
    let setup = SetupKey {
        prefix: prefix.as_deref(),
        env_file: env_file.as_deref(),
        shell: &shell,
        claude: claude.as_deref(),
        codex: codex_bin.as_deref(),
        tcr: &tcr,
        config: &config,
        caller_keys: caller.keys().map(String::as_str).collect(),
    };
    let directory = parent.join(format!("setup-{}", setup.digest()));
    private_dir(&directory)?;
    let root = directory.as_path();
    // Decided when each command runs: a variable is reset only while it still holds
    // what the agent was launched with, or the nested `claude` launcher's form of
    // tcr's proxy or CA. Any other value was set for that command by someone else,
    // such as Claude Code's Bash sandbox, whose own loopback proxy is the only way
    // its commands reach the network; it is left alone.
    let mut cleanup = String::new();
    for key in PROXIES.iter().chain(CAS.iter()) {
        let saved = format!("TCR_TOOL_CALLER_{key}");
        let launched = format!("TCR_TOOL_LAUNCH_{key}");
        match inherited(cmd, key, &host) {
            Some(value) => cmd.env(&launched, value),
            None => cmd.env_remove(&launched),
        };
        let reset = if let Some(value) = caller.get(*key) {
            cmd.env(&saved, value);
            format!("export {key}=\"${{{saved}}}\"")
        } else {
            cmd.env_remove(&saved);
            format!("unset {key}")
        };
        let own = if CAS.contains(key) {
            "TCR_TOOL_CLAUDE_CA"
        } else {
            "TCR_TOOL_CLAUDE_PROXY"
        };
        cleanup.push_str(&format!(
            "if [ \"${{{key}:-}}\" = \"${{{launched}:-}}\" ] || {{ [ -n \"${{{own}:-}}\" ] && [ \"${{{key}:-}}\" = \"${{{own}}}\" ]; }}; then {reset}; fi\n"
        ));
    }
    // Runtime environment only: no request key or proxy credential is written
    // into a helper file or used to choose its directory.
    if let Some(value) = inherited(cmd, "HTTPS_PROXY", &host) {
        let mut proxy = reqwest::Url::parse(&value)?;
        proxy
            .set_username(if proxy.password().is_some() {
                "tcr"
            } else {
                ""
            })
            .map_err(|()| anyhow::anyhow!("invalid nested Claude proxy URL"))?;
        cmd.env("TCR_TOOL_CLAUDE_PROXY", proxy.as_str());
    }
    cmd.env("TCR_TOOL_CLAUDE_CA", &host.own_ca);
    let prepend = format!("export PATH={}:\"$PATH\"\n", quote(path_text(root)?));
    let mut env_script = String::from("#!/bin/sh\n# tcr tool launcher\n");
    env_script.push_str(&cleanup);
    if let Some(file) = &env_file {
        env_script.push_str(&format!(". {}\n", quote(file)));
        // Record what the caller's env file left set. Those values are for shell
        // tools such as `git`, not a choice to take a nested `claude` off the pool.
        for key in NESTED_CLAUDE_KEYS {
            env_script.push_str(&format!(
                "TCR_TOOL_ENV_FILE_{key}=\"${{{key}-}}\"; export TCR_TOOL_ENV_FILE_{key}\n"
            ));
        }
    }
    env_script.push_str(&prepend);
    publish(&root.join("shell-env"), &env_script)?;
    let exec = match prefix {
        Some(prefix) => format!("exec {} \"$@\"\n", quote(&prefix)),
        // Once CLAUDE_CODE_SHELL_PREFIX is set, Claude Code runs every command as
        // `<prefix> '<script>'`, so this line picks the shell, not Claude. Its
        // CLAUDE_CODE_SHELL usually comes from settings.json, which this launch never
        // sees, so read it when the command runs; the launch-time shell is the fallback.
        None => format!(
            "shell={}\ncase \"${{CLAUDE_CODE_SHELL:-}}\" in\n  bash|zsh|*/bash|*/zsh) command -v \"$CLAUDE_CODE_SHELL\" >/dev/null 2>&1 && shell=$CLAUDE_CODE_SHELL;;\nesac\nexec \"$shell\" -c \"$1\"\n",
            quote(&shell)
        ),
    };
    let first_line = prefix_first_line(
        cfg!(target_os = "macos"),
        tcr::clients::codex_local::is_executable_file,
    );
    publish(
        &root.join("shell-prefix"),
        &format!("{first_line}\n# tcr tool launcher\n{cleanup}{prepend}{exec}"),
    )?;
    let restore = format!(
        "export CLAUDE_CODE_SHELL_PREFIX={}\nexport CLAUDE_ENV_FILE={}\n",
        quote(path_text(&root.join("shell-prefix"))?),
        quote(path_text(&root.join("shell-env"))?),
    );
    // A value equal to the caller's restored one, or to what the caller's env
    // file exported, is inherited shell configuration: unset it so the nested
    // `claude` uses the pool. Any other value was set on the command itself and
    // is an explicit override.
    let mut nested_cleanup = String::new();
    for key in NESTED_CLAUDE_KEYS {
        nested_cleanup.push_str(&format!(
            "if [ \"${{{key}:-}}\" = \"${{TCR_TOOL_CALLER_{key}:-}}\" ] || {{ [ -n \"${{TCR_TOOL_ENV_FILE_{key}+set}}\" ] && [ \"${{{key}:-}}\" = \"${{TCR_TOOL_ENV_FILE_{key}}}\" ]; }}; then unset {key}; fi\n"
        ));
    }
    if let Some(bin) = claude {
        publish(
            &root.join("claude"),
            &format!(
                "#!/bin/sh\n# tcr tool launcher\n{restore}{nested_cleanup}: \"${{HTTPS_PROXY:=${{TCR_TOOL_CLAUDE_PROXY}}}}\"\n: \"${{https_proxy:=$HTTPS_PROXY}}\"\n: \"${{NODE_EXTRA_CA_CERTS:=${{TCR_TOOL_CLAUDE_CA}}}}\"\n: \"${{ANTHROPIC_BASE_URL:=https://api.anthropic.com}}\"\nexport HTTPS_PROXY https_proxy NODE_EXTRA_CA_CERTS ANTHROPIC_BASE_URL\nexec {} \"$@\"\n",
                quote(path_text(&bin)?),
            ),
        )?;
    }
    if let Some(bin) = codex_bin {
        let pinned = quote(path_text(&bin)?);
        publish(
            &root.join("codex"),
            &format!(
                "#!/bin/sh\n# tcr tool launcher\nif [ -n \"${{CODEX_BIN:-}}\" ] && [ \"${{TCR_CODEX_BIN:-}}\" = {pinned} ]; then unset TCR_CODEX_BIN; fi\nif [ -z \"${{TCR_CODEX_BIN:-}}${{CODEX_BIN:-}}\" ]; then export TCR_CODEX_BIN={pinned}; fi\nexec {} run --codex --config {} -- \"$@\"\n",
                quote(path_text(&tcr)?),
                quote(path_text(&config)?),
            ),
        )?;
    }
    let path = std::env::var_os("PATH").unwrap_or_default();
    cmd.env(
        "PATH",
        std::env::join_paths(
            std::iter::once(root.to_path_buf()).chain(std::env::split_paths(&path)),
        )?,
    );
    cmd.env("CLAUDE_CODE_SHELL_PREFIX", root.join("shell-prefix"));
    cmd.env("CLAUDE_ENV_FILE", root.join("shell-env"));
    Ok(if claude_shell {
        vec!["[tcr] shell tools use the caller's proxy and CA settings; nested claude/codex on PATH use the pool unless explicitly overridden".into()]
    } else {
        Vec::new()
    })
}

/// Create `dir` if missing, and refuse one that is not ours alone.
fn private_dir(dir: &Path) -> anyhow::Result<()> {
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)?;
    let meta = std::fs::symlink_metadata(dir)?;
    anyhow::ensure!(
        meta.is_dir() && meta.uid() == tcr_fdpass::effective_uid() && meta.mode() & 0o777 == 0o700,
        "tool helper directory must be owned by this user with mode 0700 and must not be a symlink"
    );
    Ok(())
}

/// Everything the helper scripts are generated from. Caller values are read at
/// run time, so only which keys are set matters here.
struct SetupKey<'a> {
    prefix: Option<&'a str>,
    env_file: Option<&'a str>,
    shell: &'a str,
    claude: Option<&'a Path>,
    codex: Option<&'a Path>,
    tcr: &'a Path,
    config: &'a Path,
    caller_keys: Vec<&'a str>,
}

impl SetupKey<'_> {
    fn digest(&self) -> String {
        let mut hash = Sha256::new();
        // The build is part of the key: a newer template must not overwrite the
        // scripts a running session of an older tcr uses.
        let fields = [
            Some(env!("CARGO_PKG_VERSION").as_bytes()),
            Some(tcr::base::build_info::SHA.as_bytes()),
            self.prefix.map(str::as_bytes),
            self.env_file.map(str::as_bytes),
            Some(self.shell.as_bytes()),
            self.claude.map(|p| p.as_os_str().as_encoded_bytes()),
            self.codex.map(|p| p.as_os_str().as_encoded_bytes()),
            Some(self.tcr.as_os_str().as_encoded_bytes()),
            Some(self.config.as_os_str().as_encoded_bytes()),
        ];
        for field in fields {
            match field {
                Some(bytes) => {
                    hash.update([1]);
                    hash.update((bytes.len() as u64).to_le_bytes());
                    hash.update(bytes);
                }
                None => hash.update([0]),
            }
        }
        for key in &self.caller_keys {
            hash.update((key.len() as u64).to_le_bytes());
            hash.update(key.as_bytes());
        }
        hash.finalize()[..8]
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key<'a>(shell: &'a str, caller_keys: Vec<&'a str>) -> SetupKey<'a> {
        SetupKey {
            prefix: None,
            env_file: None,
            shell,
            claude: Some(Path::new("/bin/claude")),
            codex: None,
            tcr: Path::new("/bin/tcr"),
            config: Path::new("/cfg.json"),
            caller_keys,
        }
    }

    /// Every first line must also be one tcr recognises as its own launcher.
    #[test]
    fn the_prefix_names_bash_on_macos_and_falls_back_to_sh() {
        let direct = prefix_first_line(true, |path| path == Path::new("/bin/bash"));
        assert_eq!(direct, "#!/bin/bash --posix");
        assert_eq!(prefix_first_line(true, |_| false), "#!/bin/sh");
        assert_eq!(prefix_first_line(false, |_| true), "#!/bin/sh");

        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("shell-prefix");
        for line in [direct.as_str(), "#!/bin/sh"] {
            std::fs::write(&file, format!("{line}\n# tcr tool launcher\n:\n")).unwrap();
            assert!(tcr::clients::codex_local::is_tool_launcher(&file), "{line}");
            std::fs::write(&file, format!("{line}\n:\n# tcr tool launcher\n")).unwrap();
            assert!(
                !tcr::clients::codex_local::is_tool_launcher(&file),
                "{line}"
            );
        }
    }

    #[test]
    fn the_setup_digest_is_stable_and_changes_with_any_input() {
        let base = key("/bin/bash", vec!["HTTPS_PROXY"]).digest();
        assert_eq!(base, key("/bin/bash", vec!["HTTPS_PROXY"]).digest());
        assert_eq!(base.len(), 16);
        assert_ne!(base, key("/bin/zsh", vec!["HTTPS_PROXY"]).digest());
        assert_ne!(base, key("/bin/bash", vec![]).digest());
        let mut no_claude = key("/bin/bash", vec!["HTTPS_PROXY"]);
        no_claude.claude = None;
        assert_ne!(base, no_claude.digest());
    }
}

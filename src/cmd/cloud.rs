//! `tcr cloud`: the arguments, and printing what [`tcr::verbs::cloud`] answers.

use std::io::{IsTerminal as _, Write as _};
use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{Context as _, bail};
use clap::Subcommand;
use tcr::clients::cloud::CloudId;
use tcr::verbs::cloud::{
    BaseUrl, Cloud, MachineId, NewEnvironment, NewLauncher, Only, Reply, Repo, SecretHeader,
    parse_length,
};

use super::ConfigFile;

/// How long `tcr cloud wait` waits unless told.
const DEFAULT_WAIT: Duration = Duration::from_mins(30);

/// How long `tcr cloud start --wait` waits unless told. The limits are hourly.
const DEFAULT_MAX_WAIT: Duration = Duration::from_hours(2);

#[derive(clap::Args)]
pub(crate) struct CloudArgs {
    #[command(subcommand)]
    action: CloudAction,
}

#[derive(Subcommand)]
enum CloudAction {
    /// List the open cloud machines of every account, newest activity first, and
    /// whether the helpers they started still run.
    ///
    /// The STATE column: `waiting for a place` runs nothing yet, because its
    /// organization has too many machines at work. `working` is the main thread. `helpers running`
    /// means the main thread rests and subagents or background commands go on.
    /// `finished` means that none do. `--json` adds `helpers_running`, how many, and
    /// `last_said`, and reads each open machine's log for them. `tcr cloud wait ID`
    /// returns once the helpers are done too.
    Machines(MachinesArgs),
    /// Start a machine on a task, on the account with the fewest starts in the past
    /// hour. An account at its limit is set aside and the next one tried.
    #[command(visible_alias = "run")]
    Start(StartArgs),
    /// Print what a machine has done, one line an event, and its final answer.
    Log(LogArgs),
    /// Send a machine a message. An idle one wakes, with its files and history. Exit
    /// code 12 means its organization has too many machines at work and the message did not
    /// run: send it again later.
    Send(SendArgs),
    /// Wait until machines are finished, the helpers they started included, and print
    /// the last thing each said.
    Wait(WaitArgs),
    /// Interrupt what a machine is doing. It stays open for more work.
    Stop(StopArgs),
    /// Close machines.
    Close(CloseArgs),
    /// Sign an account in through the browser for cloud machines alone. `tcr login` does it
    /// for messages too. Signing in again replaces that account's sign-in.
    Login(LoginArgs),
    /// List the accounts signed in for cloud machines, with their machines and limits. The
    /// one Claude Code is signed in with on this Mac is among them without a sign-in here.
    Accounts(AccountsArgs),
    /// List the environments an account can start machines in, and the one its new
    /// launchers use.
    Environments(ReadArgs),
    /// Make an environment whose machines send their model calls to an address of
    /// yours, or choose the one an account's new launchers use.
    Environment(EnvironmentArgs),
    /// Manage launchers, what a machine is started from.
    Launcher(LauncherArgs),
}

/// `login`: where the sign-ins are, and for whom.
#[derive(clap::Args)]
struct LoginArgs {
    #[command(flatten)]
    config: ConfigFile,
    /// Sign in each Claude account of the pool that has no login for cloud machines, or one
    /// that ends within a week or was refused. One page each, as `tcr login --account` opens it;
    /// Enter leaves one out.
    #[arg(long)]
    all: bool,
}

/// `accounts`: where the sign-ins are.
#[derive(clap::Args)]
struct AccountsArgs {
    #[command(flatten)]
    config: ConfigFile,
}

/// The flags of every verb that reads one account.
#[derive(clap::Args)]
struct ReadArgs {
    #[command(flatten)]
    config: ConfigFile,
    /// The cloud account, by the exact name `tcr cloud accounts` shows.
    #[arg(long)]
    account: Option<String>,
    /// Print Anthropic's answer as JSON.
    #[arg(long)]
    json: bool,
}

/// The flags of the verbs that can be limited to one launcher or repository.
#[derive(clap::Args)]
struct OnlyArgs {
    /// Only the machines this launcher started.
    #[arg(long, conflicts_with = "repo")]
    launcher: Option<CloudId>,
    /// Only the machines that have this GitHub repository, as OWNER/REPO.
    #[arg(long)]
    repo: Option<Repo>,
}

impl OnlyArgs {
    fn only(self) -> Option<Only> {
        let launcher = self.launcher.map(Only::Launcher);
        launcher.or_else(|| self.repo.map(Only::Repo))
    }
}

#[derive(clap::Args)]
struct MachinesArgs {
    #[command(flatten)]
    only: OnlyArgs,
    #[command(flatten)]
    read: ReadArgs,
    /// Show closed machines too, and read all of the list of sessions that no
    /// launcher started, which is otherwise read back three days.
    #[arg(long)]
    all: bool,
}

#[derive(clap::Args)]
struct StartArgs {
    /// What the machine is to do.
    task: String,
    /// A GitHub repository the machine gets, as OWNER/REPO. Repeat it for more.
    #[arg(long, conflicts_with = "launcher")]
    repo: Vec<Repo>,
    /// Fire this launcher instead of the one tcr keeps for the repositories.
    #[arg(long)]
    launcher: Option<CloudId>,
    /// When every account is at its limit, wait for the first to be free.
    #[arg(long)]
    wait: bool,
    /// The longest `--wait` may take, such as 30m (2h when not given). A limit that
    /// ends later than that is reported at once.
    #[arg(long, value_parser = parse_length, requires = "wait")]
    max_wait: Option<Duration>,
    #[command(flatten)]
    read: ReadArgs,
}

#[derive(clap::Args)]
struct LogArgs {
    /// A machine id, the start of one, or its claude.ai/code link.
    id: MachineId,
    /// Keep printing new events until the machine's turn ends. Helpers it started may
    /// go on after that; `tcr cloud wait` waits for them too.
    #[arg(long, conflicts_with = "json")]
    follow: bool,
    /// How many of the newest events to read (100 when not given).
    #[arg(long)]
    limit: Option<u32>,
    #[command(flatten)]
    read: ReadArgs,
}

#[derive(clap::Args)]
struct SendArgs {
    /// A machine id, the start of one, or its claude.ai/code link.
    #[arg(required_unless_present = "file", conflicts_with = "file")]
    id: Option<MachineId>,
    /// The message.
    #[arg(required_unless_present = "file", conflicts_with = "file")]
    text: Option<String>,
    /// Send one message a line from this file, each an id, a tab and the text. `-`
    /// reads standard input.
    #[arg(long)]
    file: Option<PathBuf>,
    #[command(flatten)]
    read: ReadArgs,
}

#[derive(clap::Args)]
struct WaitArgs {
    /// Machine ids, the starts of some, or their claude.ai/code links. With
    /// `--launcher` or `--repo` none: then it is their machines at work now.
    #[arg(
        required_unless_present_any = ["launcher", "repo"],
        conflicts_with_all = ["launcher", "repo"]
    )]
    ids: Vec<MachineId>,
    #[command(flatten)]
    only: OnlyArgs,
    /// Return when the first of them is finished, not all.
    #[arg(long)]
    any: bool,
    /// Give up after this long, such as 90s or 1h30m (30m when not given).
    #[arg(long, value_parser = parse_length)]
    timeout: Option<Duration>,
    #[command(flatten)]
    read: ReadArgs,
}

#[derive(clap::Args)]
struct StopArgs {
    /// A machine id, the start of one, or its claude.ai/code link.
    id: MachineId,
    #[command(flatten)]
    config: ConfigFile,
    /// The cloud account, by the exact name `tcr cloud accounts` shows.
    #[arg(long)]
    account: Option<String>,
}

#[derive(clap::Args)]
struct CloseArgs {
    /// Machine ids, the starts of some, or their claude.ai/code links.
    #[arg(
        required_unless_present = "idle",
        conflicts_with_all = ["idle", "launcher", "repo"]
    )]
    ids: Vec<MachineId>,
    /// Close every finished machine, after showing them by launcher and asking. One
    /// whose helpers still run, or may, stays open. `--launcher` or `--repo` limits it.
    #[arg(long)]
    idle: bool,
    #[command(flatten)]
    only: OnlyArgs,
    /// With `--idle`, do not ask.
    // Not `requires = "idle"`: clap waives that when `idle` conflicts with an argument given.
    #[arg(long, conflicts_with = "ids")]
    yes: bool,
    #[command(flatten)]
    config: ConfigFile,
    /// The cloud account, by the exact name `tcr cloud accounts` shows.
    #[arg(long)]
    account: Option<String>,
}

#[derive(clap::Args)]
struct EnvironmentArgs {
    #[command(subcommand)]
    action: EnvironmentAction,
}

#[derive(Subcommand)]
enum EnvironmentAction {
    /// Make one, and make the account's new launchers in it from then on.
    Create(EnvironmentCreateArgs),
    /// Make the account's new launchers in this one from now on.
    Use(EnvironmentUseArgs),
}

#[derive(clap::Args)]
struct EnvironmentCreateArgs {
    /// Its name.
    #[arg(long)]
    name: String,
    /// The https address its machines send their model calls to.
    #[arg(long)]
    base_url: BaseUrl,
    /// A file with the header its machines send with each call, one line, `Name: value`.
    /// `-` reads standard input. tcr does not print or keep the header.
    #[arg(long)]
    header_file: PathBuf,
    #[command(flatten)]
    config: ConfigFile,
    /// The cloud account, by the exact name `tcr cloud accounts` shows.
    #[arg(long)]
    account: Option<String>,
}

#[derive(clap::Args)]
struct EnvironmentUseArgs {
    /// The environment's id.
    id: CloudId,
    #[command(flatten)]
    config: ConfigFile,
    /// The cloud account, by the exact name `tcr cloud accounts` shows.
    #[arg(long)]
    account: Option<String>,
}

#[derive(clap::Args)]
struct LauncherArgs {
    #[command(subcommand)]
    action: LauncherAction,
}

#[derive(Subcommand)]
enum LauncherAction {
    /// List an account's launchers.
    List(ReadArgs),
    /// Create a launcher with no schedule and no connectors.
    Create(LauncherCreateArgs),
    /// Show one launcher.
    Get(LauncherGetArgs),
    /// Change one launcher.
    Update(LauncherUpdateArgs),
}

#[derive(clap::Args)]
struct LauncherCreateArgs {
    /// A GitHub repository its machines get, as OWNER/REPO. Repeat it for more.
    #[arg(long)]
    repo: Vec<Repo>,
    /// Its name. Without one it is the launcher `tcr cloud start` uses for these
    /// repositories.
    #[arg(long)]
    name: Option<String>,
    /// The model its machines run.
    #[arg(long)]
    model: Option<String>,
    /// The environment its machines run in, when it is not to be the one the account's
    /// new launchers use.
    #[arg(long)]
    environment: Option<CloudId>,
    #[command(flatten)]
    read: ReadArgs,
}

#[derive(clap::Args)]
struct LauncherGetArgs {
    /// The launcher's id.
    id: CloudId,
    #[command(flatten)]
    read: ReadArgs,
}

#[derive(clap::Args)]
struct LauncherUpdateArgs {
    /// The launcher's id.
    id: CloudId,
    /// The change, as the JSON object Anthropic's API takes. It may be partial.
    #[arg(long)]
    body: String,
    #[command(flatten)]
    read: ReadArgs,
}

/// `tcr cloud …`. An error is printed as `main` prints one, and then ends the process with the
/// code `docs/cli.md` gives its kind, which an error returned from `main` cannot.
pub(crate) async fn run_cloud(args: CloudArgs) -> anyhow::Result<()> {
    if let Err(why) = act(args).await {
        eprintln!("Error: {why:?}");
        std::process::exit(tcr::verbs::cloud::exit_code(&why));
    }
    Ok(())
}

async fn act(args: CloudArgs) -> anyhow::Result<()> {
    let cloud = |config: &ConfigFile| Cloud::new(&config.path());
    let reply = match args.action {
        CloudAction::Machines(a) => {
            let only = a.only.only();
            cloud(&a.read.config)?
                .machines(a.read.account.as_deref(), only.as_ref(), a.all, a.read.json)
                .await?
        }
        CloudAction::Start(a) => {
            cloud(&a.read.config)?
                .start(
                    &a.task,
                    &a.repo,
                    a.launcher.as_ref(),
                    a.read.account.as_deref(),
                    a.wait.then(|| a.max_wait.unwrap_or(DEFAULT_MAX_WAIT)),
                    a.read.json,
                )
                .await?
        }
        CloudAction::Log(a) => {
            return cloud(&a.read.config)?
                .log(
                    &a.id,
                    a.read.account.as_deref(),
                    a.limit,
                    a.follow,
                    a.read.json,
                    |text| println!("{text}"),
                )
                .await;
        }
        CloudAction::Send(a) => {
            let cloud = cloud(&a.read.config)?;
            let account = a.read.account.as_deref();
            match (&a.id, &a.text, &a.file) {
                (Some(id), Some(text), None) => cloud.send(id, text, account, a.read.json).await?,
                (None, None, Some(file)) => {
                    let lines = read_lines(file)?;
                    cloud.send_lines(&lines, account, a.read.json).await?
                }
                _ => bail!("give an id and a message, or --file"),
            }
        }
        CloudAction::Wait(a) => {
            let only = a.only.only();
            cloud(&a.read.config)?
                .wait(
                    &a.ids,
                    only.as_ref(),
                    a.read.account.as_deref(),
                    a.any,
                    a.timeout.unwrap_or(DEFAULT_WAIT),
                    a.read.json,
                )
                .await?
        }
        CloudAction::Stop(a) => cloud(&a.config)?.stop(&a.id, a.account.as_deref()).await?,
        CloudAction::Close(a) if a.idle => {
            let only = a.only.only();
            cloud(&a.config)?
                .close_idle(a.account.as_deref(), only.as_ref(), |list| {
                    confirm_close(list, a.yes)
                })
                .await?
        }
        CloudAction::Close(a) => {
            cloud(&a.config)?
                .close(&a.ids, a.account.as_deref())
                .await?
        }
        CloudAction::Login(a) if a.all => {
            let say = |line: &str| eprintln!("{line}");
            cloud(&a.config)?.login_all(&a.config.path(), say).await?
        }
        CloudAction::Login(a) => cloud(&a.config)?.login().await?,
        CloudAction::Accounts(a) => cloud(&a.config)?.accounts().await?,
        CloudAction::Environments(a) => {
            cloud(&a.config)?
                .environments(a.account.as_deref(), a.json)
                .await?
        }
        CloudAction::Environment(a) => run_environment(a.action).await?,
        CloudAction::Launcher(a) => run_launcher(a.action).await?,
    };
    print(&reply);
    if reply.code != 0 {
        std::process::exit(reply.code);
    }
    Ok(())
}

async fn run_environment(action: EnvironmentAction) -> anyhow::Result<Reply> {
    match action {
        EnvironmentAction::Create(a) => {
            warn_if_shared(&a.header_file);
            let header = SecretHeader::read(&read_lines(&a.header_file)?)
                .with_context(|| format!("reading {}", a.header_file.display()))?;
            let new = NewEnvironment {
                name: a.name,
                base_url: a.base_url,
                header,
            };
            Cloud::new(&a.config.path())?
                .create_environment(new, a.account.as_deref())
                .await
        }
        EnvironmentAction::Use(a) => {
            Cloud::new(&a.config.path())?
                .use_environment(&a.id, a.account.as_deref())
                .await
        }
    }
}

async fn run_launcher(action: LauncherAction) -> anyhow::Result<Reply> {
    let cloud = |config: &ConfigFile| Cloud::new(&config.path());
    match action {
        LauncherAction::List(a) => {
            cloud(&a.config)?
                .launchers(a.account.as_deref(), a.json)
                .await
        }
        LauncherAction::Create(a) => {
            let new = NewLauncher {
                repos: a.repo,
                name: a.name,
                model: a.model,
                environment: a.environment,
            };
            cloud(&a.read.config)?
                .create_launcher(new, a.read.account.as_deref(), a.read.json)
                .await
        }
        LauncherAction::Get(a) => {
            cloud(&a.read.config)?
                .launcher(&a.id, a.read.account.as_deref(), a.read.json)
                .await
        }
        LauncherAction::Update(a) => {
            let change: serde_json::Value =
                serde_json::from_str(&a.body).context("--body is not JSON")?;
            if !change.is_object() {
                bail!("--body must be a JSON object");
            }
            cloud(&a.read.config)?
                .update_launcher(&a.id, &change, a.read.account.as_deref(), a.read.json)
                .await
        }
    }
}

fn print(reply: &Reply) {
    if !reply.out.is_empty() {
        println!("{}", reply.out);
    }
    for note in &reply.notes {
        eprintln!("{note}");
    }
}

/// Say so when others on this computer can read `file`, which holds a key. What is no file, such as a
/// pipe, has no such readers, and a file that is not there fails when it is read.
fn warn_if_shared(file: &Path) {
    use std::os::unix::fs::PermissionsExt as _;
    let Ok(found) = std::fs::metadata(file) else {
        return;
    };
    if found.is_file() && found.permissions().mode() & 0o044 != 0 {
        eprintln!(
            "[tcr] warning: others on this computer can read {path}, which holds a key: \
             chmod 600 {path}",
            path = file.display()
        );
    }
}

/// The whole of `file`, or of standard input for `-`.
fn read_lines(file: &Path) -> anyhow::Result<String> {
    if file == Path::new("-") {
        return std::io::read_to_string(std::io::stdin()).context("reading standard input");
    }
    std::fs::read_to_string(file).with_context(|| format!("reading {}", file.display()))
}

/// Show `list` and ask. `yes` shows it and asks nothing.
fn confirm_close(list: &str, yes: bool) -> anyhow::Result<bool> {
    eprintln!("{list}");
    if yes {
        return Ok(true);
    }
    if !std::io::stdin().is_terminal() {
        bail!("nothing was closed: there is no terminal to ask on, so pass --yes");
    }
    eprint!("Close them? [y/N] ");
    std::io::stderr()
        .flush()
        .context("could not show the question")?;
    let mut answer = String::new();
    std::io::stdin()
        .read_line(&mut answer)
        .context("could not read the answer")?;
    Ok(matches!(
        answer.trim().to_ascii_lowercase().as_str(),
        "y" | "yes"
    ))
}

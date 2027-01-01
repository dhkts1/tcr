//! CLI-to-CLI listener handoff. The Unix socket is private to the local user;
//! both ends check kernel peer credentials before exchanging a descriptor.
//! The signed-app handoff policy in `handoff` remains separate.
use std::io;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::Context;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};

use crate::stores::singleton::{self, ProxyKind};

const REQUEST: &[u8] = b"tcr-replace/2\n";
const RECEIPT: &[u8] = b"listener-received\n";
const RELEASED: &[u8] = b"listener-released\n";
const TIMEOUT: Duration = Duration::from_secs(15);
/// Total time the predecessor may spend handing off and draining. Minutes, not
/// seconds: a thinking response can stream for minutes, and the drain is what
/// lets it finish on the old process instead of being cut off.
pub const DRAIN_CEILING: Duration = Duration::from_secs(300);

/// Milliseconds that replace [`DRAIN_CEILING`] for one process. For tests only:
/// a test that holds a connection open forever would otherwise wait out the
/// full ceiling.
pub const DRAIN_CEILING_TEST_ENV: &str = "TCR_TEST_DRAIN_CEILING_MS";

/// A directory that replaces the per-user one the handoff sockets live in. For
/// tests only, so a test proxy never touches the directory the real ones use.
/// Both ends of a handoff need the same value.
pub const DIR_TEST_ENV: &str = "TCR_TEST_RESTART_DIR";

/// How often a serving proxy checks that its socket file is still there. One
/// `lstat` each time. An idle proxy wakes for it, so it is a minute and not
/// seconds. A handoff refused in the minute after a cleaner came by works when it
/// is tried again.
const CHECK_EVERY: Duration = Duration::from_secs(60);

/// Milliseconds that replace [`CHECK_EVERY`] for one process. For tests only.
pub const CHECK_EVERY_TEST_ENV: &str = "TCR_TEST_RESTART_CHECK_MS";

/// The drain ceiling this process uses: [`DRAIN_CEILING`], unless
/// [`DRAIN_CEILING_TEST_ENV`] holds a whole number of milliseconds.
pub fn drain_ceiling() -> Duration {
    test_duration(DRAIN_CEILING_TEST_ENV, DRAIN_CEILING)
}

/// The whole number of milliseconds in the test variable `name`, or `default`
/// when it is unset. A value that does not parse is reported and ignored.
fn test_duration(name: &str, default: Duration) -> Duration {
    let Some(value) = std::env::var_os(name) else {
        return default;
    };
    let Some(Ok(ms)) = value.to_str().map(str::parse::<u64>) else {
        tracing::warn!(
            value = %value.to_string_lossy(),
            "{name} is not a whole number of milliseconds; using the default"
        );
        return default;
    };
    Duration::from_millis(ms)
}

fn current_uid() -> u32 {
    tcr_fdpass::effective_uid()
}

pub fn socket_path(pid: u32) -> PathBuf {
    // A short, per-uid path independent of HOME/XDG_CACHE_HOME also works when
    // launchd and a terminal disagree about their cache directories.
    let dir = std::env::var_os(DIR_TEST_ENV).map_or_else(
        || PathBuf::from(format!("/tmp/tcr-restart-{}", current_uid())),
        PathBuf::from,
    );
    socket_path_in(&dir, pid)
}

/// The handoff socket of the proxy with this pid, in `dir`.
pub fn socket_path_in(dir: &Path, pid: u32) -> PathBuf {
    dir.join(format!("restart-{pid}.sock"))
}

/// The device and inode of the file at `path`.
fn file_id(path: &Path) -> io::Result<(u64, u64)> {
    let meta = std::fs::symlink_metadata(path)?;
    Ok((meta.dev(), meta.ino()))
}

/// A socketpair reports this process's effective credentials through the same
/// portable kernel API used for the peer. No environment-based user identity.
fn verify_same_user(peer: &UnixStream) -> io::Result<()> {
    let (ours, _other) = UnixStream::pair()?;
    if peer.peer_cred()?.uid() != ours.peer_cred()?.uid() {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "restart peer is a different user",
        ));
    }
    Ok(())
}

/// The proxy's end of the handoff. While it is being accepted on, its socket is
/// reachable at its path: a listener outlives its file, and `/tmp` is swept by
/// cleaners that do not know the file is in use, so [`Endpoint::accept`] checks
/// for the file and binds it again when it is gone.
pub struct Endpoint {
    listener: UnixListener,
    path: PathBuf,
    /// The file `listener` was bound to ([`file_id`]). Anything else at `path`
    /// belongs to someone else.
    file: (u64, u64),
    check_every: Duration,
    /// The last repair failed and was logged; do not log the next failure.
    repair_failing: bool,
}

impl Endpoint {
    pub fn bind() -> io::Result<Self> {
        Self::bind_at(socket_path(std::process::id()))
    }

    fn bind_at(path: PathBuf) -> io::Result<Self> {
        if let Some(parent) = path.parent() {
            match std::fs::DirBuilder::new().mode(0o700).create(parent) {
                Ok(()) => {}
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(error),
            }
            let meta = std::fs::symlink_metadata(parent)?;
            if !meta.is_dir() || meta.uid() != current_uid() || meta.mode() & 0o777 != 0o700 {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "restart directory must be owned by this user with mode 0700",
                ));
            }
        }
        let listener = match UnixListener::bind(&path) {
            Ok(listener) => listener,
            Err(error) if error.kind() == io::ErrorKind::AddrInUse => {
                // Only a refused connection proves this path is stale. Never
                // unlink a live endpoint or an inaccessible/unknown path.
                match std::os::unix::net::UnixStream::connect(&path) {
                    Err(probe) if probe.kind() == io::ErrorKind::ConnectionRefused => {
                        std::fs::remove_file(&path)?;
                        UnixListener::bind(&path)?
                    }
                    _ => return Err(error),
                }
            }
            Err(error) => return Err(error),
        };
        let endpoint = Self {
            listener,
            file: file_id(&path)?,
            path,
            check_every: test_duration(CHECK_EVERY_TEST_ENV, CHECK_EVERY),
            repair_failing: false,
        };
        std::fs::set_permissions(&endpoint.path, std::fs::Permissions::from_mode(0o600))?;
        Ok(endpoint)
    }

    /// Whether the file at our path is the one our listener is bound to.
    fn owns_path(&self) -> bool {
        file_id(&self.path).is_ok_and(|file| file == self.file)
    }

    /// Bind the socket again if its file is missing or is no longer ours, under
    /// the same rules as the first bind: a live endpoint at the path stays.
    /// Only the handoff listener is replaced, so no served connection notices.
    fn repair(&mut self) {
        if self.owns_path() {
            self.repair_failing = false;
            return;
        }
        match Self::bind_at(self.path.clone()) {
            Ok(mut fresh) => {
                fresh.check_every = self.check_every;
                // Dropping the old endpoint leaves the new file: it is not its own.
                *self = fresh;
                tracing::warn!(
                    path = %self.path.display(),
                    "the listener handoff socket was missing or replaced; bound it again"
                );
            }
            Err(error) if !self.repair_failing => {
                self.repair_failing = true;
                tracing::warn!(
                    path = %self.path.display(),
                    %error,
                    "the listener handoff socket is missing or replaced and cannot be bound again; still trying"
                );
            }
            Err(_) => {} // Already logged when this run of failures began.
        }
    }

    pub async fn accept(&mut self) -> std::os::unix::net::UnixStream {
        loop {
            let accepted = tokio::select! {
                // A request already queued on the old listener goes first: a
                // repair would drop it.
                biased;
                accepted = self.listener.accept() => Some(accepted),
                () = tokio::time::sleep(self.check_every) => None,
            };
            let Some(accepted) = accepted else {
                self.repair();
                continue;
            };
            let (mut peer, _) = match accepted {
                Ok(pair) => pair,
                Err(error) => {
                    tracing::warn!(%error, "restart accept failed; retrying");
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    continue;
                }
            };
            let valid = async {
                verify_same_user(&peer)?;
                let mut request = [0; REQUEST.len()];
                peer.read_exact(&mut request).await?;
                if request != REQUEST {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "unknown restart protocol",
                    ));
                }
                let peer = peer.into_std()?;
                peer.set_nonblocking(false)?;
                peer.set_write_timeout(Some(TIMEOUT))?;
                Ok::<_, io::Error>(peer)
            };
            if let Ok(Ok(peer)) = tokio::time::timeout(TIMEOUT, valid).await {
                return peer;
            }
            tracing::warn!("refused invalid restart request");
        }
    }
}

impl Drop for Endpoint {
    fn drop(&mut self) {
        if !self.owns_path() {
            return; // Gone already, or another endpoint's file.
        }
        crate::base::log_err::LogErr::log_debug(
            std::fs::remove_file(&self.path),
            "removing restart endpoint",
        );
    }
}

/// Sending `SCM_RIGHTS` is not confirmation that recvmsg installed the descriptor.
/// Keep the sender's copy alive until the receiver explicitly acknowledges it.
pub(crate) async fn wait_for_listener_receipt(
    peer: &std::os::unix::net::UnixStream,
) -> io::Result<()> {
    let mut peer = peer.try_clone()?;
    peer.set_read_timeout(Some(TIMEOUT))?;
    tokio::task::spawn_blocking(move || {
        use std::io::Read as _;
        let mut receipt = [0; RECEIPT.len()];
        peer.read_exact(&mut receipt)?;
        if receipt != RECEIPT {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid listener receipt",
            ));
        }
        Ok(())
    })
    .await
    .map_err(io::Error::other)?
}

/// Keep the handoff channel open until the sender has completed its send and
/// released the listener. The receiver waits for this before starting up.
pub(crate) fn confirm_listener_released(peer: &std::os::unix::net::UnixStream) -> io::Result<()> {
    use std::io::Write as _;
    let mut peer = peer;
    peer.write_all(RELEASED)
}

/// What a successor takes from its predecessor: the listening socket, and the
/// handoff channel it came over.
///
/// The channel is kept open on purpose. The predecessor holds its end until its
/// usage ledger is on disk, after its drain, so end-of-file on `predecessor` is
/// the moment the day file holds every line the predecessor will ever write.
/// Nothing more is sent on it; the close is the whole message, and a crash
/// sends it too.
#[derive(Debug)]
pub struct Handover {
    pub listener: std::net::TcpListener,
    pub predecessor: std::os::unix::net::UnixStream,
}

/// Request a socket only from a recognized standalone proxy on this port.
/// Failure leaves the incumbent alone: a kill-and-bind fallback would recreate
/// the refusal window this protocol exists to remove. Old binaries need one
/// explicit stop to upgrade; subsequent replacements use this handoff.
pub async fn request_listener(port: u16) -> anyhow::Result<Option<Handover>> {
    if port == 0 {
        return Ok(None);
    }
    let Some(incumbent) = singleton::live_proxy_server(port) else {
        return Ok(None);
    };
    if incumbent.kind == ProxyKind::TcrEmbedded {
        return Ok(None); // The existing stand-down policy protects the host app.
    }
    anyhow::ensure!(
        incumbent.kind == ProxyKind::Tcr,
        "the incumbent cannot hand over its listener; stop it explicitly once to upgrade; --replace left it running"
    );
    let mut peer = tokio::time::timeout(TIMEOUT, UnixStream::connect(socket_path(incumbent.pid)))
        .await.context("tcr-handoff-unavailable: timed out connecting to the incumbent handoff endpoint; stop it explicitly")?
        .context(concat!("tcr-handoff-unavailable: could not connect to the incumbent listener handoff endpoint; stop it explicitly, or use --replace if it runs tcr ", crate::handoff_since!(), " or newer and handoff is enabled; no process was signalled"))?;
    verify_same_user(&peer)?;
    tokio::time::timeout(TIMEOUT, peer.write_all(REQUEST))
        .await
        .context("timed out sending the listener handoff request")??;
    let peer = peer.into_std()?;
    peer.set_nonblocking(false)?;
    peer.set_read_timeout(Some(TIMEOUT))?;
    peer.set_write_timeout(Some(TIMEOUT))?;
    let handover = tokio::task::spawn_blocking(move || {
        use std::io::{Read as _, Write as _};
        let listener = tcr_fdpass::recv_listener(&peer)?;
        if listener.local_addr()? != std::net::SocketAddr::from(([127, 0, 0, 1], port)) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "incumbent handed over a different listener",
            ));
        }
        let mut peer = peer;
        peer.write_all(RECEIPT)?;
        let mut released = [0; RELEASED.len()];
        peer.read_exact(&mut released)?;
        if released != RELEASED {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid listener release confirmation",
            ));
        }
        Ok(Handover {
            listener,
            predecessor: peer,
        })
    })
    .await
    .context("restart receiver task failed")?
    .context("the incumbent did not hand over its listener; no process was signalled")?;
    Ok(Some(handover))
}

/// Disabled handoff must leave the ordinary server and its signal paths usable.
pub async fn accept(endpoint: Option<&mut Endpoint>) -> std::os::unix::net::UnixStream {
    match endpoint {
        Some(endpoint) => endpoint.accept().await,
        None => std::future::pending().await,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A thinking response can stream for minutes; a predecessor that stops
    /// draining after 30 s cuts it off mid-answer.
    #[test]
    fn the_drain_ceiling_outlasts_a_long_thinking_stream() {
        assert!(
            DRAIN_CEILING >= Duration::from_secs(300),
            "drain ceiling is {DRAIN_CEILING:?}"
        );
    }

    #[test]
    fn the_handoff_endpoint_survives_descriptor_exhaustion() {
        const CHILD: &str = "TCR_RESTART_EMFILE_CHILD";
        if std::env::var_os(CHILD).is_none() {
            let output = std::process::Command::new("/bin/sh")
                .args(["-c", "ulimit -n 128; exec \"$@\"", "restart-fixture"])
                .arg(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "stores::restart::tests::the_handoff_endpoint_survives_descriptor_exhaustion",
                    "--nocapture",
                ])
                .env(CHILD, "1")
                .env("XDG_CACHE_HOME", "different-fixture-cache")
                .output()
                .unwrap();
            crate::test_support::libtest::assert_ran_one_test(&output.stdout, &output.stderr);
            assert!(
                output.status.success(),
                "restart accept must survive EMFILE and remain usable: {} {}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            return;
        }
        assert_eq!(
            socket_path(42),
            PathBuf::from(format!(
                "/tmp/tcr-restart-{}/restart-42.sock",
                current_uid()
            )),
            "handoff discovery must not depend on successor cache variables"
        );
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                use std::io::Write;
                let root = tempfile::tempdir().unwrap();
                std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
                    .unwrap();
                let path = root.path().join("restart.sock");
                let mut endpoint = Endpoint::bind_at(path.clone()).unwrap();
                let mut peer = std::os::unix::net::UnixStream::connect(&path).unwrap();
                peer.write_all(REQUEST).unwrap();
                let mut files = Vec::new();
                loop {
                    match std::fs::File::open("/dev/null") {
                        Ok(file) => files.push(file),
                        Err(error) => {
                            assert_eq!(
                                error.raw_os_error(),
                                Some(24),
                                "must actually reach EMFILE"
                            );
                            break;
                        }
                    }
                }
                assert!(!files.is_empty(), "positive descriptor-pressure control");
                let accepting = endpoint.accept();
                tokio::pin!(accepting);
                assert!(
                    tokio::time::timeout(Duration::from_millis(150), &mut accepting)
                        .await
                        .is_err(),
                    "a transient accept error must stay pending while descriptors are exhausted"
                );
                drop(files);
                // The exhausted accept can close its peer; retry a fresh request.
                let mut retry = std::os::unix::net::UnixStream::connect(&path).unwrap();
                retry.write_all(REQUEST).unwrap();
                let accepted = tokio::time::timeout(Duration::from_secs(3), &mut accepting).await;
                assert!(
                    accepted.is_ok(),
                    "accept must resume after descriptor recovery"
                );
            });
    }

    #[tokio::test]
    async fn a_refused_stale_socket_can_be_rebound() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = root.path().join("restart.sock");
        drop(std::os::unix::net::UnixListener::bind(&path).unwrap());
        // Establish the named refusal precondition instead of assuming
        // listener release is already observable.
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        loop {
            match tokio::time::timeout(Duration::from_millis(100), UnixStream::connect(&path)).await
            {
                Ok(Err(error)) if error.kind() == io::ErrorKind::ConnectionRefused => break,
                Ok(Ok(peer)) => drop(peer),
                Ok(Err(error)) => panic!("unexpected stale-socket probe: {error}"),
                Err(_) => {}
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "socket never became refused"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let endpoint = Endpoint::bind_at(path.clone()).unwrap();
        assert!(UnixStream::connect(&path).await.is_ok());
        assert!(
            Endpoint::bind_at(path).is_err(),
            "must not steal a live endpoint"
        );
        drop(endpoint);
    }

    /// A scratch directory holding a `0700` handoff directory, and an endpoint in
    /// it that checks its file every few milliseconds.
    fn scratch_endpoint() -> (tempfile::TempDir, Endpoint) {
        let root = tempfile::tempdir().unwrap();
        let path = socket_path_in(&root.path().join("restart"), 42);
        let mut endpoint = Endpoint::bind_at(path).unwrap();
        endpoint.check_every = Duration::from_millis(10);
        (root, endpoint)
    }

    /// Send a handoff request to `path` as soon as something listens there, and
    /// require `endpoint` to be what accepts it.
    async fn hands_over(endpoint: &mut Endpoint, path: &Path) {
        let request = async {
            loop {
                match UnixStream::connect(path).await {
                    Ok(mut peer) => {
                        peer.write_all(REQUEST).await.unwrap();
                        return peer;
                    }
                    Err(_) => tokio::time::sleep(Duration::from_millis(5)).await,
                }
            }
        };
        let both = async { tokio::join!(endpoint.accept(), request) };
        assert!(
            tokio::time::timeout(Duration::from_secs(5), both)
                .await
                .is_ok(),
            "the endpoint must answer at its path again"
        );
    }

    /// What a `/tmp` cleaner does: the file and its directory go, the listener
    /// stays, and every later connect gets ENOENT.
    #[tokio::test]
    async fn a_deleted_socket_is_bound_again_with_its_modes() {
        let (_root, mut endpoint) = scratch_endpoint();
        let path = endpoint.path.clone();
        let dir = path.parent().unwrap().to_path_buf();
        std::fs::remove_dir_all(&dir).unwrap();
        assert!(UnixStream::connect(&path).await.is_err(), "the fault");
        hands_over(&mut endpoint, &path).await;
        let mode = |path: &Path| std::fs::metadata(path).unwrap().mode() & 0o777;
        assert_eq!((mode(&dir), mode(&path)), (0o700, 0o600));
        drop(endpoint);
        assert!(!path.exists(), "a repaired endpoint removes its own file");
    }

    #[tokio::test]
    async fn another_live_endpoint_at_the_path_is_left_alone_until_it_dies() {
        let (_root, mut endpoint) = scratch_endpoint();
        let path = endpoint.path.clone();
        std::fs::remove_file(&path).unwrap();
        let other = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let others_file = file_id(&path).unwrap();
        assert!(
            tokio::time::timeout(Duration::from_millis(100), endpoint.accept())
                .await
                .is_err(),
            "nothing asked this endpoint for a handoff"
        );
        assert!(endpoint.repair_failing, "the checks must have run");
        assert_eq!(file_id(&path).unwrap(), others_file);
        drop(other);
        hands_over(&mut endpoint, &path).await;
    }

    #[tokio::test]
    async fn dropping_an_endpoint_leaves_a_file_that_is_not_its_own() {
        let (_root, endpoint) = scratch_endpoint();
        let path = endpoint.path.clone();
        std::fs::remove_file(&path).unwrap();
        let _other = std::os::unix::net::UnixListener::bind(&path).unwrap();
        drop(endpoint);
        assert!(path.exists(), "another endpoint's file was removed");
    }
}

//! A few connection attempts per client instead of one per waiting request.
//!
//! hyper's pool opens a connection per waiting request until one of them is up and has been seen
//! to negotiate HTTP/2: it only shares an attempt when the client is told up front that the server
//! speaks nothing else (`http2_prior_knowledge`), which tcr cannot promise for a configured
//! `upstream`. On a healthy network that costs a few spare handshakes. On 2026-12-27 new TCP
//! connections from the host were timing out, and one account with no open connection had 52
//! attempts in progress at once, each for the full connect timeout.
//!
//! [`SharedDialLayer`] is a reqwest connector layer that closes that gap for one client:
//!
//! - The first request with no pooled connection starts a dial. Requests that arrive while it is
//!   in progress wait for it instead of starting their own.
//! - A dial can hang while the next one would open at once, so the wait on it is short: when the
//!   newest dial is [`Timing::stagger`] old, one waiting request starts another beside it, up to
//!   [`MAX_DIALS`] at a time. Whichever opens first serves everyone.
//! - Each dial runs in a task of its own, with a whole connect timeout to itself. The request that
//!   started it may be cancelled without costing the others the progress already made.
//! - A dial opened and negotiated HTTP/2: one waiting request takes the connection into the pool,
//!   and the pool hands it to every other waiting request. One that is somehow still here
//!   [`Timing::handover`] later (the connection died at once, or the request that took it was
//!   cancelled) goes round again. hyper keeps the connect futures of requests it has already
//!   served, and they cannot be told apart from that one, so a burst may cost one spare handshake.
//! - A dial opened and is NOT HTTP/2: such a connection carries one request at a time, so sharing
//!   would queue requests behind each other. Every waiting request dials for itself, and the layer
//!   steps aside for the rest of this client's life.
//! - The last dial in progress failed: every waiting request gets that same error, because each
//!   would have dialled the same origin and met it too. A timeout is the exception: a request that
//!   joined late still has time of its own left, so it goes round again.
//!
//! A request can wait up to [`Timing::stagger`] longer than on a dial of its own, when the dial it
//! joined hangs. It never waits past the connect timeout: reqwest applies that outside every
//! connector layer, so it bounds the whole wait here, however many dials that spans.
//!
//! A layer serves ONE origin. The request type reqwest hands a connector layer is opaque, so two
//! origins on one client could not be told apart; the client behind `sharedUpstreamPool` reaches
//! both Anthropic and Codex and is therefore built without this layer.

use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll};
use std::time::Duration;

use hyper_util::client::legacy::connect::Connection;
use tokio::sync::oneshot;
use tokio::time::Instant;
use tower::{BoxError, Layer, Service, ServiceExt as _};

/// How long one connection attempt to an upstream may take, TCP and TLS together.
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// The most dials one client has in progress at once.
const MAX_DIALS: usize = 3;

/// The layer's clocks.
#[derive(Debug, Clone, Copy)]
pub struct Timing {
    /// What one dial gets. Give the client the same one.
    pub connect_timeout: Duration,
    /// How old the newest dial must be before another may start beside it.
    pub stagger: Duration,
    /// How long the pool gets to hand an opened HTTP/2 connection to the requests waiting for it.
    pub handover: Duration,
}

impl Timing {
    /// What the serving clients use. A healthy handshake takes 100-300 ms, so a dial that is two
    /// seconds old is already in trouble; the pool's hand-over is in-process and takes far less
    /// than a second.
    pub const SERVING: Self = Self {
        connect_timeout: CONNECT_TIMEOUT,
        stagger: Duration::from_secs(2),
        handover: Duration::from_secs(1),
    };
}

/// What a waiting request is told.
enum Outcome<C> {
    /// The connection itself. Exactly one waiting request gets it.
    Connection(C),
    /// An HTTP/2 connection opened and went to another request, which puts it in the pool.
    InThePool,
    /// The upstream does not multiplex: dial for yourself.
    DialYourself,
    /// The last dial in progress ran out of time. Dial again if you have time left.
    TimedOut,
    /// The last dial in progress failed for a reason every waiting request would have met.
    Failed(Arc<BoxError>),
}

struct Waiter<C> {
    tell: oneshot::Sender<Outcome<C>>,
    /// Whether this request can still start a dial. One that already has cannot: its connect
    /// request was used up, so it depends on a dial in progress.
    can_dial: bool,
}

struct Dials<C> {
    in_progress: usize,
    newest_started: Instant,
    waiting: Vec<Waiter<C>>,
}

struct Gate<C> {
    dials: Mutex<Dials<C>>,
    /// Set once the upstream opened a connection that is not HTTP/2.
    one_request_per_connection: AtomicBool,
}

/// One request's place in the wait.
struct Place<C> {
    told: oneshot::Receiver<Outcome<C>>,
    /// This request must start a dial now.
    dial: bool,
    /// When to ask for a place again, in case another dial is due by then.
    ask_again: Instant,
}

impl<C> Gate<C> {
    fn lock(&self) -> MutexGuard<'_, Dials<C>> {
        self.dials.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn join(&self, can_dial: bool, stagger: Duration) -> Place<C> {
        let (tell, told) = oneshot::channel();
        let now = Instant::now();
        let mut dials = self.lock();
        let due = dials.in_progress == 0
            || (dials.in_progress < MAX_DIALS && now >= dials.newest_started + stagger);
        let dial = can_dial && due;
        if dial {
            dials.in_progress += 1;
            dials.newest_started = now;
        }
        // A request that left, or came back for another place, is still listed under its old one.
        dials.waiting.retain(|waiter| !waiter.tell.is_closed());
        dials.waiting.push(Waiter {
            tell,
            can_dial: can_dial && !dial,
        });
        let ask_again = if dials.in_progress < MAX_DIALS {
            dials.newest_started + stagger
        } else {
            now + stagger
        };
        Place {
            told,
            dial,
            ask_again,
        }
    }

    /// Hand an opened connection to the requests waiting for one.
    fn opened(&self, connection: C)
    where
        C: Connection,
    {
        let multiplexes = connection.connected().is_negotiated_h2();
        if !multiplexes {
            self.one_request_per_connection
                .store(true, Ordering::Relaxed);
        }
        let mut waiting = {
            let mut dials = self.lock();
            dials.in_progress -= 1;
            std::mem::take(&mut dials.waiting)
        };
        // Those that cannot dial for themselves come first, in the order they arrived.
        waiting.sort_by_key(|waiter| waiter.can_dial);
        let mut waiting = waiting.into_iter();
        let mut unclaimed = Outcome::Connection(connection);
        for waiter in waiting.by_ref() {
            match waiter.tell.send(unclaimed) {
                Ok(()) => break,
                Err(returned) => unclaimed = returned,
            }
        }
        if multiplexes {
            tell_all(waiting, || Outcome::InThePool);
            return;
        }
        let (can_dial, dialled): (Vec<_>, Vec<_>) = waiting.partition(|waiter| waiter.can_dial);
        tell_all(can_dial, || Outcome::DialYourself);
        // Each of these has a dial of its own still in progress, or its failure to come.
        let mut dials = self.lock();
        if dials.in_progress > 0 {
            dials.waiting.extend(dialled);
        } else {
            drop(dials);
            tell_all(dialled, || Outcome::TimedOut);
        }
    }

    /// A dial ended without a connection. The requests waiting hear of it only when no other dial
    /// is left that may still serve them.
    fn failed(&self, outcome: impl Fn() -> Outcome<C>) {
        let waiting = {
            let mut dials = self.lock();
            dials.in_progress -= 1;
            if dials.in_progress > 0 {
                return;
            }
            std::mem::take(&mut dials.waiting)
        };
        tell_all(waiting, outcome);
    }
}

/// Tell every waiting request the same thing. One that has gone away is skipped.
fn tell_all<C>(waiting: impl IntoIterator<Item = Waiter<C>>, outcome: impl Fn() -> Outcome<C>) {
    for waiter in waiting {
        if waiter.tell.send(outcome()).is_err() {
            tracing::trace!("a request stopped waiting for the connection before it opened");
        }
    }
}

/// Ends the dial on every exit, so a dial task that panics or is dropped at shutdown does not count
/// as in progress for ever.
struct DialInProgress<C> {
    gate: Arc<Gate<C>>,
    ended: bool,
}

impl<C> Drop for DialInProgress<C> {
    fn drop(&mut self) {
        if !self.ended {
            let lost = Arc::new(BoxError::from("the connection attempt was abandoned"));
            self.gate.failed(|| Outcome::Failed(Arc::clone(&lost)));
        }
    }
}

/// See the module doc.
pub struct SharedDialLayer<C> {
    timing: Timing,
    gate: Arc<Gate<C>>,
}

impl<C> SharedDialLayer<C> {
    pub fn new(timing: Timing) -> Self {
        Self {
            timing,
            gate: Arc::new(Gate {
                dials: Mutex::new(Dials {
                    in_progress: 0,
                    newest_started: Instant::now(),
                    waiting: Vec::new(),
                }),
                one_request_per_connection: AtomicBool::new(false),
            }),
        }
    }
}

impl<C> Clone for SharedDialLayer<C> {
    fn clone(&self) -> Self {
        Self {
            timing: self.timing,
            gate: Arc::clone(&self.gate),
        }
    }
}

impl<S, C> Layer<S> for SharedDialLayer<C> {
    type Service = SharedDial<S, C>;

    fn layer(&self, inner: S) -> Self::Service {
        SharedDial {
            inner,
            timing: self.timing,
            gate: Arc::clone(&self.gate),
        }
    }
}

/// The connector [`SharedDialLayer`] wraps around reqwest's own.
pub struct SharedDial<S, C> {
    inner: S,
    timing: Timing,
    gate: Arc<Gate<C>>,
}

impl<S: Clone, C> Clone for SharedDial<S, C> {
    fn clone(&self) -> Self {
        Self {
            inner: self.inner.clone(),
            timing: self.timing,
            gate: Arc::clone(&self.gate),
        }
    }
}

/// The error every request waiting on a failed dial gets. The dial's own error is its `source`, so
/// a caller that walks the chain (`reqwest::Error::is_timeout`, the proxy's `is_offline_error`)
/// finds what it would have found on a dial of its own.
#[derive(Debug)]
struct SharedDialError(Arc<BoxError>);

impl fmt::Display for SharedDialError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("the connection attempt this request shared failed")
    }
}

impl std::error::Error for SharedDialError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        let dial: &(dyn std::error::Error + 'static) = &**self.0;
        Some(dial)
    }
}

/// Whether a failed dial ran out of time. The TCP connector applies the same timeout to itself, so
/// a blackholed route can end the dial from the inside as an `io::Error` of kind `TimedOut`.
fn ran_out_of_time(err: &(dyn std::error::Error + 'static)) -> bool {
    let mut frame = Some(err);
    while let Some(cause) = frame {
        if cause
            .downcast_ref::<std::io::Error>()
            .is_some_and(|io| io.kind() == std::io::ErrorKind::TimedOut)
        {
            return true;
        }
        frame = cause.source();
    }
    false
}

/// Dial once and tell the waiting requests how it went.
async fn run_dial<S, R, C>(
    inner: S,
    request: R,
    connect_timeout: Duration,
    mut dial: DialInProgress<C>,
) where
    S: Service<R, Response = C, Error = BoxError>,
    C: Connection,
{
    let dialled = tokio::time::timeout(connect_timeout, inner.oneshot(request)).await;
    dial.ended = true;
    match dialled {
        Ok(Ok(connection)) => dial.gate.opened(connection),
        Ok(Err(err)) if !ran_out_of_time(&*err) => {
            let err = Arc::new(err);
            dial.gate.failed(|| Outcome::Failed(Arc::clone(&err)));
        }
        Ok(Err(_)) | Err(_) => dial.gate.failed(|| Outcome::TimedOut),
    }
}

impl<S, R, C> Service<R> for SharedDial<S, C>
where
    S: Service<R, Response = C, Error = BoxError> + Clone + Send + 'static,
    S::Future: Send + 'static,
    R: Send + 'static,
    C: Connection + Send + 'static,
{
    type Response = C;
    type Error = BoxError;
    type Future = Pin<Box<dyn Future<Output = Result<C, BoxError>> + Send>>;

    fn poll_ready(&mut self, _cx: &mut Context<'_>) -> Poll<Result<(), BoxError>> {
        // Readiness is the inner connector's to report, and `oneshot` asks it on each dial.
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, request: R) -> Self::Future {
        let inner = self.inner.clone();
        let timing = self.timing;
        let gate = Arc::clone(&self.gate);
        Box::pin(async move {
            // `None` once this request has started a dial.
            let mut request = Some(request);
            let mut waited_for_the_pool = false;
            loop {
                if gate.one_request_per_connection.load(Ordering::Relaxed)
                    && let Some(request) = request.take()
                {
                    return inner.oneshot(request).await;
                }
                let Place {
                    mut told,
                    dial,
                    ask_again,
                } = gate.join(request.is_some(), timing.stagger);
                if dial && let Some(request) = request.take() {
                    let dial = DialInProgress {
                        gate: Arc::clone(&gate),
                        ended: false,
                    };
                    tokio::spawn(run_dial(
                        inner.clone(),
                        request,
                        timing.connect_timeout,
                        dial,
                    ));
                }
                let outcome = tokio::select! {
                    biased;
                    outcome = &mut told => outcome,
                    () = tokio::time::sleep_until(ask_again), if request.is_some() => {
                        // Closing first means a connection sent meanwhile is either read here or
                        // returned to its sender, never lost.
                        told.close();
                        match told.try_recv() {
                            Ok(outcome) => Ok(outcome),
                            Err(_) => continue,
                        }
                    }
                };
                match outcome {
                    Ok(Outcome::Connection(connection)) => return Ok(connection),
                    Ok(Outcome::Failed(err)) => return Err(Box::new(SharedDialError(err))),
                    Ok(Outcome::TimedOut) if request.is_none() => {
                        return Err(Box::new(std::io::Error::new(
                            std::io::ErrorKind::TimedOut,
                            "the connection attempt timed out",
                        )));
                    }
                    Ok(Outcome::DialYourself | Outcome::TimedOut) => {}
                    Ok(Outcome::InThePool) if waited_for_the_pool => {
                        // Twice over, this is a request the pool has long since served, and hyper
                        // is only letting its connect future run out. `connect_timeout` ends it.
                        std::future::pending::<()>().await;
                    }
                    Ok(Outcome::InThePool) => {
                        waited_for_the_pool = true;
                        tokio::time::sleep(timing.handover).await;
                    }
                    Err(_) => return Err("the connection attempt was abandoned".into()),
                }
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::AtomicUsize;

    use hyper_util::rt::{TokioExecutor, TokioIo};

    use super::*;

    /// How long the test upstream holds a new connection before it answers the TLS handshake: long
    /// enough that every request of a burst arrives while the first dial is still in progress.
    const HANDSHAKE_DELAY: Duration = Duration::from_millis(300);

    /// Clocks for a test that counts dials: no second dial and no spare one inside the test.
    const ONE_DIAL: Timing = Timing {
        connect_timeout: CONNECT_TIMEOUT,
        stagger: Duration::from_mins(1),
        handover: Duration::from_mins(1),
    };

    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Upstream {
        Http2,
        Http1,
        /// Accepts the TCP connection, then hangs up before TLS.
        HangsUp,
    }

    /// A TLS upstream on loopback, and how many connections it has accepted.
    async fn upstream(kind: Upstream) -> (reqwest::ClientBuilder, String, Arc<AtomicUsize>) {
        let generated = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let cert = generated.cert.der().to_vec();
        let key = rustls::pki_types::PrivateKeyDer::try_from(generated.signing_key.serialize_der())
            .unwrap();
        let mut config =
            rustls::ServerConfig::builder_with_provider(crate::base::http_client::ring_provider())
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_no_client_auth()
                .with_single_cert(vec![cert.clone().into()], key)
                .unwrap();
        if kind == Upstream::Http2 {
            config.alpn_protocols = vec![b"h2".to_vec()];
        }
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let accepted = Arc::new(AtomicUsize::new(0));
        let count = Arc::clone(&accepted);
        tokio::spawn(async move {
            loop {
                let (stream, _) = listener.accept().await.unwrap();
                count.fetch_add(1, Ordering::SeqCst);
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(HANDSHAKE_DELAY).await;
                    if kind == Upstream::HangsUp {
                        return;
                    }
                    // A client that gave up during the delay fails its handshake.
                    let Ok(tls) = acceptor.accept(stream).await else {
                        return;
                    };
                    let answer = hyper::service::service_fn(
                        |_request: hyper::Request<hyper::body::Incoming>| async {
                            tokio::time::sleep(Duration::from_millis(50)).await;
                            Ok::<_, std::convert::Infallible>(hyper::Response::new(String::new()))
                        },
                    );
                    if let Err(err) =
                        hyper_util::server::conn::auto::Builder::new(TokioExecutor::new())
                            .serve_connection(TokioIo::new(tls), answer)
                            .await
                    {
                        tracing::debug!(error = %err, "test upstream connection ended");
                    }
                });
            }
        });
        let client = crate::base::http_client::builder()
            .no_proxy()
            .resolve("localhost", addr)
            .add_root_certificate(reqwest::Certificate::from_der(&cert).unwrap())
            .connect_timeout(CONNECT_TIMEOUT);
        (
            client,
            format!("https://localhost:{}/", addr.port()),
            accepted,
        )
    }

    async fn burst(
        client: &reqwest::Client,
        url: &str,
        requests: usize,
    ) -> Vec<reqwest::Result<reqwest::Response>> {
        futures::future::join_all((0..requests).map(|_| client.get(url).send())).await
    }

    /// The bug: with no connection open, every request of a burst opened its own. The control is
    /// the same burst on the same upstream without the layer.
    #[tokio::test]
    async fn a_burst_with_no_open_connection_opens_one() {
        let (client, url, accepted) = upstream(Upstream::Http2).await;
        let client = client
            .connector_layer(SharedDialLayer::new(ONE_DIAL))
            .build()
            .unwrap();
        for answer in burst(&client, &url, 20).await {
            assert_eq!(answer.unwrap().version(), reqwest::Version::HTTP_2);
        }
        assert_eq!(accepted.load(Ordering::SeqCst), 1);

        let (client, url, accepted) = upstream(Upstream::Http2).await;
        let client = client.build().unwrap();
        for answer in burst(&client, &url, 20).await {
            answer.unwrap();
        }
        assert!(
            accepted.load(Ordering::SeqCst) > 1,
            "control: without the layer the burst must open several, or this proves nothing"
        );
    }

    /// Every request waiting on a dial that fails gets the failure, still recognisable as a
    /// connect failure, and the next request is free to dial again.
    #[tokio::test]
    async fn a_failed_dial_fails_every_request_waiting_on_it_and_the_next_dials_again() {
        let (client, url, accepted) = upstream(Upstream::HangsUp).await;
        let client = client
            .connector_layer(SharedDialLayer::new(ONE_DIAL))
            .build()
            .unwrap();
        for answer in burst(&client, &url, 20).await {
            let err = answer.expect_err("the upstream hangs up before TLS");
            assert!(err.is_connect(), "{err:?}");
        }
        assert_eq!(accepted.load(Ordering::SeqCst), 1);

        client.get(&url).send().await.expect_err("hangs up again");
        assert_eq!(accepted.load(Ordering::SeqCst), 2);
    }

    /// The request that started the dial is cancelled; the one waiting on it is still served by
    /// that same dial.
    #[tokio::test]
    async fn cancelling_the_request_that_dialled_leaves_the_dial_to_the_others() {
        let (client, url, accepted) = upstream(Upstream::Http2).await;
        let client = client
            .connector_layer(SharedDialLayer::new(ONE_DIAL))
            .build()
            .unwrap();
        let first = tokio::spawn(client.get(&url).send());
        while accepted.load(Ordering::SeqCst) == 0 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let second = tokio::spawn(client.get(&url).send());
        tokio::time::sleep(HANDSHAKE_DELAY / 6).await;
        first.abort();
        assert!(second.await.unwrap().unwrap().status().is_success());
        assert_eq!(accepted.load(Ordering::SeqCst), 1);
    }

    /// An HTTP/1.1 connection carries one request at a time, so a burst must not queue on one.
    #[tokio::test]
    async fn an_http1_upstream_still_gets_a_connection_per_concurrent_request() {
        let (client, url, accepted) = upstream(Upstream::Http1).await;
        let client = client
            .connector_layer(SharedDialLayer::new(ONE_DIAL))
            .build()
            .unwrap();
        for answer in burst(&client, &url, 5).await {
            assert_eq!(answer.unwrap().version(), reqwest::Version::HTTP_11);
        }
        assert_eq!(accepted.load(Ordering::SeqCst), 5);
    }

    /// A stand-in for an opened HTTP/2 connection.
    struct Opened;

    impl Connection for Opened {
        fn connected(&self) -> hyper_util::client::legacy::connect::Connected {
            hyper_util::client::legacy::connect::Connected::new().negotiated_h2()
        }
    }

    /// A connector whose first `hung` dials never answer and whose later ones open at once, and
    /// how many dials it has seen.
    fn hangs_first(
        hung: usize,
        timing: Timing,
    ) -> (
        tower::util::BoxCloneSyncService<(), Opened, BoxError>,
        Arc<AtomicUsize>,
    ) {
        let dials = Arc::new(AtomicUsize::new(0));
        let count = Arc::clone(&dials);
        let connector = tower::service_fn(move |()| {
            let dial = count.fetch_add(1, Ordering::SeqCst);
            async move {
                if dial < hung {
                    std::future::pending::<()>().await;
                }
                Ok::<_, BoxError>(Opened)
            }
        });
        let shared = SharedDialLayer::new(timing).layer(connector);
        (tower::util::BoxCloneSyncService::new(shared), dials)
    }

    async fn until_dialled(dials: &AtomicUsize) {
        while dials.load(Ordering::SeqCst) == 0 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }

    /// The first dial hangs until it times out. The request that started it times out with it, and
    /// one that joined late is served by a second dial instead of failing on the first one's clock.
    #[tokio::test]
    async fn a_request_that_joined_a_hung_dial_late_outlives_it() {
        let (shared, dials) = hangs_first(
            1,
            Timing {
                connect_timeout: Duration::from_millis(300),
                ..ONE_DIAL
            },
        );
        let first = tokio::spawn(shared.clone().oneshot(()));
        until_dialled(&dials).await;
        let late = tokio::spawn(shared.oneshot(()));

        let err = first.await.unwrap().err().expect("its dial hung");
        assert!(ran_out_of_time(&*err), "{err:?}");
        assert!(late.await.unwrap().is_ok());
        assert_eq!(dials.load(Ordering::SeqCst), 2);
    }

    /// One stuck dial must not hold the account for its whole timeout: another starts beside it.
    #[tokio::test]
    async fn a_hung_dial_is_joined_by_another_after_the_stagger() {
        let (shared, dials) = hangs_first(
            1,
            Timing {
                stagger: Duration::from_millis(100),
                ..ONE_DIAL
            },
        );
        let first = tokio::spawn(shared.clone().oneshot(()));
        until_dialled(&dials).await;
        let started = Instant::now();
        let second = tokio::spawn(shared.oneshot(()));
        // The second dial's connection goes to whichever request can no longer dial.
        assert!(first.await.unwrap().is_ok());
        assert!(
            started.elapsed() < CONNECT_TIMEOUT / 2,
            "served by the second dial, not by the first one timing out"
        );
        second.abort();
        assert_eq!(dials.load(Ordering::SeqCst), 2);
    }

    /// However many requests wait, and however long, only [`MAX_DIALS`] are in progress.
    #[tokio::test]
    async fn dials_in_progress_are_capped() {
        let (shared, dials) = hangs_first(
            usize::MAX,
            Timing {
                stagger: Duration::from_millis(20),
                ..ONE_DIAL
            },
        );
        let waiting: Vec<_> = (0..20)
            .map(|_| tokio::spawn(shared.clone().oneshot(())))
            .collect();
        tokio::time::sleep(Duration::from_millis(500)).await;
        assert_eq!(dials.load(Ordering::SeqCst), MAX_DIALS);
        for request in waiting {
            request.abort();
        }
    }

    /// The connection opened and went to the first request, and never reached the pool. The
    /// second, told to expect it there, dials for itself instead of waiting out its timeout.
    #[tokio::test]
    async fn a_request_the_pool_never_serves_dials_again() {
        let dials = Arc::new(AtomicUsize::new(0));
        let count = Arc::clone(&dials);
        let connector = tower::service_fn(move |()| {
            count.fetch_add(1, Ordering::SeqCst);
            async {
                tokio::time::sleep(Duration::from_millis(100)).await;
                Ok::<_, BoxError>(Opened)
            }
        });
        let shared = SharedDialLayer::new(Timing {
            handover: Duration::from_millis(50),
            ..ONE_DIAL
        })
        .layer(connector);
        let first = tokio::spawn(shared.clone().oneshot(()));
        until_dialled(&dials).await;
        let second = tokio::spawn(shared.oneshot(()));

        assert!(first.await.unwrap().is_ok());
        let second = tokio::time::timeout(CONNECT_TIMEOUT / 2, second).await;
        assert!(second.expect("not stranded").unwrap().is_ok());
        assert_eq!(dials.load(Ordering::SeqCst), 2);
    }
}

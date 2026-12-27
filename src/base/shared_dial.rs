//! One connection attempt at a time for a client whose upstream speaks HTTP/2.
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
//! - The dial runs in a task of its own, with a whole connect timeout to itself. The request
//!   that started it may be cancelled, or run out of its own time, without costing the others the
//!   progress already made.
//! - It opened and negotiated HTTP/2: one waiting request takes the connection into the pool, and
//!   the pool hands it to every other waiting request.
//! - It opened and is NOT HTTP/2: such a connection carries one request at a time, so sharing would
//!   queue requests behind each other. Every waiting request dials for itself, and the layer steps
//!   aside for the rest of this client's life.
//! - It failed: every waiting request gets that same error, because each would have dialled the
//!   same origin and met it too. A timeout is the exception: a request that joined late still has
//!   time of its own left, so it goes round again and shares the next dial.
//!
//! No request waits longer than before: reqwest applies `connect_timeout` outside every connector
//! layer, so it bounds the whole wait here, however many dials that spans.
//!
//! A layer serves ONE origin. The request type reqwest hands a connector layer is opaque, so two
//! origins on one client could not be told apart; the client behind `sharedUpstreamPool` reaches
//! both Anthropic and Codex and is therefore built without this layer.

use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::task::{Context, Poll};
use std::time::Duration;

use hyper_util::client::legacy::connect::Connection;
use tokio::sync::oneshot;
use tower::{BoxError, Layer, Service, ServiceExt as _};

/// How long one connection attempt to an upstream may take, TCP and TLS together.
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// What a waiting request is told when the dial it waited on ends.
enum Outcome<C> {
    /// The connection itself. Exactly one waiting request gets it.
    Connection(C),
    /// The upstream does not multiplex: dial for yourself.
    DialYourself,
    /// The dial ran out of time. Dial again if you have time left.
    TimedOut,
    /// The dial failed for a reason every waiting request would have met.
    Failed(Arc<BoxError>),
}

/// The requests waiting on one dial.
type Waiting<C> = Vec<oneshot::Sender<Outcome<C>>>;

struct Gate<C> {
    /// `Some` while a dial is in progress.
    dial: Mutex<Option<Waiting<C>>>,
    /// Set once the upstream opened a connection that is not HTTP/2.
    one_request_per_connection: AtomicBool,
}

impl<C> Gate<C> {
    /// Wait for the dial in progress. The second value is `true` when there was none, and the
    /// caller must start it.
    fn join(&self) -> (oneshot::Receiver<Outcome<C>>, bool) {
        let (tell, told) = oneshot::channel();
        let mut dial = self.dial.lock().unwrap_or_else(PoisonError::into_inner);
        let start = dial.is_none();
        dial.get_or_insert_default().push(tell);
        drop(dial);
        (told, start)
    }

    fn take_waiting(&self) -> Waiting<C> {
        self.dial
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
            .unwrap_or_default()
    }
}

/// Ends the dial on every exit, so a dial task that panics or is dropped at shutdown cannot leave
/// the gate shut: its waiting requests fail and the next request starts a new dial.
struct DialInProgress<C> {
    gate: Arc<Gate<C>>,
    ended: bool,
}

impl<C> DialInProgress<C> {
    /// Open the gate and hand over the requests that were waiting.
    fn end(mut self) -> Waiting<C> {
        self.ended = true;
        self.gate.take_waiting()
    }
}

impl<C> Drop for DialInProgress<C> {
    fn drop(&mut self) {
        if !self.ended {
            let lost = Arc::new(BoxError::from("the connection attempt was abandoned"));
            tell_all(self.gate.take_waiting(), || {
                Outcome::Failed(Arc::clone(&lost))
            });
        }
    }
}

/// Tell every waiting request the same thing. One that has gone away is skipped.
fn tell_all<C>(waiting: Waiting<C>, outcome: impl Fn() -> Outcome<C>) {
    for tell in waiting {
        if tell.send(outcome()).is_err() {
            tracing::trace!("a request stopped waiting for the connection before it opened");
        }
    }
}

/// See the module doc.
pub struct SharedDialLayer<C> {
    connect_timeout: Duration,
    gate: Arc<Gate<C>>,
}

impl<C> SharedDialLayer<C> {
    /// `connect_timeout` is what one dial gets. Give the client the same one, so that a request
    /// waits here no longer than it would on a dial of its own.
    pub fn new(connect_timeout: Duration) -> Self {
        Self {
            connect_timeout,
            gate: Arc::new(Gate {
                dial: Mutex::new(None),
                one_request_per_connection: AtomicBool::new(false),
            }),
        }
    }
}

impl<C> Clone for SharedDialLayer<C> {
    fn clone(&self) -> Self {
        Self {
            connect_timeout: self.connect_timeout,
            gate: Arc::clone(&self.gate),
        }
    }
}

impl<S, C> Layer<S> for SharedDialLayer<C> {
    type Service = SharedDial<S, C>;

    fn layer(&self, inner: S) -> Self::Service {
        SharedDial {
            inner,
            connect_timeout: self.connect_timeout,
            gate: Arc::clone(&self.gate),
        }
    }
}

/// The connector [`SharedDialLayer`] wraps around reqwest's own.
pub struct SharedDial<S, C> {
    inner: S,
    connect_timeout: Duration,
    gate: Arc<Gate<C>>,
}

impl<S: Clone, C> Clone for SharedDial<S, C> {
    fn clone(&self) -> Self {
        Self {
            inner: self.inner.clone(),
            connect_timeout: self.connect_timeout,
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

/// Dial once and tell every request in `dial` how it went.
async fn run_dial<S, R, C>(inner: S, request: R, connect_timeout: Duration, dial: DialInProgress<C>)
where
    S: Service<R, Response = C, Error = BoxError>,
    C: Connection,
{
    match tokio::time::timeout(connect_timeout, inner.oneshot(request)).await {
        Ok(Ok(connection)) => {
            let shared = connection.connected().is_negotiated_h2();
            if !shared {
                dial.gate
                    .one_request_per_connection
                    .store(true, Ordering::Relaxed);
            }
            let mut waiting = dial.end().into_iter();
            // The first request still there takes the connection.
            let mut unclaimed = Outcome::Connection(connection);
            for tell in waiting.by_ref() {
                match tell.send(unclaimed) {
                    Ok(()) => break,
                    Err(returned) => unclaimed = returned,
                }
            }
            // The rest of an HTTP/2 upstream's requests are told nothing: the pool hands them the
            // connection as soon as the request that took it has put it there.
            if !shared {
                tell_all(waiting.collect(), || Outcome::DialYourself);
            }
        }
        Ok(Err(err)) if !ran_out_of_time(&*err) => {
            let err = Arc::new(err);
            tell_all(dial.end(), || Outcome::Failed(Arc::clone(&err)));
        }
        Ok(Err(_)) | Err(_) => tell_all(dial.end(), || Outcome::TimedOut),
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
        let connect_timeout = self.connect_timeout;
        let gate = Arc::clone(&self.gate);
        Box::pin(async move {
            loop {
                if gate.one_request_per_connection.load(Ordering::Relaxed) {
                    return inner.oneshot(request).await;
                }
                let (told, start) = gate.join();
                if start {
                    let dial = DialInProgress {
                        gate: Arc::clone(&gate),
                        ended: false,
                    };
                    tokio::spawn(run_dial(inner, request, connect_timeout, dial));
                    return match told.await {
                        Ok(Outcome::Connection(connection)) => Ok(connection),
                        Ok(Outcome::Failed(err)) => Err(Box::new(SharedDialError(err))),
                        // This request has waited as long as its dial did, so its time is up too.
                        Ok(Outcome::TimedOut) => Err(Box::new(std::io::Error::new(
                            std::io::ErrorKind::TimedOut,
                            "the connection attempt timed out",
                        ))),
                        Ok(Outcome::DialYourself) | Err(_) => {
                            Err("the connection attempt went to another request".into())
                        }
                    };
                }
                match told.await {
                    Ok(Outcome::Connection(connection)) => return Ok(connection),
                    Ok(Outcome::Failed(err)) => return Err(Box::new(SharedDialError(err))),
                    Ok(Outcome::DialYourself | Outcome::TimedOut) => {}
                    // HTTP/2: this request is about to be served by the pool, which drops this
                    // future or lets it run out. `connect_timeout` ends it either way.
                    Err(_) => std::future::pending::<()>().await,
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
            .connector_layer(SharedDialLayer::new(CONNECT_TIMEOUT))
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
            .connector_layer(SharedDialLayer::new(CONNECT_TIMEOUT))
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
            .connector_layer(SharedDialLayer::new(CONNECT_TIMEOUT))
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
            .connector_layer(SharedDialLayer::new(CONNECT_TIMEOUT))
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

    /// The first dial hangs. The request that started it times out with it, and one that joined
    /// late is served by a second dial instead of failing on the first one's clock.
    #[tokio::test]
    async fn a_request_that_joined_a_hung_dial_late_gets_a_dial_of_its_own() {
        let dials = Arc::new(AtomicUsize::new(0));
        let count = Arc::clone(&dials);
        let connector = tower::service_fn(move |()| {
            let dial = count.fetch_add(1, Ordering::SeqCst);
            async move {
                if dial == 0 {
                    std::future::pending::<()>().await;
                }
                Ok::<_, BoxError>(Opened)
            }
        });
        let shared = SharedDialLayer::new(Duration::from_millis(300)).layer(connector);

        let first = tokio::spawn(shared.clone().oneshot(()));
        while dials.load(Ordering::SeqCst) == 0 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let late = tokio::spawn(shared.oneshot(()));

        let err = first.await.unwrap().err().expect("its dial hung");
        assert!(ran_out_of_time(&*err), "{err:?}");
        assert!(late.await.unwrap().is_ok());
        assert_eq!(dials.load(Ordering::SeqCst), 2);
    }
}

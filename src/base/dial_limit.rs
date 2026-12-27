//! At most a few connection attempts at once per client, instead of one per waiting request.
//!
//! hyper's pool opens a connection per waiting request until one of them is up and has been seen
//! to negotiate HTTP/2: it only shares an attempt when the client is told up front that the server
//! speaks nothing else (`http2_prior_knowledge`), which tcr cannot promise for a configured
//! `upstream`. On a healthy network that costs a few spare handshakes. On 2026-12-27 new TCP
//! connections from the host were timing out, and one account with no open connection had 52
//! attempts in progress at once, each for the full connect timeout.
//!
//! [`DialLimitLayer`] is a reqwest connector layer that lets [`MAX_DIALS`] through at a time. The
//! rest wait, and the pool serves all of them as soon as one HTTP/2 connection opens. Every
//! request still makes its own attempt and gets its own error, so nothing depends on what became
//! of another request's attempt: a hung one takes one place out of three, a cancelled one gives
//! its place back, and a refused or unresolvable upstream is reported as itself.
//!
//! - hyper finishes the connect future of a request the pool has already served in a task of its
//!   own, "so as to not waste the socket". One still waiting here has no socket to waste, so it is
//!   recognised by its task having changed and ends without dialling. The other side of that: a
//!   request on one of these clients must be awaited in the task that first polled it.
//! - An upstream that does not speak HTTP/2 carries one request per connection, so its waiting
//!   requests need a connection each. The first such connection lifts the limit for good.
//!
//! A request that is still waiting when the connect timeout ends fails as a connect timeout:
//! reqwest applies that outside every connector layer.
//!
//! A layer serves ONE origin. With two behind it, attempts hung on one would hold up the other, so
//! the client behind `sharedUpstreamPool`, which reaches both Anthropic and Codex, is built
//! without it.

use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;

use hyper_util::client::legacy::connect::Connection;
use tokio::sync::Semaphore;
use tower::{BoxError, Layer, Service, ServiceExt as _};

/// How long one connection attempt to an upstream may take, TCP and TLS together.
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// The most connection attempts one client has in progress at once. More than one, so that a
/// single hung attempt does not hold up the account.
pub const MAX_DIALS: usize = 3;

/// How long an attempt that opened an HTTP/2 connection keeps its place. The pool gets the
/// connection just after the connector returns it; giving the place up at once would let a waiting
/// request dial in between.
const HANDOVER: Duration = Duration::from_millis(250);

/// See the module doc.
#[derive(Clone)]
pub struct DialLimitLayer {
    /// Closed once the upstream turns out not to speak HTTP/2: no limit from then on.
    places: Arc<Semaphore>,
}

impl DialLimitLayer {
    pub fn new(at_once: usize) -> Self {
        Self {
            places: Arc::new(Semaphore::new(at_once)),
        }
    }
}

impl<S> Layer<S> for DialLimitLayer {
    type Service = DialLimit<S>;

    fn layer(&self, inner: S) -> Self::Service {
        DialLimit {
            inner,
            places: Arc::clone(&self.places),
        }
    }
}

/// The connector [`DialLimitLayer`] wraps around reqwest's own.
#[derive(Clone)]
pub struct DialLimit<S> {
    inner: S,
    places: Arc<Semaphore>,
}

impl<S, R> Service<R> for DialLimit<S>
where
    S: Service<R, Error = BoxError> + Clone + Send + 'static,
    S::Response: Connection + Send + 'static,
    S::Future: Send + 'static,
    R: Send + 'static,
{
    type Response = S::Response;
    type Error = BoxError;
    type Future = Pin<Box<dyn Future<Output = Result<S::Response, BoxError>> + Send>>;

    fn poll_ready(&mut self, _cx: &mut Context<'_>) -> Poll<Result<(), BoxError>> {
        // Readiness is the inner connector's to report, and `oneshot` asks it on each dial.
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, request: R) -> Self::Future {
        let inner = self.inner.clone();
        let places = Arc::clone(&self.places);
        Box::pin(async move {
            let asked_in = tokio::task::try_id();
            // An error means the limit was lifted.
            let place = Arc::clone(&places).acquire_owned().await.ok();
            if tokio::task::try_id() != asked_in {
                return Err("another connection already served this request".into());
            }
            let connection = inner.oneshot(request).await?;
            if !connection.connected().is_negotiated_h2() {
                places.close();
            } else if let Some(place) = place {
                tokio::spawn(async move {
                    tokio::time::sleep(HANDOVER).await;
                    drop(place);
                });
            }
            Ok(connection)
        })
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use hyper_util::rt::{TokioExecutor, TokioIo};

    use super::*;

    /// How long the test upstream holds a new connection before it answers the TLS handshake: long
    /// enough that every request of a burst arrives while the first dials are still in progress.
    const HANDSHAKE_DELAY: Duration = Duration::from_millis(300);

    /// How long the test upstream takes to answer a request.
    const ANSWER_DELAY: Duration = Duration::from_millis(200);

    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Upstream {
        Http2,
        Http1,
        /// Accepts the TCP connection, then hangs up before TLS.
        HangsUp,
        /// HTTP/2, except that the first this many connections never get a TLS answer.
        Hangs(usize),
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
        if kind != Upstream::Http1 {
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
                let nth = count.fetch_add(1, Ordering::SeqCst);
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(HANDSHAKE_DELAY).await;
                    match kind {
                        Upstream::HangsUp => return,
                        Upstream::Hangs(first) if nth < first => {
                            std::future::pending::<()>().await;
                        }
                        Upstream::Http2 | Upstream::Http1 | Upstream::Hangs(_) => {}
                    }
                    // A client that gave up during the delay fails its handshake.
                    let Ok(tls) = acceptor.accept(stream).await else {
                        return;
                    };
                    let answer = hyper::service::service_fn(
                        |_request: hyper::Request<hyper::body::Incoming>| async {
                            tokio::time::sleep(ANSWER_DELAY).await;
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

    fn limited(client: reqwest::ClientBuilder) -> reqwest::Client {
        client
            .connector_layer(DialLimitLayer::new(MAX_DIALS))
            .build()
            .unwrap()
    }

    async fn until_accepted(accepted: &AtomicUsize, connections: usize) {
        while accepted.load(Ordering::SeqCst) < connections {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }

    /// The bug: with no connection open, every request of a burst opened its own. The control is
    /// the same burst on the same upstream without the layer.
    #[tokio::test]
    async fn a_burst_with_no_open_connection_opens_a_few() {
        let (client, url, accepted) = upstream(Upstream::Http2).await;
        let client = limited(client);
        for answer in burst(&client, &url, 20).await {
            assert_eq!(answer.unwrap().version(), reqwest::Version::HTTP_2);
        }
        // Long enough for the requests that were still waiting to get their turn: the pool has
        // served them, so they must not dial now.
        tokio::time::sleep(HANDOVER + HANDSHAKE_DELAY).await;
        assert_eq!(accepted.load(Ordering::SeqCst), MAX_DIALS);

        let (client, url, accepted) = upstream(Upstream::Http2).await;
        let client = client.build().unwrap();
        for answer in burst(&client, &url, 20).await {
            answer.unwrap();
        }
        assert!(
            accepted.load(Ordering::SeqCst) > MAX_DIALS,
            "control: without the layer the burst must open more, or this proves nothing"
        );
    }

    /// One attempt that hangs must not hold up the account: the next request dials beside it, and
    /// its connection serves the first one too.
    #[tokio::test]
    async fn a_hung_dial_does_not_hold_up_the_next_request() {
        let (client, url, accepted) = upstream(Upstream::Hangs(1)).await;
        let client = limited(client);
        let first = tokio::spawn(client.get(&url).send());
        until_accepted(&accepted, 1).await;
        let answers = tokio::time::timeout(CONNECT_TIMEOUT / 2, async {
            (client.get(&url).send().await, first.await.unwrap())
        })
        .await
        .expect("served by the second dial, not after the first one timed out");
        assert!(answers.0.unwrap().status().is_success());
        assert!(answers.1.unwrap().status().is_success());
        assert_eq!(accepted.load(Ordering::SeqCst), 2);
    }

    /// Only [`MAX_DIALS`] hung attempts at a time, and cancelling them makes room again.
    #[tokio::test]
    async fn hung_dials_are_capped_and_cancelling_them_frees_their_places() {
        let (client, url, accepted) = upstream(Upstream::Hangs(MAX_DIALS)).await;
        let client = limited(client);
        let hung: Vec<_> = (0..20)
            .map(|_| tokio::spawn(client.get(&url).send()))
            .collect();
        until_accepted(&accepted, MAX_DIALS).await;
        tokio::time::sleep(HANDSHAKE_DELAY).await;
        assert_eq!(accepted.load(Ordering::SeqCst), MAX_DIALS);

        // Last first, so that no waiting request takes a place on its way out.
        for request in hung.iter().rev() {
            request.abort();
        }
        let answer = tokio::time::timeout(CONNECT_TIMEOUT / 2, client.get(&url).send()).await;
        assert!(
            answer
                .expect("a place is free")
                .unwrap()
                .status()
                .is_success()
        );
    }

    /// A failed attempt gives its place to the next request, and each request reports its own
    /// failure, still recognisable as a connect failure.
    #[tokio::test]
    async fn every_request_gets_its_own_attempt_when_attempts_fail() {
        let (client, url, accepted) = upstream(Upstream::HangsUp).await;
        let client = limited(client);
        for answer in burst(&client, &url, MAX_DIALS * 2).await {
            let err = answer.expect_err("the upstream hangs up before TLS");
            assert!(err.is_connect(), "{err:?}");
            assert!(!err.is_timeout(), "{err:?}");
        }
        assert_eq!(accepted.load(Ordering::SeqCst), MAX_DIALS * 2);
    }

    /// An HTTP/1.1 connection carries one request at a time, so a burst must not queue on a few.
    #[tokio::test]
    async fn an_http1_upstream_still_gets_a_connection_per_concurrent_request() {
        let (client, url, accepted) = upstream(Upstream::Http1).await;
        let client = limited(client);
        for answer in burst(&client, &url, MAX_DIALS * 2).await {
            assert_eq!(answer.unwrap().version(), reqwest::Version::HTTP_11);
        }
        assert_eq!(accepted.load(Ordering::SeqCst), MAX_DIALS * 2);
    }
}

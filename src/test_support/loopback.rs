//! Loopback helpers every test reaches for: a client that never goes through an ambient proxy,
//! and a port nothing is listening on.

use std::time::Duration;

/// The port the live proxy serves on, on the machine these tests were written on. A helper here
/// never hands it out, so a test cannot talk to that proxy by accident.
const LIVE_PROXY_PORT: u16 = 3456;

/// A `reqwest` builder that ignores `HTTP_PROXY` and friends, so a loopback request reaches the
/// loopback server and not whatever proxy the shell exports. Add what a test needs (a timeout,
/// a root certificate, a proxy of its own) before `build`.
pub fn client_builder() -> reqwest::ClientBuilder {
    crate::base::http_client::builder().no_proxy()
}

/// [`client_builder`], built. One per test, not one per binary: a `reqwest::Client` keeps its
/// pooled connections on the runtime that opened them, and each `#[tokio::test]` has its own
/// runtime, so a client shared across tests hands the next test a connection whose runtime is
/// gone.
pub fn client() -> reqwest::Client {
    client_builder().build().expect("build a loopback client")
}

/// [`client_builder`] with a whole-request `timeout`, built.
pub fn client_with_timeout(timeout: Duration) -> reqwest::Client {
    client_builder()
        .timeout(timeout)
        .build()
        .expect("build a loopback client")
}

/// A listener on an ephemeral loopback port, and that port. Hand the listener to whatever
/// serves on it, so no port is ever found free and then bound a second time.
pub async fn listener() -> (tokio::net::TcpListener, u16) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind a loopback listener");
    let port = listener.local_addr().expect("listener address").port();
    (listener, port)
}

/// A loopback port nothing is listening on: the kernel hands one out, and it is released.
///
/// For a test that needs a REFUSED connection, or a port number to write into a config that a
/// `tcr` child then binds itself. A listener bound in this process cannot be handed to a child,
/// so the second case keeps the small race of a port released and claimed again; a test that
/// can hold a listener should bind `127.0.0.1:0` and keep it.
///
/// A draw of the live proxy's port is drawn again, not failed. On a developer Mac a live tcr
/// holds 3456, so the OS never offers it; on a Linux runner the port is free and gets drawn
/// now and then, and an assert here made a different test fail on each of two consecutive CI
/// runs of one commit (measured 2026-08-14, when `cli.rs` had its own copy of this helper).
/// Bounded: an OS that somehow offers only 3456 fails with a reason rather than hanging.
pub fn unused_port() -> u16 {
    for _ in 0..64 {
        let listener =
            std::net::TcpListener::bind("127.0.0.1:0").expect("bind a scratch loopback port");
        let port = listener.local_addr().expect("scratch port address").port();
        if port != LIVE_PROXY_PORT {
            return port;
        }
    }
    panic!("could not draw an ephemeral port other than {LIVE_PROXY_PORT} in 64 attempts");
}

/// A loopback HTTP/1.1 server that answers every bodiless request (a GET) with `200` and `body`
/// as JSON, keeps each connection open for the next request, and counts the connections it
/// accepted. Returns its `http://127.0.0.1:<port>` base and that count.
///
/// For a test that two reads share one pooled connection: a client built per read opens a
/// connection per read, and the count says which one the code under test did.
pub async fn keep_alive_json(
    body: &'static str,
) -> (String, std::sync::Arc<std::sync::atomic::AtomicUsize>) {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

    let (listener, port) = listener().await;
    let accepted = std::sync::Arc::new(AtomicUsize::new(0));
    let counter = std::sync::Arc::clone(&accepted);
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            counter.fetch_add(1, Ordering::SeqCst);
            tokio::spawn(async move {
                let reply = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{body}",
                    body.len()
                );
                let mut head = Vec::new();
                let mut buf = [0u8; 4096];
                loop {
                    let Ok(n) = stream.read(&mut buf).await else {
                        return;
                    };
                    if n == 0 {
                        return;
                    }
                    head.extend_from_slice(&buf[..n]);
                    while let Some(end) = head.windows(4).position(|w| w == b"\r\n\r\n") {
                        head.drain(..end + 4);
                        if stream.write_all(reply.as_bytes()).await.is_err() {
                            return;
                        }
                    }
                }
            });
        }
    });
    (format!("http://127.0.0.1:{port}"), accepted)
}

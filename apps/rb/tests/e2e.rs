//! End-to-end: real server on an ephemeral port, real client, real TLS. One test binary for the
//! whole suite (each `tests/*.rs` file links its own binary, so they're kept together).

use rb_client::{ClientOptions, HttpClient};
use rb_core::paginator::Page;
use rb_server::{AppState, Config, ServeOptions, User};
use serde_json::Value;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::net::TcpListener;
use tokio::sync::oneshot;

struct Server {
    addr: SocketAddr,
    state: AppState,
    stop: Option<oneshot::Sender<()>>,
    task: tokio::task::JoinHandle<std::io::Result<()>>,
}

impl Server {
    async fn start(tls: Option<Arc<rb_tls::rustls::ServerConfig>>) -> Server {
        let state = AppState::new(Config::default());
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr");
        let (stop, rx) = oneshot::channel::<()>();
        let app = rb_server::router(state.clone());
        let opts = ServeOptions { tls, shutdown_timeout: Duration::from_secs(2), ..Default::default() };
        let task = tokio::spawn(rb_server::serve(listener, app, opts, async {
            let _ = rx.await;
        }));
        Server { addr, state, stop: Some(stop), task }
    }

    fn url(&self, scheme: &str, path: &str) -> String {
        format!("{scheme}://{}{path}", self.addr)
    }

    async fn shutdown(mut self) {
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(());
        }
        let r = tokio::time::timeout(Duration::from_secs(5), self.task).await;
        assert!(matches!(r, Ok(Ok(Ok(())))), "server shut down cleanly: {r:?}");
    }
}

fn client(opts: ClientOptions) -> HttpClient {
    HttpClient::new(opts).expect("client")
}

fn tls_pair() -> (Arc<rb_tls::rustls::ServerConfig>, rb_tls::ClientOptions) {
    let ss = rb_tls::self_signed(&["localhost".into(), "127.0.0.1".into()]).expect("cert");
    let server = rb_tls::server_config(ss.identity.clone(), &[rb_tls::ALPN_H2, rb_tls::ALPN_HTTP11]).expect("server cfg");
    let client = rb_tls::ClientOptions { trust: rb_tls::Trust::Custom(ss.identity.certs), ..Default::default() };
    (server, client)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn plaintext_api_h1_and_h2c() {
    let srv = Server::start(None).await;
    let h1 = client(ClientOptions::default());

    let health = h1.get(&srv.url("http", "/healthz")).await.expect("healthz");
    assert_eq!(health.status, 200);
    assert_eq!(health.headers.get("cache-control").map(|v| v.as_bytes()), Some(&b"no-store"[..]));
    assert!(health.headers.contains_key("x-request-id"));
    assert_eq!(health.headers.get("x-content-type-options").map(|v| v.as_bytes()), Some(&b"nosniff"[..]));

    let info: Value = h1.get_json(&srv.url("http", "/api/info")).await.expect("info");
    assert_eq!(info["httpVersion"], "HTTP/1.1");
    assert!(info["peer"].as_str().is_some_and(|p| p.starts_with("127.0.0.1:")));

    let h2c = client(ClientOptions { h2c: true, ..Default::default() });
    let info: Value = h2c.get_json(&srv.url("http", "/api/info")).await.expect("h2c info");
    assert_eq!(info["httpVersion"], "HTTP/2.0");

    // Pagination + caching + invalidation.
    let first = h1.get(&srv.url("http", "/api/users?pageSize=2")).await.expect("users");
    assert_eq!(first.headers.get("x-cache").map(|v| v.as_bytes()), Some(&b"miss"[..]));
    let page: Page<User> = first.json().expect("page");
    assert_eq!(page.items.iter().map(|u| u.id).collect::<Vec<_>>(), vec![1, 2]);
    assert!(page.has_more);
    let again = h1.get(&srv.url("http", "/api/users?pageSize=2")).await.expect("users");
    assert_eq!(again.headers.get("x-cache").map(|v| v.as_bytes()), Some(&b"hit"[..]));
    let cursor = page.next_cursor.expect("cursor");
    let next: Page<User> = h1.get_json(&srv.url("http", &format!("/api/users?pageSize=10&cursor={cursor}"))).await.expect("next");
    assert_eq!(next.items.first().map(|u| u.id), Some(3));
    assert!(!next.has_more);

    let created: User = h1.post_json(&srv.url("http", "/api/users"), &serde_json::json!({"name": "Margaret"})).await.expect("create");
    assert_eq!(created.id, 6);
    let after = h1.get(&srv.url("http", "/api/users?pageSize=2")).await.expect("users");
    assert_eq!(after.headers.get("x-cache").map(|v| v.as_bytes()), Some(&b"miss"[..]), "create invalidated the cache");

    let bad = h1.post_json::<_, Value>(&srv.url("http", "/api/users"), &serde_json::json!({"name": " "})).await;
    assert!(matches!(bad, Err(rb_client::Error::Status { status: 400, .. })));
    let bad_cursor = h1.get(&srv.url("http", "/api/users?cursor=@@")).await.expect("resp");
    assert_eq!(bad_cursor.status, 400);

    let missing = h1.get(&srv.url("http", "/nope")).await.expect("404");
    assert_eq!(missing.status, 404);
    let body: Value = missing.json().expect("json");
    assert_eq!(body["error"]["code"], "not_found");

    // Traffic is keyed by matched route.
    let traffic: Vec<Value> = h1.get_json(&srv.url("http", "/api/admin/traffic")).await.expect("traffic");
    let users_get = traffic.iter().find(|t| t["path"] == "/api/users" && t["method"] == "GET").expect("users route");
    assert_eq!(users_get["count"], 5);
    assert_eq!(users_get["status4xx"], 1);

    let probes: Vec<Value> = h1.get_json(&srv.url("http", "/api/admin/healthchecks")).await.expect("probes");
    assert!(probes.iter().all(|p| p["healthy"] == true), "{probes:?}");

    // Prometheus exposition reflects the same requests, by matched route.
    let _ = rb_client::ws::connect(&srv.url("ws", "/ws"), rb_tls::ClientOptions::default()).await.expect("ws");
    let metrics = h1.get(&srv.url("http", "/metrics")).await.expect("metrics");
    assert_eq!(metrics.status, 200);
    assert!(metrics.headers.get("content-type").is_some_and(|v| v.as_bytes().starts_with(b"application/openmetrics-text")));
    let text = metrics.text();
    assert!(text.contains(r#"rb_http_requests_total{method="GET",route="/api/users",status="200"} 4"#), "{text}");
    assert!(text.contains(r#"rb_http_requests_total{method="GET",route="/api/users",status="400"} 1"#), "{text}");
    assert!(text.contains("rb_http_request_duration_seconds_bucket"), "{text}");
    assert!(text.contains("rb_build_info"), "{text}");

    // Readiness drains before shutdown.
    assert_eq!(h1.get(&srv.url("http", "/readyz")).await.expect("ready").status, 200);
    srv.state.set_shutting_down();
    assert_eq!(h1.get(&srv.url("http", "/readyz")).await.expect("ready").status, 503);
    srv.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn tls_negotiates_h2_by_alpn_and_falls_back_to_h1() {
    let (server_tls, client_tls) = tls_pair();
    let srv = Server::start(Some(server_tls)).await;
    let url = format!("https://localhost:{}/api/info", srv.addr.port());

    let auto = client(ClientOptions { tls: client_tls.clone(), ..Default::default() });
    let info: Value = auto.get_json(&url).await.expect("h2");
    assert_eq!(info["httpVersion"], "HTTP/2.0");

    let h1 = client(ClientOptions { tls: client_tls.clone(), http1_only: true, ..Default::default() });
    let info: Value = h1.get_json(&url).await.expect("h1");
    assert_eq!(info["httpVersion"], "HTTP/1.1");

    // Untrusted cert is refused; --insecure accepts it.
    let strict = client(ClientOptions::default());
    assert!(strict.get(&url).await.is_err());
    let insecure =
        client(ClientOptions { tls: rb_tls::ClientOptions { trust: rb_tls::Trust::Insecure, ..Default::default() }, ..Default::default() });
    assert_eq!(insecure.get(&url).await.expect("insecure").status, 200);

    // Tokens over TLS.
    let tok: Value = auto
        .post_json(&format!("https://localhost:{}/api/token", srv.addr.port()), &serde_json::json!({"sub": "ada", "ttlSecs": 60}))
        .await
        .expect("token");
    let bearer = format!("Bearer {}", tok["token"].as_str().expect("token str"));
    let me = auto
        .send(
            http::Method::GET,
            &format!("https://localhost:{}/api/me", srv.addr.port()),
            &[(http::header::AUTHORIZATION, http::HeaderValue::from_str(&bearer).expect("hv"))],
            None,
        )
        .await
        .expect("me");
    assert_eq!(me.status, 200);
    assert_eq!(me.json::<Value>().expect("json")["sub"], "ada");
    let anon = auto.get(&format!("https://localhost:{}/api/me", srv.addr.port())).await.expect("anon");
    assert_eq!(anon.status, 401);

    srv.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn fallback_router_serves_unmatched_paths_but_api_keeps_json_404s() {
    // What `rb serve --features web` mounts: here a stand-in for the embedded UI.
    let state = AppState::new(Config::default());
    let spa = axum::Router::new().fallback(|| async { ([(http::header::CONTENT_TYPE, "text/html")], "<html>spa</html>") });
    let app = rb_server::router_with_fallback(state, spa);
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let addr = listener.local_addr().expect("addr");
    let (stop, rx) = oneshot::channel::<()>();
    let task = tokio::spawn(rb_server::serve(listener, app, ServeOptions::default(), async {
        let _ = rx.await;
    }));
    let c = client(ClientOptions::default());

    for path in ["/", "/users", "/admin/traffic?x=1"] {
        let r = c.get(&format!("http://{addr}{path}")).await.expect("spa");
        assert_eq!((r.status.as_u16(), &r.body[..]), (200, &b"<html>spa</html>"[..]), "{path}");
        // The server's layers wrap the fallback too.
        assert!(r.headers.contains_key("x-request-id"), "{path}");
        assert_eq!(r.headers.get("x-frame-options").map(|v| v.as_bytes()), Some(&b"DENY"[..]));
    }
    for path in ["/api/nope", "/api/users/1/missing"] {
        let r = c.get(&format!("http://{addr}{path}")).await.expect("api 404");
        assert_eq!(r.status, 404, "{path}");
        let v: Value = serde_json::from_slice(&r.body).expect("json envelope");
        assert_eq!(v["error"]["code"], "not_found", "{path}");
    }
    let r = c.get(&format!("http://{addr}/healthz")).await.expect("healthz");
    assert_eq!(r.status, 200);
    let info: Value = c.get_json(&format!("http://{addr}/api/info")).await.expect("info");
    assert_eq!(info["httpVersion"], "HTTP/1.1");

    let _ = stop.send(());
    let _ = task.await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn websocket_echo_over_ws_and_wss() {
    let srv = Server::start(None).await;
    let mut ws = rb_client::ws::connect(&srv.url("ws", "/ws"), rb_tls::ClientOptions::default()).await.expect("ws");
    let (reply, _) = rb_client::ws::round_trip(&mut ws, "hello").await.expect("echo");
    assert_eq!(reply, "hello");
    let _ = ws.close(None).await;
    srv.shutdown().await;

    let (server_tls, client_tls) = tls_pair();
    let srv = Server::start(Some(server_tls)).await;
    let mut wss = rb_client::ws::connect(&format!("wss://localhost:{}/ws", srv.addr.port()), client_tls).await.expect("wss");
    for msg in ["one", "two", "three"] {
        assert_eq!(rb_client::ws::round_trip(&mut wss, msg).await.expect("echo").0, msg);
    }
    let _ = wss.close(None).await;
    srv.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn loadgen_against_a_live_server() {
    let srv = Server::start(None).await;
    for (name, opts) in [("h1", ClientOptions::default()), ("h2c", ClientOptions { h2c: true, ..Default::default() })] {
        let target = rb_client::loadgen::HttpTarget { client: client(opts), url: srv.url("http", "/healthz") };
        let run = rb_client::loadgen::start(
            Arc::new(target),
            rb_client::loadgen::Config { concurrency: 8, duration: Duration::from_secs(10), max_requests: Some(400) },
        );
        let snap = tokio::time::timeout(Duration::from_secs(10), run.wait()).await.expect("finishes");
        assert_eq!(snap.total, 400, "{name}");
        assert_eq!(snap.statuses.get(&200), Some(&400), "{name}: {snap:?}");
        assert_eq!(snap.errors, 0, "{name}");
    }
    srv.shutdown().await;
}

/// A tunnel end running on an ephemeral port until `stop`.
struct Running {
    addr: SocketAddr,
    stats: Arc<rb_tunnel::Stats>,
    stop: oneshot::Sender<()>,
    task: tokio::task::JoinHandle<std::io::Result<()>>,
}

impl Running {
    async fn stop(self) {
        let _ = self.stop.send(());
        let r = tokio::time::timeout(Duration::from_secs(5), self.task).await;
        assert!(matches!(r, Ok(Ok(Ok(())))), "tunnel end stopped cleanly: {r:?}");
    }

    /// Waits until no connection is open on this end, so byte and stream counts are final.
    async fn settle(&self) {
        for _ in 0..300 {
            if self.stats.snapshot().active == 0 {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
}

async fn tunnel_server(mut opts: rb_tunnel::ServerOptions, stats: rb_tunnel::Stats) -> Running {
    let l = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let addr = l.local_addr().expect("addr");
    let (stop, rx) = oneshot::channel::<()>();
    let stats = Arc::new(stats);
    opts.drain_timeout = Duration::from_millis(200);
    let task = tokio::spawn(rb_tunnel::run_server(l, opts, stats.clone(), async {
        let _ = rx.await;
    }));
    Running { addr, stats, stop, task }
}

async fn tunnel_client(mut opts: rb_tunnel::ClientOptions) -> Running {
    let l = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let addr = l.local_addr().expect("addr");
    let (stop, rx) = oneshot::channel::<()>();
    let stats = Arc::new(rb_tunnel::Stats::default());
    opts.drain_timeout = Duration::from_millis(200);
    let task = tokio::spawn(rb_tunnel::run_client(l, opts, stats.clone(), async {
        let _ = rx.await;
    }));
    Running { addr, stats, stop, task }
}

/// A self-signed CA-less identity, the server config (optionally requiring that same certificate
/// from clients: mTLS) and client TLS options (presenting it when `mtls`).
fn tunnel_tls(names: &[&str], mtls: bool) -> (Arc<rb_tls::rustls::ServerConfig>, rb_tls::ClientOptions) {
    let ss = rb_tls::self_signed(&names.iter().map(|n| n.to_string()).collect::<Vec<_>>()).expect("cert");
    let server = if mtls {
        rb_tls::server_config_mtls(ss.identity.clone(), &ss.identity.certs, &[]).expect("cfg")
    } else {
        rb_tls::server_config(ss.identity.clone(), &[]).expect("cfg")
    };
    let identity = mtls.then(|| ss.identity.clone());
    (server, rb_tls::ClientOptions { trust: rb_tls::Trust::Custom(ss.identity.certs), identity, ..Default::default() })
}

fn client_opts(tls: &rb_tls::ClientOptions, remote: SocketAddr, mode: rb_tunnel::Mode, target: Option<String>) -> rb_tunnel::ClientOptions {
    let mut o = rb_tunnel::ClientOptions::new(rb_tls::client_config(tls.clone()).expect("client cfg"), remote.to_string());
    o.server_name = Some("localhost".into());
    o.mode = mode;
    o.target = target;
    o
}

async fn echo_upstream() -> SocketAddr {
    let l = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let addr = l.local_addr().expect("addr");
    tokio::spawn(async move {
        while let Ok((mut s, _)) = l.accept().await {
            tokio::spawn(async move {
                let (mut r, mut w) = s.split();
                let _ = tokio::io::copy(&mut r, &mut w).await;
            });
        }
    });
    addr
}

async fn echo_through(local: SocketAddr, msg: &[u8]) -> std::io::Result<Vec<u8>> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut conn = tokio::net::TcpStream::connect(local).await?;
    conn.write_all(msg).await?;
    let mut buf = vec![0u8; msg.len()];
    conn.read_exact(&mut buf).await?;
    Ok(buf)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn http_through_a_tls_tunnel_in_raw_and_multiplexed_modes_with_mtls() {
    let srv = Server::start(None).await;
    let (server_tls, client_tls) = tunnel_tls(&["localhost"], true);
    let ts = tunnel_server(rb_tunnel::ServerOptions::forward(server_tls, srv.addr.to_string()), rb_tunnel::Stats::default()).await;

    for (mode, target) in [(rb_tunnel::Mode::Raw, None), (rb_tunnel::Mode::H2, Some(srv.addr.to_string()))] {
        let tc = tunnel_client(client_opts(&client_tls, ts.addr, mode, target)).await;
        let local = tc.addr;
        // Plain HTTP into the local end comes out of the far end at the server: several at once,
        // each on its own TCP connection (a fresh client per request).
        let gets = (0..8).map(|_| async move { client(ClientOptions::default()).get(&format!("http://{local}/healthz")).await });
        for resp in futures_util::future::join_all(gets).await {
            assert_eq!(resp.expect("through tunnel").status, 200, "{mode:?}");
        }
        let mut ws = rb_client::ws::connect(&format!("ws://{local}/ws"), rb_tls::ClientOptions::default()).await.expect("ws via tunnel");
        assert_eq!(rb_client::ws::round_trip(&mut ws, "tunnelled").await.expect("echo").0, "tunnelled");
        let _ = ws.close(None).await;
        drop(ws);
        tc.settle().await;
        let cs = tc.stats.snapshot();
        assert_eq!((cs.accepted, cs.failed), (9, 0), "{mode:?}: {cs:?}");
        assert_eq!(cs.streams, if mode == rb_tunnel::Mode::H2 { 9 } else { 0 }, "{mode:?}");
        tc.stop().await;
    }
    ts.settle().await;
    let ss = ts.stats.snapshot();
    // Raw: one TLS connection per forwarded connection. Multiplexed: one for all nine streams.
    assert_eq!((ss.accepted, ss.streams, ss.failed), (9 + 1, 9, 0), "{ss:?}");

    // mTLS holds in multiplexed mode too: no client certificate, no streams.
    let (_, mut no_cert) = tunnel_tls(&["localhost"], true);
    no_cert.identity = None;
    let tc = tunnel_client(client_opts(&no_cert, ts.addr, rb_tunnel::Mode::H2, Some(srv.addr.to_string()))).await;
    let r = client(ClientOptions::default()).get(&format!("http://{}/healthz", tc.addr)).await;
    assert!(r.is_err(), "a client without a certificate must not get through: {r:?}");
    tc.settle().await;
    assert_eq!(tc.stats.snapshot().failed, 1);
    tc.stop().await;

    ts.stop().await;
    srv.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn multiplexed_clients_fall_back_to_raw_servers_and_targets_are_allowlisted() {
    let echo = echo_upstream().await;
    let other = echo_upstream().await;
    let (server_tls, client_tls) = tunnel_tls(&["localhost"], false);

    // A server that doesn't multiplex: the h2 client falls back and still gets through.
    let mut raw_only = rb_tunnel::ServerOptions::forward(server_tls.clone(), echo.to_string());
    raw_only.multiplex = false;
    let ts = tunnel_server(raw_only, rb_tunnel::Stats::default()).await;
    let opts = client_opts(&client_tls, ts.addr, rb_tunnel::Mode::H2, Some(echo.to_string()));
    let connector = opts.connector().expect("connector");
    let tc = tunnel_client(opts).await;
    assert_eq!(echo_through(tc.addr, b"fallback").await.expect("echo"), b"fallback");
    assert_eq!(echo_through(tc.addr, b"again").await.expect("echo"), b"again");
    let (_stream, multiplexed) = connector.open(Some(&echo.to_string())).await.expect("open");
    assert!(!multiplexed);
    assert_eq!(connector.multiplexed().await, Some(false));
    tc.settle().await;
    assert_eq!(tc.stats.snapshot().streams, 0);
    tc.stop().await;
    ts.stop().await;

    // Allowlist: the upstream and `other` are allowed; any other port is refused with 403.
    let mut opts = rb_tunnel::ServerOptions::forward(server_tls, echo.to_string());
    opts.allow = rb_tunnel::Allowlist::parse(&[format!("127.0.0.0/8:{}", other.port())]).expect("allow");
    let ts = tunnel_server(opts, rb_tunnel::Stats::default()).await;
    let ok = tunnel_client(client_opts(&client_tls, ts.addr, rb_tunnel::Mode::H2, Some(format!("localhost:{}", other.port())))).await;
    assert_eq!(echo_through(ok.addr, b"by cidr after dns").await.expect("echo"), b"by cidr after dns");
    let closed = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let denied_target = closed.local_addr().expect("addr").to_string();
    let denied = tunnel_client(client_opts(&client_tls, ts.addr, rb_tunnel::Mode::H2, Some(denied_target))).await;
    assert!(echo_through(denied.addr, b"nope").await.is_err(), "a denied target closes the local connection");
    denied.settle().await;
    assert_eq!(denied.stats.snapshot().failed, 1);
    // Both counters move before the server answers, so they're final once the client has seen it.
    assert_eq!((ts.stats.snapshot().denied, ts.stats.snapshot().streams), (1, 1));
    ok.stop().await;
    denied.stop().await;
    ts.stop().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn sni_routes_pick_upstream_and_certificate_and_metrics_are_served() {
    let srv = Server::start(None).await;
    let echo = echo_upstream().await;
    let ss = rb_tls::self_signed(&["api.test".into(), "echo.test".into()]).expect("cert");
    let own = rb_tls::self_signed(&["own.test".into()]).expect("cert");
    let default_tls = rb_tls::server_config(ss.identity.clone(), &[]).expect("cfg");
    let mut opts = rb_tunnel::ServerOptions::forward(default_tls, "127.0.0.1:9");
    opts.upstream = None;
    opts.routes = vec![
        rb_tunnel::Route { sni: "API.test".into(), upstream: Some(srv.addr.to_string()), tls: None },
        rb_tunnel::Route { sni: "echo.test".into(), upstream: Some(echo.to_string()), tls: None },
        rb_tunnel::Route {
            sni: "own.test".into(),
            upstream: Some(echo.to_string()),
            tls: Some(rb_tls::server_config(own.identity.clone(), &[]).expect("cfg")),
        },
    ];
    let metrics = Arc::new(rb_telemetry::metrics::Metrics::new("rb", "test"));
    let ts = tunnel_server(opts, rb_tunnel::Stats::with_metrics(metrics.clone(), "server")).await;

    let via = |name: &str, certs: &rb_tls::SelfSigned| {
        let tls = rb_tls::ClientOptions { trust: rb_tls::Trust::Custom(certs.identity.certs.clone()), ..Default::default() };
        let mut o = client_opts(&tls, ts.addr, rb_tunnel::Mode::Raw, None);
        o.server_name = Some(name.to_string());
        o
    };
    let api = tunnel_client(via("api.test", &ss)).await;
    let resp = client(ClientOptions::default()).get(&format!("http://{}/healthz", api.addr)).await.expect("api via sni");
    assert_eq!(resp.status, 200);
    let echo_c = tunnel_client(via("echo.test", &ss)).await;
    assert_eq!(echo_through(echo_c.addr, b"routed by sni").await.expect("echo"), b"routed by sni");
    // own.test presents its own certificate: a client trusting only that one gets through.
    let own_c = tunnel_client(via("own.test", &own)).await;
    assert_eq!(echo_through(own_c.addr, b"own cert").await.expect("echo"), b"own cert");
    // An unknown name with no default upstream is refused.
    let lost = tunnel_client(via("unknown.test", &ss)).await;
    assert!(echo_through(lost.addr, b"x").await.is_err());

    for c in [api, echo_c, own_c, lost] {
        c.settle().await;
        c.stop().await;
    }
    ts.settle().await;

    // The families `rb tunnel --metrics-addr` serves, through the same router.
    let ml = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let maddr = ml.local_addr().expect("addr");
    let (mstop, mrx) = oneshot::channel::<()>();
    let mtask = tokio::spawn(rb_server::serve(ml, rb_server::metrics_router(metrics), ServeOptions::default(), async {
        let _ = mrx.await;
    }));
    let text = client(ClientOptions::default()).get(&format!("http://{maddr}/metrics")).await.expect("metrics");
    assert_eq!(text.status, 200);
    let body = String::from_utf8(text.body.to_vec()).expect("utf8");
    assert!(body.contains(r#"rb_tunnel_connections_total{side="server"} 4"#), "{body}");
    assert!(body.contains(r#"rb_tunnel_failures_total{side="server"} 1"#), "{body}");
    assert!(body.contains(r#"rb_tunnel_connections_active{side="server"} 0"#), "{body}");
    assert!(body.contains(r#"rb_tunnel_bytes_total{side="server",direction="up"}"#), "{body}");
    let missing = client(ClientOptions::default()).get(&format!("http://{maddr}/nope")).await.expect("404");
    assert_eq!(missing.status, 404);
    let _ = mstop.send(());
    let _ = mtask.await;

    ts.stop().await;
    srv.shutdown().await;
}

// ---------------------------------------------------------------------------------------------
// Postgres 17 / Valkey 8 (features `postgres` / `valkey`). Each test skips unless its
// `RB_TEST_*` variable points at a server; CI's `integration` job sets them all.
// ---------------------------------------------------------------------------------------------

#[cfg(any(feature = "postgres", feature = "valkey"))]
fn test_env(var: &str) -> Option<String> {
    let v = std::env::var(var).ok().filter(|v| !v.is_empty());
    if v.is_none() {
        eprintln!("skipping: {var} is not set");
    }
    v
}

/// Migrations up → down → up, then `PgUserStore` on the migrated schema. One test, because
/// migrating down drops the tables any concurrent test would use.
#[cfg(feature = "postgres")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn postgres_migrations_round_trip_and_user_store() {
    use rb_db::migrate::{MIGRATIONS, Migrator};
    use rb_server::{NewUser, PgUserStore, UserStore};

    let Some(url) = test_env("RB_TEST_DATABASE_URL") else { return };
    let pool = rb_db::pg::pool(&url, 4).expect("pool");
    let m = rb_db::pg::PgMigrator::new(pool.clone());
    let users_table = async || -> bool {
        let c = pool.get().await.expect("conn");
        let row = c.query_one("SELECT to_regclass('users') IS NOT NULL", &[]).await.expect("to_regclass");
        row.get(0)
    };
    let versions: Vec<i64> = MIGRATIONS.iter().map(|m| m.version).collect();
    let last = versions.last().copied();

    // Start from an empty schema, whatever an earlier local run left behind.
    while m.down_one().await.expect("reset").is_some() {}

    assert_eq!(m.up_all().await, Ok(versions.clone()));
    let st = m.status().await.expect("status");
    assert_eq!((st.current, st.dirty, st.pending()), (last, false, vec![]));
    assert_eq!(m.up_one().await, Ok(None), "nothing left to apply");
    assert!(users_table().await);

    let mut downs = Vec::new();
    while let Some(v) = m.down_one().await.expect("down") {
        downs.push(v);
    }
    let expected: Vec<i64> = versions.iter().rev().skip(1).copied().collect();
    assert_eq!(downs, expected, "each down reports the version that becomes current");
    assert_eq!(m.status().await.map(|s| (s.current, s.dirty)), Ok((None, false)));
    assert!(!users_table().await, "down files drop what up files create");

    assert_eq!(m.up_one().await, Ok(versions.first().copied()));
    assert_eq!(m.up_all().await, Ok(versions[1..].to_vec()));

    let store = PgUserStore(pool.clone());
    store.ping().await.expect("ping");
    let ada = store.create(NewUser { name: "ada".into() }).await.expect("create");
    let grace = store.create(NewUser { name: "grace".into() }).await.expect("create");
    assert_eq!((ada.name.as_str(), grace.name.as_str()), ("ada", "grace"));
    assert!(grace.id > ada.id, "ids ascend");
    assert_eq!(store.list(None, 10).await.expect("list"), vec![ada.clone(), grace.clone()]);
    assert_eq!(store.list(Some(ada.id), 10).await.expect("list after"), vec![grace.clone()]);
    assert_eq!(store.list(None, 1).await.expect("list limit"), vec![ada]);
    assert_eq!(store.list(Some(grace.id), 10).await.expect("list past end"), vec![]);
}

/// TLS to Postgres: `RB_TEST_DATABASE_TLS_URL` (`sslmode=require`) to a server whose self-signed
/// certificate is in `RB_PG_CA`. The connection must be encrypted, and must fail without that CA.
#[cfg(feature = "postgres")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn postgres_over_tls_trusts_rb_pg_ca_only() {
    let Some(url) = test_env("RB_TEST_DATABASE_TLS_URL") else { return };
    assert!(std::env::var_os("RB_PG_CA").is_some(), "RB_TEST_DATABASE_TLS_URL needs RB_PG_CA");

    let pool = rb_db::pg::pool(&url, 1).expect("pool");
    let c = pool.get().await.expect("connect over TLS");
    let row = c.query_one("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()", &[]).await.expect("pg_stat_ssl");
    assert!(row.get::<_, bool>(0), "connection is encrypted");

    let cfg: rb_db::pg::tokio_postgres::Config = url.parse().expect("url");
    let webpki_only =
        rb_tls::client_config(rb_tls::ClientOptions { trust: rb_tls::Trust::WebPki, alpn: vec![b"postgresql".to_vec()], identity: None })
            .expect("client config");
    let r = cfg.connect(rb_db::pg::MakeRustls::new(webpki_only)).await;
    assert!(r.is_err(), "a self-signed server certificate is rejected without RB_PG_CA");
}

#[cfg(feature = "valkey")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn valkey_cache_get_set_incr() {
    use rb_core::cache::Cache;

    let Some(url) = test_env("RB_TEST_VALKEY_URL") else { return };
    let cache = rb_db::valkey::ValkeyCache::connect(&url).await.expect("connect");
    cache.ping().await.expect("ping");
    // Per-process keys: reruns against the same server don't see each other's values.
    let key = |name: &str| format!("rb-e2e:{}:{name}", std::process::id());

    assert_eq!(cache.get(&key("missing")).await, Ok(None));
    cache.set(&key("plain"), "v1".into(), None).await.expect("set");
    assert_eq!(cache.get(&key("plain")).await, Ok(Some("v1".into())));
    cache.set(&key("plain"), "v2".into(), None).await.expect("overwrite");
    assert_eq!(cache.get(&key("plain")).await, Ok(Some("v2".into())));
    cache.set(&key("ttl"), "x".into(), Some(Duration::from_secs(60))).await.expect("set with ttl");
    assert_eq!(cache.get(&key("ttl")).await, Ok(Some("x".into())));
    assert_eq!(cache.incr(&key("gen")).await, Ok(1));
    assert_eq!(cache.incr(&key("gen")).await, Ok(2));
    assert_eq!(cache.get(&key("gen")).await, Ok(Some("2".into())));
}

// docs/benchmarks.md is the one source of published numbers (AGENTS.md, "Benchmarks and public
// docs"): every measured row is dated, names a known machine and a command, and the README only
// quotes rows that exist.
fn repo_file(path: &str) -> String {
    let full = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").join(path);
    std::fs::read_to_string(&full).unwrap_or_else(|e| panic!("{}: {e}", full.display()))
}

fn cells(line: &str) -> Option<Vec<&str>> {
    let inner = line.trim().strip_prefix('|')?.strip_suffix('|')?;
    Some(inner.split('|').map(str::trim).collect())
}

fn is_row_id(s: &str) -> bool {
    let mut c = s.chars();
    c.next().is_some_and(|f| f.is_ascii_uppercase()) && s.len() > 1 && c.all(|d| d.is_ascii_digit())
}

fn is_date(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 10 && b[4] == b'-' && b[7] == b'-' && b.iter().enumerate().all(|(i, c)| i == 4 || i == 7 || c.is_ascii_digit())
}

fn slug(heading: &str) -> String {
    heading
        .trim()
        .to_lowercase()
        .chars()
        .filter_map(|c| match c {
            ' ' => Some('-'),
            c if c.is_alphanumeric() || c == '-' || c == '_' => Some(c),
            _ => None,
        })
        .collect()
}

/// Row ids, the machine ids they may name, and the heading anchors of a benchmarks file.
fn benchmark_rows(doc: &str) -> (Vec<String>, Vec<String>) {
    let mut machines = Vec::new();
    let mut ids = Vec::new();
    let mut header: Option<Vec<String>> = None;
    for line in doc.lines() {
        let Some(row) = cells(line) else {
            header = None;
            continue;
        };
        let Some(h) = &header else {
            header = Some(row.iter().map(|s| s.to_string()).collect());
            continue;
        };
        if row.iter().all(|c| c.chars().all(|ch| ch == '-')) {
            continue;
        }
        if h[0] == "Id" {
            machines.push(row[0].to_string());
            continue;
        }
        assert_eq!(h[0], "Row", "unknown table: {line}");
        assert!(is_row_id(row[0]), "row id {:?}: {line}", row[0]);
        assert_eq!(row.len(), h.len(), "cell count: {line}");
        let col = |name: &str| row[h.iter().position(|c| c == name).unwrap_or_else(|| panic!("no {name} column: {line}"))];
        for name in ["Measure", "Value", "Runs (range)", "Command"] {
            if h.iter().any(|c| c == name) {
                assert!(!col(name).is_empty(), "{} has no {name}", row[0]);
            }
        }
        assert!(is_date(col("Date")), "{} date {:?}", row[0], col("Date"));
        assert!(machines.iter().any(|m| m == col("Machine")), "{} machine {:?} isn't in Machines", row[0], col("Machine"));
        assert!(!ids.contains(&row[0].to_string()), "duplicate row {}", row[0]);
        ids.push(row[0].to_string());
    }
    let anchors = doc.lines().filter_map(|l| l.strip_prefix("## ")).map(slug).collect();
    (ids, anchors)
}

/// Every `docs/benchmarks.md` link: the anchor must exist, and so must each row id in its text.
fn check_readme_links(readme: &str, ids: &[String], anchors: &[String]) -> usize {
    let mut links = 0;
    for (at, _) in readme.match_indices("](docs/benchmarks.md") {
        let text = &readme[readme[..at].rfind('[').expect("link text") + 1..at];
        let rest = &readme[at + "](docs/benchmarks.md".len()..];
        let target = &rest[..rest.find(')').expect("link end")];
        if let Some(anchor) = target.strip_prefix('#') {
            assert!(anchors.iter().any(|a| a == anchor), "README links #{anchor}, which docs/benchmarks.md lacks");
        }
        for id in text.split([',', ' ']).filter(|t| is_row_id(t)) {
            assert!(ids.iter().any(|r| r == id), "README cites row {id}, which docs/benchmarks.md lacks");
        }
        links += 1;
    }
    links
}

#[test]
fn benchmarks_doc_rows_are_complete_and_readme_quotes_only_its_rows() {
    let (ids, anchors) = benchmark_rows(&repo_file("docs/benchmarks.md"));
    assert!(!ids.is_empty());
    let readme = repo_file("README.md");
    assert!(check_readme_links(&readme, &ids, &anchors) > 0, "README links no benchmark row");
    // "~170 MB" is an estimate: published numbers are measured, and quoted from a row.
    assert!(!readme.contains('~'), "README has an approximate number; measure it into docs/benchmarks.md");
}

#[test]
#[should_panic(expected = "machine")]
fn benchmark_rows_need_a_known_machine() {
    benchmark_rows(
        "| Id | Machine |\n| --- | --- |\n| `a` | x |\n\n| Row | Measure | Value | Date | Machine | Command |\n| --- | --- | --- | --- | --- | --- |\n| B1 | m | 1 s | 2026-12-10 | `b` | c |\n",
    );
}

#[test]
#[should_panic(expected = "date")]
fn benchmark_rows_need_a_date() {
    benchmark_rows(
        "| Row | Measure | Value | Date | Machine | Command |\n| --- | --- | --- | --- | --- | --- |\n| B1 | m | 1 s | recently | `a` | c |\n",
    );
}

#[test]
#[should_panic(expected = "cites row B9")]
fn readme_cannot_cite_a_missing_row() {
    check_readme_links("fast ([B9](docs/benchmarks.md#build-loop))", &["B1".into()], &["build-loop".into()]);
}

#[test]
#[should_panic(expected = "#sizes")]
fn readme_cannot_link_a_missing_section() {
    check_readme_links("[S1](docs/benchmarks.md#sizes)", &["S1".into()], &["build-loop".into()]);
}

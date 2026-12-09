//! **Haven relay path proxy** — one local HTTP origin that routes by path to the
//! dual-faced relay backends (and answers a small status surface itself).
//!
//! ```text
//! peer ──HTTPS──► cloudflared / nginx ──► path-proxy :8675
//!                                           │
//!          ┌──────────────┬─────────────────┼──────────────────┐
//!          ▼              ▼                 ▼                  ▼
//!    media :8674   fabric :3340      WS hairpin          status
//!    /k /l /t …   /relay /derp …    /webrtc/*         /  /_haven
//! ```
//!
//! | Kind | Paths | Backend |
//! |---|---|---|
//! | **Media** | `/k/…`, `/l/…`, `/n/…`, `/t/…` | HTTP mailbox (`httprelay`) |
//! | **Fabric** | `/relay`, `/derp`, `/ping` (+ subpaths) | iroh-relay (DERP / live + call signaling) |
//! | **Hairpin** | `/webrtc`, `/webrtc/…` | WebSocket call-media bipipe (works over free CF) |
//! | **Status** | `/`, `/_haven`, `/_haven/…` | answered here (JSON route table) |
//!
//! WebSocket upgrades on fabric paths are preserved (raw-pipe after the 101).
//! Unknown paths get `404` with a short hint — not silently dumped onto media.

use std::net::SocketAddr;
use std::sync::Arc;

use anyhow::{anyhow, Context, Result};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::JoinHandle;

use crate::ws_hairpin::{self, HairpinHub};

/// Default local bind for the unified front-door proxy.
pub const DEFAULT_PATH_ROUTER_BIND: &str = "127.0.0.1:8675";

// ── Route table ──────────────────────────────────────────────────────────────

/// Which logical service a request maps to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RouteKind {
    /// Sealed media / mailbox HTTP (`httprelay`).
    Media,
    /// iroh-relay DERP fabric (live frames + call-signaling hairpin over WSS).
    Fabric,
    /// WebSocket call-media hairpin (TCP/TLS-only path through free CF tunnels).
    Hairpin,
    /// Served by the proxy itself (health + route map).
    Status,
    /// The web client's files, served by the proxy from memory (when the host enabled web access).
    App,
    /// No matching prefix — proxy returns 404.
    Unknown,
}

impl RouteKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Media => "media",
            Self::Fabric => "fabric",
            Self::Hairpin => "hairpin",
            Self::Status => "status",
            Self::App => "app",
            Self::Unknown => "unknown",
        }
    }
}

/// Classify a request path (with or without `?query`) into a [`RouteKind`].
///
/// This is the single source of truth for “what does this path mean on the
/// Haven public origin.”
pub fn classify_path(path: &str) -> RouteKind {
    let path = path.split('?').next().unwrap_or(path);
    let path = if path.is_empty() { "/" } else { path };

    // Status (proxy-local) — keep under /_haven so it never collides with store keys.
    if path == "/" || path == "/_haven" || path.starts_with("/_haven/") {
        return RouteKind::Status;
    }

    // The web client — its own prefix, so it can never collide with a store key or a fabric path.
    if path == "/app" || path.starts_with(crate::webbundle::APP_PREFIX) {
        return RouteKind::App;
    }

    // Call-media WebSocket hairpin (free CF compatible).
    if path == "/webrtc" || path.starts_with("/webrtc/") {
        return RouteKind::Hairpin;
    }

    // Fabric — iroh-relay HTTP paths (see iroh_relay::http::{RELAY_PATH, RELAY_PROBE_PATH}).
    if path == "/relay"
        || path.starts_with("/relay/")
        || path == "/derp"
        || path.starts_with("/derp/")
        || path == "/ping"
        || path.starts_with("/ping/")
    {
        return RouteKind::Fabric;
    }

    // Media — httprelay verbs (GET/PUT/HEAD /k/, LIST /l/ and /n/, TOUCH /t/).
    if path.starts_with("/k/") || path.starts_with("/l/") || path.starts_with("/n/") || path.starts_with("/t/") {
        return RouteKind::Media;
    }

    RouteKind::Unknown
}

// ── Config / server ──────────────────────────────────────────────────────────

/// Config for the path proxy.
#[derive(Clone, Debug)]
pub struct PathRouterConfig {
    /// Local bind (default `127.0.0.1:8675`). Empty string = disabled.
    pub bind: String,
    /// Media mailbox backend (`host:port`, no scheme). Empty = fabric/status only.
    pub media_backend: String,
    /// DERP fabric backend (`host:port`, no scheme). Empty = media/status only.
    pub derp_backend: String,
    /// Optional shared secret; if join JSON includes `token`, it must match.
    pub http_token: String,
    /// The web client to serve under `/app/`, or `None` (the default) for a relay that does not
    /// offer web access — then `/app/…` is a 404 like any unknown path.
    pub web_app: Option<Arc<crate::webbundle::WebBundle>>,
    /// Who may join a call hairpin. Default: the hosted relay's circle members and devices (see
    /// [`crate::members`]); refuses everyone until a relay is hosted in this process.
    pub members: crate::members::Gate,
}

impl Default for PathRouterConfig {
    fn default() -> Self {
        Self {
            bind: DEFAULT_PATH_ROUTER_BIND.into(),
            media_backend: "127.0.0.1:8674".into(),
            derp_backend: "127.0.0.1:3340".into(),
            http_token: String::new(),
            web_app: None,
            members: crate::members::Gate::Global,
        }
    }
}

/// Guard for a running path proxy. Drop aborts the accept loop.
pub struct PathRouter {
    /// Local address actually bound.
    pub local_addr: SocketAddr,
    _task: JoinHandle<()>,
}

impl PathRouter {
    /// Start the reverse proxy. Returns `None` only if bind is empty (disabled).
    pub async fn spawn(cfg: &PathRouterConfig) -> Result<Option<Self>> {
        if cfg.bind.trim().is_empty() {
            return Ok(None);
        }
        let bind: SocketAddr = cfg
            .bind
            .parse()
            .with_context(|| format!("invalid path-proxy bind {}", cfg.bind))?;
        let media = cfg.media_backend.trim().to_string();
        let derp = cfg.derp_backend.trim().to_string();
        let http_token = cfg.http_token.clone();
        let web_app = cfg.web_app.clone().filter(|b| !b.is_empty());
        let listener = TcpListener::bind(bind)
            .await
            .with_context(|| format!("path-proxy bind {bind}"))?;
        let local_addr = listener.local_addr().unwrap_or(bind);
        let state = Arc::new(ProxyState {
            media_backend: media,
            derp_backend: derp,
            http_token,
            hairpin: Arc::new(HairpinHub::new()),
            web_app,
            members: cfg.members.clone(),
        });
        let task = tokio::spawn(async move {
            // Connections live in a JoinSet owned by THIS task, so stopping the router (aborting
            // this task) drops the set and aborts every in-flight connection with it. A bare
            // `tokio::spawn` per connection outlived the router: proxied keep-alive connections and
            // WebSocket hairpins kept flowing through a front door the host had turned off.
            let mut conns = tokio::task::JoinSet::new();
            loop {
                while conns.try_join_next().is_some() {}
                let Ok((client, _)) = listener.accept().await else {
                    break;
                };
                if conns.len() >= MAX_PROXY_CONNS {
                    // Over the cap: refuse by closing (clients and the tunnel retry).
                    drop(client);
                    continue;
                }
                let state = Arc::clone(&state);
                conns.spawn(async move {
                    if let Err(_e) = handle_client(client, &state).await {
                        // Quiet by default — clients retry; avoid log spam on probe noise.
                    }
                });
            }
        });
        Ok(Some(Self {
            local_addr,
            _task: task,
        }))
    }

    pub fn local_port(&self) -> u16 {
        self.local_addr.port()
    }
}

/// Dropping a tokio `JoinHandle` DETACHES its task rather than stopping it, so without this a
/// dropped router kept listening on its port forever: the Mac host's "stop hosting" left :8675
/// bound, and the next start failed to bind it three times and came up with no path proxy at all
/// (found by the e2e `multirelay` step toggling B's relay off and on).
impl Drop for PathRouter {
    fn drop(&mut self) {
        self._task.abort();
    }
}

struct ProxyState {
    media_backend: String,
    derp_backend: String,
    http_token: String,
    hairpin: Arc<HairpinHub>,
    web_app: Option<Arc<crate::webbundle::WebBundle>>,
    members: crate::members::Gate,
}

impl ProxyState {
    /// The public route table. It says WHICH routes this front door serves, never where they lead:
    /// the internal bind and backend addresses are the host's business, not the internet's.
    fn status_json(&self) -> String {
        let media = if self.media_backend.is_empty() { "null" } else { "\"up\"" };
        let fabric = if self.derp_backend.is_empty() { "null" } else { "\"up\"" };
        // Web access: off, or the digest of the exact build this relay serves under /app/.
        let web = match &self.web_app {
            Some(b) => format!(r#"{{"path":"/app/","files":{},"digest":"{}"}}"#, b.len(), b.digest()),
            None => "null".into(),
        };
        format!(
            r#"{{"service":"haven-path-proxy","routes":[{{"kind":"media","paths":["/k/*","/l/*","/n/*","/t/*"],"backend":{media}}},{{"kind":"fabric","paths":["/relay","/relay/*","/derp","/derp/*","/ping","/ping/*"],"backend":{fabric},"note":"iroh DERP — live frames + call signaling"}},{{"kind":"hairpin","paths":["/webrtc","/webrtc/hairpin"],"backend":"local","note":"WebSocket call-media bipipe — works over free Cloudflare tunnels"}},{{"kind":"status","paths":["/","/_haven","/_haven/*"],"backend":"local"}}],"web":{web}}}"#
        )
    }
}

/// Most simultaneous connections the path proxy serves (proxied requests, DERP streams and call
/// hairpins together); more are closed on accept.
const MAX_PROXY_CONNS: usize = 2048;
/// A proxied connection that moves no bytes in either direction for this long is closed.
const PROXY_IDLE: std::time::Duration = std::time::Duration::from_secs(300);
/// How long a client may take to send a complete request head.
const PROXY_HEAD_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

async fn handle_client(mut client: TcpStream, state: &ProxyState) -> Result<()> {
    // Read request head (up to \r\n\r\n). Cap to avoid unbounded memory, and bound the time: a
    // connection that never finishes its head no longer holds a slot forever.
    const MAX_HEAD: usize = 64 * 1024;
    let mut head = Vec::with_capacity(1024);
    let mut buf = [0u8; 1024];
    let deadline = tokio::time::Instant::now() + PROXY_HEAD_TIMEOUT;
    loop {
        let n = tokio::time::timeout_at(deadline, client.read(&mut buf))
            .await
            .map_err(|_| anyhow!("request head timed out"))??;
        if n == 0 {
            return Ok(());
        }
        head.extend_from_slice(&buf[..n]);
        if head.len() > MAX_HEAD {
            return Err(anyhow!("request head too large"));
        }
        if head.windows(4).any(|w| w == b"\r\n\r\n") {
            break;
        }
    }

    // A head we cannot parse is a bad request — never "the status page".
    let Some(path) = parse_request_path(&head) else {
        return write_simple(&mut client, 400, "bad request", b"unparseable request\n").await;
    };
    let kind = classify_path(path);
    // A browser page from an origin this relay does not allow may not open a WebSocket here (the
    // fabric and call-media upgrades). Native clients send no Origin and pass.
    if matches!(kind, RouteKind::Fabric | RouteKind::Hairpin) && !crate::origin::head_origin_ok(&head) {
        return write_simple(&mut client, 403, "forbidden", b"origin not allowed\n").await;
    }
    // No request log, and no switch that turns one on: the relay's "no logs are written" is a
    // promise to the circle's members, not to its operator, and a path is metadata (a mailbox
    // prefix names a circle; a timestamp says when someone fetched). Diagnose from the client side.
    match kind {
        RouteKind::Status => {
            serve_status(&mut client, &head, state).await?;
        }
        RouteKind::App => {
            serve_app(&mut client, &head, path, state).await?;
        }
        RouteKind::Media => {
            let backend = state.media_backend.as_str();
            if backend.is_empty() {
                write_simple(&mut client, 503, "media backend offline", b"media offline\n").await?;
            } else {
                proxy_to(&mut client, &head, backend).await?;
            }
        }
        RouteKind::Fabric => {
            let backend = state.derp_backend.as_str();
            if backend.is_empty() {
                write_simple(
                    &mut client,
                    503,
                    "fabric backend offline",
                    b"fabric (DERP) offline\n",
                )
                .await?;
            } else {
                proxy_to(&mut client, &head, backend).await?;
            }
        }
        RouteKind::Hairpin => {
            ws_hairpin::handle_hairpin(
                client,
                &head,
                Arc::clone(&state.hairpin),
                &state.http_token,
                &state.members,
            )
            .await?;
        }
        RouteKind::Unknown => {
            let body = format!(
                "haven path proxy: unknown path `{path}`\n\
                 media:   /k/… /l/… /n/… /t/…\n\
                 fabric:  /relay /derp /ping\n\
                 hairpin: /webrtc/hairpin  (WebSocket call media over free CF)\n\
                 status:  /  /_haven\n\
                 web:     /app/  (when this relay offers web access)\n"
            );
            write_simple(&mut client, 404, "no route", body.as_bytes()).await?;
        }
    }
    Ok(())
}

/// Serve one file of the web client from memory. GET/HEAD only; an exact, known name or 404.
async fn serve_app(client: &mut TcpStream, head: &[u8], path: &str, state: &ProxyState) -> Result<()> {
    let Some(bundle) = state.web_app.as_ref() else {
        return write_simple(client, 404, "no route", b"this relay does not offer web access\n").await;
    };
    let method = parse_request_method(head).unwrap_or("GET");
    if method != "GET" && method != "HEAD" {
        return write_simple(client, 405, "method not allowed", b"GET or HEAD only\n").await;
    }
    let path_only = path.split('?').next().unwrap_or(path);
    if path_only == "/app" {
        // Relative URLs in the page resolve against `/app/`, so the bare prefix must redirect.
        let resp = "HTTP/1.1 308 Permanent Redirect\r\nLocation: /app/\r\nContent-Length: 0\r\n\
                    X-Haven-Path-Proxy: 1\r\nConnection: close\r\n\r\n";
        client.write_all(resp.as_bytes()).await?;
        let _ = client.shutdown().await;
        return Ok(());
    }
    let Some(file) = bundle.lookup(path_only) else {
        return write_simple(client, 404, "not found", b"not part of the web client\n").await;
    };
    // Send the pre-compressed body to a client that says it takes gzip. The ETag names the
    // representation, so a cache never confuses the two.
    let gz = file.gzip.as_ref().filter(|_| {
        header_value(head, "accept-encoding")
            .map(|v| v.split(',').any(|e| e.trim().split(';').next().map(|n| n.trim().eq_ignore_ascii_case("gzip")).unwrap_or(false)))
            .unwrap_or(false)
    });
    let body: &[u8] = gz.map(|g| g.as_slice()).unwrap_or(&file.body);
    let etag = if gz.is_some() { format!("{}-gz\"", file.etag.trim_end_matches('"')) } else { file.etag.clone() };
    // `no-cache` = "revalidate every time", not "don't store": the page always runs the build this
    // relay serves now, and an unchanged file costs one 304.
    let common = format!(
        "ETag: {etag}\r\n\
         Cache-Control: no-cache\r\n\
         Vary: Accept-Encoding\r\n\
         {}\
         Content-Security-Policy: {}\r\n\
         X-Content-Type-Options: nosniff\r\n\
         Referrer-Policy: no-referrer\r\n\
         Cross-Origin-Opener-Policy: same-origin\r\n\
         Cross-Origin-Resource-Policy: same-origin\r\n\
         X-Haven-Path-Proxy: 1\r\n\
         Connection: close\r\n",
        if gz.is_some() { "Content-Encoding: gzip\r\n" } else { "" },
        crate::webbundle::CONTENT_SECURITY_POLICY
    );
    if header_value(head, "if-none-match").map(|v| v.split(',').any(|t| t.trim() == etag)).unwrap_or(false) {
        client.write_all(format!("HTTP/1.1 304 Not Modified\r\n{common}\r\n").as_bytes()).await?;
        let _ = client.shutdown().await;
        return Ok(());
    }
    let resp = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: {}\r\nContent-Length: {}\r\n{common}\r\n",
        file.content_type,
        body.len()
    );
    client.write_all(resp.as_bytes()).await?;
    if method == "GET" {
        client.write_all(body).await?;
    }
    let _ = client.shutdown().await;
    Ok(())
}

async fn serve_status(client: &mut TcpStream, head: &[u8], state: &ProxyState) -> Result<()> {
    let path = parse_request_path(head).unwrap_or("/");
    let path_only = path.split('?').next().unwrap_or(path);
    // HEAD/GET only for status.
    let method = parse_request_method(head).unwrap_or("GET");
    if method != "GET" && method != "HEAD" {
        write_simple(client, 405, "method not allowed", b"GET or HEAD only\n").await?;
        return Ok(());
    }
    // Browsers (Safari especially) treat unknown Content-Types + empty bodies as a *download*.
    // Prefer HTML for human visits (Accept: text/html); JSON for machines (/_haven, curl *).
    let accept = header_value(head, "accept").unwrap_or("");
    let wants_html = accept.contains("text/html");
    let is_routes = path_only == "/_haven/routes" || path_only == "/_haven";
    let is_root = path_only == "/";
    let (status, reason, content_type, body): (u16, &str, &str, String) =
        if is_root || is_routes {
            let json = state.status_json();
            if is_root && wants_html {
                (
                    200,
                    "ok",
                    "text/html; charset=utf-8",
                    crate::statuspage::front_door_page(&json),
                )
            } else {
                (200, "ok", "application/json; charset=utf-8", json)
            }
        } else {
            (
                404,
                "not found",
                "application/json; charset=utf-8",
                format!(r#"{{"error":"not found","path":"{path_only}"}}"#),
            )
        };
    let body_bytes = body.as_bytes();
    let resp = format!(
        "HTTP/1.1 {status} {reason}\r\n\
         Content-Type: {content_type}\r\n\
         Content-Length: {}\r\n\
         Cache-Control: no-store\r\n\
         X-Haven-Path-Proxy: 1\r\n\
         Connection: close\r\n\
         \r\n",
        body_bytes.len()
    );
    client.write_all(resp.as_bytes()).await?;
    if method != "HEAD" {
        client.write_all(body_bytes).await?;
    }
    let _ = client.shutdown().await;
    Ok(())
}

/// The request HEAD within what has been read so far: everything up to and including the first
/// blank line. What follows is body — arbitrary bytes (sealed ciphertext), not text. A client is
/// free to send its head and body in one segment, so the buffer the proxy parses routinely holds
/// both; every parser below looks at this slice ONLY. Treating the whole buffer as text made a
/// binary body un-parseable, and an un-parseable request was answered as a visit to the status
/// page: `200 OK`, nothing forwarded, the upload silently gone.
fn request_head(buf: &[u8]) -> &[u8] {
    match buf.windows(4).position(|w| w == b"\r\n\r\n") {
        Some(end) => &buf[..end + 4],
        None => buf,
    }
}

fn header_value<'a>(head: &'a [u8], name: &str) -> Option<&'a str> {
    let text = std::str::from_utf8(request_head(head)).ok()?;
    let want = name.to_ascii_lowercase();
    for line in text.lines().skip(1) {
        if line.is_empty() {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case(&want) {
                return Some(v.trim());
            }
        }
    }
    None
}

async fn write_simple(client: &mut TcpStream, status: u16, reason: &str, body: &[u8]) -> Result<()> {
    let resp = format!(
        "HTTP/1.1 {status} {reason}\r\n\
         Content-Type: text/plain; charset=utf-8\r\n\
         Content-Length: {}\r\n\
         X-Haven-Path-Proxy: 1\r\n\
         Connection: close\r\n\
         \r\n",
        body.len()
    );
    client.write_all(resp.as_bytes()).await?;
    client.write_all(body).await?;
    let _ = client.shutdown().await;
    Ok(())
}

async fn proxy_to(client: &mut TcpStream, head: &[u8], backend: &str) -> Result<()> {
    let mut upstream = TcpStream::connect(backend)
        .await
        .with_context(|| format!("connect backend {backend}"))?;

    // Rewrite Host to the backend and force Connection: close so keep-alive reuse cannot
    // leave cloudflared mid-stream on a previous media/DERP hop (Safari 0-byte downloads
    // were often media 401 application/octet-stream from a confused origin path).
    let rewritten = rewrite_proxy_head(head, backend);
    upstream.write_all(&rewritten).await?;

    let (mut cr, mut cw) = client.split();
    let (mut ur, mut uw) = upstream.split();
    // Activity clock shared by both directions: a connection that moves no bytes either way for
    // PROXY_IDLE is torn down, so an open socket cannot pin a slot forever (see below).
    let started = std::time::Instant::now();
    let last = std::sync::atomic::AtomicU64::new(0);
    let touch = || last.store(started.elapsed().as_millis() as u64, std::sync::atomic::Ordering::Relaxed);
    let c2u = async {
        let mut buf = [0u8; 16 * 1024];
        loop {
            let n = cr.read(&mut buf).await?;
            if n == 0 {
                let _ = uw.shutdown().await;
                break;
            }
            touch();
            uw.write_all(&buf[..n]).await?;
        }
        Ok::<(), std::io::Error>(())
    };
    let u2c = async {
        // Force `Connection: close` onto the RESPONSE before it reaches cloudflared.
        //
        // This hop serves exactly one request per TCP connection and then closes. The existing
        // `Connection: close` is on the head we send UPSTREAM, which only tells the backend not to
        // keep alive — cloudflared never sees it. What cloudflared sees is the backend's own
        // response, which under HTTP/1.1 means keep-alive by default, so it pools the socket and
        // sends the next request down a connection we have already hung up:
        //
        //   ERR ... write tcp ...->127.0.0.1:8675: write: broken pipe
        //   ERR ... read tcp ...->127.0.0.1:8675: use of closed network connection
        //   ERR ... dest=.../webrtc/hairpin type=ws error="...: EOF"
        //
        // Media requests retried and mostly survived it, which is why this looked like flaky
        // fetching rather than a protocol bug. A WebSocket upgrade cannot retry — it just fails,
        // and the hairpin never opened from outside the LAN even once the route existed.
        let mut head = Vec::with_capacity(1024);
        let mut buf = [0u8; 16 * 1024];
        let mut head_done = false;
        loop {
            let n = ur.read(&mut buf).await?;
            touch();
            if n == 0 {
                if !head_done && !head.is_empty() {
                    cw.write_all(&head).await?;   // headerless/partial response — pass it through
                }
                let _ = cw.shutdown().await;
                break;
            }
            if head_done {
                cw.write_all(&buf[..n]).await?;
                continue;
            }
            head.extend_from_slice(&buf[..n]);
            let Some(end) = head.windows(4).position(|w| w == b"\r\n\r\n") else {
                // Cap the head we will buffer; beyond that, stream it as-is rather than grow.
                if head.len() > 64 * 1024 {
                    cw.write_all(&head).await?;
                    head_done = true;
                    head.clear();
                }
                continue;
            };
            let body_at = end + 4;
            let rewritten = force_close_on_response(&head[..body_at]);
            cw.write_all(&rewritten).await?;
            if body_at < head.len() {
                cw.write_all(&head[body_at..]).await?;
            }
            head_done = true;
            head.clear();
        }
        Ok::<(), std::io::Error>(())
    };
    let idle = async {
        loop {
            tokio::time::sleep(std::time::Duration::from_secs(10)).await;
            let quiet = started.elapsed().as_millis() as u64 - last.load(std::sync::atomic::Ordering::Relaxed);
            if quiet >= PROXY_IDLE.as_millis() as u64 {
                break;
            }
        }
    };
    tokio::pin!(c2u, u2c, idle);
    // Whichever side ends first decides: the backend finishing (its response is complete or it
    // hung up) gives the client a few seconds to take the tail and then closes, rather than
    // waiting on a client that keeps its half open; the client finishing just waits for the
    // backend. In every case the idle clock bounds the whole exchange.
    tokio::select! {
        _ = &mut c2u => {
            tokio::select! { _ = &mut u2c => {}, _ = &mut idle => {} }
        }
        _ = &mut u2c => {
            let _ = tokio::time::timeout(std::time::Duration::from_secs(5), &mut c2u).await;
        }
        _ = &mut idle => {}
    }
    Ok(())
}

/// Strip hop-by-hop keep-alive from a RESPONSE head and state `Connection: close`.
///
/// A 101 Switching Protocols response is left ALONE: its `Connection: Upgrade` is what makes the
/// WebSocket handshake valid, and rewriting it to `close` would break the very path this fix exists
/// to enable.
fn force_close_on_response(head: &[u8]) -> Vec<u8> {
    let text = String::from_utf8_lossy(head);
    let mut lines = text.split("\r\n");
    let Some(status) = lines.next() else { return head.to_vec() };
    if status.contains(" 101") {
        return head.to_vec();
    }
    let mut out = String::with_capacity(text.len() + 24);
    out.push_str(status);
    out.push_str("\r\n");
    for line in lines {
        if line.is_empty() {
            continue;
        }
        let lower = line.to_ascii_lowercase();
        if lower.starts_with("connection:") || lower.starts_with("keep-alive:") {
            continue;
        }
        out.push_str(line);
        out.push_str("\r\n");
    }
    out.push_str("Connection: close\r\n\r\n");
    out.into_bytes()
}

/// Adjust request head for a single-origin reverse proxy hop.
fn rewrite_proxy_head(head: &[u8], backend: &str) -> Vec<u8> {
    // `head` is everything read so far: the request head and possibly the start of the body. Only
    // the head is text; the body bytes after it are forwarded untouched.
    let head_len = request_head(head).len();
    let (head_bytes, rest) = head.split_at(head_len);
    let Ok(text) = std::str::from_utf8(head_bytes) else {
        return head.to_vec();
    };
    let Some(header_block) = text.strip_suffix("\r\n\r\n") else {
        return head.to_vec();
    };
    let lines: Vec<&str> = header_block.split("\r\n").collect();
    if lines.is_empty() {
        return head.to_vec();
    }
    // A protocol upgrade (the DERP WebSocket) is the one request whose `Connection` header is part
    // of the protocol: RFC 6455 requires `Connection: Upgrade` on the request, and a backend that
    // does not see it answers a 101 without it — which every browser then refuses ("'Connection'
    // header value must contain 'Upgrade'"). Native clients never checked, so only a browser
    // reaching the relay directly or through a pass-through front door ever saw this.
    let upgrading = lines.iter().skip(1).any(|l| l.to_ascii_lowercase().starts_with("upgrade:"));
    // request line stays; rewrite Host + Connection.
    let mut out = String::with_capacity(head.len() + 32);
    out.push_str(lines[0]);
    out.push_str("\r\n");
    let mut saw_host = false;
    let mut saw_conn = false;
    for line in lines.iter().skip(1) {
        if line.is_empty() {
            continue;
        }
        let lower = line.to_ascii_lowercase();
        if lower.starts_with("host:") {
            out.push_str("Host: ");
            out.push_str(backend);
            out.push_str("\r\n");
            saw_host = true;
            continue;
        }
        if lower.starts_with("connection:") {
            if upgrading {
                out.push_str(line);
                out.push_str("\r\n");
            } else {
                out.push_str("Connection: close\r\n");
            }
            saw_conn = true;
            continue;
        }
        // Drop hop-by-hop headers that confuse keep-alive pooling through free CF.
        if lower.starts_with("keep-alive:") || lower.starts_with("proxy-connection:") {
            continue;
        }
        out.push_str(line);
        out.push_str("\r\n");
    }
    if !saw_host {
        out.push_str("Host: ");
        out.push_str(backend);
        out.push_str("\r\n");
    }
    if !saw_conn {
        out.push_str(if upgrading { "Connection: Upgrade\r\n" } else { "Connection: close\r\n" });
    }
    out.push_str("\r\n");
    let mut out = out.into_bytes();
    out.extend_from_slice(rest);
    out
}

/// Extract the request-target path from a raw HTTP request head.
fn parse_request_path(head: &[u8]) -> Option<&str> {
    let text = std::str::from_utf8(request_head(head)).ok()?;
    let line = text.lines().next()?;
    // "GET /path HTTP/1.1"
    let mut parts = line.split_whitespace();
    let _method = parts.next()?;
    let target = parts.next()?;
    // Absolute-form request-target: "http://host/path" — rare for reverse proxies.
    if let Some(idx) = target.find("://") {
        let after = &target[idx + 3..];
        let path = after.find('/').map(|i| &after[i..]).unwrap_or("/");
        return Some(path);
    }
    Some(target)
}

fn parse_request_method(head: &[u8]) -> Option<&str> {
    let text = std::str::from_utf8(request_head(head)).ok()?;
    let line = text.lines().next()?;
    line.split_whitespace().next()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A request whose binary body arrived in the same read as its head is still routed by its
    /// head, and the body is forwarded byte for byte.
    #[test]
    fn a_binary_body_read_with_the_head_does_not_change_the_route_or_the_bytes() {
        let body: Vec<u8> = (0u8..=255).rev().cycle().take(900).collect();
        assert!(std::str::from_utf8(&body).is_err(), "the fixture must not be text");
        let mut buf = b"PUT /k/haven/media/img_abc HTTP/1.1\r\nHost: relay.example\r\nContent-Length: 900\r\n\
                        Authorization: Haven x\r\nConnection: keep-alive\r\n\r\n".to_vec();
        let head_len = buf.len();
        buf.extend_from_slice(&body);

        assert_eq!(parse_request_method(&buf), Some("PUT"));
        assert_eq!(parse_request_path(&buf), Some("/k/haven/media/img_abc"));
        assert_eq!(classify_path(parse_request_path(&buf).unwrap()), RouteKind::Media);
        assert_eq!(header_value(&buf, "content-length"), Some("900"));
        assert_eq!(request_head(&buf).len(), head_len);

        let out = rewrite_proxy_head(&buf, "127.0.0.1:8674");
        let split = out.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
        let head = std::str::from_utf8(&out[..split]).unwrap();
        assert!(head.starts_with("PUT /k/haven/media/img_abc HTTP/1.1\r\n"));
        assert!(head.contains("\r\nHost: 127.0.0.1:8674\r\n") && head.contains("\r\nConnection: close\r\n"));
        assert_eq!(&out[split..], &body[..], "the body is forwarded untouched");

        // A body that itself contains a blank line does not move the head boundary.
        let mut tricky = b"PUT /k/x HTTP/1.1\r\nHost: h\r\n\r\n".to_vec();
        tricky.extend_from_slice(b"\xff\r\n\r\nGET / HTTP/1.1\r\n\r\n");
        assert_eq!(parse_request_path(&tricky), Some("/k/x"));
        assert!(rewrite_proxy_head(&tricky, "b:1").ends_with(b"\xff\r\n\r\nGET / HTTP/1.1\r\n\r\n"));
    }

    #[test]
    fn a_request_line_that_is_not_text_has_no_path() {
        assert_eq!(parse_request_path(b"\xff\xfe\r\n\r\n"), None);
        assert_eq!(parse_request_path(b""), None);
    }

    /// A WebSocket upgrade keeps its `Connection: Upgrade` on the way to the backend (a browser
    /// refuses the 101 otherwise); every other request is still forced to `close`.
    #[test]
    fn an_upgrade_request_keeps_its_connection_header() {
        let ws = b"GET /relay HTTP/1.1\r\nHost: relay.example\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
                   Sec-WebSocket-Key: x\r\nKeep-Alive: 5\r\n\r\n";
        let out = String::from_utf8(rewrite_proxy_head(ws, "127.0.0.1:3340")).unwrap();
        assert!(out.contains("\r\nConnection: Upgrade\r\n"), "{out}");
        assert!(!out.contains("Connection: close") && !out.contains("Keep-Alive"));
        assert!(out.contains("\r\nHost: 127.0.0.1:3340\r\n") && out.contains("\r\nUpgrade: websocket\r\n"));

        // An upgrade that omitted the header gets the one the protocol requires.
        let bare = b"GET /relay HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n\r\n";
        assert!(String::from_utf8(rewrite_proxy_head(bare, "b:1")).unwrap().contains("\r\nConnection: Upgrade\r\n"));

        for plain in [
            &b"GET /k/haven/x HTTP/1.1\r\nHost: x\r\nConnection: keep-alive\r\n\r\n"[..],
            &b"GET /k/haven/x HTTP/1.1\r\nHost: x\r\n\r\n"[..],
        ] {
            let out = String::from_utf8(rewrite_proxy_head(plain, "b:1")).unwrap();
            assert!(out.contains("\r\nConnection: close\r\n") && !out.contains("keep-alive"), "{out}");
        }
    }

    /// The relay's "no logs are written" is absolute — there must be no way, not even an opt-in
    /// environment variable, to make the front door record requests. This file is the whole proxy:
    /// outside this test module it must not touch the filesystem or read the environment at all.
    #[test]
    fn the_front_door_cannot_write_a_request_log() {
        let source = include_str!("path_router.rs");
        let shipped = source.split("#[cfg(test)]\nmod tests {").next().unwrap();
        for forbidden in ["std::fs", "OpenOptions", "File::", "env::var", "tracing::", "log::", "println!", "eprintln!"] {
            assert!(!shipped.contains(forbidden), "path_router.rs must not use `{forbidden}` outside its tests");
        }
    }

    #[test]
    fn classifies_media() {
        assert_eq!(classify_path("/k/haven/media/x"), RouteKind::Media);
        assert_eq!(classify_path("/l/haven/mailbox/c"), RouteKind::Media);
        assert_eq!(classify_path("/n/haven/mailbox/c"), RouteKind::Media);
        assert_eq!(classify_path("/t/haven/mailbox/c"), RouteKind::Media);
        assert_eq!(classify_path("/k/x?q=1"), RouteKind::Media);
    }

    #[test]
    fn classifies_fabric() {
        assert_eq!(classify_path("/relay"), RouteKind::Fabric);
        assert_eq!(classify_path("/relay?token=x"), RouteKind::Fabric);
        assert_eq!(classify_path("/relay/extra"), RouteKind::Fabric);
        assert_eq!(classify_path("/derp"), RouteKind::Fabric);
        assert_eq!(classify_path("/derp/ws"), RouteKind::Fabric);
        assert_eq!(classify_path("/ping"), RouteKind::Fabric);
        assert_eq!(classify_path("/ping/"), RouteKind::Fabric);
    }

    #[test]
    fn classifies_status() {
        assert_eq!(classify_path("/"), RouteKind::Status);
        assert_eq!(classify_path("/_haven"), RouteKind::Status);
        assert_eq!(classify_path("/_haven/routes"), RouteKind::Status);
    }

    #[test]
    fn classifies_hairpin() {
        assert_eq!(classify_path("/webrtc"), RouteKind::Hairpin);
        assert_eq!(classify_path("/webrtc/hairpin"), RouteKind::Hairpin);
        assert_eq!(classify_path("/webrtc/hairpin?x=1"), RouteKind::Hairpin);
    }

    #[test]
    fn classifies_unknown() {
        assert_eq!(classify_path("/api/v1"), RouteKind::Unknown);
        assert_eq!(classify_path("/favicon.ico"), RouteKind::Unknown);
        assert_eq!(classify_path("/turn"), RouteKind::Unknown); // TURN is UDP, not HTTP
    }

    #[test]
    fn parse_path() {
        let h = b"GET /k/abc HTTP/1.1\r\nHost: x\r\n\r\n";
        assert_eq!(parse_request_path(h), Some("/k/abc"));
        let h2 = b"GET /relay HTTP/1.1\r\nHost: x\r\n\r\n";
        assert_eq!(parse_request_path(h2), Some("/relay"));
        let h3 = b"GET http://example.com/relay HTTP/1.1\r\n\r\n";
        assert_eq!(parse_request_path(h3), Some("/relay"));
        assert_eq!(parse_request_method(h), Some("GET"));
    }
}

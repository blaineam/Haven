//! The HTTP side: a small hand-written HTTP/1.1 server on tokio (as the relay's is), one request per
//! connection. It enforces, in this order and before any body is read: the sign-in attempt limit, the
//! bearer token, the request rate limit, the route, and the body size for that route.
//!
//! No CORS: no `Access-Control-*` header is ever sent and `OPTIONS` is not a route, so a web page cannot
//! drive the agent from a browser even if it learns the address. Every response is `no-store`.
//! Nothing here logs a request body, a header value, a token or a post's text.

use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::json;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::auth::TokenStore;
use crate::media;
use crate::multipart;
use crate::ratelimit::Limits;
use crate::service::{ApiError, Poster, Service};

pub const MAX_HEAD: usize = 16 * 1024;
pub const MAX_JSON_BODY: usize = 64 * 1024;
/// A video, its framing, and its text.
pub const MAX_MULTIPART_BODY: usize = media::MAX_VIDEO + 256 * 1024;
const HEAD_TIMEOUT: Duration = Duration::from_secs(10);
const IDLE_TIMEOUT: Duration = Duration::from_secs(30);
const BODY_TIMEOUT: Duration = Duration::from_secs(10 * 60);
/// Uploads held in memory at once.
const MAX_UPLOADS: usize = 2;
/// Open connections at once.
const MAX_CONNECTIONS: usize = 64;

/// Plain http is only for this computer. Anything else needs a certificate (or a front like `tailscale
/// serve`, which then reaches the agent over loopback).
pub fn check_bind(addr: SocketAddr, tls: bool) -> Result<(), String> {
    if tls || addr.ip().is_loopback() {
        Ok(())
    } else {
        Err(format!("refusing to listen on {addr} without TLS: plain http is only allowed on a loopback address (127.0.0.1 or ::1). Give --tls-cert and --tls-key, or listen on loopback and put `tailscale serve` or a tunnel in front."))
    }
}

pub struct Server<P: Poster> {
    pub service: Service<P>,
    pub tokens: TokenStore,
    limits: Mutex<Limits>,
    uploads: tokio::sync::Semaphore,
    connections: Arc<tokio::sync::Semaphore>,
}

struct Head {
    method: String,
    path: String,
    headers: Vec<(String, String)>,
}

impl Head {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str())
    }
}

struct Reply {
    status: u16,
    body: serde_json::Value,
    retry_after: Option<u64>,
    allow: Option<&'static str>,
}

impl Reply {
    fn ok(status: u16, body: serde_json::Value) -> Self {
        Self { status, body, retry_after: None, allow: None }
    }
    fn err(e: ApiError) -> Self {
        Self { status: e.status, body: json!({ "error": e.code, "message": e.message }), retry_after: e.retry_after, allow: None }
    }
    fn simple(status: u16, code: &'static str, message: &str) -> Self {
        Self::err(ApiError::new(status, code, message))
    }
}

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        201 => "Created",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        409 => "Conflict",
        413 => "Payload Too Large",
        422 => "Unprocessable Content",
        429 => "Too Many Requests",
        503 => "Service Unavailable",
        _ => "Internal Server Error",
    }
}

async fn write_reply<S: AsyncWrite + Unpin>(stream: &mut S, r: Reply) {
    let body = serde_json::to_vec(&r.body).unwrap_or_default();
    let mut head = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n",
        r.status,
        reason(r.status),
        body.len()
    );
    if let Some(s) = r.retry_after {
        head.push_str(&format!("Retry-After: {s}\r\n"));
    }
    if let Some(a) = r.allow {
        head.push_str(&format!("Allow: {a}\r\n"));
    }
    head.push_str("\r\n");
    let _ = stream.write_all(head.as_bytes()).await;
    let _ = stream.write_all(&body).await;
    let _ = stream.flush().await;
    let _ = stream.shutdown().await;
}

/// Read up to the blank line. Returns the head and whatever body bytes came with it.
async fn read_head<S: AsyncRead + Unpin>(stream: &mut S) -> Result<(Head, Vec<u8>), Reply> {
    let mut buf = Vec::with_capacity(2048);
    let mut chunk = [0u8; 2048];
    let end = loop {
        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break p;
        }
        if buf.len() > MAX_HEAD {
            return Err(Reply::simple(400, "bad_request", "The request head is too large."));
        }
        let n = match tokio::time::timeout(HEAD_TIMEOUT, stream.read(&mut chunk)).await {
            Ok(Ok(n)) if n > 0 => n,
            Ok(_) => return Err(Reply::simple(400, "bad_request", "The request was cut off.")),
            Err(_) => return Err(Reply::simple(408, "timeout", "No request arrived in time.")),
        };
        buf.extend_from_slice(&chunk[..n]);
    };
    let head_text = std::str::from_utf8(&buf[..end]).map_err(|_| Reply::simple(400, "bad_request", "The request head is not text."))?;
    let mut lines = head_text.split("\r\n");
    let start = lines.next().unwrap_or("");
    let mut parts = start.split(' ');
    let (method, target, version) = (parts.next().unwrap_or(""), parts.next().unwrap_or(""), parts.next().unwrap_or(""));
    if method.is_empty() || !target.starts_with('/') || !version.starts_with("HTTP/1.") || parts.next().is_some() {
        return Err(Reply::simple(400, "bad_request", "That is not an HTTP/1.1 request."));
    }
    let path = target.split(['?', '#']).next().unwrap_or("/").to_string();
    let mut headers = Vec::new();
    for l in lines {
        let Some((k, v)) = l.split_once(':') else { return Err(Reply::simple(400, "bad_request", "A header line is malformed.")) };
        if k.is_empty() || k.contains(' ') || k.starts_with('\t') {
            return Err(Reply::simple(400, "bad_request", "A header line is malformed."));
        }
        headers.push((k.to_ascii_lowercase(), v.trim().to_string()));
    }
    let rest = buf[end + 4..].to_vec();
    Ok((Head { method: method.to_string(), path, headers }, rest))
}

enum BodyLen {
    None,
    Fixed(usize),
    Chunked,
}

fn body_len(head: &Head) -> Result<BodyLen, Reply> {
    let te = head.header("transfer-encoding");
    let mut cls = head.headers.iter().filter(|(k, _)| k == "content-length").map(|(_, v)| v.as_str());
    let cl = cls.next();
    if cls.next().is_some_and(|other| Some(other) != cl) {
        return Err(Reply::simple(400, "bad_request", "Conflicting Content-Length headers."));
    }
    match (te, cl) {
        (Some(_), Some(_)) => Err(Reply::simple(400, "bad_request", "Both Transfer-Encoding and Content-Length were sent.")),
        (Some(t), None) if t.eq_ignore_ascii_case("chunked") => Ok(BodyLen::Chunked),
        (Some(_), None) => Err(Reply::simple(400, "bad_request", "Only chunked transfer encoding is understood.")),
        (None, Some(c)) => c.parse::<usize>().map(BodyLen::Fixed).map_err(|_| Reply::simple(400, "bad_request", "Content-Length is not a number.")),
        (None, None) => Ok(BodyLen::None),
    }
}

async fn read_some<S: AsyncRead + Unpin>(stream: &mut S, buf: &mut Vec<u8>, deadline: Instant) -> Result<usize, Reply> {
    let mut chunk = vec![0u8; 64 * 1024];
    let left = deadline.saturating_duration_since(Instant::now());
    if left.is_zero() {
        return Err(Reply::simple(408, "timeout", "The upload took too long."));
    }
    match tokio::time::timeout(IDLE_TIMEOUT.min(left), stream.read(&mut chunk)).await {
        Ok(Ok(0)) => Err(Reply::simple(400, "bad_request", "The upload was cut off.")),
        Ok(Ok(n)) => {
            buf.extend_from_slice(&chunk[..n]);
            Ok(n)
        }
        Ok(Err(_)) => Err(Reply::simple(400, "bad_request", "The upload was cut off.")),
        Err(_) => Err(Reply::simple(408, "timeout", "The upload stalled.")),
    }
}

/// Read the body, refusing anything over `limit` as soon as that is known.
async fn read_body<S: AsyncRead + Unpin>(stream: &mut S, head: &Head, mut have: Vec<u8>, limit: usize) -> Result<Vec<u8>, Reply> {
    let too_large = || Reply::simple(413, "too_large", "That request is too large.");
    let deadline = Instant::now() + BODY_TIMEOUT;
    match body_len(head)? {
        BodyLen::None => Ok(Vec::new()),
        BodyLen::Fixed(n) => {
            if n > limit {
                return Err(too_large());
            }
            while have.len() < n {
                read_some(stream, &mut have, deadline).await?;
            }
            have.truncate(n);
            Ok(have)
        }
        BodyLen::Chunked => {
            let mut out = Vec::new();
            loop {
                // size line
                let line_end = loop {
                    if let Some(p) = have.windows(2).position(|w| w == b"\r\n") {
                        break p;
                    }
                    if have.len() > 1024 {
                        return Err(Reply::simple(400, "bad_request", "A chunk header is malformed."));
                    }
                    read_some(stream, &mut have, deadline).await?;
                };
                let size_text = std::str::from_utf8(&have[..line_end]).unwrap_or("").split(';').next().unwrap_or("").trim().to_string();
                let size = usize::from_str_radix(&size_text, 16).map_err(|_| Reply::simple(400, "bad_request", "A chunk size is malformed."))?;
                have.drain(..line_end + 2);
                if size == 0 {
                    return Ok(out); // trailers, if any, are not read
                }
                if out.len() + size > limit {
                    return Err(too_large());
                }
                while have.len() < size + 2 {
                    read_some(stream, &mut have, deadline).await?;
                }
                out.extend_from_slice(&have[..size]);
                have.drain(..size + 2);
            }
        }
    }
}

fn percent_decode(s: &str) -> Option<String> {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' {
            let h = std::str::from_utf8(b.get(i + 1..i + 3)?).ok()?;
            out.push(u8::from_str_radix(h, 16).ok()?);
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

enum Route {
    Hello,
    Circles,
    Post(String),
    NotFound,
    WrongMethod(&'static str),
}

fn route(method: &str, path: &str) -> Route {
    match path {
        "/v1/hello" => return if method == "GET" { Route::Hello } else { Route::WrongMethod("GET") },
        "/v1/circles" => return if method == "GET" { Route::Circles } else { Route::WrongMethod("GET") },
        _ => {}
    }
    if let Some(rest) = path.strip_prefix("/v1/circles/") {
        if let Some(id) = rest.strip_suffix("/posts") {
            if !id.is_empty() && !id.contains('/') {
                return match (method, percent_decode(id)) {
                    ("POST", Some(id)) if !id.is_empty() && id.len() <= 200 && !id.chars().any(char::is_control) => Route::Post(id),
                    ("POST", _) => Route::NotFound,
                    _ => Route::WrongMethod("POST"),
                };
            }
        }
    }
    Route::NotFound
}

impl<P: Poster> Server<P> {
    pub fn new(service: Service<P>, tokens: TokenStore) -> Arc<Self> {
        Arc::new(Self {
            service,
            tokens,
            limits: Mutex::new(Limits::new(Instant::now())),
            uploads: tokio::sync::Semaphore::new(MAX_UPLOADS),
            connections: Arc::new(tokio::sync::Semaphore::new(MAX_CONNECTIONS)),
        })
    }

    /// Accept connections until the listener fails. `tls` wraps each one.
    pub async fn serve(self: Arc<Self>, listener: tokio::net::TcpListener, tls: Option<tokio_rustls::TlsAcceptor>) {
        loop {
            let Ok((tcp, peer)) = listener.accept().await else { continue };
            let Ok(permit) = self.connections.clone().try_acquire_owned() else {
                drop(tcp);
                continue;
            };
            let me = self.clone();
            let tls = tls.clone();
            tokio::spawn(async move {
                let _permit = permit;
                match tls {
                    Some(acceptor) => {
                        if let Ok(Ok(stream)) = tokio::time::timeout(HEAD_TIMEOUT, acceptor.accept(tcp)).await {
                            me.handle(stream, peer.ip()).await;
                        }
                    }
                    None => me.handle(tcp, peer.ip()).await,
                }
            });
        }
    }

    pub async fn handle<S: AsyncRead + AsyncWrite + Unpin>(&self, mut stream: S, peer: IpAddr) {
        let reply = match self.respond(&mut stream, peer).await {
            Ok(r) | Err(r) => r,
        };
        write_reply(&mut stream, reply).await;
    }

    async fn respond<S: AsyncRead + AsyncWrite + Unpin>(&self, stream: &mut S, peer: IpAddr) -> Result<Reply, Reply> {
        let (head, early) = read_head(stream).await?;
        // 1. Is the token right?  2. If not, has this peer used up its wrong guesses?  3. Is the rate fine?
        // A correct token is never turned away by the wrong-guess limiter: behind a loopback front
        // (`tailscale serve`, a reverse proxy) every client shares one peer address, so a stranger's
        // wrong guesses would otherwise lock the real user out. The token is 256 random bits, so
        // letting a right one through while the guess limiter is spent gives a guesser nothing.
        let now = Instant::now();
        let presented = TokenStore::bearer(head.header("authorization"));
        if !presented.is_some_and(|t| self.tokens.verify(t)) {
            if let Err(wait) = self.limits.lock().unwrap().may_try(peer, now) {
                return Err(busy(wait));
            }
            self.limits.lock().unwrap().record_failure(peer, now);
            return Err(Reply::simple(401, "token", "The token is wrong or was revoked."));
        }
        if let Err(wait) = self.limits.lock().unwrap().request(now) {
            return Err(busy(wait));
        }
        match route(&head.method, &head.path) {
            Route::Hello => Ok(Reply::ok(200, self.service.hello())),
            Route::Circles => Ok(Reply::ok(200, self.service.circles())),
            Route::WrongMethod(allow) => Err(Reply { allow: Some(allow), ..Reply::simple(405, "method", "That method is not allowed here.") }),
            Route::NotFound => Err(Reply::simple(404, "not_found", "Not found.")),
            Route::Post(circle) => self.post(stream, head, early, &circle).await,
        }
    }

    async fn post<S: AsyncRead + AsyncWrite + Unpin>(&self, stream: &mut S, head: Head, early: Vec<u8>, circle: &str) -> Result<Reply, Reply> {
        let key = head.header("idempotency-key").unwrap_or("").to_string();
        if !crate::service::valid_key(&key) {
            return Err(Reply::simple(400, "key", "An Idempotency-Key header (printable, up to 200 characters) is required."));
        }
        let ctype = head.header("content-type").unwrap_or("").to_string();
        let is_json = ctype.split(';').next().unwrap_or("").trim().eq_ignore_ascii_case("application/json");
        let boundary = multipart::boundary(&ctype);
        if !is_json && boundary.is_none() {
            return Err(Reply::simple(400, "bad_request", "Send application/json or multipart/form-data."));
        }
        // Hold an upload slot while a large body is in memory.
        let _slot = if is_json {
            None
        } else {
            Some(self.uploads.try_acquire().map_err(|_| Reply { retry_after: Some(5), ..Reply::simple(429, "busy", "Another upload is being received. Try again shortly.") })?)
        };
        let body = read_body(stream, &head, early, if is_json { MAX_JSON_BODY } else { MAX_MULTIPART_BODY }).await?;
        let (text, upload) = if is_json {
            let v: serde_json::Value = serde_json::from_slice(&body).map_err(|_| Reply::simple(400, "bad_request", "The body is not valid JSON."))?;
            let text = v.get("text").and_then(|t| t.as_str()).ok_or_else(|| Reply::simple(400, "bad_request", "The JSON needs a \"text\" string."))?;
            (text.to_string(), None)
        } else {
            let parsed = multipart::parse(&body, boundary.as_deref().unwrap()).map_err(|m| Reply::simple(400, "bad_request", m))?;
            (parsed.text, parsed.media.map(|m| (m.content_type, m.bytes.to_vec())))
        };
        drop(body);
        let (text, attach) = tokio::task::spawn_blocking(move || Service::<P>::prepare(text, upload))
            .await
            .map_err(|_| Reply::simple(500, "internal", "The request could not be processed."))?
            .map_err(Reply::err)?;
        match self.service.post(&key, circle, text, attach).await {
            Ok(p) => {
                // Fixed words only: never the text, the key, the circle or the id.
                log::info!(target: "haven_agent", "post {}", if p.created { "made" } else { "repeated, not made again" });
                Ok(Reply::ok(if p.created { 201 } else { 200 }, json!({ "id": p.id, "created": p.created })))
            }
            Err(e) => Err(Reply::err(e)),
        }
    }
}

fn busy(wait: Duration) -> Reply {
    Reply { retry_after: Some(wait.as_secs().max(1)), ..Reply::simple(429, "busy", "Too many requests. Wait a moment.") }
}

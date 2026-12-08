//! The agent over real sockets, with an in-memory Haven behind it: the contract's status codes, the
//! idempotency promise as a client sees it, and the security properties (token, limits, no CORS, no
//! plain http off loopback, no secrets in the log).

use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

use crate::auth::TokenStore;
use crate::http::{check_bind, Server};
use crate::journal::Journal;
use crate::service::fake::FakePoster;
use crate::service::Service;

struct Rig {
    addr: SocketAddr,
    token: String,
    poster: Arc<FakePoster>,
    dir: std::path::PathBuf,
    secs: Arc<AtomicU64>,
}

fn dir(tag: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("haven-agent-h-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn journal(path: &std::path::Path, secs: Arc<AtomicU64>) -> Arc<Journal> {
    Arc::new(Journal::open(path, Box::new(move || { let s = secs.load(Ordering::SeqCst); (s, s * 1000) })).unwrap())
}

async fn start_with(tag: &str, existing: Option<&Rig>) -> Rig {
    let (d, secs, poster, token) = match existing {
        Some(r) => (r.dir.clone(), r.secs.clone(), r.poster.clone(), r.token.clone()),
        None => {
            let d = dir(tag);
            let t = TokenStore::new(&d).create(1).unwrap();
            (d, Arc::new(AtomicU64::new(1_800_000_000)), FakePoster::new(), t)
        }
    };
    let service = Service::new(poster.clone(), journal(&d.join("idem.jsonl"), secs.clone()));
    let server = Server::new(service, TokenStore::new(&d));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(server.serve(listener, None));
    Rig { addr, token, poster, dir: d, secs }
}

async fn start(tag: &str) -> Rig {
    start_with(tag, None).await
}

struct Resp {
    status: u16,
    headers: Vec<(String, String)>,
    body: serde_json::Value,
}

impl Resp {
    fn header(&self, n: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(n)).map(|(_, v)| v.as_str())
    }
    fn code(&self) -> &str {
        self.body["error"].as_str().unwrap_or("")
    }
}

async fn raw(addr: SocketAddr, request: Vec<u8>) -> Resp {
    let mut s = TcpStream::connect(addr).await.unwrap();
    let _ = s.write_all(&request).await;
    let mut out = Vec::new();
    let _ = s.read_to_end(&mut out).await;
    let split = out.windows(4).position(|w| w == b"\r\n\r\n").expect("a response head");
    let head = String::from_utf8_lossy(&out[..split]).to_string();
    let mut lines = head.split("\r\n");
    let status: u16 = lines.next().unwrap().split(' ').nth(1).unwrap().parse().unwrap();
    let headers = lines.filter_map(|l| l.split_once(':')).map(|(k, v)| (k.trim().to_string(), v.trim().to_string())).collect();
    let body = serde_json::from_slice(&out[split + 4..]).unwrap_or(serde_json::Value::Null);
    Resp { status, headers, body }
}

fn req(method: &str, path: &str, headers: &[(&str, &str)], body: &[u8]) -> Vec<u8> {
    let mut r = format!("{method} {path} HTTP/1.1\r\nHost: agent\r\n");
    for (k, v) in headers {
        r.push_str(&format!("{k}: {v}\r\n"));
    }
    if !body.is_empty() || method == "POST" {
        r.push_str(&format!("Content-Length: {}\r\n", body.len()));
    }
    r.push_str("\r\n");
    let mut out = r.into_bytes();
    out.extend_from_slice(body);
    out
}

async fn get(rig: &Rig, path: &str) -> Resp {
    raw(rig.addr, req("GET", path, &[("Authorization", &format!("Bearer {}", rig.token))], b"")).await
}

async fn post_json(rig: &Rig, circle: &str, key: &str, text: &str) -> Resp {
    let body = serde_json::json!({ "text": text }).to_string();
    raw(rig.addr, req("POST", &format!("/v1/circles/{circle}/posts"), &[("Authorization", &format!("Bearer {}", rig.token)), ("Idempotency-Key", key), ("Content-Type", "application/json")], body.as_bytes())).await
}

fn multipart(parts: &[(&str, Option<&str>, &[u8])]) -> Vec<u8> {
    let mut out = Vec::new();
    for (name, ct, data) in parts {
        out.extend(b"--BND\r\n");
        out.extend(format!("Content-Disposition: form-data; name=\"{name}\"{}\r\n", if ct.is_some() { "; filename=\"f\"" } else { "" }).as_bytes());
        if let Some(ct) = ct {
            out.extend(format!("Content-Type: {ct}\r\n").as_bytes());
        }
        out.extend(b"\r\n");
        out.extend(*data);
        out.extend(b"\r\n");
    }
    out.extend(b"--BND--\r\n");
    out
}

async fn post_multipart(rig: &Rig, circle: &str, key: &str, body: &[u8]) -> Resp {
    raw(rig.addr, req("POST", &format!("/v1/circles/{circle}/posts"), &[("Authorization", &format!("Bearer {}", rig.token)), ("Idempotency-Key", key), ("Content-Type", "multipart/form-data; boundary=BND")], body)).await
}

fn png() -> Vec<u8> {
    let img = image::RgbImage::from_fn(20, 20, |x, y| image::Rgb([(x * 9) as u8, (y * 9) as u8, 50]));
    let mut out = Vec::new();
    image::DynamicImage::ImageRgb8(img).write_to(&mut std::io::Cursor::new(&mut out), image::ImageFormat::Png).unwrap();
    out
}

fn mp4() -> Vec<u8> {
    let mut v = vec![0, 0, 0, 0x18];
    v.extend(b"ftypmp42");
    v.extend([0u8; 32]);
    v
}

// ---- the contract -------------------------------------------------------------------------------

#[tokio::test]
async fn hello_and_circles_follow_the_contract() {
    let rig = start("hello").await;
    let h = get(&rig, "/v1/hello").await;
    assert_eq!(h.status, 200);
    assert_eq!(h.body, serde_json::json!({ "agent": "haven-agent", "api": 1, "device": "Test agent", "account": "ab12cd34" }));
    let c = get(&rig, "/v1/circles").await;
    assert_eq!(c.body["circles"][0], serde_json::json!({ "id": "default", "name": "Family", "members": 5 }));
    assert_eq!(c.body["circles"].as_array().unwrap().len(), 2);
}

#[tokio::test]
async fn a_post_is_201_then_200_with_the_same_id() {
    let rig = start("post").await;
    let a = post_json(&rig, "default", "shoutfetti-1-9", "Fresh bread today!").await;
    assert_eq!((a.status, &a.body["created"]), (201, &serde_json::json!(true)));
    let b = post_json(&rig, "default", "shoutfetti-1-9", "Fresh bread today!").await;
    assert_eq!((b.status, &b.body["created"]), (200, &serde_json::json!(false)));
    assert_eq!(a.body["id"], b.body["id"]);
    assert_eq!(rig.poster.sent_count(), 1);
}

#[tokio::test]
async fn the_error_table() {
    let rig = start("errors").await;
    let auth = format!("Bearer {}", rig.token);
    // token
    let r = raw(rig.addr, req("GET", "/v1/circles", &[], b"")).await;
    assert_eq!((r.status, r.code()), (401, "token"));
    let r = raw(rig.addr, req("GET", "/v1/circles", &[("Authorization", "Bearer hva_wrong")], b"")).await;
    assert_eq!((r.status, r.code()), (401, "token"));
    // no_circle
    let r = post_json(&rig, "nope", "k1", "x").await;
    assert_eq!((r.status, r.code()), (404, "no_circle"));
    // not_member
    *rig.poster.refuse.lock().unwrap() = Some(crate::service::PostError::NotMember);
    let r = post_json(&rig, "default", "k2", "x").await;
    assert_eq!((r.status, r.code()), (409, "not_member"));
    // offline, with Retry-After
    rig.poster.ready.store(false, Ordering::SeqCst);
    let r = post_json(&rig, "default", "k3", "x").await;
    assert_eq!((r.status, r.code(), r.header("retry-after")), (503, "offline", Some("60")));
    rig.poster.ready.store(true, Ordering::SeqCst);
    // too_large: JSON
    let big = serde_json::json!({ "text": "x".repeat(70_000) }).to_string();
    let r = raw(rig.addr, req("POST", "/v1/circles/default/posts", &[("Authorization", &auth), ("Idempotency-Key", "k4"), ("Content-Type", "application/json")], big.as_bytes())).await;
    assert_eq!((r.status, r.code()), (413, "too_large"));
    // too_large: a multipart body declared far over the limit is refused before any of it is read
    let r = raw(rig.addr, b"POST /v1/circles/default/posts HTTP/1.1\r\nHost: a\r\nIdempotency-Key: k5\r\nContent-Type: multipart/form-data; boundary=BND\r\nContent-Length: 999999999999\r\nAuthorization: ".to_vec().into_iter().chain(auth.bytes()).chain(b"\r\n\r\n".iter().copied()).collect()).await;
    assert_eq!((r.status, r.code()), (413, "too_large"));
    // key required
    let r = raw(rig.addr, req("POST", "/v1/circles/default/posts", &[("Authorization", &auth), ("Content-Type", "application/json")], b"{\"text\":\"x\"}")).await;
    assert_eq!((r.status, r.code()), (400, "key"));
    // other
    assert_eq!(get(&rig, "/v1/nothing").await.status, 404);
    assert_eq!(raw(rig.addr, req("POST", "/v1/circles", &[("Authorization", &auth)], b"")).await.status, 405);
    assert_eq!(rig.poster.count(), 0);
}

#[tokio::test]
async fn pictures_and_videos_post_with_their_text_and_one_file_only() {
    let rig = start("media").await;
    let ok = post_multipart(&rig, "c-7f3a", "m1", &multipart(&[("text", None, b"Look"), ("media", Some("image/png"), &png())])).await;
    assert_eq!(ok.status, 201);
    let vid = post_multipart(&rig, "c-7f3a", "m2", &multipart(&[("text", None, b"Clip"), ("media", Some("video/mp4"), &mp4())])).await;
    assert_eq!(vid.status, 201);
    let two = post_multipart(&rig, "c-7f3a", "m3", &multipart(&[("media", Some("image/png"), &png()), ("media", Some("image/png"), &png())])).await;
    assert_eq!((two.status, two.code()), (400, "bad_request"));
    let gif = post_multipart(&rig, "c-7f3a", "m4", &multipart(&[("media", Some("image/gif"), b"GIF89a")])).await;
    assert_eq!((gif.status, gif.code()), (400, "bad_media"));
    let liar = post_multipart(&rig, "c-7f3a", "m5", &multipart(&[("media", Some("image/png"), b"<html>")])).await;
    assert_eq!((liar.status, liar.code()), (400, "bad_media"));
    assert_eq!(rig.poster.count(), 2);
    // A picture repeated with its key is not posted again.
    let again = post_multipart(&rig, "c-7f3a", "m1", &multipart(&[("text", None, b"Look"), ("media", Some("image/png"), &png())])).await;
    assert_eq!((again.status, &again.body["created"]), (200, &serde_json::json!(false)));
    assert_eq!(rig.poster.count(), 2);
}

#[tokio::test]
async fn a_chunked_body_is_accepted_up_to_the_same_limits() {
    let rig = start("chunked").await;
    let body = br#"{"text":"chunky"}"#;
    let mut r = format!("POST /v1/circles/default/posts HTTP/1.1\r\nHost: a\r\nAuthorization: Bearer {}\r\nIdempotency-Key: ch1\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n", rig.token).into_bytes();
    r.extend(format!("{:x}\r\n", body.len()).as_bytes());
    r.extend(body);
    r.extend(b"\r\n0\r\n\r\n");
    assert_eq!(raw(rig.addr, r).await.status, 201);
    // Both framings at once is request smuggling: refused.
    let both = format!("POST /v1/circles/default/posts HTTP/1.1\r\nHost: a\r\nAuthorization: Bearer {}\r\nIdempotency-Key: ch2\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n", rig.token);
    assert_eq!(raw(rig.addr, both.into_bytes()).await.status, 400);
    assert_eq!(rig.poster.count(), 1);
}

// ---- the property: one key, one post ------------------------------------------------------------

#[tokio::test]
async fn the_answer_is_dropped_and_the_client_retries_over_a_new_connection() {
    let rig = start("dropped").await;
    // The client sends the request and hangs up without reading the answer.
    let body = br#"{"text":"Dropped answer"}"#;
    let mut s = TcpStream::connect(rig.addr).await.unwrap();
    s.write_all(&req("POST", "/v1/circles/default/posts", &[("Authorization", &format!("Bearer {}", rig.token)), ("Idempotency-Key", "shoutfetti-7-3"), ("Content-Type", "application/json")], body)).await.unwrap();
    drop(s);
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    let retry = post_json(&rig, "default", "shoutfetti-7-3", "Dropped answer").await;
    assert_eq!((retry.status, &retry.body["created"]), (200, &serde_json::json!(false)));
    assert_eq!(rig.poster.sent_count(), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn identical_requests_racing_over_sockets_make_one_post() {
    let mut rig = start("race").await;
    // Slow the engine down so the requests really overlap.
    {
        let mut p = FakePoster::new();
        Arc::get_mut(&mut p).unwrap().delay_ms = 40;
        let d = rig.dir.clone();
        let service = Service::new(p.clone(), journal(&d.join("idem.jsonl"), rig.secs.clone()));
        let server = Server::new(service, TokenStore::new(&d));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        rig.addr = listener.local_addr().unwrap();
        rig.poster = p;
        tokio::spawn(server.serve(listener, None));
    }
    let rig = Arc::new(rig);
    let mut tasks = Vec::new();
    for _ in 0..12 {
        let rig = rig.clone();
        tasks.push(tokio::spawn(async move { post_json(&rig, "default", "shoutfetti-race", "Once").await }));
    }
    let mut created = 0;
    let mut ids = std::collections::BTreeSet::new();
    for t in tasks {
        let r = t.await.unwrap();
        assert!(r.status == 200 || r.status == 201, "status {}", r.status);
        created += (r.status == 201) as usize;
        ids.insert(r.body["id"].as_str().unwrap().to_string());
    }
    assert_eq!(created, 1);
    assert_eq!(ids.len(), 1);
    assert_eq!(rig.poster.sent_count(), 1);
}

#[tokio::test]
async fn a_restarted_agent_still_knows_the_key() {
    let rig = start("restart").await;
    let first = post_json(&rig, "default", "shoutfetti-9-1", "Hello").await;
    // A brand new server, journal re-read from disk, same Haven behind it.
    let rig2 = start_with("restart", Some(&rig)).await;
    let again = post_json(&rig2, "default", "shoutfetti-9-1", "Hello").await;
    assert_eq!((again.status, &again.body["created"]), (200, &serde_json::json!(false)));
    assert_eq!(first.body["id"], again.body["id"]);
    assert_eq!(rig.poster.sent_count(), 1);
}

// ---- security -----------------------------------------------------------------------------------

#[tokio::test]
async fn too_many_requests_get_429_with_retry_after() {
    let rig = start("rate").await;
    let mut limited = None;
    for _ in 0..80 {
        let r = get(&rig, "/v1/hello").await;
        if r.status == 429 {
            limited = Some(r);
            break;
        }
    }
    let r = limited.expect("the 61st request in a burst is limited");
    assert_eq!(r.code(), "busy");
    assert!(r.header("retry-after").unwrap().parse::<u64>().unwrap() >= 1);
}

#[tokio::test]
async fn guessing_tokens_is_slowed_but_the_right_token_is_never_locked_out() {
    let rig = start("guess").await;
    let mut statuses = Vec::new();
    for i in 0..12 {
        let r = raw(rig.addr, req("GET", "/v1/hello", &[("Authorization", &format!("Bearer guess{i}"))], b"")).await;
        statuses.push(r.status);
    }
    assert!(statuses.iter().take(8).all(|s| *s == 401));
    assert!(statuses.iter().skip(9).all(|s| *s == 429), "{statuses:?}");
    // The right token still works: behind a loopback front every client shares one peer address, so
    // someone else's wrong guesses must not lock the real user out (the token is 256 random bits).
    assert_eq!(get(&rig, "/v1/hello").await.status, 200);
    // …and more wrong guesses are still slowed.
    let r = raw(rig.addr, req("GET", "/v1/hello", &[("Authorization", "Bearer nope")], b"")).await;
    assert_eq!(r.status, 429);
}

#[tokio::test]
async fn no_cors_headers_ever_and_a_browser_preflight_gets_nothing() {
    let rig = start("cors").await;
    let pre = raw(rig.addr, req("OPTIONS", "/v1/circles/default/posts", &[("Origin", "https://evil.example"), ("Access-Control-Request-Method", "POST"), ("Access-Control-Request-Headers", "authorization")], b"")).await;
    assert_eq!(pre.status, 401);
    assert!(!pre.headers.iter().any(|(k, _)| k.to_ascii_lowercase().starts_with("access-control")));
    let auth = format!("Bearer {}", rig.token);
    let ok = raw(rig.addr, req("GET", "/v1/hello", &[("Origin", "https://evil.example"), ("Authorization", &auth)], b"")).await;
    assert!(!ok.headers.iter().any(|(k, _)| k.to_ascii_lowercase().starts_with("access-control")));
    assert_eq!(ok.header("cache-control"), Some("no-store"));
    let opt = raw(rig.addr, req("OPTIONS", "/v1/circles", &[("Origin", "https://evil.example"), ("Authorization", &auth)], b"")).await;
    assert_eq!(opt.status, 405);
    assert!(!opt.headers.iter().any(|(k, _)| k.to_ascii_lowercase().starts_with("access-control")));
}

#[test]
fn plain_http_is_only_for_loopback() {
    assert!(check_bind("127.0.0.1:8787".parse().unwrap(), false).is_ok());
    assert!(check_bind("[::1]:8787".parse().unwrap(), false).is_ok());
    assert!(check_bind("0.0.0.0:8787".parse().unwrap(), false).is_err());
    assert!(check_bind("192.168.1.20:8787".parse().unwrap(), false).is_err());
    assert!(check_bind("[::]:8787".parse().unwrap(), false).is_err());
    assert!(check_bind("0.0.0.0:8787".parse().unwrap(), true).is_ok(), "with a certificate it may");
}

#[tokio::test]
async fn https_works_with_a_certificate_and_the_token_is_still_required() {
    let d = dir("tls");
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".to_string()]).unwrap();
    std::fs::write(d.join("cert.pem"), cert.cert.pem()).unwrap();
    std::fs::write(d.join("key.pem"), cert.signing_key.serialize_pem()).unwrap();
    let acceptor = crate::tls::acceptor(&d.join("cert.pem"), &d.join("key.pem")).unwrap();
    let token = TokenStore::new(&d).create(1).unwrap();
    let service = Service::new(FakePoster::new(), journal(&d.join("idem.jsonl"), Arc::new(AtomicU64::new(1_800_000_000))));
    let server = Server::new(service, TokenStore::new(&d));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(server.serve(listener, Some(acceptor)));

    let mut roots = rustls::RootCertStore::empty();
    roots.add(cert.cert.der().clone()).unwrap();
    let config = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions().unwrap()
        .with_root_certificates(roots)
        .with_no_client_auth();
    let connector = tokio_rustls::TlsConnector::from(Arc::new(config));
    for (auth, want) in [(format!("Bearer {token}"), 200u16), ("Bearer hva_nope".to_string(), 401)] {
        let tcp = TcpStream::connect(addr).await.unwrap();
        let mut tls = connector.connect(rustls::pki_types::ServerName::try_from("localhost").unwrap(), tcp).await.unwrap();
        tls.write_all(&req("GET", "/v1/hello", &[("Authorization", &auth)], b"")).await.unwrap();
        let mut out = Vec::new();
        let _ = tls.read_to_end(&mut out).await;
        assert!(String::from_utf8_lossy(&out).starts_with(&format!("HTTP/1.1 {want}")));
    }
}

/// A log sink that remembers everything written to it.
struct Capture(Arc<Mutex<Vec<u8>>>);

impl log::Log for Capture {
    fn enabled(&self, _: &log::Metadata) -> bool {
        true
    }
    fn log(&self, r: &log::Record) {
        // Same filter as the agent's own logger.
        if r.target().starts_with("haven_agent") {
            self.0.lock().unwrap().extend(format!("{} {}\n", r.level(), r.args()).into_bytes());
        }
    }
    fn flush(&self) {}
}

#[tokio::test]
async fn nothing_secret_reaches_the_log_and_the_token_is_not_in_args_or_env() {
    let sink = Arc::new(Mutex::new(Vec::new()));
    let _ = log::set_logger(Box::leak(Box::new(Capture(sink.clone()))));
    log::set_max_level(log::LevelFilter::Trace);
    let rig = start("log").await;
    let secret_text = "MY-SECRET-POST-TEXT-7731";
    post_json(&rig, "default", "key-SECRET-KEY-5521", secret_text).await;
    post_json(&rig, "default", "key-SECRET-KEY-5521", secret_text).await;
    post_multipart(&rig, "default", "key-2", &multipart(&[("text", None, secret_text.as_bytes()), ("media", Some("image/png"), &png())])).await;
    raw(rig.addr, req("GET", "/v1/hello", &[("Authorization", "Bearer hva_WRONG-TOKEN-9921")], b"")).await;
    get(&rig, "/v1/hello").await;
    let logged = String::from_utf8(sink.lock().unwrap().clone()).unwrap();
    assert!(logged.contains("post made"), "the log works at all: {logged:?}");
    for secret in [secret_text, "SECRET-KEY-5521", &rig.token, "WRONG-TOKEN-9921", "default"] {
        assert!(!logged.contains(secret), "{secret} leaked into the log");
    }
    // The token is never in the process's arguments or environment.
    assert!(!std::env::args().any(|a| a.contains(&rig.token)));
    assert!(!std::env::vars().any(|(_, v)| v.contains(&rig.token)));
    // And the data folder holds only its hash.
    for e in std::fs::read_dir(&rig.dir).unwrap().flatten() {
        if e.path().is_file() {
            let text = String::from_utf8_lossy(&std::fs::read(e.path()).unwrap()).to_string();
            assert!(!text.contains(&rig.token), "{:?} holds the token", e.path());
            assert!(!text.contains(secret_text), "{:?} holds the post text", e.path());
        }
    }
}

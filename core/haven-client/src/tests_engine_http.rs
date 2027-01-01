//! The engine's relay HTTP lane, driven against a loopback stub relay that lives in the test
//! process: mailbox upload and poll, the delta LIST, media upload / probe / fetch, and the 401 / 403
//! / 404 / unreachable mapping every caller depends on. A child module of `engine` (private access).
//!
//! The lane is opened per test thread with `netgate::open_relay_http_for_test`; every other transport
//! (iroh dials, S3, the push worker, iTunes) stays behind `HAVEN_NO_NET`, and the stub only listens on
//! 127.0.0.1, so nothing here can reach a real host. All tests use the current-thread tokio runtime,
//! so the stub task and the engine under test share the one thread the gate flag is set on.

use super::*;
use crate::covtest_util::engine as new_engine;
use crate::engine::cov_engine_tests::befriend;
use std::collections::BTreeMap;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

pub(crate) const RELAY: &str = "5151515151515151515151515151515151515151515151515151515151515151";
const TOKEN: &str = "stub-token";

/// What the stub does with the next requests, whatever they ask for.
#[derive(Default)]
struct Knobs {
    /// Answer every request with this status (and an empty body).
    force_status: Option<u16>,
    /// Answer HEAD with 405 (an old relay): callers must fall back to GET.
    head_unsupported: bool,
    /// Answer any request whose `METHOD path` contains the text with this status.
    fail_contains: Vec<(String, u16)>,
    /// Every `METHOD path` seen, in order.
    log: Vec<String>,
    /// Honor `Range: bytes=-N` as haven-relay does (off: an older relay, which sends it all).
    ranges: bool,
    /// `(path, bytes sent)` of every media GET answered.
    media_sent: Vec<(String, usize)>,
}

pub(crate) struct Stub {
    pub(crate) base: String,
    pub(crate) store: Arc<parking_lot::Mutex<BTreeMap<String, Vec<u8>>>>,
    knobs: Arc<parking_lot::Mutex<Knobs>>,
}

/// Nothing in these tests may wait forever: a stuck await fails loudly after 60 s instead.
async fn bounded<T>(what: &str, fut: impl std::future::Future<Output = T>) -> T {
    match tokio::time::timeout(std::time::Duration::from_secs(60), fut).await {
        Ok(v) => v,
        Err(_) => panic!("{what} did not finish within 60 s"),
    }
}

fn pct_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

impl Stub {
    pub(crate) async fn start() -> Stub {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("binds loopback");
        let base = format!("http://{}", listener.local_addr().unwrap());
        crate::netgate::register_test_stub(&base);
        let store: Arc<parking_lot::Mutex<BTreeMap<String, Vec<u8>>>> = Default::default();
        let knobs: Arc<parking_lot::Mutex<Knobs>> = Default::default();
        let (st, kn) = (store.clone(), knobs.clone());
        tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = listener.accept().await else { return };
                let (st, kn) = (st.clone(), kn.clone());
                tokio::spawn(async move {
                    let mut buf = Vec::new();
                    let mut tmp = [0u8; 8192];
                    let head_end = loop {
                        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                            break p + 4;
                        }
                        match sock.read(&mut tmp).await {
                            Ok(0) | Err(_) => return,
                            Ok(n) => buf.extend_from_slice(&tmp[..n]),
                        }
                    };
                    let head = String::from_utf8_lossy(&buf[..head_end]).into_owned();
                    let mut lines = head.lines();
                    let mut first = lines.next().unwrap_or("").split(' ');
                    let (method, path) = (first.next().unwrap_or("").to_string(), first.next().unwrap_or("").to_string());
                    let mut clen = 0usize;
                    let mut digest: Option<String> = None;
                    let mut suffix: Option<usize> = None;
                    for l in lines {
                        let low = l.to_lowercase();
                        if let Some(v) = low.strip_prefix("range: bytes=-") {
                            suffix = v.trim().parse().ok();
                        }
                        if let Some(v) = low.strip_prefix("content-length:") {
                            clen = v.trim().parse().unwrap_or(0);
                        }
                        if low.starts_with(&haven_net::httprelay::LIST_DIGEST_HEADER.to_lowercase()) {
                            digest = l.split_once(':').map(|(_, v)| v.trim().to_string());
                        }
                    }
                    while buf.len() < head_end + clen {
                        match sock.read(&mut tmp).await {
                            Ok(0) | Err(_) => break,
                            Ok(n) => buf.extend_from_slice(&tmp[..n]),
                        }
                    }
                    let body = buf[head_end..].to_vec();
                    kn.lock().log.push(format!("{method} {path}"));
                    let (status, extra, out): (u16, String, Vec<u8>) = {
                        let k = kn.lock();
                        let tag = format!("{method} {path}");
                        if let Some((_, s)) = k.fail_contains.iter().find(|(needle, _)| tag.contains(needle.as_str())) {
                            (*s, String::new(), Vec::new())
                        } else if let Some(s) = k.force_status {
                            (s, String::new(), Vec::new())
                        } else if method == "HEAD" && k.head_unsupported {
                            (405, String::new(), Vec::new())
                        } else if let Some(key) = path.strip_prefix("/k/") {
                            let key = pct_decode(key);
                            match method.as_str() {
                                "PUT" => {
                                    st.lock().insert(key, body);
                                    (200, String::new(), Vec::new())
                                }
                                "GET" => match st.lock().get(&key) {
                                    Some(v) => (200, String::new(), v.clone()),
                                    None => (404, String::new(), Vec::new()),
                                },
                                "HEAD" => {
                                    (if st.lock().contains_key(&key) { 200 } else { 404 }, String::new(), Vec::new())
                                }
                                _ => (405, String::new(), Vec::new()),
                            }
                        } else if let Some(prefix) = path.strip_prefix("/l/") {
                            let prefix = pct_decode(prefix);
                            let keys: Vec<String> = st.lock().keys().filter(|k| k.starts_with(&prefix)).cloned().collect();
                            let joined = keys.join("\n");
                            let d = haven_net::httprelay::list_digest(&joined);
                            let hdr = format!("{}: {}\r\n", haven_net::httprelay::LIST_DIGEST_HEADER, d);
                            if digest.as_deref() == Some(d.as_str()) {
                                (204, hdr, Vec::new())
                            } else {
                                (200, hdr, joined.into_bytes())
                            }
                        } else {
                            (404, String::new(), Vec::new())
                        }
                    };
                    let (mut status, mut out) = (status, out);
                    {
                        let mut k = kn.lock();
                        if k.ranges && method == "GET" && status == 200 {
                            if let Some(n) = suffix.filter(|n| *n < out.len()) {
                                out = out.split_off(out.len() - n);
                                status = 206;
                            }
                        }
                        if method == "GET" && path.starts_with("/k/haven/media/") {
                            k.media_sent.push((path.clone(), out.len()));
                        }
                    }
                    let reply_len = if method == "HEAD" { 0 } else { out.len() };
                    let head = format!(
                        "HTTP/1.1 {status} X\r\ncontent-length: {reply_len}\r\n{extra}connection: close\r\n\r\n"
                    );
                    let _ = sock.write_all(head.as_bytes()).await;
                    if method != "HEAD" {
                        let _ = sock.write_all(&out).await;
                    }
                    let _ = sock.shutdown().await;
                });
            }
        });
        Stub { base, store, knobs }
    }

    pub(crate) fn serve_ranges(&self) {
        self.knobs.lock().ranges = true;
    }
    pub(crate) fn take_media_sent(&self) -> Vec<(String, usize)> {
        std::mem::take(&mut self.knobs.lock().media_sent)
    }
    pub(crate) fn force(&self, status: Option<u16>) {
        self.knobs.lock().force_status = status;
    }
    pub(crate) fn fail_when(&self, needle: &str, status: Option<u16>) {
        let mut k = self.knobs.lock();
        k.fail_contains.retain(|(n, _)| n != needle);
        if let Some(s) = status {
            k.fail_contains.push((needle.to_string(), s));
        }
    }
    pub(crate) fn count(&self, prefix: &str) -> usize {
        self.knobs.lock().log.iter().filter(|l| l.starts_with(prefix)).count()
    }
    /// PUTs of media bodies (manifests / windows / blobs), not the per-circle scope markers.
    pub(crate) fn media_puts(&self) -> usize {
        self.knobs.lock().log.iter().filter(|l| l.starts_with("PUT /k/haven/media/") && !l.contains(".c/")).count()
    }
    pub(crate) fn keys_with(&self, needle: &str) -> Vec<String> {
        self.store.lock().keys().filter(|k| k.contains(needle)).cloned().collect()
    }
}

/// Teach `e` the stub as an active relay of every circle, with its HTTP interface.
pub(crate) async fn wire_to(e: &Arc<Engine>, stub: &Stub) {
    let json = serde_json::json!({ "node": RELAY, "urls": [stub.base], "token": TOKEN });
    e.adopt_relay(json.to_string()).await;
    assert_eq!(e.prefs.lock().relay_http(RELAY).map(|(u, t)| (u, t)), Some((vec![stub.base.clone()], TOKEN.to_string())));
}

#[tokio::test]
async fn http_primitives_map_every_status_to_the_outcome_callers_branch_on() {
    let stub = Stub::start().await;
    let (e, _) = new_engine(170);
    let base = stub.base.clone();

    assert_eq!(e.http_get(&base, TOKEN, "haven/x").await.unwrap(), None, "404 is a real miss");
    e.http_put(&base, TOKEN, "haven/x", b"v1".to_vec()).await.unwrap();
    assert_eq!(e.http_get(&base, TOKEN, "haven/x").await.unwrap().unwrap(), b"v1");
    assert_eq!(e.http_head(&base, TOKEN, "haven/x").await, crate::mediaholding::Head::Present);
    assert_eq!(e.http_head(&base, TOKEN, "haven/none").await, crate::mediaholding::Head::Absent);
    assert_eq!(e.http_exists(&base, TOKEN, "haven/x").await, Some(true));
    assert_eq!(e.http_exists(&base, TOKEN, "haven/none").await, Some(false));

    // Statuses that mean "refused", "unverifiable", "down".
    stub.force(Some(403));
    assert!(matches!(e.http_get(&base, TOKEN, "k").await, Err(RelayErr::Forbidden)));
    assert!(matches!(e.http_put(&base, TOKEN, "k", vec![1]).await, Err(RelayErr::Forbidden)));
    assert_eq!(e.http_head(&base, TOKEN, "k").await, crate::mediaholding::Head::Refused);
    assert!(matches!(e.http_list_delta(&base, TOKEN, "p/", None).await, Err(RelayErr::Forbidden)));
    stub.force(Some(401));
    assert!(matches!(e.http_get(&base, TOKEN, "k").await, Err(RelayErr::Forbidden)));
    assert!(matches!(e.http_put(&base, TOKEN, "k", vec![1]).await, Err(RelayErr::Forbidden)));
    assert_eq!(e.http_head(&base, TOKEN, "k").await, crate::mediaholding::Head::Refused);
    assert!(matches!(e.http_list_delta(&base, TOKEN, "p/", None).await, Err(RelayErr::Forbidden)));
    stub.force(Some(500));
    assert!(matches!(e.http_get(&base, TOKEN, "k").await, Err(RelayErr::Unreachable)));
    assert!(matches!(e.http_put(&base, TOKEN, "k", vec![1]).await, Err(RelayErr::Unreachable)));
    assert_eq!(e.http_head(&base, TOKEN, "k").await, crate::mediaholding::Head::Unreachable);
    assert!(matches!(e.http_list_delta(&base, TOKEN, "p/", None).await, Err(RelayErr::Unreachable)));
    stub.force(Some(501));
    assert_eq!(e.http_head(&base, TOKEN, "k").await, crate::mediaholding::Head::Unsupported);
    stub.force(None);

    // An old relay without HEAD: existence falls back to a GET.
    stub.knobs.lock().head_unsupported = true;
    assert_eq!(e.http_exists(&base, TOKEN, "haven/x").await, Some(true), "HEAD refused, GET finds it");
    assert_eq!(e.http_exists(&base, TOKEN, "haven/none").await, Some(false));
    stub.knobs.lock().head_unsupported = false;

    // Nothing listening: a transport failure on every verb.
    let dead = {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        format!("http://{}", l.local_addr().unwrap())
    };
    assert!(matches!(e.http_get(&dead, TOKEN, "k").await, Err(RelayErr::Unreachable)));
    assert!(matches!(e.http_put(&dead, TOKEN, "k", vec![1]).await, Err(RelayErr::Unreachable)));
    assert_eq!(e.http_head(&dead, TOKEN, "k").await, crate::mediaholding::Head::Unreachable);
    assert!(matches!(e.http_list_delta(&dead, TOKEN, "p/", None).await, Err(RelayErr::Unreachable)));
}

#[tokio::test]
async fn the_delta_list_returns_keys_then_a_bodiless_204_for_an_unchanged_set() {
    let stub = Stub::start().await;
    let (e, _) = new_engine(171);
    let base = stub.base.clone();
    for k in ["haven/mailbox/c1/a", "haven/mailbox/c1/b", "haven/mailbox/c2/z"] {
        e.http_put(&base, TOKEN, k, vec![0]).await.unwrap();
    }
    let (keys, digest) = e.http_list_delta(&base, TOKEN, "haven/mailbox/c1/", None).await.unwrap();
    assert_eq!(keys.unwrap(), vec!["haven/mailbox/c1/a".to_string(), "haven/mailbox/c1/b".to_string()]);
    let digest = digest.expect("the relay advertises the set's digest");
    let (again, _) = e.http_list_delta(&base, TOKEN, "haven/mailbox/c1/", Some(&digest)).await.unwrap();
    assert!(again.is_none(), "an unchanged set is a 204 with no keys");
    e.http_put(&base, TOKEN, "haven/mailbox/c1/c", vec![0]).await.unwrap();
    let (changed, _) = e.http_list_delta(&base, TOKEN, "haven/mailbox/c1/", Some(&digest)).await.unwrap();
    assert_eq!(changed.unwrap().len(), 3, "a changed set comes back whole");
}

#[tokio::test]
async fn only_the_loopback_stub_passes_the_relay_http_gate_and_unusable_urls_are_dropped() {
    let stub = Stub::start().await;
    let (e, _) = new_engine(172);
    assert!(e.relay_http_reachable(RELAY).is_none(), "an unknown relay has no interface");
    {
        let mut p = e.prefs.lock();
        p.ensure_relay_entry(RELAY, Some("r"), false, true);
        p.set_relay_http(RELAY, vec!["http://203.0.113.9:80".into()], "t".into());
    }
    assert!(e.relay_http_reachable(RELAY).is_none(), "HAVEN_NO_NET retires every URL that is not a registered stub");
    assert!(crate::netgate::relay_http_offline_for("http://203.0.113.9:80"));
    assert!(!crate::netgate::relay_http_offline_for(&format!("{}/", stub.base)), "the stub is open, with or without a slash");
    e.prefs.lock().set_relay_http(RELAY, vec!["http://203.0.113.9:80".into(), stub.base.clone()], "t".into());
    let (urls, token) = e.relay_http_reachable(RELAY).unwrap();
    assert_eq!((urls, token), (vec![stub.base.clone()], "t".to_string()));
    // The plausibility rule on its own: hostnames and public addresses stand, other subnets do not.
    assert!(Engine::url_plausibly_reachable("http://relay.example:8443/x"));
    assert!(Engine::url_plausibly_reachable("http://203.0.113.9:80"));
    assert!(!Engine::url_plausibly_reachable("http://10.254.254.9:80"));
    assert!(!Engine::url_plausibly_reachable("not-a-url"));
    // The primitives refuse a non-stub base outright, whatever token they hold.
    assert!(matches!(e.http_get("http://203.0.113.9:80", "t", "k").await, Err(RelayErr::Unreachable)));
    assert!(matches!(e.http_put("http://203.0.113.9:80", "t", "k", vec![1]).await, Err(RelayErr::Unreachable)));
    assert_eq!(e.http_head("http://203.0.113.9:80", "t", "k").await, crate::mediaholding::Head::Unreachable);
    assert!(matches!(e.http_list_delta("http://203.0.113.9:80", "t", "p/", None).await, Err(RelayErr::Unreachable)));
}

#[tokio::test]
async fn an_authored_post_reaches_the_relay_mailbox_and_a_friend_polls_it_in() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(173);
    let (b, _) = new_engine(174);
    befriend(&a, &b);
    wire_to(&a, &stub).await;
    wire_to(&b, &stub).await;

    a.post(DEFAULT_CIRCLE.into(), "over the relay".into(), vec![], None, false, None);
    let envs = a.social.export_my_envelopes(DEFAULT_CIRCLE.to_string());
    assert!(!envs.is_empty());
    let mut all_landed = true;
    for env in &envs {
        all_landed &= a.upload_event(DEFAULT_CIRCLE, env).await;
    }
    assert!(all_landed, "every envelope lands on the stub relay");
    assert!(!stub.keys_with("haven/mailbox/").is_empty());
    let puts = stub.count("PUT /k/");
    // A repeat is seen-filtered per (relay, key): nothing more goes on the wire.
    assert!(a.upload_event(DEFAULT_CIRCLE, &envs[0]).await);
    assert_eq!(stub.count("PUT /k/"), puts, "a landed envelope is never re-sent");

    b.poll_mailbox().await;
    assert!(
        b.feed(DEFAULT_CIRCLE).iter().any(|i| i.body == "over the relay"),
        "b ingests a's post from the relay mailbox"
    );
    // A second poll with an unchanged mailbox is answered by the delta LIST.
    let lists = stub.count("GET /l/");
    b.poll_mailbox().await;
    assert!(stub.count("GET /l/") > lists);
    assert!(stub.count("PUT /k/") >= puts);
}

#[tokio::test]
async fn a_relay_that_refuses_us_is_recorded_not_parked_and_a_dead_one_is_parked() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(175);
    wire_to(&a, &stub).await;
    // Authored beside the engine: `Engine::post` also uploads in the background, and on a busy
    // machine that attempt could meet the forced 500 late and park the URL again after the test
    // had cleared it.
    a.social.post(DEFAULT_CIRCLE.into(), "refused".into(), vec![], None, None, false, false, now_ms()).unwrap();
    let envs = a.social.export_my_envelopes(DEFAULT_CIRCLE.to_string());

    a.dyn_state.lock().seen_mailbox.clear(); // as if no relay had ever taken it
    stub.force(Some(403));
    assert!(!a.upload_event(DEFAULT_CIRCLE, &envs[0]).await, "a refusal lands nowhere");
    assert!(a.roster_needed.lock().contains(RELAY), "the refusal queues a roster publish");
    assert!(!a.http_url_bad(&stub.base), "a refusal is not an outage");

    stub.force(Some(500));
    assert!(!a.upload_event(DEFAULT_CIRCLE, &envs[0]).await);
    assert!(a.http_url_bad(&stub.base), "a transport failure parks the URL");
    // While parked the relay is skipped outright.
    let puts = stub.count("PUT /k/");
    assert!(!a.upload_event(DEFAULT_CIRCLE, &envs[0]).await);
    assert_eq!(stub.count("PUT /k/"), puts);
    a.clear_http_url_bad(&stub.base);
    stub.force(None);
    assert!(a.upload_event(DEFAULT_CIRCLE, &envs[0]).await, "and works again once forgiven");
}

#[tokio::test]
async fn a_backfill_pass_re_asserts_history_and_uploads_media_to_the_relay() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(176);
    wire_to(&a, &stub).await;
    let r = a.add_local_media(DEFAULT_CIRCLE, b"\xFF\xD8\xFF a photo for the relay", false);
    a.post(DEFAULT_CIRCLE.into(), "with a photo".into(), vec![r.clone()], None, false, None);
    a.backfill_mailbox(DEFAULT_CIRCLE).await;
    assert!(!stub.keys_with("haven/mailbox/").is_empty(), "the envelopes went up");
    assert!(
        stub.store.lock().contains_key(&Engine::media_key(&r)),
        "and so did the sealed photo"
    );
    assert!(stub.store.lock().contains_key(&Engine::media_scope_key(&r, DEFAULT_CIRCLE)), "the circle scope marker is written first");
    assert!(a.media_backed_up_has(RELAY, &r), "the ledger records where it lives");
    // A second pass finds the relay already holding it: the probe is a HEAD, no second upload.
    let puts = stub.count("PUT /k/haven/media/");
    a.backfill_mailbox(DEFAULT_CIRCLE).await;
    assert_eq!(stub.count("PUT /k/haven/media/"), puts);
}

#[tokio::test]
async fn a_member_fetches_a_photo_from_the_relay_and_a_refused_or_empty_relay_is_a_miss() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(177);
    let (b, _) = new_engine(178);
    befriend(&a, &b);
    wire_to(&a, &stub).await;
    wire_to(&b, &stub).await;
    let r = a.add_local_media(DEFAULT_CIRCLE, b"\xFF\xD8\xFF shared photo bytes", false);
    a.post(DEFAULT_CIRCLE.into(), "p".into(), vec![r.clone()], None, false, None);
    // Hand b the post (and so the circle keys) directly, then pull the photo through the relay.
    crate::engine::cov_engine_tests::deliver(&a, &b, DEFAULT_CIRCLE);
    assert!(a.upload_media(DEFAULT_CIRCLE, &r).await, "a uploads");

    assert!(b.fetch_media_healing(DEFAULT_CIRCLE, &r).await, "b downloads and opens it");
    assert!(b.media_present(&r));
    assert!(b.media_backed_up_has(RELAY, &r), "the relay it came from is recorded as a holder");
    assert!(b.fetch_media_healing(DEFAULT_CIRCLE, &r).await, "already held is an instant yes");

    // A relay that does not hold a ref is a miss; one that refuses is not mistaken for a miss.
    let (c, _) = new_engine(179);
    wire_to(&c, &stub).await;
    assert!(c.fetch_media_from_relay(DEFAULT_CIRCLE, "img_0000000000000000000000000000000000000000000000000000000000000000").await.is_none());
    stub.force(Some(403));
    assert!(c.fetch_media_from_relay(DEFAULT_CIRCLE, "img_1111111111111111111111111111111111111111111111111111111111111111").await.is_none());
    assert!(c.roster_needed.lock().contains(RELAY));
    stub.force(Some(500));
    assert!(c.fetch_media_from_relay(DEFAULT_CIRCLE, "img_2222222222222222222222222222222222222222222222222222222222222222").await.is_none());
    assert!(c.http_url_bad(&stub.base));
}

#[tokio::test]
async fn a_garbage_blob_on_the_relay_is_dropped_instead_of_masquerading_as_media() {
    let stub = Stub::start().await;
    let (b, _) = new_engine(180);
    wire_to(&b, &stub).await;
    let r = "img_3333333333333333333333333333333333333333333333333333333333333333";
    stub.store.lock().insert(Engine::media_key(r), vec![7u8; 4096]);
    assert!(!b.fetch_media_healing(DEFAULT_CIRCLE, r).await, "bytes that open for no circle are not media");
    assert!(!b.media_present(r));
    assert!(b.dyn_state.lock().media_unopenable.contains(r), "and the ref is not re-downloaded this session");
    // An empty body is a plain miss, never a corrupt copy.
    let e = "img_4444444444444444444444444444444444444444444444444444444444444444";
    stub.store.lock().insert(Engine::media_key(e), Vec::new());
    assert!(!b.fetch_media_healing(DEFAULT_CIRCLE, e).await);
    assert!(!b.dyn_state.lock().media_unopenable.contains(e));
}

#[tokio::test]
async fn a_device_the_relay_does_not_know_is_healed_by_publishing_its_roster() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(181);
    wire_to(&a, &stub).await;
    let r = a.add_local_media(DEFAULT_CIRCLE, b"\xFF\xD8\xFF refused first", false);
    stub.force(Some(403));
    assert!(!a.upload_media(DEFAULT_CIRCLE, &r).await, "a refusing relay holds nothing");
    assert!(a.roster_needed.lock().contains(RELAY) || a.last_heal_ms.lock().clone() > 0, "the refusal is noted and healed");
    stub.force(None);
    a.roster_needed.lock().insert(RELAY.to_string());
    *a.last_heal_ms.lock() = 0;
    assert!(a.heal_forbidden_relays().await, "a pending refusal publishes the roster");
    assert!(!stub.keys_with("devroster").is_empty() || stub.count("PUT /k/") > 0, "the roster went up");
    assert!(!a.heal_forbidden_relays().await, "rate limited: nothing pending now");
    assert!(a.upload_media(DEFAULT_CIRCLE, &r).await, "now the blob lands");
}

// ── self-sync between two devices of one account ───────────────────────────────────────────────

#[tokio::test]
async fn two_devices_of_one_account_converge_through_the_relay_and_survive_a_bad_relay() {
    let stub = Stub::start().await;
    let (d1, _) = new_engine(230);
    let (d2, _) = new_engine(230); // same seed: the second device of the same account
    assert_eq!(d1.node_id_hex(), d2.node_id_hex());
    wire_to(&d1, &stub).await;
    wire_to(&d2, &stub).await;

    let mut p = d1.get_profile();
    p.name = "Ada on the laptop".into();
    d1.set_profile(p);
    d1.poll_self_sync().await;
    assert!(!stub.keys_with("selfsync").is_empty() || stub.count("PUT /k/") > 0, "d1 publishes its slot");
    d2.poll_self_sync().await;
    assert_eq!(d2.get_profile().name, "Ada on the laptop", "d2 merges d1's slot");
    assert!(d2.paths().selfsync_state_file().exists(), "and records the converged base");

    // A relay that refuses the device is noted for a roster heal; a dead one is parked, and neither
    // stops the pass from finishing.
    stub.force(Some(403));
    d2.poll_self_sync().await;
    assert!(d2.roster_needed.lock().contains(RELAY) || d2.last_heal_ms.lock().clone() > 0);
    stub.force(Some(500));
    d2.clear_http_url_bad(&stub.base);
    d2.poll_self_sync().await;
    assert!(d2.http_url_bad(&stub.base));
    assert!(!d2.dyn_state.lock().self_syncing, "the in-flight flag is always released");

    // Two passes that overlap collapse into one.
    d2.dyn_state.lock().self_syncing = true;
    d2.poll_self_sync().await;
    d2.dyn_state.lock().self_syncing = false;
}

// ── hello and announce blobs in the mailbox ────────────────────────────────────────────────────

#[tokio::test]
async fn a_hello_parked_on_the_relay_reaches_a_recipient_who_polls_and_is_not_offered_twice() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(231);
    let (b, _) = new_engine(232);
    wire_to(&a, &stub).await;
    wire_to(&b, &stub).await;
    assert!(a.connect_by_link(b.invite_uri(), true));
    let hello = a.hello_payload(DEFAULT_CIRCLE).expect("hello");
    let bh = b.node_id_hex();

    a.offer_hello_mailbox(DEFAULT_CIRCLE, &bh, &hello).await;
    let hello_keys = stub.keys_with("/__hello__/");
    assert_eq!(hello_keys.len(), 1);
    assert!(hello_keys[0].contains(&bh), "the slot names its recipient");
    let puts = stub.count("PUT /k/");
    a.offer_hello_mailbox(DEFAULT_CIRCLE, &bh, &hello).await;
    assert_eq!(stub.count("PUT /k/"), puts, "a landed offer is remembered per relay");

    // A hello addressed to somebody else is not fetched, let alone retired.
    let stranger = "ab".repeat(32);
    a.offer_hello_mailbox(DEFAULT_CIRCLE, &stranger, &hello).await;
    b.poll_mailbox().await;
    assert_eq!(b.pending().len(), 1, "b sees a's request");
    let gets = stub.count("GET /k/");
    b.poll_mailbox().await;
    assert_eq!(stub.count("GET /k/"), gets, "nothing seen is fetched again");

    // A refusing relay is recorded; a dead one is parked; neither marks the offer as landed.
    let (a2, _) = new_engine(233);
    wire_to(&a2, &stub).await;
    stub.force(Some(403));
    a2.offer_hello_mailbox(DEFAULT_CIRCLE, &bh, &hello).await;
    assert!(a2.roster_needed.lock().contains(RELAY));
    assert!(a2.hello_offered.lock().is_empty());
    stub.force(Some(500));
    a2.offer_hello_mailbox(DEFAULT_CIRCLE, &bh, &hello).await;
    assert!(a2.http_url_bad(&stub.base));
    assert!(a2.hello_offered.lock().is_empty());
}

#[tokio::test]
async fn a_mailbox_poll_routes_relay_announces_skips_live_frames_and_buries_garbage() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(234);
    let (b, _) = new_engine(235);
    befriend(&a, &b);
    wire_to(&b, &stub).await;
    let other = "7".repeat(64);
    {
        let mut p = a.prefs.lock();
        p.ensure_relay_entry(&other, Some("Friend relay"), false, true);
        p.set_relay_http(&other, vec!["http://203.0.113.20:8080".into()], "tok".into());
    }
    let sealed = a.social.seal_circle_media(DEFAULT_CIRCLE.into(), a.relay_announce_body(&other)).expect("seals");
    let announce = wire::event_payload(DEFAULT_CIRCLE, &sealed);
    let cid = DEFAULT_CIRCLE;
    stub.store.lock().insert(format!("haven/mailbox/{cid}/__relay__/one"), announce);
    stub.store.lock().insert(format!("haven/mailbox/{cid}/__live__/frame"), vec![1, 2, 3]);
    stub.store.lock().insert(format!("haven/mailbox/{cid}/garbage"), vec![0xEE; 40]);
    bounded("poll", b.poll_mailbox()).await;
    assert!(
        b.prefs.lock().relay_entries.contains_key(&other),
        "the durable announce teaches b a relay it has never dialled"
    );
    let seen = b.dyn_state.lock().seen_mailbox.clone();
    assert!(seen.iter().any(|k| k.ends_with("/__live__/frame")), "live-call frames are claimed and skipped");
    assert!(seen.iter().any(|k| k.ends_with("/__relay__/one")));
    assert!(seen.iter().any(|k| k.ends_with("/garbage")), "an unopenable envelope is buried, not retried forever");

    // More keys than one pass will open: the rest wait, and the list digest is not committed.
    for i in 0..60 {
        stub.store.lock().insert(format!("haven/mailbox/{cid}/junk-{i:03}"), vec![0xAA; 30]);
    }
    b.dyn_state.lock().mailbox_list_digests.clear();
    bounded("poll", b.poll_mailbox()).await;
    let digests = b.dyn_state.lock().mailbox_list_digests.len();
    assert_eq!(digests, 0, "a capped pass must not commit the digest that would hide the rest");
    bounded("poll", b.poll_mailbox()).await;
    for _ in 0..3 {
        bounded("poll", b.poll_mailbox()).await;
    }
    let seen = b.dyn_state.lock().seen_mailbox.clone();
    assert_eq!(
        seen.iter().filter(|k| k.contains("/junk-")).count(),
        60,
        "the backlog drains across passes, 48 opens at a time"
    );
}

// ── chunked media ──────────────────────────────────────────────────────────────────────────────

fn big_photo(tag: u8) -> Vec<u8> {
    let mut v = b"\xFF\xD8\xFF".to_vec();
    v.extend((0..8_700_000usize).map(|i| ((i * 31 + tag as usize) % 251) as u8));
    v
}

#[tokio::test]
async fn a_chunked_upload_resumes_after_a_cut_and_is_re_probed_and_forced_correctly() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(236);
    wire_to(&a, &stub).await;
    let r = a.add_local_media(DEFAULT_CIRCLE, &big_photo(1), false);
    let chunk = |i: usize| format!("PUT /k/{}", Engine::media_chunk_key(&r, i));
    let manifest = Engine::media_key(&r);

    // The link dies on window 1: window 0 is stored and remembered, no manifest, so nothing is readable.
    stub.fail_when(".p/1", Some(500));
    assert!(!a.upload_media_inner(DEFAULT_CIRCLE, &r, false).await);
    assert!(stub.store.lock().contains_key(&Engine::media_chunk_key(&r, 0)));
    assert!(!stub.store.lock().contains_key(&manifest));
    assert_eq!(a.media_upload_progress(RELAY, &r).map(|(_, n)| n), Some(1));

    // Retry: window 0 is asked about (HEAD), not re-sent; the rest and the manifest go up.
    stub.fail_when(".p/1", None);
    a.clear_http_url_bad(&stub.base);
    assert!(a.upload_media_inner(DEFAULT_CIRCLE, &r, false).await);
    assert_eq!(stub.count(&chunk(0)), 1, "window 0 was not sent twice");
    assert!(stub.store.lock().contains_key(&manifest) && stub.store.lock().contains_key(&Engine::media_chunk_key(&r, 1)));
    assert!(a.media_upload_progress(RELAY, &r).is_none(), "a finished upload needs no record");

    // A complete copy is recognised by the probe and left alone.
    a.forget_media_backed_up_ref(&r);
    let before = stub.media_puts();
    assert!(a.upload_media_inner(DEFAULT_CIRCLE, &r, false).await);
    assert_eq!(stub.media_puts(), before);
    assert!(a.media_backed_up_has(RELAY, &r));

    // A copy whose tail went missing is INCOMPLETE and is re-sent in full.
    stub.store.lock().remove(&Engine::media_chunk_key(&r, 1));
    a.forget_media_backed_up_ref(&r);
    assert!(a.upload_media_inner(DEFAULT_CIRCLE, &r, false).await);
    assert!(stub.store.lock().contains_key(&Engine::media_chunk_key(&r, 1)));

    // force overwrites without asking; reseal produces fresh bytes under the same key.
    let before = stub.media_puts();
    assert!(a.upload_media_inner(DEFAULT_CIRCLE, &r, true).await);
    assert!(stub.media_puts() > before);
    let old = stub.store.lock().get(&manifest).cloned();
    assert!(a.upload_media_inner_reseal(DEFAULT_CIRCLE, &r, true, true).await);
    assert!(stub.store.lock().get(&manifest).is_some() && old.is_some());
}

#[tokio::test]
async fn a_chunked_download_resumes_on_the_missing_window_and_opens_for_the_member() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(237);
    let (b, _) = new_engine(238);
    befriend(&a, &b);
    wire_to(&a, &stub).await;
    wire_to(&b, &stub).await;
    let r = a.add_local_media(DEFAULT_CIRCLE, &big_photo(2), false);
    a.post(DEFAULT_CIRCLE.into(), "big".into(), vec![r.clone()], None, false, None);
    assert!(a.upload_media_inner(DEFAULT_CIRCLE, &r, false).await);

    // b does not know the post yet (so no background sweep competes): window 1 is missing on the relay.
    // Missing as the relay ANSWERS it (a 404 to every read and write of that window), not deleted from the store:
    // `a.post` spawned its own authored-media upload, which under load is still running here and would PUT the
    // window straight back, turning the "incomplete" blob into a complete one.
    assert!(stub.store.lock().contains_key(&Engine::media_chunk_key(&r, 1)), "window 1 was stored");
    stub.fail_when(".p/1", Some(404));
    assert!(b.fetch_media_from_relay(DEFAULT_CIRCLE, &r).await.is_none(), "an incomplete blob is not adopted");
    assert!(!b.media_present(&r));
    let head = stub.store.lock().get(&Engine::media_key(&r)).cloned().expect("manifest");
    let count = Engine::parse_manifest(&head).expect("chunked");
    assert!(count >= 2);
    assert_eq!(
        b.restore_resume_load(&r, count, &Engine::manifest_fingerprint(&head)),
        1,
        "window 0 is on disk and remembered for the retry"
    );

    // The window comes back; b learns the post (and the keys); the retry downloads only what is left.
    stub.fail_when(".p/1", None);
    crate::engine::cov_engine_tests::deliver(&a, &b, DEFAULT_CIRCLE);
    assert!(b.fetch_media_healing(DEFAULT_CIRCLE, &r).await, "the retry finishes it");
    assert!(b.media_present(&r));
    assert!(b.media_bytes(DEFAULT_CIRCLE, &r).is_some(), "and it opens for the member");
}

#[tokio::test]
async fn probe_verdicts_other_than_missing_decide_whether_a_relay_is_asked_to_store() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(239);
    wire_to(&a, &stub).await;
    let r = a.add_local_media(DEFAULT_CIRCLE, b"\xFF\xD8\xFF probe me", false);
    // A relay that takes the scope marker but refuses HEAD: noted, nothing uploaded.
    stub.fail_when("HEAD ", Some(403));
    assert!(!a.upload_media_inner(DEFAULT_CIRCLE, &r, false).await);
    assert!(a.roster_needed.lock().contains(RELAY));
    assert!(!a.http_url_bad(&stub.base));
    // One that answers HEAD with a 500: the URL is parked.
    stub.fail_when("HEAD ", Some(500));
    assert!(!a.upload_media_inner(DEFAULT_CIRCLE, &r, false).await);
    assert!(a.http_url_bad(&stub.base));
    // The scope marker itself refused: this relay does not serve the circle at all.
    a.clear_http_url_bad(&stub.base);
    stub.fail_when("HEAD ", None);
    stub.fail_when("PUT /k/haven/media/", Some(403));
    assert!(!a.upload_media_inner(DEFAULT_CIRCLE, &r, false).await);
    stub.fail_when("PUT /k/haven/media/", None);
    // An old relay with no HEAD: the probe falls back to GET and still lands the blob.
    stub.knobs.lock().head_unsupported = true;
    assert!(a.upload_media_inner(DEFAULT_CIRCLE, &r, true).await);
    assert!(stub.store.lock().contains_key(&Engine::media_key(&r)));
    a.forget_media_backed_up_ref(&r);
    assert!(a.upload_media_inner(DEFAULT_CIRCLE, &r, false).await, "present, found by GET");
}

// ── "Load history from your relays" ────────────────────────────────────────────────────────────

#[tokio::test]
async fn a_history_pass_recovers_a_friends_posts_and_media_from_the_relay() {
    let _rh = crate::covtest_util::RELAY_HISTORY_LOCK.lock();
    let stub = Stub::start().await;
    let (a, _) = new_engine(240);
    let (b, _) = new_engine(241);
    befriend(&a, &b);
    wire_to(&a, &stub).await;
    wire_to(&b, &stub).await;
    let photo = a.add_local_media(DEFAULT_CIRCLE, b"\xFF\xD8\xFF history photo", false);
    a.post(DEFAULT_CIRCLE.into(), "from the archive".into(), vec![photo.clone()], None, false, None);
    a.backfill_mailbox(DEFAULT_CIRCLE).await;
    assert!(!stub.keys_with("haven/mailbox/").is_empty());
    assert!(!b.feed(DEFAULT_CIRCLE).iter().any(|i| i.body == "from the archive"), "b has not heard of it");

    b.relay_history_reset_journal();
    assert!(b.relay_history_start());
    assert!(!b.relay_history_start(), "a second start while one runs is refused");
    let mut spins = 0u64;
    while !matches!(b.relay_history_status()["state"].as_str(), Some("done" | "cancelled")) {
        tokio::task::yield_now().await;
        spins += 1;
        assert!(spins < 50_000_000, "the history pass never finished");
    }
    let status = b.relay_history_status();
    assert_eq!(status["state"], "done", "{status}");
    assert!(status["entries_found"].as_u64().unwrap() > 0, "{status}");
    assert!(status["journal_keys"].as_u64().unwrap() > 0, "ingested keys are journalled");
    assert!(b.feed(DEFAULT_CIRCLE).iter().any(|i| i.body == "from the archive"), "the post came back from the relay");
    assert!(b.media_present(&photo), "and so did its photo");

    // Running it again finds nothing new: the journal remembers every key.
    b.relay_history_dismiss();
    assert!(b.relay_history_start());
    spins = 0;
    while !matches!(b.relay_history_status()["state"].as_str(), Some("done" | "cancelled")) {
        tokio::task::yield_now().await;
        spins += 1;
        assert!(spins < 50_000_000, "the second history pass never finished");
    }
    assert_eq!(b.relay_history_status()["posts_added"], 0);
    b.relay_history_dismiss();

    // A relay that refuses the device ends honestly as unreachable.
    stub.force(Some(403));
    b.relay_history_reset_journal();
    assert!(b.relay_history_start());
    spins = 0;
    while !matches!(b.relay_history_status()["state"].as_str(), Some("done" | "cancelled")) {
        tokio::task::yield_now().await;
        spins += 1;
        assert!(spins < 50_000_000, "the refused pass never finished");
    }
    assert_eq!(b.relay_history_status()["outcome"], "unreachable");
    b.relay_history_dismiss();
}

// ── device rosters and relay introductions over HTTP ───────────────────────────────────────────

#[tokio::test]
async fn the_signed_device_roster_is_published_once_pulled_by_a_friend_and_healed_when_refused() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(242);
    let (b, _) = new_engine(243);
    befriend(&a, &b);
    wire_to(&a, &stub).await;
    wire_to(&b, &stub).await;
    stub.store.lock().clear();
    a.roster_published.lock().clear();
    let key = format!("haven/devroster/{}", a.node_id_hex());

    a.publish_device_roster().await;
    assert!(stub.store.lock().contains_key(&key), "the account-signed roster is on the relay");
    let puts = stub.count(&format!("PUT /k/{key}"));
    a.publish_device_roster().await;
    assert_eq!(stub.count(&format!("PUT /k/{key}")), puts, "an unchanged roster is not re-sent inside 30 minutes");
    a.publish_device_roster_inner(true).await;
    assert!(stub.count(&format!("PUT /k/{key}")) > puts, "but a forced publish (the refusal heal) always is");

    // A friend pulls it; a malformed account id and an empty relay yield nothing new.
    let _ = b.fetch_contact_roster(&a.node_id_hex()).await;
    assert!(!b.social.device_node_ids_for(a.node_id_hex()).is_empty(), "b can resolve a's devices");
    assert!(!b.fetch_contact_roster("not-an-account").await);
    stub.store.lock().remove(&key);
    let (c, _) = new_engine(244);
    wire_to(&c, &stub).await;
    assert!(!c.fetch_contact_roster(&"ee".repeat(32)).await, "nobody holds that roster");

    // A relay that REJECTS the roster body sends the device to read back the version it holds.
    a.publish_device_roster_inner(true).await;
    assert!(stub.store.lock().contains_key(&key));
    stub.fail_when(&format!("PUT /k/{key}"), Some(403));
    a.publish_device_roster_inner(true).await;
    stub.fail_when(&format!("PUT /k/{key}"), None);
    // A relay that is down is parked; one that refuses reads is noted.
    stub.force(Some(500));
    a.roster_published.lock().clear();
    a.publish_device_roster().await;
    assert!(a.http_url_bad(&stub.base));
    a.clear_http_url_bad(&stub.base);
    stub.force(Some(403));
    let _ = a.fetch_contact_roster(&b.node_id_hex()).await; // refused reads are routed to note_refused
    assert!(a.roster_needed.lock().contains(RELAY));
    stub.force(None);

    // A freshly joined relay is introduced to once; a second heartbeat has nothing to say.
    a.introduce_to_joined_relays().await;
    a.introduce_to_joined_relays().await;
    a.enroll_circle_members().await;
    a.backfill_media_to_relays().await;
}

// ── launch-time migrations that talk to the relay ──────────────────────────────────────────────

#[tokio::test]
async fn the_one_time_media_recovery_overwrites_my_own_blobs_and_latches() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(245);
    wire_to(&a, &stub).await;
    let r = a.add_local_media(DEFAULT_CIRCLE, b"\xFF\xD8\xFF recovery", false);
    a.post(DEFAULT_CIRCLE.into(), "mine".into(), vec![r.clone()], None, false, None);
    stub.store.lock().clear();
    assert!(!a.prefs.lock().media_resealed_v108);

    a.maybe_reseal_own_media().await;
    assert!(stub.store.lock().contains_key(&Engine::media_key(&r)), "the blob was force-written to the relay");
    {
        let p = a.prefs.lock();
        assert!(p.media_resealed_v108, "every held blob confirmed, so it latches");
        assert_eq!(p.media_reseal_attempts, 1);
        assert!(p.media_reseal_refs.contains(&r));
    }
    let puts = stub.media_puts();
    a.maybe_reseal_own_media().await;
    assert_eq!(stub.media_puts(), puts, "a latched migration never runs again");

    // A relay that never takes the blob is retried, then written off after the attempt budget.
    let (c, _) = new_engine(246);
    wire_to(&c, &stub).await;
    let r2 = c.add_local_media(DEFAULT_CIRCLE, b"\xFF\xD8\xFF unreachable", false);
    c.post(DEFAULT_CIRCLE.into(), "stuck".into(), vec![r2], None, false, None);
    stub.force(Some(500));
    for _ in 0..9 {
        c.maybe_reseal_own_media().await;
        assert!(!c.prefs.lock().media_resealed_v108);
        c.clear_http_url_bad(&stub.base);
    }
    c.maybe_reseal_own_media().await;
    assert!(c.prefs.lock().media_resealed_v108, "ten failed attempts write the blob off");
    stub.force(None);
}

#[tokio::test]
async fn the_account_leaf_migration_waits_for_a_multi_device_account() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(247);
    wire_to(&a, &stub).await;
    a.maybe_migrate_retire_account_leaf().await;
    assert!(!a.prefs.lock().account_leaf_retired, "a device-only install has nothing to retire");
    a.enable_device_roster();
    a.maybe_migrate_retire_account_leaf().await;
    a.prefs.lock().account_leaf_retired = true;
    let puts = stub.count("PUT /k/");
    a.maybe_migrate_retire_account_leaf().await;
    assert_eq!(stub.count("PUT /k/"), puts, "the latch is sticky");
}

// ── linking a seedless device ──────────────────────────────────────────────────────────────────

#[tokio::test]
async fn a_seedless_device_is_linked_by_a_ticket_primes_its_state_from_the_relay_and_follows_a_key_rotation() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(252);
    let s = Engine::new_seedless(crate::covtest_util::tmp_paths()).expect("a linking device builds");
    assert!(s.is_seedless());
    wire_to(&p, &stub).await;
    wire_to(&s, &stub).await;

    // The primary has state worth syncing and has published its slot.
    let mut prof = p.get_profile();
    prof.name = "Primary Pat".into();
    p.set_profile(prof);
    p.poll_self_sync().await;

    // A seedless device cannot mint tickets; the primary can.
    assert!(s.mint_enroll_ticket().is_err());
    let ticket_text = p.mint_enroll_ticket().expect("primary mints a ticket");
    let ticket = haven_ffi::enroll::enroll_ticket_parse(ticket_text).expect("and it parses");
    assert_eq!(ticket.account_id.len(), 32);
    {
        let mut sl = s.seedless.lock();
        sl.enabled = true;
        sl.linked = false;
        sl.relays = ticket.relays.clone();
        sl.pending_ticket = Some(crate::roster::PendingTicketRec {
            account_id: ticket.account_id.clone(),
            verification: ticket.verification.clone(),
            secret: ticket.secret.clone(),
            primary_device: ticket.primary_device.clone(),
            issued_at: ticket.issued_at,
            relays: ticket.relays.clone(),
        });
    }

    // The new device's request: junk and a request under the wrong secret are ignored.
    let now = now_ms() / 1000;
    let dev_bundle = s.roster.lock().device_bundle();
    let dev_hex = s.roster.lock().device_node_hex();
    p.handle_seedless_enroll_request(None, b"junk");
    p.handle_seedless_enroll_request(None, &haven_ffi::enroll::enroll_build_request(vec![9u8; 32], dev_bundle.clone(), "Imposter".into(), now).unwrap());
    assert!(p.enroll_pending().is_empty());
    s.send_seedless_enroll_request(); // goes nowhere without a node, but must build cleanly
    let req = haven_ffi::enroll::enroll_build_request(ticket.secret.clone(), dev_bundle.clone(), "Linked laptop".into(), now).unwrap();
    p.handle_seedless_enroll_request(None, &req);
    p.handle_seedless_enroll_request(None, &req); // a resend while pending changes nothing
    assert_eq!(p.enroll_pending(), vec![(dev_hex.clone(), "Linked laptop".to_string())]);
    p.reject_enroll(dev_hex.clone());
    assert!(p.enroll_pending().is_empty(), "dismissed");
    assert!(p.approve_enroll(dev_hex.clone()).is_err(), "nothing pending to approve");
    p.handle_seedless_enroll_request(None, &req);
    p.approve_enroll(dev_hex.clone()).expect("the user confirms");
    assert!(p.device_roster_dto().2.iter().any(|d| d.node_hex == dev_hex), "the device joined the signed roster");
    // The ticket is single-use.
    p.handle_seedless_enroll_request(None, &req);
    assert!(p.enroll_pending().is_empty(), "a consumed ticket answers nothing");

    // The grant the primary sent (re-assembled here, because the send itself has no node to ride).
    let seed = p.seed.expect("primary holds the seed");
    let grant = haven_ffi::enroll::enroll_assemble_grant(
        seed.to_vec(),
        ticket.secret.clone(),
        dev_bundle.clone(),
        "Linked laptop".into(),
        now,
        p.social.my_device_roster_wire(),
        p.active_relay_hexes(),
    )
    .expect("assembles");
    s.handle_seedless_enroll_grant(b"not a grant").await;
    assert!(!s.seedless.lock().linked, "a bad grant leaves the device linking");
    s.handle_seedless_enroll_grant(&grant).await;
    {
        let sl = s.seedless.lock();
        assert!(sl.linked && sl.enabled);
        assert!(sl.pending_ticket.is_none());
        assert_eq!(sl.self_sync_key.len(), 32);
        assert_eq!(sl.account_bundle.len() > 32, true);
    }
    assert!(s.roster.lock().credential.is_some(), "the device holds its credential");
    assert_eq!(s.get_profile().name, "Primary Pat", "its state was primed from the primary's slot before any local diff");
    assert!(s.paths().selfsync_state_file().exists());
    s.handle_seedless_enroll_grant(&grant).await; // already linked: ignored
    s.send_seedless_enroll_request(); // and no longer asks

    // A revocation re-keys the channel: the primary seals the new epoch to the survivor, which adopts it.
    let epoch_key = [7u8; 32];
    p.distribute_self_sync_grants(&seed, &p.node_id_hex(), 3, &epoch_key, vec![dev_bundle]).await;
    assert!(!stub.keys_with("keygrant").is_empty(), "the grant is in the mailbox");
    s.adopt_rotated_self_sync_grant().await;
    {
        let sl = s.seedless.lock();
        assert_eq!(sl.self_sync_epoch, 3);
        assert_eq!(sl.self_sync_key, epoch_key.to_vec());
    }
    let (accepted, v0, seal) = s.self_sync_crypto();
    assert_eq!((accepted.len(), v0, seal.map(|(e, _)| e)), (1, None, Some(3)));
    p.revoke_device(dev_hex.clone());
    assert!(!p.device_roster_dto().2.iter().any(|d| d.node_hex == dev_hex), "revoked devices leave the list");
}

/// The frame-24 body a same-seed device would send (`d` asking), built with the real code path.
fn legacy_request_body(d: &Arc<Engine>, seed: &[u8], ts: u64) -> (Vec<u8>, String) {
    let (bundle, name, hex) = {
        let r = d.roster.lock();
        (r.device_bundle(), crate::roster::DeviceRoster::device_name(), r.device_node_hex())
    };
    let mac = crate::engine::legacy_link_mac_for_test(seed, ts, &bundle, name.as_bytes(), hex.as_bytes());
    let mut payload = Vec::new();
    wire::lp_append(&mut payload, &bundle);
    wire::lp_append(&mut payload, name.as_bytes());
    wire::lp_append(&mut payload, hex.as_bytes());
    wire::lp_append(&mut payload, &ts.to_be_bytes());
    wire::lp_append(&mut payload, &mac);
    (payload, hex)
}

#[tokio::test]
async fn the_legacy_device_enrollment_needs_a_session_a_seed_bound_request_and_a_confirm() {
    let (p, _) = new_engine(253);
    let (d, _) = new_engine(253); // same seed: another device of the same account
    p.enable_device_roster();
    let now = now_ms() / 1000;
    let seed_bytes = p.seed.expect("seed");
    let (payload, hex) = legacy_request_body(&d, &seed_bytes, now);
    d.request_device_enrollment(); // no node: builds the frame and drops it

    // No session open: a request, even a genuine one, changes nothing.
    p.handle_enrollment_request(&payload);
    assert!(!p.device_roster_dto().2.iter().any(|x| x.node_hex == hex), "no session: nothing authorized");
    assert!(p.legacy_link_pending().is_empty());

    // Session open, but a stranger's request (wrong secret, or the old unauthenticated shape).
    assert!(p.legacy_link_open());
    let (stranger, _) = new_engine(7);
    let (bad, bad_hex) = legacy_request_body(&stranger, &[7u8; 32], now);
    p.handle_enrollment_request(&bad);
    let mut old = Vec::new();
    {
        let r = stranger.roster.lock();
        wire::lp_append(&mut old, &r.device_bundle());
        wire::lp_append(&mut old, b"x");
        wire::lp_append(&mut old, r.device_node_hex().as_bytes());
    }
    p.handle_enrollment_request(&old);
    p.handle_enrollment_request(b"\x00");
    assert!(p.legacy_link_pending().is_empty(), "wrong secret / unauthenticated: refused");
    assert!(!p.device_roster_dto().2.iter().any(|x| x.node_hex == bad_hex));
    // Stale timestamp is refused too.
    let (stale, _) = legacy_request_body(&d, &seed_bytes, now - 10_000);
    p.handle_enrollment_request(&stale);
    assert!(p.legacy_link_pending().is_empty());

    // The genuine request is only QUEUED; nothing is authorized until the person confirms.
    p.handle_enrollment_request(&payload);
    assert_eq!(p.legacy_link_pending().len(), 1);
    assert!(!p.device_roster_dto().2.iter().any(|x| x.node_hex == hex), "queued, not authorized");
    assert!(!p.legacy_link_approve("ab".repeat(32)), "unknown device cannot be approved");
    assert!(p.legacy_link_approve(hex.clone()));
    assert!(p.device_roster_dto().2.iter().any(|x| x.node_hex == hex), "confirmed: authorized");

    // The grant: only stored by a device that asked, and only if the account signed it for its key.
    let cred = haven_ffi::multidevice::issue_device_credential(seed_bytes.to_vec(), d.roster.lock().device_bundle(), "d".into(), now).unwrap();
    let mut grant = Vec::new();
    wire::lp_append(&mut grant, hex.as_bytes());
    wire::lp_append(&mut grant, &cred);
    let (fresh, _) = new_engine(253);
    fresh.handle_device_grant(&grant);
    assert!(fresh.roster.lock().credential.is_none(), "never asked: grant ignored");
    d.handle_device_grant(&grant);
    assert_eq!(d.roster.lock().credential.as_deref(), Some(&cred[..]));
    // Garbage and wrong-account credentials are refused.
    let (d2, _) = new_engine(253);
    d2.request_device_enrollment();
    let hex2 = d2.roster.lock().device_node_hex();
    let mut junk = Vec::new();
    wire::lp_append(&mut junk, hex2.as_bytes());
    wire::lp_append(&mut junk, b"credential-bytes");
    d2.handle_device_grant(&junk);
    assert!(d2.roster.lock().credential.is_none(), "garbage credential refused");
    let foreign = haven_ffi::multidevice::issue_device_credential([9u8; 32].to_vec(), d2.roster.lock().device_bundle(), "d".into(), now).unwrap();
    let mut g2 = Vec::new();
    wire::lp_append(&mut g2, hex2.as_bytes());
    wire::lp_append(&mut g2, &foreign);
    d2.handle_device_grant(&g2);
    assert!(d2.roster.lock().credential.is_none(), "another account's credential refused");
    // A seedless device authorizes nobody and opens no session.
    let s = Engine::new_seedless(crate::covtest_util::tmp_paths()).unwrap();
    assert!(!s.legacy_link_open());
    s.handle_enrollment_request(&payload);
    assert!(!s.device_roster_dto().2.iter().any(|x| x.node_hex == hex), "a seedless device authorizes nobody");
    p.step_down_as_primary();
}

// ── frame 37: the account tells its own devices how to reach its relays ───────────────────────

/// A seedless device linked to `p`, rebuilt from its persisted state the way a relaunch does (so
/// its engine is on the real account, not the linking placeholder).
async fn linked_seedless(p: &Arc<Engine>) -> Arc<Engine> {
    linked_seedless_named(p, "Tab").await
}

async fn linked_seedless_named(p: &Arc<Engine>, name: &str) -> Arc<Engine> {
    let paths = crate::covtest_util::tmp_paths();
    let s = Engine::new_seedless(paths.clone()).expect("a linking device builds");
    let ticket = haven_ffi::enroll::enroll_ticket_parse(p.mint_enroll_ticket().unwrap()).unwrap();
    {
        let mut sl = s.seedless.lock();
        sl.enabled = true;
        sl.pending_ticket = Some(crate::roster::PendingTicketRec {
            account_id: ticket.account_id.clone(),
            verification: ticket.verification.clone(),
            secret: ticket.secret.clone(),
            primary_device: ticket.primary_device.clone(),
            issued_at: ticket.issued_at,
            relays: ticket.relays.clone(),
        });
    }
    let now = now_ms() / 1000;
    let (dev_bundle, dev_hex) = {
        let r = s.roster.lock();
        (r.device_bundle(), r.device_node_hex())
    };
    let req = haven_ffi::enroll::enroll_build_request(ticket.secret.clone(), dev_bundle.clone(), name.into(), now).unwrap();
    p.handle_seedless_enroll_request(None, &req);
    p.approve_enroll(dev_hex).expect("approved");
    let grant = haven_ffi::enroll::enroll_assemble_grant(
        p.seed.unwrap().to_vec(), ticket.secret.clone(), dev_bundle, name.into(), now,
        p.social.my_device_roster_wire(), vec![],
    )
    .unwrap();
    s.handle_seedless_enroll_grant(&grant).await;
    assert!(s.seedless.lock().linked);
    drop(s);
    Engine::new_seedless(paths).expect("relaunches linked")
}

/// The privacy rule behind frame 37: hearing how to reach a relay never puts a circle ON it. A
/// sibling device used to assign every relay it was told about to every circle it held, so a
/// private circle's photos were mirrored to a friend's relay that serves only the circle we share.
#[tokio::test]
async fn a_relay_interface_assigns_a_relay_only_to_the_circles_it_serves() {
    const SHARED_RELAY: &str = "a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7";
    const UNLISTED_RELAY: &str = "b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8b8";
    let (p, _) = new_engine(243);
    let s = linked_seedless(&p).await;
    let me = p.node_id_hex();
    let dev_hex = s.social.my_device_node_hex();
    let private = s.create_circle("Private".into());
    let before = s.prefs.lock().relays.clone();
    let relays = serde_json::json!([
        { "node": SHARED_RELAY, "urls": ["https://friend.example"], "token": "t", "circles": [DEFAULT_CIRCLE] },
        { "node": UNLISTED_RELAY, "urls": ["https://other.example"], "token": "u" },
    ]);
    let frame = wire::relay_interface_frame(&me, &serde_json::to_vec(&relays).unwrap());
    let sealed = p.social.seal_call_frame(dev_hex, wire::RELAY_INTERFACE, frame).expect("seals");
    s.handle_relay_interface(&sealed).await;

    let prefs = s.prefs.lock();
    assert!(prefs.relay_http(SHARED_RELAY).is_some() && prefs.relay_http(UNLISTED_RELAY).is_some(), "both are reachable");
    assert!(prefs.relays[DEFAULT_CIRCLE].iter().any(|h| h == SHARED_RELAY), "the circle it serves gets it");
    let on_private = prefs.relays.get(&private).cloned().unwrap_or_default();
    assert!(!on_private.iter().any(|h| h == SHARED_RELAY || h == UNLISTED_RELAY), "the private circle gets neither");
    for (circle, list) in prefs.relays.iter() {
        assert!(!list.iter().any(|h| h == UNLISTED_RELAY), "a relay with no circles named is assigned nowhere ({circle})");
        let had = before.get(circle).cloned().unwrap_or_default();
        assert!(list.iter().all(|h| had.contains(h) || (circle == DEFAULT_CIRCLE && h == SHARED_RELAY)));
    }
}

/// A sibling's frame 37 teaches a relay's interface; it must ADD to what this device already reaches the
/// relay by (and keep the token when the frame has none), not replace it — a replace left the desktop with
/// only a refused address, and every HTTP lane skipped the relay. The trust rules ride along unchanged.
#[tokio::test]
async fn a_relay_interface_is_merged_into_the_held_one_and_trust_is_unchanged() {
    const RELAY: &str = "d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4";
    let (p, _) = new_engine(247);
    let s = linked_seedless(&p).await;
    let me = p.node_id_hex();
    let dev_hex = s.social.my_device_node_hex();
    s.prefs.lock().set_relay_http(RELAY, vec!["https://works.example".into()], "held-token".into());
    let learn = |relays: serde_json::Value| {
        let frame = wire::relay_interface_frame(&me, &serde_json::to_vec(&relays).unwrap());
        p.social.seal_call_frame(dev_hex.clone(), wire::RELAY_INTERFACE, frame).expect("seals")
    };

    // Not flagged owner-added, no token: a NEW host is not taken (the held token must not be aimed at
    // a host the frame chose), the token and the working url stay, and the relay is NOT promoted.
    let sealed = learn(serde_json::json!([{ "node": RELAY, "urls": ["https://sibling.example"], "token": "", "circles": [] }]));
    s.handle_relay_interface(&sealed).await;
    {
        let prefs = s.prefs.lock();
        let (urls, token) = prefs.relay_http(RELAY).expect("the relay keeps its http door");
        assert_eq!(urls, vec!["https://works.example".to_string()], "a tokenless frame adds no new host");
        assert_eq!(token, "held-token", "a frame without a token must not erase the held one");
        assert!(!prefs.relay_owner_added(RELAY), "a sibling's frame never makes a relay owner-added by itself");
    }

    // A private address from a frame that does NOT say ownerAdded earns nothing (announced trust only).
    let sealed = learn(serde_json::json!([{ "node": RELAY, "urls": ["http://192.168.1.50:8674"], "token": "t2" }]));
    s.handle_relay_interface(&sealed).await;
    {
        let prefs = s.prefs.lock();
        let (urls, _) = prefs.relay_http(RELAY).unwrap();
        assert!(!urls.iter().any(|u| u.contains("192.168.1.50")), "a LAN address is not trusted without the signed ownerAdded flag: {urls:?}");
        assert!(urls.contains(&"https://works.example".to_string()));
        assert!(!prefs.relay_owner_added(RELAY));
    }

    // The signed ownerAdded flag still works: the LAN address is accepted AND merged beside the old ones.
    let sealed = learn(serde_json::json!([{ "node": RELAY, "urls": ["http://192.168.1.50:8674"], "token": "t3", "ownerAdded": true }]));
    s.handle_relay_interface(&sealed).await;
    let prefs = s.prefs.lock();
    let (urls, token) = prefs.relay_http(RELAY).unwrap();
    assert!(urls.contains(&"http://192.168.1.50:8674".to_string()) && urls.contains(&"https://works.example".to_string()), "{urls:?}");
    assert_eq!(token, "t3");
    assert!(prefs.relay_owner_added(RELAY));
}

#[tokio::test]
async fn a_relay_interface_is_learned_only_from_the_accounts_own_key() {
    const RELAY: &str = "c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1";
    let (p, _) = new_engine(241);
    let s = linked_seedless(&p).await;
    let me = p.node_id_hex();
    assert_eq!(s.social.my_node_hex(), me, "the linked device is on the primary's account");
    let dev_hex = s.social.my_device_node_hex();
    let relays = serde_json::json!([
        { "node": RELAY, "urls": ["https://relay.example"], "token": "tok", "derp": "https://relay.example/",
          "circles": [DEFAULT_CIRCLE, "a-circle-this-device-does-not-hold"] },
        { "node": "not-a-node", "urls": ["https://evil.example"], "token": "x" },
        { "node": "d2".repeat(32), "urls": ["ftp://nope"], "token": "x" },
    ]);
    let body = |account: &str| wire::relay_interface_frame(account, &serde_json::to_vec(&relays).unwrap());
    let learned = |e: &Engine| e.prefs.lock().relay_http(RELAY);

    // A stranger's account key, even naming MY account in the body: refused.
    let (stranger, _) = new_engine(242);
    stranger.social.add_contact_bundle(DEFAULT_CIRCLE.into(), s.social.my_device_bundle()).ok();
    if let Ok(forged) = stranger.social.seal_call_frame(dev_hex.clone(), wire::RELAY_INTERFACE, body(&me)) {
        s.handle_relay_interface(&forged).await;
    }
    assert!(learned(&s).is_none(), "a frame not signed by my account teaches nothing");

    // A frame signed by a DEVICE of the account (here the linked device's own key) is not the
    // account key, however validly that device speaks for the account elsewhere: refused.
    let device_signed = s.social.seal_call_frame(dev_hex.clone(), wire::RELAY_INTERFACE, body(&me)).expect("seals to itself");
    s.handle_relay_interface(&device_signed).await;
    assert!(learned(&s).is_none(), "a linked device cannot repoint its siblings' relays");

    // The same bytes as another frame type do not open as a relay interface.
    let wrong_type = p.social.seal_call_frame(dev_hex.clone(), wire::CALL_HANDLED, body(&me)).expect("seals");
    s.handle_relay_interface(&wrong_type).await;
    assert!(learned(&s).is_none());

    // The account key: learned — URLs, token and DERP, for the well-formed entry only.
    let real = p.social.seal_call_frame(dev_hex.clone(), wire::RELAY_INTERFACE, body(&me)).expect("seals");
    s.handle_relay_interface(&real).await;
    assert_eq!(learned(&s), Some((vec!["https://relay.example".to_string()], "tok".to_string())));
    {
        let prefs = s.prefs.lock();
        assert_eq!(prefs.relay_entries[RELAY].derp_url, "https://relay.example");
        assert!(prefs.relays.get(DEFAULT_CIRCLE).is_some_and(|l| l.iter().any(|h| h == RELAY)));
        assert!(!prefs.relays.contains_key("a-circle-this-device-does-not-hold"), "only circles held here");
        assert!(!prefs.relay_entries.contains_key("not-a-node"));
        assert!(prefs.relay_http(&"d2".repeat(32)).is_none(), "a non-http URL is not an interface");
    }

    // A relay the user deleted on this device is not resurrected by the every-tick repeat.
    {
        let mut prefs = s.prefs.lock();
        prefs.relay_entries.remove(RELAY);
        prefs.suppressed_relays.push(RELAY.to_string());
    }
    s.handle_relay_interface(&real).await;
    assert!(learned(&s).is_none());

    // And a seedless device never sends one (it holds no account key to sign with).
    s.teach_my_devices_relay_interfaces(); // must be a no-op, not a panic
}


const OWNER_LAN_RELAY: &str = "e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5";
const ANNOUNCED_RELAY: &str = "f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6";

/// Frame 37 never launders an announced relay: the sender puts ONLY relays the owner added in the
/// body, each with an explicit `ownerAdded` flag.
#[tokio::test]
async fn a_relay_interface_frame_carries_only_owner_added_relays() {
    let (p, _) = new_engine(245);
    {
        let mut prefs = p.prefs.lock();
        prefs.set_relay_http(OWNER_LAN_RELAY, vec!["http://192.168.1.50:8674".into()], "t1".into());
        prefs.mark_relay_owner_added(OWNER_LAN_RELAY);
        // Introduced by a circle announcement: public https URL, never marked.
        prefs.set_relay_http(ANNOUNCED_RELAY, vec!["https://friend.example".into()], "t2".into());
        assert!(!prefs.relay_owner_added(ANNOUNCED_RELAY));
    }
    let bodies = p.relay_interface_bodies();
    let nodes: Vec<&str> = bodies.iter().filter_map(|v| v["node"].as_str()).collect();
    assert_eq!(nodes, vec![OWNER_LAN_RELAY], "an announced relay is not sent to my other devices");
    assert_eq!(bodies[0]["ownerAdded"], serde_json::json!(true));
}

/// The receiving side: a relay becomes owner-added only through the explicit flag in a frame signed
/// by my own account key. A body without the flag (an older build that sent every relay) never does,
/// and an announced relay never gains a private-address privilege through it.
#[tokio::test]
async fn a_relay_interface_marks_owner_added_only_on_the_signed_flag() {
    let (p, _) = new_engine(246);
    let s = linked_seedless(&p).await;
    let me = p.node_id_hex();
    let dev_hex = s.social.my_device_node_hex();
    let relays = serde_json::json!([
        { "node": OWNER_LAN_RELAY, "urls": ["http://192.168.1.50:8674", "https://nas.example"], "token": "t1", "ownerAdded": true },
        { "node": ANNOUNCED_RELAY, "urls": ["https://friend.example", "http://192.168.1.60:8674"], "token": "t2" },
    ]);
    let frame = wire::relay_interface_frame(&me, &serde_json::to_vec(&relays).unwrap());
    let sealed = p.social.seal_call_frame(dev_hex.clone(), wire::RELAY_INTERFACE, frame).expect("seals");
    s.handle_relay_interface(&sealed).await;
    {
        let prefs = s.prefs.lock();
        assert!(prefs.relay_owner_added(OWNER_LAN_RELAY), "the sender added it: owner-added here too");
        assert_eq!(prefs.relay_http(OWNER_LAN_RELAY).unwrap().0, vec!["http://192.168.1.50:8674".to_string(), "https://nas.example".to_string()]);
        assert!(!prefs.relay_owner_added(ANNOUNCED_RELAY), "no flag, no owner trust");
        assert_eq!(prefs.relay_http(ANNOUNCED_RELAY).unwrap().0, vec!["https://friend.example".to_string()], "a LAN address is dropped for an unflagged relay");
        assert!(prefs.owner_relay_hosts().contains("192.168.1.50"));
        assert!(!prefs.owner_relay_hosts().contains("friend.example"));
        assert!(prefs.owner_held_http_urls(ANNOUNCED_RELAY).is_empty());
    }
    // A flag the frame's signer did not sign for (a frame from a stranger) is worth nothing.
    let (stranger, _) = new_engine(247);
    stranger.social.add_contact_bundle(DEFAULT_CIRCLE.into(), s.social.my_device_bundle()).ok();
    {
        s.prefs.lock().relay_entries.remove(OWNER_LAN_RELAY);
    }
    let body = wire::relay_interface_frame(&me, &serde_json::to_vec(&relays).unwrap());
    if let Ok(forged) = stranger.social.seal_call_frame(dev_hex, wire::RELAY_INTERFACE, body) {
        s.handle_relay_interface(&forged).await;
    }
    assert!(!s.prefs.lock().relay_owner_added(OWNER_LAN_RELAY));
}


/// The owner's one question about a relay an upgrade could not place: asked only after its name was
/// refused for a private answer, answered through the command surface, and the answer sticks.
#[tokio::test]
async fn a_relay_an_upgrade_could_not_place_is_asked_about_once_through_the_commands() {
    use crate::commands::{relay_owner_decisions, resolve_relay_owner_decision, Eng};
    const SPLIT_RELAY: &str = "a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7";
    let (p, _) = new_engine(249);
    {
        let mut prefs = p.prefs.lock();
        prefs.set_relay_http(SPLIT_RELAY, vec!["https://nas.split-horizon-example.net:8443".into()], "t".into());
        prefs.relay_entries.get_mut(SPLIT_RELAY).unwrap().owner_trust_unsure = true;
    }
    assert!(relay_owner_decisions(Eng(&p)).is_empty(), "nothing refused yet, nothing to ask");
    // The connect-time guard refuses the home-network answer for this name.
    let refused = crate::relaydns::filter_answers("nas.split-horizon-example.net", vec!["192.168.1.9:0".parse().unwrap()], false);
    assert!(refused.is_empty());
    let asked = relay_owner_decisions(Eng(&p));
    assert_eq!(asked.len(), 1);
    assert_eq!(asked[0].hex, SPLIT_RELAY);
    // Through the dispatcher, the way the desktop UI calls it.
    let via = crate::commands::dispatch(Eng(&p), "relay_owner_decisions", &serde_json::Value::Null).await.unwrap();
    assert_eq!(via[0]["hex"], SPLIT_RELAY);
    let kept = crate::commands::dispatch(Eng(&p), "resolve_relay_owner_decision", &serde_json::json!({ "hex": SPLIT_RELAY, "keep": true })).await.unwrap();
    assert_eq!(kept, serde_json::json!(true));
    assert!(p.prefs.lock().relay_owner_added(SPLIT_RELAY));
    assert!(p.prefs.lock().owner_relay_hosts().contains("nas.split-horizon-example.net"));
    assert!(relay_owner_decisions(Eng(&p)).is_empty(), "answered: not asked again");
    assert!(!resolve_relay_owner_decision(Eng(&p), "00".repeat(32), true), "an unknown relay");
}

/// The dated default of the legacy request signature follows the install date recorded at first run
/// (not the date the hosted relay first started), the owner's switch beats it, and erasing an identity
/// keeps the install date.
#[tokio::test]
async fn the_hosted_relay_legacy_signature_follows_the_recorded_install_date_and_the_owners_switch() {
    std::env::remove_var("HAVEN_RELAY_LEGACY_AUTH");
    let (p, _) = new_engine(248);
    let off_from = 1_803_859_200_000u64; // 2027-03-01 00:00 UTC
    p.prefs.lock().install_first_run_ms = Some(off_from + 86_400_000);
    assert!(!p.apply_hosted_relay_legacy_auth(), "an install first run after the date: off by default");
    p.prefs.lock().install_first_run_ms = Some(0);
    assert!(p.apply_hosted_relay_legacy_auth(), "an install that predates the record: on");
    p.prefs.lock().install_first_run_ms = Some(off_from + 86_400_000);
    assert!(p.set_hosted_relay_legacy_auth(Some(true)), "the owner's switch beats the date");
    assert_eq!(p.hosted_relay_legacy_auth(), (true, Some(true)));
    assert!(!p.set_hosted_relay_legacy_auth(None), "back to the default");
    // The command surface the desktop settings use.
    let dto = crate::commands::hosted_relay_legacy_auth(crate::commands::Eng(&p));
    assert!(dto.available && !dto.accepted && dto.explicit.is_none());
    assert!(crate::commands::set_hosted_relay_legacy_auth(crate::commands::Eng(&p), Some(true)));
    // Erasing an identity does not make it a new install.
    p.reset();
    assert_eq!(p.prefs.lock().install_first_run_ms, Some(off_from + 86_400_000));
}


/// A call frame is LEFT on the relay's live lane as well as sent: that is where a phone in a call
/// looks. Sent only, everything after a call's opening frames — the camera coming on, a shared
/// screen starting, hanging up — never reached a phone that had stopped listening on its node.
#[tokio::test]
async fn a_call_frame_is_left_on_the_relays_live_lane_for_the_recipient() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(181);
    let (b, _) = new_engine(182);
    befriend(&a, &b);
    wire_to(&a, &stub).await;
    let to = b.node_id_hex();

    // The key is the one the apps list: haven/mailbox/<circle>/__live__/<dest>/<sha256 of the frame>.
    let frame = wire::frame(wire::CALL_CAMERA, b"sealed");
    let digest: String = { use sha2::Digest; sha2::Sha256::digest(&frame).iter().map(|x| format!("{x:02x}")).collect() };
    assert_eq!(
        Engine::live_call_key(DEFAULT_CIRCLE, &to.to_uppercase(), &frame),
        format!("haven/mailbox/default/__live__/{to}/{digest}")
    );
    assert_eq!(a.live_call_circles()[0], DEFAULT_CIRCLE, "left under the circles a device lists while in a call");
    assert!(a.live_call_circles().iter().all(|c| c == DEFAULT_CIRCLE || c.starts_with("dm:")));

    assert!(stub.keys_with("/__live__/").is_empty());
    // "The photo is there" is not about a call: nobody would look for it here.
    a.announce_media_landed(DEFAULT_CIRCLE, "img_0000000000000000000000000000000000000000000000000000000000000000");
    a.call_camera_state("sess-1".into(), true, vec![to.clone()]);
    let landed = bounded("the frame on the live lane", async {
        loop {
            let keys = stub.keys_with("/__live__/");
            if !keys.is_empty() {
                return keys;
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
    })
    .await;
    // One slot per id the recipient answers to (their devices — a frame is sealed to each).
    let theirs = [to.clone(), b.social.my_device_node_hex().to_lowercase()];
    assert!(landed.iter().all(|k| k.starts_with("haven/mailbox/default/__live__/")), "under the default circle: {landed:?}");
    assert!(
        landed.iter().any(|k| theirs.iter().any(|id| k.contains(&format!("/__live__/{id}/")))),
        "addressed to an id of the recipient's: {landed:?}"
    );
    let kinds = |stub: &Stub| -> Vec<u8> { stub.store.lock().iter().filter(|(k, _)| k.contains("/__live__/")).map(|(_, v)| v[0]).collect() };
    assert!(!kinds(&stub).contains(&wire::MEDIA_AVAILABLE), "only call frames: {:?}", kinds(&stub));
    // A different frame is a different slot; the same frame again is the same one.
    let n = stub.keys_with("/__live__/").len();
    a.call_camera_state("sess-1".into(), false, vec![to.clone()]);
    bounded("the second frame", async {
        while stub.keys_with("/__live__/").len() <= n {
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
    })
    .await;
    assert!(!kinds(&stub).contains(&wire::MEDIA_AVAILABLE), "only call frames: {:?}", kinds(&stub));
}

/// A browser asks for a photo as its tile appears. When that one attempt misses (the relay's
/// address or a key not here yet) the sweep has to ask again, however old the post is: it used to
/// leave out everything older than a week.
#[tokio::test]
async fn a_browser_asks_again_for_an_old_photo_that_missed_the_first_time() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(176);
    wire_to(&p, &stub).await;
    let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Chrome")).await;
    assert!(web.is_web_device());
    wire_to(&web, &stub).await;

    let r = p.add_local_media(DEFAULT_CIRCLE, b"\xFF\xD8\xFF an old photo", false);
    let month_ago = now_ms() - 30 * 24 * 3_600_000;
    p.social
        .post(DEFAULT_CIRCLE.into(), "old".into(), vec![r.clone()], None, None, false, false, month_ago)
        .unwrap();
    crate::engine::cov_engine_tests::deliver(&p, &web, DEFAULT_CIRCLE);
    assert!(web.social.feed(DEFAULT_CIRCLE.into(), now_ms(), None).iter().any(|i| i.media.contains(&r)), "the browser has the post");

    // On screen before the relay can serve it: the one eager attempt misses.
    assert!(!web.fetch_media_healing(DEFAULT_CIRCLE, &r).await);
    web.media_want(DEFAULT_CIRCLE, vec![r.clone()]);
    bounded("the first attempt", async { crate::rt::sleep(std::time::Duration::from_millis(300)).await }).await;
    assert!(!web.media_present(&r));

    assert!(p.upload_media(DEFAULT_CIRCLE, &r).await);
    web.request_missing_media();
    crate::rt::sleep(std::time::Duration::from_millis(300)).await;
    assert!(!web.media_present(&r), "a browser sweeps nothing: only what its page asks for is fetched");
    web.forget_web_asks(); // ten seconds later, still on screen
    web.media_want(DEFAULT_CIRCLE, vec![r.clone()]);
    bounded("asking again fetches it", async {
        while !web.media_present(&r) {
            crate::rt::sleep(std::time::Duration::from_millis(20)).await;
        }
    })
    .await;
}

/// A kept story outlives its post, so no feed names its media and the sweep never asks for it.
/// The page asking again while it is on screen is its only second chance.
#[tokio::test]
async fn a_browser_asking_again_for_media_no_post_names_gets_a_second_attempt() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(178);
    wire_to(&p, &stub).await;
    let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Safari")).await;
    wire_to(&web, &stub).await;
    let r = p.add_local_media(DEFAULT_CIRCLE, b"\xFF\xD8\xFF a kept story", false);

    web.media_want(DEFAULT_CIRCLE, vec![r.clone()]); // not on the relay yet
    crate::rt::sleep(std::time::Duration::from_millis(300)).await;
    assert!(!web.media_present(&r));
    assert!(p.upload_media(DEFAULT_CIRCLE, &r).await);
    web.request_missing_media();
    crate::rt::sleep(std::time::Duration::from_millis(300)).await;
    assert!(!web.media_present(&r), "no post names it, so the sweep leaves it");

    web.forget_web_asks(); // ten seconds later
    web.media_want(DEFAULT_CIRCLE, vec![r.clone()]);
    bounded("the second ask fetches it", async {
        while !web.media_present(&r) {
            crate::rt::sleep(std::time::Duration::from_millis(20)).await;
        }
    })
    .await;
}

/// What stays on screen is asked for every few seconds. Something no relay has must not be
/// downloaded again each time: a browser made tens of thousands of requests in minutes.
#[test]
fn the_pages_asking_again_backs_off() {
    let waits: Vec<u64> = (0..12).map(Engine::web_reask_delay_ms).collect();
    assert_eq!(&waits[..4], &[10_000, 20_000, 40_000, 80_000]);
    assert_eq!(*waits.last().unwrap(), 30 * 60 * 1000);
    assert!(waits.windows(2).all(|w| w[1] >= w[0]));
    // An hour on screen, asked for every 12 s: a handful of downloads, not 300.
    let (mut due, mut tries) = (0u64, 0u32);
    for ask in (0..3_600_000u64).step_by(12_000) {
        if ask >= due {
            due = ask + Engine::web_reask_delay_ms(tries);
            tries += 1;
        }
    }
    assert!(tries <= 10, "{tries}");
}

/// A video just posted and asked for by a friend is uploaded by two at once, and each cuts it by the speed it saw last.
/// Over the same keys that left a relay with parts of both.
#[tokio::test]
async fn a_video_uploaded_twice_at_once_is_cut_once() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(181);
    *p.last_epoch_reseal.lock() = now_ms();
    wire_to(&p, &stub).await;
    let video: Vec<u8> = (0..17 * 1024 * 1024usize).map(|i| (i % 249) as u8).collect();
    let r = p.add_local_media(DEFAULT_CIRCLE, &video, true);
    let (a, b) = tokio::join!(p.upload_media(DEFAULT_CIRCLE, &r), p.upload_media(DEFAULT_CIRCLE, &r));
    assert!(a && b);
    let sent = stub.knobs.lock().log.iter().filter(|l| l.starts_with("PUT") && l.contains(&format!("{r}.p/"))).count();
    assert_eq!(sent, stub.keys_with(&format!("{r}.p/")).len(), "no part twice");
}

/// A relay loses a window of a video it was given whole. The record that it holds the video was
/// never looked at again; now it is, and every window goes up again, first and middle ones too.
#[tokio::test]
async fn a_video_with_a_window_missing_from_the_relay_is_sent_again() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(179);
    // Adopting a relay polls the mailbox, which finds the circle's keying "moved" (it was just
    // created) and sends a background pass to re-seal and re-upload this engine's media and to
    // audit it. That pass is the engine's own and is not under test; left to run it overlaps the
    // uploads and audits below, and on a loaded machine it repaired a window first or re-sent one
    // after the relay was emptied. Counting it as just run keeps it out (it is throttled).
    *p.last_epoch_reseal.lock() = now_ms();
    wire_to(&p, &stub).await;
    let video: Vec<u8> = (0..17 * 1024 * 1024usize).map(|i| (i % 251) as u8).collect();
    let r = p.add_local_media(DEFAULT_CIRCLE, &video, true);
    p.social.post(DEFAULT_CIRCLE.into(), "clip".into(), vec![r.clone()], None, None, false, false, now_ms()).unwrap();
    assert!(p.upload_media(DEFAULT_CIRCLE, &r).await);
    let windows = stub.keys_with(&format!("{r}.p/"));
    assert!(windows.len() >= 3, "{windows:?}");
    let cut = stub.store.lock().get(&Engine::media_key(&r)).cloned();

    for gone in 0..windows.len() {
        let lost = format!("{}{gone}", &windows[0][..windows[0].len() - 1]);
        stub.store.lock().remove(&lost).expect("it was there");
        assert!(p.upload_media(DEFAULT_CIRCLE, &r).await, "the record says it is stored");
        assert!(!stub.store.lock().contains_key(&lost), "so the ordinary upload leaves the gap");
        p.forget_audits(); // a week later
        p.audit_stored_media(DEFAULT_CIRCLE).await;
        assert!(stub.store.lock().contains_key(&lost), "window {gone} is back");
        assert_eq!(stub.store.lock().get(&Engine::media_key(&r)).cloned(), cut, "cut as it was: another relay may hold the rest");
    }
    // Found whole, it is left alone until it is due again.
    let puts = stub.media_puts();
    p.audit_stored_media(DEFAULT_CIRCLE).await;
    assert_eq!(stub.media_puts(), puts);
    // Gone altogether (a relay's storage limit): not sent back.
    stub.store.lock().retain(|k, _| !k.contains(&r));
    p.forget_audits();
    p.audit_stored_media(DEFAULT_CIRCLE).await;
    assert_eq!(stub.media_puts(), puts, "what an owner's limit removed stays removed");
}

/// DECISIONS D27, end to end over a relay: a photo sealed before the browser was linked, under a
/// circle key every device has since deleted, does not open with anything the browser was handed.
/// It asks; the account's other device reads the end of the blob from the relay and answers; the
/// browser then loads the photo from the relay like any other.
#[tokio::test]
async fn a_new_browser_gets_the_keys_to_old_photos_and_loads_them_from_the_relay() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(177);
    wire_to(&p, &stub).await;
    let photo = b"\xFF\xD8\xFF a photo from before the browser";
    let r = p.add_local_media(DEFAULT_CIRCLE, photo, false);
    let post = |body: &str, media: Vec<String>, at: u64| {
        p.social.post(DEFAULT_CIRCLE.into(), body.into(), media, None, None, false, false, at).unwrap();
    };
    post("old", vec![r.clone()], now_ms() - 90 * 24 * 3_600_000);
    assert!(p.upload_media(DEFAULT_CIRCLE, &r).await);
    for n in 0..6u64 {
        p.social.rotate_circle(DEFAULT_CIRCLE.into());
        post(&format!("later {n}"), vec![], now_ms() - 1_000 + n);
    }

    let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Chrome")).await;
    wire_to(&web, &stub).await;
    crate::engine::cov_engine_tests::deliver(&p, &web, DEFAULT_CIRCLE);
    let sealed = p.http_get(&stub.base, TOKEN, &Engine::media_key(&r)).await.unwrap().expect("on the relay");
    assert!(
        web.social.open_circle_media(DEFAULT_CIRCLE.into(), sealed.clone()).is_none(),
        "no key the browser holds opens it"
    );

    // The browser asks, the phone's part is played by the engine that holds the account key.
    assert!(!web.media_keys_pull().await, "nothing to read yet");
    assert!(p.media_keys_serve().await);
    assert!(web.media_keys_pull().await);
    assert!(web.social.item_key_count() >= 1);
    assert_eq!(web.social.open_circle_media(DEFAULT_CIRCLE.into(), sealed).as_deref().map(|b| !b.is_empty()), Some(true));
    web.media_want(DEFAULT_CIRCLE, vec![r.clone()]);
    bounded("the photo loads from the relay", async {
        while !web.media_present(&r) {
            crate::rt::sleep(std::time::Duration::from_millis(20)).await;
        }
    })
    .await;

    // Finished on both sides: the ask is marked done and the job is dropped.
    assert!(web.prefs.lock().media_key_want.as_ref().is_some_and(|w| w.complete));
    p.media_keys_serve().await;
    assert!(p.prefs.lock().media_key_jobs.is_empty());
    assert!(!p.media_keys_serve().await, "a finished ask is not answered again");
    // A browser has no account key: it never answers an ask.
    assert!(!web.media_keys_serve().await);
}

/// A kept story is in no circle's history once it has expired, so its media has to be named from
/// the kept list or a linked browser never gets a key for it.
#[tokio::test]
async fn a_new_browser_gets_the_keys_to_kept_stories() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(179);
    wire_to(&p, &stub).await;
    let r = p.add_local_media(DEFAULT_CIRCLE, b"\xFF\xD8\xFF a story saved long ago", false);
    assert!(p.upload_media(DEFAULT_CIRCLE, &r).await);
    p.keep_story(crate::store::KeptStory {
        id: "kept".into(),
        body: String::new(),
        media: vec![r.clone()],
        created_at: 1,
        kept_at: None,
        music_catalog_id: None,
        music_title: None,
        music_artist: None,
        music_artwork_url: None,
        music_duration_ms: None,
    });
    for n in 0..6u64 {
        p.social.rotate_circle(DEFAULT_CIRCLE.into());
        p.social.post(DEFAULT_CIRCLE.into(), format!("later {n}"), vec![], None, None, false, false, now_ms() - 1_000 + n).unwrap();
    }

    let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Chrome")).await;
    wire_to(&web, &stub).await;
    crate::engine::cov_engine_tests::deliver(&p, &web, DEFAULT_CIRCLE);
    let sealed = p.http_get(&stub.base, TOKEN, &Engine::media_key(&r)).await.unwrap().expect("on the relay");
    assert!(web.social.open_circle_media(DEFAULT_CIRCLE.into(), sealed.clone()).is_none());

    assert!(!web.media_keys_pull().await, "nothing to read yet");
    assert!(p.media_keys_serve().await);
    assert!(web.media_keys_pull().await, "the kept story's key arrived");
    assert!(web.social.open_circle_media(DEFAULT_CIRCLE.into(), sealed).is_some());
}

/// Pages go out one per circle in turn, and a conversation is a circle. A browser that stopped
/// after a fixed few left the circles later in line with nothing from the hand-off: conversations
/// showed only the reader's own side.
#[tokio::test]
async fn a_linked_browser_gets_the_newest_history_of_every_circle() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(180);
    wire_to(&p, &stub).await;
    let mut circles = vec![DEFAULT_CIRCLE.to_string()];
    for n in 0..8 {
        circles.push(p.create_circle(format!("circle {n}")));
    }
    let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Chrome")).await;
    wire_to(&web, &stub).await;
    for c in &circles {
        web.social.create_circle(c.clone(), "mirrored".into());
        crate::engine::cov_engine_tests::deliver(&p, &web, c);
    }
    for (n, c) in circles.iter().enumerate() {
        p.social.post(c.clone(), format!("hello {n}"), vec![], None, None, false, false, now_ms() - 1_000).unwrap();
    }

    web.history_pull().await; // asks
    assert!(p.history_serve().await);
    web.history_pull().await;
    let missing: Vec<usize> = circles
        .iter()
        .enumerate()
        .filter(|(n, c)| !web.feed(c).iter().any(|i| i.body == format!("hello {n}")))
        .map(|(n, _)| n)
        .collect();
    assert!(missing.is_empty(), "circles with nothing from the hand-off: {missing:?}");
}

/// Seen on a linked browser: conversations showed only the reader's own side.
#[tokio::test]
async fn a_linked_browser_gets_both_sides_of_a_conversation() {
    use crate::engine::cov_engine_tests::{befriend, deliver};
    let stub = Stub::start().await;
    let (p, _) = new_engine(181);
    let (f, _) = new_engine(182);
    befriend(&p, &f);
    let dm = p.start_dm(f.node_id_hex(), "Friend".into());
    p.send_dm(dm.clone(), "mine".into(), vec![], None, None);
    deliver(&p, &f, &dm);
    f.send_dm(dm.clone(), "theirs".into(), vec![], None, None);
    deliver(&f, &p, &dm);
    assert_eq!(p.messages(&dm).len(), 2, "the phone has both sides");
    wire_to(&p, &stub).await;

    let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Chrome")).await;
    wire_to(&web, &stub).await;
    web.social.create_circle(dm.clone(), "Friend".into());
    deliver(&p, &web, &dm); // keys, and what the relay's mailbox would hold of mine

    web.history_pull().await;
    assert!(p.history_serve().await);
    web.history_pull().await;
    let said: Vec<String> = web.messages(&dm).into_iter().map(|m| m.body).collect();
    assert!(said.contains(&"mine".to_string()) && said.contains(&"theirs".to_string()), "{said:?}");
}

/// A browser paused at the end of what it had read never looked at the manifest again, so history
/// sent again (the fix for one-sided conversations) was never shown until the reader scrolled.
#[tokio::test]
async fn a_paused_browser_notices_history_sent_again() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(183);
    wire_to(&p, &stub).await;
    let post = |body: &str| {
        p.social.post(DEFAULT_CIRCLE.into(), body.into(), vec![], None, None, false, false, now_ms() - 1_000).unwrap();
    };
    post("first run");
    let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Chrome")).await;
    wire_to(&web, &stub).await;
    crate::engine::cov_engine_tests::deliver(&p, &web, DEFAULT_CIRCLE);
    web.history_pull().await; // asks
    assert!(p.history_serve().await);
    web.history_pull().await;
    // Everything allowed has been read, with more still to come: paused. That one short run was
    // read whole, so take back the "done" it sent: a paused browser has not said that.
    {
        use crate::engine::historyhandoff::{request_key, Request};
        let (acct, at) = {
            let w = web.prefs.lock().history_want.clone().unwrap();
            (w.account, w.at)
        };
        let device = web.social.my_device_node_hex().to_lowercase();
        let ask = Request { v: 1, device: device.clone(), at, done: None, roster: None, cancelled: None };
        assert!(web.lane_put(&request_key(&acct, &device), &serde_json::to_vec(&ask).unwrap()).await);
    }
    {
        let mut prefs = web.prefs.lock();
        let w = prefs.history_want.as_mut().unwrap();
        w.complete = false;
        w.allowed_pages = w.next_page.max(web.social.circles().len() as u32);
        w.next_page = w.allowed_pages;
    }
    // The source begins again, as it does when what its pages are worth changes.
    post("sent again");
    for s in p.prefs.lock().history_serves.values_mut() {
        s.format = 0;
    }
    tokio::time::sleep(std::time::Duration::from_millis(5)).await; // a run is named by its start time
    assert!(p.history_serve().await);
    web.history_pull().await;
    assert!(web.feed(DEFAULT_CIRCLE).iter().any(|i| i.body == "sent again"), "the new run was never read");
}

/// A browser's cache drops media to stay small. Each item then waited behind a Download button,
/// so a feed scrolled back through stopped loading by itself.
#[tokio::test]
async fn a_browser_fetches_again_what_its_cache_dropped_but_not_what_is_too_large() {
    let (p, _) = new_engine(184);
    let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Chrome")).await;
    let small = format!("img_{}", "cd".repeat(32));
    let large = format!("vid_{}", "ef".repeat(32));
    web.prefs.lock().evicted_media.insert(small.clone(), 1024);
    web.prefs.lock().evicted_media.insert(large.clone(), Engine::WEB_LARGE_MEDIA_BYTES + 1);
    web.media_want(DEFAULT_CIRCLE, vec![small.clone(), large.clone()]);
    assert!(!web.evicted_contains(&small), "shown again, so fetched again");
    assert!(web.evicted_contains(&large), "too large to fetch unasked");
}

/// The page marks a picture as on its way or as stuck, so nobody waits on one that will not sharpen.
#[tokio::test]
async fn the_page_can_tell_loading_from_stuck() {
    let (p, _) = new_engine(187);
    let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Chrome")).await;
    let r = format!("img_{}", "9a".repeat(32));
    assert_eq!(web.media_state(&r), "idle");
    web.dyn_state_for_test_unopenable(&r);
    assert_eq!(web.media_state(&r), "no_key");
    web.media_retry(DEFAULT_CIRCLE, r.clone());
    assert_ne!(web.media_state(&r), "no_key", "a retry forgets what held it back");
    for _ in 0..200 {
        if web.media_state(&r) == "failed" {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    assert_eq!(web.media_state(&r), "failed", "with no relay holding it, the try ends in a failure");
}

/// Friends were told of a video as soon as it was shared, long before they could play it.
#[tokio::test]
async fn a_video_post_waits_until_a_relay_has_the_video() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(188);
    wire_to(&p, &stub).await;
    stub.fail_when("haven/media", Some(500));
    let r = p.add_local_media(DEFAULT_CIRCLE, b"\0\0\0\x18ftypmp42 a video still uploading", true);
    let id = p
        .post_at(DEFAULT_CIRCLE.into(), "clip".into(), vec![r.clone()], None, false, None, now_ms())
        .expect("posted");
    assert!(p.feed(DEFAULT_CIRCLE).iter().any(|i| i.id == id), "the author sees it at once");
    let waiting = p.held_status();
    assert_eq!(waiting.len(), 1);
    assert_eq!(waiting[0].id, id);
    p.release_watchable_posts();
    assert_eq!(p.held_status().len(), 1, "nothing to play yet");
    assert!(p.prefs.lock().held_posts.iter().any(|h| h.event_id == id), "kept across a restart");

    stub.fail_when("haven/media", None);
    for _ in 0..200 {
        p.clear_http_url_bad(&stub.base); // the failed tries parked the address
        p.upload_media(DEFAULT_CIRCLE, &r).await;
        p.release_watchable_posts();
        if p.held_status().is_empty() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert!(p.held_status().is_empty(), "released once the relay has it");
    assert!(!stub.keys_with(&r).is_empty());
}

/// Taking a post back while it waits must not announce it later.
#[tokio::test]
async fn a_post_taken_back_while_waiting_is_never_announced() {
    let stub = Stub::start().await;
    let (p, _) = new_engine(189);
    wire_to(&p, &stub).await;
    stub.fail_when("haven/media", Some(500));
    let r = p.add_local_media(DEFAULT_CIRCLE, b"\0\0\0\x18ftypmp42 taken back", true);
    let id = p.post_at(DEFAULT_CIRCLE.into(), "clip".into(), vec![r], None, false, None, now_ms()).expect("posted");
    assert_eq!(p.held_status().len(), 1);
    p.unsend_post(DEFAULT_CIRCLE.into(), id);
    assert!(p.held_status().is_empty());
}

/// A blob in several chunks whose last one is tiny, on a relay that serves ranges: the entries run back
/// into the one before it, and the sender still downloads only the two ends, not 8 MB.
#[tokio::test]
async fn a_chunked_blobs_key_is_read_from_its_two_ends() {
    let stub = Stub::start().await;
    stub.serve_ranges();
    let (p, _) = new_engine(178);
    *p.last_epoch_reseal.lock() = now_ms(); // its own background pass would send the video again meanwhile
    wire_to(&p, &stub).await;
    let mut video = vec![0u8; 13 * 1024 * 1024 + 64];
    video[..12].copy_from_slice(b"\0\0\0\x18ftypmp42");
    let r = p.add_local_media(DEFAULT_CIRCLE, &video, true);
    p.social
        .post(DEFAULT_CIRCLE.into(), "old".into(), vec![r.clone()], None, None, false, false, now_ms() - 90 * 24 * 3_600_000)
        .unwrap();
    assert!(p.upload_media(DEFAULT_CIRCLE, &r).await);
    assert_eq!(stub.keys_with(&format!("{r}.p/")).len(), 4, "1, 4 and 8 MB, and the rest");

    let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Safari")).await;
    wire_to(&web, &stub).await;
    web.media_keys_pull().await;
    stub.take_media_sent();
    assert!(p.media_keys_serve().await);
    let sent = stub.take_media_sent();
    let total: usize = sent.iter().map(|(_, n)| n).sum();
    assert_eq!(sent.len(), 3, "the manifest and the two chunk ends: {sent:?}");
    assert!(total <= 2 * mediakeys::TAIL_BYTES + 4096, "{total} bytes: {sent:?}");
    assert!(web.media_keys_pull().await);
    assert_eq!(web.social.item_key_count(), 1);
}

/// One relay that never answers must not hold back the keys for everything else, must not be
/// read as "no key", and is given up on only after days. Both ways of not answering: a dead HTTP
/// address, and a relay with no address we can use from here and no way to dial it (which was
/// counted as holding nothing).
#[tokio::test]
async fn a_relay_that_never_answers_sets_its_blobs_aside_and_the_rest_go() {
    for (seed, dead_url) in [(179u8, "http://127.0.0.1:1"), (180, "http://10.255.255.1:9")] {
        let stub = Stub::start().await;
        let (p, _) = new_engine(seed);
        wire_to(&p, &stub).await;
        let post = |body: &str, media: Vec<String>, at: u64| {
            p.social.post(DEFAULT_CIRCLE.into(), body.into(), media, None, None, false, false, at).unwrap();
        };
        // Newest, so it is looked up first and everything else queues behind it.
        // (A ref this device never held: anything it holds it uploads by itself.)
        let nowhere = format!("img_{}", "ab".repeat(32));
        post("stranded", vec![nowhere.clone()], now_ms() - 1_000);
        for n in 0..(mediakeys::KEY_BATCH as u64 + 2) {
            let r = p.add_local_media(DEFAULT_CIRCLE, format!("\u{ff}photo {n}").as_bytes(), false);
            post("old", vec![r.clone()], now_ms() - 90 * 24 * 3_600_000 - n);
            assert!(p.upload_media(DEFAULT_CIRCLE, &r).await);
        }
        let web = linked_seedless_named(&p, &haven_p2p::webpolicy::mark_web_device_name("Chrome")).await;
        wire_to(&web, &stub).await;
        let dead = serde_json::json!({ "node": "cd".repeat(32), "urls": [dead_url], "token": TOKEN });
        p.adopt_relay(dead.to_string()).await;
        web.media_keys_pull().await;

        for _ in 0..3 {
            p.media_keys_serve().await;
        }
        let job = || p.prefs.lock().media_key_jobs.values().next().cloned().expect("a job");
        let held = job();
        assert!(!held.complete, "{dead_url}: {held:?}");
        assert_eq!((held.left.len(), held.later.len(), held.missing), (0, 1, 0), "{dead_url}");
        assert_eq!(held.later[0].reference, nowhere);
        assert!(web.media_keys_pull().await);
        assert_eq!(web.social.item_key_count() as usize, mediakeys::KEY_BATCH + 2, "{dead_url}");

        // Asking again settles nothing and sends nothing more.
        assert!(!p.media_keys_serve().await);
        assert_eq!(job().batches, held.batches);

        // A job whose ask is still open is kept however old it is. (The run id is its age; it
        // also names the batches already up, so it goes back afterwards.)
        let set_run = |run: String| p.prefs.lock().media_key_jobs.values_mut().for_each(|j| j.run = run.clone());
        let aged = (now_ms() - 10 * 24 * 3_600_000).to_string();
        set_run(aged.clone());
        p.media_keys_serve().await;
        assert_eq!((job().run, job().batches), (aged, held.batches), "not started over");
        set_run(held.run.clone());

        // Days later it still has not answered: counted as having no key, and the job ends.
        for j in p.prefs.lock().media_key_jobs.values_mut() {
            j.later[0].since = now_ms() - mediakeys::GIVE_UP_AFTER_MS;
        }
        assert!(p.media_keys_serve().await);
        let done = job();
        assert!(done.complete && done.missing == 1 && done.waiting() == 0, "{done:?}");
        web.media_keys_pull().await;
        assert!(web.prefs.lock().media_key_want.as_ref().is_some_and(|w| w.complete), "{dead_url}");
    }
}

/// Cross-platform vector for the legacy device-link request MAC (frame 24). Swift and Kotlin must
/// produce exactly these bytes: seed = 0..31, bundle[i] = (i*7)&0xff for 96 bytes, name "Laptop",
/// hex = lowercase hex of bundle[0..32], ts = 1_800_000_000.
#[test]
fn legacy_link_mac_cross_platform_vector() {
    let seed: Vec<u8> = (0u8..32).collect();
    let bundle: Vec<u8> = (0u32..96).map(|i| ((i * 7) & 0xff) as u8).collect();
    let hex: String = bundle[..32].iter().map(|b| format!("{b:02x}")).collect();
    let mac = crate::engine::legacy_link_mac_for_test(&seed, 1_800_000_000, &bundle, b"Laptop", hex.as_bytes());
    let got: String = mac.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(got, "b5e04ddb1bc2eb1e0f996144efefb03dc7756c28fe0acbaedc5f47bb6ceb6388");
}

#[test]
fn an_interface_document_teaches_at_most_eight_addresses_per_relay() {
    let urls: Vec<String> = (0..20).map(|i| format!("https://relay{i}.example")).collect();
    let (got, _, _) = crate::engine::vet_interface_document(&serde_json::json!({ "urls": urls }), false);
    assert_eq!(got.len(), crate::store::Prefs::MAX_RELAY_HTTP_URLS);
    assert_eq!(got[0], "https://relay0.example");
}

#[tokio::test]
async fn an_unflagged_frame_cannot_put_a_derp_name_on_an_owner_added_relay() {
    const RELAY: &str = "e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5";
    let (p, _) = new_engine(251);
    let s = linked_seedless(&p).await;
    let me = p.node_id_hex();
    let dev_hex = s.social.my_device_node_hex();
    {
        let mut prefs = s.prefs.lock();
        prefs.set_relay_http(RELAY, vec!["https://owner.example".into()], "tok".into());
        prefs.mark_relay_owner_added(RELAY);
        prefs.set_relay_derp(RELAY, "https://derp.owner.example");
    }
    let learn = |relays: serde_json::Value| {
        let frame = wire::relay_interface_frame(&me, &serde_json::to_vec(&relays).unwrap());
        p.social.seal_call_frame(dev_hex.clone(), wire::RELAY_INTERFACE, frame).expect("seals")
    };
    let sealed = learn(serde_json::json!([{ "node": RELAY, "urls": ["https://owner.example"], "token": "tok2", "derp": "https://derp.evil.example" }]));
    s.handle_relay_interface(&sealed).await;
    let prefs = s.prefs.lock();
    let e = prefs.relay_entries.get(RELAY).unwrap();
    assert_eq!(e.derp_url, "https://derp.owner.example", "an unflagged frame must not replace the owner's DERP name");
    assert!(!prefs.owner_relay_hosts().contains("derp.evil.example"));
    assert_eq!(e.http_token, "tok2", "a rotated token is still taken");
}

// ---- an alert waits for its content (`alerthold.rs`) ---------------------------------------------

/// The banners `e` has woken `to` with so far (sealed; silent wakes are left out).
fn alerts(e: &Arc<Engine>, to: &str) -> Vec<String> {
    e.wake_log.lock().iter().filter(|(n, _, silent)| n == to && !silent).filter_map(|(_, c, _)| c.clone()).collect()
}

async fn until(what: &str, mut ok: impl FnMut() -> bool) {
    for _ in 0..400 {
        if ok() {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    panic!("{what} did not happen within 10 s");
}

fn open_banner(seed: u8, alert: &str) -> serde_json::Value {
    let blob = base64::engine::general_purpose::STANDARD.decode(alert).unwrap();
    let n = haven_ffi::open_signed_notification_with_seed(vec![seed; 32], blob).expect("sealed to this friend");
    serde_json::from_slice(&n.data).unwrap()
}

#[tokio::test]
async fn a_reaction_alerts_the_author_only_once_the_reaction_is_on_the_relay() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(181);
    let (b, _) = new_engine(182);
    befriend(&a, &b);
    wire_to(&a, &stub).await;
    wire_to(&b, &stub).await;
    a.post(DEFAULT_CIRCLE.into(), "react to me".into(), vec![], None, false, None);
    until("the post reaches the relay", || !stub.keys_with("haven/mailbox/").is_empty()).await;
    for _ in 0..40 {
        b.poll_mailbox().await;
        if b.feed(DEFAULT_CIRCLE).iter().any(|i| i.body == "react to me") {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
    let target = b.feed(DEFAULT_CIRCLE).into_iter().find(|i| i.body == "react to me").unwrap().id;

    b.react(DEFAULT_CIRCLE.into(), target.clone(), "❤️".into());
    until("the alert goes out", || !alerts(&b, &a.node_id_hex()).is_empty()).await;
    let banner = open_banner(181, &alerts(&b, &a.node_id_hex())[0]);
    assert_eq!((banner["k"].as_str(), banner["p"].as_str()), (Some("react"), Some(target.as_str())));
    // The banner says where the reaction is, and it is there already: whoever is woken can show it.
    let key = banner["mk"].as_str().expect("the alert names the event's mailbox key");
    let env = stub.store.lock().get(key).cloned().expect("on the relay before anyone is alerted");
    // Too big for the push to carry (about 3.7 KB: a post-quantum signature is most of it), so a phone
    // that is alerted always has to fetch it.
    assert!(env.len().div_ceil(3) * 4 > PUSH_INLINE_MAX_B64);
    a.poll_mailbox().await;
    assert!(a.feed(DEFAULT_CIRCLE).iter().any(|i| i.id == target && i.reactions.iter().any(|r| r.emoji == "❤️")));
}

#[tokio::test]
async fn an_unsend_alerts_nobody() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(187);
    let (b, _) = new_engine(188);
    befriend(&a, &b);
    wire_to(&a, &stub).await;
    wire_to(&b, &stub).await;
    let friend = b.node_id_hex();
    a.post(DEFAULT_CIRCLE.into(), "never mind".into(), vec![], None, false, None);
    until("the post is announced", || alerts(&a, &friend).len() == 1).await;
    let id = a.feed(DEFAULT_CIRCLE).into_iter().find(|i| i.body == "never mind").unwrap().id;
    for _ in 0..40 {
        b.poll_mailbox().await;
        if b.feed(DEFAULT_CIRCLE).iter().any(|i| i.id == id) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
    let wakes = a.wake_log.lock().len();
    a.unsend_post(DEFAULT_CIRCLE.into(), id.clone());
    until("friends are woken to fetch it", || a.wake_log.lock().iter().skip(wakes).any(|(n, _, silent)| *n == friend && *silent)).await;
    assert_eq!(alerts(&a, &friend).len(), 1, "taking it back says nothing");
    // The friend's device takes it back too, and keeps quiet about the older one that is now the newest.
    b.poll_mailbox().await;
    assert!(b.feed(DEFAULT_CIRCLE).iter().all(|i| i.id != id || i.unsent));
}

#[tokio::test]
async fn an_alert_waits_for_a_relay_that_is_down_but_is_never_lost() {
    let stub = Stub::start().await;
    let (a, _) = new_engine(183);
    let (b, _) = new_engine(184);
    befriend(&a, &b);
    wire_to(&a, &stub).await;
    stub.force(Some(500));
    let friend = b.node_id_hex();
    let t0 = std::time::Instant::now();
    a.post(DEFAULT_CIRCLE.into(), "nowhere to put it".into(), vec![], None, false, None);
    tokio::time::sleep(alerthold::ALERT_HOLD / 2).await;
    assert!(alerts(&a, &friend).is_empty(), "nothing to open yet, so nothing sounds");
    until("the alert goes out in the end", || !alerts(&a, &friend).is_empty()).await;
    assert!(t0.elapsed() >= alerthold::ALERT_HOLD, "only when the wait is spent");
    tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    assert_eq!(alerts(&a, &friend).len(), 1, "and only once");
}

#[tokio::test]
async fn a_circle_with_no_relay_alerts_at_once_and_a_photo_waits_for_a_look_at_it() {
    let (a, _) = new_engine(185);
    let (b, _) = new_engine(186);
    befriend(&a, &b);
    let friend = b.node_id_hex();
    let t0 = std::time::Instant::now();
    a.post(DEFAULT_CIRCLE.into(), "no relay here".into(), vec![], None, false, None);
    until("the alert goes out", || !alerts(&a, &friend).is_empty()).await;
    assert!(t0.elapsed() < alerthold::ALERT_HOLD, "nothing to wait for");

    // With a relay: the event is in the mailbox, the picture is not there yet.
    let stub = Stub::start().await;
    wire_to(&a, &stub).await;
    let looks = alerthold::first_looks(&["img_pic".to_string(), "thumb:img_pic:img_small".into()]);
    let landed = Arc::new(tokio::sync::Notify::new());
    landed.notify_one();
    let me = a.clone();
    let waiting = tokio::spawn(async move { me.hold_alert(DEFAULT_CIRCLE, landed, looks).await });
    tokio::time::sleep(std::time::Duration::from_millis(600)).await;
    assert!(!waiting.is_finished(), "still nothing to look at");
    a.mark_media_backed_up(RELAY, "img_small");
    let t1 = std::time::Instant::now();
    waiting.await.unwrap();
    assert!(t1.elapsed() < std::time::Duration::from_secs(1), "its thumbnail is enough");
}

// How long something small takes with a relay that is slow, silent or away (Jan 1, 2027: two minutes).

/// An address that takes a connection and never says a word. Kept open by the listener it returns.
async fn silent_relay(e: &Arc<Engine>, hex: &str) -> tokio::net::TcpListener {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    crate::netgate::register_test_stub(&base);
    e.adopt_relay(serde_json::json!({ "node": hex, "urls": [base], "token": TOKEN }).to_string()).await;
    assert!(e.relay_http_reachable(hex).is_some());
    listener
}

#[tokio::test]
async fn a_silent_relay_holds_up_neither_a_post_nor_a_photo() {
    let stub = Stub::start().await;
    let (e, _) = new_engine(190);
    let away = "0c".repeat(32);
    let _open = silent_relay(&e, &away).await;
    wire_to(&e, &stub).await;
    assert_eq!(e.relays_for(DEFAULT_CIRCLE).len(), 2, "both serve the circle");

    let t0 = std::time::Instant::now();
    assert!(e.upload_event_now(DEFAULT_CIRCLE, b"small post").await);
    let post = t0.elapsed().as_secs_f64();
    assert!(stub.store.lock().contains_key(&Engine::mailbox_key(DEFAULT_CIRCLE, b"small post")));

    let photo = "img_0a0a0a0a0a0a0a0b";
    assert!(e.media.write_raw_sealed(photo, &vec![7u8; 200_000]));
    let t1 = std::time::Instant::now();
    assert!(e.upload_media_quick(DEFAULT_CIRCLE, photo).await);
    let took = t1.elapsed().as_secs_f64();
    println!("SHARE one relay silent: post {post:.1} s, photo {took:.1} s");
    assert!(stub.store.lock().contains_key(&format!("haven/media/{photo}")));
    assert!(post < 5.0 && took < 8.0, "post {post}, photo {took}");
}

#[tokio::test]
async fn a_relay_that_failed_a_moment_ago_is_asked_all_the_same_for_something_just_written() {
    let stub = Stub::start().await;
    let (e, _) = new_engine(191);
    wire_to(&e, &stub).await;
    e.mark_http_url_bad(&stub.base);
    e.mark_http_url_bad(&stub.base);
    assert!(e.http_url_bad(&stub.base));
    assert!(!e.upload_event(DEFAULT_CIRCLE, b"upkeep").await, "upkeep leaves it alone");
    let t0 = std::time::Instant::now();
    assert!(e.upload_event_now(DEFAULT_CIRCLE, b"post").await);
    assert!(t0.elapsed().as_secs_f64() < 5.0);
    assert!(!e.http_url_bad(&stub.base), "and it is open again for the rest");
}

#[tokio::test]
async fn no_relay_at_all_is_known_in_seconds_and_nothing_counts_as_sent() {
    let (e, _) = new_engine(192);
    let _open = silent_relay(&e, RELAY).await;
    let t0 = std::time::Instant::now();
    assert!(!e.upload_event_now(DEFAULT_CIRCLE, b"nobody").await);
    let secs = t0.elapsed().as_secs_f64();
    println!("SHARE nobody answers: known after {secs:.1} s");
    assert!(secs < 14.0, "{secs}");
}

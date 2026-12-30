//! **Plain-HTTP interface to the relay blob store** — the default cross-NAT media transport.
//!
//! The iroh blob ALPN (`haven/blob/1`) drops its outbound datagrams over a pure-relay
//! cross-NAT path (noq/iroh 1.0 fork bug), so large media transfers stall and die even
//! while messaging works. This module serves the SAME on-disk blob store over ordinary
//! HTTP/1.1, which traverses any NAT the moment the host is reachable (LAN, port-forward,
//! reverse proxy, or tunnel). Every blob is E2E-sealed before it reaches the store, so the
//! wire carries only ciphertext; TLS is delegated to a fronting proxy/tunnel when the
//! relay is exposed to the internet.
//!
//! ## Protocol (mirrors the blob verbs)
//!
//! ```text
//!   GET  /k/<key>      → 200 <body>          | 404
//!   HEAD /k/<key>      → 200                 | 404          (HAS; a hit refreshes liveness)
//!   PUT  /k/<key>      → 200 "OK"            | 4xx/5xx      (body = blob, ≤ 256 MiB)
//!   GET  /l/<prefix>   → 200 newline-joined keys            (LIST)
//!   GET  /n/<prefix>   → 200 the same keys, newest first    (LIST by arrival) | 501
//!   POST /t/<prefix>   → 200 newline-joined MISSING keys    (TOUCH; body = keys to refresh)
//! ```
//!
//! TOUCH is the mailbox-GC liveness refresh (see `blobstore` module docs): the body lists
//! the caller's live keys under `<prefix>` (one circle's mailbox), the relay bumps their
//! mtimes, and the reply names the keys it does NOT hold so the caller re-PUTs them.
//!
//! LIST answers carry an [`LIST_DIGEST_HEADER`] response header — a digest of the sorted key
//! set. A client that echoes it on its next LIST of the same prefix gets `204 No Content`
//! (header only, no body) when nothing changed, so idle mailbox polls stop re-downloading an
//! unchanged list over the radio. A client that never sends the header gets today's `200`.
//!
//! `/n/` is `/l/` in the order the entries reached THIS relay, newest first, so a device with
//! nothing yet (a newly linked browser) can read what is recent without downloading a whole
//! mailbox to find it. A mailbox key is a hash and says nothing about when it was posted. The
//! order comes from each file's creation time, which the filesystem already keeps: the relay
//! records nothing for it. It is authorized exactly as a LIST, shows exactly the keys a LIST
//! shows, and carries the same digest (of the SORTED set), so the 204 short-circuit is shared.
//! What it adds is that a member can tell which entries arrived most recently, which the relay
//! always could. `501` means this host keeps no creation times; ask `/l/`.
//!
//! `<key>`/`<prefix>` are percent-encoded store keys and pass through the same
//! [`super::blobstore::safe_path`] validation as the iroh path (no traversal, no NUL).
//!
//! ## Authorization — a signed request, not a shared secret
//!
//! This transport used to gate on one shared bearer token per relay. That token is handed to
//! every member of every circle a relay serves, so holding it proved only "somebody let me in
//! somewhere" — never *which* circle. A security audit turned that into a live probe: a caller
//! in no circle, holding only the token, enumerated every circle, read another circle's blob,
//! and wrote into its mailbox. Membership cannot be expressed by a credential that every
//! member shares, so the token is no longer what authorizes a request.
//!
//! Each request now carries the caller's own node-key signature, giving HTTP the same verified
//! peer identity QUIC gives the iroh path:
//!
//! ```text
//!   Authorization: Haven <node-id-hex>.<unix-ts>.<nonce-hex>.<blake3(body)-hex>.<ed25519-sig-hex>
//! ```
//!
//! The signature covers [`REQUEST_DOMAIN`] ‖ token ‖ method ‖ key ‖ ts ‖ nonce ‖ blake3(body),
//! so it authenticates the caller *and* binds the request: a capture cannot be replayed against
//! a different key, verb, or body, and cannot be replayed at all (the nonce is remembered for
//! [`SKEW`] and the timestamp must be inside it). The body digest travels in the header so the
//! whole request can be authorized from the head alone — a PUT body is only read (and only
//! allocated) once its signer is known, and is then checked against the digest it signed.
//!
//! The node id is an Ed25519 public key, so it is self-authenticating — verifying the signature
//! IS establishing who the caller is. That identity then goes through the exact same
//! `blobstore::blob_forbidden` circle-membership check as the iroh path; there is no second
//! authorization system, and no policy that is weaker on this port than on the other.
//!
//! The token survives, demoted to what it always actually was: a shared relay secret, now
//! folded into the signed transcript rather than sent. It proves the caller received the sealed
//! relay announce (frame 19), keeps unrelated internet scanners from reaching the verify path,
//! and — because it is mixed in, never transmitted — it no longer crosses the wire in cleartext
//! for an on-path attacker to lift (audit F9). It is a coarse pre-filter. Membership is the
//! authorization, and only the signature can establish it.
//!
//! Self-sync slots ride this transport under their canonical `haven/self/<acct>/…` keys, gated by
//! `blob_forbidden`'s owner-or-roster-device rule exactly like the iroh path (two linked devices
//! that share only an HTTP-reachable relay MUST still converge — iroh-only self-sync was a dead
//! lane cross-NAT). Only the legacy bare `self/…` namespace stays refused here (`checked` confines
//! HTTP to `haven/`). An empty token still means "no shared secret", NOT "no auth": the signature
//! and the membership check are unconditional.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Result};
use tokio::io::{AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};

use crate::blobstore::{
    blob_forbidden, devroster_room, listing_retain, local_list,
    local_put, local_touch, max_put_len, note_media_read, plock, put_allowed, record_devroster, safe_path,
    verify_devroster_put, DevrosterPut, RelayAuth, DEVROSTER_PREFIX, VERB_GET, VERB_HAS, VERB_LIST, VERB_PUT,
    VERB_TOUCH,
};

/// Hard cap on a single blob — matches the iroh blob path (256 MiB).
const MAX_BLOB: u64 = 256 * 1024 * 1024;
/// Cap on the request head (request line + headers).
const MAX_HEAD: usize = 16 * 1024;
/// Cap on a TOUCH body (newline-joined keys) — matches the iroh TOUCH verb.
const MAX_TOUCH_BODY: u64 = 256 * 1024;

/// Domain tag on the request signature (defined with the client half, in the IO-free core).
pub use haven_p2p::httpauth::REQUEST_DOMAIN;
use haven_p2p::httpauth::{body_digest, transcript, transcript_v2, SCHEME_V1, SCHEME_V2};

/// Whether the node-id-free request signature (`Authorization: Haven …`, sent by builds that
/// predate `Haven2`) is still accepted. ON by default through 2.3.x so apps already in the field
/// keep working; an operator whose members have all updated turns it off, with the relay's
/// `--legacy-auth off` / `HAVEN_RELAY_LEGACY_AUTH=0` / `"legacy_auth": false`, or an app-hosted relay
/// through [`set_legacy_auth_allowed`] (the FFI exposes it, and the same environment variable is
/// read when nothing set it). Even while on, the legacy form is held to strict verification and
/// refuses weak keys.
///
/// Planned removal: the default flips to OFF from the first release on or after
/// [`LEGACY_AUTH_DEFAULT_OFF_FROM`] and the legacy form is then deleted one release later.
pub const LEGACY_AUTH_DEFAULT_OFF_FROM: &str = "2027-03-01";

/// [`LEGACY_AUTH_DEFAULT_OFF_FROM`] as Unix milliseconds (2027-03-01 00:00:00 UTC).
pub const LEGACY_AUTH_DEFAULT_OFF_FROM_MS: u64 = 1_803_859_200_000;

/// The default for a relay that nobody configured: ON for a relay that existed before
/// [`LEGACY_AUTH_DEFAULT_OFF_FROM`] (its members may still run builds that only send the legacy
/// form), OFF for one created on or after that date, whose members all started on a build that sends
/// the current form. `created_ms` is when the relay (or the install hosting it) was first set up;
/// `0` means "before the date" (an install that predates the record). An explicit choice always wins.
pub fn legacy_auth_default_for(created_ms: u64) -> bool {
    created_ms < LEGACY_AUTH_DEFAULT_OFF_FROM_MS
}

/// Decide and apply the legacy-signature setting for a relay this process hosts: an explicit
/// choice (flag, config file, in-app switch) first, then `HAVEN_RELAY_LEGACY_AUTH`, then the date
/// rule above. Returns what was applied.
pub fn apply_legacy_auth_setting(explicit: Option<bool>, created_ms: u64) -> bool {
    let allowed = explicit
        .or_else(|| std::env::var("HAVEN_RELAY_LEGACY_AUTH").ok().and_then(|v| parse_legacy_auth(&v)))
        .unwrap_or_else(|| legacy_auth_default_for(created_ms));
    set_legacy_auth_allowed(allowed);
    allowed
}

/// 0 = never set (consult the environment, else allowed), 1 = allowed, 2 = refused.
static LEGACY_AUTH_STATE: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0);

/// Allow or refuse the legacy (node-id-free) request signature. Process-wide; an explicit setting
/// wins over `HAVEN_RELAY_LEGACY_AUTH`.
pub fn set_legacy_auth_allowed(allowed: bool) {
    LEGACY_AUTH_STATE.store(if allowed { 1 } else { 2 }, std::sync::atomic::Ordering::Relaxed);
}

/// Parse an on/off setting: `0 off false no` refuse, `1 on true yes` allow, anything else `None`.
pub fn parse_legacy_auth(v: &str) -> Option<bool> {
    match v.trim().to_ascii_lowercase().as_str() {
        "0" | "off" | "false" | "no" => Some(false),
        "1" | "on" | "true" | "yes" => Some(true),
        _ => None,
    }
}

/// Is the legacy request signature accepted right now?
pub fn legacy_auth_allowed() -> bool {
    match LEGACY_AUTH_STATE.load(std::sync::atomic::Ordering::Relaxed) {
        1 => true,
        2 => false,
        _ => std::env::var("HAVEN_RELAY_LEGACY_AUTH").ok().and_then(|v| parse_legacy_auth(&v)).unwrap_or(true),
    }
}
/// LIST delta header (request AND response): a hex digest of a prefix's sorted key set. Echoing
/// the last-seen value turns an unchanged LIST into a bodiless `204` (the radio saver).
pub const LIST_DIGEST_HEADER: &str = "X-Haven-List-Digest";

/// CORS for the request being answered. A browser page gets a grant only when its `Origin` is one
/// this relay allows (see [`crate::origin`]): the operator's web origins, the relay's own origin,
/// or a loopback dev origin. A request with no `Origin` (every native client) gets no CORS headers
/// at all, and a page from anywhere else gets none either, so it cannot read answers.
///
/// Nothing here is a credential check: every request is still authorized by a signature over the
/// request itself ([`verify_header`]); there is no cookie or ambient credential to ride on.
fn cors_answer() -> String {
    REQ_ORIGIN.try_with(|o| o.borrow().clone()).unwrap_or_default()
}

tokio::task_local! {
    /// The CORS grant (header lines, possibly empty) for the request now being answered on this
    /// connection's task.
    static REQ_ORIGIN: std::cell::RefCell<String>;
}

/// The CORS grant lines for a request carrying `origin` (empty = no grant).
fn cors_lines(origin: Option<&str>, host: Option<&str>) -> String {
    match origin {
        Some(o) if crate::origin::origin_allowed(o, host) => format!(
            "Access-Control-Allow-Origin: {}\r\nVary: Origin\r\nAccess-Control-Expose-Headers: X-Haven-List-Digest\r\n",
            o.trim()
        ),
        _ => String::new(),
    }
}

/// The answer to a browser's preflight (`OPTIONS`): which methods and request headers a page may
/// use, granted only to an allowed origin. The private-network line (a public site reaching a
/// relay on the home network) is likewise only for an allowed origin. Cached for a day.
fn cors_preflight() -> String {
    let grant = cors_answer();
    if grant.is_empty() {
        return "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n".to_string();
    }
    format!(
        "HTTP/1.1 204 No Content\r\n{grant}Access-Control-Allow-Methods: GET, HEAD, PUT, POST\r\n\
Access-Control-Allow-Headers: authorization, content-type, x-haven-list-digest\r\n\
Access-Control-Allow-Private-Network: true\r\nAccess-Control-Max-Age: 86400\r\n\
Content-Length: 0\r\n"
    )
}
/// Accepted clock skew, and therefore how long a nonce must be remembered to make a signed
/// request one-shot. Wide enough for a phone with a lazy clock, short enough to bound the cache.
const SKEW: u64 = 300;

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn unhex(s: &str) -> Option<Vec<u8>> {
    if s.len() % 2 != 0 {
        return None;
    }
    (0..s.len() / 2).map(|i| u8::from_str_radix(s.get(i * 2..i * 2 + 2)?, 16).ok()).collect()
}

/// The digest a LIST answer advertises in [`LIST_DIGEST_HEADER`]: blake3 over the newline-joined
/// SORTED key set — i.e. exactly the bytes of the 200 body. Public so the client half can verify
/// or precompute; the server computes it per request (the keys are already in memory from the
/// listing, so this is a hash over a few KB, not extra I/O).
pub fn list_digest(sorted_keys_joined: &str) -> String {
    hex(blake3::hash(sorted_keys_joined.as_bytes()).as_bytes())
}

/// Build the `Authorization` value for one request, signing with this node's Ed25519 node secret
/// (`Identity::node_secret_bytes`) — the same key the iroh transport authenticates the node under,
/// so the relay's membership check sees one identity per node regardless of transport.
///
/// This is the client half of the protocol. The transcript and header are built by
/// [`haven_p2p::httpauth`], which the server's verifier below shares, so every platform's HTTP
/// client — the browser build included — signs byte-identically to what is verified here.
pub fn auth_header(node_secret: &[u8; 32], token: &str, method: &str, key: &str, body: &[u8]) -> String {
    haven_p2p::httpauth::auth_header_at(node_secret, token, method, key, body, now())
}

/// Verify an `Authorization: Haven …` value against the request head it claims to authorize.
/// Returns `(caller's node hex, the body digest they signed)` — i.e. WHO they are and what body
/// they committed to — or None. Everything here fails closed: a malformed header, an out-of-window
/// timestamp, a replayed nonce, or a bad signature all yield None.
///
/// Head-only by design: the caller checks the returned digest against the body afterwards, so an
/// unauthenticated peer can never make us read or allocate one.
fn verify_header(
    value: &str,
    token: &str,
    method: &str,
    key: &str,
    _nonces: &Mutex<NonceCache>,
) -> Option<(String, String, u64, String)> {
    use ed25519_dalek::{Signature, VerifyingKey};
    let value = value.trim();
    let (v2, rest) = match value.strip_prefix(SCHEME_V2).and_then(|r| r.strip_prefix(' ')) {
        Some(r) => (true, r),
        None => (false, value.strip_prefix(SCHEME_V1)?.strip_prefix(' ')?),
    };
    let mut parts = rest.trim().split('.');
    let (node, ts, nonce, digest, sig) =
        (parts.next()?, parts.next()?, parts.next()?, parts.next()?, parts.next()?);
    if parts.next().is_some() {
        return None;
    }
    let ts: u64 = ts.parse().ok()?;
    let now = now();
    // Bound the window in BOTH directions: a far-future timestamp would otherwise mint a
    // credential valid long after the signer left the circle.
    if ts.abs_diff(now) > SKEW {
        return None;
    }
    if nonce.len() != 32 || unhex(nonce).is_none() || digest.len() != 64 || unhex(digest).is_none() {
        return None;
    }
    // One spelling of the node id: hex parses either case, and an upper-case copy of a captured
    // header used to be a "new" signer to the nonce cache below — a replay inside the skew window.
    // (`Haven2` signs the id, so a changed spelling would fail anyway; the legacy form does not.)
    // Every signer emits lowercase.
    if !is_lower_hex64(node) {
        return None;
    }

    let node_bytes: [u8; 32] = unhex(node)?.try_into().ok()?;
    let vk = VerifyingKey::from_bytes(&node_bytes).ok()?;
    let sig = Signature::from_slice(&unhex(sig)?).ok()?;
    if v2 {
        // The node id is part of what was signed.
        vk.verify_strict(&transcript_v2(node, token, method, key, ts, nonce, digest), &sig).ok()?;
    } else {
        // Legacy: the signature does not cover the node id, so the key itself is held to a higher
        // bar. A small-order or otherwise weak key (for which one signature can fit many messages)
        // is refused, and verification is strict. Refused outright once the operator turns it off.
        if !legacy_auth_allowed() || vk.is_weak() {
            return None;
        }
        vk.verify_strict(&transcript(token, method, key, ts, nonce, digest), &sig).ok()?;
    }

    // The signature is good, but the nonce is NOT burnt here: it is burnt by [`burn_nonce`] only
    // once the request has passed the membership gate, so a flood of freshly minted (valid but
    // unauthorized) signers cannot fill the replay cache.
    Some((hex(&node_bytes), digest.to_string(), ts, nonce.to_string()))
}

/// The replay cache: one entry per accepted signed request inside the skew window, split into a
/// member tier and a stranger tier (strangers may only use the self-authenticating open lanes), each
/// with its own ceiling and a per-signer ceiling. A flood of stranger traffic can fill only the
/// stranger tier; members never see it.
#[derive(Default)]
pub(crate) struct NonceCache {
    seen: HashMap<String, (u64, bool)>,
    per_signer: HashMap<String, u32>,
    members: usize,
    strangers: usize,
    swept: u64,
}

impl NonceCache {
    fn sweep(&mut self, now: u64) {
        self.seen.retain(|_, (t, _)| now.saturating_sub(*t) <= SKEW);
        self.members = self.seen.values().filter(|(_, m)| *m).count();
        self.strangers = self.seen.len() - self.members;
        self.per_signer.clear();
        for k in self.seen.keys() {
            if let Some((who, _)) = k.split_once('.') {
                *self.per_signer.entry(who.to_string()).or_insert(0) += 1;
            }
        }
        self.swept = now;
    }
}

/// What became of a request's one-time number.
#[derive(Debug, PartialEq)]
enum Nonce {
    Fresh,
    /// Seen before: the very same signed request a second time.
    Replayed,
    /// Its tier or its signer is at the ceiling (closed for the flooder's tier only). Nothing is wrong with the
    /// request: the same device is served again as its earlier ones age out.
    TooMany,
}

/// Record `nonce` of `signer` as used.
fn burn_nonce(nonces: &Mutex<NonceCache>, signer: &str, nonce: &str, ts: u64, member: bool) -> Nonce {
    let now = now();
    let mut c = crate::blobstore::plock(nonces);
    // Expiry is a full pass, so it runs at most once a second instead of on every request.
    if now > c.swept {
        c.sweep(now);
    }
    let (tier_n, tier_max, signer_max) =
        if member { (c.members, MAX_NONCES, MEMBER_REQUESTS) } else { (c.strangers, MAX_STRANGER_NONCES, 64u32) };
    if tier_n >= tier_max || c.per_signer.get(signer).copied().unwrap_or(0) >= signer_max {
        return Nonce::TooMany;
    }
    if c.seen.insert(format!("{signer}.{nonce}"), (ts, member)).is_some() {
        return Nonce::Replayed;
    }
    *c.per_signer.entry(signer.to_string()).or_insert(0) += 1;
    if member {
        c.members += 1;
    } else {
        c.strangers += 1;
    }
    Nonce::Fresh
}

/// Most requests one member's device may make within [`SKEW`]. Catching up on a long absence is thousands of small
/// files, one request each; a file of 2 GB is 256 parts and at most three requests for each. The ceiling was 4,096 and
/// the answer to the next request 401, so a device in a hurry read that its relay didn't know it.
const MEMBER_REQUESTS: u32 = 32_768;
/// Says that ceiling on every LIST answer, so an app can use it instead of keeping to the old one.
const REQUESTS_HEADER: &str = "X-Haven-Requests";

/// Most nonces the stranger tier remembers at once.
const MAX_STRANGER_NONCES: usize = 20_000;

/// Exactly 64 lowercase hex digits.
fn is_lower_hex64(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Most nonces remembered at once (one per signed request inside the skew window).
const MAX_NONCES: usize = 200_000;

/// Map an HTTP route onto the iroh path's verb, so both transports ask
/// [`blob_forbidden`] the same question.
fn verb_of(route: &Route) -> u8 {
    match route {
        Route::Get(_) => VERB_GET,
        Route::Head(_) => VERB_HAS,
        Route::Put(_) => VERB_PUT,
        Route::List(_) | Route::Newest(_) => VERB_LIST,
        Route::Touch(_) => VERB_TOUCH,
        Route::Bad => 0,
    }
}

/// A running HTTP relay server. Dropping it (or calling [`HttpRelay::stop`]) stops serving.
pub struct HttpRelay {
    port: u16,
    handle: tokio::task::JoinHandle<()>,
}

impl HttpRelay {
    /// The port actually bound (useful when `bind` asked for `:0`).
    pub fn port(&self) -> u16 {
        self.port
    }
    pub fn stop(&self) {
        self.handle.abort();
    }
}

impl Drop for HttpRelay {
    fn drop(&mut self) {
        self.handle.abort();
    }
}

/// Serve the blob store at `root` over HTTP on `bind` (e.g. `0.0.0.0:8674`, port 0 = ephemeral).
/// `token` is the shared relay secret folded into each request signature (empty = none); `auth`
/// is the SAME circle-membership map the iroh path enforces, so the two transports cannot drift.
pub async fn serve(root: PathBuf, bind: &str, token: String, auth: Arc<Mutex<RelayAuth>>) -> Result<HttpRelay> {
    let addr: SocketAddr = bind.parse().map_err(|e| anyhow!("bad http bind {bind}: {e}"))?;
    let listener = TcpListener::bind(addr).await.map_err(|e| anyhow!("http bind {bind}: {e}"))?;
    let port = listener.local_addr()?.port();
    if addr.port() != 0 {
        if let Some(other) = overlapping_listener(SocketAddr::new(addr.ip(), port)) {
            // Dropping `listener` releases the port we just took, so the OTHER relay keeps serving
            // everything it was serving before we came along.
            bail!(
                "http bind {bind}: port {port} is already served by another listener on {other} — two \
                 relays sharing one port would silently split the traffic between them; pick a \
                 different --http port"
            );
        }
    }
    let token = Arc::new(token);
    let root = Arc::new(root);
    // Replay window, shared across connections (a nonce burnt on one socket must be burnt on all).
    let nonces: Arc<Mutex<NonceCache>> = Arc::new(Mutex::new(NonceCache::default()));
    // Open connections per remote address (see `MAX_CONNS_PER_IP`).
    let per_ip: Arc<Mutex<HashMap<std::net::IpAddr, usize>>> = Arc::new(Mutex::new(HashMap::new()));
    let handle = tokio::spawn(async move {
        // Connections are children of THIS task (a JoinSet it owns), so stopping the interface
        // stops them too. With a bare `tokio::spawn` per connection, every keep-alive connection a
        // member held open went on being served after "stop hosting" — the relay the user had
        // turned off kept answering its old clients (e2e `multirelay`, B's host toggle).
        let mut conns = tokio::task::JoinSet::new();
        loop {
            while conns.try_join_next().is_some() {}
            let Ok((stream, remote)) = listener.accept().await else { continue };
            if conns.len() >= MAX_CONNS {
                // Over the connection cap: refuse by closing (clients retry with backoff).
                drop(stream);
                continue;
            }
            let Some(slot) = IpSlot::take(&per_ip, remote.ip()) else {
                drop(stream); // one address holding too many connections
                continue;
            };
            let (root, token, auth, nonces) = (root.clone(), token.clone(), auth.clone(), nonces.clone());
            conns.spawn(async move {
                let _slot = slot;
                // Serial requests per connection (keep-alive); any parse error drops it.
                let _ = REQ_ORIGIN
                    .scope(std::cell::RefCell::new(String::new()), handle_conn(stream, &root, &token, &auth, &nonces))
                    .await;
            });
        }
    });
    Ok(HttpRelay { port, handle })
}

/// Another process already listening on an OVERLAPPING address for `bound`'s port, if any.
///
/// Darwin and the BSDs let a socket bound to a SPECIFIC address (`127.0.0.1:8674`) and a socket
/// bound to the WILDCARD (`0.0.0.0:8674`) listen on the same port at the same time — `SO_REUSEADDR`,
/// which tokio sets on every listener, is all it takes, in either order. Two relays on one Mac then
/// both start "successfully": loopback clients (the simulator, `adb reverse`, a local reverse proxy)
/// reach whichever one bound the specific address, LAN clients reach the other, and each relay's
/// store fills with half of the traffic addressed to it. Nothing errors, so nothing tells the
/// operator. (Linux refuses the second bind outright, which is the behaviour we want everywhere.)
///
/// The probe: bind a throwaway socket (also `SO_REUSEADDR`, never listened on) to each overlapping
/// address. Our own listener cannot make that fail — a specific address beside our wildcard (or a
/// wildcard beside our specific address) is exactly what `SO_REUSEADDR` permits — so `EADDRINUSE`
/// can only mean somebody else already holds it. TIME_WAIT leftovers of a previous run don't count
/// either, for the same reason, so a relay restarting on its own port is never refused.
#[cfg(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
))]
fn overlapping_listener(bound: SocketAddr) -> Option<SocketAddr> {
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
    let port = bound.port();
    let mut candidates: Vec<SocketAddr> = Vec::new();
    match bound.ip() {
        IpAddr::V4(ip) if ip.is_unspecified() => {
            candidates.push(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port));
            // The primary LAN address (UDP-connect trick — nothing is sent). A relay bound to one
            // LAN interface beside a wildcard one splits LAN traffic the same way.
            if let Some(lan) = std::net::UdpSocket::bind("0.0.0.0:0")
                .ok()
                .and_then(|s| s.connect("8.8.8.8:80").ok().map(|_| s))
                .and_then(|s| s.local_addr().ok())
                .map(|a| a.ip())
                .filter(|ip| !ip.is_loopback() && !ip.is_unspecified())
            {
                candidates.push(SocketAddr::new(lan, port));
            }
        }
        IpAddr::V6(ip) if ip.is_unspecified() => {
            candidates.push(SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), port));
        }
        IpAddr::V4(_) => candidates.push(SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), port)),
        IpAddr::V6(_) => candidates.push(SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), port)),
    }
    for candidate in candidates {
        let probe = if candidate.is_ipv4() { tokio::net::TcpSocket::new_v4() } else { tokio::net::TcpSocket::new_v6() };
        let Ok(probe) = probe else { continue };
        let _ = probe.set_reuseaddr(true);
        if let Err(e) = probe.bind(candidate) {
            if e.kind() == std::io::ErrorKind::AddrInUse {
                return Some(candidate);
            }
        }
    }
    None
}

/// Everywhere else the kernel already refuses an overlapping bind, so the bind error IS the loud
/// failure and there is nothing to probe.
#[cfg(not(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
)))]
fn overlapping_listener(_bound: SocketAddr) -> Option<SocketAddr> {
    None
}

/// One connection's claim on its remote address's share of [`MAX_CONNS_PER_IP`]; released on drop.
struct IpSlot {
    map: Arc<Mutex<HashMap<std::net::IpAddr, usize>>>,
    ip: std::net::IpAddr,
}

impl IpSlot {
    /// Claim a slot for `ip`, or None when it already holds its share. Loopback is exempt: behind a
    /// tunnel or reverse proxy every connection arrives from 127.0.0.1, and the global cap still
    /// applies to it.
    fn take(map: &Arc<Mutex<HashMap<std::net::IpAddr, usize>>>, ip: std::net::IpAddr) -> Option<Self> {
        // An IPv6 customer holds a whole /64, so rotating the low 64 bits must not buy a fresh
        // allowance: count the prefix, not the address.
        let ip = match ip {
            std::net::IpAddr::V6(v6) if v6.to_ipv4_mapped().is_none() => {
                std::net::IpAddr::V6(std::net::Ipv6Addr::from(u128::from(v6) & !((1u128 << 64) - 1)))
            }
            other => other,
        };
        let mut m = plock(map);
        let n = m.entry(ip).or_insert(0);
        if *n >= MAX_CONNS_PER_IP && !ip.is_loopback() {
            return None;
        }
        *n += 1;
        Some(Self { map: map.clone(), ip })
    }
}

impl Drop for IpSlot {
    fn drop(&mut self) {
        let mut m = plock(&self.map);
        if let Some(n) = m.get_mut(&self.ip) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                m.remove(&self.ip);
            }
        }
    }
}

async fn handle_conn(
    stream: TcpStream,
    root: &PathBuf,
    token: &str,
    auth: &Arc<Mutex<RelayAuth>>,
    nonces: &Mutex<NonceCache>,
) -> Result<()> {
    let (r, mut w) = stream.into_split();
    let mut r = BufReader::new(r);
    loop {
        // An idle keep-alive connection is closed after IDLE_TIMEOUT; a head that has started must
        // finish within HEAD_TIMEOUT. A peer that opens connections and never finishes a request no
        // longer holds a slot forever.
        let (method, path, headers) = match read_head(&mut r).await {
            Ok(Some(h)) => h,
            Ok(None) => return Ok(()), // clean close between requests
            Err(_) => return Ok(()),
        };
        let grant = cors_lines(header(&headers, "origin"), header(&headers, "host"));
        let _ = REQ_ORIGIN.try_with(|o| *o.borrow_mut() = grant);
        // Strict framing: a request with a Transfer-Encoding, a repeated Content-Length or a
        // Content-Length that is not plain digits is refused and the connection closed, so a front
        // proxy and this server can never disagree about where a body ends.
        let cl_values: Vec<&str> =
            headers.iter().filter(|(k, _)| k.eq_ignore_ascii_case("content-length")).map(|(_, v)| v.trim()).collect();
        let bad_framing = header(&headers, "transfer-encoding").is_some()
            || cl_values.len() > 1
            || cl_values.first().is_some_and(|v| v.is_empty() || !v.bytes().all(|b| b.is_ascii_digit()));
        if bad_framing {
            respond(&mut w, 400, "bad request", false, b"").await?;
            return Ok(());
        }
        let clen: u64 = cl_values.first().and_then(|v| v.parse().ok()).unwrap_or(0);
        // Honor `Connection: close` — a client that reads to EOF (rather than by Content-Length)
        // waits for us to close, so we MUST close the socket after answering it, or it hangs. Also
        // HTTP/1.0 defaults to close. Otherwise keep the connection alive for the next request.
        let keep_alive = header(&headers, "connection")
            .map(|v| !v.eq_ignore_ascii_case("close"))
            .unwrap_or(true);

        // A browser asking permission before a cross-origin request. Answered without a
        // signature (a preflight cannot carry one) and without touching the store: it says only
        // what the rules above already say to everyone.
        if method == "OPTIONS" {
            discard(&mut r, clen.min(MAX_TOUCH_BODY)).await?;
            let conn = if keep_alive { "keep-alive" } else { "close" };
            w.write_all(format!("{}Connection: {conn}\r\n\r\n", cors_preflight()).as_bytes()).await?;
            w.flush().await?;
            if !keep_alive {
                return Ok(());
            }
            continue;
        }

        let route = route(&method, &path);
        // Browser/probes hitting the media port root (or free-CF mis-routed to :8674) used to get
        // `401 application/octet-stream` with an empty body — Safari downloads that as a 0 KB file.
        // Non-API paths get a short HTML/text answer instead.
        if matches!(route, Route::Bad) {
            discard(&mut r, clen).await?;
            let accept = header(&headers, "accept").unwrap_or("");
            if accept.contains("text/html") || method == "GET" && (path == "/" || path.is_empty()) {
                let body = crate::statuspage::media_root_page();
                let head = format!(
                    "HTTP/1.1 404 not a website\r\nContent-Type: text/html; charset=utf-8\r\n\
                     Content-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                w.write_all(head.as_bytes()).await?;
                w.write_all(body.as_bytes()).await?;
            } else {
                respond(
                    &mut w,
                    404,
                    "not found",
                    false,
                    b"use /k/ /l/ /t/ with Authorization: Haven ...\n",
                )
                .await?;
            }
            return Ok(());
        }
        let cap = match &route {
            Route::Put(k) => MAX_BLOB.min(max_put_len(k)),
            _ => MAX_TOUCH_BODY,
        };
        if clen > cap {
            discard(&mut r, clen.min(cap)).await.ok();
            respond(&mut w, 413, "too large", false, b"").await?;
            return Ok(()); // oversized body: drop the connection rather than drain it
        }

        // WHO is asking? A valid signature over this request's HEAD is the only answer; there is no
        // credential that merely asserts it. Unsigned/forged/replayed → 401 with no oracle about
        // whether the key exists. Answered before the body is touched, so an unauthenticated peer
        // cannot make us allocate a 256 MiB buffer.
        let signed = header(&headers, "authorization")
            .and_then(|v| verify_header(v, token, &method, route_key(&route), nonces));
        let Some((peer, digest, ts, nonce)) = signed else {
            // An unsigned body is never drained beyond a token amount: the connection is closed.
            discard(&mut r, clen.min(MAX_TOUCH_BODY)).await.ok();
            // Prefer close so reverse proxies (path proxy / cloudflared) never reuse a half-spent
            // connection and hand the next browser GET / a 401 octet-stream empty body.
            respond(&mut w, 401, "unauthorized", false, b"").await?;
            return Ok(());
        };

        // MAY they? Same circle-membership gate as the iroh path, against the identity the
        // signature just proved.
        let key = checked(root, route_key(&route))
            .filter(|k| !blob_forbidden(auth, &peer, verb_of(&route), k));
        let Some(key) = key else {
            if clen > MAX_TOUCH_BODY {
                respond(&mut w, 403, "forbidden", false, b"").await?;
                return Ok(());
            }
            discard(&mut r, clen).await?;
            respond(&mut w, 403, "forbidden", keep_alive, b"").await?;
            if !keep_alive { return Ok(()); }
            continue;
        };
        // Authorized: now (and only now) burn the nonce, so this exact request cannot be replayed.
        let member = plock(auth).is_known(&peer);
        match burn_nonce(nonces, &peer, &nonce, ts, member) {
            Nonce::Fresh => {}
            refused => {
                discard(&mut r, clen.min(MAX_TOUCH_BODY)).await.ok();
                // Older apps take a 503 for a relay that is away for a minute, and come back by themselves.
                let (code, reason) = if refused == Nonce::TooMany { (503, "busy") } else { (401, "unauthorized") };
                respond(&mut w, code, reason, false, b"").await?;
                return Ok(());
            }
        }

        // Disk guard (see `blobstore::set_put_limit`): the host is below its free-space floor.
        // Refused before the body is read — and the connection closed rather than drained — so a
        // full disk costs neither memory nor bandwidth. Clients treat 507 like any failed relay.
        if matches!(route, Route::Put(_)) && !put_allowed(root, clen) {
            respond(&mut w, 507, "insufficient storage", false, b"relay storage is nearly full\n").await?;
            return Ok(());
        }

        // Now that we know the sender is a member, take the body — and hold them to the digest
        // they signed, so the authorized head and the stored bytes are one indivisible request.
        let Some(_mem) = crate::blobstore::acquire_body(&peer, clen).await else {
            respond(&mut w, 503, "busy", false, b"").await?;
            return Ok(());
        };
        let mut body = vec![0u8; clen as usize];
        // Total deadline for the body, on top of the per-read stall timeout: a one-byte trickle
        // cannot keep resetting its way to a permanent hold on the budget.
        tokio::time::timeout(crate::blobstore::body_deadline(clen), read_body(&mut r, &mut body))
            .await
            .map_err(|_| anyhow!("body too slow"))??;
        if body_digest(&body) != digest {
            respond(&mut w, 400, "body mismatch", keep_alive, b"").await?;
            if !keep_alive { return Ok(()); }
            continue;
        }

        match route {
            Route::Get(_) => {
                // Streamed from disk, never read whole into memory: a 256 MiB blob costs a small
                // copy buffer per reader instead of 256 MiB each.
                let file = match safe_path(root, &key) {
                    Ok(path) => match tokio::fs::File::open(&path).await {
                        Ok(f) => match f.metadata().await {
                            Ok(m) if m.is_file() && m.len() > 0 => {
                                note_media_read(&path, &key);
                                Some((f, m.len()))
                            }
                            _ => None,
                        },
                        Err(_) => None,
                    },
                    Err(_) => None,
                };
                match file {
                    Some((f, len)) => {
                        let from = header(&headers, "range").and_then(|v| suffix_range(v, len as usize));
                        stream_respond(&mut w, keep_alive, f, len, from.map(|f| f as u64)).await?
                    }
                    None => respond(&mut w, 404, "not found", keep_alive, b"").await?,
                }
            }
            Route::Head(_) => {
                // A HAS hit refreshes the entry's liveness stamp (mailbox GC) — local_touch
                // returns the keys it did NOT find, so an empty result is a hit. Also avoids
                // local_get reading the whole blob just to answer an existence check.
                let ttl = auth.lock().map(|a| a.mailbox_ttl()).unwrap_or(None);
                let hit = local_touch(root, &[key], ttl).is_empty();
                head_respond(&mut w, if hit { 200 } else { 404 }, keep_alive).await?;
            }
            Route::Put(_) => {
                // A devroster PUT is deliberately un-gated by `blob_forbidden` (any signed peer may
                // publish, so a device the relay has never heard of can enroll) — which is ONLY safe
                // if the ACCOUNT SIGNATURE in the body is verified. The iroh path verifies; this path
                // did NOT, so a self-minted key could rename garbage over any account's roster over
                // plain HTTP (audit R6). Verify (with rollback defense) before storing, and expand
                // membership from the verified device ids just like the iroh path does.
                // A discovery record is un-gated by membership for the same reason and with the
                // same obligation: verify the body's SELF-signature (and its rollback defense)
                // before storing, or a self-minted key could shelve a forged address under any
                // node id. `verify_discovery_put` binds the record to the key and refuses a lower
                // `seq` than we already hold.
                if let Some(node) = crate::discovery::discovery_node(&key).map(str::to_string) {
                    let known = plock(auth).is_known(&peer);
                    match crate::discovery::verify_discovery_put(root, &node, &body) {
                        Some(_) => match crate::blobstore::shelf::discovery_reserve(root, &key, known) {
                            None => respond(&mut w, 507, "insufficient storage", keep_alive, b"").await?,
                            Some(hold) => match local_put(root, &key, &body) {
                                Ok(()) => {
                                    hold.commit();
                                    respond(&mut w, 200, "OK", keep_alive, b"OK").await?
                                }
                                Err(_) => respond(&mut w, 500, "write failed", keep_alive, b"").await?,
                            },
                        },
                        None => respond(&mut w, 403, "forbidden", keep_alive, b"").await?,
                    }
                } else if key.starts_with(crate::blobstore::INVITE_PREFIX) {
                    // Invite blobs: un-gated by membership (the token path is the capability),
                    // structurally verified before storing — the same contract as the iroh path.
                    let now = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.as_secs())
                        .unwrap_or(0);
                    if !crate::blobstore::verify_invite_put(&key, &body, now) {
                        respond(&mut w, 403, "forbidden", keep_alive, b"").await?;
                    } else if let Some(hold) = crate::blobstore::shelf::invite_reserve(root, &key) {
                        match local_put(root, &key, &body) {
                            Ok(()) => {
                                hold.commit();
                                respond(&mut w, 200, "OK", keep_alive, b"OK").await?
                            }
                            Err(_) => respond(&mut w, 500, "write failed", keep_alive, b"").await?,
                        }
                    } else {
                        respond(&mut w, 507, "insufficient storage", keep_alive, b"").await?;
                    }
                } else if let Some(acct) = key.strip_prefix(DEVROSTER_PREFIX) {
                    match verify_devroster_put(root, acct, &body) {
                        DevrosterPut::Store { account, devices, .. } | DevrosterPut::AuthOnly { account, devices }
                            if !devroster_room(auth, &account, &devices) =>
                        {
                            respond(&mut w, 507, "insufficient storage", keep_alive, b"").await?
                        }
                        DevrosterPut::Store { account, devices, revoked } => {
                            match local_put(root, &key, &body) {
                                Ok(()) => {
                                    record_devroster(root, auth, &account, &devices, &revoked);
                                    respond(&mut w, 200, "OK", keep_alive, b"OK").await?;
                                }
                                Err(_) => {
                                    respond(&mut w, 500, "write failed", keep_alive, b"").await?
                                }
                            }
                        }
                        DevrosterPut::AuthOnly { account, devices } => {
                            // Older signed roster: keep the newer stored blob (never downgrade it),
                            // but still authorize its signed device ids so a late-joining linked
                            // device escapes the chicken-and-egg lockout. Additive only; ids the
                            // newer roster revokes were already filtered out. 200 OK — the PUT was
                            // legitimate; the relay just had a newer blob to keep.
                            if !devices.is_empty() {
                                record_devroster(root, auth, &account, &devices, &[]);
                            }
                            respond(&mut w, 200, "OK", keep_alive, b"OK").await?;
                        }
                        // Unsigned/forged/wrong-account roster → refuse, same as the read gate.
                        DevrosterPut::Refused => {
                            respond(&mut w, 403, "forbidden", keep_alive, b"").await?
                        }
                    }
                } else if crate::blobstore::self_sync_account(&key).is_some() {
                    let (r2, k2, a2, p2, n) = (root.to_path_buf(), key.clone(), auth.clone(), peer.clone(), body.len() as u64);
                    // Reserved atomically (check and count in one step), held across the write.
                    let hold = tokio::task::spawn_blocking(move || {
                        crate::blobstore::shelf::self_reserve(&r2, &k2, n, &|owner| {
                            crate::blobstore::serves_self_account(&a2, owner, &p2)
                        })
                    })
                    .await
                    .unwrap_or(None);
                    match hold {
                        None => respond(&mut w, 507, "insufficient storage", keep_alive, b"").await?,
                        Some(hold) => match local_put(root, &key, &body) {
                            Ok(()) => {
                                hold.commit();
                                respond(&mut w, 200, "OK", keep_alive, b"OK").await?
                            }
                            Err(_) => respond(&mut w, 500, "write failed", keep_alive, b"").await?,
                        },
                    }
                } else {
                    match local_put(root, &key, &body) {
                        Ok(()) => respond(&mut w, 200, "OK", keep_alive, b"OK").await?,
                        Err(_) => respond(&mut w, 500, "write failed", keep_alive, b"").await?,
                    }
                }
            }
            Route::List(_) => {
                // Filesystem walk + per-key visibility: blocking work, off the async workers.
                let (root2, auth2, peer2, key2) = (root.to_path_buf(), auth.clone(), peer.clone(), key.clone());
                let body = tokio::task::spawn_blocking(move || {
                    let mut keys = local_list(&root2, &key2);
                    // Same per-circle view as the iroh LIST: a sibling's broad listing carries only
                    // the circles it replicates (see `RelayAuth::listing_visible`).
                    {
                        let a = plock(&auth2);
                        listing_retain(&root2, &a, &peer2, &mut keys, |k| k.as_str());
                    }
                    keys.sort();
                    keys.join("\n")
                })
                .await
                .unwrap_or_default();
                let digest = list_digest(&body);
                // Radio saver: a client that already holds this exact key set (it echoed the
                // digest we last sent) gets a bodiless 204 instead of the same list again.
                let unchanged = header(&headers, "x-haven-list-digest")
                    .is_some_and(|v| v.trim().eq_ignore_ascii_case(&digest));
                if unchanged {
                    digest_respond(&mut w, 204, "no content", keep_alive, &digest, b"").await?;
                } else {
                    digest_respond(&mut w, 200, "OK", keep_alive, &digest, body.as_bytes()).await?;
                }
            }
            Route::Newest(_) => {
                let (root2, auth2, peer2, key2) = (root.to_path_buf(), auth.clone(), peer.clone(), key.clone());
                let echoed = header(&headers, "x-haven-list-digest").map(|v| v.trim().to_ascii_lowercase());
                // (digest, None = unchanged | Some(None) = no creation times | Some(Some(body)))
                let (digest, answer) = tokio::task::spawn_blocking(move || {
                    let mut keys = local_list(&root2, &key2);
                    {
                        let a = plock(&auth2);
                        listing_retain(&root2, &a, &peer2, &mut keys, |k| k.as_str());
                    }
                    keys.sort();
                    let digest = list_digest(&keys.join("\n"));
                    // Unchanged: answered before a single file is looked at.
                    if echoed.as_deref() == Some(digest.as_str()) {
                        return (digest, None);
                    }
                    let Some(births) = crate::blobstore::local_list_births(&root2, &keys) else {
                        return (digest, Some(None));
                    };
                    let mut order: Vec<usize> = (0..keys.len()).collect();
                    // Newest first; entries created in the same instant keep key order.
                    order.sort_by(|a, b| births[*b].cmp(&births[*a]).then_with(|| keys[*a].cmp(&keys[*b])));
                    let body = order.into_iter().map(|i| keys[i].as_str()).collect::<Vec<_>>().join("\n");
                    (digest, Some(Some(body)))
                })
                .await
                .unwrap_or_else(|_| (String::new(), Some(None)));
                match answer {
                    None => digest_respond(&mut w, 204, "no content", keep_alive, &digest, b"").await?,
                    Some(None) => respond(&mut w, 501, "no arrival order here", keep_alive, b"").await?,
                    Some(Some(body)) => digest_respond(&mut w, 200, "OK", keep_alive, &digest, body.as_bytes()).await?,
                }
            }
            Route::Touch(_) => {
                // Mailbox-GC liveness refresh: body = newline-joined keys; reply = the keys we do
                // NOT hold. Every listed key is re-authorized individually — the prefix was
                // authorized, but a body line is free to name anything.
                let want = if key.ends_with('/') { key.clone() } else { format!("{key}/") };
                let keys: Vec<String> = String::from_utf8_lossy(&body)
                    .lines()
                    .filter(|k| k.starts_with(&want) && checked(root, k).is_some())
                    .filter(|k| !blob_forbidden(auth, &peer, VERB_TOUCH, k))
                    .map(|k| k.to_string())
                    .collect();
                let ttl = auth.lock().map(|a| a.mailbox_ttl()).unwrap_or(None);
                let root2 = root.to_path_buf();
                let misses =
                    tokio::task::spawn_blocking(move || local_touch(&root2, &keys, ttl)).await.unwrap_or_default();
                respond(&mut w, 200, "OK", keep_alive, misses.join("\n").as_bytes()).await?;
            }
            Route::Bad => respond(&mut w, 404, "no route", keep_alive, b"").await?,
        }
        if !keep_alive { return Ok(()); }
    }
}

enum Route {
    Get(String),
    Head(String),
    Put(String),
    List(String),
    /// LIST, newest arrival first.
    Newest(String),
    Touch(String),
    Bad,
}

/// The store key/prefix a route names — the string the signature binds and the gate authorizes.
fn route_key(r: &Route) -> &str {
    match r {
        Route::Get(k) | Route::Head(k) | Route::Put(k) | Route::List(k) | Route::Newest(k) | Route::Touch(k) => k,
        Route::Bad => "",
    }
}

fn route(method: &str, path: &str) -> Route {
    let decode = |p: &str| percent_decode(p);
    if let Some(k) = path.strip_prefix("/k/") {
        return match method {
            "GET" => Route::Get(decode(k)),
            "HEAD" => Route::Head(decode(k)),
            "PUT" => Route::Put(decode(k)),
            _ => Route::Bad,
        };
    }
    if let (Some(p), "GET") = (path.strip_prefix("/l/"), method) {
        return Route::List(decode(p));
    }
    if let (Some(p), "GET") = (path.strip_prefix("/n/"), method) {
        return Route::Newest(decode(p));
    }
    if let (Some(p), "POST") = (path.strip_prefix("/t/"), method) {
        return Route::Touch(decode(p));
    }
    Route::Bad
}

/// Validate a key for HTTP exposure: must be safe (no traversal) AND inside the `haven/`
/// namespace. The canonical self-sync slots (`haven/self/…`) pass and are then owner-gated by
/// `blob_forbidden`; only legacy bare `self/…` keys (and everything else outside `haven/`) are
/// refused outright.
fn checked(root: &PathBuf, key: &str) -> Option<String> {
    if !(key == "haven" || key.starts_with("haven/")) {
        return None;
    }
    safe_path(root, key).ok()?;
    Some(key.to_string())
}

/// Read one request head. Ok(None) = connection closed cleanly before a new request.
async fn read_head<R: tokio::io::AsyncRead + Unpin>(
    r: &mut BufReader<R>,
) -> Result<Option<(String, String, Vec<(String, String)>)>> {
    let mut head = Vec::new();
    let mut byte = [0u8; 1];
    // The first byte may take up to IDLE_TIMEOUT (a keep-alive connection waiting for its next
    // request); once a head has started, all of it must arrive within HEAD_TIMEOUT.
    let mut deadline: Option<tokio::time::Instant> = None;
    loop {
        let wait = match deadline {
            None => IDLE_TIMEOUT,
            Some(d) => d.saturating_duration_since(tokio::time::Instant::now()),
        };
        let read = match tokio::time::timeout(wait, r.read(&mut byte)).await {
            Ok(res) => res,
            Err(_) => return if head.is_empty() { Ok(None) } else { bail!("head timed out") },
        };
        match read {
            Ok(0) => return if head.is_empty() { Ok(None) } else { bail!("eof mid-head") },
            Ok(_) => {
                head.push(byte[0]);
                if deadline.is_none() {
                    deadline = Some(tokio::time::Instant::now() + HEAD_TIMEOUT);
                }
            }
            Err(e) => return if head.is_empty() { Ok(None) } else { Err(e.into()) },
        }
        if head.ends_with(b"\r\n\r\n") {
            break;
        }
        if head.len() > MAX_HEAD {
            bail!("head too large");
        }
    }
    let text = String::from_utf8_lossy(&head);
    let mut lines = text.split("\r\n");
    let req = lines.next().unwrap_or("");
    let mut parts = req.split_whitespace();
    let method = parts.next().unwrap_or("").to_uppercase();
    let path = parts.next().unwrap_or("").to_string();
    if method.is_empty() || !path.starts_with('/') {
        bail!("bad request line");
    }
    let mut headers = Vec::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.push((k.trim().to_lowercase(), v.trim().to_string()));
        }
    }
    Ok(Some((method, path, headers)))
}

fn header<'a>(headers: &'a [(String, String)], name: &str) -> Option<&'a str> {
    headers.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str())
}

async fn discard<R: tokio::io::AsyncRead + Unpin>(r: &mut BufReader<R>, mut n: u64) -> Result<()> {
    let mut buf = [0u8; 8192];
    while n > 0 {
        let take = buf.len().min(n as usize);
        let got = tokio::time::timeout(BODY_STALL, r.read(&mut buf[..take]))
            .await
            .map_err(|_| anyhow!("body stalled"))??;
        if got == 0 {
            break;
        }
        n -= got as u64;
    }
    Ok(())
}

/// Fill `buf` from the request body. Each read must make progress within [`BODY_STALL`]: a large
/// upload over a slow link may take as long as it needs, but a peer that stops sending is dropped
/// (and its share of the body budget released) instead of holding it forever.
async fn read_body<R: tokio::io::AsyncRead + Unpin>(r: &mut BufReader<R>, buf: &mut [u8]) -> Result<()> {
    let mut filled = 0usize;
    while filled < buf.len() {
        let got = tokio::time::timeout(BODY_STALL, r.read(&mut buf[filled..]))
            .await
            .map_err(|_| anyhow!("body stalled"))??;
        if got == 0 {
            bail!("eof mid-body");
        }
        filled += got;
    }
    Ok(())
}

/// Most simultaneous connections the HTTP interface serves; more are closed on accept.
const MAX_CONNS: usize = 1024;
/// Most simultaneous connections from one remote address (loopback exempt — see [`IpSlot`]).
const MAX_CONNS_PER_IP: usize = 64;
/// How long an idle keep-alive connection waits for its next request.
const IDLE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(120);
/// How long a request head may take once its first byte has arrived.
const HEAD_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);
/// Longest a request body (or a response write) may go without progress.
const BODY_STALL: std::time::Duration = std::time::Duration::from_secs(60);

async fn respond<W: tokio::io::AsyncWrite + Unpin>(w: &mut W, code: u16, reason: &str, keep_alive: bool, body: &[u8]) -> Result<()> {
    let conn = if keep_alive { "keep-alive" } else { "close" };
    let cors = cors_answer();
    let head = format!(
        "HTTP/1.1 {code} {reason}\r\nContent-Length: {}\r\nContent-Type: application/octet-stream\r\n{cors}Connection: {conn}\r\n\r\n",
        body.len()
    );
    w.write_all(head.as_bytes()).await?;
    w.write_all(body).await?;
    w.flush().await?;
    Ok(())
}

/// Where a `Range: bytes=-N` request starts in a body of `len` bytes: the one form served, for a
/// device that needs only a blob's closing recipient entries. `None` (answer with the whole body,
/// which HTTP allows for any range) for every other form and for an `N` that covers it all.
fn suffix_range(value: &str, len: usize) -> Option<usize> {
    let n: usize = value.trim().strip_prefix("bytes=-")?.parse().ok()?;
    (n > 0 && n < len).then(|| len - n)
}

/// Answer a GET from an open file, streaming it: the whole body, or (`from`) its tail as a 206.
/// Each write must make progress within [`BODY_STALL`], so a reader that stops reading cannot pin
/// the file and the connection forever.
async fn stream_respond<W: tokio::io::AsyncWrite + Unpin>(
    w: &mut W,
    keep_alive: bool,
    mut file: tokio::fs::File,
    len: u64,
    from: Option<u64>,
) -> Result<()> {
    use tokio::io::AsyncSeekExt;
    let conn = if keep_alive { "keep-alive" } else { "close" };
    let cors = cors_answer();
    let (head, start) = match from {
        Some(from) if from < len => (
            format!(
                "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {from}-{}/{len}\r\nContent-Type: application/octet-stream\r\n{cors}Connection: {conn}\r\n\r\n",
                len - from,
                len - 1
            ),
            from,
        ),
        _ => (
            format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {len}\r\nContent-Type: application/octet-stream\r\n{cors}Connection: {conn}\r\n\r\n"
            ),
            0,
        ),
    };
    if start > 0 {
        file.seek(std::io::SeekFrom::Start(start)).await?;
    }
    w.write_all(head.as_bytes()).await?;
    // Exactly the advertised length, even if the file grew or shrank (a concurrent rename) since
    // it was opened: an open handle keeps reading the bytes it opened.
    let mut left = len - start;
    let mut buf = vec![0u8; 64 * 1024];
    while left > 0 {
        let want = buf.len().min(left as usize);
        let got = file.read(&mut buf[..want]).await?;
        if got == 0 {
            bail!("blob shrank mid-read");
        }
        tokio::time::timeout(BODY_STALL, w.write_all(&buf[..got]))
            .await
            .map_err(|_| anyhow!("reader stalled"))??;
        left -= got as u64;
    }
    w.flush().await?;
    Ok(())
}

/// [`respond`] plus the [`LIST_DIGEST_HEADER`] — the LIST answers (200 list / 204 unchanged).
async fn digest_respond<W: tokio::io::AsyncWrite + Unpin>(
    w: &mut W,
    code: u16,
    reason: &str,
    keep_alive: bool,
    digest: &str,
    body: &[u8],
) -> Result<()> {
    let conn = if keep_alive { "keep-alive" } else { "close" };
    let cors = cors_answer();
    let head = format!(
        "HTTP/1.1 {code} {reason}\r\nContent-Length: {}\r\nContent-Type: application/octet-stream\r\n{LIST_DIGEST_HEADER}: {digest}\r\n{REQUESTS_HEADER}: {MEMBER_REQUESTS}\r\n{cors}Connection: {conn}\r\n\r\n",
        body.len()
    );
    w.write_all(head.as_bytes()).await?;
    w.write_all(body).await?;
    w.flush().await?;
    Ok(())
}

async fn head_respond<W: tokio::io::AsyncWrite + Unpin>(w: &mut W, code: u16, keep_alive: bool) -> Result<()> {
    let conn = if keep_alive { "keep-alive" } else { "close" };
    let cors = cors_answer();
    let head = format!("HTTP/1.1 {code} X\r\nContent-Length: 0\r\n{cors}Connection: {conn}\r\n\r\n");
    w.write_all(head.as_bytes()).await?;
    w.flush().await?;
    Ok(())
}

/// Minimal percent-decoding (UTF-8 lossy). Keys are ASCII-ish store paths.
fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        // `%` plus TWO more bytes must exist: `i + 3 <= len` (a trailing `%xx` decodes too).
        if b[i] == b'%' && i + 3 <= b.len() {
            let hi = (b[i + 1] as char).to_digit(16);
            let lo = (b[i + 2] as char).to_digit(16);
            if let (Some(h), Some(l)) = (hi, lo) {
                out.push((h * 16 + l) as u8);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The legacy-auth switch is process-wide; the tests that flip it take turns.
    static LEGACY_AUTH_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    use crate::blobstore::body_permits;

    #[test]
    fn decode() {
        assert_eq!(percent_decode("haven/media/a%20b"), "haven/media/a b");
        assert_eq!(percent_decode("plain"), "plain");
        assert_eq!(percent_decode("%2e%2e/etc"), "../etc");
        // A trailing escape decodes; a truncated one stays literal.
        assert_eq!(percent_decode("haven/media/x%41"), "haven/media/xA");
        assert_eq!(percent_decode("%41"), "A");
        assert_eq!(percent_decode("x%4"), "x%4");
        assert_eq!(percent_decode("x%"), "x%");
    }

    /// The node id is outside the signed transcript, so it has exactly one accepted spelling and
    /// the nonce cache is keyed on the parsed key: an upper-cased copy of a valid header is refused
    /// outright, and the original replays as a replay.
    #[test]
    fn node_id_has_one_spelling_and_nonces_key_on_the_parsed_key() {
        let secret = [7u8; 32];
        let nonces: Mutex<NonceCache> = Mutex::new(NonceCache::default());
        let h = auth_header(&secret, "tok", "GET", "haven/mailbox/fam/x", b"");
        let rest = h.strip_prefix("Haven2 ").unwrap();
        let (node, tail) = rest.split_once('.').unwrap();
        let upper = format!("Haven2 {}.{tail}", node.to_uppercase());
        assert!(verify_header(&upper, "tok", "GET", "haven/mailbox/fam/x", &nonces).is_none());
        let (who, _, ts, nonce) = verify_header(&h, "tok", "GET", "haven/mailbox/fam/x", &nonces).expect("valid");
        assert_eq!(who, node);
        assert_eq!(burn_nonce(&nonces, &who, &nonce, ts, true), Nonce::Fresh);
        assert_eq!(burn_nonce(&nonces, &who, &nonce, ts, true), Nonce::Replayed);
    }

    /// The signer's node id is part of the signed bytes (`Haven2`): a header whose id was swapped
    /// for another key's does not verify, and the old `Haven` form is only taken from a normal key,
    /// while the operator switch is on.
    #[test]
    fn the_node_id_is_signed_and_the_legacy_form_is_held_to_a_higher_bar() {
        let _g = LEGACY_AUTH_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let nonces: Mutex<NonceCache> = Mutex::new(NonceCache::default());
        let (a, b) = ([1u8; 32], [2u8; 32]);
        let key = "haven/mailbox/fam/x";
        // A's signature with B's id put in front is not B's request.
        let h = auth_header(&a, "tok", "GET", key, b"");
        let b_id = ed25519_dalek::SigningKey::from_bytes(&b).verifying_key().to_bytes();
        let (_, tail) = h.strip_prefix("Haven2 ").unwrap().split_once('.').unwrap();
        let swapped = format!("Haven2 {}.{tail}", hex(&b_id));
        assert!(verify_header(&swapped, "tok", "GET", key, &nonces).is_none());
        assert!(verify_header(&h, "tok", "GET", key, &nonces).is_some());
        // A legacy-form header from a build already in the field still works...
        let old = haven_p2p::httpauth::auth_header_legacy_at(&a, "tok", "GET", key, b"", now());
        assert!(verify_header(&old, "tok", "GET", key, &nonces).is_some());
        // ...a legacy header cannot be re-labelled as the new form, nor the new one as the old...
        let relabel = format!("Haven2 {}", old.strip_prefix("Haven ").unwrap());
        assert!(verify_header(&relabel, "tok", "GET", key, &nonces).is_none());
        let downgrade = format!("Haven {}", h.strip_prefix("Haven2 ").unwrap());
        assert!(verify_header(&downgrade, "tok", "GET", key, &nonces).is_none());
        // ...a weak (small-order) key is refused in the legacy form...
        let weak = {
            let mut y = [0u8; 32];
            y[0] = 1; // the identity point
            hex(&y)
        };
        let nonce = "ab".repeat(16);
        let weak_hdr = format!("Haven {weak}.{}.{nonce}.{}.{}", now(), body_digest(b""), "00".repeat(64));
        assert!(verify_header(&weak_hdr, "tok", "GET", key, &nonces).is_none());
        // ...and the operator can switch the legacy form off entirely (restored after the check).
        set_legacy_auth_allowed(false);
        assert!(!legacy_auth_allowed());
        let refused = verify_header(&haven_p2p::httpauth::auth_header_legacy_at(&a, "tok", "GET", key, b"", now()), "tok", "GET", key, &nonces);
        let still_ok = verify_header(&auth_header(&a, "tok", "GET", key, b""), "tok", "GET", key, &nonces);
        set_legacy_auth_allowed(true);
        assert!(legacy_auth_allowed());
        assert!(refused.is_none() && still_ok.is_some());
    }

    /// A flood of fresh unauthorized signers fills nothing (nothing is burnt before the gate), and a
    /// stranger-tier flood cannot lock members out.
    #[test]
    fn nonce_flood_by_strangers_cannot_lock_out_members() {
        let nonces: Mutex<NonceCache> = Mutex::new(NonceCache::default());
        let t = now();
        for i in 0..(MAX_STRANGER_NONCES + 10) {
            let signer = format!("{i:064x}");
            let _ = burn_nonce(&nonces, &signer, &format!("{i:032x}"), t, false);
        }
        assert_eq!(burn_nonce(&nonces, &"f".repeat(64), &"1".repeat(32), t, false), Nonce::TooMany, "stranger tier full");
        assert_eq!(burn_nonce(&nonces, &"e".repeat(64), &"2".repeat(32), t, true), Nonce::Fresh, "members unaffected");
        // One stranger signer is capped well below the tier.
        let s = "d".repeat(64);
        let n = (0..200).filter(|i| burn_nonce(&nonces, &s, &format!("{i:032x}"), t, false) == Nonce::Fresh).count();
        assert!(n <= 64, "{n}");
    }

    /// A member that asks for a great deal is told to wait, never that it isn't known, and is served again once its
    /// earlier requests have aged out. The largest file, in parts, stays far below the ceiling.
    #[test]
    fn a_busy_member_is_told_to_wait() {
        let nonces: Mutex<NonceCache> = Mutex::new(NonceCache::default());
        let (me, t) = ("a".repeat(64), now());
        for i in 0..MEMBER_REQUESTS {
            assert_eq!(burn_nonce(&nonces, &me, &format!("{i:032x}"), t, true), Nonce::Fresh, "{i}");
        }
        assert_eq!(burn_nonce(&nonces, &me, &"f".repeat(32), t, true), Nonce::TooMany);
        assert_eq!(burn_nonce(&nonces, &"b".repeat(64), &"f".repeat(32), t, true), Nonce::Fresh, "others are not held up");
        {
            let mut c = nonces.lock().unwrap();
            for (at, _) in c.seen.values_mut() { *at -= SKEW + 1; }
            c.sweep(t);
        }
        assert_eq!(burn_nonce(&nonces, &me, &"f".repeat(32), t, true), Nonce::Fresh);
        // 8 MB parts, each at most: is it there, one try, two more tries.
        assert!(20 * 1024 / 8 * 4 < MEMBER_REQUESTS, "20 GB sent in one window");
    }

    /// Two relays on one host must never both come up on the same port. Darwin lets a
    /// specific-address listener and a wildcard listener share a port, in either order; `serve`
    /// has to notice and refuse rather than silently split the traffic.
    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn overlapping_port_is_refused_not_split() {
        let root = std::env::temp_dir().join(format!("httprelay-overlap-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let auth: Arc<Mutex<RelayAuth>> = Arc::default();

        // Someone else holds the WILDCARD: our loopback bind must fail.
        let other = std::net::TcpListener::bind("0.0.0.0:0").unwrap();
        let port = other.local_addr().unwrap().port();
        let err = serve(root.clone(), &format!("127.0.0.1:{port}"), String::new(), auth.clone())
            .await
            .err()
            .expect("a loopback relay beside a wildcard listener must be refused");
        assert!(err.to_string().contains("already served"), "{err}");
        drop(other);

        // Someone else holds LOOPBACK: our wildcard bind must fail too (the other order).
        let other = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = other.local_addr().unwrap().port();
        assert!(
            serve(root.clone(), &format!("0.0.0.0:{port}"), String::new(), auth.clone()).await.is_err(),
            "a wildcard relay beside a loopback listener must be refused"
        );
        drop(other);

        // Nobody else: a fixed port serves, and the same port serves again after a stop (the
        // restart case — our own leftovers never read as a collision).
        let free = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let first = serve(root.clone(), &format!("127.0.0.1:{free}"), String::new(), auth.clone()).await.unwrap();
        assert_eq!(first.port(), free);
        drop(first);
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        let again = serve(root.clone(), &format!("127.0.0.1:{free}"), String::new(), auth.clone()).await.unwrap();
        assert_eq!(again.port(), free);
        // The in-process restart (the app's host toggle): a client still holding a keep-alive
        // connection to the stopped relay must not make the restart look like a collision.
        let wild = std::net::TcpListener::bind("0.0.0.0:0").unwrap().local_addr().unwrap().port();
        let first = serve(root.clone(), &format!("0.0.0.0:{wild}"), String::new(), auth.clone()).await.unwrap();
        let idle_client = std::net::TcpStream::connect(("127.0.0.1", wild)).unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        drop(first);
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        let again = serve(root.clone(), &format!("0.0.0.0:{wild}"), String::new(), auth.clone()).await;
        assert!(again.is_ok(), "host toggle off/on with a connected client: {:?}", again.err());
        drop(idle_client);
        // Two relays on DIFFERENT ports coexist.
        let other_port = serve(root.clone(), "127.0.0.1:0", String::new(), auth).await.unwrap();
        assert_ne!(other_port.port(), free);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Disk guard: below the host's free-space floor, PUTs over the cap get 507 before the body is
    /// read; small writes and reads keep working; lifting the cap restores normal service.
    #[tokio::test]
    async fn disk_guard_refuses_puts_with_507_and_recovers() {
        use ed25519_dalek::SigningKey;
        let dir = std::env::temp_dir().join(format!("httprelay-diskguard-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let sk = [5u8; 32];
        let member = hex(SigningKey::from_bytes(&sk).verifying_key().as_bytes());
        let auth = Arc::new(Mutex::new(RelayAuth::default()));
        auth.lock().unwrap().authorize("fam", vec![member], vec![]);
        let srv = serve(dir.clone(), "127.0.0.1:0", "tok".into(), auth).await.unwrap();
        let base = format!("127.0.0.1:{}", srv.port());
        let store = dir.clone();
        tokio::task::spawn_blocking(move || {
            use std::io::{Read, Write};
            let put = |key: &str, body: &[u8]| {
                let mut s = std::net::TcpStream::connect(&base).unwrap();
                let h = auth_header(&sk, "tok", "PUT", key, body);
                let head = format!(
                    "PUT /k/{key} HTTP/1.1\r\nHost: x\r\nAuthorization: {h}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                s.write_all(head.as_bytes()).unwrap();
                let _ = s.write_all(body);
                let mut resp = Vec::new();
                let _ = s.read_to_end(&mut resp);
                String::from_utf8_lossy(&resp).into_owned()
            };
            let big = vec![1u8; 4096];
            crate::blobstore::set_put_limit(&store, Some(1024));
            assert!(put("haven/media/big", &big).starts_with("HTTP/1.1 507"), "over the cap → 507");
            assert!(!store.join("haven/media/big").exists());
            assert!(put("haven/mailbox/fam/small", b"tiny").starts_with("HTTP/1.1 200"), "small writes still land");
            crate::blobstore::set_put_limit(&store, Some(0));
            assert!(put("haven/mailbox/fam/small2", b"tiny").starts_with("HTTP/1.1 507"), "critical → nothing");
            crate::blobstore::set_put_limit(&store, None);
            assert!(put("haven/media/big", &big).starts_with("HTTP/1.1 200"), "recovered");
        })
        .await
        .unwrap();
        drop(srv);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn body_budget_permits() {
        assert_eq!(body_permits(0), 1);
        assert_eq!(body_permits(1), 1);
        assert_eq!(body_permits(1 << 20), 1);
        assert_eq!(body_permits((1 << 20) + 1), 2);
        assert_eq!(body_permits(256 << 20), 256);
    }

    #[test]
    fn only_a_suffix_range_shorter_than_the_body_is_served_partially() {
        assert_eq!(suffix_range("bytes=-4", 10), Some(6));
        assert_eq!(suffix_range(" bytes=-9 ", 10), Some(1));
        for whole in ["bytes=-10", "bytes=-11", "bytes=-0", "bytes=0-3", "bytes=4-", "bytes=-4,0-1", "bytes=-x", "items=-4", ""] {
            assert_eq!(suffix_range(whole, 10), None, "{whole:?}");
        }
        assert_eq!(suffix_range("bytes=-4", 0), None);
    }

    #[test]
    fn namespace_confinement() {
        let root = std::env::temp_dir();
        assert!(checked(&root, "haven/media/x").is_some());
        assert!(checked(&root, "self/abc/state/dev").is_none());
        assert!(checked(&root, "../etc/passwd").is_none());
        assert!(checked(&root, "haven/../self/x").is_none());
    }

    /// A legitimate member's full round-trip — the path that must NOT regress. Everything here is
    /// what a real client does: sign each request with its node key, get served its own circle.
    #[tokio::test]
    async fn member_round_trip_and_stranger_refused() {
        use ed25519_dalek::SigningKey;

        let dir = std::env::temp_dir().join(format!("httprelay-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let member_sk = [7u8; 32];
        let stranger_sk = [9u8; 32];
        let member_hex = hex(SigningKey::from_bytes(&member_sk).verifying_key().as_bytes());

        let auth = Arc::new(Mutex::new(RelayAuth::default()));
        auth.lock().unwrap().authorize("fam", vec![member_hex], vec![]);

        let srv = serve(dir.clone(), "127.0.0.1:0", "tok".into(), auth).await.unwrap();
        let base = format!("127.0.0.1:{}", srv.port());

        // Raw client (std) — keep the test dependency-free.
        let req = move |verb: &str, path: &str, hdr: &str, body: &[u8]| {
            use std::io::{Read, Write};
            let mut s = std::net::TcpStream::connect(&base).unwrap();
            let head = format!(
                "{verb} {path} HTTP/1.1\r\nHost: x\r\n{hdr}Content-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            s.write_all(head.as_bytes()).unwrap();
            s.write_all(body).unwrap();
            let mut resp = Vec::new();
            s.read_to_end(&mut resp).unwrap();
            String::from_utf8_lossy(&resp).into_owned()
        };
        // Sign as `sk` would: the store key is the path minus its route prefix.
        let signed = |sk: &[u8; 32], verb: &str, path: &str, body: &[u8]| {
            let key = path.splitn(3, '/').nth(2).unwrap_or("");
            format!("Authorization: {}\r\n", auth_header(sk, "tok", verb, key, body))
        };

        let store = dir.clone();
        let blocking = tokio::task::spawn_blocking(move || {
            let m = &member_sk;
            let dir = store;

            // --- the legitimate member path ---
            assert!(req("PUT", "/k/haven/mailbox/fam/aa", &signed(m, "PUT", "/k/haven/mailbox/fam/aa", b"sealed"), b"sealed").starts_with("HTTP/1.1 200"));
            let got = req("GET", "/k/haven/mailbox/fam/aa", &signed(m, "GET", "/k/haven/mailbox/fam/aa", b""), b"");
            assert!(got.starts_with("HTTP/1.1 200") && got.ends_with("sealed"), "member reads own circle: {got}");
            assert!(req("PUT", "/k/haven/media/x", &signed(m, "PUT", "/k/haven/media/x", b"hello"), b"hello").starts_with("HTTP/1.1 200"));
            let got = req("GET", "/k/haven/media/x", &signed(m, "GET", "/k/haven/media/x", b""), b"");
            assert!(got.starts_with("HTTP/1.1 200") && got.ends_with("hello"), "member reads media: {got}");
            // A closing range: the last bytes only, and behind the same signature gate as a whole GET.
            let ranged = format!("{}Range: bytes=-3\r\n", signed(m, "GET", "/k/haven/media/x", b""));
            let got = req("GET", "/k/haven/media/x", &ranged, b"");
            assert!(got.starts_with("HTTP/1.1 206") && got.ends_with("\r\n\r\nllo"), "ranged read: {got}");
            assert!(got.contains("Content-Range: bytes 2-4/5"), "{got}");
            assert!(req("GET", "/k/haven/media/x", "Range: bytes=-3\r\n", b"").starts_with("HTTP/1.1 401"));
            assert!(req("HEAD", "/k/haven/media/x", &signed(m, "HEAD", "/k/haven/media/x", b""), b"").starts_with("HTTP/1.1 200"));
            assert!(req("HEAD", "/k/haven/media/nope", &signed(m, "HEAD", "/k/haven/media/nope", b""), b"").starts_with("HTTP/1.1 404"));
            let l = req("GET", "/l/haven/mailbox/fam/", &signed(m, "GET", "/l/haven/mailbox/fam/", b""), b"");
            assert!(l.contains("haven/mailbox/fam/aa"), "member lists own circle: {l}");

            // TOUCH refreshes hits and reports misses (mailbox-GC liveness refresh).
            let tb = &b"haven/mailbox/fam/aa\nhaven/mailbox/fam/gone\nhaven/mailbox/other/bb"[..];
            let t = req("POST", "/t/haven/mailbox/fam/", &signed(m, "POST", "/t/haven/mailbox/fam/", tb), tb);
            assert!(t.starts_with("HTTP/1.1 200"), "{t}");
            assert!(t.ends_with("haven/mailbox/fam/gone"), "only the in-prefix miss is reported: {t}");
            assert!(!t.contains("other/bb"), "cross-circle keys are ignored: {t}");

            // --- what must not work ---
            // No signature at all.
            assert!(req("GET", "/k/haven/media/x", "", b"").starts_with("HTTP/1.1 401"));
            // A bearer token is no longer a credential — this is the pre-fix authorization.
            assert!(req("GET", "/k/haven/media/x", "Authorization: Bearer tok\r\n", b"").starts_with("HTTP/1.1 401"));
            // A validly-signed stranger who holds the token: authenticated, not authorized.
            let s = &stranger_sk;
            assert!(req("GET", "/k/haven/mailbox/fam/aa", &signed(s, "GET", "/k/haven/mailbox/fam/aa", b""), b"").starts_with("HTTP/1.1 403"));
            assert!(req("GET", "/k/haven/media/x", &signed(s, "GET", "/k/haven/media/x", b""), b"").starts_with("HTTP/1.1 403"));
            // Wrong shared secret → the signature does not verify (the token is mixed into it).
            let bad = format!("Authorization: {}\r\n", auth_header(m, "wrong", "GET", "haven/media/x", b""));
            assert!(req("GET", "/k/haven/media/x", &bad, b"").starts_with("HTTP/1.1 401"));
            // A signature is bound to its request: same header, different verb/key/body.
            let h = signed(m, "GET", "/k/haven/media/x", b"");
            assert!(req("GET", "/k/haven/media/other", &h, b"").starts_with("HTTP/1.1 401"), "key is bound");
            // Swapping the body under a signed head is caught by the digest it committed to.
            let h = signed(m, "PUT", "/k/haven/media/x", b"a");
            assert!(req("PUT", "/k/haven/media/x", &h, b"b").starts_with("HTTP/1.1 400"), "body is bound");
            assert_eq!(std::fs::read(dir.join("haven/media/x")).unwrap(), b"hello", "a mismatched body is not stored");
            // Replay of a byte-perfect capture.
            let h = signed(m, "GET", "/k/haven/media/x", b"");
            assert!(req("GET", "/k/haven/media/x", &h, b"").starts_with("HTTP/1.1 200"));
            assert!(req("GET", "/k/haven/media/x", &h, b"").starts_with("HTTP/1.1 401"), "nonce is one-shot");
            // Even a member may not enumerate across circles.
            assert!(req("GET", "/l/haven", &signed(m, "GET", "/l/haven", b""), b"").starts_with("HTTP/1.1 403"));
            // Legacy bare self/ refused outright — only the canonical haven/self/… namespace is
            // served over HTTP (owner-gated; see self_sync_owner_fleet_over_http).
            assert!(req("GET", "/k/self/a/state/b", &signed(m, "GET", "/k/self/a/state/b", b""), b"").starts_with("HTTP/1.1 403"));
        });
        blocking.await.unwrap();
        srv.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A page from an origin the relay does not allow gets no CORS grant (and no private-network
    /// grant), and a client with no Origin header gets no CORS headers at all.
    #[tokio::test]
    async fn a_disallowed_origin_gets_no_cors_grant() {
        let dir = std::env::temp_dir().join(format!("httprelay-cors2-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let auth = Arc::new(Mutex::new(RelayAuth::default()));
        let srv = serve(dir.clone(), "127.0.0.1:0", "tok".into(), auth).await.unwrap();
        let base = format!("127.0.0.1:{}", srv.port());
        let out = tokio::task::spawn_blocking(move || {
            let req = |origin: &str| {
                use std::io::{Read, Write};
                let mut s = std::net::TcpStream::connect(&base).unwrap();
                let head = format!(
                    "OPTIONS /k/haven/mailbox/fam/aa HTTP/1.1\r\nHost: relay.example\r\n{origin}Content-Length: 0\r\nConnection: close\r\n\r\n"
                );
                s.write_all(head.as_bytes()).unwrap();
                let mut resp = Vec::new();
                s.read_to_end(&mut resp).unwrap();
                String::from_utf8_lossy(&resp).to_lowercase()
            };
            (
                req("Origin: https://evil.example\r\n"),
                req(""),
                req("Origin: http://localhost:5173\r\n"),
                req("Origin: https://relay.example\r\n"),
            )
        })
        .await
        .unwrap();
        for r in [&out.0, &out.1] {
            assert!(r.starts_with("http/1.1 204"), "{r}");
            assert!(!r.contains("access-control-"), "{r}");
        }
        assert!(out.2.contains("access-control-allow-origin: http://localhost:5173"), "{}", out.2);
        assert!(out.3.contains("access-control-allow-origin: https://relay.example"), "{}", out.3);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A web page from another origin (the client hosted on an ordinary site, or served by a
    /// different relay) may ask and may read the answer — and is held to exactly the same
    /// signature as everyone else. Being readable cross-origin must never become being allowed.
    #[tokio::test]
    async fn a_page_from_another_origin_may_ask_but_still_needs_a_members_signature() {
        use ed25519_dalek::SigningKey;

        let dir = std::env::temp_dir().join(format!("httprelay-cors-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let member_sk = [7u8; 32];
        let member_hex = hex(SigningKey::from_bytes(&member_sk).verifying_key().as_bytes());
        let auth = Arc::new(Mutex::new(RelayAuth::default()));
        auth.lock().unwrap().authorize("fam", vec![member_hex], vec![]);
        let srv = serve(dir.clone(), "127.0.0.1:0", "tok".into(), auth).await.unwrap();
        let base = format!("127.0.0.1:{}", srv.port());

        let blocking = tokio::task::spawn_blocking(move || {
            let req = |verb: &str, path: &str, hdr: &str, body: &[u8]| {
                use std::io::{Read, Write};
                let mut s = std::net::TcpStream::connect(&base).unwrap();
                let head = format!(
                    "{verb} {path} HTTP/1.1\r\nHost: x\r\nOrigin: https://haven.wemiller.com\r\n{hdr}Content-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                s.write_all(head.as_bytes()).unwrap();
                s.write_all(body).unwrap();
                let mut resp = Vec::new();
                s.read_to_end(&mut resp).unwrap();
                String::from_utf8_lossy(&resp).into_owned()
            };
            let signed = |verb: &str, path: &str, body: &[u8]| {
                let key = path.splitn(3, '/').nth(2).unwrap_or("");
                format!("Authorization: {}\r\n", auth_header(&member_sk, "tok", verb, key, body))
            };
            let allowed = |r: &str| r.to_lowercase().contains("access-control-allow-origin: https://haven.wemiller.com");

            // The preflight: unsigned by nature, answered, and it names what a page may send.
            let pre = req(
                "OPTIONS",
                "/k/haven/mailbox/fam/aa",
                "Access-Control-Request-Method: PUT\r\nAccess-Control-Request-Headers: authorization,content-type\r\n",
                b"",
            );
            let low = pre.to_lowercase();
            assert!(pre.starts_with("HTTP/1.1 204"), "{pre}");
            assert!(allowed(&pre), "{pre}");
            assert!(low.contains("access-control-allow-methods: get, head, put, post"), "{pre}");
            assert!(low.contains("authorization") && low.contains("x-haven-list-digest"), "{pre}");

            // The real requests are readable by the page…
            let p = "/k/haven/mailbox/fam/aa";
            let put = req("PUT", p, &signed("PUT", p, b"sealed"), b"sealed");
            assert!(put.starts_with("HTTP/1.1 200") && allowed(&put), "{put}");
            let got = req("GET", p, &signed("GET", p, b""), b"");
            assert!(got.starts_with("HTTP/1.1 200") && got.ends_with("sealed") && allowed(&got), "{got}");
            let list = req("GET", "/l/haven/mailbox/fam/", &signed("GET", "/l/haven/mailbox/fam/", b""), b"");
            assert!(list.starts_with("HTTP/1.1 200") && allowed(&list), "{list}");
            assert!(list.to_lowercase().contains("access-control-expose-headers: x-haven-list-digest"), "{list}");
            let head = req("HEAD", p, &signed("HEAD", p, b""), b"");
            assert!(head.starts_with("HTTP/1.1 200") && allowed(&head), "{head}");

            // …and none of that is permission: no signature, no answer.
            let anon = req("GET", p, "", b"");
            assert!(anon.starts_with("HTTP/1.1 401") && !anon.ends_with("sealed"), "{anon}");
            let anon_put = req("PUT", "/k/haven/mailbox/fam/bb", "", b"x");
            assert!(anon_put.starts_with("HTTP/1.1 401"), "{anon_put}");
            // A preflight is not a way to write or probe: the store is untouched by it.
            let after = req("GET", "/k/haven/mailbox/fam/bb", &signed("GET", "/k/haven/mailbox/fam/bb", b""), b"");
            assert!(after.starts_with("HTTP/1.1 404"), "{after}");
        });
        blocking.await.unwrap();
        srv.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Self-sync slots over HTTP: `haven/self/<acct>/**` serves the account's own fleet — the
    /// account id, or a device its stored devroster names (authorize_devices) — and 403s everyone
    /// else, scoped LIST included. This is the transport half of the dead-self-sync-lane fix: two
    /// linked devices sharing only an HTTP-reachable relay must be able to converge here.
    #[tokio::test]
    async fn self_sync_owner_fleet_over_http() {
        use ed25519_dalek::SigningKey;

        let dir = std::env::temp_dir().join(format!("httprelay-self-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let acct_sk = [5u8; 32];
        let dev_sk = [6u8; 32];
        let stranger_sk = [9u8; 32];
        let acct_hex = hex(SigningKey::from_bytes(&acct_sk).verifying_key().as_bytes());
        let dev_hex = hex(SigningKey::from_bytes(&dev_sk).verifying_key().as_bytes());

        let auth = Arc::new(Mutex::new(RelayAuth::default()));
        // The verified devroster's effect (both transports call this after verify_devroster_put).
        auth.lock().unwrap().authorize_devices(&acct_hex, &[dev_hex.clone()]);

        let srv = serve(dir.clone(), "127.0.0.1:0", "tok".into(), auth).await.unwrap();
        let base = format!("127.0.0.1:{}", srv.port());

        let req = move |verb: &str, path: &str, hdr: &str, body: &[u8]| {
            use std::io::{Read, Write};
            let mut s = std::net::TcpStream::connect(&base).unwrap();
            let head = format!(
                "{verb} {path} HTTP/1.1\r\nHost: x\r\n{hdr}Content-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            s.write_all(head.as_bytes()).unwrap();
            s.write_all(body).unwrap();
            let mut resp = Vec::new();
            s.read_to_end(&mut resp).unwrap();
            String::from_utf8_lossy(&resp).into_owned()
        };
        let signed = |sk: &[u8; 32], verb: &str, path: &str, body: &[u8]| {
            let key = path.splitn(3, '/').nth(2).unwrap_or("");
            format!("Authorization: {}\r\n", auth_header(sk, "tok", verb, key, body))
        };

        let slot = format!("/k/haven/self/{acct_hex}/state/{dev_hex}");
        let prefix = format!("/l/haven/self/{acct_hex}/state/");
        let blocking = tokio::task::spawn_blocking(move || {
            // The DEVICE (the id that actually connects under device-id-everywhere) round-trips.
            assert!(req("PUT", &slot, &signed(&dev_sk, "PUT", &slot, b"sealed"), b"sealed").starts_with("HTTP/1.1 200"));
            let got = req("GET", &slot, &signed(&dev_sk, "GET", &slot, b""), b"");
            assert!(got.starts_with("HTTP/1.1 200") && got.ends_with("sealed"), "roster device reads its slot: {got}");
            let l = req("GET", &prefix, &signed(&dev_sk, "GET", &prefix, b""), b"");
            assert!(l.contains("/state/"), "roster device lists the fleet's slots: {l}");
            // The ACCOUNT id itself is always its own fleet.
            assert!(req("GET", &slot, &signed(&acct_sk, "GET", &slot, b""), b"").starts_with("HTTP/1.1 200"));
            // A validly-signed stranger: authenticated, not the owner → 403, read AND enumerate.
            assert!(req("GET", &slot, &signed(&stranger_sk, "GET", &slot, b""), b"").starts_with("HTTP/1.1 403"));
            assert!(req("GET", &prefix, &signed(&stranger_sk, "GET", &prefix, b""), b"").starts_with("HTTP/1.1 403"));
        });
        blocking.await.unwrap();
        srv.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The LIST delta short-circuit (radio saver): an unchanged prefix collapses to a bodiless
    /// 204 once the client echoes the advertised digest, and any change falls back to a full 200
    /// with a NEW digest. A client that never sends the header keeps today's 200 path.
    #[tokio::test]
    async fn list_digest_round_trip() {
        use ed25519_dalek::SigningKey;

        let dir = std::env::temp_dir().join(format!("httprelay-digest-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let member_sk = [7u8; 32];
        let member_hex = hex(SigningKey::from_bytes(&member_sk).verifying_key().as_bytes());
        let auth = Arc::new(Mutex::new(RelayAuth::default()));
        auth.lock().unwrap().authorize("fam", vec![member_hex], vec![]);

        let srv = serve(dir.clone(), "127.0.0.1:0", "tok".into(), auth).await.unwrap();
        let base = format!("127.0.0.1:{}", srv.port());

        let req = move |verb: &str, path: &str, hdr: &str, body: &[u8]| {
            use std::io::{Read, Write};
            let mut s = std::net::TcpStream::connect(&base).unwrap();
            let head = format!(
                "{verb} {path} HTTP/1.1\r\nHost: x\r\n{hdr}Content-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            s.write_all(head.as_bytes()).unwrap();
            s.write_all(body).unwrap();
            let mut resp = Vec::new();
            s.read_to_end(&mut resp).unwrap();
            String::from_utf8_lossy(&resp).into_owned()
        };
        let signed = |sk: &[u8; 32], verb: &str, path: &str, body: &[u8]| {
            let key = path.splitn(3, '/').nth(2).unwrap_or("");
            format!("Authorization: {}\r\n", auth_header(sk, "tok", verb, key, body))
        };
        let digest_of = |resp: &str| {
            resp.lines()
                .find(|l| l.to_ascii_lowercase().starts_with("x-haven-list-digest:"))
                .and_then(|l| l.split_once(':').map(|(_, v)| v.trim().to_string()))
        };

        let blocking = tokio::task::spawn_blocking(move || {
            let m = &member_sk;

            assert!(req("PUT", "/k/haven/mailbox/fam/aa", &signed(m, "PUT", "/k/haven/mailbox/fam/aa", b"one"), b"one").starts_with("HTTP/1.1 200"));

            // First LIST (no cached digest): the full 200 plus the digest to cache.
            let l1 = req("GET", "/l/haven/mailbox/fam/", &signed(m, "GET", "/l/haven/mailbox/fam/", b""), b"");
            assert!(l1.starts_with("HTTP/1.1 200"), "{l1}");
            assert!(l1.contains("haven/mailbox/fam/aa"));
            let d1 = digest_of(&l1).expect("200 LIST carries a digest");

            // Echoing it while nothing changed: bodiless 204, digest still advertised.
            let hdr = format!("{}X-Haven-List-Digest: {d1}\r\n", signed(m, "GET", "/l/haven/mailbox/fam/", b""));
            let l2 = req("GET", "/l/haven/mailbox/fam/", &hdr, b"");
            assert!(l2.starts_with("HTTP/1.1 204"), "unchanged list short-circuits: {l2}");
            assert_eq!(digest_of(&l2).as_deref(), Some(d1.as_str()));
            assert!(!l2.contains("haven/mailbox/fam/aa"), "204 carries no body");

            // A new key invalidates the digest: back to a full 200 with a NEW digest …
            assert!(req("PUT", "/k/haven/mailbox/fam/bb", &signed(m, "PUT", "/k/haven/mailbox/fam/bb", b"two"), b"two").starts_with("HTTP/1.1 200"));
            let hdr = format!("{}X-Haven-List-Digest: {d1}\r\n", signed(m, "GET", "/l/haven/mailbox/fam/", b""));
            let l3 = req("GET", "/l/haven/mailbox/fam/", &hdr, b"");
            assert!(l3.starts_with("HTTP/1.1 200"), "stale digest gets the full list: {l3}");
            assert!(l3.contains("haven/mailbox/fam/aa") && l3.contains("haven/mailbox/fam/bb"));
            let d2 = digest_of(&l3).expect("200 LIST carries a digest");
            assert_ne!(d1, d2, "the digest must track the key set");

            // … which then short-circuits again.
            let hdr = format!("{}X-Haven-List-Digest: {d2}\r\n", signed(m, "GET", "/l/haven/mailbox/fam/", b""));
            assert!(req("GET", "/l/haven/mailbox/fam/", &hdr, b"").starts_with("HTTP/1.1 204"));
        });
        blocking.await.unwrap();
        srv.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }
    /// `/n/` is the LIST in the order entries reached this relay, newest first: the same keys,
    /// the same digest, the same authorization, and a liveness refresh does not reorder it.
    #[tokio::test]
    async fn the_newest_first_listing_follows_arrival_and_nothing_else() {
        use ed25519_dalek::SigningKey;

        let dir = std::env::temp_dir().join(format!("httprelay-newest-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        // A filesystem that keeps no creation times answers 501, which the last lines check
        // could not happen here by accident.
        std::fs::write(dir.join("probe"), b"x").unwrap();
        let ordered_here = crate::birthtime::birth_nanos(&dir.join("probe")).is_some();
        std::fs::remove_file(dir.join("probe")).unwrap();

        let member_sk = [7u8; 32];
        let stranger_sk = [9u8; 32];
        let member_hex = hex(SigningKey::from_bytes(&member_sk).verifying_key().as_bytes());
        let auth = Arc::new(Mutex::new(RelayAuth::default()));
        auth.lock().unwrap().authorize("fam", vec![member_hex], vec![]);
        let srv = serve(dir.clone(), "127.0.0.1:0", "tok".into(), auth).await.unwrap();
        let base = format!("127.0.0.1:{}", srv.port());

        let req = move |verb: &str, path: &str, hdr: &str, body: &[u8]| {
            use std::io::{Read, Write};
            let mut s = std::net::TcpStream::connect(&base).unwrap();
            let head = format!(
                "{verb} {path} HTTP/1.1\r\nHost: x\r\n{hdr}Content-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            s.write_all(head.as_bytes()).unwrap();
            s.write_all(body).unwrap();
            let mut resp = Vec::new();
            s.read_to_end(&mut resp).unwrap();
            String::from_utf8_lossy(&resp).into_owned()
        };
        let signed = |sk: &[u8; 32], verb: &str, path: &str, body: &[u8]| {
            let key = path.splitn(3, '/').nth(2).unwrap_or("");
            format!("Authorization: {}\r\n", auth_header(sk, "tok", verb, key, body))
        };
        let digest_of = |resp: &str| {
            resp.lines()
                .find(|l| l.to_ascii_lowercase().starts_with("x-haven-list-digest:"))
                .and_then(|l| l.split_once(':').map(|(_, v)| v.trim().to_string()))
        };
        let body_of = |resp: &str| resp.split_once("\r\n\r\n").map(|(_, b)| b.to_string()).unwrap_or_default();

        let blocking = tokio::task::spawn_blocking(move || {
            let m = &member_sk;
            let (l, n) = ("/l/haven/mailbox/fam/", "/n/haven/mailbox/fam/");
            // Arrival order is key order, so newest first is the reverse of what a LIST gives.
            for name in ["aa", "bb", "cc"] {
                let path = format!("/k/haven/mailbox/fam/{name}");
                assert!(req("PUT", &path, &signed(m, "PUT", &path, b"x"), b"x").starts_with("HTTP/1.1 200"));
                std::thread::sleep(std::time::Duration::from_millis(30));
            }
            let plain = req("GET", l, &signed(m, "GET", l, b""), b"");
            assert_eq!(body_of(&plain), "haven/mailbox/fam/aa\nhaven/mailbox/fam/bb\nhaven/mailbox/fam/cc");
            let newest = req("GET", n, &signed(m, "GET", n, b""), b"");
            if !ordered_here {
                assert!(newest.starts_with("HTTP/1.1 501"), "{newest}");
                return;
            }
            assert!(newest.starts_with("HTTP/1.1 200"), "{newest}");
            assert_eq!(body_of(&newest), "haven/mailbox/fam/cc\nhaven/mailbox/fam/bb\nhaven/mailbox/fam/aa");
            assert_eq!(digest_of(&newest), digest_of(&plain), "one digest for one key set, whatever the order");

            // A liveness refresh of the OLDEST entry moves its modification time, not its place.
            let touch = "/t/haven/mailbox/fam/";
            assert!(req("POST", touch, &signed(m, "POST", touch, b"haven/mailbox/fam/aa"), b"haven/mailbox/fam/aa").starts_with("HTTP/1.1 200"));
            assert_eq!(body_of(&req("GET", n, &signed(m, "GET", n, b""), b"")), body_of(&newest));

            // A new arrival goes first.
            std::thread::sleep(std::time::Duration::from_millis(30));
            let path = "/k/haven/mailbox/fam/zz";
            assert!(req("PUT", path, &signed(m, "PUT", path, b"y"), b"y").starts_with("HTTP/1.1 200"));
            let after = req("GET", n, &signed(m, "GET", n, b""), b"");
            assert!(body_of(&after).starts_with("haven/mailbox/fam/zz\n"), "{after}");

            // The echoed digest short-circuits exactly as for a LIST.
            let d = digest_of(&after).unwrap();
            let hdr = format!("{}X-Haven-List-Digest: {d}\r\n", signed(m, "GET", n, b""));
            assert!(req("GET", n, &hdr, b"").starts_with("HTTP/1.1 204"));

            // And it is gated exactly as a LIST: a non-member learns nothing, order included.
            let s = &stranger_sk;
            assert!(req("GET", n, &signed(s, "GET", n, b""), b"").starts_with("HTTP/1.1 403"));
            assert!(req("GET", n, "", b"").starts_with("HTTP/1.1 401"));
        });
        blocking.await.unwrap();
        srv.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The operator switch: a setting parses strictly, an explicit call wins over the environment,
    /// the default stays allowed for this release, and the planned removal date is on record.
    #[test]
    fn legacy_auth_default_is_off_only_for_relays_created_on_or_after_the_date() {
        let _g = LEGACY_AUTH_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        assert!(legacy_auth_default_for(0), "an install that predates the record keeps it on");
        assert!(legacy_auth_default_for(LEGACY_AUTH_DEFAULT_OFF_FROM_MS - 1));
        assert!(!legacy_auth_default_for(LEGACY_AUTH_DEFAULT_OFF_FROM_MS));
        assert!(!legacy_auth_default_for(LEGACY_AUTH_DEFAULT_OFF_FROM_MS + 86_400_000 * 400));
        std::env::remove_var("HAVEN_RELAY_LEGACY_AUTH");
        // Nothing chosen: the date rule decides.
        assert!(apply_legacy_auth_setting(None, 5));
        assert!(legacy_auth_allowed());
        assert!(!apply_legacy_auth_setting(None, LEGACY_AUTH_DEFAULT_OFF_FROM_MS + 1));
        assert!(!legacy_auth_allowed());
        // An explicit choice beats the date, either way.
        assert!(apply_legacy_auth_setting(Some(true), LEGACY_AUTH_DEFAULT_OFF_FROM_MS + 1));
        assert!(!apply_legacy_auth_setting(Some(false), 5));
        // The environment beats the date but not an explicit choice.
        std::env::set_var("HAVEN_RELAY_LEGACY_AUTH", "off");
        assert!(!apply_legacy_auth_setting(None, 5));
        assert!(apply_legacy_auth_setting(Some(true), 5));
        std::env::remove_var("HAVEN_RELAY_LEGACY_AUTH");
        set_legacy_auth_allowed(true);
    }

    #[test]
    fn legacy_auth_switch_parses_and_defaults_on() {
        assert_eq!(parse_legacy_auth("0"), Some(false));
        assert_eq!(parse_legacy_auth(" OFF "), Some(false));
        assert_eq!(parse_legacy_auth("false"), Some(false));
        assert_eq!(parse_legacy_auth("on"), Some(true));
        assert_eq!(parse_legacy_auth("yes"), Some(true));
        assert_eq!(parse_legacy_auth(""), None);
        assert_eq!(parse_legacy_auth("maybe"), None);
        // `YYYY-MM-DD`, and in the future of this release (2.3.2).
        assert_eq!(LEGACY_AUTH_DEFAULT_OFF_FROM.len(), 10);
        // The millisecond constant is exactly the date constant (2027-03-01T00:00:00Z).
        assert_eq!(LEGACY_AUTH_DEFAULT_OFF_FROM_MS, 1_803_859_200_000);
        assert_eq!(LEGACY_AUTH_DEFAULT_OFF_FROM_MS / 86_400_000, 20_878, "20,878 days after 1970-01-01");
        assert_eq!(LEGACY_AUTH_DEFAULT_OFF_FROM_MS % 86_400_000, 0);
        assert!(LEGACY_AUTH_DEFAULT_OFF_FROM > "2026-12-08");
    }
}


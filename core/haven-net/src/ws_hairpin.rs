//! **WebSocket call-media hairpin** — TCP/TLS-friendly media path through free Cloudflare.
//!
//! Free trycloudflare and named HTTP tunnels carry **HTTPS + WebSocket**, not UDP TURN.
//! This module pairs two peers in a call session and bipipes opaque binary frames so
//! call media can hairpin over the same public origin as the path proxy:
//!
//! ```text
//! peer A ──WSS /webrtc/hairpin──► path-proxy ──WSS──► peer B
//!           (free CF tunnel OK)      (pair by session)
//! ```
//!
//! ## Protocol (v1)
//!
//! 1. Client opens WebSocket to `wss://<fabric-or-media-host>/webrtc/hairpin`
//!    (or `/webrtc`).
//! 2. First **text** frame is JSON:
//!    ```json
//!    {"v":1,"session":"<callSessionId>","peer":"<myNodeHex>","remote":"<otherNodeHex>"}
//!    ```
//! 3. Server replies text `{"ok":true}` when paired (or `{"ok":true,"waiting":true}` while
//!    waiting for the remote). On error: `{"ok":false,"err":"…"}` then close.
//! 4. After pair, both sides send **binary** frames (opaque media / DTLS / app codec).
//!    The proxy re-frames them WebSocket-to-WebSocket (no interpretation).
//!
//! Pairing key: `session` + sorted(`peer`,`remote`). First arrival waits up to
//! [`PAIR_TIMEOUT`]; second completes the pair. Drop unpaired slots on timeout.
//!
//! Auth: members only. The join carries `ts` (unix seconds) and `sig`, an Ed25519 signature by the
//! `peer` node key over [`join_transcript`] (session, peer, remote, ts). The relay accepts it when
//! the signature verifies, the timestamp is within five minutes, and `peer` is a circle member or
//! device it serves ([`crate::members`]); it learns nothing it did not already hold and records
//! nothing. Every resource is also bounded: the join's size and arrival time, the number of
//! waiting and active pairs (overall and per member), each frame's size, idle time, throughput,
//! and each pair's duration and volume. A relay whose operator opted out of the members-only
//! check ([`crate::members::set_open`]) also accepts unsigned joins, as before.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, bail, Result};
use data_encoding::BASE64;
use sha1::{Digest, Sha1};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{oneshot, Mutex};
use tokio::time::timeout;

use crate::members::Gate;

/// How long the first peer waits for its remote before giving up.
pub const PAIR_TIMEOUT: Duration = Duration::from_secs(90);
/// How long a client may take to send its join message after the upgrade.
const JOIN_TIMEOUT: Duration = Duration::from_secs(15);
/// Largest join message (a small JSON object of ids).
const MAX_JOIN_BYTES: u64 = 4 * 1024;
/// Most peers parked waiting for their partner at once.
const MAX_WAITING: usize = 512;
/// Most paired hairpins piping at once.
const MAX_ACTIVE_PAIRS: usize = 256;
/// Largest single frame relayed after pairing (an encoded media frame is far smaller).
const MAX_MEDIA_FRAME: u64 = 4 * 1024 * 1024;
/// Longest one paired hairpin may run (far longer than any real call).
const MAX_PAIR_DURATION: Duration = Duration::from_secs(24 * 3600);
/// Most bytes one paired hairpin may carry in each direction (many hours of HD video fit).
const MAX_PAIR_BYTES: u64 = 32 * 1024 * 1024 * 1024;

/// Most hairpins (waiting or piping) one member may hold at once.
const MAX_PER_PEER: usize = 4;
/// A paired hairpin that carries no frame in either direction for this long is closed.
const PAIR_IDLE: Duration = Duration::from_secs(10 * 60);
/// Sustained bytes per second one direction of a pair may carry (about 48 Mbit/s), burst 2 s of it.
const PAIR_BYTES_PER_SEC: f64 = 6.0 * 1024.0 * 1024.0;
/// How far a join's timestamp may be from the relay's clock.
const JOIN_SKEW: u64 = 300;
/// Domain tag of the join signature.
const JOIN_DOMAIN: &[u8] = b"haven-hairpin-join-v1";

/// The bytes a join signature covers: domain tag, then each field length-prefixed (so no choice of
/// fields can be read as a different choice), then the timestamp.
pub fn join_transcript(session: &str, peer: &str, remote: &str, ts: u64) -> Vec<u8> {
    let mut t = Vec::with_capacity(JOIN_DOMAIN.len() + session.len() + peer.len() + remote.len() + 20);
    t.extend_from_slice(JOIN_DOMAIN);
    for f in [session, peer, remote] {
        t.extend_from_slice(&(f.len() as u32).to_be_bytes());
        t.extend_from_slice(f.as_bytes());
    }
    t.extend_from_slice(&ts.to_be_bytes());
    t
}

/// Client half: the lowercase-hex `sig` for a join, signed with this node's Ed25519 node secret
/// (`Identity::node_secret_bytes`, the key behind `peer`). `peer` must be the lowercase hex node id.
pub fn join_signature(node_secret: &[u8; 32], session: &str, peer: &str, remote: &str, ts: u64) -> String {
    use ed25519_dalek::{Signer, SigningKey};
    let sig = SigningKey::from_bytes(node_secret).sign(&join_transcript(session, peer, remote, ts));
    data_encoding::HEXLOWER.encode(&sig.to_bytes())
}

fn is_lower_hex64(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn verify_join(j: &Join, now: u64) -> bool {
    use ed25519_dalek::{Signature, Verifier, VerifyingKey};
    if !is_lower_hex64(&j.peer) || j.ts.abs_diff(now) > JOIN_SKEW {
        return false;
    }
    let Ok(pk) = data_encoding::HEXLOWER.decode(j.peer.as_bytes()) else { return false };
    let Ok(pk): std::result::Result<[u8; 32], _> = pk.try_into() else { return false };
    let Ok(vk) = VerifyingKey::from_bytes(&pk) else { return false };
    let Ok(sig) = data_encoding::HEXLOWER.decode(j.sig.as_bytes()) else { return false };
    let Ok(sig) = Signature::from_slice(&sig) else { return false };
    vk.verify(&join_transcript(&j.session, &j.peer, &j.remote, j.ts), &sig).is_ok()
}

/// Does `sig` (hex) prove that the node `peer` signed this join at `ts`, within the allowed skew of `now`?
pub fn join_signature_valid(session: &str, peer: &str, remote: &str, ts: u64, sig: &str, now: u64) -> bool {
    verify_join(
        &Join { session: session.into(), peer: peer.into(), remote: remote.into(), token: String::new(), ts, sig: sig.into() },
        now,
    )
}

fn unix_now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

#[derive(Clone)]
struct Join {
    session: String,
    peer: String,
    remote: String,
    token: String,
    ts: u64,
    sig: String,
}

/// WebSocket magic GUID (RFC 6455).
const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

// ── Hub ──────────────────────────────────────────────────────────────────────

struct Waiting {
    peer: String,
    /// Which parking this is, so a replaced waiter's cleanup never removes its replacement.
    gen: u64,
    /// Receives the partner stream once the second peer joins.
    deliver: oneshot::Sender<TcpStream>,
}

/// Shared pairing registry for one path-proxy instance.
#[derive(Default)]
pub struct HairpinHub {
    inner: Mutex<HashMap<String, Waiting>>,
    /// Source of [`Waiting::gen`].
    next_gen: std::sync::atomic::AtomicU64,
    /// Paired hairpins currently piping (see [`MAX_ACTIVE_PAIRS`]).
    active: std::sync::atomic::AtomicUsize,
    /// Hairpins (waiting or piping) per member (see [`MAX_PER_PEER`]).
    per_peer: std::sync::Mutex<HashMap<String, usize>>,
}

/// One member's claim on [`MAX_PER_PEER`]; released on drop.
struct PeerSlot<'a> {
    hub: &'a HairpinHub,
    peer: String,
}

impl Drop for PeerSlot<'_> {
    fn drop(&mut self) {
        let mut m = self.hub.per_peer.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(n) = m.get_mut(&self.peer) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                m.remove(&self.peer);
            }
        }
    }
}

/// One paired hairpin's claim on [`MAX_ACTIVE_PAIRS`]; released on drop.
struct ActivePair<'a>(&'a std::sync::atomic::AtomicUsize);

impl Drop for ActivePair<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
    }
}

impl HairpinHub {
    pub fn new() -> Self {
        Self::default()
    }

    fn take_peer_slot(&self, peer: &str) -> Option<PeerSlot<'_>> {
        let mut m = self.per_peer.lock().unwrap_or_else(|p| p.into_inner());
        let n = m.entry(peer.to_string()).or_insert(0);
        if *n >= MAX_PER_PEER {
            return None;
        }
        *n += 1;
        Some(PeerSlot { hub: self, peer: peer.to_string() })
    }

    /// Remove this parking (and only this one: a replacement under the same key stays).
    async fn unpark(&self, key: &str, gen: u64) {
        let mut map = self.inner.lock().await;
        if map.get(key).is_some_and(|w| w.gen == gen) {
            map.remove(key);
        }
    }

    fn pair_key(session: &str, a: &str, b: &str) -> String {
        let a = a.trim().to_lowercase();
        let b = b.trim().to_lowercase();
        let session = session.trim();
        if a <= b {
            format!("{session}\0{a}\0{b}")
        } else {
            format!("{session}\0{b}\0{a}")
        }
    }
}

// ── Public entry ─────────────────────────────────────────────────────────────

/// Handle a client that requested `/webrtc…` — must already have the HTTP request head.
///
/// `http_token` when non-empty: if the join JSON includes `token`, it must match.
pub async fn handle_hairpin(
    mut client: TcpStream,
    head: &[u8],
    hub: Arc<HairpinHub>,
    http_token: &str,
    gate: &Gate,
) -> Result<()> {
    if !is_websocket_upgrade(head) {
        write_http(
            &mut client,
            426,
            "Upgrade Required",
            b"WebSocket upgrade required (use /webrtc/hairpin)\n",
        )
        .await?;
        return Ok(());
    }
    let key = sec_websocket_key(head).ok_or_else(|| anyhow!("missing Sec-WebSocket-Key"))?;
    complete_websocket_handshake(&mut client, &key).await?;

    // First text frame = join message: small, and promptly.
    let join = match timeout(JOIN_TIMEOUT, read_ws_text(&mut client))
        .await
        .unwrap_or_else(|_| Err(anyhow!("join timed out")))
    {
        Ok(t) => t,
        Err(e) => {
            let _ = send_ws_text(&mut client, &format!(r#"{{"ok":false,"err":"join read: {e}"}}"#)).await;
            let _ = send_ws_close(&mut client).await;
            return Err(e);
        }
    };
    let joined = parse_join(&join)?;
    let (session, peer, remote, token) =
        (joined.session.clone(), joined.peer.to_lowercase(), joined.remote.clone(), joined.token.clone());
    if session.is_empty() || peer.is_empty() || remote.is_empty() {
        let _ = send_ws_text(&mut client, r#"{"ok":false,"err":"session, peer, remote required"}"#).await;
        let _ = send_ws_close(&mut client).await;
        bail!("invalid join");
    }
    // Bound join fields — reject pathological / probe garbage before parking a slot.
    if session.len() > 128 || peer.len() > 128 || remote.len() > 128 {
        let _ = send_ws_text(&mut client, r#"{"ok":false,"err":"field too long"}"#).await;
        let _ = send_ws_close(&mut client).await;
        bail!("join field too long");
    }
    if peer.eq_ignore_ascii_case(&remote) {
        let _ = send_ws_text(&mut client, r#"{"ok":false,"err":"peer cannot equal remote"}"#).await;
        let _ = send_ws_close(&mut client).await;
        bail!("self join");
    }
    // Members only: a valid signature by `peer`'s node key, and `peer` is served by this relay. The
    // refusal is the same whichever half failed, and nothing about it is kept. Under `--derp-open`
    // the gate lets anyone park a slot, but the signature is still checked: it is what lets a join
    // REPLACE a socket parked by the same member (below).
    let proved = verify_join(&Join { peer: peer.clone(), ..joined }, unix_now());
    if !matches!(gate, Gate::Open) && !(proved && gate.allows(&peer)) {
        let _ = send_ws_text(&mut client, r#"{"ok":false,"err":"members only"}"#).await;
        let _ = send_ws_close(&mut client).await;
        bail!("not a member");
    }
    let Some(_peer_slot) = hub.take_peer_slot(&peer) else {
        let _ = send_ws_text(&mut client, r#"{"ok":false,"err":"busy"}"#).await;
        let _ = send_ws_close(&mut client).await;
        bail!("too many hairpins for one member");
    };
    if !http_token.is_empty() {
        // Optional: if client sends token it must match; if omitted, session knowledge is enough.
        if !token.is_empty() && token != http_token {
            let _ = send_ws_text(&mut client, r#"{"ok":false,"err":"bad token"}"#).await;
            let _ = send_ws_close(&mut client).await;
            bail!("bad token");
        }
    }

    let key = HairpinHub::pair_key(&session, &peer, &remote);
    let partner = {
        let mut map = hub.inner.lock().await;
        match map.remove(&key) {
            // The SAME authenticated member joining again (its relay socket dropped and re-opened
            // mid-call, or the app retried) while its earlier socket is still parked: the new join
            // replaces the parked one at once instead of being refused until the old one times out.
            // The signature, timestamp and member checks above are unchanged, so only that member
            // can take over its own slot; the replaced socket is told and closed by its own task.
            // Replacing a parked socket always has to PROVE it is that member (signature + fresh
            // timestamp), even where the gate is open: otherwise anyone naming the session could
            // evict a member's parked socket. An unproven join is answered as it was before the
            // replacement existed, and the parked socket stays.
            Some(old) if old.peer.eq_ignore_ascii_case(&peer) => {
                if !proved {
                    map.insert(key, old);
                    drop(map);
                    let _ = send_ws_text(&mut client, r#"{"ok":false,"err":"peer mismatch for session"}"#).await;
                    let _ = send_ws_close(&mut client).await;
                    bail!("unproven re-join");
                }
                drop(old)
            }
            Some(waiting) => {
                // Second peer must be the first peer's `remote`.
                if !waiting.peer.eq_ignore_ascii_case(&remote) {
                    map.insert(key, waiting);
                    drop(map);
                    let _ = send_ws_text(
                        &mut client,
                        r#"{"ok":false,"err":"peer mismatch for session"}"#,
                    )
                    .await;
                    let _ = send_ws_close(&mut client).await;
                    bail!("peer mismatch");
                }
                // Hand our stream to the waiter; their task bipipes both sides.
                if waiting.deliver.send(client).is_err() {
                    bail!("partner gone");
                }
                return Ok(());
            }
            None => {}
        }
        // First peer — park and wait for remote (bounded: a flood of joins that never pair must
        // not grow the table without limit).
        if map.len() >= MAX_WAITING {
            drop(map);
            let _ = send_ws_text(&mut client, r#"{"ok":false,"err":"busy"}"#).await;
            let _ = send_ws_close(&mut client).await;
            bail!("too many waiting");
        }
        let (tx, rx) = oneshot::channel();
        let gen = hub.next_gen.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        map.insert(
            key.clone(),
            Waiting {
                peer: peer.clone(),
                gen,
                deliver: tx,
            },
        );
        drop(map);
        let _ = send_ws_text(&mut client, r#"{"ok":true,"waiting":true}"#).await;
        match timeout(PAIR_TIMEOUT, rx).await {
            Ok(Ok(partner)) => partner,
            Ok(Err(_)) => {
                hub.unpark(&key, gen).await;
                let _ = send_ws_text(&mut client, r#"{"ok":false,"err":"cancelled"}"#).await;
                let _ = send_ws_close(&mut client).await;
                bail!("pair cancelled");
            }
            Err(_) => {
                hub.unpark(&key, gen).await;
                let _ = send_ws_text(&mut client, r#"{"ok":false,"err":"pair timeout"}"#).await;
                let _ = send_ws_close(&mut client).await;
                bail!("pair timeout");
            }
        }
    };

    if hub.active.fetch_add(1, std::sync::atomic::Ordering::AcqRel) >= MAX_ACTIVE_PAIRS {
        hub.active.fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
        let mut partner = partner;
        for s in [&mut client, &mut partner] {
            let _ = send_ws_text(s, r#"{"ok":false,"err":"busy"}"#).await;
            let _ = send_ws_close(s).await;
        }
        bail!("too many active hairpins");
    }
    let _active = ActivePair(&hub.active);
    let _ = send_ws_text(&mut client, r#"{"ok":true,"paired":true}"#).await;
    // A paired hairpin is bounded in time and bytes: it exists to carry one call's media, not to be
    // a general-purpose pipe for anyone who can pair two sockets.
    timeout(MAX_PAIR_DURATION, bipipe_ws(client, partner)).await.unwrap_or(Ok(()))
}

// ── WebSocket framing ────────────────────────────────────────────────────────

fn is_websocket_upgrade(head: &[u8]) -> bool {
    let s = std::str::from_utf8(head).unwrap_or("");
    let lower = s.to_ascii_lowercase();
    lower.contains("upgrade: websocket") && lower.contains("connection:") && lower.contains("upgrade")
}

fn sec_websocket_key(head: &[u8]) -> Option<String> {
    let s = std::str::from_utf8(head).ok()?;
    for line in s.lines() {
        let line = line.trim();
        // CASE-INSENSITIVE. HTTP header names are case-insensitive (RFC 9110 §5.1), and matching two
        // hand-picked spellings — "Sec-WebSocket-Key" and "sec-websocket-key" — missed the one that
        // matters: Go canonicalises to `Sec-Websocket-Key` (capital W, LOWERCASE s in "socket"), and
        // cloudflared is Go. So every upgrade arriving through the tunnel fell through to `None`,
        // `handle_hairpin` bailed on the `?` BEFORE writing any response, and cloudflared reported
        // `EOF` → 502 to the client. Direct-to-origin tests passed because curl and nc send the
        // conventional spelling, which is exactly why this survived: it worked on the LAN and failed
        // over the tunnel, every time.
        let Some(colon) = line.find(':') else { continue };
        if line[..colon].eq_ignore_ascii_case("sec-websocket-key") {
            return Some(line[colon + 1..].trim().to_string());
        }
    }
    None
}

fn accept_key(client_key: &str) -> String {
    let mut h = Sha1::new();
    h.update(client_key.as_bytes());
    h.update(WS_GUID.as_bytes());
    BASE64.encode(&h.finalize())
}

async fn complete_websocket_handshake(client: &mut TcpStream, key: &str) -> Result<()> {
    let accept = accept_key(key);
    let resp = format!(
        "HTTP/1.1 101 Switching Protocols\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Accept: {accept}\r\n\
         \r\n"
    );
    client.write_all(resp.as_bytes()).await?;
    Ok(())
}

async fn write_http(client: &mut TcpStream, status: u16, reason: &str, body: &[u8]) -> Result<()> {
    let resp = format!(
        "HTTP/1.1 {status} {reason}\r\n\
         Content-Type: text/plain; charset=utf-8\r\n\
         Content-Length: {}\r\n\
         Connection: close\r\n\
         \r\n",
        body.len()
    );
    client.write_all(resp.as_bytes()).await?;
    client.write_all(body).await?;
    let _ = client.shutdown().await;
    Ok(())
}

/// Read one complete WebSocket message (text). Handles continuation, rejects binary for join.
/// Bounded to [`MAX_JOIN_BYTES`] across all its frames.
async fn read_ws_text(stream: &mut TcpStream) -> Result<String> {
    let mut assembled = Vec::new();
    loop {
        let (opcode, payload, fin) = read_ws_frame(stream, MAX_JOIN_BYTES).await?;
        if assembled.len() + payload.len() > MAX_JOIN_BYTES as usize {
            bail!("join message too large");
        }
        match opcode {
            0x1 => {
                // text
                assembled.extend_from_slice(&payload);
                if fin {
                    return String::from_utf8(assembled).map_err(|e| anyhow!("utf8: {e}"));
                }
            }
            0x0 => {
                // continuation
                assembled.extend_from_slice(&payload);
                if fin {
                    return String::from_utf8(assembled).map_err(|e| anyhow!("utf8: {e}"));
                }
            }
            0x2 => bail!("expected text join frame, got binary"),
            0x8 => bail!("peer closed during join"),
            0x9 => {
                // ping → pong
                send_ws_frame(stream, 0xA, &payload).await?;
            }
            0xA => {}
            _ => {}
        }
    }
}

async fn send_ws_text(stream: &mut TcpStream, text: &str) -> Result<()> {
    send_ws_frame(stream, 0x1, text.as_bytes()).await
}

async fn send_ws_close(stream: &mut TcpStream) -> Result<()> {
    send_ws_frame(stream, 0x8, &[]).await
}

/// Server→client frame (unmasked).
async fn send_ws_frame(stream: &mut TcpStream, opcode: u8, payload: &[u8]) -> Result<()> {
    let mut hdr = Vec::with_capacity(10 + payload.len());
    hdr.push(0x80 | (opcode & 0x0f)); // FIN + opcode
    let n = payload.len();
    if n < 126 {
        hdr.push(n as u8);
    } else if n <= 65535 {
        hdr.push(126);
        hdr.extend_from_slice(&(n as u16).to_be_bytes());
    } else {
        hdr.push(127);
        hdr.extend_from_slice(&(n as u64).to_be_bytes());
    }
    hdr.extend_from_slice(payload);
    stream.write_all(&hdr).await?;
    Ok(())
}

async fn read_ws_frame(stream: &mut TcpStream, max: u64) -> Result<(u8, Vec<u8>, bool)> {
    let mut b0 = [0u8; 2];
    stream.read_exact(&mut b0).await?;
    let fin = b0[0] & 0x80 != 0;
    let opcode = b0[0] & 0x0f;
    let masked = b0[1] & 0x80 != 0;
    let mut len = (b0[1] & 0x7f) as u64;
    if len == 126 {
        let mut ext = [0u8; 2];
        stream.read_exact(&mut ext).await?;
        len = u16::from_be_bytes(ext) as u64;
    } else if len == 127 {
        let mut ext = [0u8; 8];
        stream.read_exact(&mut ext).await?;
        len = u64::from_be_bytes(ext);
    }
    if len > max {
        bail!("ws frame too large ({len})");
    }
    let mut mask = [0u8; 4];
    if masked {
        stream.read_exact(&mut mask).await?;
    }
    let mut payload = vec![0u8; len as usize];
    if len > 0 {
        stream.read_exact(&mut payload).await?;
    }
    if masked {
        for (i, b) in payload.iter_mut().enumerate() {
            *b ^= mask[i % 4];
        }
    }
    Ok((opcode, payload, fin))
}

/// Relay WebSocket messages both ways until either side closes.
async fn bipipe_ws(mut a: TcpStream, mut b: TcpStream) -> Result<()> {
    // Notify B it is paired (A already got paired:true before calling us).
    let _ = send_ws_text(&mut b, r#"{"ok":true,"paired":true}"#).await;

    let (mut ar, aw) = a.split();
    let (mut br, bw) = b.split();
    // Mutex so each direction can pong on its own write half without aliasing borrows.
    let aw = Arc::new(Mutex::new(aw));
    let bw = Arc::new(Mutex::new(bw));

    // Shared by both directions: when a frame last crossed (for the idle watchdog).
    let last = Arc::new(std::sync::atomic::AtomicU64::new(unix_now()));
    let a2b = {
        let aw = Arc::clone(&aw);
        let bw = Arc::clone(&bw);
        let last = Arc::clone(&last);
        async move { relay_one_way(&mut ar, bw, aw, last).await }
    };
    let b2a = {
        let aw = Arc::clone(&aw);
        let bw = Arc::clone(&bw);
        let last = Arc::clone(&last);
        async move { relay_one_way(&mut br, aw, bw, last).await }
    };
    // Idle watchdog: a call carries media or at least keepalives, so a pair in which nothing has
    // moved for [`PAIR_IDLE`] is dead and must not hold its slot. (A separate arm, not a read
    // timeout: abandoning a half-read frame would corrupt the stream.)
    let idle = {
        let last = Arc::clone(&last);
        async move {
            loop {
                tokio::time::sleep(Duration::from_secs(30)).await;
                if unix_now().saturating_sub(last.load(std::sync::atomic::Ordering::Acquire)) >= PAIR_IDLE.as_secs() {
                    return;
                }
            }
        }
    };

    tokio::select! {
        r = a2b => { let _ = r; }
        r = b2a => { let _ = r; }
        _ = idle => {}
    }
    Ok(())
}

/// Leaky-bucket pacing for one direction: burst of two seconds at the sustained rate.
struct Pace {
    per_sec: f64,
    tokens: f64,
    at: std::time::Instant,
}

impl Pace {
    fn new(per_sec: f64) -> Self {
        Self { per_sec, tokens: per_sec * 2.0, at: std::time::Instant::now() }
    }

    /// Charge `bytes`; how long the caller should pause before moving on.
    fn wait_for(&mut self, bytes: usize) -> Duration {
        let now = std::time::Instant::now();
        self.tokens = (self.tokens + now.duration_since(self.at).as_secs_f64() * self.per_sec).min(self.per_sec * 2.0);
        self.at = now;
        self.tokens -= bytes as f64;
        if self.tokens >= 0.0 {
            Duration::ZERO
        } else {
            Duration::from_secs_f64(-self.tokens / self.per_sec)
        }
    }
}

/// `fwd` = write half toward the peer; `pong` = write half back to the reader side.
async fn relay_one_way<R, W, W2>(
    reader: &mut R,
    fwd: Arc<Mutex<W>>,
    pong: Arc<Mutex<W2>>,
    last: Arc<std::sync::atomic::AtomicU64>,
) -> Result<()>
where
    R: AsyncReadExt + Unpin,
    W: AsyncWriteExt + Unpin,
    W2: AsyncWriteExt + Unpin,
{
    let mut carried = 0u64;
    let mut pace = Pace::new(PAIR_BYTES_PER_SEC);
    loop {
        // Volume bound: no single direction may carry more than many hours of one call's media.
        // (No idle timeout: a muted participant with the camera off may legitimately send nothing.)
        let (opcode, payload, _fin) = read_ws_frame_rw(reader).await?;
        last.store(unix_now(), std::sync::atomic::Ordering::Release);
        carried = carried.saturating_add(payload.len() as u64);
        // Throughput bound: slow the sender down (TCP back-pressure) rather than drop media.
        let wait = pace.wait_for(payload.len());
        if !wait.is_zero() {
            tokio::time::sleep(wait).await;
        }
        if carried > MAX_PAIR_BYTES {
            bail!("hairpin byte cap reached");
        }
        match opcode {
            0x8 => {
                let mut w = fwd.lock().await;
                let _ = send_ws_frame_rw(&mut *w, 0x8, &payload).await;
                break;
            }
            0x9 => {
                let mut w = pong.lock().await;
                let _ = send_ws_frame_rw(&mut *w, 0xA, &payload).await;
            }
            0xA => {}
            0x1 | 0x2 | 0x0 => {
                let op = if opcode == 0x0 { 0x2 } else { opcode };
                let mut w = fwd.lock().await;
                send_ws_frame_rw(&mut *w, op, &payload).await?;
            }
            _ => {}
        }
    }
    Ok(())
}

async fn read_ws_frame_rw<R: AsyncReadExt + Unpin>(stream: &mut R) -> Result<(u8, Vec<u8>, bool)> {
    let mut b0 = [0u8; 2];
    stream.read_exact(&mut b0).await?;
    let fin = b0[0] & 0x80 != 0;
    let opcode = b0[0] & 0x0f;
    let masked = b0[1] & 0x80 != 0;
    let mut len = (b0[1] & 0x7f) as u64;
    if len == 126 {
        let mut ext = [0u8; 2];
        stream.read_exact(&mut ext).await?;
        len = u16::from_be_bytes(ext) as u64;
    } else if len == 127 {
        let mut ext = [0u8; 8];
        stream.read_exact(&mut ext).await?;
        len = u64::from_be_bytes(ext);
    }
    if len > MAX_MEDIA_FRAME {
        bail!("ws frame too large ({len})");
    }
    let mut mask = [0u8; 4];
    if masked {
        stream.read_exact(&mut mask).await?;
    }
    let mut payload = vec![0u8; len as usize];
    if len > 0 {
        stream.read_exact(&mut payload).await?;
    }
    if masked {
        for (i, b) in payload.iter_mut().enumerate() {
            *b ^= mask[i % 4];
        }
    }
    Ok((opcode, payload, fin))
}

async fn send_ws_frame_rw<W: AsyncWriteExt + Unpin>(
    stream: &mut W,
    opcode: u8,
    payload: &[u8],
) -> Result<()> {
    let mut hdr = Vec::with_capacity(10 + payload.len());
    hdr.push(0x80 | (opcode & 0x0f));
    let n = payload.len();
    if n < 126 {
        hdr.push(n as u8);
    } else if n <= 65535 {
        hdr.push(126);
        hdr.extend_from_slice(&(n as u16).to_be_bytes());
    } else {
        hdr.push(127);
        hdr.extend_from_slice(&(n as u64).to_be_bytes());
    }
    hdr.extend_from_slice(payload);
    stream.write_all(&hdr).await?;
    Ok(())
}

fn parse_join(text: &str) -> Result<Join> {
    let v: serde_json::Value =
        serde_json::from_str(text).map_err(|e| anyhow!("join json: {e}"))?;
    let field = |k: &str| v.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string();
    Ok(Join {
        session: field("session"),
        peer: field("peer"),
        remote: field("remote"),
        token: field("token"),
        ts: v.get("ts").and_then(|x| x.as_u64()).unwrap_or(0),
        sig: field("sig"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pair_key_symmetric() {
        let k1 = HairpinHub::pair_key("sess", "aaa", "bbb");
        let k2 = HairpinHub::pair_key("sess", "bbb", "aaa");
        assert_eq!(k1, k2);
    }

    #[test]
    fn accept_key_known_vector() {
        // RFC 6455 example: key dGhlIHNhbXBsZSBub25jZQ== → accept s3pPLMBiTxaQ9kYGzzhZRbK+xOo=
        let a = accept_key("dGhlIHNhbXBsZSBub25jZQ==");
        assert_eq!(a, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
    }

    async fn tcp_pair() -> (TcpStream, TcpStream) {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let a = TcpStream::connect(l.local_addr().unwrap()).await.unwrap();
        let (b, _) = l.accept().await.unwrap();
        (a, b)
    }

    /// The join is a few hundred bytes; a frame header claiming more is refused before any
    /// payload is read or allocated.
    #[tokio::test]
    async fn oversized_join_is_refused_unread() {
        let (mut client, mut server) = tcp_pair().await;
        let mut hdr = vec![0x81u8, 127];
        hdr.extend_from_slice(&(1u64 << 40).to_be_bytes());
        client.write_all(&hdr).await.unwrap();
        let err = read_ws_text(&mut server).await.unwrap_err();
        assert!(err.to_string().contains("too large"), "{err}");
    }

    #[tokio::test]
    async fn small_join_is_read() {
        let (mut client, mut server) = tcp_pair().await;
        let body = br#"{"v":1,"session":"s","peer":"a","remote":"b"}"#;
        let mut frame = vec![0x81u8, body.len() as u8];
        frame.extend_from_slice(body);
        client.write_all(&frame).await.unwrap();
        assert_eq!(read_ws_text(&mut server).await.unwrap().as_bytes(), body);
    }

    #[test]
    fn parse_join_ok() {
        let j = parse_join(
            r#"{"v":1,"session":"abc","peer":"aa","remote":"bb","token":"tok","ts":7,"sig":"cc"}"#,
        )
        .unwrap();
        assert_eq!((j.session.as_str(), j.peer.as_str(), j.remote.as_str()), ("abc", "aa", "bb"));
        assert_eq!((j.token.as_str(), j.ts, j.sig.as_str()), ("tok", 7, "cc"));
    }

    // ── a re-join by the same member replaces its parked socket ──

    fn upgrade_head() -> Vec<u8> {
        b"GET /webrtc/hairpin HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n".to_vec()
    }

    /// A member with a real node key, so its joins carry a valid signature.
    struct Member {
        secret: [u8; 32],
        id: String,
    }
    impl Member {
        fn new(seed: u8) -> Self {
            let secret = [seed; 32];
            let vk = ed25519_dalek::SigningKey::from_bytes(&secret).verifying_key();
            Member { secret, id: data_encoding::HEXLOWER.encode(vk.as_bytes()) }
        }
    }

    fn ws_frame(body: &str) -> Vec<u8> {
        let mut frame = vec![0x81u8];
        if body.len() < 126 {
            frame.push(body.len() as u8);
        } else {
            frame.push(126);
            frame.extend_from_slice(&(body.len() as u16).to_be_bytes());
        }
        frame.extend_from_slice(body.as_bytes());
        frame
    }

    /// Open a client socket against `handle_hairpin` with the given gate and send `body` as its join.
    async fn join_raw(hub: &Arc<HairpinHub>, gate: Gate, body: String) -> TcpStream {
        let (mut client, server) = tcp_pair().await;
        let hub = hub.clone();
        tokio::spawn(async move {
            let _ = handle_hairpin(server, &upgrade_head(), hub, "", &gate).await;
        });
        client.write_all(&ws_frame(&body)).await.unwrap();
        client
    }

    /// A join signed by `me` for `remote`, under an open gate.
    async fn join(hub: &Arc<HairpinHub>, me: &Member, remote: &Member) -> TcpStream {
        let ts = unix_now();
        let sig = join_signature(&me.secret, "s1", &me.id, &remote.id, ts);
        join_raw(hub, Gate::Open, format!(r#"{{"v":1,"session":"s1","peer":"{}","remote":"{}","ts":{ts},"sig":"{sig}"}}"#, me.id, remote.id)).await
    }

    /// A join that names `peer` without a valid signature, under an open gate.
    async fn join_unsigned(hub: &Arc<HairpinHub>, peer: &str, remote: &str) -> TcpStream {
        join_raw(hub, Gate::Open, format!(r#"{{"v":1,"session":"s1","peer":"{peer}","remote":"{remote}"}}"#)).await
    }

    /// The server's next text message on a client socket (skipping the 101 response head).
    async fn next_text(c: &mut TcpStream, head_pending: &mut bool) -> String {
        use tokio::io::AsyncReadExt;
        if *head_pending {
            let mut seen = Vec::new();
            while !seen.ends_with(b"\r\n\r\n") {
                seen.push(c.read_u8().await.unwrap());
            }
            *head_pending = false;
        }
        let mut h = [0u8; 2];
        c.read_exact(&mut h).await.unwrap();
        let mut payload = vec![0u8; (h[1] & 0x7f) as usize];
        c.read_exact(&mut payload).await.unwrap();
        String::from_utf8(payload).unwrap()
    }

    #[tokio::test]
    async fn the_same_member_rejoining_replaces_its_parked_socket_at_once() {
        let hub = Arc::new(HairpinHub::new());
        let (a, b) = (Member::new(1), Member::new(2));
        let mut first = join(&hub, &a, &b).await;
        let mut first_head = true;
        assert!(next_text(&mut first, &mut first_head).await.contains("waiting"));
        // The member's socket dropped and re-opened while the old one is still parked: no 90 s wait,
        // no "peer mismatch" for itself.
        let mut second = join(&hub, &a, &b).await;
        let mut second_head = true;
        assert!(next_text(&mut second, &mut second_head).await.contains("waiting"), "the re-join is accepted");
        assert!(next_text(&mut first, &mut first_head).await.contains("cancelled"), "the replaced socket is told and closed");
        // The old socket's clean-up must not unpark its replacement: the partner pairs with the new one.
        let mut partner = join(&hub, &b, &a).await;
        let mut partner_head = true;
        assert!(next_text(&mut partner, &mut partner_head).await.contains("paired"));
        assert!(next_text(&mut second, &mut second_head).await.contains("paired"));
        assert_eq!(hub.inner.lock().await.len(), 0);
    }

    /// Under `--derp-open` anyone may park a slot, but evicting a member's parked socket needs that
    /// member's signature: a join that only NAMES the member is refused and the parked socket stays.
    #[tokio::test]
    async fn an_unsigned_join_cannot_replace_a_parked_socket_even_when_the_gate_is_open() {
        let hub = Arc::new(HairpinHub::new());
        let (a, b) = (Member::new(3), Member::new(4));
        let mut parked = join(&hub, &a, &b).await;
        let mut parked_head = true;
        assert!(next_text(&mut parked, &mut parked_head).await.contains("waiting"));
        // No signature at all.
        let mut intruder = join_unsigned(&hub, &a.id, &b.id).await;
        let mut intruder_head = true;
        assert!(next_text(&mut intruder, &mut intruder_head).await.contains("peer mismatch"));
        // A signature by a different key (the partner's), naming the member as `peer`.
        let ts = unix_now();
        let forged = join_signature(&b.secret, "s1", &a.id, &b.id, ts);
        let mut forger = join_raw(&hub, Gate::Open, format!(r#"{{"v":1,"session":"s1","peer":"{}","remote":"{}","ts":{ts},"sig":"{forged}"}}"#, a.id, b.id)).await;
        let mut forger_head = true;
        assert!(next_text(&mut forger, &mut forger_head).await.contains("peer mismatch"));
        // A stale timestamp (a captured join replayed outside its window).
        let old = ts - 4000;
        let stale = join_signature(&a.secret, "s1", &a.id, &b.id, old);
        let mut replay = join_raw(&hub, Gate::Open, format!(r#"{{"v":1,"session":"s1","peer":"{}","remote":"{}","ts":{old},"sig":"{stale}"}}"#, a.id, b.id)).await;
        let mut replay_head = true;
        assert!(next_text(&mut replay, &mut replay_head).await.contains("peer mismatch"));
        // The member's parked socket is still the one in the table, and still pairs with its partner.
        assert_eq!(hub.inner.lock().await.len(), 1);
        let mut partner = join(&hub, &b, &a).await;
        let mut partner_head = true;
        assert!(next_text(&mut partner, &mut partner_head).await.contains("paired"));
        assert!(next_text(&mut parked, &mut parked_head).await.contains("paired"), "the genuine parked socket was never evicted");
    }

    #[tokio::test]
    async fn a_different_member_leaves_a_parked_slot_alone() {
        let hub = Arc::new(HairpinHub::new());
        let (a, b, c) = (Member::new(5), Member::new(6), Member::new(7));
        let mut first = join(&hub, &a, &b).await;
        let mut first_head = true;
        assert!(next_text(&mut first, &mut first_head).await.contains("waiting"));
        // A different member naming the same session and a different remote: its own key, no effect
        // on a's parked slot.
        let mut other = join(&hub, &c, &b).await;
        let mut other_head = true;
        assert!(next_text(&mut other, &mut other_head).await.contains("waiting"));
        assert_eq!(hub.inner.lock().await.len(), 2);
    }
}

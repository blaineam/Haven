//! Embedded **TURN** role for circle WebRTC ICE (Haven fabric).
//!
//! When a circle hosts a Haven relay/fabric, peers prefer **circle TURN** for cross-NAT
//! calls instead of STUN-only ICE. This is a separate UDP socket from iroh —
//! **not** a second `Endpoint` under the host's node key (same-key scar).
//!
//! ## Auth
//!
//! Time-limited REST-style credentials. The long-lived secret (random hex, persisted like
//! `http_token`) never leaves the relay; it only keys an HMAC. A credential is
//! `username = "<unix expiry>:<label>"`, `password = base64(HMAC-SHA256(secret, username))`
//! ([`mint_credentials`]). The server recomputes the password, so it keeps no per-user state, and
//! refuses a username whose expiry has passed or lies further ahead than [`MAX_CREDENTIAL_TTL`].
//! The relay mints fresh ones into `interface.json` / the published interface blob and refreshes
//! them on a timer; the old static `haven` + secret pair is no longer accepted.
//!
//! ## Front door
//!
//! UDP (default bind `0.0.0.0:3478`). Unlike DERP (HTTP over cloudflared), free trycloudflare
//! cannot front UDP TURN — operators need LAN reachability, port-forward, or a public host
//! that routes UDP 3478. See `docs/IROH-RELAY-GOSSIP.md`.

use std::collections::HashSet;
use std::net::{IpAddr, SocketAddr};
use std::str::FromStr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context, Result};
use turn::auth::{generate_auth_key, AuthHandler};
use turn::relay::relay_static::RelayAddressGeneratorStatic;
use turn::relay::RelayAddressGenerator;
use webrtc_util::Conn;
use turn::server::config::{ConnConfig, ServerConfig};
use turn::server::Server;
use turn::Error as TurnError;
use webrtc_util::vnet::net::Net;

/// Default local bind for the embedded TURN UDP listener (server-facing).
pub const DEFAULT_TURN_BIND: &str = "0.0.0.0:3478";

/// Fixed TURN username announced to circle members (password = long-lived secret).
pub const DEFAULT_TURN_USER: &str = "haven";

/// STUN/TURN realm used when hashing long-term credentials.
pub const DEFAULT_TURN_REALM: &str = "haven";

/// Longest a credential may be valid for, and the furthest-ahead expiry the server accepts.
pub const MAX_CREDENTIAL_TTL: u64 = 48 * 3600;
/// Validity of the credentials the relay publishes (refreshed well before they lapse).
pub const CREDENTIAL_TTL: u64 = 24 * 3600;
/// How often the relay re-mints the credentials it publishes.
pub const CREDENTIAL_REFRESH: std::time::Duration = std::time::Duration::from_secs(6 * 3600);

fn unix_now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut k = [0u8; 64];
    if key.len() > 64 {
        k[..32].copy_from_slice(&Sha256::digest(key));
    } else {
        k[..key.len()].copy_from_slice(key);
    }
    let mut inner = Sha256::new();
    inner.update(k.map(|b| b ^ 0x36));
    inner.update(msg);
    let inner = inner.finalize();
    let mut outer = Sha256::new();
    outer.update(k.map(|b| b ^ 0x5c));
    outer.update(inner);
    outer.finalize().into()
}

/// The password that belongs to `username` under `secret`.
fn rest_password(secret: &str, username: &str) -> String {
    data_encoding::BASE64.encode(&hmac_sha256(secret.as_bytes(), username.as_bytes()))
}

/// A label is what follows the expiry in a username: short, plain characters only.
fn valid_label(l: &str) -> bool {
    !l.is_empty() && l.len() <= 64 && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Mint a credential pair valid for `ttl_secs` from `now`. `label` names the holder (any short
/// alphanumeric string; the server does not interpret it).
pub fn mint_credentials_at(secret: &str, label: &str, ttl_secs: u64, now: u64) -> (String, String) {
    let ttl = ttl_secs.min(MAX_CREDENTIAL_TTL);
    let label = if valid_label(label) { label } else { DEFAULT_TURN_USER };
    let username = format!("{}:{}", now + ttl, label);
    let password = rest_password(secret, &username);
    (username, password)
}

/// [`mint_credentials_at`] for the current time.
pub fn mint_credentials(secret: &str, label: &str, ttl_secs: u64) -> (String, String) {
    mint_credentials_at(secret, label, ttl_secs, unix_now())
}

/// The expiry (unix seconds) a REST username carries, or `None` for any other shape (for example
/// the retired static `haven`).
pub fn credential_expiry(username: &str) -> Option<u64> {
    let (exp, label) = username.split_once(':')?;
    if !valid_label(label) || exp.is_empty() || exp.len() > 12 || !exp.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    exp.parse().ok()
}

/// Client side: may these credentials still be used (with `margin_secs` to spare)? When this is
/// false, fetch the relay's current interface (`turnUser` / `turnPass`) before the next call.
pub fn credentials_usable(username: &str, now: u64, margin_secs: u64) -> bool {
    credential_expiry(username).is_some_and(|e| e > now.saturating_add(margin_secs))
}

/// Config for the optional TURN role.
#[derive(Clone, Debug)]
pub struct TurnConfig {
    /// Master switch.
    pub enabled: bool,
    /// Local UDP bind (default [`DEFAULT_TURN_BIND`]).
    pub bind: String,
    /// IP returned in ALLOCATE responses (what peers use as the relayed address).
    /// Empty → `127.0.0.1` (local-only testing).
    pub public_ip: String,
    /// Long-lived shared secret (password for [`DEFAULT_TURN_USER`]). Required when enabled.
    pub secret: String,
    /// Public TURN URLs to announce, e.g. `turn:host:3478`. Empty = caller fills later.
    pub public_urls: Vec<String>,
}

impl Default for TurnConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            bind: DEFAULT_TURN_BIND.into(),
            public_ip: String::new(),
            secret: String::new(),
            public_urls: Vec::new(),
        }
    }
}

impl TurnConfig {
    pub fn is_enabled(&self) -> bool {
        self.enabled
    }
}

/// Token bucket (tokens refill continuously).
struct Bucket {
    tokens: f64,
    at: std::time::Instant,
}

impl Bucket {
    fn full(burst: f64) -> Self {
        Self { tokens: burst, at: std::time::Instant::now() }
    }

    fn take(&mut self, cost: f64, burst: f64, per_sec: f64) -> bool {
        let now = std::time::Instant::now();
        let dt = now.duration_since(self.at).as_secs_f64();
        self.at = now;
        self.tokens = (self.tokens + dt * per_sec).min(burst);
        if self.tokens >= cost {
            self.tokens -= cost;
            true
        } else {
            false
        }
    }
}

/// Requests per credential and per source that reach the auth check. A real call needs a few dozen
/// (allocate, permissions, channel binds, refreshes); the caps only bound a client in a loop.
const AUTH_USER_BURST: f64 = 120.0;
const AUTH_USER_PER_SEC: f64 = 10.0;
const AUTH_SRC_BURST: f64 = 240.0;
const AUTH_SRC_PER_SEC: f64 = 20.0;
/// Most distinct credentials / sources tracked at once; past it the tables are swept, then reset.
const AUTH_TABLE_MAX: usize = 8192;

#[derive(Default)]
struct AuthLimits {
    by_user: std::collections::HashMap<String, Bucket>,
    by_src: std::collections::HashMap<IpAddr, Bucket>,
}

/// Auth: REST-style time-limited credentials (see the module notes). Stateless apart from the
/// in-memory request limiter, which is never persisted and never logged.
struct RestAuth {
    secret: String,
    limits: Mutex<AuthLimits>,
}

impl RestAuth {
    fn new(secret: &str) -> Self {
        Self { secret: secret.to_string(), limits: Mutex::new(AuthLimits::default()) }
    }

    fn within_limits(&self, username: &str, src: SocketAddr) -> bool {
        let mut g = self.limits.lock().unwrap_or_else(|p| p.into_inner());
        if g.by_user.len() >= AUTH_TABLE_MAX || g.by_src.len() >= AUTH_TABLE_MAX {
            g.by_user.retain(|_, b| b.tokens < AUTH_USER_BURST - 1.0);
            g.by_src.retain(|_, b| b.tokens < AUTH_SRC_BURST - 1.0);
            if g.by_user.len() >= AUTH_TABLE_MAX {
                g.by_user.clear();
            }
            if g.by_src.len() >= AUTH_TABLE_MAX {
                g.by_src.clear();
            }
        }
        let src_ok = g
            .by_src
            .entry(canonical(src.ip()))
            .or_insert_with(|| Bucket::full(AUTH_SRC_BURST))
            .take(1.0, AUTH_SRC_BURST, AUTH_SRC_PER_SEC);
        let user_ok = g
            .by_user
            .entry(username.to_string())
            .or_insert_with(|| Bucket::full(AUTH_USER_BURST))
            .take(1.0, AUTH_USER_BURST, AUTH_USER_PER_SEC);
        src_ok && user_ok
    }

    fn key_at(&self, username: &str, realm: &str, now: u64) -> Option<Vec<u8>> {
        let exp = credential_expiry(username)?;
        if exp <= now || exp > now + MAX_CREDENTIAL_TTL {
            return None;
        }
        Some(generate_auth_key(username, realm, &rest_password(&self.secret, username)))
    }
}

impl AuthHandler for RestAuth {
    fn auth_handle(
        &self,
        username: &str,
        realm: &str,
        src_addr: SocketAddr,
    ) -> std::result::Result<Vec<u8>, TurnError> {
        if username.len() > 96 {
            return Err(TurnError::Other("unauthorized".into()));
        }
        // Shape and expiry first (cheap, and it keeps junk usernames out of the limiter tables).
        let Some(key) = self.key_at(username, realm, unix_now()) else {
            return Err(TurnError::Other("unauthorized".into()));
        };
        if !self.within_limits(username, src_addr) {
            return Err(TurnError::Other("rate limited".into()));
        }
        Ok(key)
    }
}

/// Most relayed allocations alive at once. Each holds a UDP socket and a task; a circle call
/// needs a handful, so this only bounds a credential holder who allocates in a loop.
pub const MAX_ALLOCATIONS: usize = 256;

/// The turn crate honours whatever lifetime a client asks for, so an allocation could be kept
/// alive for years by refreshing it. Every allocation is closed after this long, whatever it asks
/// for (a call longer than this simply re-allocates).
pub const MAX_ALLOCATION_AGE: Duration = Duration::from_secs(12 * 3600);
/// Sustained datagram bytes per second each way for one allocation (16 Mbit/s: an HD call with
/// room to spare), with a burst of twice that. Excess datagrams are dropped like any lost packet.
pub const ALLOCATION_BYTES_PER_SEC: f64 = 2.0 * 1024.0 * 1024.0;
/// Sustained bytes per second the whole TURN role relays (all allocations together).
pub const TOTAL_BYTES_PER_SEC: f64 = 32.0 * 1024.0 * 1024.0;

/// Byte budget for one allocation direction plus the shared total.
struct Shaper {
    own: Mutex<Bucket>,
    total: Arc<Mutex<Bucket>>,
}

impl Shaper {
    fn new(total: Arc<Mutex<Bucket>>) -> Self {
        Self { own: Mutex::new(Bucket::full(ALLOCATION_BYTES_PER_SEC * 2.0)), total }
    }

    fn admit(&self, bytes: usize) -> bool {
        let cost = bytes as f64;
        let own_ok = self
            .own
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .take(cost, ALLOCATION_BYTES_PER_SEC * 2.0, ALLOCATION_BYTES_PER_SEC);
        own_ok
            && self
                .total
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .take(cost, TOTAL_BYTES_PER_SEC * 2.0, TOTAL_BYTES_PER_SEC)
    }
}

/// Which peer addresses an allocation may exchange datagrams with.
///
/// A TURN relay sends from the relay host, so without a policy any credential holder could use
/// it to reach the host's own loopback services or, on a public host, its private network.
/// Never: loopback (unless the relay itself advertises loopback, i.e. a local test), unspecified,
/// link-local, multicast, broadcast. Private / CGNAT / unique-local ranges are refused only when
/// the relay advertises a global address — a LAN-scoped relay exists to reach LAN peers. The
/// advertised address itself is allowed only on ports of this server's own live allocations
/// (two call participants on the same relay), never on the host's other services.
#[derive(Clone)]
struct PeerPolicy {
    public_ip: IpAddr,
    own_ports: Arc<Mutex<HashSet<u16>>>,
}

impl PeerPolicy {
    fn allows(&self, peer: SocketAddr) -> bool {
        let ip = canonical(peer.ip());
        let public = canonical(self.public_ip);
        if public.is_loopback() && ip.is_loopback() {
            return true; // a loopback-advertised relay is a same-machine test rig
        }
        if ip == public {
            return self.own_ports.lock().unwrap_or_else(|p| p.into_inner()).contains(&peer.port());
        }
        if peer.port() == 0 || ip.is_unspecified() || ip.is_multicast() {
            return false;
        }
        if ip.is_loopback() {
            return public.is_loopback();
        }
        match ip {
            IpAddr::V4(v4) => {
                if v4.is_link_local() || v4.is_broadcast() || v4.octets()[0] == 0 {
                    return false;
                }
                let private = v4.is_private() || (v4.octets()[0] == 100 && (v4.octets()[1] & 0xc0) == 64);
                !(private && is_global(public))
            }
            IpAddr::V6(v6) => {
                let seg0 = v6.segments()[0];
                if (seg0 & 0xffc0) == 0xfe80 {
                    return false; // link-local
                }
                let ula = (seg0 & 0xfe00) == 0xfc00;
                !(ula && is_global(public))
            }
        }
    }
}

/// IPv4-mapped IPv6 → IPv4, so a mapped loopback is judged as loopback.
fn canonical(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(IpAddr::V6(v6)),
        v4 => v4,
    }
}

fn is_global(ip: IpAddr) -> bool {
    match canonical(ip) {
        IpAddr::V4(v4) => {
            !(v4.is_private()
                || v4.is_loopback()
                || v4.is_link_local()
                || v4.is_unspecified()
                || (v4.octets()[0] == 100 && (v4.octets()[1] & 0xc0) == 64))
        }
        IpAddr::V6(v6) => {
            let seg0 = v6.segments()[0];
            !(v6.is_loopback() || v6.is_unspecified() || (seg0 & 0xfe00) == 0xfc00 || (seg0 & 0xffc0) == 0xfe80)
        }
    }
}

/// Allocates like [`RelayAddressGeneratorStatic`], but caps live allocations and wraps each relay
/// socket in a [`GuardedConn`] that applies [`PeerPolicy`].
struct GuardedGenerator {
    inner: RelayAddressGeneratorStatic,
    policy: PeerPolicy,
    live: Arc<AtomicUsize>,
    total: Arc<Mutex<Bucket>>,
}

#[async_trait::async_trait]
impl RelayAddressGenerator for GuardedGenerator {
    fn validate(&self) -> std::result::Result<(), TurnError> {
        self.inner.validate()
    }

    fn supports_family(&self, use_ipv4: bool) -> bool {
        self.inner.supports_family(use_ipv4)
    }

    async fn allocate_conn(
        &self,
        use_ipv4: bool,
        requested_port: u16,
    ) -> std::result::Result<(Arc<dyn Conn + Send + Sync>, SocketAddr), TurnError> {
        let slot = AllocSlot::take(&self.live).ok_or_else(|| TurnError::Other("allocation quota reached".into()))?;
        let (conn, relay_addr) = self.inner.allocate_conn(use_ipv4, requested_port).await?;
        let port = conn.local_addr().map(|a| a.port()).unwrap_or(relay_addr.port());
        let guarded = GuardedConn::new(conn, self.policy.clone(), port, slot, self.total.clone());
        Ok((Arc::new(guarded), relay_addr))
    }
}

/// One live-allocation count, released on drop.
struct AllocSlot(Arc<AtomicUsize>);

impl AllocSlot {
    fn take(live: &Arc<AtomicUsize>) -> Option<Self> {
        live.try_update(Ordering::AcqRel, Ordering::Acquire, |n| (n < MAX_ALLOCATIONS).then_some(n + 1))
            .ok()
            .map(|_| AllocSlot(live.clone()))
    }
}

impl Drop for AllocSlot {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

/// A relay socket that silently drops datagrams to or from peers the policy refuses.
struct GuardedConn {
    inner: Arc<dyn Conn + Send + Sync>,
    policy: PeerPolicy,
    port: u16,
    born: Instant,
    max_age: Duration,
    ingress: Shaper,
    egress: Shaper,
    _slot: AllocSlot,
}

impl GuardedConn {
    fn new(
        inner: Arc<dyn Conn + Send + Sync>,
        policy: PeerPolicy,
        port: u16,
        slot: AllocSlot,
        total: Arc<Mutex<Bucket>>,
    ) -> Self {
        policy.own_ports.lock().unwrap_or_else(|p| p.into_inner()).insert(port);
        Self {
            inner,
            policy,
            port,
            born: Instant::now(),
            max_age: MAX_ALLOCATION_AGE,
            ingress: Shaper::new(total.clone()),
            egress: Shaper::new(total),
            _slot: slot,
        }
    }

    fn time_left(&self) -> Duration {
        self.max_age.saturating_sub(self.born.elapsed())
    }
}

impl Drop for GuardedConn {
    fn drop(&mut self) {
        self.policy.own_ports.lock().unwrap_or_else(|p| p.into_inner()).remove(&self.port);
    }
}

#[async_trait::async_trait]
impl Conn for GuardedConn {
    async fn connect(&self, addr: SocketAddr) -> webrtc_util::Result<()> {
        if !self.policy.allows(addr) {
            return Err(webrtc_util::Error::Other("peer address refused".into()));
        }
        self.inner.connect(addr).await
    }

    async fn recv(&self, buf: &mut [u8]) -> webrtc_util::Result<usize> {
        self.inner.recv(buf).await
    }

    async fn recv_from(&self, buf: &mut [u8]) -> webrtc_util::Result<(usize, SocketAddr)> {
        loop {
            let left = self.time_left();
            if left.is_zero() {
                return Err(webrtc_util::Error::Other("allocation expired".into()));
            }
            // An Err here makes the turn crate drop the allocation, which frees its slot.
            let got = tokio::time::timeout(left, self.inner.recv_from(buf))
                .await
                .map_err(|_| webrtc_util::Error::Other("allocation expired".into()))?;
            let (n, from) = got?;
            if self.policy.allows(from) && self.ingress.admit(n) {
                return Ok((n, from));
            }
        }
    }

    async fn send(&self, buf: &[u8]) -> webrtc_util::Result<usize> {
        self.inner.send(buf).await
    }

    async fn send_to(&self, buf: &[u8], target: SocketAddr) -> webrtc_util::Result<usize> {
        if self.time_left().is_zero() || !self.policy.allows(target) || !self.egress.admit(buf.len()) {
            return Ok(buf.len()); // dropped, like any datagram the network loses
        }
        self.inner.send_to(buf, target).await
    }

    fn local_addr(&self) -> webrtc_util::Result<SocketAddr> {
        self.inner.local_addr()
    }

    fn remote_addr(&self) -> Option<SocketAddr> {
        self.inner.remote_addr()
    }

    async fn close(&self) -> webrtc_util::Result<()> {
        self.inner.close().await
    }

    fn as_any(&self) -> &(dyn std::any::Any + Send + Sync) {
        self
    }
}

/// Guard for a running TURN server. Drop stops accepting (tasks exit when the server is dropped).
pub struct TurnServer {
    /// Public TURN URLs clients should put in ICE (`turn:host:port`).
    pub public_urls: Vec<String>,
    /// Local bind actually used.
    pub local_addr: SocketAddr,
    /// Username for ICE: a time-limited REST username minted at start (see [`TurnServer::mint`]).
    pub username: String,
    /// Password for [`Self::username`] (an HMAC; not the relay's secret).
    pub password: String,
    /// IP advertised in allocations.
    pub public_ip: IpAddr,
    secret: String,
    _server: Server,
}

impl TurnServer {
    /// Start embedded TURN when `cfg.enabled`.
    pub async fn spawn(cfg: &TurnConfig) -> Result<Option<Self>> {
        if !cfg.is_enabled() {
            return Ok(None);
        }
        let secret = cfg.secret.trim();
        if secret.is_empty() {
            return Err(anyhow!("turn secret is required when TURN is enabled"));
        }
        let bind: SocketAddr = cfg
            .bind
            .parse()
            .with_context(|| format!("invalid turn bind {}", cfg.bind))?;

        let public_ip_str = cfg.public_ip.trim();
        let public_ip: IpAddr = if public_ip_str.is_empty() {
            IpAddr::from_str("127.0.0.1").unwrap()
        } else {
            IpAddr::from_str(public_ip_str)
                .with_context(|| format!("invalid turn public_ip {public_ip_str}"))?
        };

        let conn = Arc::new(
            tokio::net::UdpSocket::bind(bind)
                .await
                .with_context(|| format!("bind turn UDP {bind}"))?,
        );
        let local_addr = conn.local_addr().unwrap_or(bind);

        let (username, password) = mint_credentials(secret, DEFAULT_TURN_USER, CREDENTIAL_TTL);

        let server = Server::new(ServerConfig {
            conn_configs: vec![ConnConfig {
                conn,
                relay_addr_generator: Box::new(GuardedGenerator {
                    inner: RelayAddressGeneratorStatic {
                        relay_address: public_ip,
                        address: "0.0.0.0".to_owned(),
                        net: Arc::new(Net::new(None)),
                    },
                    policy: PeerPolicy { public_ip, own_ports: Arc::new(Mutex::new(HashSet::new())) },
                    live: Arc::new(AtomicUsize::new(0)),
                    total: Arc::new(Mutex::new(Bucket::full(TOTAL_BYTES_PER_SEC * 2.0))),
                }),
            }],
            realm: DEFAULT_TURN_REALM.to_owned(),
            auth_handler: Arc::new(RestAuth::new(secret)),
            channel_bind_timeout: std::time::Duration::from_secs(0),
            alloc_close_notify: None,
        })
        .await
        .map_err(|e| anyhow!("turn server spawn: {e}"))?;

        let public_urls = if cfg.public_urls.is_empty() {
            // Local default so interface.json is never empty when TURN is up.
            vec![format!("turn:{}:{}", public_ip, local_addr.port())]
        } else {
            cfg.public_urls
                .iter()
                .map(|u| u.trim().to_string())
                .filter(|u| !u.is_empty())
                .collect()
        };

        Ok(Some(Self {
            public_urls,
            local_addr,
            username,
            password,
            public_ip,
            secret: secret.to_string(),
            _server: server,
        }))
    }

    /// Fresh time-limited credentials (username, password) valid for [`CREDENTIAL_TTL`].
    pub fn mint(&self) -> (String, String) {
        mint_credentials(&self.secret, DEFAULT_TURN_USER, CREDENTIAL_TTL)
    }

    /// Local UDP port the TURN listener bound.
    pub fn local_port(&self) -> u16 {
        self.local_addr.port()
    }

    /// Best-effort graceful close.
    pub async fn close(self) -> Result<()> {
        self._server
            .close()
            .await
            .map_err(|e| anyhow!("turn close: {e}"))
    }
}

/// Build a standard TURN URI for ICE (`turn:host:port`).
pub fn turn_url(host: &str, port: u16) -> String {
    let h = host.trim().trim_start_matches('[').trim_end_matches(']');
    format!("turn:{h}:{port}")
}

/// Host component of an `http(s)://…` media/DERP URL, if parseable.
pub fn host_from_http_url(url: &str) -> Option<String> {
    let u = url.trim();
    let rest = u
        .strip_prefix("https://")
        .or_else(|| u.strip_prefix("http://"))?;
    let hostport = rest.split('/').next()?.split('?').next()?;
    // Strip port if present; IPv6 in brackets.
    if let Some(inner) = hostport.strip_prefix('[') {
        let end = inner.find(']')?;
        return Some(inner[..end].to_string());
    }
    let host = hostport.split(':').next()?.trim();
    if host.is_empty() {
        None
    } else {
        Some(host.to_string())
    }
}

/// Suggest TURN announce URLs from media front-door host(s) + LAN IP.
///
/// Skips `trycloudflare.com` hosts (UDP cannot ride free CF quick tunnels).
pub fn suggest_turn_urls(media_urls: &[String], lan_ip: Option<&str>, port: u16) -> Vec<String> {
    let mut out = Vec::new();
    for u in media_urls {
        if let Some(h) = host_from_http_url(u) {
            if h.contains("trycloudflare.com") {
                continue;
            }
            let url = turn_url(&h, port);
            if !out.contains(&url) {
                out.push(url);
            }
        }
    }
    if let Some(ip) = lan_ip {
        let ip = ip.trim();
        if !ip.is_empty() && ip != "127.0.0.1" && ip != "::1" {
            let url = turn_url(ip, port);
            if !out.contains(&url) {
                out.push(url);
            }
        }
    }
    out
}

/// Parse TURN URLs from a frame-19 / interface.json `turn` field (array or single string).
pub fn parse_turn_urls(v: &serde_json::Value) -> Vec<String> {
    match v {
        serde_json::Value::Array(arr) => arr
            .iter()
            .filter_map(|x| x.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| s.starts_with("turn:") || s.starts_with("turns:"))
            .collect(),
        serde_json::Value::String(s) => {
            let t = s.trim();
            if t.starts_with("turn:") || t.starts_with("turns:") {
                vec![t.to_string()]
            } else {
                Vec::new()
            }
        }
        _ => Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The e2e harness mints these in Node (`Scripts/lib/turn-creds.mjs`, same vector) to use the QA TURN
    /// server; a change to the credential format must fail here, not on a screenshare run.
    #[test]
    fn mint_credentials_known_vector() {
        let (user, pass) = mint_credentials_at("s3cret-for-vector", "haven", 3600, 1_000_000_000);
        assert_eq!(user, "1000003600:haven");
        assert_eq!(pass, "P6Qz1RGOJEjVptTeHxtLQSHO0ks0sRovS7aN3bWu7HE=");
    }

    fn policy(public: &str) -> PeerPolicy {
        PeerPolicy { public_ip: public.parse().unwrap(), own_ports: Arc::new(Mutex::new(HashSet::new())) }
    }

    fn sa(s: &str) -> SocketAddr {
        s.parse().unwrap()
    }

    #[test]
    fn public_relay_refuses_internal_peers() {
        let p = policy("203.0.113.7");
        for bad in [
            "127.0.0.1:8674",
            "[::1]:22",
            "[::ffff:127.0.0.1]:80",
            "10.0.0.10:445",
            "192.168.1.1:80",
            "172.16.4.4:53",
            "100.64.0.1:80",
            "169.254.169.254:80",
            "[fe80::1]:80",
            "[fd00::1]:80",
            "0.0.0.0:80",
            "224.0.0.1:5353",
            "255.255.255.255:9",
            "198.51.100.1:0",
            "203.0.113.7:8674", // the relay host's own HTTP port
        ] {
            assert!(!p.allows(sa(bad)), "{bad} must be refused");
        }
        assert!(p.allows(sa("198.51.100.1:50000")));
        assert!(p.allows(sa("[2001:db8::5]:50000")));
    }

    #[test]
    fn own_allocations_on_the_advertised_address_are_reachable() {
        let p = policy("203.0.113.7");
        p.own_ports.lock().unwrap().insert(51000);
        assert!(p.allows(sa("203.0.113.7:51000")));
        assert!(!p.allows(sa("203.0.113.7:51001")));
    }

    #[test]
    fn lan_relay_reaches_lan_peers_but_not_loopback() {
        let p = policy("192.168.1.10");
        assert!(p.allows(sa("192.168.1.20:50000")));
        assert!(p.allows(sa("10.1.2.3:50000")));
        assert!(!p.allows(sa("127.0.0.1:8674")));
        assert!(!p.allows(sa("169.254.1.1:50000")));
    }

    #[test]
    fn loopback_test_relay_allows_loopback() {
        assert!(policy("127.0.0.1").allows(sa("127.0.0.1:50000")));
    }

    #[test]
    fn allocation_slots_are_capped_and_released() {
        let live = Arc::new(AtomicUsize::new(0));
        let slots: Vec<_> = (0..MAX_ALLOCATIONS).map(|_| AllocSlot::take(&live).unwrap()).collect();
        assert!(AllocSlot::take(&live).is_none());
        drop(slots);
        assert_eq!(live.load(Ordering::Acquire), 0);
        assert!(AllocSlot::take(&live).is_some());
    }

    #[test]
    fn rest_credentials_round_trip_and_expire() {
        let auth = RestAuth::new("s3cret");
        let (u, p) = mint_credentials_at("s3cret", "haven", 3600, 1_000_000);
        assert_eq!(credential_expiry(&u), Some(1_003_600));
        let key = auth.key_at(&u, "haven", 1_000_000).expect("fresh credential accepted");
        assert_eq!(key, generate_auth_key(&u, "haven", &p));
        // expired, far-future, wrong shape, and the retired static pair are all refused
        assert!(auth.key_at(&u, "haven", 1_003_600).is_none());
        assert!(auth.key_at(&u, "haven", 1_003_601).is_none());
        let far = format!("{}:haven", 1_000_000 + MAX_CREDENTIAL_TTL + 10);
        assert!(auth.key_at(&far, "haven", 1_000_000).is_none());
        assert!(auth.key_at("haven", "haven", 1_000_000).is_none());
        assert!(auth.key_at("12345:", "haven", 1_000_000).is_none());
        assert!(auth.key_at("-5:haven", "haven", 1_000_000).is_none());
        assert!(credentials_usable(&u, 1_000_000, 600));
        assert!(!credentials_usable(&u, 1_003_500, 600));
        assert!(!credentials_usable("haven", 0, 0));
    }

    #[test]
    fn a_credential_is_bound_to_its_username_and_secret() {
        let (u, p) = mint_credentials_at("a", "haven", 60, 100);
        let (u2, p2) = mint_credentials_at("a", "other", 60, 100);
        let (_, p3) = mint_credentials_at("b", "haven", 60, 100);
        assert_ne!(p, p2);
        assert_ne!(p, p3);
        assert_ne!(u, u2);
        // known HMAC-SHA256 vector (RFC 4231 case 2)
        let mac = hmac_sha256(b"Jefe", b"what do ya want for nothing?");
        assert_eq!(
            data_encoding::HEXLOWER.encode(&mac),
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        );
    }

    #[test]
    fn ttl_is_capped_at_the_maximum() {
        let (u, _) = mint_credentials_at("a", "haven", 10 * MAX_CREDENTIAL_TTL, 0);
        assert_eq!(credential_expiry(&u), Some(MAX_CREDENTIAL_TTL));
    }

    #[test]
    fn a_credential_in_a_loop_is_rate_limited_but_a_call_is_not() {
        let auth = RestAuth::new("s");
        let src = sa("198.51.100.9:4000");
        let (u, _) = mint_credentials("s", "haven", 600);
        // a call's worth of requests passes
        for _ in 0..60 {
            assert!(auth.within_limits(&u, src));
        }
        // a flood does not
        let passed = (0..2000).filter(|_| auth.within_limits(&u, src)).count();
        assert!(passed < 400, "limiter let {passed} of 2000 through");
        // other sources and credentials are unaffected
        let (u2, _) = mint_credentials("s", "other", 600);
        assert!(auth.within_limits(&u2, sa("203.0.113.9:4000")));
    }

    #[test]
    fn limiter_tables_stay_bounded() {
        let auth = RestAuth::new("s");
        for i in 0..(AUTH_TABLE_MAX * 3) {
            let src = SocketAddr::new(IpAddr::V4(std::net::Ipv4Addr::from(0x0a00_0000u32 + i as u32)), 1);
            auth.within_limits(&format!("{i}:x"), src);
        }
        let g = auth.limits.lock().unwrap();
        assert!(g.by_user.len() <= AUTH_TABLE_MAX && g.by_src.len() <= AUTH_TABLE_MAX);
    }

    #[test]
    fn allocation_bandwidth_is_shaped() {
        let total = Arc::new(Mutex::new(Bucket::full(TOTAL_BYTES_PER_SEC * 2.0)));
        let s = Shaper::new(total);
        let chunk = 64 * 1024;
        let mut passed = 0usize;
        for _ in 0..1000 {
            if s.admit(chunk) {
                passed += chunk;
            }
        }
        // burst is 2 s of the sustained rate, plus a hair of refill while the loop runs
        let burst = (ALLOCATION_BYTES_PER_SEC * 2.0) as usize;
        assert!(passed >= burst - chunk && passed <= burst + 4 * chunk, "passed {passed}");
    }

    #[test]
    fn the_total_budget_is_shared_between_allocations() {
        let total = Arc::new(Mutex::new(Bucket::full(1000.0)));
        let a = Shaper::new(total.clone());
        let b = Shaper::new(total);
        assert!(a.admit(900));
        assert!(!b.admit(900), "the shared budget is spent");
    }

    async fn client_for(addr: SocketAddr, user: &str, pass: &str) -> turn::client::Client {
        let sock = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let client = turn::client::Client::new(turn::client::ClientConfig {
            stun_serv_addr: addr.to_string(),
            turn_serv_addr: addr.to_string(),
            username: user.to_string(),
            password: pass.to_string(),
            realm: DEFAULT_TURN_REALM.to_string(),
            software: String::new(),
            rto_in_ms: 200,
            conn: Arc::new(sock),
            vnet: None,
        })
        .await
        .unwrap();
        client.listen().await.unwrap();
        client
    }

    #[tokio::test]
    async fn the_server_accepts_minted_credentials_and_refuses_the_static_pair() {
        let cfg = TurnConfig {
            bind: "127.0.0.1:0".into(),
            secret: "0123456789abcdef".into(),
            ..TurnConfig::default()
        };
        let srv = TurnServer::spawn(&cfg).await.unwrap().unwrap();
        let addr = SocketAddr::new("127.0.0.1".parse().unwrap(), srv.local_port());

        // minted: works
        let (u, p) = srv.mint();
        let ok = client_for(addr, &u, &p).await;
        assert!(ok.allocate().await.is_ok(), "fresh REST credentials must allocate");
        ok.close().await.ok();

        // the old static user + the raw secret: refused
        let old = client_for(addr, "haven", &cfg.secret).await;
        assert!(old.allocate().await.is_err(), "static credentials must no longer work");
        old.close().await.ok();

        // an expired one: refused
        let (eu, ep) = mint_credentials_at(&cfg.secret, "haven", 60, unix_now() - 3600);
        let exp = client_for(addr, &eu, &ep).await;
        assert!(exp.allocate().await.is_err(), "expired credentials must not work");
        exp.close().await.ok();

        // right shape, wrong password: refused
        let (wu, _) = srv.mint();
        let bad = client_for(addr, &wu, "AAAA").await;
        assert!(bad.allocate().await.is_err());
        bad.close().await.ok();
    }

    #[tokio::test]
    async fn an_allocation_is_closed_after_its_maximum_age_whatever_it_refreshes() {
        let sock = Arc::new(tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap());
        let live = Arc::new(AtomicUsize::new(0));
        let slot = AllocSlot::take(&live).unwrap();
        let total = Arc::new(Mutex::new(Bucket::full(TOTAL_BYTES_PER_SEC)));
        let mut g = GuardedConn::new(sock, policy("127.0.0.1"), 1, slot, total);
        g.max_age = Duration::from_millis(80);
        let mut buf = [0u8; 16];
        let r = tokio::time::timeout(Duration::from_secs(5), g.recv_from(&mut buf)).await.expect("must not hang");
        assert!(r.is_err(), "an aged-out allocation stops receiving, which makes the server drop it");
        // and it no longer sends either
        let n = g.send_to(b"x", "127.0.0.1:9".parse().unwrap()).await.unwrap();
        assert_eq!(n, 1);
        drop(g);
        assert_eq!(live.load(Ordering::Acquire), 0, "the slot is released");
    }

    #[test]
    fn turn_url_formats() {
        assert_eq!(turn_url("relay.example.com", 3478), "turn:relay.example.com:3478");
        assert_eq!(turn_url("10.0.0.5", 3478), "turn:10.0.0.5:3478");
    }

    #[test]
    fn host_from_http_url_parses() {
        assert_eq!(
            host_from_http_url("https://relay.example.com/path"),
            Some("relay.example.com".into())
        );
        assert_eq!(
            host_from_http_url("https://relay.example.com:8443/"),
            Some("relay.example.com".into())
        );
        assert_eq!(host_from_http_url("not-a-url"), None);
    }

    #[test]
    fn suggest_skips_trycloudflare() {
        let urls = suggest_turn_urls(
            &[
                "https://abc.trycloudflare.com".into(),
                "https://relay.example.com".into(),
            ],
            Some("192.168.1.10"),
            3478,
        );
        assert!(urls.iter().any(|u| u.contains("relay.example.com")));
        assert!(urls.iter().any(|u| u.contains("192.168.1.10")));
        assert!(!urls.iter().any(|u| u.contains("trycloudflare")));
    }

    #[test]
    fn parse_turn_urls_array_and_string() {
        let a = serde_json::json!(["turn:h:3478", "http://nope", "turns:h:5349"]);
        assert_eq!(
            parse_turn_urls(&a),
            vec!["turn:h:3478".to_string(), "turns:h:5349".to_string()]
        );
        let s = serde_json::json!("turn:only:3478");
        assert_eq!(parse_turn_urls(&s), vec!["turn:only:3478".to_string()]);
    }
}

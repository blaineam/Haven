//! Embedded **TURN** role for circle WebRTC ICE (Haven fabric).
//!
//! When a circle hosts a Haven relay/fabric, peers prefer **circle TURN** for cross-NAT
//! calls instead of STUN-only ICE. This is a separate UDP socket from iroh —
//! **not** a second `Endpoint` under the host's node key (same-key scar).
//!
//! ## Auth
//!
//! Long-lived shared secret (random hex, persisted like `http_token`). Clients use fixed
//! username [`DEFAULT_TURN_USER`] (`haven`) and that secret as the password. Credentials
//! travel only inside the sealed frame-19 announce / interface.json paste.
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

/// Auth: single static user + long-lived shared secret (password).
struct StaticAuth {
    username: String,
    key: Vec<u8>,
}

impl AuthHandler for StaticAuth {
    fn auth_handle(
        &self,
        username: &str,
        _realm: &str,
        _src_addr: SocketAddr,
    ) -> std::result::Result<Vec<u8>, TurnError> {
        if username == self.username {
            Ok(self.key.clone())
        } else {
            Err(TurnError::Other("unauthorized".into()))
        }
    }
}

/// Most relayed allocations alive at once. Each holds a UDP socket and a task; a circle call
/// needs a handful, so this only bounds a credential holder who allocates in a loop.
pub const MAX_ALLOCATIONS: usize = 256;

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
        let guarded = GuardedConn::new(conn, self.policy.clone(), port, slot);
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
    _slot: AllocSlot,
}

impl GuardedConn {
    fn new(inner: Arc<dyn Conn + Send + Sync>, policy: PeerPolicy, port: u16, slot: AllocSlot) -> Self {
        policy.own_ports.lock().unwrap_or_else(|p| p.into_inner()).insert(port);
        Self { inner, policy, port, _slot: slot }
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
            let (n, from) = self.inner.recv_from(buf).await?;
            if self.policy.allows(from) {
                return Ok((n, from));
            }
        }
    }

    async fn send(&self, buf: &[u8]) -> webrtc_util::Result<usize> {
        self.inner.send(buf).await
    }

    async fn send_to(&self, buf: &[u8], target: SocketAddr) -> webrtc_util::Result<usize> {
        if !self.policy.allows(target) {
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
    /// Username for ICE (`haven`).
    pub username: String,
    /// Password = long-lived secret.
    pub password: String,
    /// IP advertised in allocations.
    pub public_ip: IpAddr,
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

        let username = DEFAULT_TURN_USER.to_string();
        let key = generate_auth_key(&username, DEFAULT_TURN_REALM, secret);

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
                }),
            }],
            realm: DEFAULT_TURN_REALM.to_owned(),
            auth_handler: Arc::new(StaticAuth {
                username: username.clone(),
                key,
            }),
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
            password: secret.to_string(),
            public_ip,
            _server: server,
        }))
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

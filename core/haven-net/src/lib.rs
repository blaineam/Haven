//! Haven networking — an iroh-backed P2P node that carries opaque payloads (in
//! practice, `haven_p2p::social::SealedEnvelope` bytes) between peers over QUIC.
//!
//! Connections are **kept alive and reused bidirectionally**: each message is a uni
//! stream on a cached connection keyed by the remote's node id. Whoever can reach the
//! other dials once; both then send over that same connection. This is what lets
//! delivery flow both ways even when one peer is behind a NAT that can't be dialed
//! directly. The bytes on the wire are already end-to-end encrypted by `haven-p2p`.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{anyhow, Result};
use data_encoding::BASE32_NOPAD;
use iroh::{
    endpoint::{Connection, Endpoint},
    EndpointAddr, EndpointId, SecretKey,
};

pub mod blobstore;
pub mod origin;
mod dircache;
mod birthtime;
pub mod cfquicktunnel;
pub mod derp;
pub mod accountdiscovery;
pub mod discovery;
pub mod endpoint_builder;
pub mod httprelay;
pub mod livedelivery;
pub mod path_router;
pub mod relay;
pub mod s3tunnel;
pub mod statuspage;
pub mod members;
pub mod turn;
pub mod webbundle;
pub mod webbundle_dir;
pub mod ws_hairpin;

pub use derp::{DerpConfig, DerpServer, DEFAULT_DERP_BIND};
pub use endpoint_builder::{
    active_derp_urls, apply_book_to_policy, apply_derp_urls, derp_urls_from_book, endpoint_policy,
    haven_endpoint_builder, haven_fabric_active, merge_derp_urls, set_endpoint_policy,
    EndpointPolicy,
};
pub use path_router::{
    classify_path, PathRouter, PathRouterConfig, RouteKind, DEFAULT_PATH_ROUTER_BIND,
};
pub use webbundle::WebBundle;
pub use ws_hairpin::HairpinHub;
pub use turn::{
    credential_expiry, credentials_usable, host_from_http_url, mint_credentials, parse_turn_urls, suggest_turn_urls,
    turn_url, TurnConfig, TurnServer, CREDENTIAL_REFRESH, CREDENTIAL_TTL,
    DEFAULT_TURN_BIND, DEFAULT_TURN_REALM, DEFAULT_TURN_USER,
};

const ALPN: &[u8] = b"haven/social/0";
const MAX_PAYLOAD: usize = 256 * 1024 * 1024;
/// Routing-header room on top of [`relay::MAX_RELAY_PAYLOAD`] for a pure forwarder's read cap:
/// up to 32 destinations of 32 bytes plus fixed fields, rounded up generously.
const RELAY_HEADER_ALLOWANCE: usize = 64 * 1024;

/// Called for each inbound payload (sealed envelope / protocol frame bytes).
/// Inbound frame callback: `(sender_node_id, payload)`. The sender id is the AUTHENTICATED iroh
/// endpoint id of the connection the frame arrived on (proof of key possession at the transport
/// layer) — all-zeros when the origin isn't a direct peer connection (e.g. a relay-delivered
/// routing frame, where the immediate peer is the forwarder, not the author).
pub type InboundHandler = Arc<dyn Fn([u8; 32], Vec<u8>) + Send + Sync>;

type Conns = Arc<Mutex<HashMap<EndpointId, Connection>>>;

/// Lock that tolerates poisoning (a panic in one task must not cascade-abort others).
fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

trait IntoAnyhow<T> {
    fn ah(self) -> Result<T>;
}
impl<T, E: std::fmt::Debug> IntoAnyhow<T> for std::result::Result<T, E> {
    fn ah(self) -> Result<T> {
        self.map_err(|e| anyhow!("{e:?}"))
    }
}

/// Optional in-process relay (blob mailbox) attached to THIS node's endpoint. Hosting a relay used to
/// spin up a SECOND iroh node in the same process, which made iroh's per-remote path manager churn
/// unboundedly (tens-of-GB leak). Now ONE endpoint serves both the social ALPN and the blob ALPN.
/// Deliberately NOT `Clone`: `http` owns the HTTP interface's listener, and every extra owner is a
/// "stopped" relay that keeps serving (see `accept_loop`). Copy out the fields you need instead.
struct RelayCfg {
    root: std::path::PathBuf,
    auth: Arc<Mutex<blobstore::RelayAuth>>,
    /// Plain-HTTP interface to the same store — the default cross-NAT media transport
    /// (the iroh blob ALPN drops datagrams over pure-relay cross-NAT paths).
    http: Option<Arc<httprelay::HttpRelay>>,
    /// Operator-chosen retention. Defaults to today's behavior (30d mailbox TTL, media
    /// never deleted) — app-embedded relays never set it, so they change nothing.
    retention: blobstore::Retention,
    /// Liveness token for THIS attachment's GC thread. The thread holds only a `Weak` to it, so it
    /// exits as soon as this config is dropped (disable) or replaced (disable → re-enable inside one
    /// tick, which the app's fabric rebind does). Before, the thread only checked "is SOME relay
    /// configured", so every detach/reattach inside a minute left the old thread running alongside
    /// the new one — N rebinds, N concurrent full-store sweeps.
    gc_token: Arc<()>,
}

/// Per-peer dial backoff after failed connects. Without it the app's 20s sync loop re-dials every
/// unreachable id (a friend's pre-multidevice ACCOUNT id resolves to NO node — kept in the dial set
/// by design; offline devices; stale relay entries) forever, keeping ~10 doomed handshakes in flight
/// at all times. That constant path churn floods our own home-relay connection so badly that INBOUND
/// relay-path handshakes never complete (proven: a quiet scratch node accepts relay dials in ~200ms
/// while the churning app times out every dial at 30s), on top of the CPU/battery/warn-spam cost.
///
/// Field log (iPhone 17 Pro Max, app open ~5–14 min): single UDP4 flows of ~350k rx + ~339k tx
/// packets (~0.5 GB) and thermal HIGH_TEMP_ACTIVE / multi-% battery burn — same family as the
/// historical path-discovery / home-relay-flap leak. Backoff must outlast the app sync tick.
struct DialGate {
    fails: u32,
    until: std::time::Instant,
}

/// Cooldown after `fails` consecutive dial failures / short-lived flaps.
///
/// Mobile starts higher and caps longer so a 20–30s sync fan-out cannot re-arm doomed dials as
/// soon as a short floor expires (UDP path-probe storm). Desktop is still exponential but a bit
/// snappier for interactive "friend came online" recovery.
fn dial_backoff_secs(fails: u32) -> u64 {
    let f = fails.max(1);
    #[cfg(any(target_os = "ios", target_os = "android"))]
    {
        // 2m, 4m, 8m, 16m, 30m…
        (120u64 << (f.min(5) - 1)).min(1_800)
    }
    #[cfg(not(any(target_os = "ios", target_os = "android")))]
    {
        // 60s, 2m, 4m, 8m, 15m…
        (60u64 << (f.min(5) - 1)).min(900)
    }
}

/// Record a dial failure / short-lived flap on `id` (shared by connect-err and read_loop).
fn strike_dial_gate(gate: &mut HashMap<EndpointId, DialGate>, id: EndpointId) {
    let g = gate.entry(id).or_insert(DialGate {
        fails: 0,
        until: std::time::Instant::now(),
    });
    g.fails = g.fails.saturating_add(1);
    g.until = std::time::Instant::now() + std::time::Duration::from_secs(dial_backoff_secs(g.fails));
    if gate.len() > 512 {
        let now = std::time::Instant::now();
        gate.retain(|_, g| g.until > now);
    }
}

/// How long a peer may acknowledge nothing at all before a sent frame's connection counts as dead.
const SEND_SILENCE: std::time::Duration = std::time::Duration::from_secs(20);
/// The longest one queued frame is waited for, however alive the connection looks.
const SEND_ACK_MAX: std::time::Duration = std::time::Duration::from_secs(15 * 60);

/// Run `fut` for as long as the peer keeps acknowledging what we send on `conn`. `None` once it has
/// acknowledged nothing for `silence`, or `cap` has passed.
///
/// The acknowledgements are the only honest progress signal for outbound data: QUIC accepts whole
/// megabytes into its send buffer at once, and on a one-way-dead path the peer's own keep-alives
/// still arrive (they carry no acknowledgement of ours).
pub(crate) async fn while_acked<F: std::future::Future>(
    conn: &Connection,
    silence: std::time::Duration,
    cap: std::time::Duration,
    fut: F,
) -> Option<F::Output> {
    let acks = || {
        let rx = conn.stats().frame_rx;
        rx.acks + rx.path_acks
    };
    let start = tokio::time::Instant::now();
    let (mut seen, mut moved) = (acks(), start);
    let mut tick = tokio::time::interval(std::time::Duration::from_secs(1));
    tokio::pin!(fut);
    loop {
        tokio::select! {
            out = &mut fut => return Some(out),
            _ = tick.tick() => {
                let now = acks();
                if now != seen {
                    (seen, moved) = (now, tokio::time::Instant::now());
                }
                if moved.elapsed() >= silence || start.elapsed() >= cap {
                    return None;
                }
            }
        }
    }
}

/// A peer-to-peer node.
pub struct Node {
    endpoint: Endpoint,
    conns: Conns,
    handler: InboundHandler,
    relay: Arc<Mutex<Option<RelayCfg>>>,
    /// Serializes [`Self::relay_serve_http`]: the check for an existing interface and the bind that
    /// creates one must be ONE step, or two concurrent starts (the Mac host's start + its fabric
    /// reattach) both find none, the loser's fixed-port bind fails, and it falls back to an
    /// EPHEMERAL port — moving the relay's URL out from under every member.
    serve_http_lock: Arc<tokio::sync::Mutex<()>>,
    dial_gate: Arc<Mutex<HashMap<EndpointId, DialGate>>>,
    /// Single-flight per-peer dial locks (see `conn_for`). The gate alone can't stop a burst:
    /// it's checked BEFORE `endpoint.connect` and only updated when a dial FINISHES — a dead id
    /// takes ~30s to time out, so every send queued in that window sailed through the check and
    /// opened its own doomed `Connecting`. A busy sync cycle fans out dozens of concurrent sends
    /// per peer (device-id expansion), so one offline device meant an unbounded pile of parallel
    /// handshakes, each churning iroh's per-peer path actor (`open_path_on_all_conns`) — the
    /// tens-of-GB / watchdog-panic leak in build 174.
    dialing: Arc<Mutex<HashMap<EndpointId, Arc<tokio::sync::Mutex<()>>>>>,
    /// Dials actually handed to `endpoint.connect` (diagnostics + the single-flight unit test).
    dial_attempts: Arc<std::sync::atomic::AtomicU64>,
    /// One long-lived blob client per relay peer, so a mesh tick REUSES its connection.
    ///
    /// `relay_sync_from` used to build a fresh client every ~20s tick and application-close it at the
    /// end. Each cycle therefore started cold on the DERP relay path, did its LIST/pull, and was torn
    /// down before iroh could promote it to a direct path — so blob traffic never left the relay path
    /// (observed in a field trace: 4,387 relayed blob paths, ZERO direct, and 1,453 paths Established
    /// then immediately Abandoned with ApplicationClosed). The blob ALPN drops datagrams on a pure-relay
    /// cross-NAT route, so every put and get then timed out — a 500-byte device roster failing exactly
    /// like a 297 MB video — while `haven/social`, whose connections are long-lived and DO punch
    /// through, kept working. That asymmetry (messages arrive, media never does) is the symptom.
    ///
    /// Keeping the client alive lets the connection live long enough to hole-punch, which is the entire
    /// point of the NAT traversal this project is built on — no public endpoint, no port-forward.
    blob_clients: Arc<tokio::sync::Mutex<HashMap<EndpointId, Arc<crate::blobstore::BlobClient>>>>,
    /// Largest social-ALPN message this node reads off one stream. A member reads up to
    /// [`MAX_PAYLOAD`]; a pure forwarding relay lowers it to what it would ever forward, so a
    /// stranger can no longer make it buffer hundreds of MiB per stream.
    max_inbound: Arc<std::sync::atomic::AtomicUsize>,
    // This node's key — also the in-process relay's identity (one shared node). Held so the
    // endpoint and the relay provably share one identity; read by neither today.
    #[allow(dead_code)]
    secret: [u8; 32],
}

impl Node {
    /// Bind a node using the owning identity's Ed25519 key (so `node_id_hex()` equals
    /// that identity's `node_id_bytes`), with the n0 preset: free public discovery +
    /// relays. Starts an accept loop that keeps each inbound connection alive.
    pub async fn spawn(secret: [u8; 32], handler: InboundHandler) -> Result<Self> {
        // Bind ONE endpoint for BOTH protocols — social messaging and the blob relay mailbox — so an
        // in-process relay never needs a second iroh node (the source of the path-churn leak).
        // ENABLE QUIC MULTIPATH. iroh defaults it OFF, but iroh's own DERP+hole-punch path manager ASSUMES
        // it's on: when a connection has a working relay path and iroh tries to add a direct path, multipath
        // isn't negotiated → `MultipathNotNegotiated` → it drops the outbound datagrams instead of using the
        // relay path. That made every cross-network relay GET 30s-time-out (proven by iroh trace) even though
        // the DERP relay was forwarding both ways. Enabling multipath (min 13) lets path negotiation succeed
        // so the blob request actually goes out. Both peers must enable it — they do, via this one spawn path.
        // Stock iroh transport: the IP/UDP transport is ENABLED, so peers on the same LAN connect
        // DIRECTLY (fast, no cloud round-trip), and iroh's default path selector prefers the
        // lowest-RTT path (the direct LAN one when it exists), falling back to the DERP relay only
        // when no direct path can form. We previously forced relay-only (`clear_ip_transports` +
        // a relay-pinning PathSelector) to dodge the noq/iroh multipath datagram-drop between two
        // devices on ISOLATED subnets — but that also disabled direct LAN for EVERY pair, so two
        // phones on the same wifi still bounced through a DERP relay in the cloud (and Android↔iOS,
        // which can't use Apple's Multipeer LAN mesh, had NO local path at all). Media no longer
        // rides this path (it uses the relay HTTP / S3 transports), so cross-NAT reliability no
        // longer depends on suppressing direct paths — keep them, and let the LAN be the LAN.
        // Multipath stays on (min 13) so a connection can hold a relay + a direct path at once.
        // All transport policy (n0 vs circle DERP map, multipath) goes through one chokepoint —
        // see `endpoint_builder`. Do not call `Endpoint::builder(N0)` directly here.
        let endpoint = haven_endpoint_builder()
            .secret_key(SecretKey::from_bytes(&secret))
            .alpns(vec![ALPN.to_vec(), blobstore::BLOB_ALPN.to_vec()])
            .bind()
            .await
            .ah()?;
        let conns: Conns = Arc::new(Mutex::new(HashMap::new()));
        let relay: Arc<Mutex<Option<RelayCfg>>> = Arc::new(Mutex::new(None));
        let ep = endpoint.clone();
        let c = conns.clone();
        let h = handler.clone();
        let r = relay.clone();
        let max_inbound = Arc::new(std::sync::atomic::AtomicUsize::new(MAX_PAYLOAD));
        let mi = max_inbound.clone();
        tokio::spawn(async move { accept_loop(ep, c, h, r, mi).await });
        Ok(Self {
            max_inbound,
            endpoint,
            conns,
            handler,
            relay,
            serve_http_lock: Arc::new(tokio::sync::Mutex::new(())),
            dial_gate: Arc::new(Mutex::new(HashMap::new())),
            dialing: Arc::new(Mutex::new(HashMap::new())),
            dial_attempts: Arc::new(std::sync::atomic::AtomicU64::new(0)),
            blob_clients: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
            secret,
        })
    }

    /// This node's id (== the owning identity's `node_id_bytes`), as hex.
    pub fn node_id_hex(&self) -> String {
        hex(self.endpoint.id().as_bytes())
    }

    /// A relay/blob client that dials `node_hex` over THIS node's LONG-LIVED, DERP-established endpoint,
    /// instead of `BlobClient::connect` binding a fresh endpoint per fetch (which cold-starts DERP every
    /// time → cross-network relay GETs time out while warm messaging works). Reuses the same endpoint that
    /// keeps the "Connected · Relay" path alive, so media fetches ride the established relay path.
    pub fn blob_client(&self, node_hex: &str) -> Result<crate::blobstore::BlobClient> {
        let bytes = decode_hex32(node_hex)?;
        let id = EndpointId::from_bytes(&bytes).map_err(|e| anyhow!("{e:?}"))?;
        crate::blobstore::BlobClient::over_endpoint(self.endpoint.clone(), self.dial_addr(id))
    }

    /// The LONG-LIVED blob client for `node_hex`, created once and reused.
    ///
    /// Every caller must come through here rather than `blob_client`, which mints a fresh client (and
    /// therefore a fresh, cold connection) each time. A blob connection that is rebuilt keeps starting
    /// on the DERP relay path and is torn down before iroh can promote it to a direct one — and the
    /// blob ALPN drops its datagrams on a pure-relay cross-NAT route, so the mailbox simply does not
    /// work between networks. Reuse is what lets the connection survive long enough to hole-punch.
    ///
    /// Bounded at 32: a relay mesh is a handful of peers, so the cap exists only so a pathological
    /// peer set cannot grow this without limit. Eviction drops the entry (and the last reference to
    /// its connection) rather than closing anything that might be mid-use.
    pub async fn blob_client_cached(&self, node_hex: &str) -> Result<Arc<crate::blobstore::BlobClient>> {
        let bytes = decode_hex32(node_hex)?;
        let id = EndpointId::from_bytes(&bytes).map_err(|e| anyhow!("{e:?}"))?;
        let mut cache = self.blob_clients.lock().await;
        if let Some(c) = cache.get(&id) {
            return Ok(c.clone());
        }
        const MAX_BLOB_CLIENTS: usize = 32;
        if cache.len() >= MAX_BLOB_CLIENTS {
            if let Some(k) = cache.keys().next().copied() {
                cache.remove(&k);
            }
        }
        let c = Arc::new(crate::blobstore::BlobClient::over_endpoint(
            self.endpoint.clone(),
            self.dial_addr(id),
        )?);
        cache.insert(id, c.clone());
        Ok(c)
    }

    /// Diagnostic-only: a blob client that dials `node_hex` at an explicit `ip:port` direct
    /// address (no relay, no discovery) — used to bisect identity vs routing failures.
    pub fn blob_client_direct(&self, node_hex: &str, direct: &str) -> Result<crate::blobstore::BlobClient> {
        let bytes = decode_hex32(node_hex)?;
        let id = EndpointId::from_bytes(&bytes).map_err(|e| anyhow!("{e:?}"))?;
        let sock: std::net::SocketAddr = direct.parse().map_err(|e| anyhow!("bad DIAG_DIRECT: {e}"))?;
        let addr = EndpointAddr::new(id).with_ip_addr(sock);
        crate::blobstore::BlobClient::over_endpoint(self.endpoint.clone(), addr)
    }

    /// Build a dial address for `id` that includes OUR home relay, so the outbound connection can use the
    /// DERP relay path immediately. Without it iroh starts the connect with relay_url=None and only tries
    /// direct hole-punch candidates — which ALL fail when two peers are behind ONE NAT on isolated subnets
    /// (same public IP won't hairpin; cross-subnet LAN is blocked) → a 30s TimedOut instead of relaying.
    /// n0 relays forward between each other, so our home relay reaches the peer even if theirs differs.
    fn dial_addr(&self, id: EndpointId) -> EndpointAddr {
        use iroh::Watcher as _;
        let mut addr = EndpointAddr::new(id);
        if let Some(s) = self.endpoint.home_relay_status().get().first() {
            addr = addr.with_relay_url(s.url().clone());
        }
        addr
    }

    /// Is this node's iroh endpoint open and bound to at least one local socket? (Liveness probe
    /// for the headless relay's health check — no network traffic.)
    pub fn endpoint_bound(&self) -> bool {
        !self.endpoint.is_closed() && !self.endpoint.bound_sockets().is_empty()
    }

    /// Our current home relay URL (the DERP relay we're registered on), if established. Peers can be told
    /// this so they seed their own address book and never depend on pkarr/DNS resolving us.
    pub fn home_relay_url(&self) -> Option<String> {
        use iroh::Watcher as _;
        self.endpoint
            .home_relay_status()
            .get()
            .first()
            .map(|s| s.url().to_string())
    }


    // ---- In-process relay (blob mailbox) on THIS node's endpoint (no second iroh node) ----

    /// Start hosting the circle relay/mailbox in-process, rooted at `root`. Idempotent. The relay is
    /// served on this node's existing endpoint under the blob ALPN, so its node id == this node's id.
    /// Default retention — 30d mailbox TTL, media never deleted — i.e. exactly the pre-retention
    /// behavior; every app-embedded relay (FFI RelayHost) comes through here unchanged.
    pub fn enable_relay(&self, root: std::path::PathBuf) {
        self.enable_relay_with_retention(root, blobstore::Retention::default());
    }

    /// [`Self::enable_relay`] with an OPERATOR-chosen [`blobstore::Retention`] (the headless
    /// `haven-relay` binary's `--mailbox-ttl-days` / `--media-max-age-days` / `--media-max-bytes`).
    pub fn enable_relay_with_retention(&self, root: std::path::PathBuf, retention: blobstore::Retention) {
        let mut g = lock(&self.relay);
        if g.is_none() {
            let mut auth = blobstore::RelayAuth::default();
            // TOUCH / HAS must not revive a mailbox entry this relay's GC already considers dead.
            auth.set_mailbox_ttl(Some(blobstore::MailboxExpiry {
                ttl: retention.mailbox_ttl,
                grace: retention.gc_grace,
            }));
            let gc_token = Arc::new(());
            *g = Some(RelayCfg {
                root: root.clone(),
                auth: Arc::new(Mutex::new(auth)),
                http: None,
                retention,
                gc_token: gc_token.clone(),
            });
            // The packet relay (DERP) and the call hairpin serve the same people the mailbox does.
            if let Some(cfg) = g.as_ref() {
                let auth = cfg.auth.clone();
                let me = self.node_id_hex();
                members::set_global(Some(Arc::new(move |peer: &str| {
                    let peer = peer.to_lowercase();
                    if peer == me {
                        return true;
                    }
                    let a = lock(&auth);
                    a.is_known(&peer) || a.is_sibling(&peer)
                })));
            }
            // Replay the circles paired members taught this relay BEFORE any link grant is applied,
            // so a relay whose link grants nothing (or whose operator never re-pastes) still serves
            // everything it learned last run. `relay_authorize` re-merges after each link grant.
            // Device rosters likewise: the self-sync owner gate (`haven/self/…`) never required a
            // circle, so a relay that is never `relay_authorize`d must still re-authorize every
            // account's verified device fleet from disk — not answer 403 until each device heals.
            if let Some(cfg) = g.as_ref() {
                blobstore::rehydrate_learned_grants(&root, &cfg.auth);
                blobstore::rehydrate_device_rosters(&root, &cfg.auth);
            }
            // Stamp the GC-enabled marker(s) now so the 48h first-enable grace clock starts — cheap
            // (a stat or two; the mailbox emptiness probe only runs while the marker is missing).
            blobstore::plant_gc_markers(&root, &retention, retention.gc_grace);
            // The first full sweep runs on the GC thread, NEVER inline here. `enable_relay` is
            // reached synchronously from `RelayServerHandle.attach*`, which the app calls on its
            // MAIN thread (RelayHost start / reattach after every fabric rebind). Inline, a full
            // sweep stat()s every file of the store (the media pass walks it three times): on a Mac
            // hosting a 13 GB library that pinned the main thread for seconds per rebind, and a
            // stream of rebinds (DERP set churn while ingesting a backlog of relay announces) kept it
            // pinned — Haven 2.0.0 (629) at 150% CPU with a beachballing UI.
            //
            // Hourly GC for the in-process store. A plain thread (not a tokio task):
            // `RelayServerHandle.attach` calls this from outside any async runtime on the app
            // platforms. Wakes every minute (or every `gc_interval`, when a DEBUG relay under the
            // e2e harness shortened it) so it exits promptly once the relay is disabled.
            let tick = retention
                .gc_interval
                .clamp(std::time::Duration::from_secs(1), std::time::Duration::from_secs(60));
            let holder = Arc::downgrade(&self.relay);
            let alive = Arc::downgrade(&gc_token);
            drop(gc_token);
            std::thread::spawn(move || {
                // Current config for THIS attachment, or None once it was disabled / replaced.
                let current = || -> Option<(std::path::PathBuf, blobstore::Retention)> {
                    let relay = holder.upgrade()?;
                    let g = lock(&relay);
                    let c = g.as_ref()?;
                    // Identity, not "some relay is configured": a re-enable installs a NEW token. The
                    // Weak keeps our token's allocation alive, so its address can't be reused.
                    std::ptr::eq(alive.as_ptr(), Arc::as_ptr(&c.gc_token))
                        .then(|| (c.root.clone(), c.retention))
                };
                // Deferred first-enable sweep (see above) — silent like the old inline one, except
                // for control-plane cleanup (the one-time shrink of a store that predates it).
                let Some((root, retention)) = current() else { return };
                let first = blobstore::gc_sweep_with(&root, &retention, retention.gc_grace);
                if first.control_deleted > 0 {
                    println!(
                        "▸ mailbox sweep: {} superseded relay announces / stale call frames removed ({} freed).",
                        first.control_deleted,
                        blobstore::fmt_bytes(first.control_bytes_freed),
                    );
                }
                let mut slept = std::time::Duration::ZERO;
                loop {
                    std::thread::sleep(tick);
                    slept += tick;
                    let Some((root, retention)) = current() else { return };
                    if slept >= retention.gc_interval {
                        slept = std::time::Duration::ZERO;
                        let stats = blobstore::gc_sweep_with(&root, &retention, retention.gc_grace);
                        if stats.control_deleted > 0 {
                            println!(
                                "▸ mailbox sweep: {} superseded relay announces / stale call frames removed ({} freed).",
                                stats.control_deleted,
                                blobstore::fmt_bytes(stats.control_bytes_freed),
                            );
                        }
                        // Operator visibility, but ONLY when a media limit is configured —
                        // default (app-embedded) relays keep the existing no-output posture.
                        if retention.media_limited() {
                            println!(
                                "▸ retention sweep: {} media aged out, {} evicted for size, {} freed \
                                 ({} mailbox pruned) — media store now {}.",
                                stats.media_deleted_age,
                                stats.media_deleted_size,
                                blobstore::fmt_bytes(stats.media_bytes_freed),
                                stats.mailbox_deleted,
                                blobstore::fmt_bytes(stats.media_bytes_total),
                            );
                        }
                    }
                }
            });
        }
    }
    /// Stop hosting (drop the relay attachment — also stops the HTTP interface if serving).
    pub fn disable_relay(&self) {
        *lock(&self.relay) = None;
    }

    /// Serve the hosted relay's store over plain HTTP on `bind` (see [`httprelay`]) — the default
    /// cross-NAT media transport. `token` is the shared relay secret clients fold into each request
    /// signature (distributed to circle members inside the sealed relay announce). Returns the bound
    /// port. Idempotent while already serving (returns the existing port). Errors if no relay is
    /// hosted here.
    pub async fn relay_serve_http(&self, bind: &str, token: &str) -> Result<u16> {
        // Single-flight: a second caller waits for the first bind, then finds it and returns its
        // port (see `serve_http_lock`).
        let _serving = self.serve_http_lock.lock().await;
        let (root, auth) = {
            let g = lock(&self.relay);
            let Some(cfg) = g.as_ref() else { return Err(anyhow!("relay not hosted")) };
            if let Some(h) = cfg.http.as_ref() {
                return Ok(h.port());
            }
            // The HTTP transport shares the iroh path's membership map — one relay, one policy,
            // whichever port a member arrives on (audit F2).
            (cfg.root.clone(), cfg.auth.clone())
        };
        let server = httprelay::serve(root, bind, token.to_string(), auth).await?;
        let port = server.port();
        if let Some(cfg) = lock(&self.relay).as_mut() {
            cfg.http = Some(Arc::new(server));
        }
        Ok(port)
    }
    pub fn relay_enabled(&self) -> bool {
        lock(&self.relay).is_some()
    }
    /// Authorize a circle's mailbox to exactly `members` + sibling `relays` (membership enforcement).
    pub fn relay_authorize(&self, circle_id: &str, members: Vec<String>, relays: Vec<String>) {
        if let Some(cfg) = lock(&self.relay).as_ref() {
            lock(&cfg.auth).authorize(circle_id, members, relays);
            // authorize() sets the member set fresh (account ids only). Re-expand to the accounts'
            // DEVICE ids from any device rosters already stored on this relay, so a headless relay
            // that (re)authorizes circles on startup doesn't drop device authorization until the apps
            // re-publish. Signature-verified inside; safe to call on every authorize.
            // MERGE, never replace: `authorize()` sets this circle's member set to exactly what the
            // operator's LINK says, so any circle (or extra member) this relay LEARNED from a paired
            // member — see `RelayAuth::learn` — would silently vanish on every startup and every
            // reconfigure if it were not re-unioned right here. A relay that forgets what it learned
            // every restart is the frozen relay all over again.
            blobstore::rehydrate_learned_grants(&cfg.root, &cfg.auth);
            blobstore::rehydrate_device_rosters(&cfg.root, &cfg.auth);
        }
    }

    /// Every circle this relay currently serves — link grants and learned grants alike. Operator
    /// visibility (the headless daemon prints it), never a policy input.
    pub fn relay_circle_count(&self) -> usize {
        lock(&self.relay).as_ref().map(|c| lock(&c.auth).circle_count()).unwrap_or(0)
    }

    /// The circles this relay LEARNED from paired members, as persisted in its data dir.
    /// Sibling relays this relay has been TAUGHT (`VERB_ENROLL_RELAYS`), for the mesh loop. The
    /// headless daemon previously meshed only with `--peer` hexes its operator typed, so a relay
    /// nobody configured by hand never pulled from anyone and only self-healed one way.
    pub fn relay_learned_relays(&self) -> Vec<String> {
        // Only relays still siblings for some circle: a relay whose last teacher was revoked is
        // out of the live sibling map and is no longer dialed, whatever the persisted list says.
        lock(&self.relay)
            .as_ref()
            .map(|c| {
                let a = lock(&c.auth);
                // (A relay recorded with no circle at all, an older file, is kept as before.)
                let scoped: std::collections::HashSet<String> = blobstore::load_learned_siblings(&c.root)
                    .into_iter()
                    .flat_map(|(_, rs)| rs)
                    .collect();
                blobstore::load_learned_relays(&c.root)
                    .into_iter()
                    .filter(|r| a.is_sibling(r) || !scoped.contains(r))
                    .collect()
            })
            .unwrap_or_default()
    }

    /// Fires when a member teaches this relay a sibling it did not already replicate with — the
    /// headless daemon's mesh loop waits on it next to its 30 s tick, so the first pull from a
    /// newly taught sibling happens at once (not on the next tick, or after a dial cooldown).
    /// None when no relay is hosted here.
    pub fn relay_mesh_kick(&self) -> Option<Arc<tokio::sync::Notify>> {
        lock(&self.relay).as_ref().map(|c| lock(&c.auth).mesh_kick())
    }

    pub fn relay_learned_grants(&self) -> Vec<(String, Vec<String>)> {
        lock(&self.relay)
            .as_ref()
            .map(|c| blobstore::load_learned_grants(&c.root))
            .unwrap_or_default()
    }
    pub fn relay_deauthorize(&self, circle_id: &str) {
        if let Some(cfg) = lock(&self.relay).as_ref() {
            lock(&cfg.auth).deauthorize(circle_id);
        }
    }
    /// Store the host's OWN sealed event/media directly into the relay store — NO iroh self-connection
    /// (which is what blew up iroh's path machinery). Returns false if the relay isn't hosted here.
    pub fn relay_local_put(&self, key: &str, data: &[u8]) -> bool {
        let root = lock(&self.relay).as_ref().map(|c| c.root.clone());
        root.map(|r| blobstore::local_put(&r, key, data).is_ok()).unwrap_or(false)
    }
    /// True if the in-process relay store already holds `key`.
    pub fn relay_local_has(&self, key: &str) -> bool {
        let root = lock(&self.relay).as_ref().map(|c| c.root.clone());
        root.map(|r| blobstore::local_has(&r, key)).unwrap_or(false)
    }
    /// Read a blob from the in-process relay store — the HOST reading its OWN mailbox (a sibling device's
    /// or a friend's upload) without dialing itself. None if not hosting or the key is absent.
    pub fn relay_local_get(&self, key: &str) -> Option<Vec<u8>> {
        let root = lock(&self.relay).as_ref().map(|c| c.root.clone())?;
        blobstore::local_get(&root, key)
    }
    /// Every key under `prefix` the in-process relay store holds (host enumerating its OWN mailbox to
    /// ingest what others uploaded to it). Empty if not hosting.
    pub fn relay_local_list(&self, prefix: &str) -> Vec<String> {
        let root = lock(&self.relay).as_ref().map(|c| c.root.clone());
        root.map(|r| blobstore::local_list(&r, prefix)).unwrap_or_default()
    }

    /// Refresh the liveness stamp of `keys` in the in-process relay store (the HOST's own daily
    /// mailbox refresh — it can't TOUCH itself over iroh, self-dial guard). Returns the keys the
    /// store does NOT hold so the caller re-PUTs them; all keys back if not hosting (caller treats
    /// that like an unreachable relay and skips).
    pub fn relay_local_touch(&self, keys: &[String]) -> Vec<String> {
        let Some((root, expiry)) =
            lock(&self.relay).as_ref().map(|c| (c.root.clone(), lock(&c.auth).mailbox_ttl()))
        else {
            return keys.to_vec();
        };
        blobstore::local_touch(&root, keys, expiry)
    }

    /// Mesh anti-entropy: pull every sealed blob a SIBLING relay holds that our in-process relay lacks,
    /// into our store (idempotent set-union). No-op if we don't host a relay. Returns blobs pulled.
    pub async fn relay_sync_from(&self, peer_node_hex: &str) -> usize {
        let Some((root, retention, auth)) =
            lock(&self.relay).as_ref().map(|c| (c.root.clone(), c.retention, c.auth.clone()))
        else {
            return 0;
        };
        // Reuse THIS node's endpoint — a fresh `BlobClient::connect(self.secret, …)` endpoint shares
        // our node id, so it STEALS our DERP relay registration every mesh tick (home-relay flap) and
        // refuses all inbound handshakes while it lives. That single line made relay-path INBOUND to
        // any relay-hosting device effectively dead (dials timed out at 30s; direct dials took ~5ms).
        // Reuse the CACHED client — see `blob_clients`. Building a fresh one per tick, and closing it
        // at the end, restarted the connection cold on the DERP relay path every cycle.
        let Ok(client) = self.blob_client_cached(peer_node_hex).await else { return 0 };
        // Fresh evidence the sibling is reachable (a member just taught it to us, or it just
        // connected to us): dial now, whatever earlier failures armed the cooldown.
        if lock(&auth).take_fresh(peer_node_hex) {
            client.reset_dial_backoff();
        }
        // Age-preserving pull (shared with BlobServer::sync_pull_from): entries past OUR
        // retention (mailbox TTL; media under the operator's own limits) are never pulled
        // back, and pulled files keep the peer's idle age — so a GC'd entry can't ping-pong
        // between sibling relays forever.
        // Only the mailboxes of circles this relay serves: a sibling (especially an older one that
        // still lists everything) must not turn our store into a mirror of ITS other circles.
        // A sibling this relay's own configuration named replicates everything the mesh carries; one
        // a member taught only its circles' mailboxes and media (see `blobstore::pull_allowed`).
        let trusted = lock(&auth).is_operator_sibling(peer_node_hex);
        // …and a sibling a member taught is pulled from only for the circles it is a sibling FOR
        // (revocation removes it from those), never for every circle this relay happens to serve.
        let peer = peer_node_hex.to_lowercase();
        let serves = move |c: &str| {
            let a = lock(&auth);
            a.serves_circle(c) && (trusted || a.is_sibling_for(&peer, c))
        };
        let pulled = blobstore::pull_missing_from_peer(&root, &client, &retention, &serves, trusted).await;
        // Deliberately NOT closed. An application close abandons whatever path iroh had just
        // established, so the next tick starts cold on the relay path again and the connection never
        // lives long enough to go direct. `conn()` re-dials by itself if it genuinely dropped.
        pulled
    }

    /// Send a payload to a contact by their hex node id. Discovery resolves the live
    /// address; an existing (dialed or accepted) connection is reused if present.
    pub async fn send_to_node(&self, node_id_hex: &str, payload: &[u8]) -> Result<()> {
        let bytes = decode_hex32(node_id_hex)?;
        let id = EndpointId::from_bytes(&bytes).map_err(|e| anyhow!("{e:?}"))?;
        self.send(self.dial_addr(id), payload).await
    }

    /// Send a payload to a node that is listening on a NAMED relay (`relay_url`, an `https://…`
    /// front door), which need not be in this node's relay map and which discovery knows nothing
    /// about. Scan-to-link uses it: a browser that is not linked to any account yet is reachable
    /// only through the relay that served it, and says so in the code it shows.
    pub async fn send_to_node_via(&self, node_id_hex: &str, relay_url: &str, payload: &[u8]) -> Result<()> {
        let bytes = decode_hex32(node_id_hex)?;
        let id = EndpointId::from_bytes(&bytes).map_err(|e| anyhow!("{e:?}"))?;
        let url: iroh::RelayUrl = relay_url.trim().parse().map_err(|e| anyhow!("bad relay url: {e}"))?;
        // Someone has just scanned this device's code: that is fresh evidence it is there, and the
        // person is waiting. A first dial that lost the race with the device's relay registration
        // armed the per-peer backoff, and every retry (and every re-scan, for minutes) was then
        // refused without being tried.
        lock(&self.dial_gate).remove(&id);
        self.send(EndpointAddr::new(id).with_relay_url(url), payload).await
    }

    /// Send a payload to a peer address (reusing a live connection if one exists).
    ///
    /// Delivery watchdog: `finish()` only closes OUR side — on an asymmetrically dead path
    /// (inbound keep-alives arrive, our outbound goes into a void, so the 30s idle timeout never
    /// fires) every call here "succeeds" into local QUIC buffers forever, which is how an app
    /// could author posts/reactions all day that nobody received until a relaunch replaced the
    /// endpoint. `stopped()` yields `None` once the peer ACKNOWLEDGES all stream data — a real
    /// transport-level delivery signal — so a stream still waiting when the peer has acknowledged
    /// NOTHING on the connection for `SEND_SILENCE` marks the cached connection dead and the NEXT send re-dials instead of feeding the
    /// black hole. Eviction is by `stable_id` so a newer, healthy connection is never removed.
    pub async fn send(&self, to: EndpointAddr, payload: &[u8]) -> Result<()> {
        let peer = to.id;
        let conn = self.conn_for(to).await?;
        let mut s = conn.open_uni().await.ah()?;
        s.write_all(payload).await.ah()?;
        s.finish().ah()?;
        let conns = self.conns.clone();
        let watched = conn.clone();
        tokio::spawn(async move {
            // 20 s of SILENCE, not 20 s in the queue: a video's pieces are all handed over at once, so
            // on a slow link the later ones wait minutes for their turn. Closing the connection for
            // that threw away everything still queued, and each retry ended the same way.
            let acked = while_acked(&watched, SEND_SILENCE, SEND_ACK_MAX, s.stopped()).await;
            match acked {
                Some(Ok(_)) => {} // acked (None) or peer-stopped (Some) — either way the path answered
                Some(Err(_)) | None => {
                    let evicted = {
                        let mut m = lock(&conns);
                        match m.get(&peer) {
                            Some(c) if c.stable_id() == watched.stable_id() => {
                                m.remove(&peer);
                                true
                            }
                            _ => false,
                        }
                    };
                    if evicted {
                        // No peer id in this line: the same node code runs inside a relay, whose
                        // stdout is a service journal, and "who, when" there is exactly the record
                        // a relay promises not to keep.
                        println!("send watchdog: a peer went silent for 20s — evicting its cached connection (next send re-dials)");
                        watched.close(0u32.into(), b"send-unacked");
                    }
                }
            }
        });
        Ok(())
    }

    /// Reuse a live connection to this peer, or dial a fresh one (and start reading
    /// replies on it).
    async fn conn_for(&self, addr: EndpointAddr) -> Result<Connection> {
        let id = addr.id;
        // NEVER open a connection to our OWN endpoint id. A node dialing itself sends iroh's path
        // discovery into an unbounded loop (open_path_on_all_conns → tens of GB — THE self-connect leak).
        // Guard it here at the single messaging dial chokepoint so NO caller (roster announce, hello,
        // relay originate, a stale self entry in any target list) can trigger it, under any transport id.
        if id == self.endpoint.id() {
            anyhow::bail!("refusing to dial our own node id (self-connect guard)");
        }
        if let Some(c) = lock(&self.conns).get(&id).cloned() {
            if c.close_reason().is_none() {
                return Ok(c);
            }
        }
        // SINGLE-FLIGHT: at most ONE in-flight dial per peer id. Concurrent senders queue on the
        // per-id lock; when the winner finishes they re-check the live-conn map (reuse its
        // connection) and the dial gate (its failure gates them out) instead of each opening
        // their own parallel `Connecting`. Without this, a burst of sends to an offline device
        // all passed the gate check while the first 30s dial was still in flight — hundreds of
        // simultaneous doomed handshakes churning iroh's path machinery (the build-174 leak).
        let dial_lock = lock(&self.dialing).entry(id).or_insert_with(|| Arc::new(tokio::sync::Mutex::new(()))).clone();
        let _guard = dial_lock.lock().await;
        // A queued sender wakes here after the winner's dial resolved: reuse its connection…
        if let Some(c) = lock(&self.conns).get(&id).cloned() {
            if c.close_reason().is_none() {
                return Ok(c);
            }
        }
        // Per-peer backoff: an id that just failed to connect is NOT redialed until its cooldown
        // expires (`dial_backoff_secs` — mobile 2m…30m, desktop 1m…15m). A live connection that
        // proves healthy (≥30s) clears it; permanently dead ids (account ids under device-seed
        // transport) settle at one cheap attempt per cooldown instead of a continuous handshake
        // storm that drowns our own relay path / burns phone battery.
        // (…or, if the winner FAILED, its strike below is now visible and gates the whole queue.)
        {
            let gate = lock(&self.dial_gate);
            if let Some(g) = gate.get(&id) {
                if std::time::Instant::now() < g.until {
                    anyhow::bail!("dial backoff: {} unreachable, retry later", hex(id.as_bytes()));
                }
            }
        }
        self.dial_attempts.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        match self.endpoint.connect(addr, ALPN).await.ah() {
            Ok(conn) => {
                // Do NOT clear the dial gate here: a connect that succeeds but dies young (a
                // FLAPPING peer — e.g. a node whose key is bound by two endpoints trading the DERP
                // registration) would otherwise reset its backoff on every redial, and each
                // short-lived connection leaves iroh's per-peer path actor churning
                // (close → open_path → close, ~30MB/min of fresh QUIC state — the 3GB jetsam).
                // read_loop clears the gate once the connection proves healthy (lives ≥ 30s),
                // and records a strike if it dies younger.
                lock(&self.conns).insert(id, conn.clone());
                let c = self.conns.clone();
                let h = self.handler.clone();
                let g = self.dial_gate.clone();
                let cc = conn.clone();
                let mi = self.max_inbound.clone();
                tokio::spawn(async move { read_loop(cc, c, h, Some(g), mi).await });
                Ok(conn)
            }
            Err(e) => {
                {
                    let mut gate = lock(&self.dial_gate);
                    strike_dial_gate(&mut gate, id);
                }
                // Bound the single-flight map the same way: entries nobody currently holds
                // (strong_count == 1 → only the map's own Arc) are stale and safe to drop —
                // a racing sender simply re-inserts a fresh lock.
                let mut dialing = lock(&self.dialing);
                if dialing.len() > 512 {
                    dialing.retain(|_, m| Arc::strong_count(m) > 1);
                }
                Err(e)
            }
        }
    }

    /// Forgive the dial backoff for ONE peer — the app has fresh evidence it is reachable (a friend was
    /// just added/approved, or a frame from them just arrived). Without this a new friend whose first
    /// dial raced their node coming up sat out 2→30 min on mobile before we'd try again. Clears the
    /// strike count too: the evidence is specific to this peer. Returns whether a gate was cleared.
    pub fn forgive_dial(&self, node_hex: &str) -> bool {
        let Ok(bytes) = decode_hex32(node_hex) else { return false };
        let Ok(id) = EndpointId::from_bytes(&bytes) else { return false };
        lock(&self.dial_gate).remove(&id).is_some()
    }

    /// Re-open every gated peer NOW (a network path change: the old failures may have been ours).
    /// Keeps each peer's strike count, so an id that is genuinely dead fails once more and goes
    /// straight back to its long cooldown — one probe per path change, never a dial storm.
    pub fn forgive_all_dials(&self) -> usize {
        let now = std::time::Instant::now();
        let mut gate = lock(&self.dial_gate);
        let mut n = 0;
        for g in gate.values_mut() {
            if g.until > now {
                g.until = now;
                n += 1;
            }
        }
        n
    }

    /// How many dials were actually handed to `endpoint.connect` over this node's lifetime.
    /// Diagnostics + the single-flight regression test (a send burst to one dead id must
    /// produce ONE attempt, not one per sender).
    pub fn dial_attempt_count(&self) -> u64 {
        self.dial_attempts.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Send a sealed payload to `final_dest` **via a relay**: wrap it in a mesh-relay
    /// frame addressed to the destination(s), then hand that frame to the relay node
    /// (by the relay's hex node id). The relay forwards the opaque payload onward; it
    /// can read only the destination ids, never the sealed bytes.
    pub async fn send_via_relay(
        &self,
        relay_node_hex: &str,
        final_dest: Vec<[u8; 32]>,
        payload: &[u8],
    ) -> Result<()> {
        let frame = relay::RoutingFrame::new(final_dest, payload.to_vec(), relay::DEFAULT_TTL);
        self.send_to_node(relay_node_hex, &frame.to_bytes()).await
    }

    /// Same-machine dial address (loopback + this node's port), for local tests.
    pub async fn local_dial_addr(&self) -> Result<EndpointAddr> {
        let addr = wait_for_direct_addr(&self.endpoint).await?;
        let port = addr
            .ip_addrs()
            .next()
            .map(|a| a.port())
            .ok_or_else(|| anyhow!("no direct port yet"))?;
        Ok(EndpointAddr::new(addr.id).with_ip_addr(SocketAddr::from(([127, 0, 0, 1], port))))
    }

    /// A shareable ticket (base32 of this node's address) for a peer to dial.
    pub async fn ticket(&self) -> Result<String> {
        let addr = wait_for_direct_addr(&self.endpoint).await?;
        Ok(BASE32_NOPAD.encode(&serde_json::to_vec(&addr).ah()?))
    }

    /// Send a payload to a peer identified by their [`Node::ticket`].
    pub async fn send_ticket(&self, ticket: &str, payload: &[u8]) -> Result<()> {
        let bytes = BASE32_NOPAD
            .decode(ticket.trim().as_bytes())
            .map_err(|_| anyhow!("bad ticket"))?;
        let addr: EndpointAddr = serde_json::from_slice(&bytes).map_err(|_| anyhow!("bad ticket"))?;
        self.send(addr, payload).await
    }

    /// Publish this ACCOUNT's dialable device ids to the public pkarr directory, so a contact who
    /// holds only my account id (the contact handle from an invite/QR) can find a device to dial
    /// **without any relay in common**. See [`crate::accountdiscovery`] for the record format.
    ///
    /// `account_secret` is the account key — the same key that signs the device roster, so this
    /// asserts nothing new. Seedless devices don't hold it and must skip this (the primary
    /// publishes for the whole account).
    pub fn publish_account_devices(&self, account_secret: &[u8; 32], device_hexes: &[String]) -> Result<()> {
        crate::accountdiscovery::publish_account_devices(&self.endpoint, account_secret, device_hexes)
    }

    /// Look up an account's device ids in the public pkarr directory. Empty when the account never
    /// published one (every pre-discovery install) — a hint source, never an authorization: the
    /// roster gate still decides whose frames are accepted.
    pub async fn resolve_account_devices(&self, account_hex: &str) -> Result<Vec<String>> {
        crate::accountdiscovery::resolve_account_devices(&self.endpoint, account_hex).await
    }

    /// Fully close this endpoint (accept loop exits, UDP released) so a later
    /// [`Node::spawn`] with the **same secret** is safe. iroh same-key dual endpoints
    /// are a known path-churn scar — callers must await this before rebinding.
    pub async fn shutdown(&self) {
        self.disable_relay();
        self.blob_clients.lock().await.clear();
        lock(&self.conns).clear();
        if !self.endpoint.is_closed() {
            self.endpoint.close().await;
        }
    }

    pub async fn close(self) {
        self.shutdown().await;
    }
}

/// An always-on **connection relay**: a node that forwards mesh-relay frames toward
/// circle members it can reach, without ever reading the sealed payload.
///
/// It binds its own iroh identity (so members can dial it / it can dial them), keeps a
/// bounded RAM-only dedup set, and on each inbound [`relay::RoutingFrame`]:
///   1. drops it if the `msg_id` was already seen (loop/replay guard),
///   2. drops it if `ttl == 0`,
///   3. otherwise decrements the ttl and forwards the *same opaque payload* to every
///      destination node id in the header (except itself), re-wrapped in a fresh frame.
///
/// The relay never opens, stores, or logs the payload. It only moves ciphertext.
pub struct RelayNode {
    node: Arc<Node>,
    me_hex: String,
    seen: Arc<Mutex<relay::SeenSet>>,
    /// Node hexes this relay will forward for / toward (see [`RelayNode::authorize_forwarding`]).
    fwd_members: Arc<Mutex<std::collections::HashSet<String>>>,
}

impl RelayNode {
    /// Spawn a relay bound to `secret` (its own identity key). `on_frame`, if provided,
    /// is invoked with each *destination-matches-me* payload — i.e. when this relay is
    /// itself a listed recipient — so a relay that is also a normal member can still
    /// receive. Pure forwarders pass `None`.
    pub async fn spawn(
        secret: [u8; 32],
        on_frame: Option<InboundHandler>,
    ) -> Result<Arc<Self>> {
        let pure_forwarder = on_frame.is_none();
        // Late-bound self-reference so the inbound handler can forward via the node.
        let holder: Arc<Mutex<Option<Arc<RelayNode>>>> = Arc::new(Mutex::new(None));
        let seen: Arc<Mutex<relay::SeenSet>> = Arc::new(Mutex::new(relay::SeenSet::default()));

        let h = holder.clone();
        let handler: InboundHandler = Arc::new(move |from: [u8; 32], bytes: Vec<u8>| {
            let this = lock(&h).clone();
            if let Some(this) = this {
                let deliver = on_frame.clone();
                tokio::spawn(async move {
                    this.handle_inbound(from, bytes, deliver).await;
                });
            }
        });

        let node = Arc::new(Node::spawn(secret, handler).await?);
        if pure_forwarder {
            // A pure forwarder never delivers locally, so nothing larger than a forwardable frame
            // (payload cap + routing header) is worth reading at all.
            node.max_inbound.store(
                relay::MAX_RELAY_PAYLOAD + RELAY_HEADER_ALLOWANCE,
                std::sync::atomic::Ordering::Relaxed,
            );
        }
        let me_hex = node.node_id_hex();
        let relay = Arc::new(RelayNode { node, me_hex, seen, fwd_members: Arc::new(Mutex::new(Default::default())) });
        *lock(&holder) = Some(relay.clone());
        Ok(relay)
    }

    /// This relay's node id (hex) — the value that goes in a circle's "relays" list.
    pub fn node_id_hex(&self) -> String {
        self.me_hex.clone()
    }

    /// The underlying node — so a standalone daemon can host the blob mailbox on THIS endpoint
    /// (`enable_relay`/`relay_authorize`/`relay_sync_from`) instead of spawning a second iroh
    /// endpoint under the same key, which steals the DERP home-relay registration and makes the
    /// relay flap between reachable and unreachable (the same-key second-endpoint bug).
    pub fn node(&self) -> Arc<Node> {
        self.node.clone()
    }

    /// Same-machine dial address (loopback), for local/integration tests.
    pub async fn local_dial_addr(&self) -> Result<EndpointAddr> {
        self.node.local_dial_addr().await
    }

    /// Forward a frame on behalf of a member who can't reach the destinations directly.
    /// (Members call this by sending the relay a [`relay::RoutingFrame`]; this is also
    /// the programmatic entry used in tests / when wrapping locally.)
    pub async fn forward(&self, frame: relay::RoutingFrame) {
        self.handle_inbound([0u8; 32], frame.to_bytes(), None).await;
    }

    /// Restrict forwarding to this circle's members (audit F10). Until this is called the relay
    /// forwards only frames injected locally through [`RelayNode::forward`]: an empty member list
    /// means "no one", never "anyone". Idempotent; call again to replace the set.
    pub fn authorize_forwarding(&self, members: Vec<String>) {
        *lock(&self.fwd_members) = members.into_iter().collect();
    }

    /// May we forward this frame? A relay is a switchboard for ITS circle, not for the internet:
    /// without this, one 256 MB frame from any stranger who learned the node id became up to 32
    /// outbound sends (~8 GB) aimed at node ids of the stranger's choosing — a DoS reflector
    /// pointed at third parties (audit F10). Either end must belong to us: we forward what a
    /// member sends, and we forward toward a member. A locally-injected frame (`from` all-zeros,
    /// i.e. our own `forward()`) is ours by definition.
    ///
    /// Returns which destinations may receive the frame: all of them for a locally injected frame, only
    /// member destinations otherwise (member sender or not) — so a sender who lists one member next to
    /// arbitrary third parties reaches the member alone. Empty = drop.
    fn forward_targets(&self, from: [u8; 32], frame: &relay::RoutingFrame) -> Vec<[u8; 32]> {
        if from == [0u8; 32] {
            return frame.dest.clone();
        }
        let members = lock(&self.fwd_members);
        // Whoever the sender is, a forward only ever goes toward a circle member: a member may not
        // aim this relay at third parties either (the relay is a switchboard for its circle, not
        // a reflector). A sender that is not a member still reaches the members it names.
        frame
            .dest
            .iter()
            .filter(|d| members.contains(&relay::RoutingFrame::dest_hex(d)))
            .copied()
            .collect()
    }

    async fn handle_inbound(&self, from: [u8; 32], bytes: Vec<u8>, deliver: Option<InboundHandler>) {
        // BOTH wires. The native `HVR1` layout is what `send_via_relay` and the tests emit; the
        // `0x09` layout is what every shipping app emits — and until now only the first was
        // understood here, so a headless relay dropped every forward request a real client ever
        // made. `wire` is carried through so the forward below answers in the same encoding.
        let Some((frame, wire)) = relay::RoutingFrame::parse_any(&bytes) else {
            // Not a relay frame: a bare payload addressed straight to us — the sender IS the
            // authenticated connection peer, so pass its id through (a relay-hosting member
            // otherwise never learns reply-path hints from direct hellos). Pure forwarders
            // (no member handler) ignore.
            if let Some(d) = deliver {
                d(from, bytes);
            }
            return;
        };

        // Loop / replay guard (RAM-only, bounded).
        if !lock(&self.seen).insert(frame.msg_id) {
            return;
        }

        // If we're one of the destinations and we're acting as a member too, deliver
        // the inner payload locally.
        let me_is_dest = frame
            .dest
            .iter()
            .any(|d| relay::RoutingFrame::dest_hex(d) == self.me_hex);
        if me_is_dest {
            if let Some(d) = &deliver {
                // Zero sender: the payload was relay-routed — the immediate peer is the
                // forwarder, not the author, so no id here is author-authenticated.
                d([0u8; 32], frame.payload.clone());
            }
        }

        if frame.ttl == 0 {
            return;
        }
        // Amplification gates (audit F10). Local delivery above already happened — these bound only
        // what we re-send on someone else's behalf.
        let targets = self.forward_targets(from, &frame);
        if targets.is_empty() {
            return;
        }
        if frame.payload.len() > relay::MAX_RELAY_PAYLOAD {
            return; // media rides the HTTP/S3 transports; a routed frame this big is not a message
        }
        let next_ttl = frame.ttl - 1;

        // Forward the SAME opaque payload to every other destination. We re-wrap with a
        // fresh single-dest frame per hop, preserving the original msg_id so downstream
        // relays dedup the whole multicast as one message.
        for d in &targets {
            let dh = relay::RoutingFrame::dest_hex(d);
            if dh == self.me_hex {
                continue;
            }
            let fwd = relay::RoutingFrame {
                ttl: next_ttl,
                msg_id: frame.msg_id,
                dest: vec![*d],
                payload: frame.payload.clone(),
            };
            // Best-effort: a destination we can't reach right now is simply skipped; the
            // member will get it from the storage mailbox or a later online overlap.
            let _ = self.node.send_to_node(&dh, &wire.encode(&fwd)).await;
        }
    }

    pub async fn close(self: Arc<Self>) {
        // Drop our reference; the underlying endpoint closes when the last Arc to the
        // inner Node is gone. We expose an explicit no-panic close for symmetry.
        if let Ok(node) = Arc::try_unwrap(self) {
            if let Ok(inner) = Arc::try_unwrap(node.node) {
                inner.close().await;
            }
        }
    }
}

async fn accept_loop(
    endpoint: Endpoint,
    conns: Conns,
    handler: InboundHandler,
    relay: Arc<Mutex<Option<RelayCfg>>>,
    max_inbound: Arc<std::sync::atomic::AtomicUsize>,
) {
    while let Some(incoming) = endpoint.accept().await {
        let conns = conns.clone();
        let handler = handler.clone();
        let relay = relay.clone();
        let max_inbound = max_inbound.clone();
        tokio::spawn(async move {
            let Ok(connecting) = incoming.accept() else { return };
            let Ok(conn) = connecting.await else { return };
            // Dispatch by negotiated ALPN: the blob mailbox vs social messaging — ONE endpoint, two
            // protocols, so the relay needs no second iroh node.
            if conn.alpn() == blobstore::BLOB_ALPN {
                // Read the relay config PER REQUEST, and only the store half of it. This used to clone
                // the whole `RelayCfg` once per connection and hold it for the connection's life —
                // including the `Arc` that owns the HTTP interface — so every member with a warm blob
                // connection kept a "stopped" relay's :8674 listening and serving, and kept this
                // connection reading the store, until the connection happened to die (on the Mac
                // host: the next fabric rebind; e2e `multirelay`, B's host toggle). A relay that is
                // disabled mid-connection now closes it on the next request.
                let store = |relay: &Arc<Mutex<Option<RelayCfg>>>| {
                    lock(relay).as_ref().map(|c| (c.root.clone(), c.auth.clone()))
                };
                if store(&relay).is_none() {
                    return; // relay not hosted here → ignore
                }
                let peer = hex(conn.remote_id().as_bytes());
                // A sibling relay that reaches us is reachable: our next pull from it must not wait
                // out a dial cooldown left over from before its address was published.
                if let Some((_, auth)) = store(&relay) {
                    lock(&auth).note_contact(&peer);
                }
                loop {
                    match conn.accept_bi().await {
                        Ok((send, recv)) => {
                            let Some((root, auth)) = store(&relay) else {
                                conn.close(0u32.into(), b"relay stopped");
                                break;
                            };
                            let peer = peer.clone();
                            tokio::spawn(async move {
                                let _ = blobstore::handle_request(root, peer, auth, send, recv).await;
                            });
                        }
                        Err(_) => break,
                    }
                }
                return;
            }
            // Social: keep the inbound connection so we can send back to a peer who dialed us
            // (they may be unreachable for us to dial directly). No dial gate: backoff applies
            // to OUR outbound dials, not to who may dial us.
            lock(&conns).insert(conn.remote_id(), conn.clone());
            read_loop(conn, conns, handler, None, max_inbound).await;
        });
    }
}

/// Read every uni stream on a connection as one message, for the connection's life.
/// `dial_gate` (outbound connections only) makes the per-peer backoff flap-aware: a connection
/// that dies within 30s counts as a FAILURE (strike → `dial_backoff_secs`), one that lives
/// longer clears the gate. Without this, connect-success reset the backoff every time, so a
/// flapping peer was redialed each sync tick and every short-lived connection fed iroh's
/// path-churn loop (the +2.8GB-in-100s runaway).
async fn read_loop(
    conn: Connection,
    conns: Conns,
    handler: InboundHandler,
    dial_gate: Option<Arc<Mutex<HashMap<EndpointId, DialGate>>>>,
    max_inbound: Arc<std::sync::atomic::AtomicUsize>,
) {
    // The connection's remote endpoint id — the sender's AUTHENTICATED device transport id.
    // Surfacing it lets the app learn a dialable id for a contact from any frame they deliver
    // directly (the reply-path bootstrap: an invitee holds no dial hints for the initiator, so
    // without this their hello-back/DMs relied on roster propagation that itself needs a route).
    let from = *conn.remote_id().as_bytes();
    let started = std::time::Instant::now();
    loop {
        match conn.accept_uni().await {
            Ok(mut recv) => {
                let handler = handler.clone();
                let cap = max_inbound.load(std::sync::atomic::Ordering::Relaxed);
                tokio::spawn(async move {
                    if let Ok(payload) = recv.read_to_end(cap).await {
                        // The handler crosses into a foreign (Swift) callback — a panic
                        // there would abort the whole app, so contain it.
                        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                            handler(from, payload);
                        }));
                    }
                });
            }
            Err(_) => break,
        }
    }
    let id = conn.remote_id();
    if let Some(gate) = dial_gate {
        let mut gate = lock(&gate);
        if started.elapsed() >= std::time::Duration::from_secs(30) {
            gate.remove(&id); // proved healthy — a future dial starts fresh
        } else {
            // Same aggressive schedule as connect-err — a flapping peer used to re-enter the
            // dial set every ~30s and feed open_path churn (jetsam / heat).
            strike_dial_gate(&mut gate, id);
        }
    }
    let mut map = lock(&conns);
    if map.get(&id).map(|c| c.close_reason().is_some()).unwrap_or(false) {
        map.remove(&id);
    }
}

async fn wait_for_direct_addr(endpoint: &Endpoint) -> Result<EndpointAddr> {
    for _ in 0..50 {
        let addr = endpoint.addr();
        if addr.ip_addrs().next().is_some() {
            return Ok(addr);
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    Err(anyhow!("no direct addresses discovered within 5s"))
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn decode_hex32(s: &str) -> Result<[u8; 32]> {
    let s = s.trim();
    if s.len() != 64 {
        return Err(anyhow!("node id must be 64 hex chars"));
    }
    let mut out = [0u8; 32];
    for i in 0..32 {
        out[i] = u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).map_err(|_| anyhow!("bad hex"))?;
    }
    Ok(out)
}

#[cfg(test)]
mod while_acked_tests {
    use super::*;
    use std::time::Duration;

    async fn pair() -> (Node, Node, Connection) {
        let spawn = || {
            let me = haven_p2p::identity::Identity::generate();
            Node::spawn(me.node_secret_bytes(), Arc::new(|_: [u8; 32], _: Vec<u8>| {}))
        };
        let (a, b) = (spawn().await.unwrap(), spawn().await.unwrap());
        let conn = a.conn_for(b.local_dial_addr().await.unwrap()).await.unwrap();
        (a, b, conn)
    }

    /// Reported Dec 25 2026: a short video took ages. A transfer that is still getting across was cut
    /// off by a clock that did not look, and every retry started again and met the same clock.
    #[tokio::test]
    async fn a_transfer_the_peer_keeps_acknowledging_outlives_the_silence_limit() {
        let (a, b, conn) = pair().await;
        let to = b.local_dial_addr().await.unwrap();
        let slow = async {
            for _ in 0..12 {
                a.send(to.clone(), b"piece").await.unwrap();
                tokio::time::sleep(Duration::from_millis(250)).await;
            }
        };
        let done = while_acked(&conn, Duration::from_millis(1500), Duration::from_secs(60), slow).await;
        assert!(done.is_some(), "3 s of steady progress is not a stall of 1.5 s");
    }

    #[tokio::test]
    async fn a_silent_peer_and_an_endless_transfer_are_both_given_up_on() {
        let (a, b, conn) = pair().await;
        let never = std::future::pending::<()>();
        // Keep-alives are acknowledged every 5 s, so "silent" is anything shorter than that here.
        let quiet = while_acked(&conn, Duration::from_millis(1500), Duration::from_secs(60), never);
        assert!(tokio::time::timeout(Duration::from_secs(20), quiet).await.expect("gave up").is_none());

        let to = b.local_dial_addr().await.unwrap();
        let chatter = async {
            loop {
                let _ = a.send(to.clone(), b"piece").await;
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
        };
        let start = std::time::Instant::now();
        let capped = while_acked(&conn, Duration::from_secs(10), Duration::from_secs(2), async {
            chatter.await
        });
        let none: Option<()> = tokio::time::timeout(Duration::from_secs(6), capped).await.expect("the cap holds");
        assert!(none.is_none() && start.elapsed() >= Duration::from_secs(2));
    }
}

#[cfg(test)]
mod forgive_dial_tests {
    use super::*;

    /// A struck peer must be re-dialable the moment the app forgives it (new friend / inbound frame),
    /// and a path-change forgive-all must re-open the gate while KEEPING the strike count.
    #[tokio::test]
    async fn forgive_clears_one_gate_and_forgive_all_keeps_strikes() {
        let me = haven_p2p::identity::Identity::generate();
        let node = Node::spawn(me.node_secret_bytes(), Arc::new(|_: [u8; 32], _: Vec<u8>| {})).await.unwrap();
        let a = haven_p2p::identity::Identity::generate().public().node_id_bytes();
        let b = haven_p2p::identity::Identity::generate().public().node_id_bytes();
        let hex = |x: &[u8; 32]| x.iter().map(|v| format!("{v:02x}")).collect::<String>();
        let (ia, ib) = (EndpointId::from_bytes(&a).unwrap(), EndpointId::from_bytes(&b).unwrap());
        {
            let mut g = lock(&node.dial_gate);
            strike_dial_gate(&mut g, ia);
            strike_dial_gate(&mut g, ib);
            strike_dial_gate(&mut g, ib);
        }
        assert!(node.forgive_dial(&hex(&a)), "gate for a cleared");
        assert!(!node.forgive_dial(&hex(&a)), "nothing left to clear");
        assert!(!node.forgive_dial("not-hex"));
        assert_eq!(node.forgive_all_dials(), 1, "b re-opened");
        let g = lock(&node.dial_gate);
        let gb = g.get(&ib).expect("b still tracked");
        assert_eq!(gb.fails, 2, "strike count kept so a dead peer returns to its long cooldown");
        assert!(std::time::Instant::now() >= gb.until);
        drop(g);
        node.shutdown().await;
    }

    /// Scan-to-link: the first dial of a freshly scanned device can fail (its relay registration is
    /// a moment behind its code). The retries, and a second scan, must be real dials: before this
    /// they were all refused by the backoff the first failure armed.
    #[tokio::test]
    async fn a_scanned_device_is_dialed_again_after_a_failed_dial() {
        let me = haven_p2p::identity::Identity::generate();
        let node = Node::spawn(me.node_secret_bytes(), Arc::new(|_: [u8; 32], _: Vec<u8>| {})).await.unwrap();
        let a = haven_p2p::identity::Identity::generate().public().node_id_bytes();
        let hex = a.iter().map(|v| format!("{v:02x}")).collect::<String>();
        let ia = EndpointId::from_bytes(&a).unwrap();
        strike_dial_gate(&mut lock(&node.dial_gate), ia);
        let before = node.dial_attempts.load(std::sync::atomic::Ordering::Relaxed);
        // Nothing listens there: the dial fails or is still trying when we stop waiting. Either
        // way it must have been attempted, not refused.
        let sent = tokio::time::timeout(
            std::time::Duration::from_secs(3),
            node.send_to_node_via(&hex, "http://127.0.0.1:9", b"offer"),
        )
        .await;
        if let Ok(Err(e)) = &sent {
            assert!(!e.to_string().contains("dial backoff"), "refused without dialing: {e}");
        }
        assert!(!matches!(sent, Ok(Ok(()))), "nothing can have been delivered");
        assert_eq!(node.dial_attempts.load(std::sync::atomic::Ordering::Relaxed), before + 1, "a real dial was made");
        // An ordinary send to a struck peer is still held back.
        strike_dial_gate(&mut lock(&node.dial_gate), ia);
        let held = node.send_to_node(&hex, b"x").await.unwrap_err().to_string();
        assert!(held.contains("dial backoff"), "{held}");
        node.shutdown().await;
    }
}

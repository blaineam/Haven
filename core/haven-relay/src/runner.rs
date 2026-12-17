//! The run loop: start the connection relay, optionally the media store (local-disk,
//! rclone, or S3-over-iroh), print the link/QR, then idle until Ctrl-C.

use std::net::SocketAddr;
use std::process::{Child, Command, Stdio};

use anyhow::{anyhow, Result};
use haven_net::blobstore::fmt_bytes;
use haven_net::s3tunnel::S3Server;
use haven_net::RelayNode;
use haven_p2p::identity::Identity;

use crate::config::{Config, StoreBackend};

/// Mesh anti-entropy cadence: every sibling is pulled from this often, ON ITS OWN CLOCK (and at
/// once whenever a member teaches us a new one) — see [`spawn_mesh`]. A pass against a live
/// sibling is one LIST plus whatever it lacks, so 15 s keeps a fresh key's worst case well under
/// half a minute without turning the LIST into a hot loop.
const MESH_INTERVAL: std::time::Duration = std::time::Duration::from_secs(15);
/// Longest one sibling's pull may take before the pass stops waiting for it (it resumes next pass;
/// a pull is capped at a few dozen blobs, so a live sibling finishes well inside this).
const MESH_PULL_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(120);

/// A guard that kills the rclone child on drop.
struct RcloneChild(Child);
impl Drop for RcloneChild {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Run the relay until Ctrl-C / SIGTERM (→ `Ok(false)`) or until the updater asks for a restart
/// (→ `Ok(true)`: the caller exits with `EXIT_RESTART` so the supervisor starts the new binary).
/// `probation`: this binary is a fresh update whose first healthy self-check commits it.
pub async fn run(cfg: Config, probation: bool) -> Result<bool> {
    let id = Identity::from_seed(&cfg.seed);
    let my_hex = hex32(&id.public().node_id_bytes());

    // Union across EVERY grant — a v2 link carries several circles, and forwarding/authorizing for
    // only the first is what left every other circle permanently forbidden.
    let link_grants = cfg.link.all_grants();
    let all_members: Vec<String> = {
        let mut seen = std::collections::BTreeSet::new();
        for g in &link_grants { for m in &g.members { seen.insert(m.clone()); } }
        seen.into_iter().collect()
    };

    // DERP and the call hairpin serve circle members and their devices only, unless the operator
    // explicitly opted out.
    haven_net::members::set_open(cfg.derp_open);
    if cfg.derp_open {
        println!("⚠ --derp-open: DERP and the call hairpin accept ANY node id (not just circle members).");
    }
    haven_net::httprelay::set_legacy_auth_allowed(cfg.legacy_auth);
    if !cfg.legacy_auth {
        println!("▸ legacy request signatures refused (--legacy-auth off, or a relay set up on or after 2027-03-01).");
    }
    println!("▸ Haven relay starting (no logs are written).");
    // No circle ids or member counts: stdout of a service is a journal somewhere, and which
    // circles a relay serves (and how big they are) is exactly what it promises not to record.
    println!("  circles    : {}", link_grants.len());
    println!("  data dir   : {}", cfg.data_dir.display());
    println!("  relay node : {my_hex}");

    // --- Connection relay (always on) ---------------------------------------------
    // Pure forwarder: no member handler, so it can never deliver content to itself.
    let relay = RelayNode::spawn(id.node_secret_bytes(), None)
        .await
        .map_err(|e| anyhow!("start relay: {e}"))?;
    // Forward only for/toward this circle's members — the link the operator pasted defines them.
    // Without this the relay is an open reflector for anyone who learns its node id (audit F10).
    relay.authorize_forwarding(all_members.clone());
    println!("✓ connection relay live — forwarding sealed frames toward circle members.");

    // --- Media store-and-forward --------------------------------------------------
    // Keep the started servers/guards alive for the process lifetime.
    let mut _s3_guard: Option<std::sync::Arc<S3Server>> = None;
    let mut _rclone_guard: Option<RcloneChild> = None;
    let mut _quick_tunnel: Option<haven_net::cfquicktunnel::QuickTunnel> = None;
    // Legacy second free trycloudflare for DERP when path-router is off (sibling hostname mode).
    let mut _derp_tunnel: Option<haven_net::cfquicktunnel::QuickTunnel> = None;
    let mut _derp_guard: Option<crate::derp::DerpServer> = None;
    let mut _path_router: Option<haven_net::PathRouter> = None;
    let mut _turn_guard: Option<haven_net::TurnServer> = None;
    let mut derp_public: Option<String> = cfg.derp_url.clone();
    let mut turn_public: Vec<String> = cfg.turn_urls.clone();
    // Time-limited credentials (HMAC of expiry + label under the relay's secret); the secret itself is
    // never published. See `haven_net::turn`.
    let (mut turn_user, mut turn_pass) =
        haven_net::mint_credentials(&cfg.turn_token, haven_net::DEFAULT_TURN_USER, haven_net::CREDENTIAL_TTL);
    // What the self health check probes (filled in as each piece comes up).
    let mut health_http: Option<SocketAddr> = None;
    let mut health_store: Option<std::path::PathBuf> = None;

    match &cfg.backend {
        StoreBackend::Local => {
            // Default: serve sealed blobs straight off local disk over haven/blob/1 — on the
            // RELAY'S OWN endpoint (one node, two ALPNs). A separate BlobServer::spawn under the
            // same key bound a SECOND iroh endpoint that stole this node id's DERP home-relay
            // registration, so inbound dials flapped between the two endpoints and members saw
            // the relay as "Unreachable — retrying" (the same-key second-endpoint bug, again).
            let store = cfg.data_dir.join("store");
            let node = relay.node();
            node.enable_relay_with_retention(store.clone(), cfg.retention);
            health_store = Some(store.clone());
            // Self-maintenance: refuse new uploads before the disk fills (GC keeps running).
            crate::diskguard::spawn(store.clone(), cfg.maintenance.min_free_bytes);
            println!(
                "✓ media store live — local-disk blob mailbox at {} over Haven Net (haven/blob/1, shared endpoint).",
                store.display()
            );
            println!("  storage node id (volunteer_node_id): {my_hex}");
            println!(
                "  mailbox GC on — event entries not refreshed by any member for {} days are pruned \
                 (first sweep waits 48h after enabling).",
                cfg.retention.mailbox_ttl.as_secs() / (24 * 3600)
            );
            // Retention is the OPERATOR'S choice: without limits media is kept forever
            // (today's behavior); with limits, the hourly sweep applies age first, then
            // oldest-first size eviction — whichever rule frees more space wins.
            match (cfg.retention.media_max_age, cfg.retention.media_max_bytes) {
                (None, None) => println!("  media retention: unlimited — media is never pruned."),
                (age, cap) => {
                    let mut rules = Vec::new();
                    if let Some(a) = age {
                        rules.push(format!("older than {} days", a.as_secs() / (24 * 3600)));
                    }
                    if let Some(c) = cap {
                        rules.push(format!("oldest-first over {}", fmt_bytes(c)));
                    }
                    println!(
                        "  media retention: pruning media {} (hourly sweep; TOUCH/HAS keeps a blob live; \
                         first media sweep waits 48h after enabling limits).",
                        rules.join(", then ")
                    );
                }
            }

            // Lock the mailbox to the circle's members (+ sibling relays) so only members can read or
            // enumerate it — a stranger who learns this relay's node id gets nothing (audit
            // transport-F4). The link the operator pasted defines the membership.
            // EVERY circle the link grants, not just the first — a relay serves exactly what it is
            // authorized for, and the apps let a user point every circle at one relay. Honouring one
            // grant is what produced permanent `ERR forbidden` on all the others. See RelayLink.
            for g in &link_grants {
                node.relay_authorize(&g.circle, g.members.clone(), cfg.peers.clone());
            }
            // The link is a PAIRING HANDSHAKE, not a frozen policy. Circles the members taught this
            // relay (ENROLL — see `RelayAuth::learn`) were merged back in by `relay_authorize`, and
            // they persist in the data dir across restarts. Before that, a relay authorized its
            // circles exactly once and answered `ERR forbidden` on every circle created afterwards —
            // including every `dm:`, which meant DMs had no store-and-forward at all.
            let learned = node.relay_learned_grants();

            println!(
                "  serving {} circle(s): {} from the link + {} learned. Members may teach this relay \
                 new circles at any time — no re-pasting.",
                node.relay_circle_count(),
                link_grants.len(),
                learned.len()
            );

            // Mesh replication: pull from each sibling relay every MESH_INTERVAL so the mailbox
            // self-heals across the mesh (peers do the same in reverse → eventual set-union).
            // Configured `--peer` hexes UNION whatever members have taught us
            // (`VERB_ENROLL_RELAYS`). Re-read every cycle, so a relay added to the circle after
            // this process started joins the mesh without a restart — the whole point being that an
            // operator should never have to hand-configure who else serves their own circle.
            {
                if cfg.peers.is_empty() {
                    println!("  meshing with siblings as members teach us about them.");
                } else {
                    println!(
                        "  meshing with {} configured sibling relay(s) + any members teach us.",
                        cfg.peers.len()
                    );
                }
                let mesh_node = node.clone();
                let configured = cfg.peers.clone();
                let kick = node.relay_mesh_kick();
                spawn_mesh(
                    my_hex.clone(),
                    move || {
                        let mut peers = configured.clone();
                        for learned in mesh_node.relay_learned_relays() {
                            if !peers.contains(&learned) {
                                peers.push(learned);
                            }
                        }
                        peers
                    },
                    {
                        let n = node.clone();
                        move |peer: String| {
                            let n = n.clone();
                            async move {
                                let _ = tokio::time::timeout(MESH_PULL_TIMEOUT, n.relay_sync_from(&peer)).await;
                            }
                        }
                    },
                    kick,
                    MESH_INTERVAL,
                );
            }

            // Plain-HTTP blob interface — the DEFAULT cross-NAT media transport (the iroh blob
            // ALPN drops datagrams on pure-relay cross-NAT paths). Served through the node so it
            // shares the membership map authorized just above: same circle gate as the iroh path,
            // per-request signatures instead of a shared bearer token (audit F2/F9). Blobs are
            // E2E-sealed, so the wire still carries only ciphertext.
            if let Some(bind) = &cfg.http_bind {
                let port = node
                    .relay_serve_http(bind, &cfg.http_token)
                    .await
                    .map_err(|e| anyhow!("start http blob interface: {e}"))?;
                println!("✓ http media interface live on {bind} (port {port}).");
                health_http = crate::health::local_http_addr(bind, port);

                // Haven fabric: embed iroh-relay BEFORE the public front door so a single-origin
                // path router can front media + DERP on one cloudflared process.
                let mut derp_local_port: Option<u16> = None;
                if cfg.derp_enabled {
                    let seed = cfg.derp_url.clone().unwrap_or_default();
                    let dcfg = crate::derp::DerpConfig {
                        enabled: true,
                        bind: cfg.derp_bind.clone(),
                        public_url: seed,
                    };
                    match crate::derp::DerpServer::spawn(&dcfg).await {
                        Ok(Some(srv)) => {
                            derp_local_port = Some(srv.local_port());
                            println!(
                                "✓ iroh DERP fabric live on {} (port {})",
                                srv.local_addr,
                                srv.local_port()
                            );
                            _derp_guard = Some(srv);
                        }
                        Ok(None) => {}
                        Err(e) => {
                            eprintln!("⚠ iroh DERP failed to start: {e:#}");
                            eprintln!(
                                "  media still works; live NAT falls back to n0 until DERP is up."
                            );
                        }
                    }
                }

                // Path proxy (default): one public origin routes by path —
                //   /k /l /t     → media
                //   /relay /derp /ping → fabric (DERP)
                //   /  /_haven   → status JSON
                // Sibling --derp-url (≠ media URL) skips the proxy for dual-origin setups.
                let sibling_derp = cfg
                    .derp_url
                    .as_ref()
                    .map(|u| u.trim().trim_end_matches('/').to_string())
                    .filter(|u| !u.is_empty())
                    .filter(|u| {
                        let media = cfg
                            .http_url
                            .as_ref()
                            .map(|m| m.trim().trim_end_matches('/').to_string())
                            .unwrap_or_default();
                        media.is_empty() || u != &media
                    });
                let mut front_port = port;
                let mut path_routed = false;
                let want_proxy = cfg.proxy_bind.is_some() && sibling_derp.is_none();
                if want_proxy {
                    let proxy_bind = cfg
                        .proxy_bind
                        .clone()
                        .unwrap_or_else(|| haven_net::DEFAULT_PATH_ROUTER_BIND.into());
                    let derp_backend = derp_local_port
                        .map(|p| format!("127.0.0.1:{p}"))
                        .unwrap_or_default();
                    if let Some(origins) = &cfg.web_origins {
                        haven_net::origin::set_web_origins(origins);
                    }
                    // Web access (opt-in): load the web client once, into memory. The proxy
                    // itself never reads the disk, so what it serves is exactly this snapshot.
                    let web_app = match &cfg.web_app_dir {
                        None => None,
                        Some(dir) => match haven_net::webbundle_dir::load(dir) {
                            Ok(b) => {
                                println!(
                                    "✓ web access ON — serving the web client ({} files, digest {}) under /app/",
                                    b.len(),
                                    &b.digest()[..16]
                                );
                                Some(std::sync::Arc::new(b))
                            }
                            Err(e) => {
                                eprintln!("⚠ web access NOT enabled — {e}");
                                None
                            }
                        },
                    };
                    let rcfg = haven_net::PathRouterConfig {
                        bind: proxy_bind,
                        media_backend: format!("127.0.0.1:{port}"),
                        derp_backend,
                        http_token: cfg.http_token.clone(),
                        web_app,
                        members: haven_net::members::Gate::Global,
                    };
                    match haven_net::PathRouter::spawn(&rcfg).await {
                        Ok(Some(router)) => {
                            front_port = router.local_port();
                            path_routed = true;
                            println!(
                                "✓ path proxy on {} — route by path:\n\
                                 \t media   /k/* /l/* /t/*     → 127.0.0.1:{port}\n\
                                 \t fabric  /relay /derp /ping → {}\n\
                                 \t hairpin /webrtc/hairpin    → WebSocket call media (free CF OK)\n\
                                 \t status  /  /_haven         → (local)",
                                router.local_addr,
                                if derp_local_port.is_some() {
                                    format!(
                                        "127.0.0.1:{}",
                                        derp_local_port.unwrap()
                                    )
                                } else {
                                    "(offline)".into()
                                }
                            );
                            _path_router = Some(router);
                        }
                        Ok(None) => {}
                        Err(e) => {
                            eprintln!("⚠ path proxy failed: {e:#}");
                            eprintln!(
                                "  falling back to dual-origin / media-only tunnel; \
                                 set --derp-url or multi-ingress if DERP must be public"
                            );
                        }
                    }
                }

                let mut public = cfg.http_url.clone();
                // Manual (--http-url only) / bundled token / free quick — see FrontDoorMode.
                // When path-routed, tunnel targets the router port (media + DERP by path).
                match start_front_door(front_port, &cfg) {
                    Ok(FrontDoorRun::Spawned(t)) => {
                        if t.kind == "named" {
                            println!("✓ cloudflare named tunnel: {}", t.public_url);
                            if path_routed {
                                println!(
                                    "  set Zero Trust origin to http://127.0.0.1:{front_port} \
                                     (path proxy — media + fabric on one hostname)"
                                );
                            } else {
                                println!(
                                    "  stable custom domain — connector authenticated with --tunnel-token"
                                );
                            }
                        } else {
                            println!(
                                "✓ cloudflare quick tunnel{}: {}",
                                if path_routed {
                                    " (media + fabric via path proxy)"
                                } else {
                                    " (media)"
                                },
                                t.public_url
                            );
                            println!(
                                "  ephemeral — hostname changes when this process restarts \
                                 (use --http-url alone for manual, or + --tunnel-token for bundled)."
                            );
                        }
                        public = Some(t.public_url.clone());
                        _quick_tunnel = Some(t);
                    }
                    Ok(FrontDoorRun::AnnounceOnly(u)) => {
                        println!("✓ manual front door (you run the tunnel/proxy): {u}");
                        if path_routed {
                            println!(
                                "  point your proxy at http://127.0.0.1:{front_port} \
                                 (path proxy: /k… → media, /relay → fabric)"
                            );
                        } else {
                            println!(
                                "  Haven will not spawn cloudflared — point your proxy at \
                                 http://127.0.0.1:{port} (media) and derp bind for fabric"
                            );
                        }
                        public = Some(u);
                    }
                    Ok(FrontDoorRun::LanOnly) => {}
                    Err(e) => {
                        eprintln!("⚠ front door unavailable: {e}");
                        eprintln!(
                            "  media still works on the LAN / iroh. Fix cloudflared or pass \
                             --http-url (manual) / --tunnel-token (bundled) / --no-tunnel."
                        );
                    }
                }

                // Resolve public DERP URL for frame-19 / interface.json.
                if let Some(srv) = _derp_guard.as_mut() {
                    if let Some(sib) = sibling_derp.clone() {
                        // Dual-origin: dedicated sibling hostname (or free second tunnel).
                        srv.public_url = sib;
                        // Free auto + sibling not set via --derp-url already handled; if operator
                        // wanted dual free tunnels without path router they set --derp-url empty
                        // but sibling_derp is None when path router works. Only open a second
                        // tunnel when path router is off and we still lack a public URL.
                    } else if path_routed {
                        // Single origin: same public URL as media — call signaling / live frames
                        // hairpin over HTTPS fabric on this host.
                        if let Some(ref u) = public {
                            srv.public_url = u.clone();
                        }
                    } else if srv.public_url.is_empty() {
                        if let Some(ref u) = public {
                            // Named/manual without path router: assume operator multi-ingress.
                            if !u.contains("trycloudflare") {
                                srv.public_url = u.clone();
                            }
                        }
                    }
                    // Last resort for free quick without path router: second origin.
                    if srv.public_url.is_empty() {
                        match start_quick_tunnel_for_port(srv.local_port(), &cfg) {
                            Ok(t) => {
                                println!(
                                    "✓ cloudflare quick tunnel (DERP fabric, dual-origin): {}",
                                    t.public_url
                                );
                                srv.public_url = t.public_url.clone();
                                _derp_tunnel = Some(t);
                            }
                            Err(e) => {
                                eprintln!("⚠ DERP quick tunnel failed: {e:#}");
                                eprintln!(
                                    "  set --derp-url or enable path router for single-tunnel fabric"
                                );
                            }
                        }
                    }
                    if !srv.public_url.is_empty() {
                        derp_public = Some(srv.public_url.clone());
                        println!("  derp public : {}", srv.public_url);
                        if path_routed {
                            println!(
                                "  path-proxied fabric — call signaling hairpins over this HTTPS host \
                                 (/relay WebSocket); clients drop n0 once they learn it (frame 19)."
                            );
                        } else {
                            println!(
                                "  clients prefer this DERP over n0 once they learn it (frame 19 / paste)."
                            );
                        }
                    } else {
                        println!(
                            "  derp local only ({}) — set --derp-url or open a public front door",
                            srv.local_addr
                        );
                    }
                }

                // Circle TURN: own UDP socket for WebRTC ICE (not a second iroh Endpoint).
                if cfg.turn_enabled {
                    // Inside a container, primary_lan_ip() (UDP-connect trick) returns the
                    // CONTAINER's bridge address (e.g. 172.20.0.2) — unreachable from every
                    // client. Advertising it poisoned the whole fleet's ICE config in the
                    // field: turn:172.20.0.2:3478 became each phone's ONLY ICE server, so
                    // cross-NAT calls "connected" with zero media. A container's own LAN view
                    // is never trustworthy; only an explicit --turn-public-ip / env is.
                    let lan = if in_container() { None } else { primary_lan_ip() };
                    let advertised_ip = cfg
                        .turn_public_ip
                        .clone()
                        .or_else(|| lan.clone())
                        .or_else(|| {
                            public
                                .as_ref()
                                .and_then(|u| haven_net::host_from_http_url(u))
                                .filter(|h| !h.contains("trycloudflare.com"))
                        });
                    if advertised_ip.is_none() {
                        println!(
                            "⚠ TURN not announced: no routable address (containerized, no \
                             HAVEN_RELAY_TURN_PUBLIC_IP/--turn-public-ip, tunnel-only front \
                             door). Calls fall back to STUN; set the host's LAN IP (same-network \
                             peers) or public IP + UDP 3478 port-forward for full call relay."
                        );
                    }
                    let public_ip = advertised_ip.clone().unwrap_or_else(|| "127.0.0.1".into());
                    let media_list: Vec<String> = public.iter().cloned().collect();
                    let suggested = if cfg.turn_urls.is_empty() {
                        haven_net::suggest_turn_urls(
                            &media_list,
                            lan.as_deref(),
                            // Port from bind string if present, else default 3478.
                            cfg.turn_bind
                                .rsplit(':')
                                .next()
                                .and_then(|p| p.parse().ok())
                                .unwrap_or(3478),
                        )
                    } else {
                        cfg.turn_urls.clone()
                    };
                    // No routable address → announce NOTHING. An absent TURN entry lets clients
                    // fall back to STUN; a poisoned one becomes their only (dead) ICE server.
                    let suggested = if advertised_ip.is_none() && cfg.turn_urls.is_empty() {
                        Vec::new()
                    } else {
                        suggested
                    };
                    let tcfg = haven_net::TurnConfig {
                        enabled: true,
                        bind: cfg.turn_bind.clone(),
                        public_ip: public_ip.clone(),
                        secret: cfg.turn_token.clone(),
                        public_urls: suggested,
                    };
                    match haven_net::TurnServer::spawn(&tcfg).await {
                        Ok(Some(srv)) => {
                            turn_public = srv.public_urls.clone();
                            turn_user = srv.username.clone();
                            turn_pass = srv.password.clone();
                            println!(
                                "✓ circle TURN live on {} (UDP) — preferred WebRTC ICE media relay",
                                srv.local_addr
                            );
                            if !turn_public.is_empty() {
                                println!("  turn urls   : {}", turn_public.join(", "));
                                println!("  turn auth   : credentials in interface.json");
                            } else {
                                println!(
                                    "  turn local only — set --turn-url or open UDP {} to peers",
                                    public_ip
                                );
                            }
                            println!(
                                "  note: free trycloudflare cannot front UDP TURN; port-forward 3478 for WAN. \
                                 Without TURN, clients use STUN + host ICE; call signaling still uses fabric."
                            );
                            _turn_guard = Some(srv);
                        }
                        Ok(None) => {}
                        Err(e) => {
                            eprintln!("⚠ circle TURN failed to start: {e:#}");
                            eprintln!(
                                "  clients fall back to STUN + host ICE; call signaling still hairpins over fabric."
                            );
                        }
                    }
                }

                match &public {
                    Some(url) => println!("  public URL : {url}"),
                    None => println!(
                        "  reachable at http://<this-host>:{port} — options:\n\
                            manual:  --http-url https://relay.example.com  (you run tunnel/proxy)\n\
                            bundled: --http-url https://… --tunnel-token <token>\n\
                            free:    omit --http-url (trycloudflare) or --no-tunnel for LAN only"
                    ),
                }
                if path_routed {
                    println!(
                        "  front door  : path proxy :{front_port} (CF/Manual origin → this port)"
                    );
                    println!(
                        "  probe       : GET http://127.0.0.1:{front_port}/_haven  (route table JSON)"
                    );
                }
                // The bearer token is a secret: keep it out of stdout/journald. It is in interface.json (below).
                println!("  http token : (see \"token\" in interface.json)");

                // Write a paste-ready interface blob so the app learns media URL + DERP fabric +
                // TURN in one adopt (then re-announces frame 19 to the circle). Also on disk.
                // Advertised URLs: the public tunnel FIRST (works from anywhere), then any LAN
                // address.
                //
                // A relay used to advertise ONLY its tunnel hostname, which made the most common
                // real-world case the most broken one: two phones and the relay all sitting on the
                // same Wi-Fi, the relay answering on :8674 the whole time, and neither phone able
                // to use it because the only address they had was a free-tunnel hostname that
                // rotates on every relay restart (and that a system resolver may refuse while a
                // browser resolves it fine). Peers try each URL in turn, so publishing the LAN
                // address costs nothing off-network and makes same-network delivery immediate —
                // no tunnel, no public DNS, no rotation to chase.
                //
                // Inside a container `primary_lan_ip()` returns the bridge address (172.x), which
                // is useless to anyone else, so a containerized deployment must state its host
                // address explicitly via HAVEN_RELAY_LAN_URLS (comma-separated).
                // https everywhere: a plain-http URL is advertised only when it is local-only (LAN or
                // loopback). A public address given as http is NOT handed to members; say so.
                let mut dropped_http = false;
                let mut urls: Vec<String> = public
                    .as_ref()
                    .filter(|u| {
                        let ok = haven_net::origin::advertisable_url(u);
                        dropped_http |= !ok;
                        ok
                    })
                    .map(|u| vec![u.clone()])
                    .unwrap_or_default();
                for extra in std::env::var("HAVEN_RELAY_LAN_URLS").unwrap_or_default().split(',') {
                    let e = extra.trim();
                    if !e.is_empty() && !haven_net::origin::advertisable_url(e) {
                        dropped_http = true;
                    } else if !e.is_empty() && !urls.iter().any(|u| u == e) {
                        urls.push(e.to_string());
                    }
                }
                if !in_container() {
                    if let Some(ip) = primary_lan_ip() {
                        // Only a door that is really listening on the LAN address is advertised: a relay
                        // bound to loopback (behind its own proxy or tunnel) must not hand peers a URL
                        // that nothing answers, because they adopt the document's URLs as the new set.
                        if let Some(lan) = lan_url_for_bind(bind, &ip, port) {
                            if !urls.iter().any(|u| u == &lan) { urls.push(lan); }
                        }
                    }
                }
                if dropped_http {
                    println!(
                        "⚠ a plain-http public URL was NOT advertised (https only, except LAN/loopback). \
                         Put a TLS front in front of it (tunnel or proxy) and use its https URL."
                    );
                }
                if urls.len() > 1 {
                    println!("  also on LAN : {}", urls[1..].join(", "));
                }
                let mut interface = serde_json::json!({
                    "node": my_hex,
                    "urls": urls,
                    "token": cfg.http_token,
                    "derp": derp_public
                        .clone()
                        .filter(|u| haven_net::origin::advertisable_url(u))
                        .unwrap_or_default(),
                });
                if !turn_public.is_empty() {
                    interface["turn"] = serde_json::json!(turn_public);
                    interface["turnUser"] = serde_json::json!(turn_user);
                    interface["turnPass"] = serde_json::json!(turn_pass);
                }
                let path = cfg.data_dir.join("interface.json");
                if let Ok(bytes) = serde_json::to_vec_pretty(&interface) {
                    write_private(&path, &bytes);
                }
                let turn_refresh_base = interface.clone();
                // The interface carries the HTTP token and the TURN password, so it is written to
                // the (private) data dir only — never printed, since stdout of a service ends up in
                // a journal or a container log.
                println!("\n  ── to connect Haven by interface (Storage → Connect external relay) ──");
                println!("  paste the contents of {}", path.display());
                // ALSO publish the interface into the relay's own blob store under the reserved
                // key, generation-stamped. A client that can still dial us over iroh fetches this
                // to learn the CURRENT front door (free quick-tunnel URLs rotate on every restart,
                // and the paste-string flow only ever ran once at adopt time) and then re-announces
                // frame 19 to the circle — self-healing instead of "media waits forever while the
                // blob sits right here". Served read-only behind the members-only gate
                // (`blob_forbidden`), the same audience the sealed announces already reach.
                interface["v"] = serde_json::json!(1);
                interface["gen"] = serde_json::json!(
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.as_millis() as u64)
                        .unwrap_or(0)
                );
                if let Ok(bytes) = serde_json::to_vec(&interface) {
                    if node.relay_local_put(haven_net::blobstore::RELAY_INTERFACE_KEY, &bytes) {
                        println!("  interface  : published to fleet/members over the relay channel");
                    }
                }
                // TURN credentials are time-limited: re-mint and re-publish well before they lapse,
                // so members who fetch the interface always get a usable pair.
                if !turn_public.is_empty() {
                    let node = node.clone();
                    let mut base = turn_refresh_base;
                    let secret = cfg.turn_token.clone();
                    let path = path.clone();
                    tokio::spawn(async move {
                        loop {
                            tokio::time::sleep(haven_net::CREDENTIAL_REFRESH).await;
                            let (u, p) = haven_net::mint_credentials(
                                &secret,
                                haven_net::DEFAULT_TURN_USER,
                                haven_net::CREDENTIAL_TTL,
                            );
                            base["turnUser"] = serde_json::json!(u);
                            base["turnPass"] = serde_json::json!(p);
                            if let Ok(bytes) = serde_json::to_vec_pretty(&base) {
                                write_private(&path, &bytes);
                            }
                            let mut published = base.clone();
                            published["v"] = serde_json::json!(1);
                            published["gen"] = serde_json::json!(
                                std::time::SystemTime::now()
                                    .duration_since(std::time::UNIX_EPOCH)
                                    .map(|d| d.as_millis() as u64)
                                    .unwrap_or(0)
                            );
                            if let Ok(bytes) = serde_json::to_vec(&published) {
                                node.relay_local_put(haven_net::blobstore::RELAY_INTERFACE_KEY, &bytes);
                            }
                        }
                    });
                }
            }
        }
        StoreBackend::S3 | StoreBackend::Rclone { .. } => {
            // Opt-in: rclone serve s3 (local dir or a named remote) over haven/s3/1.
            let s3_local: SocketAddr = SocketAddr::from(([127, 0, 0, 1], cfg.s3_port));
            match start_rclone(&cfg, s3_local) {
                Ok(child) => {
                    _rclone_guard = Some(child);
                    tokio::time::sleep(std::time::Duration::from_millis(500)).await;
                    // The S3 tunnel gets its OWN derived identity: a second endpoint under the
                    // RELAY'S key would steal the DERP registration (same-key second-endpoint bug)
                    // and make both flap unreachable. Deterministic (seed-derived), so the printed
                    // volunteer_node_id is stable across restarts.
                    let s3_id = Identity::from_seed(&derive_subseed(&cfg.seed, b"haven-relay/s3/1"));
                    // Only the circles' members may use the tunnel (a raw splice to rclone).
                    let s3_members: std::collections::HashSet<String> =
                        all_members.iter().map(|m| m.to_lowercase()).collect();
                    let s3 = S3Server::spawn(s3_id.node_secret_bytes(), s3_local, move |p| s3_members.contains(p))
                        .await
                        .map_err(|e| anyhow!("start s3-over-iroh: {e}"))?;
                    match &cfg.backend {
                        StoreBackend::Rclone { remote } => println!(
                            "✓ media store live — rclone serve s3 of remote '{}' on 127.0.0.1:{} over iroh (haven/s3/1).",
                            remote, cfg.s3_port
                        ),
                        _ => println!(
                            "✓ media store live — rclone serve s3 on 127.0.0.1:{} over iroh (haven/s3/1).",
                            cfg.s3_port
                        ),
                    }
                    println!("  storage node id (volunteer_node_id): {}", s3.node_id_hex());
                    _s3_guard = Some(s3);
                }
                Err(e) => {
                    eprintln!("⚠ media store disabled: {e}");
                    eprintln!("  (install rclone, or drop the --s3/--rclone-remote flag to use the local-disk store.)");
                }
            }
        }
        StoreBackend::None => {
            println!("• media store-and-forward disabled (--no-storage).");
        }
    }

    println!("\n═══════════════════════════════════════════════════════════════");
    println!("✓ Relay online. The Haven app already knows this relay from the link;");
    println!("  if it asks, the relay's node id (public routing data, not a secret) is:");
    println!("     {my_hex}");
    println!("  The relay only ever moves ciphertext. Stop with Ctrl-C.");
    println!("═══════════════════════════════════════════════════════════════\n");

    // Self health check (feeds `haven-relay health` + the post-update probation) and the
    // signed auto-updater. Both only ever print this relay's own state/version events.
    {
        let probe = crate::health::Probe { http_addr: health_http, node: Some(relay.node()), store: health_store };
        let data_dir = cfg.data_dir.clone();
        crate::health::spawn(probe, cfg.data_dir.clone(), move || {
            if probation {
                crate::update::confirm_healthy(&data_dir);
            }
        });
        crate::update::spawn_loop(cfg.data_dir.clone(), cfg.maintenance.update_channel, cfg.maintenance.update_interval);
    }

    // Idle until Ctrl-C / SIGTERM (docker stop, systemctl stop) or an update restart; the relay's
    // accept/forward loops run in the background. Returning drops the guards, so cloudflared /
    // rclone children are stopped cleanly instead of orphaned.
    let _ = (&relay, &_quick_tunnel, &_derp_tunnel, &_derp_guard, &_turn_guard);
    let restart = tokio::select! {
        _ = tokio::signal::ctrl_c() => false,
        _ = sigterm() => false,
        _ = crate::update::restart_requested() => true,
    };
    println!("{}", if restart { "▸ restarting into the update." } else { "▸ shutting down." });
    Ok(restart)
}

#[cfg(unix)]
async fn sigterm() {
    match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
        Ok(mut s) => {
            s.recv().await;
        }
        Err(_) => std::future::pending::<()>().await,
    }
}

#[cfg(not(unix))]
async fn sigterm() {
    std::future::pending::<()>().await
}

/// This machine's primary LAN IPv4 (UDP-connect trick — no packet is actually sent).
/// Are we running inside a container (Docker/containerd/podman)? A container's own network view
/// (bridge address) must never be advertised to clients as a reachable TURN host.
/// The LAN URL a relay may advertise for its plain-http door, or `None` when that door is not
/// reachable at the LAN address. `bind` is the `--http` address as given (`host:port`).
/// * wildcard (`0.0.0.0`, `::`, or no host): listening on every interface, so the LAN address works;
/// * the LAN address itself: works;
/// * loopback or any other address: the LAN address would be refused, so nothing is advertised.
pub(crate) fn lan_url_for_bind(bind: &str, lan_ip: &str, port: u16) -> Option<String> {
    let host = bind.rsplit_once(':').map(|(h, _)| h.trim_matches(['[', ']'])).unwrap_or("");
    let listens_on_lan = match host.parse::<std::net::IpAddr>() {
        Ok(ip) => ip.is_unspecified() || ip.to_string() == lan_ip,
        Err(_) => host.is_empty(),
    };
    listens_on_lan.then(|| format!("http://{lan_ip}:{port}"))
}

fn in_container() -> bool {
    if std::path::Path::new("/.dockerenv").exists() || std::path::Path::new("/run/.containerenv").exists() {
        return true;
    }
    std::fs::read_to_string("/proc/1/cgroup")
        .map(|s| s.contains("docker") || s.contains("containerd") || s.contains("kubepods"))
        .unwrap_or(false)
}

fn primary_lan_ip() -> Option<String> {
    let s = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
    s.connect("8.8.8.8:80").ok()?;
    let ip = s.local_addr().ok()?.ip();
    if ip.is_loopback() {
        return None;
    }
    Some(ip.to_string())
}

/// Second free trycloudflare for the DERP bind (media already has its own origin).
fn start_quick_tunnel_for_port(port: u16, cfg: &Config) -> Result<haven_net::cfquicktunnel::QuickTunnel> {
    use haven_net::cfquicktunnel::{ensure_cloudflared, executable_dir, QuickTunnel, TunnelSpec};
    let local = format!("http://127.0.0.1:{port}");
    let mut search = Vec::new();
    if let Ok(exe_dir) = executable_dir() {
        search.push(exe_dir.clone());
    }
    search.push(cfg.data_dir.join("bin"));
    let install = executable_dir()
        .ok()
        .filter(|d| {
            std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(d.join(".haven-write-test"))
                .map(|f| {
                    drop(f);
                    let _ = std::fs::remove_file(d.join(".haven-write-test"));
                    true
                })
                .unwrap_or(false)
        })
        .unwrap_or_else(|| cfg.data_dir.join("bin"));
    let bin = ensure_cloudflared(&search, &install, true)?;
    QuickTunnel::start_spec(&bin, TunnelSpec::Quick { local_http: local })
}

enum FrontDoorRun {
    Spawned(haven_net::cfquicktunnel::QuickTunnel),
    AnnounceOnly(String),
    LanOnly,
}

/// Apply front-door mode: manual announce-only, or spawn bundled cloudflared.
fn start_front_door(port: u16, cfg: &Config) -> Result<FrontDoorRun> {
    use haven_net::cfquicktunnel::{
        ensure_cloudflared, executable_dir, resolve_front_door, FrontDoorAction, FrontDoorMode,
        QuickTunnel,
    };
    let local = format!("http://127.0.0.1:{port}");
    // CLI flags: --http-url alone → Manual; + token → Bundled; neither → Auto.
    let mode = if cfg.tunnel_token.as_ref().map(|t| !t.is_empty()).unwrap_or(false) {
        FrontDoorMode::Bundled
    } else if cfg.http_url.as_ref().map(|u| !u.is_empty()).unwrap_or(false) {
        FrontDoorMode::Manual
    } else {
        FrontDoorMode::Auto
    };
    match resolve_front_door(
        mode,
        cfg.http_url.as_deref(),
        cfg.tunnel_token.as_deref(),
        cfg.auto_tunnel,
        &local,
    )? {
        FrontDoorAction::AnnounceOnly { public_url } => Ok(FrontDoorRun::AnnounceOnly(public_url)),
        FrontDoorAction::LanOnly => Ok(FrontDoorRun::LanOnly),
        FrontDoorAction::Spawn(spec) => {
            let mut search = Vec::new();
            if let Ok(exe_dir) = executable_dir() {
                search.push(exe_dir.clone());
            }
            search.push(cfg.data_dir.join("bin"));
            let install = executable_dir()
                .ok()
                .filter(|d| {
                    std::fs::OpenOptions::new()
                        .create(true)
                        .append(true)
                        .open(d.join(".haven-write-test"))
                        .map(|f| {
                            drop(f);
                            let _ = std::fs::remove_file(d.join(".haven-write-test"));
                            true
                        })
                        .unwrap_or(false)
                })
                .unwrap_or_else(|| cfg.data_dir.join("bin"));
            let bin = ensure_cloudflared(&search, &install, true)?;
            Ok(FrontDoorRun::Spawned(QuickTunnel::start_spec(&bin, spec)?))
        }
    }
}

/// Launch `rclone serve s3` bound to loopback only (never a public interface), with
/// hardened, low-noise flags. The source is either a named rclone remote (so rclone owns
/// the provider auth — Haven holds no OAuth) or a plain local data dir. Returns a
/// kill-on-drop guard.
fn start_rclone(cfg: &Config, addr: SocketAddr) -> Result<RcloneChild> {
    let bin = cfg.rclone_bin.clone().unwrap_or_else(|| "rclone".to_string());

    // Source path: a remote (`remote:path`) for the rclone backend, else a local dir.
    let source = match &cfg.backend {
        StoreBackend::Rclone { remote } => remote.clone(),
        _ => {
            let data = cfg.data_dir.join("store");
            std::fs::create_dir_all(&data).map_err(|e| anyhow!("create store dir: {e}"))?;
            data.to_string_lossy().to_string()
        }
    };

    // The source is handed to rclone as a positional argument: anything that reads as a flag, or
    // carries control characters, is refused rather than interpreted.
    if !rclone_source_ok(&source) {
        return Err(anyhow!("refusing an rclone remote that starts with '-' or contains control characters"));
    }

    // Stable per-relay S3 creds (the tunnel is the real auth; these just satisfy rclone). Derived
    // one-way from the seed under their own label — never a slice of the seed itself — and handed
    // over in the environment, not on the command line every local user can read.
    let (key, secret) = rclone_credentials(&cfg.seed);

    let mut cmd = Command::new(&bin);
    cmd.arg("serve")
        .arg("s3")
        .arg(&source)
        .arg("--addr")
        .arg(addr.to_string()) // loopback only
        .env("RCLONE_AUTH_KEY", format!("{key},{secret}"))
        // Hardened / quiet: no request log, no transaction log.
        .arg("--log-level")
        .arg("ERROR")
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    if let Some(conf) = &cfg.rclone_config {
        cmd.arg("--config").arg(conf);
    }

    let child = cmd.spawn().map_err(|e| anyhow!("spawn rclone ({bin}): {e}"))?;
    Ok(RcloneChild(child))
}

/// May `source` be passed to rclone as its positional path/remote argument?
fn rclone_source_ok(source: &str) -> bool {
    !source.is_empty() && !source.starts_with('-') && !source.chars().any(|c| c.is_control())
}

/// rclone's S3 access key and secret for this relay: a keyed derivation of the seed with a domain
/// label, so neither reveals anything about the seed (the relay's identity).
fn rclone_credentials(seed: &[u8; 32]) -> (String, String) {
    let k = blake3::derive_key("haven-relay 2026 rclone s3 auth-key v1", seed);
    let h = hex32(&k);
    (format!("haven{}", &h[..18]), h[18..50].to_string())
}

/// Write `bytes` to `path` readable by the owner only (it holds credentials), atomically.
fn write_private(path: &std::path::Path, bytes: &[u8]) {
    let tmp = path.with_extension("tmp");
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let ok = opts.open(&tmp).and_then(|mut f| {
        use std::io::Write;
        f.write_all(bytes)?;
        f.sync_all()
    });
    if ok.is_ok() && std::fs::rename(&tmp, path).is_ok() {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
        }
    } else {
        let _ = std::fs::remove_file(&tmp);
    }
}

fn hex32(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// Derive a deterministic sub-identity seed from the relay seed for an auxiliary endpoint (the S3
/// tunnel), so it never shares the relay's node id — two live endpoints under one key fight over
/// the DERP home-relay registration and both flap unreachable.
fn derive_subseed(seed: &[u8; 32], label: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut h = Sha256::new();
    h.update(seed);
    h.update(label);
    h.finalize().into()
}

/// The mesh scheduler: ONE independent pull loop per sibling, plus a supervisor that keeps the set
/// of loops in step with who our siblings are (`peers`, re-read every `interval` and at once on
/// `kick`).
///
/// It used to be a single loop that pulled from every sibling in parallel and then waited for ALL
/// of them before sleeping. That made the mesh's cadence the cadence of its SLOWEST sibling: one
/// pull that crawled — a sibling a member taught that is no relay at all, an in-app relay on a
/// busy phone, a dial walking out its timeout — held every healthy sibling's next pull hostage
/// for up to the full pull timeout. e2e `multirelay` ("R_A pulls a fresh key from its sibling
/// R_C") measured it: 72 s against a run-over-run median of 17 s for a key sitting on a local
/// sibling. Now a slow sibling only ever delays itself.
///
/// `kick` (a member taught us a sibling new for some circle) re-reads the sibling set at once —
/// a brand-new sibling's loop starts with an immediate pull — and wakes every existing loop, since
/// teaching also lifts their dial cooldowns. A sibling that drops out of `peers` has its loop
/// aborted on the next supervisor pass.
fn spawn_mesh<P, F, Fut>(
    me: String,
    peers: P,
    pull: F,
    kick: Option<std::sync::Arc<tokio::sync::Notify>>,
    interval: std::time::Duration,
) -> tokio::task::JoinHandle<()>
where
    P: Fn() -> Vec<String> + Send + 'static,
    F: Fn(String) -> Fut + Send + Sync + Clone + 'static,
    Fut: std::future::Future<Output = ()> + Send + 'static,
{
    use std::collections::HashMap;
    use std::sync::Arc;
    use tokio::sync::Notify;

    struct SiblingLoop {
        task: tokio::task::JoinHandle<()>,
        wake: Arc<Notify>,
    }
    impl Drop for SiblingLoop {
        fn drop(&mut self) {
            self.task.abort();
        }
    }

    tokio::spawn(async move {
        let mut loops: HashMap<String, SiblingLoop> = HashMap::new();
        loop {
            let mut want = peers();
            want.retain(|p| p != &me); // never dial ourselves — self-connect guard
            loops.retain(|p, _| want.contains(p)); // drop → abort
            for peer in want {
                if loops.contains_key(&peer) {
                    continue;
                }
                let wake = Arc::new(Notify::new());
                let (w, pull) = (wake.clone(), pull.clone());
                let p = peer.clone();
                let task = tokio::spawn(async move {
                    loop {
                        pull(p.clone()).await;
                        tokio::select! {
                            _ = tokio::time::sleep(interval) => {}
                            _ = w.notified() => {}
                        }
                    }
                });
                loops.insert(peer, SiblingLoop { task, wake });
            }
            match &kick {
                Some(k) => {
                    tokio::select! {
                        _ = tokio::time::sleep(interval) => {}
                        _ = k.notified() => {
                            for l in loops.values() {
                                l.wake.notify_one();
                            }
                        }
                    }
                }
                None => tokio::time::sleep(interval).await,
            }
        }
    })
}

#[cfg(test)]
mod credential_tests {
    use super::{hex32, rclone_credentials, write_private};

    /// The rclone credentials are stable per relay and share no substring with the seed's hex.
    #[test]
    fn rclone_credentials_are_derived_not_sliced() {
        let seed = [0x5au8; 32];
        let (k, s) = rclone_credentials(&seed);
        assert_eq!((k.clone(), s.clone()), rclone_credentials(&seed));
        let seed_hex = hex32(&seed);
        assert!(!seed_hex.contains(&k["haven".len()..]));
        assert!(!seed_hex.contains(&s));
        assert_ne!(rclone_credentials(&[0x5bu8; 32]), (k, s));
    }

    #[cfg(unix)]
    #[test]
    fn interface_file_is_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let p = std::env::temp_dir().join(format!("haven-iface-{}.json", std::process::id()));
        write_private(&p, b"{}");
        assert_eq!(std::fs::read(&p).unwrap(), b"{}");
        assert_eq!(std::fs::metadata(&p).unwrap().permissions().mode() & 0o777, 0o600);
        let _ = std::fs::remove_file(&p);
    }
}

#[cfg(test)]
mod mesh_tests {
    use super::spawn_mesh;
    use std::collections::HashMap;
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    type Counts = Arc<Mutex<HashMap<String, usize>>>;

    fn counting_pull(counts: Counts, slow: &'static str) -> impl Fn(String) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> + Send + Sync + Clone + 'static {
        move |peer: String| {
            let counts = counts.clone();
            Box::pin(async move {
                *counts.lock().unwrap().entry(peer.clone()).or_default() += 1;
                if peer == slow {
                    tokio::time::sleep(Duration::from_secs(3600)).await;
                }
            })
        }
    }

    /// The gate-9 regression: a sibling whose pull never finishes must not stop a healthy
    /// sibling being pulled on its own cadence.
    #[tokio::test]
    async fn a_slow_sibling_never_delays_a_healthy_one() {
        let counts: Counts = Arc::default();
        let h = spawn_mesh(
            "me".into(),
            || vec!["me".to_string(), "slow".to_string(), "fast".to_string()],
            counting_pull(counts.clone(), "slow"),
            None,
            Duration::from_millis(40),
        );
        tokio::time::sleep(Duration::from_millis(500)).await;
        h.abort();
        let c = counts.lock().unwrap().clone();
        assert!(c.get("fast").copied().unwrap_or(0) >= 5, "healthy sibling starved: {c:?}");
        assert_eq!(c.get("slow").copied(), Some(1), "the stuck pull is still the first one: {c:?}");
        assert_eq!(c.get("me"), None, "never dials itself: {c:?}");
    }

    /// A newly taught sibling is pulled at once on the kick, not on the next tick.
    #[tokio::test]
    async fn a_kick_pulls_a_newly_taught_sibling_at_once() {
        let counts: Counts = Arc::default();
        let siblings = Arc::new(Mutex::new(vec!["a".to_string()]));
        let kick = Arc::new(tokio::sync::Notify::new());
        let s = siblings.clone();
        let h = spawn_mesh(
            "me".into(),
            move || s.lock().unwrap().clone(),
            counting_pull(counts.clone(), ""),
            Some(kick.clone()),
            Duration::from_secs(3600),
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(counts.lock().unwrap().get("a").copied(), Some(1));
        siblings.lock().unwrap().push("b".into());
        kick.notify_one();
        tokio::time::sleep(Duration::from_millis(100)).await;
        let c = counts.lock().unwrap().clone();
        h.abort();
        assert_eq!(c.get("b").copied(), Some(1), "taught sibling pulled on the kick: {c:?}");
        assert_eq!(c.get("a").copied(), Some(2), "the kick also wakes existing siblings: {c:?}");
    }
}

#[cfg(test)]
mod rclone_args_tests {
    use super::*;

    #[test]
    fn rclone_source_cannot_be_read_as_a_flag() {
        assert!(rclone_source_ok("mydrive:haven"));
        assert!(rclone_source_ok("/home/me/.haven-relay/store"));
        assert!(!rclone_source_ok("--config=/etc/shadow"));
        assert!(!rclone_source_ok("-v"));
        assert!(!rclone_source_ok(""));
        assert!(!rclone_source_ok("remote:a\nb"));
    }

    #[test]
    fn the_s3_listener_is_loopback_and_the_credentials_never_leave_the_environment() {
        let src = include_str!("runner.rs");
        let body = &src[src.find("fn start_rclone").unwrap()..src.find("fn rclone_source_ok").unwrap()];
        assert!(body.contains(".env(\"RCLONE_AUTH_KEY\""), "credentials go in the environment");
        assert!(!body.contains("--auth-key"), "never on the command line");
        let call = &src[src.find("start_rclone(&cfg").unwrap()..];
        assert!(call.contains("[127, 0, 0, 1]") || src.contains("SocketAddr::from(([127, 0, 0, 1], cfg.s3_port))"));
    }
}

#[cfg(test)]
mod lan_url_tests {
    use super::lan_url_for_bind;

    #[test]
    fn a_wildcard_bind_is_reachable_on_the_lan_address() {
        assert_eq!(lan_url_for_bind("0.0.0.0:8674", "192.168.1.9", 8674).as_deref(), Some("http://192.168.1.9:8674"));
        assert_eq!(lan_url_for_bind("[::]:8674", "192.168.1.9", 8674).as_deref(), Some("http://192.168.1.9:8674"));
        assert_eq!(lan_url_for_bind(":8674", "192.168.1.9", 8674).as_deref(), Some("http://192.168.1.9:8674"));
    }

    #[test]
    fn binding_the_lan_address_itself_is_reachable() {
        assert_eq!(lan_url_for_bind("192.168.1.9:8674", "192.168.1.9", 8674).as_deref(), Some("http://192.168.1.9:8674"));
    }

    #[test]
    fn a_loopback_or_other_bind_advertises_no_lan_url() {
        assert_eq!(lan_url_for_bind("127.0.0.1:18684", "192.168.64.11", 18684), None);
        assert_eq!(lan_url_for_bind("[::1]:8674", "192.168.1.9", 8674), None);
        assert_eq!(lan_url_for_bind("10.9.9.9:8674", "192.168.1.9", 8674), None);
    }
}

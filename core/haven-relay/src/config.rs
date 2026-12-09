//! Relay configuration: parsed from CLI flags or a JSON config file, plus a persisted
//! identity seed so the relay's node id is stable across restarts (a circle keeps
//! pointing at the same relay).

use std::path::{Path, PathBuf};

use anyhow::{anyhow, Result};
use rand::rngs::SysRng;
use rand::TryRng;
use serde::{Deserialize, Serialize};

use crate::link::RelayLink;

/// Which media store-and-forward backend the relay serves.
///
/// * [`Local`](StoreBackend::Local) — the **default**: serve sealed blobs straight from a
///   local directory over the native `haven/blob/1` mailbox. Zero external dependencies,
///   nothing public, the headline "just run it" mode.
/// * [`Rclone`](StoreBackend::Rclone) — opt-in: run `rclone serve s3` against a named
///   rclone remote (any of rclone's ~70 backends) and expose it over `haven/s3/1`. rclone
///   owns the provider auth; Haven never holds a provider OAuth token.
/// * [`S3`](StoreBackend::S3) — opt-in: run `rclone serve s3` against a plain local data
///   dir (the classic store-and-forward) and expose it over `haven/s3/1`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StoreBackend {
    /// Serve sealed blobs from a local directory over `haven/blob/1`.
    Local,
    /// Serve an rclone remote (`<remote>:<path>`) over `haven/s3/1` via `rclone serve s3`.
    Rclone { remote: String },
    /// Serve a local data dir over `haven/s3/1` via `rclone serve s3`.
    S3,
    /// No media store; connection relay only.
    None,
}

/// Fully-resolved runtime configuration.
pub struct Config {
    /// The circle this relay serves (parsed from the link).
    pub link: RelayLink,
    /// Where the persisted identity seed + local store live.
    pub data_dir: PathBuf,
    /// 32-byte identity seed (loaded or freshly generated, then persisted).
    pub seed: [u8; 32],
    /// Which media store backend to run (or `None` for relay-only).
    pub backend: StoreBackend,
    /// Loopback port for the local `rclone serve s3` (S3 / rclone backends only).
    pub s3_port: u16,
    /// Path to the `rclone` binary (falls back to PATH lookup at run time).
    pub rclone_bin: Option<String>,
    /// Optional explicit rclone.conf path (so a remote resolves without env wrangling).
    pub rclone_config: Option<String>,
    /// Sibling relay node ids (64-hex) to mesh-replicate the mailbox with — every ~30s this
    /// relay pulls any sealed blob a peer holds that it lacks (and vice-versa, as peers do the
    /// same), so the circle's mailbox self-heals and any relay can join/leave freely. Only the
    /// local-disk store backend meshes (S3/rclone backends are external). `--peer <hex>` (repeatable).
    pub peers: Vec<String>,
    /// Bind address for the plain-HTTP blob interface — the DEFAULT cross-NAT media transport
    /// (the iroh blob ALPN drops datagrams on pure-relay cross-NAT paths). `None` = disabled
    /// (`--no-http`). Local-disk backend only.
    pub http_bind: Option<String>,
    /// Public URL clients should use to reach the HTTP interface (port-forward / reverse proxy /
    /// tunnel), e.g. `https://relay.example.com`. Printed for the operator to hand to circle
    /// members; defaults to the LAN address when unset.
    pub http_url: Option<String>,
    /// When true and `http_url` is unset, start a Cloudflare Quick Tunnel (`*.trycloudflare.com`)
    /// against the local HTTP interface so remote members can reach media without port-forwarding.
    /// Default ON for serious always-on deployments; `--no-tunnel` disables; `--http-url` wins
    /// unless `--tunnel-token` is also set (named custom domain).
    pub auto_tunnel: bool,
    /// Cloudflare Zero Trust tunnel **install token** (from the dashboard). With `--http-url`,
    /// runs bundled/downloaded cloudflared as a named connector for that stable domain.
    pub tunnel_token: Option<String>,
    /// Bearer token the HTTP interface requires (generated once, persisted next to the seed).
    pub http_token: String,
    /// Operator-chosen store retention (mailbox TTL override + optional media age/size
    /// limits). Defaults to today's behavior: 30-day mailbox TTL, media never deleted.
    pub retention: haven_net::blobstore::Retention,
    /// Embed open-source iroh-relay (DERP) so the circle can use this box as the transport
    /// fabric instead of n0. Default ON for local-disk always-on relays.
    pub derp_enabled: bool,
    /// Operator opt-out of the members-only DERP / call hairpin (default false: only circle
    /// members and their devices may use them). `--derp-open` / `HAVEN_RELAY_DERP_OPEN=1` /
    /// `"derp_open": true`.
    pub derp_open: bool,
    /// Accept the legacy (`Haven`, node-id-free) request signature. `--legacy-auth on|off` /
    /// `HAVEN_RELAY_LEGACY_AUTH` / `"legacy_auth"` decide when set. Otherwise it is on for a relay
    /// set up before `haven_net::httprelay::LEGACY_AUTH_DEFAULT_OFF_FROM` (2027-03-01; members on
    /// older apps may still need it) and off for a relay first set up on or after that date.
    pub legacy_auth: bool,
    /// Local bind for iroh-relay HTTP (TLS off — front door terminates). Default 127.0.0.1:3340.
    pub derp_bind: String,
    /// Public HTTPS URL for DERP (defaults to the media `http_url` / tunnel URL when empty).
    pub derp_url: Option<String>,
    /// Path proxy bind — single origin that routes by path to media + fabric.
    /// Default `127.0.0.1:8675`. `None` = disabled (`--no-proxy`).
    pub proxy_bind: Option<String>,
    /// Directory holding a build of the web client (`web-client/dist`) to serve under `/app/` on
    /// the path proxy, so circle members can link a browser as one of their devices. `None` (the
    /// default) = this relay offers no web access. Opt-in on purpose: whoever serves the page's
    /// code can change it (see docs/WEB-PARITY.md).
    pub web_app_dir: Option<PathBuf>,
    /// Web origins allowed to use this relay from a browser (CORS and WebSocket `Origin`), on top
    /// of the relay's own origin and loopback dev origins. `None` = the built-in default (the
    /// hosted web client); `Some(vec![])` = none beyond those. Set with `--web-origins a,b` or
    /// `web_origins` in the config file, so a self-hoster's own site is not locked out.
    pub web_origins: Option<Vec<String>>,
    /// Embed circle TURN for WebRTC ICE (default ON for local-disk). Own UDP socket.
    pub turn_enabled: bool,
    /// Local UDP bind for TURN (default 0.0.0.0:3478).
    pub turn_bind: String,
    /// IP advertised in TURN ALLOCATE responses (defaults to LAN IP / host of media URL).
    pub turn_public_ip: Option<String>,
    /// Explicit TURN URLs to announce (e.g. `turn:relay.example.com:3478`). Empty = suggest.
    pub turn_urls: Vec<String>,
    /// Long-lived TURN password (username `haven`), persisted like `http_token`.
    pub turn_token: String,
    /// Self-maintenance knobs (auto-update channel/interval, disk guard floor).
    pub maintenance: Maintenance,
}

/// Self-update + self-maintenance settings. Flag > environment > default.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Maintenance {
    /// `--auto-update off|stable|rc` / `HAVEN_RELAY_UPDATE_CHANNEL` (default stable).
    pub update_channel: crate::update::version::Channel,
    /// `--update-interval-hours N` / `HAVEN_RELAY_UPDATE_INTERVAL_HOURS` (default 6, 1–336).
    pub update_interval: std::time::Duration,
    /// `--min-free SIZE` / `HAVEN_RELAY_MIN_FREE` (default 1G; 0 disables the disk guard).
    pub min_free_bytes: u64,
}

/// `HAVEN_RELAY_UPDATE_CHANNEL`, if set and valid.
pub fn update_channel_from_env() -> Option<crate::update::version::Channel> {
    std::env::var("HAVEN_RELAY_UPDATE_CHANNEL")
        .ok()
        .and_then(|v| crate::update::version::Channel::parse(&v))
}

/// Fold flags (or config-file fields) and the environment into [`Maintenance`].
pub fn resolve_maintenance(
    channel: Option<String>,
    interval_hours: Option<String>,
    min_free: Option<String>,
    env: impl Fn(&str) -> Option<String>,
) -> Result<Maintenance> {
    use crate::update::version::Channel;
    let pick = |flag: Option<String>, var: &str| flag.or_else(|| env(var).filter(|v| !v.trim().is_empty()));
    let update_channel = match pick(channel, "HAVEN_RELAY_UPDATE_CHANNEL") {
        Some(c) => Channel::parse(&c).ok_or_else(|| anyhow!("--auto-update must be off, stable or rc (got '{c}')"))?,
        None => Channel::Stable,
    };
    let hours = match pick(interval_hours, "HAVEN_RELAY_UPDATE_INTERVAL_HOURS") {
        Some(h) => h
            .trim()
            .parse::<u64>()
            .ok()
            .filter(|h| (1..=24 * 14).contains(h))
            .ok_or_else(|| anyhow!("--update-interval-hours must be 1–336 (got '{h}')"))?,
        None => crate::update::DEFAULT_INTERVAL.as_secs() / 3600,
    };
    let min_free_bytes = match pick(min_free, "HAVEN_RELAY_MIN_FREE") {
        Some(s) => parse_size(&s)?,
        None => crate::diskguard::DEFAULT_MIN_FREE,
    };
    Ok(Maintenance {
        update_channel,
        update_interval: std::time::Duration::from_secs(hours * 3600),
        min_free_bytes,
    })
}

fn process_env(name: &str) -> Option<String> {
    std::env::var(name).ok()
}

/// On-disk JSON config (the `--config` form), all fields optional except `link`.
#[derive(Deserialize)]
struct FileConfig {
    link: String,
    #[serde(default)]
    data_dir: Option<String>,
    /// Backend: "local" (default), "s3", "rclone", or "none".
    #[serde(default)]
    storage: Option<String>,
    /// rclone remote name (implies the rclone backend), e.g. "mydrive:haven".
    #[serde(default)]
    rclone_remote: Option<String>,
    #[serde(default = "default_s3_port")]
    s3_port: u16,
    #[serde(default)]
    rclone_bin: Option<String>,
    #[serde(default)]
    rclone_config: Option<String>,
    /// Sibling relay node ids (64-hex) to mesh-replicate the mailbox with.
    #[serde(default)]
    peers: Option<Vec<String>>,
    /// HTTP blob-interface bind address ("0.0.0.0:8674" default; "off" disables).
    #[serde(default)]
    http_bind: Option<String>,
    /// Public URL for the HTTP interface (reverse proxy / port-forward / tunnel).
    #[serde(default)]
    http_url: Option<String>,
    /// Auto Cloudflare Quick Tunnel when http_url is unset (default true).
    #[serde(default)]
    auto_tunnel: Option<bool>,
    /// Cloudflare tunnel install token for a custom domain (pair with http_url).
    #[serde(default)]
    tunnel_token: Option<String>,
    /// Embed iroh-relay DERP (default true for local storage).
    #[serde(default)]
    derp: Option<bool>,
    #[serde(default)]
    derp_open: Option<bool>,
    #[serde(default)]
    legacy_auth: Option<bool>,
    #[serde(default)]
    derp_bind: Option<String>,
    #[serde(default)]
    derp_url: Option<String>,
    /// Path proxy bind (`127.0.0.1:8675` default; `"off"` disables).
    #[serde(default)]
    proxy_bind: Option<String>,
    /// Directory of the web client to serve under `/app/` (absent = no web access).
    #[serde(default)]
    web_app: Option<String>,
    /// Allowed web origins (absent = the built-in default).
    #[serde(default)]
    web_origins: Option<Vec<String>>,
    /// Embed TURN for WebRTC (default true for local storage).
    #[serde(default)]
    turn: Option<bool>,
    #[serde(default)]
    turn_bind: Option<String>,
    #[serde(default)]
    turn_public_ip: Option<String>,
    #[serde(default)]
    turn_urls: Option<Vec<String>>,
    /// Mailbox TTL override in days (default 30).
    #[serde(default)]
    mailbox_ttl_days: Option<u64>,
    /// Delete media not touched for this many days (0/absent = keep forever, the default).
    #[serde(default)]
    media_max_age_days: Option<u64>,
    /// Total-size cap on the media store, e.g. "50G" / "500M" (0/absent = unbounded).
    #[serde(default)]
    media_max_bytes: Option<String>,
    /// "off" | "stable" | "rc" (default stable).
    #[serde(default)]
    auto_update: Option<String>,
    /// Hours between update checks (default 6).
    #[serde(default)]
    update_interval_hours: Option<u64>,
    /// Disk-guard free-space floor, e.g. "1G" ("0" disables).
    #[serde(default)]
    min_free: Option<String>,
}

fn default_s3_port() -> u16 {
    8333
}

impl Config {
    /// Parse from `run` subcommand args.
    ///
    /// `--link` is optional: with no flags at all, a previously-persisted link is loaded
    /// from the data dir (`link.json`) so `haven-relay run` is a true zero-arg restart.
    /// When `--link` *is* given it is persisted, so the next run needs no arguments.
    pub fn from_args(args: &[String]) -> Result<Self> {
        // --config short-circuits to the file form.
        if let Some(path) = arg_value(args, "--config") {
            return Self::from_file(&path);
        }

        let data_dir = arg_value(args, "--data")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(default_data_dir()));

        // Resolve the link: explicit --link wins (and is persisted); otherwise reuse the
        // persisted one. This is what makes `haven-relay run` restart-safe with no args.
        let link = match arg_value(args, "--link") {
            Some(code) => {
                let link = RelayLink::parse(&code)?;
                save_link(&data_dir, &link)?;
                link
            }
            None => load_link(&data_dir).map_err(|_| {
                anyhow!(
                    "no --link given and no saved circle link in {} — run once with \
                     `--link <code>` (the code the Haven app shows you)",
                    data_dir.display()
                )
            })?,
        };

        let s3_port = arg_value(args, "--s3-port")
            .map(|v| v.parse::<u16>())
            .transpose()
            .map_err(|_| anyhow!("--s3-port must be a number"))?
            .unwrap_or(8333);
        let rclone_bin = arg_value(args, "--rclone");
        let rclone_config = arg_value(args, "--rclone-config");

        // Backend resolution (local-disk is the default).
        let backend = if args.iter().any(|a| a == "--no-storage") {
            StoreBackend::None
        } else if let Some(remote) = arg_value(args, "--rclone-remote") {
            StoreBackend::Rclone { remote }
        } else if args.iter().any(|a| a == "--s3") {
            StoreBackend::S3
        } else {
            StoreBackend::Local
        };

        // Repeatable `--peer <hex>` flags → sibling relays to mesh-replicate with.
        let peers: Vec<String> = args
            .windows(2)
            .filter(|w| w[0] == "--peer")
            .map(|w| w[1].trim().to_lowercase())
            .filter(|h| h.len() == 64)
            .collect();

        // HTTP blob interface: on by default (the default cross-NAT media transport);
        // `--no-http` disables, `--http <bind>` overrides the bind address.
        let http_bind = if args.iter().any(|a| a == "--no-http") {
            None
        } else {
            Some(arg_value(args, "--http").unwrap_or_else(|| DEFAULT_HTTP_BIND.to_string()))
        };
        let http_url = arg_value(args, "--http-url");
        // The token may come from the environment instead of the command line, where every local
        // user could read it in the process list (the container entrypoint passes it this way).
        let tunnel_token = arg_value(args, "--tunnel-token")
            .or_else(|| process_env("HAVEN_RELAY_TUNNEL_TOKEN"))
            .filter(|t| !t.trim().is_empty());
        // Auto quick-tunnel: ON by default when no explicit public URL. `--no-tunnel` disables;
        // `--tunnel` forces on even if a stale config said otherwise. Named tunnel (url+token)
        // does not need auto_quick.
        let auto_tunnel = if args.iter().any(|a| a == "--no-tunnel") {
            false
        } else if args.iter().any(|a| a == "--tunnel") {
            true
        } else {
            http_url.is_none() && tunnel_token.is_none()
        };

        // Operator-chosen retention. Absent/0 media limits = today's behavior (never delete).
        let retention = retention_from_args(args, process_env)?;

        // Haven fabric (iroh DERP): default ON for local-disk relays so a linked Mac/Linux/CLI
        // box can replace n0. `--no-derp` disables; `--derp-bind` / `--derp-url` override.
        let derp_enabled = if args.iter().any(|a| a == "--no-derp") {
            false
        } else if args.iter().any(|a| a == "--derp") {
            true
        } else {
            matches!(backend, StoreBackend::Local)
        };
        let derp_open = derp_open_from(args.iter().any(|a| a == "--derp-open"), process_env("HAVEN_RELAY_DERP_OPEN"));
        let legacy_auth_choice = legacy_auth_from(arg_value(args, "--legacy-auth"), process_env("HAVEN_RELAY_LEGACY_AUTH"), None)?;
        let derp_bind =
            arg_value(args, "--derp-bind").unwrap_or_else(|| "127.0.0.1:3340".to_string());
        let derp_url = arg_value(args, "--derp-url");

        // Path proxy: single origin that routes by path (media / fabric / status).
        // Default ON whenever HTTP is on. `--no-proxy` disables; `--proxy-bind` overrides.
        let proxy_bind = if args.iter().any(|a| a == "--no-proxy") || http_bind.is_none() {
            None
        } else {
            Some(
                arg_value(args, "--proxy-bind")
                    .unwrap_or_else(|| haven_net::DEFAULT_PATH_ROUTER_BIND.to_string()),
            )
        };

        // Web access: off unless the operator points at a built web client.
        let web_app_dir = arg_value(args, "--web-app").filter(|d| !d.trim().is_empty()).map(PathBuf::from);
        let web_origins = arg_value(args, "--web-origins").map(|v| parse_origin_list(&v));

        // Circle TURN (WebRTC ICE): default ON for local-disk. Own UDP socket (not a second Endpoint).
        let turn_enabled = if args.iter().any(|a| a == "--no-turn") {
            false
        } else if args.iter().any(|a| a == "--turn") {
            true
        } else {
            matches!(backend, StoreBackend::Local)
        };
        let turn_bind =
            arg_value(args, "--turn-bind").unwrap_or_else(|| "0.0.0.0:3478".to_string());
        let turn_public_ip = arg_value(args, "--turn-public-ip");
        let turn_urls: Vec<String> = args
            .windows(2)
            .filter(|w| w[0] == "--turn-url")
            .map(|w| w[1].trim().to_string())
            .filter(|u| u.starts_with("turn:") || u.starts_with("turns:"))
            .collect();

        let maintenance = resolve_maintenance(
            arg_value(args, "--auto-update"),
            arg_value(args, "--update-interval-hours"),
            arg_value(args, "--min-free"),
            process_env,
        )?;

        let seed = load_or_create_seed(&data_dir)?;
        let legacy_auth = legacy_auth_resolved(legacy_auth_choice, relay_created_ms(&data_dir));
        let http_token = load_or_create_http_token(&data_dir)?;
        let turn_token = load_or_create_turn_token(&data_dir)?;
        Ok(Self {
            link, data_dir, seed, backend, s3_port, rclone_bin, rclone_config, peers,
            http_bind, http_url, auto_tunnel, tunnel_token, http_token, retention,
            derp_enabled, derp_open, legacy_auth, derp_bind, derp_url, proxy_bind, web_app_dir, web_origins,
            turn_enabled, turn_bind, turn_public_ip, turn_urls, turn_token, maintenance,
        })
    }

    fn from_file(path: &str) -> Result<Self> {
        let raw = std::fs::read(path).map_err(|e| anyhow!("read config {path}: {e}"))?;
        let fc: FileConfig =
            serde_json::from_slice(&raw).map_err(|e| anyhow!("parse config {path}: {e}"))?;
        let link = RelayLink::parse(&fc.link)?;
        let data_dir = fc
            .data_dir
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(default_data_dir()));
        let seed = load_or_create_seed(&data_dir)?;
        let legacy_auth_choice = legacy_auth_from(None, process_env("HAVEN_RELAY_LEGACY_AUTH"), fc.legacy_auth)?;
        let legacy_auth = legacy_auth_resolved(legacy_auth_choice, relay_created_ms(&data_dir));

        let backend = match (fc.rclone_remote, fc.storage.as_deref()) {
            (Some(remote), _) => StoreBackend::Rclone { remote },
            (None, Some("none")) => StoreBackend::None,
            (None, Some("s3")) => StoreBackend::S3,
            (None, Some("rclone")) => {
                return Err(anyhow!("storage=\"rclone\" needs a rclone_remote"))
            }
            // "local" or unset → local-disk default.
            (None, _) => StoreBackend::Local,
        };

        // Persist the link so later zero-arg `haven-relay run` works too.
        save_link(&data_dir, &link)?;

        let http_bind = match fc.http_bind.as_deref() {
            Some("off") | Some("none") => None,
            Some(b) => Some(b.to_string()),
            None => Some(DEFAULT_HTTP_BIND.to_string()),
        };
        let http_token = load_or_create_http_token(&data_dir)?;
        let retention = resolve_retention(
            fc.mailbox_ttl_days,
            fc.media_max_age_days,
            fc.media_max_bytes.as_deref(),
        )?;
        let derp_enabled = fc.derp.unwrap_or(matches!(&backend, StoreBackend::Local));
        let derp_open = derp_open_from(fc.derp_open.unwrap_or(false), process_env("HAVEN_RELAY_DERP_OPEN"));
        let derp_bind = fc.derp_bind.unwrap_or_else(|| "127.0.0.1:3340".to_string());
        let derp_url = fc.derp_url.filter(|u| !u.trim().is_empty());
        let proxy_bind = match fc.proxy_bind.as_deref() {
            Some("off") | Some("none") => None,
            Some(b) => Some(b.to_string()),
            None if http_bind.is_some() => Some(haven_net::DEFAULT_PATH_ROUTER_BIND.to_string()),
            None => None,
        };
        let web_app_dir = fc.web_app.filter(|d| !d.trim().is_empty()).map(PathBuf::from);
        let web_origins = fc.web_origins.clone().map(|v| parse_origin_list(&v.join(",")));
        let turn_enabled = fc.turn.unwrap_or(matches!(&backend, StoreBackend::Local));
        let turn_bind = fc.turn_bind.unwrap_or_else(|| "0.0.0.0:3478".to_string());
        let turn_public_ip = fc.turn_public_ip.filter(|u| !u.trim().is_empty());
        let turn_urls = fc
            .turn_urls
            .unwrap_or_default()
            .into_iter()
            .map(|u| u.trim().to_string())
            .filter(|u| u.starts_with("turn:") || u.starts_with("turns:"))
            .collect();
        let turn_token = load_or_create_turn_token(&data_dir)?;
        let maintenance = resolve_maintenance(
            fc.auto_update.clone(),
            fc.update_interval_hours.map(|h| h.to_string()),
            fc.min_free.clone(),
            process_env,
        )?;
        Ok(Self {
            link,
            data_dir,
            seed,
            backend,
            s3_port: fc.s3_port,
            rclone_bin: fc.rclone_bin,
            rclone_config: fc.rclone_config,
            peers: fc
                .peers
                .unwrap_or_default()
                .into_iter()
                .map(|h| h.trim().to_lowercase())
                .filter(|h| h.len() == 64)
                .collect(),
            http_bind,
            http_url: fc.http_url.clone(),
            auto_tunnel: fc.auto_tunnel.unwrap_or(
                fc.http_url.is_none() && fc.tunnel_token.as_ref().map(|t| t.is_empty()).unwrap_or(true),
            ),
            tunnel_token: fc.tunnel_token.filter(|t| !t.trim().is_empty()),
            http_token,
            retention,
            derp_enabled,
            derp_open,
            legacy_auth,
            derp_bind,
            derp_url,
            proxy_bind,
            web_app_dir,
            web_origins,
            turn_enabled,
            turn_bind,
            turn_public_ip,
            turn_urls,
            turn_token,
            maintenance,
        })
    }
}

/// Retention from flags, falling back to the environment (flag > env > default), so Docker and
/// systemd operators set it the same way as every other knob:
/// `--mailbox-ttl-days` / `HAVEN_RELAY_MAILBOX_TTL_DAYS` (default 30),
/// `--media-max-age-days` / `HAVEN_RELAY_MEDIA_MAX_AGE_DAYS`, `--media-max-bytes` / `HAVEN_RELAY_MEDIA_MAX_BYTES`.
fn retention_from_args(args: &[String], env: impl Fn(&str) -> Option<String>) -> Result<haven_net::blobstore::Retention> {
    let pick = |flag: &str, var: &str| arg_value(args, flag).or_else(|| env(var).filter(|v| !v.trim().is_empty()));
    let days = |flag: &str, var: &str| -> Result<Option<u64>> {
        pick(flag, var).map(|v| v.trim().parse::<u64>().map_err(|_| anyhow!("{flag} must be a number (got '{v}')"))).transpose()
    };
    resolve_retention(
        days("--mailbox-ttl-days", "HAVEN_RELAY_MAILBOX_TTL_DAYS")?,
        days("--media-max-age-days", "HAVEN_RELAY_MEDIA_MAX_AGE_DAYS")?,
        pick("--media-max-bytes", "HAVEN_RELAY_MEDIA_MAX_BYTES").as_deref(),
    )
}

/// Fold the operator's raw retention knobs into a [`haven_net::blobstore::Retention`].
/// Absent (or 0) media limits mean "keep media forever" — exactly the pre-retention
/// behavior — so a config written before these knobs existed resolves identically.
fn resolve_retention(
    mailbox_ttl_days: Option<u64>,
    media_max_age_days: Option<u64>,
    media_max_bytes: Option<&str>,
) -> Result<haven_net::blobstore::Retention> {
    let mut retention = haven_net::blobstore::Retention::default();
    if let Some(days) = mailbox_ttl_days {
        // The mailbox TTL is not optional (0 would delete every event instantly on the
        // hourly sweep) — refuse rather than guess.
        if days == 0 {
            return Err(anyhow!("--mailbox-ttl-days must be at least 1 (default 30)"));
        }
        retention.mailbox_ttl = std::time::Duration::from_secs(days * 24 * 3600);
    }
    if let Some(days) = media_max_age_days {
        if days > 0 {
            retention.media_max_age = Some(std::time::Duration::from_secs(days * 24 * 3600));
        }
    }
    if let Some(size) = media_max_bytes {
        let bytes = parse_size(size)?;
        if bytes > 0 {
            retention.media_max_bytes = Some(bytes);
        }
    }
    apply_qa_gc_overrides(&mut retention);
    Ok(retention)
}

/// QA-only GC clock overrides (DEBUG builds only — a release relay ignores them entirely, so no
/// shipped relay can be told to shred its mailbox by an environment variable):
///
/// * `HAVEN_RELAY_QA_MAILBOX_TTL_SECS` — mailbox idle TTL in SECONDS (instead of days),
/// * `HAVEN_RELAY_QA_GC_GRACE_SECS`   — first-enable grace before the first sweep (default 48h),
/// * `HAVEN_RELAY_QA_GC_INTERVAL_SECS` — sweep interval (default hourly).
///
/// They exist for the e2e `multirelay` step, which has to watch a real sweep delete a mailbox key
/// and then prove the sibling relay's mesh pull does not bring it back — inside one run, not 30
/// days. See docs/QA.md ▸ multirelay.
#[cfg(debug_assertions)]
fn apply_qa_gc_overrides(retention: &mut haven_net::blobstore::Retention) {
    if qa_gc_overrides_from(retention, |name| std::env::var(name).ok()) {
        eprintln!(
            "⚠ QA GC clock (debug build): mailbox TTL {}s, grace {}s, sweep every {}s — never use this for real data.",
            retention.mailbox_ttl.as_secs(),
            retention.gc_grace.as_secs(),
            retention.gc_interval.as_secs()
        );
    }
}

/// The override itself, over an injected variable lookup so it is testable without touching the
/// process environment (which parallel tests share). True when anything was overridden.
#[cfg(debug_assertions)]
fn qa_gc_overrides_from(
    retention: &mut haven_net::blobstore::Retention,
    var: impl Fn(&str) -> Option<String>,
) -> bool {
    let secs = |name: &str| var(name).and_then(|v| v.trim().parse::<u64>().ok());
    let mut any = false;
    if let Some(s) = secs("HAVEN_RELAY_QA_MAILBOX_TTL_SECS").filter(|s| *s > 0) {
        retention.mailbox_ttl = std::time::Duration::from_secs(s);
        any = true;
    }
    if let Some(s) = secs("HAVEN_RELAY_QA_GC_GRACE_SECS") {
        retention.gc_grace = std::time::Duration::from_secs(s);
        any = true;
    }
    if let Some(s) = secs("HAVEN_RELAY_QA_GC_INTERVAL_SECS").filter(|s| *s > 0) {
        retention.gc_interval = std::time::Duration::from_secs(s);
        any = true;
    }
    any
}

#[cfg(not(debug_assertions))]
fn apply_qa_gc_overrides(_retention: &mut haven_net::blobstore::Retention) {}

/// Parse a human size — plain bytes or a K/M/G/T suffix (optionally with a trailing B),
/// decimal allowed: "50G", "500M", "1.5T", "1073741824". Powers of 1024.
pub fn parse_size(s: &str) -> Result<u64> {
    let up = s.trim().to_ascii_uppercase();
    let up = up.strip_suffix('B').unwrap_or(&up);
    let (num, mult) = match up.chars().last() {
        Some('K') => (&up[..up.len() - 1], 1u64 << 10),
        Some('M') => (&up[..up.len() - 1], 1u64 << 20),
        Some('G') => (&up[..up.len() - 1], 1u64 << 30),
        Some('T') => (&up[..up.len() - 1], 1u64 << 40),
        _ => (up, 1u64),
    };
    let v: f64 = num
        .trim()
        .parse()
        .map_err(|_| anyhow!("bad size '{s}' — use bytes or K/M/G/T, e.g. 50G or 500M"))?;
    if !v.is_finite() || v < 0.0 {
        return Err(anyhow!("bad size '{s}'"));
    }
    Ok((v * mult as f64) as u64)
}

/// Default bind for the HTTP blob interface.
pub const DEFAULT_HTTP_BIND: &str = "0.0.0.0:8674";

/// The HTTP bearer token, generated once and persisted (owner-only) next to the seed so the
/// relay's token — like its node id — is stable across restarts.
pub fn load_or_create_http_token(data_dir: &(impl AsRef<Path> + ?Sized)) -> Result<String> {
    load_or_create_hex_secret(data_dir, "http_token")
}

/// Long-lived TURN password (username `haven`), same persistence model as [`load_or_create_http_token`].
pub fn load_or_create_turn_token(data_dir: &(impl AsRef<Path> + ?Sized)) -> Result<String> {
    load_or_create_hex_secret(data_dir, "turn_token")
}

fn load_or_create_hex_secret(data_dir: &(impl AsRef<Path> + ?Sized), filename: &str) -> Result<String> {
    let dir = data_dir.as_ref();
    std::fs::create_dir_all(dir).map_err(|e| anyhow!("create {}: {e}", dir.display()))?;
    let path = dir.join(filename);
    if let Ok(raw) = std::fs::read_to_string(&path) {
        let tok = raw.trim().to_string();
        if !tok.is_empty() {
            return Ok(tok);
        }
    }
    let mut bytes = [0u8; 16];
    SysRng.try_fill_bytes(&mut bytes).expect("OS CSPRNG unavailable");
    let tok: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    write_owner_only(&path, tok.as_bytes()).map_err(|e| anyhow!("write {filename}: {e}"))?;
    Ok(tok)
}

/// Persisted circle link, so `haven-relay run` (no args) is restart-safe.
#[derive(Serialize, Deserialize)]
struct LinkFile {
    link: String,
}

fn link_path(data_dir: &Path) -> PathBuf {
    data_dir.join("link.json")
}

/// Persist the circle link to the data dir (owner-only).
pub fn save_link(data_dir: &Path, link: &RelayLink) -> Result<()> {
    std::fs::create_dir_all(data_dir).map_err(|e| anyhow!("create {}: {e}", data_dir.display()))?;
    let path = link_path(data_dir);
    let lf = LinkFile { link: link.to_uri() };
    write_owner_only(&path, &serde_json::to_vec_pretty(&lf)?).map_err(|e| anyhow!("write link: {e}"))?;
    Ok(())
}

/// Load the previously-persisted circle link.
pub fn load_link(data_dir: &Path) -> Result<RelayLink> {
    let raw = std::fs::read(link_path(data_dir)).map_err(|e| anyhow!("no saved link: {e}"))?;
    let lf: LinkFile = serde_json::from_slice(&raw).map_err(|e| anyhow!("saved link malformed: {e}"))?;
    RelayLink::parse(&lf.link)
}

/// Split a comma-separated origin list, keeping only `http(s)://host[:port]` entries.
fn parse_origin_list(v: &str) -> Vec<String> {
    v.split(',')
        .map(|o| o.trim().trim_end_matches('/').to_string())
        .filter(|o| o.starts_with("https://") || o.starts_with("http://"))
        .collect()
}

fn arg_value(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1).cloned())
}

/// Default data dir: `$HAVEN_RELAY_DIR` or `~/.haven-relay`.
pub fn default_data_dir() -> String {
    if let Ok(d) = std::env::var("HAVEN_RELAY_DIR") {
        return d;
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    format!("{home}/.haven-relay")
}

/// Persisted identity seed model: a fresh seed is generated once and saved with
/// owner-only permissions, so the relay's node id is stable across restarts.
#[derive(Serialize, Deserialize)]
struct SeedFile {
    seed_hex: String,
}

/// Load the relay's 32-byte identity seed, generating + persisting one on first run.
///
/// Order: `HAVEN_RELAY_SEED` env (64-hex) → `<data_dir>/identity.json` → generate + persist. The env
/// override exists specifically for Docker/Kubernetes, where a container recreated WITHOUT a durable
/// volume for `<data_dir>` would otherwise mint a brand-new node id on every restart (the identity
/// file lands in the ephemeral layer and is lost). Pinning the seed in the env keeps the relay's node
/// id — and therefore its address in every circle member's relay list — stable across restarts and
/// image updates, no volume required. Generate `openssl rand -hex 32`.
pub fn load_or_create_seed(data_dir: &(impl AsRef<Path> + ?Sized)) -> Result<[u8; 32]> {
    if let Ok(env_seed) = std::env::var("HAVEN_RELAY_SEED") {
        let trimmed = env_seed.trim();
        if !trimmed.is_empty() {
            match decode_hex32(trimmed) {
                Ok(bytes) => return Ok(bytes),
                Err(_) => return Err(anyhow!("HAVEN_RELAY_SEED must be exactly 64 hex chars (32 bytes)")),
            }
        }
    }

    let dir = data_dir.as_ref();
    std::fs::create_dir_all(dir).map_err(|e| anyhow!("create {}: {e}", dir.display()))?;
    let seed_path = dir.join("identity.json");

    if let Ok(raw) = std::fs::read(&seed_path) {
        if let Ok(sf) = serde_json::from_slice::<SeedFile>(&raw) {
            if let Ok(bytes) = decode_hex32(&sf.seed_hex) {
                return Ok(bytes);
            }
        }
    }

    let mut seed = [0u8; 32];
    SysRng.try_fill_bytes(&mut seed).expect("OS CSPRNG unavailable");
    let sf = SeedFile { seed_hex: hex32(&seed) };
    write_owner_only(&seed_path, &serde_json::to_vec_pretty(&sf)?).map_err(|e| anyhow!("write seed: {e}"))?;
    Ok(seed)
}

/// Create `path` with owner-only permissions from the start (no window where it is world-readable).
fn write_owner_only(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    opts.open(path)?.write_all(bytes)?;
    set_owner_only(path);
    Ok(())
}

#[cfg(unix)]
fn set_owner_only(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
}
#[cfg(not(unix))]
fn set_owner_only(_path: &Path) {}

fn hex32(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// The members-only opt-out: off unless the flag, the config file or `HAVEN_RELAY_DERP_OPEN` says so.
fn derp_open_from(flag: bool, env: Option<String>) -> bool {
    flag || env.is_some_and(|v| matches!(v.trim(), "1" | "true" | "yes"))
}

/// The operator's explicit choice about the legacy request signature, if there is one: the flag
/// wins, then the environment, then the config file. A value that is not on/off is an error (a typo
/// must not silently keep the weaker form on). `None` = nothing chosen (see [`legacy_auth_resolved`]).
fn legacy_auth_from(flag: Option<String>, env: Option<String>, file: Option<bool>) -> Result<Option<bool>> {
    for v in [flag, env].into_iter().flatten() {
        if v.trim().is_empty() {
            continue;
        }
        return haven_net::httprelay::parse_legacy_auth(&v)
            .map(Some)
            .ok_or_else(|| anyhow!("--legacy-auth / HAVEN_RELAY_LEGACY_AUTH takes on or off (got {v:?})"));
    }
    Ok(file)
}

/// The setting in force: the operator's choice, else the dated default (on for a relay set up before
/// 2027-03-01, off for one set up on or after it).
fn legacy_auth_resolved(choice: Option<bool>, created_ms: u64) -> bool {
    choice.unwrap_or_else(|| haven_net::httprelay::legacy_auth_default_for(created_ms))
}

/// When this relay was first set up, from its identity file (`0` when unknown, which counts as
/// "before the date": a relay seeded from the environment has no file, and an older one has no record).
fn relay_created_ms(data_dir: &Path) -> u64 {
    let meta = std::fs::metadata(data_dir.join("identity.json")).ok();
    meta.and_then(|m| m.created().or_else(|_| m.modified()).ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn decode_hex32(s: &str) -> Result<[u8; 32]> {
    let s = s.trim();
    if s.len() != 64 {
        return Err(anyhow!("seed must be 64 hex chars"));
    }
    let mut out = [0u8; 32];
    for i in 0..32 {
        out[i] = u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).map_err(|_| anyhow!("bad hex"))?;
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn derp_is_members_only_unless_the_operator_opts_out() {
        assert!(!derp_open_from(false, None));
        assert!(!derp_open_from(false, Some("0".into())));
        assert!(!derp_open_from(false, Some("".into())));
        assert!(derp_open_from(true, None));
        assert!(derp_open_from(false, Some("1".into())));
        assert!(derp_open_from(false, Some(" true ".into())));
    }

    #[test]
    fn legacy_auth_follows_the_operator_and_otherwise_the_dated_default() {
        use haven_net::httprelay::LEGACY_AUTH_DEFAULT_OFF_FROM_MS as CUTOFF;
        assert_eq!(legacy_auth_from(None, None, None).unwrap(), None, "nothing chosen");
        assert_eq!(legacy_auth_from(Some("off".into()), None, None).unwrap(), Some(false));
        assert_eq!(legacy_auth_from(None, Some("0".into()), None).unwrap(), Some(false));
        assert_eq!(legacy_auth_from(None, None, Some(false)).unwrap(), Some(false));
        assert_eq!(legacy_auth_from(Some("on".into()), Some("0".into()), Some(false)).unwrap(), Some(true), "the flag wins");
        assert_eq!(legacy_auth_from(None, Some("off".into()), Some(true)).unwrap(), Some(false), "the environment beats the file");
        assert!(legacy_auth_from(Some("maybe".into()), None, None).is_err(), "a typo is an error, not a silent default");
        // Nothing chosen: on for a relay set up before the date (or of unknown age), off from the date on.
        assert!(legacy_auth_resolved(None, 0));
        assert!(legacy_auth_resolved(None, CUTOFF - 1));
        assert!(!legacy_auth_resolved(None, CUTOFF));
        assert!(!legacy_auth_resolved(None, CUTOFF + 1));
        // An explicit choice beats the date either way.
        assert!(legacy_auth_resolved(Some(true), CUTOFF + 1));
        assert!(!legacy_auth_resolved(Some(false), 0));
    }

    #[test]
    fn a_relays_age_comes_from_its_identity_file() {
        let dir = std::env::temp_dir().join(format!("haven-relay-age-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        assert_eq!(relay_created_ms(&dir), 0, "no identity file: unknown, counts as before the date");
        std::fs::write(dir.join("identity.json"), b"{}").unwrap();
        let made = relay_created_ms(&dir);
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
        assert!(made > 0 && made.abs_diff(now) < 60_000, "a file just written is new");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn parse_size_accepts_human_forms() {
        assert_eq!(parse_size("0").unwrap(), 0);
        assert_eq!(parse_size("1024").unwrap(), 1024);
        assert_eq!(parse_size("500M").unwrap(), 500 * (1 << 20));
        assert_eq!(parse_size("50G").unwrap(), 50 * (1u64 << 30));
        assert_eq!(parse_size("50gb").unwrap(), 50 * (1u64 << 30));
        assert_eq!(parse_size("1.5T").unwrap(), (1.5 * (1u64 << 40) as f64) as u64);
        assert!(parse_size("watermelon").is_err());
        assert!(parse_size("-5G").is_err());
    }

    #[test]
    fn retention_defaults_to_todays_behavior() {
        // No knobs → exactly the pre-retention policy (30d mailbox, media forever).
        let r = resolve_retention(None, None, None).unwrap();
        assert_eq!(r, haven_net::blobstore::Retention::default());
        assert!(!r.media_limited());
        // 0 is the documented "unbounded / no limit" spelling for the media knobs.
        let r = resolve_retention(None, Some(0), Some("0")).unwrap();
        assert!(!r.media_limited());
        // Explicit limits land where the sweep reads them.
        let r = resolve_retention(Some(60), Some(90), Some("50G")).unwrap();
        assert_eq!(r.mailbox_ttl, std::time::Duration::from_secs(60 * 24 * 3600));
        assert_eq!(r.media_max_age, Some(std::time::Duration::from_secs(90 * 24 * 3600)));
        assert_eq!(r.media_max_bytes, Some(50 * (1u64 << 30)));
        // A zero mailbox TTL would delete every event on the next sweep — refused.
        assert!(resolve_retention(Some(0), None, None).is_err());
    }

    #[test]
    fn qa_gc_clock_overrides_only_what_is_set() {
        use std::time::Duration;
        let mut r = haven_net::blobstore::Retention::default();
        assert!(!qa_gc_overrides_from(&mut r, |_| None), "nothing set → nothing changes");
        assert_eq!(r, haven_net::blobstore::Retention::default());
        let env = |n: &str| match n {
            "HAVEN_RELAY_QA_MAILBOX_TTL_SECS" => Some("60".to_string()),
            "HAVEN_RELAY_QA_GC_GRACE_SECS" => Some("0".to_string()),
            "HAVEN_RELAY_QA_GC_INTERVAL_SECS" => Some("5".to_string()),
            _ => None,
        };
        assert!(qa_gc_overrides_from(&mut r, env));
        assert_eq!(r.mailbox_ttl, Duration::from_secs(60));
        assert_eq!(r.gc_grace, Duration::ZERO);
        assert_eq!(r.gc_interval, Duration::from_secs(5));
        assert_eq!(r.media_max_age, None, "media retention is never touched by the QA clock");
        // A zero TTL / interval would mean "delete everything" / "spin" — ignored, not honoured.
        let mut r = haven_net::blobstore::Retention::default();
        qa_gc_overrides_from(&mut r, |n| (n != "HAVEN_RELAY_QA_GC_GRACE_SECS").then(|| "0".to_string()));
        assert_eq!(r.mailbox_ttl, haven_net::blobstore::MAILBOX_TTL);
        assert_eq!(r.gc_interval, haven_net::blobstore::GC_INTERVAL);
    }

    #[test]
    fn retention_flag_beats_env_beats_default() {
        use std::time::Duration;
        let day = 24 * 3600;
        let none = |_: &str| None;
        let r = retention_from_args(&[], none).unwrap();
        assert_eq!(r.mailbox_ttl, haven_net::blobstore::MAILBOX_TTL, "default stays 30 days");
        assert_eq!(r.mailbox_ttl, Duration::from_secs(30 * day));
        let env = |n: &str| match n {
            "HAVEN_RELAY_MAILBOX_TTL_DAYS" => Some("365".to_string()),
            "HAVEN_RELAY_MEDIA_MAX_AGE_DAYS" => Some("90".to_string()),
            "HAVEN_RELAY_MEDIA_MAX_BYTES" => Some("2G".to_string()),
            _ => None,
        };
        let r = retention_from_args(&[], env).unwrap();
        assert_eq!(r.mailbox_ttl, Duration::from_secs(365 * day));
        assert_eq!(r.media_max_age, Some(Duration::from_secs(90 * day)));
        assert!(r.media_max_bytes.is_some());
        let args: Vec<String> = ["--mailbox-ttl-days", "60"].iter().map(|s| s.to_string()).collect();
        assert_eq!(retention_from_args(&args, env).unwrap().mailbox_ttl, Duration::from_secs(60 * day), "flag wins");
        assert!(retention_from_args(&[], |n| (n == "HAVEN_RELAY_MAILBOX_TTL_DAYS").then(|| "0".into())).is_err(), "0 refused");
        assert!(retention_from_args(&[], |n| (n == "HAVEN_RELAY_MAILBOX_TTL_DAYS").then(|| "a year".into())).is_err());
        assert_eq!(retention_from_args(&[], |n| (n == "HAVEN_RELAY_MAILBOX_TTL_DAYS").then(|| " ".into())).unwrap().mailbox_ttl,
            haven_net::blobstore::MAILBOX_TTL, "blank env = unset");
    }

    #[test]
    fn maintenance_flag_beats_env_beats_default() {
        use crate::update::version::Channel;
        let none = |_: &str| None;
        let m = resolve_maintenance(None, None, None, none).unwrap();
        assert_eq!(m.update_channel, Channel::Stable);
        assert_eq!(m.update_interval, std::time::Duration::from_secs(6 * 3600));
        assert_eq!(m.min_free_bytes, crate::diskguard::DEFAULT_MIN_FREE);
        let env = |n: &str| match n {
            "HAVEN_RELAY_UPDATE_CHANNEL" => Some("rc".to_string()),
            "HAVEN_RELAY_UPDATE_INTERVAL_HOURS" => Some("12".to_string()),
            "HAVEN_RELAY_MIN_FREE" => Some("0".to_string()),
            _ => None,
        };
        let m = resolve_maintenance(None, None, None, env).unwrap();
        assert_eq!((m.update_channel, m.update_interval.as_secs(), m.min_free_bytes), (Channel::Rc, 12 * 3600, 0));
        let m = resolve_maintenance(Some("off".into()), Some("1".into()), Some("5G".into()), env).unwrap();
        assert_eq!((m.update_channel, m.update_interval.as_secs(), m.min_free_bytes), (Channel::Off, 3600, 5 << 30));
        assert!(resolve_maintenance(Some("nightly".into()), None, None, none).is_err());
        assert!(resolve_maintenance(None, Some("0".into()), None, none).is_err());
    }

    #[test]
    fn seed_persists_across_loads() {
        let tmp = std::env::temp_dir().join(format!("haven-relay-test-{}", std::process::id()));
        let a = load_or_create_seed(&tmp).unwrap();
        let b = load_or_create_seed(&tmp).unwrap();
        assert_eq!(a, b, "seed is stable across restarts");
        let _ = std::fs::remove_dir_all(&tmp);
    }
}

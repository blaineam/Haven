//! Embedded **iroh-relay (DERP)** role for the Haven circle fabric.
//!
//! Cross-NAT peers that cannot hole-punch need an HTTPS/WebSocket packet relay. When a circle
//! hosts this role, clients put its public URL in their iroh `RelayMap` and **stop depending on
//! n0's public fleet** (n0 remains only when no Haven DERP URL is known).
//!
//! ## Scar guard
//!
//! The DERP process binds **its own** listen socket. It must **not** open a second iroh
//! `Endpoint` under the host's node key (`reference_iroh_same_key_second_endpoint`). Peers
//! connect *to* this server; the Haven messaging node remains the only endpoint under that key.
//!
//! ## Front door
//!
//! Listens on plain HTTP (default `127.0.0.1:3340`). Cloudflare / Manual terminates TLS and
//! reverse-proxies to this bind — usually via the local **path router** (`:8675`) so one public
//! origin fronts media + DERP (`/relay` → here). Prefer a stable hostname for production.
//! Sibling-hostname mode still supports a dedicated DERP front door without the path router.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::num::NonZeroU32;
use std::sync::{Arc, Mutex};

use anyhow::{anyhow, Context, Result};
use crate::members::Gate;
use iroh_relay::server::{
    Access, AccessControl, ClientRateLimit, ClientRequest, ConnectionId, RelayConfig as IrohRelayConfig,
    Server, ServerConfig,
};

/// Most DERP client connections held at once, and per endpoint id. A circle's devices need a few
/// each; the caps only bound what one key-minting stranger can hold open.
pub const MAX_DERP_CONNS: usize = 2048;
pub const MAX_DERP_CONNS_PER_ENDPOINT: usize = 8;
/// Per-connection inbound rate (bytes/s) and burst. Messaging and fallback traffic fit easily;
/// bulk media rides the HTTP transport, not DERP.
pub const DERP_CLIENT_BYTES_PER_SEC: u32 = 8 * 1024 * 1024;
pub const DERP_CLIENT_BURST_BYTES: u32 = 16 * 1024 * 1024;

/// Admission for the embedded DERP: only node ids the relay serves (circle members and their
/// devices, see [`crate::members`]) may connect — the handshake has already proven the client
/// holds that node key — and within connection caps. A refused connection is closed with no record.
#[derive(Debug, Default)]
struct ConnCaps {
    gate: Gate,
    /// (total connections, connections per endpoint id)
    held: Mutex<(usize, HashMap<iroh::EndpointId, usize>)>,
}

impl ConnCaps {
    fn admit(&self, id: iroh::EndpointId) -> bool {
        let mut g = self.held.lock().unwrap_or_else(|p| p.into_inner());
        let per = g.1.get(&id).copied().unwrap_or(0);
        if g.0 >= MAX_DERP_CONNS || per >= MAX_DERP_CONNS_PER_ENDPOINT {
            return false;
        }
        g.0 += 1;
        g.1.insert(id, per + 1);
        true
    }

    fn release(&self, id: iroh::EndpointId) {
        let mut g = self.held.lock().unwrap_or_else(|p| p.into_inner());
        g.0 = g.0.saturating_sub(1);
        if let Some(n) = g.1.get_mut(&id) {
            *n -= 1;
            if *n == 0 {
                g.1.remove(&id);
            }
        }
    }
}

impl AccessControl for ConnCaps {
    async fn on_connect(&self, request: &ClientRequest) -> Access {
        let id = request.endpoint_id();
        if !self.gate.allows(&data_encoding::HEXLOWER.encode(id.as_bytes())) {
            return Access::Deny { reason: Some("members only".into()) };
        }
        if self.admit(id) {
            Access::Allow
        } else {
            Access::Deny { reason: Some("busy".into()) }
        }
    }

    fn on_disconnect(&self, endpoint_id: iroh::EndpointId, _connection_id: ConnectionId) {
        self.release(endpoint_id);
    }
}

/// Default local bind for the embedded DERP HTTP listener.
pub const DEFAULT_DERP_BIND: &str = "127.0.0.1:3340";

/// Config for the optional DERP role.
#[derive(Clone, Debug)]
pub struct DerpConfig {
    /// Master switch.
    pub enabled: bool,
    /// Local bind for iroh-relay HTTP (TLS off — front door terminates).
    pub bind: String,
    /// Public HTTPS base peers put in their `RelayMap` / gossip as `derp_url`.
    /// Empty = caller fills after tunnel start.
    pub public_url: String,
}

impl Default for DerpConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            bind: DEFAULT_DERP_BIND.into(),
            public_url: String::new(),
        }
    }
}

impl DerpConfig {
    pub fn is_enabled(&self) -> bool {
        self.enabled
    }
}

/// Guard for a running DERP server. Drop aborts the server task.
pub struct DerpServer {
    /// Public HTTPS URL clients should use (may match media URL or a sibling hostname).
    pub public_url: String,
    /// Local bind actually used.
    pub local_addr: SocketAddr,
    _server: Server,
}

impl DerpServer {
    /// Start the embedded iroh-relay when `cfg.enabled`.
    pub async fn spawn(cfg: &DerpConfig) -> Result<Option<Self>> {
        Self::spawn_gated(cfg, Gate::Global).await
    }

    /// [`Self::spawn`] with an explicit membership [`Gate`].
    pub async fn spawn_gated(cfg: &DerpConfig, gate: Gate) -> Result<Option<Self>> {
        if !cfg.is_enabled() {
            return Ok(None);
        }
        let bind: SocketAddr = cfg
            .bind
            .parse()
            .with_context(|| format!("invalid derp bind {}", cfg.bind))?;

        // Plain HTTP; cloudflared / nginx supplies TLS. Access = circle members and their devices
        // only (the relay's own membership set, no extra token and nothing recorded), bounded by
        // connection caps and a per-connection inbound rate so one member cannot monopolise it.
        let mut relay = IrohRelayConfig::new(bind);
        relay.access = Arc::new(ConnCaps { gate, ..ConnCaps::default() });
        let mut rate = ClientRateLimit::new(NonZeroU32::new(DERP_CLIENT_BYTES_PER_SEC).expect("nonzero"));
        rate.max_burst_bytes = NonZeroU32::new(DERP_CLIENT_BURST_BYTES);
        relay.limits.client_rx = Some(rate);
        let mut config = ServerConfig::default();
        config.relay = Some(relay);
        config.quic = None;
        let server = Server::spawn(config)
            .await
            .map_err(|e| anyhow!("iroh-relay server spawn: {e:?}"))?;

        let local_addr = server.http_addr().unwrap_or(bind);

        let public_url = cfg.public_url.trim().trim_end_matches('/').to_string();
        Ok(Some(Self {
            public_url,
            local_addr,
            _server: server,
        }))
    }

    /// Local TCP port the DERP HTTP listener bound.
    pub fn local_port(&self) -> u16 {
        self.local_addr.port()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn derp_connection_caps_hold_and_release() {
        let caps = ConnCaps { gate: Gate::Open, ..ConnCaps::default() };
        let a = iroh::SecretKey::from_bytes(&[1u8; 32]).public();
        let b = iroh::SecretKey::from_bytes(&[2u8; 32]).public();
        for _ in 0..MAX_DERP_CONNS_PER_ENDPOINT {
            assert!(caps.admit(a));
        }
        assert!(!caps.admit(a), "per-endpoint cap");
        assert!(caps.admit(b), "another endpoint is unaffected");
        caps.release(a);
        assert!(caps.admit(a), "a closed connection frees its slot");
    }

    fn request_from(seed: u8) -> (ClientRequest, String) {
        let id = iroh::SecretKey::from_bytes(&[seed; 32]).public();
        let parts = http::Request::new(()).into_parts().0;
        let hex = data_encoding::HEXLOWER.encode(id.as_bytes());
        (ClientRequest::new(id, iroh_relay::http::ProtocolVersion::V2, parts), hex)
    }

    #[tokio::test]
    async fn only_members_may_connect_and_a_refusal_holds_no_slot() {
        let (member, member_hex) = request_from(1);
        let (stranger, _) = request_from(2);
        let allowed = member_hex.clone();
        let caps = ConnCaps {
            gate: Gate::Fixed(Arc::new(move |p: &str| p == allowed)),
            ..ConnCaps::default()
        };
        assert!(matches!(caps.on_connect(&member).await, Access::Allow));
        assert!(matches!(caps.on_connect(&stranger).await, Access::Deny { .. }));
        // many refused strangers hold nothing
        for _ in 0..(MAX_DERP_CONNS_PER_ENDPOINT * 3) {
            assert!(matches!(caps.on_connect(&stranger).await, Access::Deny { .. }));
        }
        assert_eq!(caps.held.lock().unwrap().0, 1, "only the member's connection is held");
    }

    #[tokio::test]
    async fn the_default_gate_refuses_everyone_until_a_relay_is_hosted_or_the_operator_opts_out() {
        let (req, hex) = request_from(9);
        let caps = ConnCaps::default(); // Gate::Global
        crate::members::set_global(None);
        crate::members::set_open(false);
        assert!(matches!(caps.on_connect(&req).await, Access::Deny { .. }));
        crate::members::set_global(Some(Arc::new(move |p: &str| p == hex)));
        assert!(matches!(caps.on_connect(&req).await, Access::Allow));
        crate::members::set_global(None);
        let (other, _) = request_from(10);
        crate::members::set_open(true);
        assert!(matches!(caps.on_connect(&other).await, Access::Allow), "operator opt-out");
        crate::members::set_open(false);
    }
}

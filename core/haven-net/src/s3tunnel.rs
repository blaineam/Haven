//! S3-over-iroh tunnel (HAVEN-NET-RELAY.md Design A) — the **media store-and-forward**
//! transport.
//!
//! A circle's shared store is an S3-compatible endpoint (`rclone serve s3`) holding
//! **circle-sealed** blobs. Design A carries that exact S3 traffic *inside* the iroh
//! overlay so the store is reachable only over the authenticated P2P tunnel — never on
//! the open internet, and with no public host.
//!
//! ```text
//!  consumer device                              relay / volunteer device
//!  ┌──────────────┐   iroh QUIC   ┌───────────────────────────────┐
//!  │ S3Client  ───┼──► local  ───►│ accept (ALPN "haven/s3/1")    │
//!  │ (SigV4 HTTP) │   127.0.0.1   │   └─► 127.0.0.1:<rclone s3>    │
//!  └──────────────┘   :PORT       └───────────────────────────────┘
//! ```
//!
//! * **`serve_s3_over_iroh`** (relay side): for each inbound iroh bi-stream, open a TCP
//!   socket to the local `rclone serve s3` and splice bytes both ways. The relay is a
//!   pure byte-pump — rclone never knows it isn't a normal client, and the blobs are
//!   already circle-sealed, so the relay host can't read the media.
//! * **`tunnel_to`** (consumer side): run a loopback TCP listener; each accepted
//!   connection opens an iroh bi-stream to the volunteer node and splices. The app
//!   points `S3Client.endpoint` at `http://127.0.0.1:<port>` — zero SigV4 changes.
//!
//! The relay host sees: opaque S3 requests (PUT/GET/LIST by content hash) for ciphertext
//! blobs, and the iroh connection metadata (which node is talking to it). It never sees
//! plaintext media or any content key.

use std::net::SocketAddr;
use std::sync::Arc;

use anyhow::{anyhow, Result};
use iroh::endpoint::Builder;
use iroh::{Endpoint, EndpointAddr, EndpointId, SecretKey};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// ALPN for the S3-over-iroh media tunnel.
pub const S3_ALPN: &[u8] = b"haven/s3/1";

/// The relay/volunteer side: accept iroh connections on `S3_ALPN` and splice each
/// inbound bi-stream to the local `rclone serve s3` at `local_s3`. Runs until the
/// returned guard is dropped (the endpoint is closed).
///
/// `secret` is the relay's identity key, so the served store is addressed by the
/// relay's stable node id (the `volunteer_node_id` the app's `BucketConfig` references).
pub struct S3Server {
    endpoint: Endpoint,
    /// Is this (QUIC-verified) peer, as lowercase hex, allowed to use the tunnel at all?
    gate: Arc<dyn Fn(&str) -> bool + Send + Sync>,
    /// Concurrent splices to the local S3 server, relay-wide.
    slots: Arc<tokio::sync::Semaphore>,
}

/// Most concurrent streams one tunnel connection may hold open.
const MAX_STREAMS_PER_CONN: usize = 16;
/// Most concurrent splices relay-wide.
const MAX_SPLICES: usize = 128;

impl S3Server {
    /// `gate` decides, from the peer's verified node id (lowercase hex), whether it may use the
    /// tunnel: the tunnel is a raw splice to the local S3 server, so nothing else stands between
    /// an arbitrary iroh peer and that server but this check. Callers pass the circle members.
    pub async fn spawn(
        secret: [u8; 32],
        local_s3: SocketAddr,
        gate: impl Fn(&str) -> bool + Send + Sync + 'static,
    ) -> Result<Arc<Self>> {
        Self::spawn_with_builder(crate::haven_endpoint_builder(), secret, local_s3, gate).await
    }

    /// As [`S3Server::spawn`], on a caller-supplied endpoint builder. Production uses
    /// [`crate::haven_endpoint_builder`]; same-machine tests pass a loopback-only builder (no
    /// relays, no address lookup) so two endpoints on one host cannot hole-punch each other.
    pub async fn spawn_with_builder(
        builder: Builder,
        secret: [u8; 32],
        local_s3: SocketAddr,
        gate: impl Fn(&str) -> bool + Send + Sync + 'static,
    ) -> Result<Arc<Self>> {
        let endpoint = builder
            .secret_key(SecretKey::from_bytes(&secret))
            .alpns(vec![S3_ALPN.to_vec()])
            .bind()
            .await
            .map_err(|e| anyhow!("{e:?}"))?;
        let srv = Arc::new(Self {
            endpoint,
            gate: Arc::new(gate),
            slots: Arc::new(tokio::sync::Semaphore::new(MAX_SPLICES)),
        });
        let acc = srv.clone();
        tokio::spawn(async move { acc.accept_loop(local_s3).await });
        Ok(srv)
    }

    pub fn node_id_hex(&self) -> String {
        self.endpoint.id().as_bytes().iter().map(|b| format!("{b:02x}")).collect()
    }

    /// Loopback dial address (for same-machine tests).
    pub async fn local_dial_addr(&self) -> Result<EndpointAddr> {
        for _ in 0..50 {
            let addr = self.endpoint.addr();
            // The IPv4 socket's port: iroh binds v4 and v6 on different ports, so pairing a
            // v6 port with 127.0.0.1 dials nothing and the tunnel silently never connects.
            if let Some(a) = addr.ip_addrs().find(|a| a.is_ipv4()) {
                return Ok(EndpointAddr::new(addr.id)
                    .with_ip_addr(SocketAddr::from(([127, 0, 0, 1], a.port()))));
            }
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        }
        Err(anyhow!("no direct address yet"))
    }

    async fn accept_loop(self: Arc<Self>, local_s3: SocketAddr) {
        while let Some(incoming) = self.endpoint.accept().await {
            let this = self.clone();
            tokio::spawn(async move {
                let Ok(connecting) = incoming.accept() else { return };
                let Ok(conn) = connecting.await else { return };
                let peer: String = conn.remote_id().as_bytes().iter().map(|b| format!("{b:02x}")).collect();
                if !(this.gate)(&peer) {
                    conn.close(1u32.into(), b"forbidden");
                    return;
                }
                let per_conn = Arc::new(tokio::sync::Semaphore::new(MAX_STREAMS_PER_CONN));
                loop {
                    match conn.accept_bi().await {
                        Ok((send, recv)) => {
                            // Over either cap the stream is dropped, never queued.
                            let (Ok(a), Ok(b)) =
                                (per_conn.clone().try_acquire_owned(), this.slots.clone().try_acquire_owned())
                            else {
                                continue;
                            };
                            tokio::spawn(async move {
                                let _held = (a, b);
                                // A splice lives at most an hour: S3 requests are short.
                                let _ = tokio::time::timeout(
                                    std::time::Duration::from_secs(3600),
                                    splice_to_local(send, recv, local_s3),
                                )
                                .await;
                            });
                        }
                        Err(_) => break,
                    }
                }
            });
        }
    }
}

/// Splice one iroh bi-stream to a fresh TCP connection to the local rclone S3 server.
async fn splice_to_local(
    mut send: iroh::endpoint::SendStream,
    mut recv: iroh::endpoint::RecvStream,
    local_s3: SocketAddr,
) -> Result<()> {
    let tcp = TcpStream::connect(local_s3).await?;
    let (mut tcp_r, mut tcp_w) = tcp.into_split();

    // iroh recv → tcp write
    let up = async move {
        let mut buf = [0u8; 16 * 1024];
        loop {
            match recv.read(&mut buf).await {
                Ok(Some(n)) if n > 0 => {
                    if tcp_w.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                }
                _ => break,
            }
        }
        let _ = tcp_w.shutdown().await;
    };
    // tcp read → iroh send
    let down = async move {
        let mut buf = [0u8; 16 * 1024];
        loop {
            match tcp_r.read(&mut buf).await {
                Ok(n) if n > 0 => {
                    if send.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                }
                _ => break,
            }
        }
        let _ = send.finish();
    };
    tokio::join!(up, down);
    Ok(())
}

/// The consumer side: bind a loopback TCP listener and, for each accepted connection,
/// open an iroh bi-stream to `volunteer` and splice. Returns the bound loopback address
/// the app should point `S3Client.endpoint` at. Runs until the process exits.
///
/// Discovery (n0/DHT) resolves the volunteer node id to a live address — the same way a
/// reach-me link's node id resolves.
pub async fn tunnel_to(secret: [u8; 32], volunteer_node_hex: &str) -> Result<SocketAddr> {
    let dest = EndpointAddr::new(parse_node_id(volunteer_node_hex)?);
    tunnel_to_addr(secret, dest).await
}

/// Parse a 64-hex node id into an iroh `EndpointId`.
pub fn parse_node_id(hex: &str) -> Result<EndpointId> {
    let h = hex.trim();
    if h.len() != 64 {
        return Err(anyhow!("volunteer node id must be 64 hex chars"));
    }
    let mut id = [0u8; 32];
    for i in 0..32 {
        id[i] = u8::from_str_radix(&h[i * 2..i * 2 + 2], 16).map_err(|_| anyhow!("bad hex"))?;
    }
    EndpointId::from_bytes(&id).map_err(|e| anyhow!("{e:?}"))
}

/// As [`tunnel_to`], but dial an explicit [`EndpointAddr`] (e.g. a loopback address for
/// same-machine tests, or a discovery-resolved address).
pub async fn tunnel_to_addr(secret: [u8; 32], dest: EndpointAddr) -> Result<SocketAddr> {
    tunnel_to_addr_with_builder(crate::haven_endpoint_builder(), secret, dest).await
}

/// As [`tunnel_to_addr`], on a caller-supplied endpoint builder (see
/// [`S3Server::spawn_with_builder`]).
pub async fn tunnel_to_addr_with_builder(
    builder: Builder,
    secret: [u8; 32],
    dest: EndpointAddr,
) -> Result<SocketAddr> {
    let endpoint = builder
        .secret_key(SecretKey::from_bytes(&secret))
        .alpns(vec![])
        .bind()
        .await
        .map_err(|e| anyhow!("{e:?}"))?;

    let listener = TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], 0))).await?;
    let local = listener.local_addr()?;

    tokio::spawn(async move {
        loop {
            let Ok((tcp, _)) = listener.accept().await else { break };
            let endpoint = endpoint.clone();
            let dest = dest.clone();
            tokio::spawn(async move {
                let Ok(conn) = endpoint.connect(dest, S3_ALPN).await else {
                    return;
                };
                let Ok((send, recv)) = conn.open_bi().await else { return };
                let _ = splice_from_local(tcp, send, recv).await;
            });
        }
    });

    Ok(local)
}

async fn splice_from_local(
    tcp: TcpStream,
    mut send: iroh::endpoint::SendStream,
    mut recv: iroh::endpoint::RecvStream,
) -> Result<()> {
    let (mut tcp_r, mut tcp_w) = tcp.into_split();
    let up = async move {
        let mut buf = [0u8; 16 * 1024];
        loop {
            match tcp_r.read(&mut buf).await {
                Ok(n) if n > 0 => {
                    if send.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                }
                _ => break,
            }
        }
        let _ = send.finish();
    };
    let down = async move {
        let mut buf = [0u8; 16 * 1024];
        loop {
            match recv.read(&mut buf).await {
                Ok(Some(n)) if n > 0 => {
                    if tcp_w.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                }
                _ => break,
            }
        }
        let _ = tcp_w.shutdown().await;
    };
    tokio::join!(up, down);
    Ok(())
}

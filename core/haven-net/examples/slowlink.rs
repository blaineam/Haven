//! Times one media transfer over iroh between two network namespaces, so a rate-limited link
//! (`tc qdisc … tbf`) can be put between them. Bench only: `Scripts/bench-slow-link.sh` drives it.
//!
//!   slowlink relay-serve <dir>                     prints the relay's id, then serves
//!   slowlink relay-put   <id> <ip:port> <MiB>      stores a sealed video the way the apps do
//!   slowlink relay-get   <id> <ip:port> <MiB>      fetches it back
//!   slowlink peer-serve  <MiB>                     prints the id, then counts 32 KB pieces
//!   slowlink peer-send   <id> <ip:port> <MiB>      streams the pieces to it
use haven_net::blobstore::{BlobClient, BlobServer};
use haven_net::Node;
use iroh::{EndpointAddr, SecretKey};
use std::sync::Arc;
use std::time::{Duration, Instant};

const WINDOW: usize = 8 * 1024 * 1024;
const PIECE: usize = 32 * 1024;
/// The apps' gaps between tries of one upload (`MediaBackupBackoff`): 5 s, 20 s, then minutes.
const GAPS: [u64; 4] = [5, 20, 120, 240];

fn key(i: usize) -> String {
    format!("haven/media/vid_bench.p/{i}")
}
fn epoch_ms() -> u128 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis()
}
fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}
fn dest(id: &str, at: &str) -> EndpointAddr {
    EndpointAddr::new(haven_net::blobstore::parse_node_id(id).unwrap()).with_ip_addr(at.parse().unwrap())
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let a: Vec<String> = std::env::args().skip(1).collect();
    let limit = Duration::from_secs(std::env::var("LIMIT").ok().and_then(|s| s.parse().ok()).unwrap_or(600));
    let client_secret = [7u8; 32];
    let me = hex(SecretKey::from_bytes(&client_secret).public().as_bytes());
    match a[0].as_str() {
        "relay-serve" => {
            let s = BlobServer::spawn([9u8; 32], a[1].clone().into()).await?;
            s.authorize("bench", vec![me], vec![]);
            println!("{} {:?}", s.node_id_hex(), s.local_dial_addr().await?.ip_addrs().next().unwrap().port());
            std::future::pending::<()>().await;
        }
        op @ ("relay-put" | "relay-get") => {
            let size = a[3].parse::<usize>()? * 1024 * 1024;
            let body = vec![0x5au8; size];
            let c = BlobClient::connect_addr(client_secret, dest(&a[1], &a[2])).await?;
            let start = Instant::now();
            let (mut next, mut tries) = (0usize, 0usize);
            let windows = size.div_ceil(WINDOW);
            while next < windows {
                let range = next * WINDOW..((next + 1) * WINDOW).min(size);
                let want = range.len();
                let t = Instant::now();
                let r = if op == "relay-put" {
                    c.put(&key(next), &body[range]).await
                } else {
                    match c.get(&key(next)).await {
                        Ok(Some(b)) if b.len() == want => Ok(()),
                        Ok(other) => Err(anyhow::anyhow!("got {:?} bytes", other.map(|b| b.len()))),
                        Err(e) => Err(e),
                    }
                };
                match r {
                    Ok(()) => next += 1,
                    Err(e) => {
                        println!("  {:>5.1}s part {}/{windows} failed after {:.1}s: {e}", start.elapsed().as_secs_f32(), next + 1, t.elapsed().as_secs_f32());
                        let gap = Duration::from_secs(GAPS[tries.min(GAPS.len() - 1)]);
                        tries += 1;
                        if start.elapsed() + gap > limit {
                            println!("RESULT {op}: NOT DONE after {:.0}s, {next}/{windows} parts across", start.elapsed().as_secs_f32());
                            return Ok(());
                        }
                        tokio::time::sleep(gap).await;
                        c.reset_dial_backoff();
                    }
                }
            }
            println!("RESULT {op}: done in {:.1}s ({} failed tries)", start.elapsed().as_secs_f32(), tries);
        }
        "peer-serve" => {
            let total = a[1].parse::<usize>()? * 1024 * 1024 / PIECE;
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
            let node = Node::spawn([9u8; 32], Arc::new(move |_, b| { let _ = tx.send(b); })).await?;
            println!("{} {:?}", node.node_id_hex(), node.local_dial_addr().await?.ip_addrs().next().unwrap().port());
            let mut got = std::collections::HashSet::new();
            while let Some(p) = rx.recv().await {
                got.insert(u32::from_le_bytes(p[..4].try_into().unwrap()));
                if got.len() % 64 == 0 || got.len() == total {
                    println!("  {} {}/{total}", epoch_ms(), got.len());
                }
            }
        }
        "peer-send" => {
            let total = a[3].parse::<usize>()? * 1024 * 1024 / PIECE;
            // The old iPhone/Mac sender drew every internet piece from the nearby link's budget.
            let pace = std::env::var("PACE_KBPS").ok().and_then(|s| s.parse::<f64>().ok());
            let node = Node::spawn(client_secret, Arc::new(|_, _| {})).await?;
            let to = dest(&a[1], &a[2]);
            let start = Instant::now();
            println!("START {}", epoch_ms());
            let mut failed = 0;
            for i in 0..total {
                let mut p = vec![0x5au8; PIECE];
                p[..4].copy_from_slice(&(i as u32).to_le_bytes());
                if node.send(to.clone(), &p).await.is_err() {
                    failed += 1;
                }
                if let Some(k) = pace {
                    let due = ((i + 1) * PIECE) as f64 / (k * 1024.0);
                    let now = start.elapsed().as_secs_f64();
                    if due > now {
                        tokio::time::sleep(Duration::from_secs_f64(due - now)).await;
                    }
                }
            }
            println!("  handed over in {:.1}s, {failed} refused", start.elapsed().as_secs_f32());
            tokio::time::sleep(limit).await;
        }
        other => anyhow::bail!("unknown {other}"),
    }
    Ok(())
}

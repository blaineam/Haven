//! Native **blob mailbox over iroh** (HAVEN-NET-RELAY.md Design B) — the simplest
//! decentralized media store-and-forward.
//!
//! Where the S3-over-iroh tunnel ([`crate::s3tunnel`]) carries the full S3 protocol
//! inside iroh, this is a tiny purpose-built request/response that a relay can serve
//! straight from a **local directory** with no `rclone`, no S3, no external process —
//! ideal for the "download → run → paste link → done" relay. It speaks three verbs over
//! ALPN `haven/blob/1`:
//!
//! ```text
//!   PUT <key>  + body   → stores body at <key>           → reply: OK
//!   GET <key>           → returns the stored body         → reply: OK <len> <bytes> | MISS
//!   HAS <key>           → existence check                 → reply: HIT | MISS
//!   LIST <prefix>       → newline-joined keys under prefix → reply: OK <len> <bytes>
//!   TOUCH <prefix> + keys → refresh liveness of the listed keys → reply: OK [+ missing keys]
//!   AGES <prefix>       → "<age-secs> <key>" lines under prefix (for age-aware mesh sync)
//!   ENROLL haven/enroll/<circle> + members → teach the relay a circle it wasn't linked for
//! ```
//!
//! ## Why ENROLL exists (the frozen-relay incident)
//!
//! A relay used to learn its circles EXACTLY ONCE, from the link the operator pasted at startup —
//! `authorized 1 circle(s) from the link`, forever. Every circle created afterwards (above all the
//! `dm:` circles, which are minted on demand the first time two people message) was answered with
//! `ERR forbidden`, so those circles had **no store-and-forward at all**: a DM only landed if both
//! devices happened to be online simultaneously, which the user experienced as "received DMs only
//! show up on one of my devices". Re-pasting a fresh link was the only cure, and it was undone on
//! the next container restart (see `relay/docker/entrypoint.sh`).
//!
//! ENROLL turns the link into a *pairing handshake* rather than a frozen policy: once a member is
//! trusted, that member can keep teaching the relay which circles it belongs to. See
//! [`RelayAuth::learn`] for the authorization rule and why it is drawn where it is.
//!
//! ## Mailbox garbage collection (TOUCH + TTL)
//!
//! Event envelopes now seal deterministically, but the mailbox had already accumulated
//! thousands of legacy duplicates (a fresh random-sealed copy of every event per backfill
//! run, plus a full stale copy per epoch rotation) — ~6,700 entries for an 88-event circle,
//! re-LISTed on every 30s poll and re-circulated forever by mesh sync. Entries are opaque
//! to the relay and live keys are never re-PUT (`has()` hits skip the write), so a naive
//! mtime TTL would delete live history. GC therefore works on **client-declared liveness**:
//!
//! - Each member's app periodically (daily) sends `TOUCH` with the refs of every envelope
//!   it can deterministically re-seal (its OWN events + current key commit + roster) — one
//!   ~key-list request, not one round-trip per key. The relay bumps those files' mtimes and
//!   replies with the keys it does NOT hold, which the client re-PUTs (refresh = repair).
//!   `HAS` hits refresh mtime too.
//! - [`gc_sweep`] runs hourly on every relay host and deletes `haven/mailbox/**` entries
//!   whose mtime is older than [`MAILBOX_TTL`] (30 days). Live entries are touched daily by
//!   each active author; legacy duplicates, stale-epoch copies, and retention-expired
//!   events are never touched again, so they age out everywhere. By DEFAULT media
//!   (`haven/media/…`) and self-sync slots are NEVER swept; a relay OPERATOR may opt media
//!   into an age limit and/or a total-size cap via [`Retention`] (see [`gc_sweep_with`]) —
//!   age applies first, then oldest-first size eviction, so whichever rule frees more wins.
//! - Mesh sync is **age-preserving** so a deletion isn't resurrected: `AGES` reports each
//!   key's idle age, a puller skips mailbox entries already older than the TTL, and it
//!   back-dates the pulled file's mtime by the peer's age — dead entries age monotonically
//!   across the whole mesh instead of ping-ponging between relays with fresh mtimes.
//! - A first-enable grace ([`GC_GRACE`], 48h, tracked by a `.haven-gc-enabled` marker in
//!   the store root) gives every member a daily-refresh cycle to stamp live entries before
//!   the first sweep may delete anything (pre-GC stores have ancient mtimes on LIVE keys).
//!
//! Tradeoff (accepted, documented): an author inactive on ALL devices for > TTL stops
//! refreshing; their envelopes fall off relays until they return (their next refresh
//! re-PUTs every miss). Members' local stores are the source of truth — the relay is a
//! store-and-forward mailbox, not an archive.
//!
//! ## Content-addressed, relay-opaque
//!
//! A `<key>` is the circle's existing media ref — in practice a content hash of the
//! **already-sealed** blob (e.g. `mailbox/<circle>/<blake3-hex>`). The relay stores the
//! bytes verbatim and serves them verbatim; it never has a content key, so it can never
//! read a blob. It learns only: the (opaque) key string, the blob's byte length, and
//! that *some* node asked to put/get it. That is strictly the metadata the routing
//! header already exposes — never plaintext.
//!
//! Keys are validated and confined to the store directory (no `..`, no absolute paths,
//! no NUL), so a malicious peer cannot escape the store root.
//!
//! ```text
//!  consumer device                         relay / volunteer device
//!  ┌──────────────┐   iroh QUIC bi-stream  ┌──────────────────────────────┐
//!  │ BlobClient ──┼──── PUT/GET/HAS ──────►│ accept (ALPN "haven/blob/1")  │
//!  │ (sealed blob)│◄──── reply ────────────│   └─► <store_dir>/<key>       │
//!  └──────────────┘                        └──────────────────────────────┘
//! ```

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use anyhow::{anyhow, bail, Result};
use iroh::{
    endpoint::{Connection, Endpoint},
    EndpointAddr, EndpointId, SecretKey,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// ALPN for the native blob mailbox.
pub const BLOB_ALPN: &[u8] = b"haven/blob/1";

/// Hard cap on a single blob (matches the social transport's 256 MiB ceiling).
const MAX_BLOB: u64 = 256 * 1024 * 1024;

// ── Disk guard ─────────────────────────────────────────────────────────────────────────────────
//
// A host (the headless `haven-relay`) watches free space under its store and, when it falls below
// the operator's floor, caps the size of NEW writes it accepts — first to small control/mailbox
// writes only, then (critically low) to nothing. Reads, TOUCH/HAS, LIST and the GC keep working
// throughout, so members can still drain the mailbox and retention can free space; the cap lifts
// as soon as space comes back. Keyed by store root so several stores in one process (and parallel
// tests) never see each other's state. No entry = unlimited (every app-embedded relay).

fn put_limits() -> &'static Mutex<HashMap<PathBuf, u64>> {
    static L: std::sync::OnceLock<Mutex<HashMap<PathBuf, u64>>> = std::sync::OnceLock::new();
    L.get_or_init(Default::default)
}

/// Cap new PUTs into the store at `root` to `limit` bytes (`Some(0)` refuses every PUT), or lift
/// the cap (`None`).
pub fn set_put_limit(root: &Path, limit: Option<u64>) {
    let mut m = put_limits().lock().unwrap_or_else(|e| e.into_inner());
    match limit {
        Some(n) => {
            m.insert(root.to_path_buf(), n);
        }
        None => {
            m.remove(root);
        }
    }
}

/// May a PUT of `len` bytes land in the store at `root` right now?
pub fn put_allowed(root: &Path, len: u64) -> bool {
    let m = put_limits().lock().unwrap_or_else(|e| e.into_inner());
    m.get(root).map(|cap| len <= *cap).unwrap_or(true)
}

/// Is the store at `root` under disk pressure (any cap in force)?
pub fn under_disk_pressure(root: &Path) -> bool {
    put_limits().lock().unwrap_or_else(|e| e.into_inner()).contains_key(root)
}

/// Lock that tolerates poisoning: one request task that panicked while holding the auth map must
/// not turn every later request on the relay into a panic too.
pub(crate) fn plock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

// ── Request-body memory budget ─────────────────────────────────────────────────────────────────
//
// A PUT body is buffered whole (it is written atomically, and on HTTP it is checked against the
// digest the caller signed). One process-wide budget, shared by BOTH transports, bounds the bytes
// buffered at once: a burst of large uploads queues instead of allocating without limit. Before,
// only the HTTP interface had a budget and the iroh path allocated up to 256 MiB per stream.

/// Request-body bytes buffered at once across all connections and both transports, in MiB.
pub(crate) const BODY_BUDGET_MIB: u32 = 1024;

/// The process-wide body budget (1 MiB per permit).
pub(crate) fn body_budget() -> &'static tokio::sync::Semaphore {
    static B: std::sync::OnceLock<tokio::sync::Semaphore> = std::sync::OnceLock::new();
    B.get_or_init(|| tokio::sync::Semaphore::new(BODY_BUDGET_MIB as usize))
}

/// Most of the body budget one peer may hold at once (a quarter), so a single member cannot
/// starve everyone else's uploads.
const PEER_BODY_PERMITS: u32 = BODY_BUDGET_MIB / 4;
/// How long a PUT waits for budget before being told to retry later.
const BODY_ACQUIRE_WAIT: std::time::Duration = std::time::Duration::from_secs(20);
/// A body may not arrive slower than this on average (bytes per second), after a fixed head start.
/// This is a TOTAL deadline, not an idle timer: a trickle of single bytes cannot keep resetting it.
const BODY_MIN_RATE: u64 = 128 * 1024;
const BODY_BASE_ALLOWANCE: std::time::Duration = std::time::Duration::from_secs(30);

/// The most time a body of `len` bytes may take to arrive in full.
pub(crate) fn body_deadline(len: u64) -> std::time::Duration {
    BODY_BASE_ALLOWANCE + std::time::Duration::from_secs(len / BODY_MIN_RATE)
}

fn peer_body_use() -> &'static Mutex<HashMap<String, u32>> {
    static M: std::sync::OnceLock<Mutex<HashMap<String, u32>>> = std::sync::OnceLock::new();
    M.get_or_init(Default::default)
}

/// Budget held while one request body is buffered; released on drop.
pub(crate) struct BodyGuard {
    _permit: tokio::sync::SemaphorePermit<'static>,
    peer: String,
    n: u32,
}

impl Drop for BodyGuard {
    fn drop(&mut self) {
        let mut m = plock(peer_body_use());
        if let Some(v) = m.get_mut(&self.peer) {
            *v = v.saturating_sub(self.n);
            if *v == 0 {
                m.remove(&self.peer);
            }
        }
    }
}

/// Take the buffering budget for a `len`-byte body from `peer`: refused at once when the peer
/// already holds its share, and after a bounded wait when the whole budget is busy.
pub(crate) async fn acquire_body(peer: &str, len: u64) -> Option<BodyGuard> {
    let n = body_permits(len);
    {
        let mut m = plock(peer_body_use());
        let held = m.entry(peer.to_lowercase()).or_insert(0);
        if *held + n > PEER_BODY_PERMITS {
            return None;
        }
        *held += n;
    }
    let peer = peer.to_lowercase();
    let release = |peer: &str| {
        let mut m = plock(peer_body_use());
        if let Some(v) = m.get_mut(peer) {
            *v = v.saturating_sub(n);
            if *v == 0 {
                m.remove(peer);
            }
        }
    };
    match tokio::time::timeout(BODY_ACQUIRE_WAIT, body_budget().acquire_many(n)).await {
        Ok(Ok(permit)) => Some(BodyGuard { _permit: permit, peer, n }),
        _ => {
            release(&peer);
            None
        }
    }
}

/// Semaphore permits (1 MiB each, at least one) a body of `len` bytes holds while buffered.
pub(crate) fn body_permits(len: u64) -> u32 {
    len.div_ceil(1 << 20).clamp(1, BODY_BUDGET_MIB as u64) as u32
}

/// The largest body a PUT to `key` may carry, decided from the key alone so an oversized body is
/// refused BEFORE it is read or allocated. Self-describing namespaces have small, known shapes;
/// everything else keeps the general blob cap.
pub(crate) fn max_put_len(key: &str) -> u64 {
    if key.starts_with(INVITE_PREFIX) {
        return MAX_INVITE_BLOB as u64;
    }
    if crate::discovery::discovery_node(key).is_some() {
        return crate::discovery::MAX_RECORD as u64;
    }
    if key.starts_with(DEVROSTER_PREFIX) {
        return MAX_DEVROSTER_BLOB;
    }
    if media_scope_marker(key).is_some() {
        return 1024;
    }
    if self_sync_account(key).is_some() {
        return MAX_SELF_BLOB;
    }
    MAX_BLOB
}

/// Largest single self-sync slot (`haven/self/<acct>/…`). A slot is a small sealed account-state
/// snapshot; the cap only has to stop the lane from being a free large-blob store.
pub(crate) const MAX_SELF_BLOB: u64 = 8 * 1024 * 1024;
/// Per-account self-sync budget for an account the relay serves (a member's fleet), and for one it
/// does not (self-sync is open to any account's own devices, so a stranger gets a small shelf).
const SELF_KNOWN_KEYS: usize = 256;
const SELF_KNOWN_BYTES: u64 = 64 * 1024 * 1024;
const SELF_STRANGER_KEYS: usize = 32;
const SELF_STRANGER_BYTES: u64 = 4 * 1024 * 1024;
/// Whole-relay ceilings: all self-sync slots, and the part held for accounts the relay does not serve.
const SELF_TOTAL_BYTES: u64 = 4 * 1024 * 1024 * 1024;
const SELF_STRANGER_TOTAL_BYTES: u64 = 512 * 1024 * 1024;
/// A self-sync slot nobody has re-written for this long is dropped by the hourly sweep (the owning
/// device simply re-publishes on its next sync).
pub(crate) const SELF_SLOT_MAX_AGE: std::time::Duration = std::time::Duration::from_secs(90 * 24 * 3600);

#[path = "blobstore_shelf.rs"]
pub(crate) mod shelf;

/// Room for a self-sync write of `new_len` bytes at `key`? A re-write of a slot already held only
/// has to respect the per-slot cap; a NEW slot must fit the account's budget (large for a member's
/// fleet, small for a stranger's) and the relay-wide ceilings. `serves_acct(acct)` says whether the
/// relay serves that account or any of its devices (the writing peer included).
#[cfg(test)]
pub(crate) fn self_room(root: &Path, key: &str, new_len: u64, serves_acct: &dyn Fn(&str) -> bool) -> bool {
    // Check and record in one step (see `shelf`); a caller that writes the slot itself holds the
    // reservation across the write instead.
    shelf::self_reserve(root, key, new_len, serves_acct).map(|r| r.commit()).is_some()
}

/// Does the relay serve `acct` — is the account id, or any device of it, a member of a circle it
/// serves? (`peer` is the writer, whose own membership also counts.)
pub(crate) fn serves_self_account(auth: &Arc<Mutex<RelayAuth>>, acct: &str, peer: &str) -> bool {
    let a = plock(auth);
    a.is_known(peer)
        || a.is_known(acct)
        || a.account_devices.get(&acct.to_lowercase()).map(|d| d.iter().any(|x| a.is_known(x))).unwrap_or(false)
}

/// Largest device-roster blob a relay stores: a hybrid account bundle plus a signed device list.
/// Real rosters are a few KB; the cap only has to stop a roster from being a free large blob.
const MAX_DEVROSTER_BLOB: u64 = 256 * 1024;

/// Bound how long ANY single blob-client op may block. Without this a relay that accepts the QUIC
/// connection but then never replies hangs the `await` forever — so the caller's serial fan-out
/// stalls on that one relay and never records a failure (so backoff never engages). One dead/hung
/// relay could therefore freeze posting/polling for ALL relays. A 30s ceiling on small ops, 30s
/// without progress on a transfer (`with_upload_progress`, `read_while_moving`), and a faster 12s
/// dial cap bound the hang so a bad relay fails fast, records a strike, and gets backed off —
/// isolating it from the healthy relays.
const OP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);
const DIAL_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(12);

/// Run a blob-client op under `OP_TIMEOUT`, turning a hang into a prompt error (so the caller records
/// a relay failure and backs it off instead of stalling forever).
async fn with_timeout<F, T>(what: &str, fut: F) -> Result<T>
where
    F: std::future::Future<Output = Result<T>>,
{
    match tokio::time::timeout(OP_TIMEOUT, fut).await {
        Ok(r) => r,
        Err(_) => bail!("relay {what} timed out"),
    }
}
/// How long a transfer may go without the far side showing any sign of receiving (PUT) or sending
/// (GET) before it is given up as dead.
const STALL_TIMEOUT: std::time::Duration = OP_TIMEOUT;
/// The slowest a GET may run on average once its head start is spent (bytes per second). Low on
/// purpose: a slow link that keeps delivering must finish. It only stops an endless trickle.
const GET_MIN_RATE: u64 = 16 * 1024;

/// The most time a GET that has received `got` bytes so far may have taken.
fn get_deadline(got: u64) -> std::time::Duration {
    OP_TIMEOUT + std::time::Duration::from_secs(got / GET_MIN_RATE)
}

/// Run the body half of a PUT for as long as it is getting across.
///
/// `OP_TIMEOUT` used to cover the whole transfer whatever its size, so an 8 MB part of a video had
/// to average 2.2 Mbps or be thrown away at 30 s, and every retry met the same wall while the relay
/// itself allows [`body_deadline`]. QUIC takes the whole body into its send buffer at once, so the
/// writes say nothing about progress; the acknowledgements coming back do. No acknowledgement for
/// `STALL_TIMEOUT` = the path is dead; otherwise the relay's own deadline for this size applies
/// (30 s for a small blob, exactly as before).
async fn with_upload_progress<F, T>(conn: &Connection, len: u64, fut: F) -> Result<T>
where
    F: std::future::Future<Output = Result<T>>,
{
    crate::while_acked(conn, STALL_TIMEOUT, body_deadline(len), fut)
        .await
        .unwrap_or_else(|| Err(anyhow!("relay put timed out")))
}

/// Read a GET reply for as long as bytes keep arriving (see [`with_upload_progress`] for why the
/// transfer is not held to one fixed time).
async fn read_while_moving(recv: &mut iroh::endpoint::RecvStream) -> Result<Vec<u8>> {
    let start = tokio::time::Instant::now();
    let mut out = Vec::new();
    loop {
        let left = get_deadline(out.len() as u64).saturating_sub(start.elapsed());
        let chunk = tokio::time::timeout(left.min(STALL_TIMEOUT), recv.read_chunk(256 * 1024))
            .await
            .map_err(|_| anyhow!("relay get timed out"))?
            .ah()?;
        let Some(chunk) = chunk else { return Ok(out) };
        if (out.len() + chunk.len()) as u64 > MAX_BLOB {
            bail!("blob too large");
        }
        out.extend_from_slice(&chunk);
    }
}
/// Hard cap on a key length (keys are short content-addressed paths).
const MAX_KEY: usize = 512;

/// Cap on an ENROLL body — 256 members × 65 bytes, rounded up. Sized from `MAX_ENROLL_MEMBERS` so
/// an over-long body is rejected before it is buffered, not after.
const MAX_ENROLL_BODY: u64 = 24 * 1024;
/// Hard cap on a TOUCH request body (newline-joined keys — thousands of refs fit easily).
const MAX_TOUCH_BODY: u64 = 256 * 1024;

/// The namespace mailbox GC applies to. Self-sync slots are never swept; media is swept
/// ONLY when the operator opts into a limit (see [`Retention`]).
pub(crate) const MAILBOX_PREFIX: &str = "haven/mailbox/";
/// The namespace operator-chosen media retention applies to.
pub(crate) const MEDIA_PREFIX: &str = "haven/media/";

// ---- media scope markers -------------------------------------------------------------------
//
// A media ref names no circle, so before these markers a sibling relay that shared ONE circle with
// us replicated ALL of our media — a private circle's or a DM's ciphertext landed on a friend's
// relay that serves neither. The uploader now writes `haven/media/<ref>.c/<circle>` (a tiny,
// content-free marker) to each relay BEFORE the blob; it scopes the ref to that circle. A ref may
// carry several markers (the same media shared into more than one circle). Mesh replication then
// treats a scoped ref exactly like a mailbox of its circle(s): listed to, and pulled by, only the
// relays that serve one of them. A ref WITHOUT markers (written by an older client) keeps the old
// behavior — it replicates to every sibling — because refusing it would strand media for old
// clients whose only path to a friend is the mesh. The marker sits UNDER the media namespace, so
// older relays store it under the same auth + retention as media and older clients never see it
// (nobody lists media). See docs/RELAY-AND-DEPLOY.md ▸ "Media scope".

/// The directory suffix that holds a ref's scope markers (`<ref>.c/<circle>`), next to the chunk
/// directory `<ref>.p/`.
const MEDIA_SCOPE_DIR_SUFFIX: &str = ".c";
/// The body of a scope marker. Content-free: the KEY is the information.
pub const MEDIA_SCOPE_BODY: &[u8] = b"1";

/// The scope marker key that says media `reference` belongs to `circle`.
pub fn media_scope_key(reference: &str, circle: &str) -> String {
    format!("{MEDIA_PREFIX}{reference}{MEDIA_SCOPE_DIR_SUFFIX}/{circle}")
}

/// `(ref, circle)` of a scope marker key (`haven/media/<ref>.c/<circle>`), else None.
fn media_scope_marker(key: &str) -> Option<(&str, &str)> {
    let rest = key.strip_prefix(MEDIA_PREFIX)?;
    let (head, circle) = rest.rsplit_once('/')?;
    let r = head.strip_suffix(MEDIA_SCOPE_DIR_SUFFIX)?;
    (!r.is_empty() && !circle.is_empty()).then_some((r, circle))
}

/// The ref a media key belongs to: the blob itself (`haven/media/<ref>`), one of its chunk windows
/// (`<ref>.p/<i>`) or one of its scope markers (`<ref>.c/<circle>`). None outside the namespace.
fn media_ref(key: &str) -> Option<&str> {
    let rest = key.strip_prefix(MEDIA_PREFIX)?;
    if let Some((head, _)) = rest.rsplit_once('/') {
        if let Some(r) = head.strip_suffix(".p").or_else(|| head.strip_suffix(MEDIA_SCOPE_DIR_SUFFIX)) {
            return (!r.is_empty()).then_some(r);
        }
    }
    (!rest.is_empty()).then_some(rest)
}

/// The circle a key NAMES: a mailbox's circle, or the circle of a media scope marker. Every
/// per-circle gate (member/sibling reads and writes, listings, the mesh pull) keys off this.
fn key_circle(key: &str) -> Option<&str> {
    mailbox_circle(key).or_else(|| media_scope_marker(key).map(|(_, c)| c))
}

/// The circles this store has scoped media `reference` to (its local markers).
pub(crate) fn local_media_scopes(root: &Path, reference: &str) -> Vec<String> {
    let mut keys = Vec::new();
    if let Ok(dir) = safe_path(root, &format!("{MEDIA_PREFIX}{reference}{MEDIA_SCOPE_DIR_SUFFIX}")) {
        collect_keys(root, &dir, &mut keys);
    }
    keys.iter().filter_map(|k| media_scope_marker(k).map(|(_, c)| c.to_string())).collect()
}

/// ref → circles, from the scope markers in a peer's inventory.
fn peer_media_scopes(peer_keys: &[(String, u64)]) -> HashMap<&str, Vec<&str>> {
    let mut out: HashMap<&str, Vec<&str>> = HashMap::new();
    for (k, _) in peer_keys {
        if let Some((r, c)) = media_scope_marker(k) {
            out.entry(r).or_default().push(c);
        }
    }
    out
}

/// Is `path` (on disk) a media scope marker? Its parent directory is `<ref>.c`.
fn is_scope_marker_path(path: &Path) -> bool {
    path.parent()
        .and_then(|d| d.file_name())
        .map(|n| n.to_string_lossy().ends_with(MEDIA_SCOPE_DIR_SUFFIX))
        .unwrap_or(false)
}

/// Drop from a listing everything `peer` may not see: keys that name a circle (mailboxes, scope
/// markers) per [`RelayAuth::listing_visible`], and media blobs/windows whose ref is scoped to
/// circles `peer` neither belongs to nor replicates. Unscoped (legacy) media stays visible.
pub(crate) fn listing_retain<T>(root: &Path, a: &RelayAuth, peer: &str, items: &mut Vec<T>, key: impl Fn(&T) -> &str) {
    let mut scopes: HashMap<String, Vec<String>> = HashMap::new();
    items.retain(|it| {
        let k = key(it);
        if !a.listing_visible(peer, k) || !namespace_listable(a, peer, k) {
            return false;
        }
        if media_scope_marker(k).is_some() {
            return true; // judged by its circle above
        }
        let Some(r) = media_ref(k) else { return true };
        let sc = scopes.entry(r.to_string()).or_insert_with(|| local_media_scopes(root, r));
        sc.is_empty() || sc.iter().any(|c| a.circle_visible(peer, c))
    });
}
/// A mailbox entry idle (no PUT / HAS hit / TOUCH) longer than this is garbage-collected.
/// Clients refresh their live refs daily, so 30 days tolerates a month of total inactivity.
pub const MAILBOX_TTL: std::time::Duration = std::time::Duration::from_secs(30 * 24 * 3600);
/// Mailbox CONTROL-PLANE entries — keys the apps write under a circle mailbox that are not posts:
///
/// * `haven/mailbox/<circle>/__relay__/<relay>/<id>` — a durable frame-19 relay ANNOUNCE (sealed
///   `{node, urls, token, derp, turn…}`). Only the newest few per (circle, relay) say anything a
///   reader needs; every older one is superseded.
/// * `haven/mailbox/<circle>/__live__/<dest>/<hash>` — an HTTP live-lane CALL FRAME, claimed by the
///   callee's 2 s in-call poll within seconds and meaningless minutes later.
///
/// They used to share the posts' liveness rule — kept while anyone TOUCHes them — and every Apple
/// device TOUCHes every mailbox key it has ever ingested (`touchHeldKeys`), these included. So
/// none of them ever died: Blaine's NAS relay (2026-10-06) held 194k announces and 208k call
/// frames against 65k real posts, re-listed by every member poll and every sibling's 15 s AGES,
/// which is where its 130–250 % CPU went. A sibling whose copies stayed TOUCH-fresh (the Mac's
/// in-app relay) also handed back, by mesh pull, whatever this relay's TTL sweep had just deleted
/// — 30k announces up to 2½ months old re-pulled in one evening, none of them new.
///
/// Their retention is now their own (see [`sweep_control`]): TOUCH / HAS never refresh them, call
/// frames go after [`LIVE_TTL`], announces keep the newest [`ANNOUNCE_KEEP`] per (circle, relay)
/// plus anything younger than [`ANNOUNCE_FRESH`], and the mesh never pulls what that rule would
/// delete (see [`keys_to_pull`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ControlClass {
    /// `…/__relay__/<relay>/<id>`
    Announce,
    /// `…/__live__/<dest>/<hash>`
    Live,
}

/// The control-plane class of a mailbox key, for the EXACT shapes the apps write
/// (`haven/mailbox/<circle>/<__relay__|__live__>/<a>/<b>`); anything else is an ordinary entry.
pub(crate) fn control_class(key: &str) -> Option<ControlClass> {
    let rest = key.strip_prefix(MAILBOX_PREFIX)?;
    let parts: Vec<&str> = rest.split('/').collect();
    if parts.len() != 4 || parts.iter().any(|p| p.is_empty()) {
        return None;
    }
    match parts[1] {
        "__relay__" => Some(ControlClass::Announce),
        "__live__" => Some(ControlClass::Live),
        _ => None,
    }
}

/// The `(circle, relay)` group of an announce key — the key up to its last `/`.
fn announce_group(key: &str) -> &str {
    key.rsplit_once('/').map(|(g, _)| g).unwrap_or(key)
}

/// A live-lane call frame older than this is garbage-collected (the callee claims frames within
/// seconds; a call's setup times out long before an hour).
pub const LIVE_TTL: std::time::Duration = std::time::Duration::from_secs(3600);
/// The mesh only replicates a call frame younger than this — a sibling pulling an older one could
/// only hand the callee a call that is already over.
pub const LIVE_PULL_MAX_AGE: std::time::Duration = std::time::Duration::from_secs(120);
/// Announces kept per `(circle, relay)` regardless of age: the newest ones by write time. They
/// are what a member who was away learns the relay's current front door from, so they are kept
/// even past the mailbox TTL (a relay whose interface never changes is announced once).
pub const ANNOUNCE_KEEP: usize = 4;
/// Announces younger than this are kept whatever their rank, so a burst of re-announces from
/// several members is still all readable for a while.
pub const ANNOUNCE_FRESH: std::time::Duration = std::time::Duration::from_secs(2 * 24 * 3600);

/// After GC is first enabled on a store, wait this long before the first deletion — every
/// member gets a daily-refresh cycle to stamp its live entries (pre-GC mtimes are ancient).
pub const GC_GRACE: std::time::Duration = std::time::Duration::from_secs(48 * 3600);
/// How often a relay host runs [`gc_sweep`].
pub const GC_INTERVAL: std::time::Duration = std::time::Duration::from_secs(3600);

/// Operator-chosen retention policy for a relay store. **The default is exactly today's
/// behavior** — mailbox entries age out after [`MAILBOX_TTL`], media is NEVER deleted — so
/// an app-embedded relay that never touches this changes nothing. A relay operator may:
///
/// * override the mailbox TTL,
/// * cap media by AGE (idle time, same TOUCH/HAS-refresh liveness clock the mailbox uses),
/// * cap media by TOTAL SIZE (oldest-first eviction until under the cap),
///
/// or any combination. Age applies before size in a sweep, so when both are set whichever
/// rule deletes more wins — the operator's "least amount of space" intent.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Retention {
    /// Idle TTL for `haven/mailbox/**` entries.
    pub mailbox_ttl: std::time::Duration,
    /// Idle TTL for `haven/media/**` blobs. `None` = never age out (today's behavior).
    pub media_max_age: Option<std::time::Duration>,
    /// Total-size cap on `haven/media/**`. `None` = unbounded (today's behavior).
    pub media_max_bytes: Option<u64>,
    /// First-enable grace before the first sweep may delete anything ([`GC_GRACE`]). Only ever
    /// changed by a DEBUG `haven-relay` under the e2e harness (see the CLI's QA env) — a release
    /// relay always runs the constant.
    pub gc_grace: std::time::Duration,
    /// How often the hosted relay sweeps ([`GC_INTERVAL`]). Same DEBUG-only override as `gc_grace`.
    pub gc_interval: std::time::Duration,
}

impl Default for Retention {
    fn default() -> Self {
        Self {
            mailbox_ttl: MAILBOX_TTL,
            media_max_age: None,
            media_max_bytes: None,
            gc_grace: GC_GRACE,
            gc_interval: GC_INTERVAL,
        }
    }
}

impl Retention {
    /// True when the operator opted into ANY media limit (the media sweep runs at all).
    pub fn media_limited(&self) -> bool {
        self.media_max_age.is_some() || self.media_max_bytes.is_some()
    }
}

/// What one [`gc_sweep_with`] pass did — the operator-visibility numbers a relay host logs.
#[derive(Clone, Copy, Debug, Default)]
pub struct GcStats {
    /// Mailbox entries (+ stale `.part` temps) deleted by the TTL sweep.
    pub mailbox_deleted: usize,
    /// Media blobs deleted because they exceeded `media_max_age`.
    pub media_deleted_age: usize,
    /// Media blobs evicted (oldest-first) to get under `media_max_bytes`.
    pub media_deleted_size: usize,
    /// Media bytes freed this pass (age + size deletions combined).
    pub media_bytes_freed: u64,
    /// Media store total AFTER the pass (only measured when a media limit is set).
    pub media_bytes_total: u64,
    /// Abandoned `.part` temp files (> 1h) removed anywhere else in the store.
    pub parts_deleted: usize,
    /// Mailbox control-plane entries (superseded relay announces, stale call frames) deleted by
    /// [`sweep_control`].
    pub control_deleted: usize,
    /// Bytes those control-plane deletions freed.
    pub control_bytes_freed: u64,
    /// Expired invite blobs and discovery records deleted ([`sweep_expiring`]).
    pub expiring_deleted: usize,
}

/// Human-readable byte count for operator output ("1.5 GB", "512 MB", "980 B").
pub fn fmt_bytes(n: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut v = n as f64;
    let mut i = 0;
    while v >= 1024.0 && i < UNITS.len() - 1 {
        v /= 1024.0;
        i += 1;
    }
    if i == 0 {
        format!("{n} B")
    } else {
        format!("{:.1} {}", v, UNITS[i])
    }
}

// --- request framing ----------------------------------------------------------------
//
// Each request is a single iroh bi-stream:
//   verb : 1 byte  (b'P' put, b'G' get, b'H' has, b'L' list)
//   klen : u16 BE
//   key  : klen bytes (utf-8, validated)
//   blen : u64 BE   (PUT only; 0 for others)
//   body : blen bytes (PUT only)
// The reply is read to end-of-stream:
//   PUT  -> b"OK"        | b"ERR" + reason
//   GET  -> body bytes   | b"\0MISS"   (a real blob never starts with a NUL byte we
//                                        emit; MISS is disambiguated by the sentinel)
//   HAS  -> b"HIT" | b"MISS"
//   LIST -> newline-joined keys (may be empty)
//
// GET/LIST stream the body directly (the body *is* the reply), so there is no length
// prefix to read on the happy path; a MISS is the 5-byte sentinel `\0MISS`.

pub(crate) const VERB_PUT: u8 = b'P';
pub(crate) const VERB_GET: u8 = b'G';
pub(crate) const VERB_HAS: u8 = b'H';
pub(crate) const VERB_LIST: u8 = b'L';
/// Refresh liveness of a batch of keys (body = newline-joined keys under the header prefix).
pub(crate) const VERB_TOUCH: u8 = b'T';
/// LIST with idle ages ("<age-secs> <key>" lines) — for age-preserving mesh sync.
pub(crate) const VERB_AGES: u8 = b'A';
/// Teach the relay an ADDITIONAL circle + members (key = `haven/enroll/<circle>`, body =
/// newline-joined member node hexes). Reply `OK` | `ERR …`. An older relay binary does not know
/// this verb and answers `ERR verb`, which is exactly the "degrade to today's behaviour" path a
/// new client needs — so callers must treat any error here as non-fatal.
///
/// Iroh-only, deliberately: the HTTP transport ([`crate::httprelay`]) has a closed set of routes
/// (`/k/`, `/l/`, `/t/`) and none of them map to this verb, so it cannot widen a relay's policy.
/// Every client already speaks iroh (that is how it learned the relay's node id), and keeping a
/// policy-mutating op on the QUIC-authenticated path means the caller's identity is the endpoint
/// key itself rather than a per-request signature over a shared token.
pub(crate) const VERB_ENROLL: u8 = b'E';
/// Teach the relay WHO ELSE serves a circle (key = `haven/enroll/<circle>`, body = newline-joined
/// relay node hexes), so it can mesh-replicate with its siblings.
///
/// The apps mesh automatically — they know every relay in the circle and pull from each one. A
/// HEADLESS relay knew only the `--peer` hexes its operator typed, so replication ran one way: the
/// app pulled from the NAS, the NAS never pulled back, and anything uploaded while it was offline
/// stayed missing there forever. It already auto-learns CIRCLES from paired members; this is the
/// same idea for siblings. An older relay answers `ERR verb` — the same degrade path ENROLL has.
pub(crate) const VERB_ENROLL_RELAYS: u8 = b'R';

/// First line of an ENROLL body that REPLACES the circle's member set instead of adding to it
/// (the circle's creator removing a member — see [`RelayAuth::replace_members`]).
pub(crate) const ENROLL_REPLACE_MARKER: &str = "!replace";

/// Sentinel returned by GET when the key is absent. Chosen to be distinguishable from a
/// stored blob: it begins with a NUL and is exactly these 5 bytes.
const MISS: &[u8] = b"\0MISS";

trait IntoAnyhow<T> {
    fn ah(self) -> Result<T>;
}
impl<T, E: std::fmt::Debug> IntoAnyhow<T> for std::result::Result<T, E> {
    fn ah(self) -> Result<T> {
        self.map_err(|e| anyhow!("{e:?}"))
    }
}

/// Pure mesh-sync decision: of the `(key, idle-age-secs)` pairs a peer advertises, which
/// should we pull? Those that (a) stay inside our namespace (no traversal / absolute /
/// `..`), (b) we don't already hold, and (c) aren't already past OUR OWN retention limits —
/// pulling one of those would RESURRECT an entry we just deleted (or are about to delete),
/// which is exactly how dead entries used to circulate forever. For mailbox entries the
/// limit is the mailbox TTL; for media it's the operator's `media_max_age` (when set) plus
/// the size-eviction horizon (see [`read_media_horizon`] — everything at or older than the
/// newest blob the size cap evicted stays evicted, otherwise a size-capped relay would
/// re-pull the oldest blobs every mesh tick just to evict them again next sweep). Each
/// relay filters by its OWN policy only — siblings with laxer limits keep their copies;
/// absence here is a local cutoff, never a tombstone. Capped at `MAX_SYNC_PULL`. Factored
/// out so the set-difference + safety + age logic is unit-testable without a live network.
/// (A legacy peer that can't report ages advertises age 0, i.e. "fresh" — old
/// pull-everything behavior during the transition.)
#[cfg_attr(not(test), allow(dead_code))] // the mesh pass calls `keys_to_pull_held`
pub(crate) fn keys_to_pull(
    root: &Path,
    peer_keys: &[(String, u64)],
    retention: &Retention,
    serves_circle: &(dyn Fn(&str) -> bool + Sync),
) -> Vec<(String, u64)> {
    let held: HashSet<String> = local_list(root, SYNC_PREFIX).into_iter().collect();
    keys_to_pull_held(root, &held, peer_keys, retention, serves_circle)
}

/// [`keys_to_pull`] against an already-taken inventory of what we hold under [`SYNC_PREFIX`]
/// (so an async caller can take it on a blocking thread).
pub(crate) fn keys_to_pull_held(
    root: &Path,
    held: &HashSet<String>,
    peer_keys: &[(String, u64)],
    retention: &Retention,
    serves_circle: &(dyn Fn(&str) -> bool + Sync),
) -> Vec<(String, u64)> {
    let mailbox_ttl = retention.mailbox_ttl.as_secs();
    let media_ttl = retention.media_max_age.map(|d| d.as_secs());
    let horizon = read_media_horizon(root);
    let now_secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let peer_scopes = peer_media_scopes(peer_keys);
    let mut local_scopes: HashMap<&str, Vec<String>> = HashMap::new();
    let mut out = Vec::new();
    // `held`: what we already hold, from one cached walk — one stat per directory. Checking each
    // advertised key with `is_file()` was a stat per key per sibling per 15 s pass.
    // Control-plane entries: pull only what our own retention would keep (see `ControlClass`).
    // Announces: the peer's newest ANNOUNCE_KEEP per (circle, relay). Not "anything fresh" — a
    // sibling that still refreshes superseded announces on TOUCH advertises all of them as fresh,
    // and we'd re-pull thousands only to delete them again.
    let announces_wanted: HashSet<&str> = {
        let mut groups: HashMap<&str, Vec<(u64, &str)>> = HashMap::new();
        for (k, age) in peer_keys {
            if control_class(k) == Some(ControlClass::Announce) {
                groups.entry(announce_group(k)).or_default().push((*age, k.as_str()));
            }
        }
        groups
            .into_values()
            .flat_map(|mut g| {
                g.sort();
                g.into_iter().take(ANNOUNCE_KEEP).map(|(_, k)| k)
            })
            .collect()
    };
    for (key, age) in peer_keys {
        if out.len() >= MAX_SYNC_PULL {
            break;
        }
        // A relay's emoji pack belongs to ITS operator and is never replicated: a mesh copy is only
        // ever taken once (an existing key is not re-pulled), so it would freeze at the revision the
        // sibling had that day and go on serving emoji the operator has since removed or replaced.
        if key.starts_with(EMOJI_PREFIX) {
            continue;
        }
        match control_class(key) {
            Some(ControlClass::Live) if *age > LIVE_PULL_MAX_AGE.as_secs() => continue,
            Some(ControlClass::Announce) if !announces_wanted.contains(key.as_str()) => continue,
            // The newest announces outlive the mailbox TTL here (see `ANNOUNCE_KEEP`).
            Some(ControlClass::Announce) => {}
            _ if *age >= mailbox_ttl && key.starts_with(MAILBOX_PREFIX) => {
                continue; // expired on the peer's clock → never resurrect
            }
            _ => {}
        }
        if let Some(c) = key_circle(key) {
            if !serves_circle(c) {
                // A mailbox (or media scope marker) of a circle we don't serve is not ours to hold
                // (an older sibling may still offer it).
                continue;
            }
        } else if let Some(r) = media_ref(key) {
            // Media scoped to circles (markers on the peer or here): only if we serve one of them.
            // Unscoped media — written by an older client — replicates as it always did.
            let local = local_scopes.entry(r).or_insert_with(|| local_media_scopes(root, r));
            let peer = peer_scopes.get(r).map(|v| v.as_slice()).unwrap_or(&[]);
            let scoped = !local.is_empty() || !peer.is_empty();
            if scoped && !local.iter().any(|c| serves_circle(c)) && !peer.iter().any(|c| serves_circle(c)) {
                continue;
            }
        }
        if key.starts_with(MEDIA_PREFIX) {
            if media_ttl.is_some_and(|ttl| *age >= ttl) {
                continue; // past OUR media age limit → we'd delete it next sweep anyway
            }
            // Older (by write time) than the newest blob the size cap already evicted →
            // pulling it would just be evicted again next sweep (pull/evict churn loop).
            // The slack absorbs age-granularity/clock skew between us and the peer: a peer's
            // copy of the very blob we evicted computes a hair "newer" than our recorded
            // horizon, which would defeat the guard without it.
            const HORIZON_SLACK_SECS: u64 = 600;
            if horizon > 0
                && now_secs.saturating_sub(*age) <= horizon.saturating_add(HORIZON_SLACK_SECS)
            {
                continue;
            }
        }
        let Ok(p) = safe_path(root, key) else { continue }; // escapes our namespace → never pull
        let have = if key.starts_with("haven/") { held.contains(key.as_str()) } else { p.is_file() };
        if !have {
            out.push((key.clone(), *age));
        }
    }
    out
}

/// Bump a stored blob's mtime to "now" — the liveness stamp GC ages against.
fn touch_now(path: &Path) {
    let _ = std::fs::File::options()
        .write(true)
        .open(path)
        .and_then(|f| f.set_modified(std::time::SystemTime::now()));
    crate::dircache::note_mtime_changed(path);
}

/// Is this stored MAILBOX entry dead — idle past the relay's TTL with the GC past its first-enable
/// grace, i.e. the next sweep deletes it? Inside the grace nothing is dead: that window exists so
/// members' TOUCH traffic can stamp the live entries of a relay that just started sweeping, and a
/// TOUCH there must still revive. Only the mailbox ages out; every other namespace is permanent.
pub(crate) fn mailbox_expired(root: &Path, key: &str, path: &Path, expiry: Option<MailboxExpiry>) -> bool {
    let Some(MailboxExpiry { ttl, grace }) = expiry else { return false };
    if !key.starts_with(MAILBOX_PREFIX) || idle_age_secs(path) <= ttl.as_secs() {
        return false;
    }
    let marker = root.join(".haven-gc-enabled");
    marker.is_file() && idle_age_secs(&marker) >= grace.as_secs()
}

/// Back-date a just-pulled blob's mtime by the peer's reported idle age, so replication
/// preserves age instead of resetting it (resetting is what resurrected dead entries).
fn backdate(path: &Path, age_secs: u64) {
    if age_secs == 0 {
        return; // already "now"
    }
    let then = std::time::SystemTime::now() - std::time::Duration::from_secs(age_secs);
    let _ = std::fs::File::options().write(true).open(path).and_then(|f| f.set_modified(then));
    crate::dircache::note_mtime_changed(path);
}

/// Seconds since a file was last written/touched (0 on any error → treated as fresh, so a
/// filesystem hiccup can never make an entry look expired).
fn idle_age_secs(path: &Path) -> u64 {
    std::fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| std::time::SystemTime::now().duration_since(t).ok())
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn decode_hex32_opt(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for i in 0..32 {
        out[i] = u8::from_str_radix(s.get(i * 2..i * 2 + 2)?, 16).ok()?;
    }
    Some(out)
}

/// Escape a key component for on-disk storage: `%` → `%25`, `:` → `%3A`. Colons are illegal in
/// NTFS names (alternate data streams) and used to be REJECTED outright here — which silently made
/// every DM mailbox key (`haven/mailbox/dm:<a>-<b>/<hash>`) unstorable on EVERY platform: DMs
/// never landed on any relay, so an offline recipient only ever saw the push banner, never the
/// message. Keys keep their colons on the wire; only the disk mapping is escaped.
pub(crate) fn encode_comp(comp: &str) -> String {
    comp.replace('%', "%25").replace(':', "%3A")
}

/// Reverse of [`encode_comp`] (order matters: `%3A` first, then `%25`).
pub(crate) fn decode_comp(name: &str) -> String {
    name.replace("%3A", ":").replace("%25", "%")
}

/// A temp file beside `path` that no other write shares: `<name>.<random>.part`. The old
/// `with_extension("part")` mapped keys with a common stem (`a.b`, `a.c`) onto one temp file, so two
/// in-flight writes could swap contents. Keys ending in `.part` are refused by [`safe_path`], so a
/// key can never name another write's temp either.
pub(crate) fn unique_tmp(path: &Path) -> PathBuf {
    use rand::TryRng;
    let mut r = [0u8; 8];
    rand::rngs::SysRng.try_fill_bytes(&mut r).expect("OS CSPRNG unavailable");
    let mut name = path.file_name().map(|n| n.to_os_string()).unwrap_or_default();
    name.push(format!(".{}.part", hex(&r)));
    path.with_file_name(name)
}

pub(crate) fn safe_path(root: &Path, key: &str) -> Result<PathBuf> {
    if key.is_empty() || key.len() > MAX_KEY {
        bail!("bad key length");
    }
    if key.contains('\0') || key.starts_with('/') || key.starts_with('\\') {
        bail!("illegal key");
    }
    // A LIST prefix legitimately ends in "/" ("haven/mailbox/<circle>/"); the empty trailing
    // component must not fail the whole key.
    let key = key.strip_suffix('/').or_else(|| key.strip_suffix('\\')).unwrap_or(key);
    let mut out = root.to_path_buf();
    for comp in key.split(['/', '\\']) {
        if comp.is_empty() || comp == "." || comp == ".." {
            bail!("illegal key component");
        }
        // Store components escaped (`:`/`%` → percent form) so keys like `dm:<a>-<b>` are
        // representable on every filesystem, Windows included.
        out.push(encode_comp(comp));
    }
    // `.part` is the temp-file suffix: a key may not name one (it would be hidden from listings
    // and could collide with an in-flight write).
    if key.ends_with(".part") {
        bail!("illegal key suffix");
    }
    // Final guard: the resolved path must remain under root once we strip non-existent
    // tail components (we can't canonicalize a not-yet-created file).
    debug_assert!(out.starts_with(root));
    if !out.starts_with(root) {
        bail!("key escapes store root");
    }
    Ok(out)
}

// --- server side ---------------------------------------------------------------------

/// A relay-side **local-disk blob store** served over iroh. Stores and serves
/// content-addressed sealed blobs from `root`; it never decrypts them.
/// Most blobs to pull from a single peer in one anti-entropy pass — a backstop against a
/// misbehaving/over-eager peer flooding our disk. The pass simply resumes next tick.
const MAX_SYNC_PULL: usize = 20_000;

/// Key prefix the mailbox + media blobs all live under, so a sync only ever touches Haven's
/// own namespace (never arbitrary peer-supplied paths). `LIST` forbids an empty key, so this
/// non-empty root is also required by the wire protocol.
pub(crate) const SYNC_PREFIX: &str = "haven";

/// Per-circle authorization for the whole `haven/` namespace (audit F2/F4). The relay serves a
/// circle's keys ONLY to that circle's members — a stranger who merely learns the relay's node id
/// (or captures its shared token off the wire) can no longer enumerate or fetch anything. Sibling
/// relays are allowed broad LIST so mesh anti-entropy still works.
///
/// **This fails CLOSED.** An empty map does not mean "permissive", it means the relay has no
/// members yet and therefore serves nobody: a relay that has not been told who belongs cannot
/// possibly know that a caller does. (The pre-F4 code returned "allowed" for every unclassified
/// key and for the unconfigured map, which is exactly how the auditor read `haven/devroster/**`
/// with no token at all.) The only ungated verb is a devroster PUT — see [`verify_devroster`],
/// where an account signature, not the write gate, is the trust.
#[derive(Default)]
pub struct RelayAuth {
    /// circleId → authorized member node hexes.
    members: HashMap<String, HashSet<String>>,
    /// Sibling relay node hex → the circles it is a sibling FOR (mesh anti-entropy). A relay is
    /// registered per circle — `authorize(circle, members, relays)` names the relays of THAT
    /// circle — and it replicates exactly those circles' mailboxes (plus the namespaces that name
    /// no circle: media, device rosters, self-sync slots). This used to be one flat set, so a relay
    /// that shared ONE circle with us was granted every circle we host: friends who each run their
    /// own relay and share a single circle had each other's PRIVATE circles and DM mailboxes
    /// mirrored onto their relays within one mesh pass (found by the e2e `multirelay` step).
    relays: HashMap<String, HashSet<String>>,
    /// account hex → its VERIFIED device hexes, recorded whenever an account-signed devroster is
    /// accepted ([`Self::authorize_devices`] — verified PUTs on both transports + startup
    /// rehydrate). This is what lets a device touch its OWN account's `haven/self/…` slots under
    /// device-id-everywhere: the verified peer is a DEVICE id, the slot names the ACCOUNT, and
    /// only the stored account-signed roster can connect the two. Discloses nothing the relay
    /// doesn't already hold — the roster blob itself is stored (and served) at
    /// `haven/devroster/<acct>`.
    account_devices: HashMap<String, HashSet<String>>,
    /// circleId → ids its CREATOR removed ([`Self::replace_members`]). Membership on a relay used
    /// to be grow-only — `learn` unions, the link re-applies its original roster on every restart —
    /// so a member removed from a circle kept reading and listing that circle's mailbox on every
    /// relay that had ever been taught about them (e2e `multirelay`, "removal revokes"). Only the
    /// creator can revoke, and nothing but the creator can bring a revoked id back.
    revoked: HashMap<String, HashSet<String>>,
    /// This relay's mailbox idle TTL (its GC's `Retention::mailbox_ttl`), when it runs a sweep.
    /// A mailbox entry idle past it is DEAD — the sweep just hasn't reached it yet — so a TOUCH or
    /// a HAS must not revive it (see [`local_touch`]). `None` (a bare `BlobServer`, tests) = no
    /// expiry check, today's behavior.
    mailbox_ttl: Option<MailboxExpiry>,
    /// Wakes the headless relay's mesh loop the moment a member teaches it a sibling it did not
    /// already replicate with (see [`Self::teach_siblings`]). Before, a taught sibling waited for
    /// the loop's next 30 s tick, and — with every earlier dial to it parked in the blob client's
    /// escalating cooldown — the first pull landed anywhere from seconds to many minutes later
    /// (e2e `multirelay`, "R_A pulls a fresh key from R_C": 10 s one run, never the next).
    mesh_kick: Arc<tokio::sync::Notify>,
    /// Siblings with FRESH evidence of reachability (a member just taught them, or they just
    /// connected to us): the next mesh pass drops their client's dial cooldown instead of honoring
    /// a stale one. A dial that failed while a sibling's address was still unpublished used to
    /// park the pull for up to 15 minutes even after that sibling had dialed US successfully.
    fresh_siblings: HashSet<String>,
    /// circle → sibling relay → the members who TAUGHT us that relay for that circle. A relay is
    /// a sibling only on a member's word, so when the circle's creator removes that member, every
    /// sibling that ONLY they vouched for stops replicating the circle too. Before, removing B
    /// closed B's own relay's door (its id is B's device id) but left every other relay B had
    /// taught — B's second, headless relay — mirroring the circle B was just removed from.
    /// Siblings named by the operator (`--peer`, a host's own plan) carry no teacher and are
    /// never dropped this way.
    sibling_teachers: HashMap<String, HashMap<String, HashSet<String>>>,
    /// Sibling relays named by this relay's OWN configuration — the operator's `--peer` list, or an
    /// in-app host's plan for its circles (`authorize(.., relays)`). Only these replicate the
    /// namespaces that name no circle (self-sync slots, invites, discovery records, device rosters).
    /// A sibling a MEMBER taught (`VERB_ENROLL_RELAYS`) replicates exactly the mailboxes and media of
    /// the circles it was taught for, nothing more: any member may create a circle and name a node
    /// of their own as its relay, so a taught sibling must never be worth more than the circle it
    /// came with.
    operator_relays: HashSet<String>,
}

/// What a relay needs to call a mailbox entry dead: its GC's idle TTL, and the first-enable grace
/// during which nothing counts as dead yet (see [`mailbox_expired`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct MailboxExpiry {
    pub ttl: std::time::Duration,
    pub grace: std::time::Duration,
}

impl RelayAuth {
    /// Record the mailbox TTL + grace this relay's GC sweeps with (see the field).
    pub(crate) fn set_mailbox_ttl(&mut self, expiry: Option<MailboxExpiry>) {
        self.mailbox_ttl = expiry;
    }
    pub(crate) fn mailbox_ttl(&self) -> Option<MailboxExpiry> {
        self.mailbox_ttl
    }

    /// Authorize a circle's mailbox to exactly `members` + the circle's sibling `relays`. Idempotent.
    /// Member / relay hexes are lowercased so HTTP-signed peers (always lowercase) match file-driven
    /// QA authorize lists and mixed-case account dumps (matrix: device id present but still REFUSED).
    pub fn authorize(&mut self, circle_id: &str, members: Vec<String>, relays: Vec<String>) {
        let members: HashSet<String> = members.into_iter().map(|m| m.to_lowercase()).collect();
        self.members.insert(circle_id.to_string(), members);
        for r in relays {
            self.operator_relays.insert(r.to_lowercase());
            self.add_sibling(&r, circle_id);
        }
        // A roster that still names someone the creator removed (the operator's link, re-applied
        // on every restart; a host's stale view) must not undo the removal.
        if self.revoked.contains_key(circle_id) {
            self.apply_revocations(circle_id, &[]);
        }
    }

    /// Record `relay` as a sibling for `circle` (it may replicate that circle's mailbox).
    pub(crate) fn add_sibling(&mut self, relay: &str, circle: &str) {
        let relay = relay.to_lowercase();
        // A relay the circle's creator revoked is not one of its relays any more — which matters
        // because an in-app host's relay id IS its owner's device id: left a sibling, a removed
        // member kept full access to the circle through the sibling door.
        if self.revoked.get(circle).is_some_and(|r| r.contains(&relay)) {
            return;
        }
        // …and neither is one that only removed members vouched for (see `sibling_teachers`).
        if self.taught_only_by_removed(circle, &relay) {
            return;
        }
        self.relays.entry(relay).or_default().insert(circle.to_string());
    }

    /// Every id the creator removed from `circle`, plus the verified devices of removed accounts.
    fn removed_ids(&self, circle: &str) -> HashSet<String> {
        let Some(r) = self.revoked.get(circle) else { return HashSet::new() };
        let mut gone = r.clone();
        for acct in r {
            if let Some(devs) = self.account_devices.get(acct) {
                gone.extend(devs.iter().cloned());
            }
        }
        gone
    }

    /// Was `relay` taught for `circle` ONLY by members since removed from it?
    fn taught_only_by_removed(&self, circle: &str, relay: &str) -> bool {
        let Some(teachers) = self.sibling_teachers.get(circle).and_then(|m| m.get(relay)) else { return false };
        if teachers.is_empty() {
            return false;
        }
        let gone = self.removed_ids(circle);
        teachers.iter().all(|t| gone.contains(t))
    }

    /// Record that `teacher` vouched for `relays` as siblings for `circle` (persisted alongside
    /// the learned siblings; replayed on restart before they are re-added).
    pub(crate) fn record_teacher(&mut self, circle: &str, relays: &[String], teacher: &str) {
        let by_relay = self.sibling_teachers.entry(circle.to_string()).or_default();
        for r in relays {
            by_relay.entry(r.to_lowercase()).or_default().insert(teacher.to_lowercase());
        }
    }

    /// A member taught us that `relays` also serve `circle` (VERB_ENROLL_RELAYS, already
    /// authorized). Records them as siblings for the circle, marks them fresh (their dial cooldown
    /// is lifted on the next pass) and, when any of them is NEW for this circle, wakes the mesh
    /// loop so the first pull happens now rather than on the next tick. Returns whether anything
    /// was new.
    pub(crate) fn teach_siblings(&mut self, circle: &str, relays: &[String], teacher: &str) -> bool {
        self.record_teacher(circle, relays, teacher);
        let mut new = false;
        for r in relays {
            let r = r.to_lowercase();
            if !self.is_sibling_for(&r, circle) {
                self.add_sibling(&r, circle);
                new |= self.is_sibling_for(&r, circle);
            }
            if self.is_sibling(&r) {
                self.fresh_siblings.insert(r);
            }
        }
        if new {
            self.mesh_kick.notify_one();
        }
        new
    }

    /// `peer` just connected to us. If it is a sibling, that is proof it is reachable right now —
    /// the next mesh pass must not skip it because an earlier OUTBOUND dial failed.
    pub(crate) fn note_contact(&mut self, peer: &str) {
        let p = peer.to_lowercase();
        if self.is_sibling(&p) {
            self.fresh_siblings.insert(p);
        }
    }

    /// Consume `peer`'s freshness mark (see `fresh_siblings`).
    pub(crate) fn take_fresh(&mut self, peer: &str) -> bool {
        self.fresh_siblings.remove(&peer.to_lowercase())
    }

    /// The mesh loop's wake-up (see `mesh_kick`).
    pub(crate) fn mesh_kick(&self) -> Arc<tokio::sync::Notify> {
        self.mesh_kick.clone()
    }

    /// Is `peer` a sibling relay for at least one circle?
    pub(crate) fn is_sibling(&self, peer: &str) -> bool {
        self.relays.contains_key(&peer.to_lowercase())
    }

    /// Is `peer` a sibling the relay's own configuration named (see `operator_relays`)?
    pub(crate) fn is_operator_sibling(&self, peer: &str) -> bool {
        let p = peer.to_lowercase();
        self.relays.contains_key(&p) && self.operator_relays.contains(&p)
    }

    /// Is `peer` a DM participant of `circle` (`dm:<a>-<b>…`) — one of its accounts, or a device an
    /// account-signed roster stored here names for one?
    fn is_dm_participant(&self, circle: &str, peer: &str) -> bool {
        let Some(rest) = circle.strip_prefix("dm:") else { return false };
        let p = peer.to_lowercase();
        rest.split('-').any(|acct| {
            let acct = acct.to_lowercase();
            acct == p || self.account_devices.get(&acct).is_some_and(|d| d.contains(&p))
        })
    }

    /// Is `peer` a sibling relay for THIS circle?
    pub(crate) fn is_sibling_for(&self, peer: &str, circle: &str) -> bool {
        self.relays.get(&peer.to_lowercase()).map(|c| c.contains(circle)).unwrap_or(false)
    }

    /// May `peer` see `key` in a listing? Keys that name a circle (`haven/mailbox/<c>/…`) only to
    /// that circle's members and siblings (a DM mailbox also to anyone this relay serves, the same
    /// rule `blob_forbidden` applies to DM keys); everything else is decided by the prefix gate the
    /// LIST already passed. Applied to every LIST/AGES answer, so a broad listing a sibling is
    /// allowed to request carries only the circles it replicates.
    /// Media scope markers name a circle too and follow the same rule (see [`listing_retain`] for
    /// the media blobs they scope, which need the store to judge).
    pub(crate) fn listing_visible(&self, peer: &str, key: &str) -> bool {
        match key_circle(key) {
            Some(c) => self.circle_visible(peer, c),
            None => true,
        }
    }

    /// May `peer` see content of `circle` in a listing (member or sibling for it; a DM circle also
    /// to anyone this relay serves)?
    pub(crate) fn circle_visible(&self, peer: &str, circle: &str) -> bool {
        if circle.starts_with("dm:") {
            if self.is_sibling_for(peer, circle) {
                return true;
            }
            // A taught sibling may enumerate broadly; being one must not widen a member's view of
            // other people's DM mailboxes beyond the ones they take part in.
            if self.is_sibling(peer) && !self.is_operator_sibling(peer) {
                return self.is_dm_participant(circle, peer);
            }
            return self.is_known(peer);
        }
        self.is_member_of(circle, peer) || self.is_sibling_for(peer, circle)
    }

    /// Does this relay serve `circle` at all (the mesh PULL filter: never replicate a mailbox we
    /// don't serve)? A DM mailbox counts when one of its participants is someone we serve.
    pub(crate) fn serves_circle(&self, circle: &str) -> bool {
        if let Some(rest) = circle.strip_prefix("dm:") {
            return rest.split('-').any(|acct| self.is_known(acct));
        }
        self.knows_circle(circle)
    }
    /// Expand every circle this account is a member of to ALSO include its DEVICE ids — called after a
    /// device roster written to `haven/devroster/<account>` is cryptographically verified. A device
    /// connects to a relay AS its device id, but a HEADLESS relay only knows account ids (from the
    /// operator's link), so without this it `ERR forbidden`s every one of the account's devices. The
    /// device ids come from an account-SIGNED DeviceList (see `verify_devroster`), so a stranger can't
    /// inject ids for someone else's account. Idempotent (HashSet insert).
    pub(crate) fn authorize_devices(&mut self, account_hex: &str, device_hexes: &[String]) {
        let acct = account_hex.to_lowercase();
        // Record the verified account→devices mapping REGARDLESS of circle membership — it backs
        // the `haven/self/…` owner gate (see `is_self_sync_owner`), which, like the old bare
        // `self/` gate, never required the account to be in a circle this relay serves.
        let set = self.account_devices.entry(acct.clone()).or_default();
        for d in device_hexes {
            set.insert(d.to_lowercase());
        }
        for members in self.members.values_mut() {
            if members.contains(&acct) {
                for d in device_hexes {
                    members.insert(d.to_lowercase());
                }
            }
        }
    }

    /// Drop explicitly-REVOKED device ids from this account's verified union — the in-memory set
    /// AND every circle expansion [`Self::authorize_devices`] made. Revocation is a positive,
    /// account-signed fact carried by a verified roster; ABSENCE never prunes (each device
    /// publishes its own partial roster, and a sibling missing from it must not be evicted — see
    /// [`save_devroster_devices`], where this distinction keeps the persisted union honest).
    pub(crate) fn revoke_devices(&mut self, account_hex: &str, revoked_hexes: &[String]) {
        let acct = account_hex.to_lowercase();
        for d in revoked_hexes {
            let d = d.to_lowercase();
            if d == acct {
                continue; // the account id comes from the operator's link, never from a roster
            }
            if let Some(set) = self.account_devices.get_mut(&acct) {
                set.remove(&d);
            }
            for members in self.members.values_mut() {
                if members.contains(&acct) {
                    members.remove(&d);
                }
            }
        }
    }

    /// Snapshot every account's VERIFIED device union — the persistence input for
    /// [`save_devroster_devices`]. Sorted (and empty accounts omitted) so the file is
    /// deterministic. Discloses nothing new: the same ids are served at `haven/devroster/<acct>`.
    pub(crate) fn device_unions(&self) -> Vec<(String, Vec<String>)> {
        let mut out: Vec<(String, Vec<String>)> = self
            .account_devices
            .iter()
            .filter(|(_, d)| !d.is_empty())
            .map(|(a, d)| {
                let mut ds: Vec<String> = d.iter().cloned().collect();
                ds.sort();
                (a.clone(), ds)
            })
            .collect();
        out.sort();
        out
    }

    /// May `peer` touch `account_hex`'s self-sync slots? Yes for the account id itself, and for
    /// any device named in the account's stored account-signed devroster. Device-id-everywhere is
    /// why the roster half exists: clients connect under their DEVICE ids (the account id is only
    /// the contact handle), so "peer == acct" alone silently killed the whole self-sync lane.
    pub(crate) fn is_self_sync_owner(&self, account_hex: &str, peer: &str) -> bool {
        let acct = account_hex.to_lowercase();
        let p = peer.to_lowercase();
        p == acct || self.account_devices.get(&acct).map(|d| d.contains(&p)).unwrap_or(false)
    }

    pub(crate) fn deauthorize(&mut self, circle_id: &str) {
        self.members.remove(circle_id);
        for circles in self.relays.values_mut() {
            circles.remove(circle_id);
        }
        self.relays.retain(|_, circles| !circles.is_empty());
    }

    /// True if `peer` is a member of at least ONE circle this relay serves — the "already paired"
    /// predicate. Same test `blob_forbidden` uses to let a caller past the front door.
    /// Union `members` into `circle_id` with NO caller checks — for replaying grants this relay
    /// already accepted (see [`rehydrate_learned_grants`]). Never call this on wire input; wire
    /// input goes through [`Self::learn`], which is where the authorization rule lives.
    pub(crate) fn merge_members(&mut self, circle_id: &str, members: &[String]) {
        let set = self.members.entry(circle_id.to_string()).or_default();
        for m in members {
            set.insert(m.clone());
        }
    }

    pub(crate) fn is_known(&self, peer: &str) -> bool {
        let p = peer.to_lowercase();
        self.members.values().any(|m| m.contains(&p))
    }

    /// True if `peer` is a member of THIS specific circle.
    pub(crate) fn is_member_of(&self, circle_id: &str, peer: &str) -> bool {
        let p = peer.to_lowercase();
        self.members.get(circle_id).map(|m| m.contains(&p)).unwrap_or(false)
    }

    pub(crate) fn knows_circle(&self, circle_id: &str) -> bool {
        self.members.contains_key(circle_id)
    }

    /// Number of circles currently authorized (link + learned) — bound-checking and operator output.
    pub(crate) fn circle_count(&self) -> usize {
        self.members.len()
    }

    /// LEARN a circle from a member instead of from the operator's link — the write half of the
    /// pairing handshake. Returns the circle's resulting member set (to persist) or `None` if the
    /// request is refused.
    ///
    /// ## The authorization rule, and why it is drawn here
    ///
    /// An arbitrary caller must never be able to enroll a circle, or every relay on the internet
    /// becomes free storage for strangers: the relay stores opaque sealed bytes, so "a circle" is
    /// nothing but a directory it will hold and serve for whoever it names. The trust anchor is
    /// therefore the one the operator already established by pasting the link:
    ///
    ///   1. **The caller must already be a member of some circle this relay serves.** This is the
    ///      *pairing* — it means the operator (or a circle they authorized) deliberately handed this
    ///      node the relay. A caller who fails this is refused before we ever get here
    ///      (`blob_forbidden`), so a stranger cannot enroll anything, ever.
    ///   2. **The caller must include ITSELF in the members it enrolls.** Without this, a trusted
    ///      member could point the relay at a circle of pure strangers and walk away — the relay
    ///      would then be serving people it has no relationship with, which is exactly the "free
    ///      storage for strangers" failure with one extra hop. Requiring self-inclusion keeps every
    ///      learned circle anchored to a node the operator already serves, and makes the co-members
    ///      *that member's own circle* — precisely who the operator meant to help.
    ///   3. **Enrolling into a circle the relay ALREADY knows requires membership OF THAT CIRCLE.**
    ///      This is the escalation guard. Without it, a member of circle A could insert themselves
    ///      (or friends) into circle B — including a circle the OPERATOR granted by link — and read
    ///      its mailbox. A new circle may be created freely by a trusted caller; an existing one may
    ///      only be *extended*, and only from the inside.
    ///
    /// Learning is **additive**: members are unioned in, never replaced. `authorize()` replaces a
    /// circle's set (it is the operator's authority speaking), so if learning replaced too, one
    /// device's partial view of a roster would silently evict everybody else — and, worse, a member
    /// could evict the operator's own link grant. Additive-only means the worst a misbehaving member
    /// can do is name people the relay then also serves, bounded by the caps below.
    pub(crate) fn learn(&mut self, circle_id: &str, peer: &str, members: &[String]) -> Option<Vec<String>> {
        // (1) pairing. `blob_forbidden` already refuses an unpaired caller before the body is read,
        // but this function IS the rule, so it re-checks: a future call site that forgets the front
        // door must not be able to open the relay to strangers. Fails closed on an empty map — a
        // relay that has been told about nobody can be taught by nobody.
        if !self.is_known(peer) {
            return None;
        }
        if circle_id.is_empty() || circle_id.len() > MAX_CIRCLE_ID {
            return None;
        }
        // (2) self-inclusion. The caller names itself or the request is meaningless.
        if !members.iter().any(|m| m == peer) {
            return None;
        }
        if members.len() > MAX_ENROLL_MEMBERS {
            return None;
        }
        for m in members {
            if m.len() != 64 || !m.bytes().all(|b| b.is_ascii_hexdigit()) {
                return None;
            }
        }
        if self.knows_circle(circle_id) {
            // (3) extend from the inside only.
            if !self.is_member_of(circle_id, peer) {
                return None;
            }
        } else {
            // A brand-new circle costs a map entry that lives until restart, so cap how many a
            // relay will accept. Without a cap, one trusted-but-compromised member could mint
            // circles in a loop and grow the auth map (and the persisted file) without bound.
            if self.circle_count() >= MAX_LEARNED_CIRCLES {
                return None;
            }
            // A new circle id must be a plain label, and must not be a case-variant of one already
            // served: a case-insensitive filesystem (macOS, Windows) maps both onto one mailbox
            // directory, so an alias would reach another circle's files.
            if !plain_circle_id(circle_id)
                || self.members.keys().any(|c| c.eq_ignore_ascii_case(circle_id))
            {
                return None;
            }
            // One member may not mint circles without limit (squatting ids, filling the table).
            let p = peer.to_lowercase();
            if self.members.values().filter(|m| m.contains(&p)).count() >= MAX_CIRCLES_PER_MEMBER {
                return None;
            }
        }
        // A member the circle's creator removed stays removed: an ordinary member's (possibly
        // stale) view can't re-add them. The creator naming them again IS a re-add, and lifts it.
        let by_creator = self.speaks_for_creator(circle_id, peer);
        if by_creator {
            if let Some(r) = self.revoked.get_mut(circle_id) {
                for m in members {
                    r.remove(m);
                }
            }
        }
        let revoked = self.revoked.get(circle_id).cloned().unwrap_or_default();
        let set = self.members.entry(circle_id.to_string()).or_default();
        for m in members {
            if revoked.contains(m) {
                continue;
            }
            if set.len() >= MAX_CIRCLE_MEMBERS && !set.contains(m) {
                continue; // same reasoning as MAX_LEARNED_CIRCLES, per circle
            }
            set.insert(m.clone());
        }
        let mut out: Vec<String> = set.iter().cloned().collect();
        out.sort();
        Some(out)
    }

    /// Does `peer` speak for the account that CREATED `circle_id`? Only owned (`c1…`) circles have a
    /// verifiable creator — the id binds it (`haven_p2p::device::circle_id_binds_creator`) — and the
    /// peer must be that account itself or one of its devices named by an account-signed roster
    /// stored here. Legacy/ownerless circles (`default`, `dm:…`) have no creator, so nobody may
    /// shrink them this way.
    pub(crate) fn speaks_for_creator(&self, circle_id: &str, peer: &str) -> bool {
        let p = peer.to_lowercase();
        let binds = |acct: &str| {
            decode_hex32_opt(acct)
                .map(|b| haven_p2p::device::circle_id_binds_creator(circle_id, &b))
                .unwrap_or(false)
        };
        if binds(&p) {
            return true;
        }
        self.account_devices.iter().any(|(acct, devs)| devs.contains(&p) && binds(acct))
    }

    /// REPLACE a circle's member set — the creator removing someone. Accepted only from a peer
    /// that speaks for the circle's creator ([`Self::speaks_for_creator`]) for a circle this relay
    /// already serves, naming itself (the same self-inclusion rule as `learn`). The remaining
    /// members' verified devices are re-expanded; every id that drops out is recorded as REVOKED,
    /// so neither `learn` nor the link's roster (re-applied on restart) can bring it back.
    /// Returns `(members, revoked)` to persist, or `None` if refused.
    pub(crate) fn replace_members(
        &mut self,
        circle_id: &str,
        peer: &str,
        members: &[String],
    ) -> Option<(Vec<String>, Vec<String>)> {
        let p = peer.to_lowercase();
        if !self.is_known(&p) || !self.knows_circle(circle_id) || !self.speaks_for_creator(circle_id, &p) {
            return None;
        }
        if members.is_empty() || members.len() > MAX_ENROLL_MEMBERS {
            return None;
        }
        let members: Vec<String> = members.iter().map(|m| m.to_lowercase()).collect();
        if members.iter().any(|m| m.len() != 64 || !m.bytes().all(|b| b.is_ascii_hexdigit())) {
            return None;
        }
        if !members.contains(&p) {
            return None;
        }
        let mut next: HashSet<String> = members.into_iter().collect();
        for (acct, devs) in &self.account_devices {
            if next.contains(acct) {
                next.extend(devs.iter().cloned());
            }
        }
        let before = self.members.get(circle_id).cloned().unwrap_or_default();
        let dropped: Vec<String> = before.difference(&next).cloned().collect();
        let r = self.revoked.entry(circle_id.to_string()).or_default();
        r.extend(dropped);
        for m in &next {
            r.remove(m);
        }
        self.members.insert(circle_id.to_string(), next.clone());
        self.apply_revocations(circle_id, &[]);
        let mut m: Vec<String> = next.into_iter().collect();
        m.sort();
        let mut x: Vec<String> = self.revoked.get(circle_id).map(|r| r.iter().cloned().collect()).unwrap_or_default();
        x.sort();
        Some((m, x))
    }

    /// Re-apply persisted revocations after a (re)authorize: the link's roster and learned unions
    /// may name a removed member again; the creator's removal wins. Also drops the removed
    /// accounts' verified devices from the circle.
    pub(crate) fn apply_revocations(&mut self, circle_id: &str, revoked: &[String]) {
        let r = self.revoked.entry(circle_id.to_string()).or_default();
        r.extend(revoked.iter().map(|x| x.to_lowercase()));
        let r = r.clone();
        let mut gone: HashSet<String> = r.clone();
        for acct in &r {
            if let Some(devs) = self.account_devices.get(acct) {
                gone.extend(devs.iter().cloned());
            }
        }
        if let Some(set) = self.members.get_mut(circle_id) {
            set.retain(|m| !gone.contains(m));
        }
        // …and a revoked id is no longer a SIBLING for the circle either (see `add_sibling`) —
        // nor is any relay that only removed members vouched for (see `sibling_teachers`).
        let vouched_by_removed: Vec<String> = self
            .relays
            .iter()
            .filter(|(r, circles)| circles.contains(circle_id) && self.taught_only_by_removed(circle_id, r))
            .map(|(r, _)| r.clone())
            .collect();
        for id in gone.iter().chain(vouched_by_removed.iter()) {
            if let Some(circles) = self.relays.get_mut(id) {
                circles.remove(circle_id);
            }
        }
        self.relays.retain(|_, circles| !circles.is_empty());
    }
}

/// Longest circle tag a relay will learn. Circle ids are opaque labels the apps mint
/// (`c1ABC…`, `dm:<a>-<b>`); a pathological one would only bloat the persisted grants file.
const MAX_CIRCLE_ID: usize = 128;
/// Most member ids one ENROLL may carry.
const MAX_ENROLL_MEMBERS: usize = 256;
/// Most circles one peer may already belong to before it can teach this relay another NEW one.
const MAX_CIRCLES_PER_MEMBER: usize = 128;

/// A circle id the relay will learn from the wire: ASCII letters, digits, `-`, `_` and `:` only (owned
/// ids are `c1` + base32, DMs `dm:<a>-<b>`), and not a Windows device name. No dots, spaces or
/// separators, so it names exactly one directory on every filesystem.
pub(crate) fn plain_circle_id(id: &str) -> bool {
    if id.is_empty() || id.len() > MAX_CIRCLE_ID {
        return false;
    }
    if !id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b':')) {
        return false;
    }
    let stem = id.split(':').next().unwrap_or("").to_ascii_lowercase();
    let reserved = ["con", "prn", "aux", "nul"];
    let com_lpt = (stem.starts_with("com") || stem.starts_with("lpt"))
        && stem.len() == 4
        && stem.as_bytes()[3].is_ascii_digit();
    !(reserved.contains(&stem.as_str()) || com_lpt)
}
/// Most members one learned circle may accumulate across many ENROLLs.
const MAX_CIRCLE_MEMBERS: usize = 1024;
/// Most circles a relay will hold in its auth map at all (link grants included). A relay serving a
/// household is nowhere near this; a member trying to mint circles in a loop hits it immediately.
const MAX_LEARNED_CIRCLES: usize = 1024;

/// Store a sealed blob into a relay root directly (the in-process host's OWN events — NO iroh
/// self-connection). Atomic temp+rename, mirrors the PUT path in `handle_request`.
pub(crate) fn local_put(root: &Path, key: &str, data: &[u8]) -> Result<()> {
    let path = safe_path(root, key)?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).ok();
    }
    let tmp = unique_tmp(&path);
    if let Err(e) = write_then_rename(&tmp, &path, data, must_reach_disk(key)) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(())
}

/// Write `data` to `tmp`, then rename it over `path`. With `durable` the bytes reach the disk
/// BEFORE the rename does: without that a power cut can keep the new name and drop the contents,
/// leaving an empty file where the previous good one was.
fn write_then_rename(tmp: &Path, path: &Path, data: &[u8], durable: bool) -> std::io::Result<()> {
    use std::io::Write;
    let mut f = std::fs::File::create(tmp)?;
    f.write_all(data)?;
    if durable {
        f.sync_all()?;
    }
    drop(f); // Windows renames only a closed file
    std::fs::rename(tmp, path)
}

/// Does a write of `key` have to be on the disk before the caller hears "stored"? Everything but
/// media: posts, messages, keys and self-sync slots are small and rare, and a phone that was told
/// "stored" stops offering them. Media is large, arrives in long runs, and a copy lost to a power
/// cut reads as absent ([`holds_blob`]), so the member's next check uploads it again.
fn must_reach_disk(key: &str) -> bool {
    !key.starts_with(MEDIA_PREFIX)
}

/// Is there a stored blob at `path`? An EMPTY file is not one: nothing Haven stores is empty, so it
/// is what a power cut left of a write. Answering "held" for it would stop the one person who still
/// has the bytes from sending them again.
fn holds_blob(path: &Path) -> bool {
    std::fs::metadata(path).map(|m| m.is_file() && m.len() > 0).unwrap_or(false)
}

/// True if a relay root already holds `key` (content-addressed → idempotent puts).
pub(crate) fn local_has(root: &Path, key: &str) -> bool {
    safe_path(root, key).map(|p| holds_blob(&p)).unwrap_or(false)
}

/// How stale a media file's liveness stamp must be before a READ moves it. A day: age limits are
/// counted in days, and a finer stamp would be a record of when someone read it, which this relay
/// does not keep.
const READ_REFRESH_AFTER_SECS: u64 = 24 * 60 * 60;

/// A member read `key`. For media that is use: the age and size limits count idle time, and
/// something people still open must not be the thing they delete.
pub(crate) fn note_media_read(path: &Path, key: &str) {
    if key.starts_with(MEDIA_PREFIX) && idle_age_secs(path) >= READ_REFRESH_AFTER_SECS {
        touch_now(path);
    }
}

/// Read a sealed blob the in-process relay holds — the HOST reading its OWN store (e.g. a sibling device's
/// upload, or a friend's post landed while we were offline). No iroh self-connection.
pub(crate) fn local_get(root: &Path, key: &str) -> Option<Vec<u8>> {
    let path = safe_path(root, key).ok()?;
    std::fs::read(&path).ok()
}

/// Every store-relative key the in-process relay holds under `prefix` (host enumerating its OWN store, so
/// it can ingest blobs others uploaded to it without dialing itself). Best-effort; `.part` writes skipped.
pub(crate) fn local_list(root: &Path, prefix: &str) -> Vec<String> {
    let start = safe_path(root, prefix).unwrap_or_else(|_| root.to_path_buf());
    let mut out = Vec::new();
    collect_keys(root, &start, &mut out);
    out
}

/// [`local_list`] with each key's creation time (see `birthtime`), for the newest-first listing.
/// `None` when the platform or filesystem keeps no creation time for one of them: a listing that
/// is only partly ordered would be worse than one that says it cannot be.
pub(crate) fn local_list_births(root: &Path, keys: &[String]) -> Option<Vec<u128>> {
    keys.iter().map(|k| crate::birthtime::birth_nanos(&safe_path(root, k).ok()?)).collect()
}

/// Like [`local_list`] but with each key's idle age in seconds — the AGES verb / age-aware
/// mesh sync read their inventory through this.
pub(crate) fn local_list_ages(root: &Path, prefix: &str) -> Vec<(String, u64)> {
    let start = safe_path(root, prefix).unwrap_or_else(|_| root.to_path_buf());
    let mut out = Vec::new();
    // Names AND mtimes from the directory cache (see `dircache` for when an mtime is re-read).
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let mut last_dir: Option<PathBuf> = None;
    let mut dir_prefix = String::new();
    crate::dircache::walk_mtimes(root, &start, &mut |d, name, mtime| {
        if last_dir.as_deref() != Some(d) {
            dir_prefix = key_prefix_of(root, d);
            last_dir = Some(d.to_path_buf());
        }
        out.push((format!("{dir_prefix}{}", decode_comp(name)), now.saturating_sub(mtime)));
    });
    out
}

/// Refresh the liveness stamp (mtime) of every key in `keys` the store holds; returns the
/// keys it does NOT hold so the caller can re-PUT them (refresh doubles as repair). The
/// in-process host calls this directly for its own store (no iroh self-dial); remote
/// clients reach it via the TOUCH verb / `POST /t/`.
///
/// `mailbox_ttl`: a mailbox entry already idle past it is expired — only not yet swept — and is
/// reported as a MISS without being touched. Otherwise any member that had merely LISTED a key
/// (clients TOUCH every mailbox key they have seen, to keep friends' posts alive) resurrected an
/// entry the relay considered dead, and the mesh then replicated it to every sibling as fresh
/// (e2e `multirelay`: "an expired key on R_C is never pulled into R_A"). The author, who holds
/// the bytes, still revives it the legitimate way: the miss makes it re-PUT.
pub(crate) fn local_touch(root: &Path, keys: &[String], mailbox_ttl: Option<MailboxExpiry>) -> Vec<String> {
    let mut misses = Vec::new();
    for key in keys {
        match safe_path(root, key) {
            Ok(p) if holds_blob(&p) && mailbox_expired(root, key, &p, mailbox_ttl) => misses.push(key.clone()),
            // Control-plane entries are held (no re-PUT invited) but never refreshed: their
            // retention is their own (see `ControlClass`), not "someone still TOUCHes it".
            Ok(p) if holds_blob(&p) => {
                if control_class(key).is_none() {
                    touch_now(&p)
                }
            }
            Ok(_) => misses.push(key.clone()),
            Err(_) => {} // unsafe key: neither touched nor reported (don't invite a re-PUT)
        }
    }
    misses
}

/// Garbage-collect the mailbox namespace: delete `haven/mailbox/**` entries idle longer
/// than `ttl`, plus abandoned `.part` temp files (> 1h old), then prune empty directories.
/// Returns how many entries were deleted. ONLY the mailbox is swept — media and self-sync
/// slots are permanent until explicitly erased. (Compat wrapper: a host with operator media
/// limits calls [`gc_sweep_with`] instead — this wrapper IS today's default behavior.)
pub fn gc_sweep(root: &Path, ttl: std::time::Duration, grace: std::time::Duration) -> usize {
    let retention = Retention { mailbox_ttl: ttl, ..Retention::default() };
    gc_sweep_with(root, &retention, grace).mailbox_deleted
}

/// One retention pass: the mailbox TTL sweep (always), then — ONLY when the operator set a
/// media limit — the media sweep: age first, then oldest-first size eviction, so with both
/// set whichever deletes more wins ("least amount of space"). Runs from the existing hourly
/// GC tick; nothing here is triggered mid-request.
///
/// Grace markers (both delayed by `grace` after first enable, created on first call):
/// * `.haven-gc-enabled` — the original mailbox marker (already ancient on live relays).
/// * `.haven-media-gc-enabled` — created the first time a MEDIA limit is active. Separate
///   from the mailbox marker on purpose: an operator adding a media limit to a relay that
///   has run for months must still get the 48h window for members' HAS/TOUCH traffic to
///   stamp live media before anything may be deleted.
pub fn gc_sweep_with(root: &Path, retention: &Retention, grace: std::time::Duration) -> GcStats {
    let mut stats = GcStats::default();
    plant_gc_markers(root, retention, grace);

    // --- mailbox TTL sweep (unchanged semantics) -----------------------------------
    let mailbox_marker = root.join(".haven-gc-enabled");
    if marker_past_grace(&mailbox_marker, grace) {
        if let Ok(mailbox_root) = safe_path(root, MAILBOX_PREFIX) {
            // Control plane first: superseded announces + stale call frames (see `ControlClass`).
            let (n, bytes) = sweep_control(&mailbox_root);
            stats.control_deleted = n;
            stats.control_bytes_freed = bytes;
            let mut freed = 0u64; // mailbox bytes aren't reported; media accounting only
            // The announces `sweep_control` kept are kept on ITS rule, past the mailbox TTL too.
            let is_announce = |p: &Path| is_announce_path(&mailbox_root, p);
            sweep_dir(&mailbox_root, retention.mailbox_ttl.as_secs(), &mut stats.mailbox_deleted, &mut freed, &is_announce);
        }
    }

    // --- abandoned temp writes anywhere in the store (not just the mailbox) ----------
    // An interrupted PUT / mesh pull / roster write leaves `<key>.part`; the mailbox sweep above
    // reaps its own, but media (without limits), self-sync and roster temps were kept forever —
    // a slow disk leak on a long-lived relay. Same 1h age as the mailbox sweep uses.
    stats.parts_deleted = sweep_stale_parts(root, 3600);

    // --- self-describing open lanes: invites and discovery records age out on their own clock --
    // Both are written by callers the relay does not serve yet, so nothing else would ever remove
    // them. No first-enable grace: each blob carries (or is capped to) its own expiry.
    let now_secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    stats.expiring_deleted = sweep_expiring(root, now_secs);

    // --- operator-chosen media retention (opt-in; absent limits = never touch media) --
    if !retention.media_limited() {
        return stats;
    }
    let Ok(media_root) = safe_path(root, MEDIA_PREFIX) else { return stats };
    if marker_past_grace(&root.join(".haven-media-gc-enabled"), grace) {
        // Age first: same idle clock as the mailbox (PUT / HAS hit / TOUCH refresh mtime),
        // so live media a member still references keeps getting its clock reset.
        if let Some(max_age) = retention.media_max_age {
            // Scope markers live exactly as long as their blob (below) — aging one out on its own
            // would leave a live blob unscoped, i.e. replicating to every sibling.
            expire_media(&media_root, max_age.as_secs(), &mut stats.media_deleted_age, &mut stats.media_bytes_freed);
        }
        // Then size: evict oldest-first until under the cap. Applying age before size means
        // the size pass sees the already-thinned store — the "least space wins" order.
        if let Some(cap) = retention.media_max_bytes {
            let (n, freed) = evict_media_to_cap(root, &media_root, cap);
            stats.media_deleted_size = n;
            stats.media_bytes_freed += freed;
        }
        prune_orphan_scope_markers(&media_root);
    }
    stats.media_bytes_total = media_files(&media_root).iter().map(|(_, _, len)| len).sum();
    stats
}

/// Plant the first-enable grace markers WITHOUT sweeping — what a relay attach must do
/// synchronously so the 48h grace clock starts at enable time, while the expensive full sweep
/// runs on the GC thread (see `Node::enable_relay_with_retention`). Cheap: a stat per marker, plus
/// a mailbox emptiness probe only on the store's very first enable (marker missing). Idempotent;
/// [`gc_sweep_with`] calls it too, so the semantics are unchanged whichever runs first.
///
/// It also restarts the grace after the relay was OFF for a long time ([`SWEEP_CLOCK`]). An entry's
/// age counts the time since a member last touched it, and nobody can touch anything on a relay
/// that is switched off. So a relay that came back after a month found its whole mailbox "idle"
/// past the limit and deleted all of it in the first sweep, before a single member had connected.
/// The same goes for a clock that jumped ahead.
pub fn plant_gc_markers(root: &Path, retention: &Retention, grace: std::time::Duration) {
    let clock = root.join(SWEEP_CLOCK);
    let off_for = clock.is_file().then(|| idle_age_secs(&clock));
    restart_grace_after_gap(&root.join(".haven-gc-enabled"), off_for, retention.mailbox_ttl);
    let media_limit = retention.media_max_age.unwrap_or(MAILBOX_TTL);
    restart_grace_after_gap(&root.join(".haven-media-gc-enabled"), off_for, media_limit);
    // The grace protects entries that predate the sweep. A store with no mailbox at all when the
    // marker is first planted has nothing to protect, so its marker starts already past the grace
    // — otherwise a brand-new relay spent its first 48 h treating long-dead entries (a sibling's
    // backdated leftovers, a member's stale TOUCH set) as live.
    let mailbox_marker = root.join(".haven-gc-enabled");
    if !mailbox_marker.is_file() {
        if local_list(root, MAILBOX_PREFIX).is_empty() {
            // The store root may not exist yet (a headless relay's first start enables GC before
            // anything is written) — without this the write failed silently and the fallback
            // planted a FRESH marker, i.e. the full 48 h grace (e2e `multirelay`, run 6).
            let _ = std::fs::create_dir_all(root);
            let _ = std::fs::write(&mailbox_marker, b"");
            backdate(&mailbox_marker, grace.as_secs());
        } else {
            let _ = marker_past_grace(&mailbox_marker, grace); // plants a fresh (full-grace) marker
        }
    }
    // The media marker only exists once a media limit is active (see `gc_sweep_with`).
    if retention.media_limited() && safe_path(root, MEDIA_PREFIX).is_ok() {
        let _ = marker_past_grace(&root.join(".haven-media-gc-enabled"), grace);
    }
    let _ = std::fs::write(&clock, b"");
    touch_now(&clock);
}

/// Stamped at every attach and every sweep: how long ago it was stamped is how long the relay was off.
const SWEEP_CLOCK: &str = ".haven-gc-last";

/// Start `marker`'s grace again when the relay was off (`off_for`, None = never recorded, i.e. a
/// store last run by a version that did not keep the stamp) for a real part of `limit`. A third of
/// it, because members touch what they still want every day or so: anything still wanted then has
/// the other two thirds left. Never under 6 hours, so an hourly sweep is not itself a gap.
fn restart_grace_after_gap(marker: &Path, off_for: Option<u64>, limit: std::time::Duration) {
    if !marker.is_file() {
        return; // first enable: planted, with its own rules, by the caller
    }
    let gap = (limit.as_secs() / 3).max(6 * 3600);
    let ahead = std::fs::metadata(marker)
        .and_then(|m| m.modified())
        .is_ok_and(|t| t > std::time::SystemTime::now() + std::time::Duration::from_secs(3600));
    // `ahead`: planted while the clock was wrong. Left alone, that relay would not sweep for years.
    if ahead || off_for.is_none_or(|s| s >= gap) {
        touch_now(marker);
    }
}

/// Delete `.part` temp files older than `max_age_secs` anywhere under `root`. Returns the count.
pub fn sweep_stale_parts(root: &Path, max_age_secs: u64) -> usize {
    fn walk(dir: &Path, max_age: u64, n: &mut usize) {
        let Ok(rd) = std::fs::read_dir(dir) else { return };
        for e in rd.flatten() {
            let p = e.path();
            let Ok(ft) = e.file_type() else { continue };
            if ft.is_dir() {
                walk(&p, max_age, n);
            } else if ft.is_file()
                && p.extension().map(|x| x == "part").unwrap_or(false)
                && idle_age_secs(&p) > max_age
                && std::fs::remove_file(&p).is_ok()
            {
                *n += 1;
            }
        }
    }
    let mut n = 0;
    walk(root, max_age_secs, &mut n);
    n
}

/// True when `marker` exists and is older than `grace`. Creates it (and returns false) on
/// first sight — that creation is what starts the first-enable grace clock.
fn marker_past_grace(marker: &Path, grace: std::time::Duration) -> bool {
    if !marker.is_file() {
        if let Some(parent) = marker.parent() {
            std::fs::create_dir_all(parent).ok();
        }
        let _ = std::fs::write(marker, b"");
        return false;
    }
    idle_age_secs(marker) >= grace.as_secs()
}

/// Is `path` (on disk, under the mailbox root) a relay announce — `<circle>/__relay__/<relay>/<id>`?
fn is_announce_path(mailbox_root: &Path, path: &Path) -> bool {
    let Ok(rel) = path.strip_prefix(mailbox_root) else { return false };
    let parts: Vec<_> = rel.components().collect();
    parts.len() == 4 && parts[1].as_os_str() == "__relay__"
}

/// The control-plane retention pass over `haven/mailbox/` (see [`ControlClass`]):
///
/// * every `<circle>/__live__/**` call frame idle longer than [`LIVE_TTL`] is deleted;
/// * in every `<circle>/__relay__/<relay>/` group the newest [`ANNOUNCE_KEEP`] announces (by
///   mtime — the write time, since TOUCH no longer moves it) and any younger than
///   [`ANNOUNCE_FRESH`] are kept, every other one is deleted.
///
/// Posts, hellos and anything not shaped exactly like a control key are never looked at.
/// In-flight `.part` temps are left to the regular sweep. Returns `(deleted, bytes freed)`.
pub(crate) fn sweep_control(mailbox_root: &Path) -> (usize, u64) {
    let now = std::time::SystemTime::now();
    let age_of = |m: &std::fs::Metadata| {
        m.modified().ok().and_then(|t| now.duration_since(t).ok()).map(|d| d.as_secs()).unwrap_or(0)
    };
    let is_part = |p: &Path| p.extension().map(|e| e == "part").unwrap_or(false);
    let subdirs = |d: &Path| -> Vec<PathBuf> {
        std::fs::read_dir(d)
            .map(|rd| rd.flatten().filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false)).map(|e| e.path()).collect())
            .unwrap_or_default()
    };
    let files = |d: &Path| -> Vec<(PathBuf, std::fs::Metadata)> {
        std::fs::read_dir(d)
            .map(|rd| {
                rd.flatten()
                    .filter(|e| e.file_type().map(|t| t.is_file()).unwrap_or(false))
                    .map(|e| e.path())
                    .filter(|p| !is_part(p))
                    .filter_map(|p| std::fs::metadata(&p).ok().map(|m| (p, m)))
                    .collect()
            })
            .unwrap_or_default()
    };
    let (mut deleted, mut freed) = (0usize, 0u64);
    let mut remove = |p: &Path, len: u64| {
        if std::fs::remove_file(p).is_ok() {
            deleted += 1;
            freed += len;
        }
    };
    for circle in subdirs(mailbox_root) {
        for dest in subdirs(&circle.join("__live__")) {
            for (p, m) in files(&dest) {
                if age_of(&m) > LIVE_TTL.as_secs() {
                    remove(&p, m.len());
                }
            }
            let _ = std::fs::remove_dir(&dest); // only succeeds if now empty
        }
        let _ = std::fs::remove_dir(circle.join("__live__"));
        for group in subdirs(&circle.join("__relay__")) {
            let mut entries: Vec<(u64, PathBuf, u64)> =
                files(&group).into_iter().map(|(p, m)| (age_of(&m), p, m.len())).collect();
            entries.sort(); // newest (smallest idle age) first; path breaks ties deterministically
            for (rank, (age, p, len)) in entries.into_iter().enumerate() {
                if rank >= ANNOUNCE_KEEP && age > ANNOUNCE_FRESH.as_secs() {
                    remove(&p, len);
                }
            }
            let _ = std::fs::remove_dir(&group);
        }
        let _ = std::fs::remove_dir(circle.join("__relay__"));
    }
    (deleted, freed)
}

/// Recursive TTL sweep under `dir`; removes directories that end up empty (best-effort).
/// Files `keep` claims are left alone.
fn sweep_dir(dir: &Path, ttl_secs: u64, deleted: &mut usize, bytes_freed: &mut u64, keep: &dyn Fn(&Path) -> bool) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            sweep_dir(&path, ttl_secs, deleted, bytes_freed, keep);
            let _ = std::fs::remove_dir(&path); // only succeeds if now empty
        } else if path.is_file() && !keep(&path) {
            let is_part = path.extension().map(|e| e == "part").unwrap_or(false);
            let age = idle_age_secs(&path);
            // Abandoned temp writes go after an hour; real entries after the TTL.
            if (is_part && age > 3600) || (!is_part && age > ttl_secs) {
                let len = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
                if std::fs::remove_file(&path).is_ok() {
                    *deleted += 1;
                    *bytes_freed += len;
                }
            }
        }
    }
}

/// Every media blob under `media_root` as `(path, mtime-unix-secs, len)`. `.part` temps are
/// excluded — an in-flight PUT's temp must never be yanked out from under the rename (the
/// age sweep already reaps abandoned ones after an hour).
fn media_files(media_root: &Path) -> Vec<(PathBuf, u64, u64)> {
    fn walk(dir: &Path, out: &mut Vec<(PathBuf, u64, u64)>) {
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                walk(&path, out);
            } else if path.is_file()
                && path.extension().map(|e| e != "part").unwrap_or(true)
                && !is_scope_marker_path(&path)
            {
                // Scope markers are not media: never evicted on their own, never counted.
                let Ok(meta) = std::fs::metadata(&path) else { continue };
                let mtime = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_secs())
                    .unwrap_or(0);
                out.push((path, mtime, meta.len()));
            }
        }
    }
    let mut out = Vec::new();
    walk(media_root, &mut out);
    out
}

/// One media item as the limits see it: a whole blob, whether it is one file or a manifest and its
/// chunk windows. It is as fresh as its most recently used file, and it goes all at once. Limits
/// applied file by file deleted a video's first window (written before the rest, so oldest) and
/// kept its manifest: a video no one could load, that its uploader still counted as stored.
struct MediaItem {
    files: Vec<(PathBuf, u64)>,
    newest_mtime: u64,
    newest_idle_secs: u64,
    len: u64,
}

fn media_items(media_root: &Path) -> Vec<MediaItem> {
    let mut items: HashMap<String, MediaItem> = HashMap::new();
    for (path, mtime, len) in media_files(media_root) {
        let Ok(rel) = path.strip_prefix(media_root) else { continue };
        let rel = rel.components().map(|c| c.as_os_str().to_string_lossy()).collect::<Vec<_>>().join("/");
        let key = format!("{MEDIA_PREFIX}{rel}");
        let name = media_ref(&key).unwrap_or(&key).to_string();
        let idle = idle_age_secs(&path);
        let item = items.entry(name).or_insert(MediaItem { files: vec![], newest_mtime: 0, newest_idle_secs: u64::MAX, len: 0 });
        item.newest_mtime = item.newest_mtime.max(mtime);
        item.newest_idle_secs = item.newest_idle_secs.min(idle);
        item.len += len;
        item.files.push((path, len));
    }
    items.into_values().collect()
}

/// Delete every file of `item`. Returns `(files deleted, bytes freed)`.
fn remove_media_item(item: &MediaItem) -> (usize, u64) {
    item.files.iter().fold((0, 0), |(n, freed), (path, len)| {
        if std::fs::remove_file(path).is_ok() { (n + 1, freed + len) } else { (n, freed) }
    })
}

/// Age limit: delete each media item none of whose files was used within `max_age_secs`.
fn expire_media(media_root: &Path, max_age_secs: u64, deleted: &mut usize, bytes_freed: &mut u64) {
    for item in media_items(media_root).iter().filter(|i| i.newest_idle_secs > max_age_secs) {
        let (n, freed) = remove_media_item(item);
        *deleted += n;
        *bytes_freed += freed;
    }
    prune_empty_dirs(media_root);
}

/// Size-cap eviction: while the media store exceeds `cap`, delete the longest-unused item (by the
/// same mtime clock the age sweep uses — PUT/HAS/TOUCH and a day-stale read push an item toward the
/// back of the eviction line). Records the newest evicted mtime as the store's size-eviction horizon
/// so mesh sync won't immediately re-pull what was just evicted (see [`keys_to_pull`]). Returns
/// `(files deleted, bytes freed)`.
fn evict_media_to_cap(root: &Path, media_root: &Path, cap: u64) -> (usize, u64) {
    let mut items = media_items(media_root);
    let mut total: u64 = items.iter().map(|i| i.len).sum();
    if total <= cap {
        return (0, 0);
    }
    items.sort_by_key(|i| i.newest_mtime); // longest unused first
    let mut deleted = 0usize;
    let mut freed = 0u64;
    let mut horizon = 0u64;
    for item in &items {
        if total <= cap {
            break;
        }
        let (n, bytes) = remove_media_item(item);
        if n > 0 {
            total = total.saturating_sub(bytes);
            freed += bytes;
            deleted += n;
            horizon = horizon.max(item.newest_mtime);
        }
    }
    if horizon > 0 {
        write_media_horizon(root, horizon);
    }
    prune_empty_dirs(media_root);
    (deleted, freed)
}

/// Delete scope markers whose blob is gone (swept or evicted), once they are an hour idle — an
/// uploader writes the marker BEFORE the blob, so a fresh marker without one is an upload in flight.
fn prune_orphan_scope_markers(media_root: &Path) {
    fn walk(dir: &Path) {
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_dir() {
                continue;
            }
            let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            match name.strip_suffix(MEDIA_SCOPE_DIR_SUFFIX) {
                Some(base) if !base.is_empty() => {
                    if path.with_file_name(base).is_file() {
                        continue;
                    }
                    let Ok(markers) = std::fs::read_dir(&path) else { continue };
                    for m in markers.flatten() {
                        let mp = m.path();
                        if mp.is_file() && idle_age_secs(&mp) > 3600 {
                            let _ = std::fs::remove_file(&mp);
                        }
                    }
                    let _ = std::fs::remove_dir(&path); // only succeeds if now empty
                }
                _ => walk(&path),
            }
        }
    }
    walk(media_root);
}

/// Remove now-empty directories under `dir` (best-effort, like the TTL sweep does).
fn prune_empty_dirs(dir: &Path) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            prune_empty_dirs(&path);
            let _ = std::fs::remove_dir(&path); // only succeeds if now empty
        }
    }
}

/// The size-eviction horizon: unix-seconds mtime of the NEWEST media blob the size cap has
/// ever evicted from this store. Mesh sync refuses to pull media written at or before it —
/// a local cutoff under this operator's own cap, NOT a tombstone (siblings with more room
/// keep and serve their copies). 0 = no size eviction has happened.
fn read_media_horizon(root: &Path) -> u64 {
    std::fs::read_to_string(root.join(".haven-media-horizon"))
        .ok()
        .and_then(|s| s.trim().parse::<u64>().ok())
        .unwrap_or(0)
}

/// Persist the size-eviction horizon (monotonic max — a later sweep never lowers it).
fn write_media_horizon(root: &Path, mtime_secs: u64) {
    let cur = read_media_horizon(root);
    if mtime_secs > cur {
        let _ = std::fs::write(root.join(".haven-media-horizon"), mtime_secs.to_string());
    }
}

pub struct BlobServer {
    endpoint: Endpoint,
    /// The server's own key. Retained so the server's identity is inspectable alongside its
    /// endpoint; nothing reads it today.
    #[allow(dead_code)]
    secret: [u8; 32],
    root: PathBuf,
    auth: Arc<Mutex<RelayAuth>>,
}

impl BlobServer {
    /// Spawn the store. `secret` is the relay's identity key, so the store is addressed
    /// by the relay's stable node id (the `volunteer_node_id` the app references). `root`
    /// is the local directory blobs live in (created if missing).
    pub async fn spawn(secret: [u8; 32], root: PathBuf) -> Result<Arc<Self>> {
        std::fs::create_dir_all(&root).map_err(|e| anyhow!("create store {}: {e}", root.display()))?;
        // Stock transport (see Node::spawn): IP transport ENABLED so a same-LAN peer fetches blobs
        // over a direct local path instead of bouncing through the DERP cloud.
        // Transport policy + multipath: `haven_endpoint_builder` (see endpoint_builder.rs).
        let endpoint = crate::haven_endpoint_builder()
            .secret_key(SecretKey::from_bytes(&secret))
            .alpns(vec![BLOB_ALPN.to_vec()])
            .bind()
            .await
            .ah()?;
        let srv = Arc::new(Self { endpoint, secret, root: root.clone(), auth: Arc::new(Mutex::new(RelayAuth::default())) });
        let acc = srv.clone();
        tokio::spawn(async move { acc.accept_loop(root).await });
        // Hourly mailbox GC (see the module docs): entries idle > MAILBOX_TTL age out; the
        // task holds only a Weak so a dropped server stops sweeping.
        let weak = Arc::downgrade(&srv);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(GC_INTERVAL).await;
                let Some(srv) = weak.upgrade() else { break };
                let _ = gc_sweep(&srv.root, MAILBOX_TTL, GC_GRACE);
            }
        });
        Ok(srv)
    }

    /// Authorize a circle's mailbox to exactly `members` (their node hexes), plus the circle's sibling
    /// `relays` (allowed to replicate). Idempotent; call again on any membership change to update the
    /// set.
    ///
    /// A relay serves ONLY what it has been authorized to serve — until this is called it has no
    /// members and therefore serves nobody (audit F4: "not configured yet" used to mean "allow
    /// everyone", which is how a stranger read a circle's blobs). Every host calls it: the daemon
    /// from the pasted link, the apps from each circle's roster.
    pub fn authorize(&self, circle_id: &str, members: Vec<String>, relays: Vec<String>) {
        plock(&self.auth).authorize(circle_id, members, relays);
    }

    /// Forget a circle's authorization (e.g., we stopped serving it / left it).
    pub fn deauthorize(&self, circle_id: &str) {
        plock(&self.auth).deauthorize(circle_id);
    }

    /// Mesh anti-entropy: pull every sealed blob a PEER relay holds (under Haven's prefix)
    /// that we lack, into our own store. Because keys are content-addressed and bodies are
    /// E2E-sealed, this is an idempotent, conflict-free set-union — the relay never inspects
    /// content, so replication discloses nothing a peer adopting the same relay didn't already
    /// hold. Returns how many new blobs we pulled. Best-effort: a peer that's down is skipped.
    ///
    /// Run this against each sibling relay on a timer and the mailbox replicates across the
    /// mesh: any relay can join (one pass makes it a full replica) or leave (peers already have
    /// copies) freely, making the circle's mailbox far more resilient.
    pub async fn sync_pull_from(self: &Arc<Self>, peer_node_hex: &str) -> Result<usize> {
        // Reuse THIS relay's existing endpoint — NEVER bind a fresh one with the same secret.
        // `BlobClient::connect(self.secret, …)` created an ephemeral endpoint under our OWN node id
        // every mesh tick: it STOLE our DERP relay registration (home-relay flapped true→false every
        // ~20s), refused every inbound handshake meanwhile (its ALPN list is empty), and died
        // ungracefully after the dial — so relay-path INBOUND to this node was effectively dead
        // (a friend's dial timed out at 30s while a direct-addressed dial worked in ~5ms).
        let client = BlobClient::over_endpoint(
            self.endpoint.clone(),
            EndpointAddr::new(parse_node_id(peer_node_hex)?),
        )?;
        // A standalone BlobServer has no operator retention knobs — default policy (media
        // unlimited), exactly today's behavior. The configurable host is Node::relay_sync_from.
        let auth = self.auth.clone();
        let serves = move |c: &str| plock(&auth).serves_circle(c);
        let pulled = pull_missing_from_peer(&self.root, &client, &Retention::default(), &serves, true).await;
        let _ = client.close().await;
        Ok(pulled)
    }

    /// This store's node id (hex) — the `volunteer_node_id` for the circle's storage.
    pub fn node_id_hex(&self) -> String {
        self.endpoint.id().as_bytes().iter().map(|b| format!("{b:02x}")).collect()
    }

    /// Loopback dial address (for same-machine tests).
    pub async fn local_dial_addr(&self) -> Result<EndpointAddr> {
        for _ in 0..50 {
            let addr = self.endpoint.addr();
            // The IPv4 socket's port — a v6 port paired with 127.0.0.1 dials nothing.
            if let Some(a) = addr.ip_addrs().find(|a| a.is_ipv4()) {
                return Ok(EndpointAddr::new(addr.id)
                    .with_ip_addr(std::net::SocketAddr::from(([127, 0, 0, 1], a.port()))));
            }
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        }
        Err(anyhow!("no direct address yet"))
    }

    async fn accept_loop(self: Arc<Self>, root: PathBuf) {
        while let Some(incoming) = self.endpoint.accept().await {
            let root = root.clone();
            let auth = self.auth.clone();
            tokio::spawn(async move {
                let Ok(connecting) = incoming.accept() else { return };
                let Ok(conn) = connecting.await else { return };
                // The verified iroh node id of the peer — used to enforce per-account self-sync slot
                // ownership and circle-membership authorization (audit F3/transport-F4). Equals the
                // peer's Haven node hex (same key).
                let peer = hex(conn.remote_id().as_bytes());
                plock(&auth).note_contact(&peer);
                loop {
                    match conn.accept_bi().await {
                        Ok((send, recv)) => {
                            let root = root.clone();
                            let peer = peer.clone();
                            let auth = auth.clone();
                            tokio::spawn(async move {
                                // A handler error must never poison the connection; just
                                // drop the stream. Nothing is logged (no-log posture).
                                let _ = handle_request(root, peer, auth, send, recv).await;
                            });
                        }
                        Err(_) => break,
                    }
                }
            });
        }
    }
}

/// One age-preserving anti-entropy pass: pull every blob the peer behind `client` holds
/// (under the Haven namespace) that `root` lacks. Shared by [`BlobServer::sync_pull_from`]
/// and the in-node relay attachment (`Node::relay_sync_from`) so the age semantics can't
/// drift apart. Entries past OUR retention limits are never pulled (mailbox TTL always;
/// media only under the operator's own limits), and a pulled file keeps the peer's idle
/// age (see [`keys_to_pull`] / [`backdate`]) — that pair is what stops mesh sync from
/// resurrecting GC'd entries forever.
/// Chunk count declared by a `HVCHUNK1` chunk manifest, or None for a plain unchunked blob.
///
/// Deliberately a byte scan rather than a JSON parse: the body is written by exactly one producer
/// (`SharedStore.makeManifest`) as `{"v":1,"chunks":<n>,"total":<n>,"sizes":[…]}`, and a store-layer
/// integrity check should not need a serde dependency to read one integer. Anything that doesn't
/// match is treated as "not a manifest", which is the safe direction — it stores the blob as-is.
fn manifest_chunks(blob: &[u8]) -> Option<usize> {
    let rest = blob.strip_prefix(b"HVCHUNK1\n")?;
    let needle = b"\"chunks\":";
    let at = rest.windows(needle.len()).position(|w| w == needle)? + needle.len();
    let digits: String = rest[at..]
        .iter()
        .take_while(|b| b.is_ascii_digit())
        .map(|b| *b as char)
        .collect();
    digits.parse::<usize>().ok().filter(|n| *n > 0)
}

/// Most small keys (mailbox entries, media scope markers — a few KB each) one mesh pass pulls from
/// one sibling, and most of everything else (media blobs and chunk windows, up to 8 MiB each).
const MAX_MESH_SMALL_PULLS_PER_PASS: usize = 256;
const MAX_MESH_PULLS_PER_PASS: usize = 24;

/// Pull priority class (lower first). Mailbox and scope markers, then other small namespaces, then
/// media windows, then media manifests.
fn mesh_pull_rank(k: &str) -> u8 {
    if k.starts_with("haven/mailbox/") || media_scope_marker(k).is_some() {
        // Scope markers ride with the mailboxes: a media blob that lands here WITHOUT its
        // marker would look unscoped (legacy) and be offered to every sibling of ours.
        0
    } else if k.starts_with("haven/media/") {
        // Chunk WINDOWS before MANIFESTS. These are unrelated keys to this loop, and
        // `haven/media/<ref>` sorts lexicographically before `haven/media/<ref>.p/0`, so the
        // ~100-byte manifest was always pulled first and the 8 MiB windows came after — the
        // ones most likely to be cut off by the per-pass cap or to fail outright over a
        // cross-NAT dial. The reliable outcome was a manifest promising N chunks over a store
        // holding fewer, which readers stall on forever and the author's backup probe reads
        // as a finished upload. Windows first, and the manifest only once they are all here
        // (see the completeness gate in the pull loop below).
        if k.contains(".p/") {
            2
        } else {
            3
        }
    } else {
        1
    }
}

/// What one mesh pass pulls from a sibling, in order: by class, then FRESHEST first, then key.
///
/// The pass used to take the first 24 keys in (class, key) order. The e2e mesh check went from
/// intermittent to never: a member re-announces its relays under `…/__relay__/…` in every circle
/// every few seconds, the sibling's backlog of those grew past the 24-key window, and because the
/// window always started at the same lexicographic keys a fresh event whose name sorted late was
/// starved forever ("R_A pulls a fresh key from R_C": never in 420 s; 102 keys behind at the end).
/// Newest-first means a fresh write crosses on the next pass whatever the backlog, and the small
/// keys get a window sized for them rather than for 8 MiB media.
pub(crate) fn mesh_pass_selection(mut want: Vec<(String, u64)>) -> Vec<(String, u64)> {
    want.sort_by(|a, b| {
        mesh_pull_rank(&a.0)
            .cmp(&mesh_pull_rank(&b.0))
            .then_with(|| a.1.cmp(&b.1))
            .then_with(|| a.0.cmp(&b.0))
    });
    let (mut small, mut large) = (0usize, 0usize);
    want.into_iter()
        .filter(|(k, _)| {
            if mesh_pull_rank(k) <= 1 {
                small += 1;
                small <= MAX_MESH_SMALL_PULLS_PER_PASS
            } else {
                large += 1;
                large <= MAX_MESH_PULLS_PER_PASS
            }
        })
        .collect()
}

/// May a mesh pass store `key` it pulled from a sibling? A relay's own documents (its interface,
/// its emoji pack) are never taken from anyone. From a sibling a MEMBER taught (`trusted` false) only
/// mailbox and media keys are taken — the same scope that sibling is served (see `sibling_may`), so
/// a node a member controls can neither plant self-sync slots, invites, rosters or discovery records
/// on this relay nor learn any.
pub(crate) fn pull_allowed(key: &str, trusted: bool) -> bool {
    if key == RELAY_INTERFACE_KEY
        || key.starts_with("haven/relay/")
        || key.starts_with(EMOJI_PREFIX)
        || key.starts_with(ENROLL_PREFIX)
    {
        return false;
    }
    trusted || key.starts_with(MAILBOX_PREFIX) || key.starts_with(MEDIA_PREFIX)
}

/// Most bytes one mesh pass takes from a sibling a member taught (not one the operator named).
const UNTRUSTED_PULL_BYTES_PER_PASS: u64 = 1024 * 1024 * 1024;

pub(crate) async fn pull_missing_from_peer(
    root: &Path,
    client: &BlobClient,
    retention: &Retention,
    serves_circle: &(dyn Fn(&str) -> bool + Sync),
    trusted: bool,
) -> usize {
    // Disk guard: replicating a sibling's store is exactly the write a nearly-full disk can't take.
    // The sibling still holds everything; the next tick after space frees up catches up.
    if under_disk_pressure(root) {
        return 0;
    }
    // Age-aware inventory when the peer speaks AGES; a pre-GC peer only speaks LIST, so
    // everything it advertises counts as fresh (the old pull-everything behavior).
    let peer_keys = match client.list_ages(SYNC_PREFIX).await {
        Ok(v) => v,
        Err(_) => client
            .list(SYNC_PREFIX)
            .await
            .unwrap_or_default()
            .into_iter()
            .map(|k| (k, 0))
            .collect(),
    };
    // Cap pulls per mesh pass. Unbounded set-union against a large sibling (or a "dead" NAS that
    // still answers LIST) loaded multi‑hundred‑MB blobs into RAM every tick — Mac host sample
    // 4.6 GB peak / unresponsive while serving. Remainder is picked up on later passes.
    // Prefer mailbox keys first so event history converges before multi‑MB media.
    // Our own inventory is a store walk: take it off the async workers.
    let held: HashSet<String> = {
        let r = root.to_path_buf();
        // An empty inventory would mean "pull everything": skip the pass instead.
        let Ok(held) = tokio::task::spawn_blocking(move || local_list(&r, SYNC_PREFIX).into_iter().collect()).await
        else {
            return 0;
        };
        held
    };
    let mut want = keys_to_pull_held(root, &held, &peer_keys, retention, serves_circle);
    want.retain(|(k, _)| pull_allowed(k, trusted));
    let peer_scopes = peer_media_scopes(&peer_keys);
    let mut pulled = 0usize;
    let mut pulled_bytes = 0u64;
    for (key, age) in mesh_pass_selection(want) {
        let Ok(local) = safe_path(root, &key) else { continue };
        // Prefer mailbox / small keys first for liveness; still allow media within the cap.
        // `get` caps the read at MAX_BLOB, so an oversized body can't blow up memory.
        let Ok(Some(blob)) = client.get(&key).await else { continue };
        if blob.is_empty() {
            continue;
        }
        // A pulled blob obeys the same rules as a written one: the namespace's size cap, the disk
        // guard, and (for a sibling a member taught, not the operator's own) a byte budget per
        // pass, so a hostile sibling cannot fill the disk through replication.
        let len = blob.len() as u64;
        if len > max_put_len(&key) || !put_allowed(root, len) {
            continue;
        }
        if !trusted {
            if pulled_bytes + len > UNTRUSTED_PULL_BYTES_PER_PASS {
                continue;
            }
            pulled_bytes += len;
        }
        // A chunked blob's manifest is only useful once its windows are local. Storing one over a
        // partial chunk set is worse than storing nothing: readers treat a manifest as authoritative,
        // resume at the first absent window and fail there identically on every retry until the post
        // gives up as "no longer available" — and the AUTHOR's backup probe, which asks only whether
        // the manifest key exists, then reports the upload as safely landed and never re-sends the
        // missing windows. Windows are ranked ahead of manifests above so they arrive first; this is
        // the guarantee behind that preference. A skipped manifest costs nothing — a later pass takes
        // it once its chunks are here.
        if let Some(n) = manifest_chunks(&blob) {
            let complete = (0..n).all(|i| {
                safe_path(root, &format!("{key}.p/{i}"))
                    .map(|p| p.is_file())
                    .unwrap_or(false)
            });
            if !complete {
                continue;
            }
        }
        // Scoped media: record its (served) scope HERE before the blob can be listed from here —
        // the per-pass cap may have left the peer's marker for a later pass, and until it lands the
        // blob would pass for legacy, unscoped media that replicates to every sibling of ours.
        if media_scope_marker(&key).is_none() {
            if let Some(r) = media_ref(&key) {
                for c in peer_scopes.get(r).into_iter().flatten().filter(|c| serves_circle(c)) {
                    let _ = local_put(root, &media_scope_key(r, c), MEDIA_SCOPE_BODY);
                }
            }
        }
        if let Some(parent) = local.parent() {
            std::fs::create_dir_all(parent).ok();
        }
        let tmp = unique_tmp(&local);
        if write_then_rename(&tmp, &local, &blob, must_reach_disk(&key)).is_ok() {
            backdate(&local, age);
            pulled += 1;
        } else {
            let _ = std::fs::remove_file(&tmp);
        }
    }
    pulled
}

/// The circle id in a `haven/mailbox/<circle>/...` key, or None for non-mailbox / too-broad keys.
fn mailbox_circle(key: &str) -> Option<&str> {
    let rest = key.strip_prefix("haven/mailbox/")?;
    let circle = rest.split('/').next().unwrap_or("");
    (!circle.is_empty()).then_some(circle)
}

/// A prefix that spans more than one circle (or a whole namespace) — enumerating it is mesh-sync
/// territory, so only a sibling relay may. Naming a namespace ROOT is what makes a LIST broad;
/// `haven/mailbox/<circle>/` is narrow and stays member-gated.
fn is_broad_prefix(key: &str) -> bool {
    matches!(
        key,
        "haven"
            | "haven/"
            | "haven/mailbox"
            | "haven/mailbox/"
            | "haven/media"
            | "haven/media/"
            | "haven/devroster"
            | "haven/devroster/"
            | "haven/self"
            | "haven/self/"
    )
}

/// The owning `<acct>` of a self-sync slot key (`haven/self/<acct>/…`) — the namespace the apps
/// actually write (core `selfsync::slot_key` + the clients' `"haven/" + …` prefix, so the slots
/// ride relay mesh replication like every other `haven/` key). The namespace roots return None,
/// keeping them behind the broad-prefix / catch-all deny (F3: no cross-account enumeration).
pub(crate) fn self_sync_account(key: &str) -> Option<&str> {
    let rest = key.strip_prefix("haven/self/")?;
    let acct = rest.split('/').next().unwrap_or("");
    (!acct.is_empty()).then_some(acct)
}

/// The `haven/media/…`-style key prefix under which a device publishes its account-signed device
/// roster so a headless relay can authorize its device ids. Permissive to WRITE (not a mailbox key);
/// the trust comes from the signature check in [`verify_devroster`], never from the write gate — so
/// EVERY transport must verify the body before storing it (see [`verify_devroster_put`]).
pub(crate) const DEVROSTER_PREFIX: &str = "haven/devroster/";

/// Offline friend invites (`docs/OFFLINE-FRIEND-INVITES.md`): `haven/invite/<acct>/<token>[/grant]`,
/// both ids 64 lowercase hex. The token is a keyed hash of the invite's one-time secret, so the
/// PATH is unguessable and naming a valid key IS the write authorization — the relay never learns
/// who is accepting, and the MAC + AES-GCM seal inside are verified by the parties, not here.
pub(crate) const INVITE_PREFIX: &str = "haven/invite/";

/// Parse an invite KEY → (account-hex, token-hex, is_grant). `None` for anything else. The
/// grant is the drop's SIBLING (`<token>.grant`) — a `/grant` child would collide with the
/// drop FILE in the store (directories vs files; `ERR write`).
pub(crate) fn invite_key(key: &str) -> Option<(&str, &str, bool)> {
    let rest = key.strip_prefix(INVITE_PREFIX)?;
    let mut it = rest.split('/');
    let acct = it.next()?;
    let last = it.next()?;
    if it.next().is_some() {
        return None;
    }
    let (token, grant) = match last.strip_suffix(".grant") {
        Some(t) => (t, true),
        None => (last, false),
    };
    let hex64 = |s: &str| s.len() == 64 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b));
    (hex64(acct) && hex64(token)).then_some((acct, token, grant))
}

/// The LIST prefix an inviter polls — `haven/invite/<acct>/` (trailing slash optional) → account.
pub(crate) fn invite_list_account(key: &str) -> Option<&str> {
    let rest = key.strip_prefix(INVITE_PREFIX)?;
    let acct = rest.strip_suffix('/').unwrap_or(rest);
    let hex64 = acct.len() == 64 && acct.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b));
    (hex64 && !acct.contains('/')).then_some(acct)
}

/// Relay-side STRUCTURAL verification of one invite blob — the blind-store half of
/// `haven-p2p/src/friend_invite.rs` (the layouts must stay in LOCK-STEP; the round-trip test in
/// this file pins them together): magic "HVI1" ‖ ver=1 ‖ kind(0=drop,1=grant) ‖ acct(32) ‖
/// token(32) ‖ expires(8 LE) ‖ lp(sealed) ‖ mac(32), exact length, embedded acct/token equal to
/// the key path, kind matching the key shape, unexpired, ≤ 16 KB. Everything a blind store CAN
/// check — the MAC needs the ticket secret, which the relay must never hold.
pub(crate) fn verify_invite_put(key: &str, body: &[u8], now_secs: u64) -> bool {
    const HDR: usize = 4 + 1 + 1 + 32 + 32 + 8 + 4;
    let Some((acct, token, grant)) = invite_key(key) else {
        return false;
    };
    if body.len() > MAX_INVITE_BLOB || body.len() < HDR + 32 {
        return false;
    }
    if &body[0..4] != b"HVI1" || body[4] != 1 {
        return false;
    }
    let kind = body[5];
    if kind > 1 || (kind == 1) != grant {
        return false;
    }
    let expires = u64::from_le_bytes(body[70..78].try_into().unwrap());
    if expires <= now_secs {
        return false;
    }
    let n = u32::from_le_bytes(body[78..82].try_into().unwrap()) as usize;
    if body.len() != HDR + n + 32 {
        return false;
    }
    hex32_eq(&body[6..38], acct) && hex32_eq(&body[38..70], token)
}

/// Largest invite blob (drop or grant) a relay accepts.
const MAX_INVITE_BLOB: usize = 16 * 1024;

/// How long a relay keeps an invite blob after it was written, whatever expiry the blob declares.
/// An invite drop or grant is a hand-off the other side collects on its next poll; the apps let a
/// LINK live for longer (up to "never"), so a long declared expiry is not refused at write time —
/// the relay simply does not hold any one blob longer than this. Matches the mailbox TTL.
pub const INVITE_MAX_AGE: std::time::Duration = std::time::Duration::from_secs(30 * 24 * 3600);
/// Most invite blobs one account's prefix may hold at once (a household issues a handful).
const MAX_INVITES_PER_ACCOUNT: usize = 64;
/// Most invite blobs the whole relay holds at once. Invite PUTs need no membership (the acceptor is
/// by definition unknown here), so this is what keeps the lane from being unbounded free storage.
const MAX_INVITES_TOTAL: usize = 4096;

/// The declared expiry of a stored invite blob (see [`verify_invite_put`] for the layout).
fn invite_expiry(body: &[u8]) -> Option<u64> {
    let b: [u8; 8] = body.get(70..78)?.try_into().ok()?;
    Some(u64::from_le_bytes(b))
}

/// Room for one more invite blob at `key`? A re-PUT of a key already held always fits (the apps
/// retry); a new one must fit under the per-account and whole-relay caps.
#[cfg(test)]
pub(crate) fn invite_room(root: &Path, key: &str) -> bool {
    shelf::invite_reserve(root, key).map(|r| r.commit()).is_some()
}

/// Most discovery records a relay holds for publishers it does not serve. A record is a few hundred
/// bytes and any freshly minted key may publish one, so the shelf needs a ceiling; members of a
/// circle this relay serves may always publish past it.
const MAX_DISCOVERY_RECORDS: usize = 8192;

/// Delete invite blobs past their declared expiry or older than [`INVITE_MAX_AGE`], and discovery
/// records past their expiry (plus an hour, so a late re-publish can still be checked against the
/// one it replaces). Returns how many were removed. Runs from the hourly GC tick.
pub(crate) fn sweep_expiring(root: &Path, now_secs: u64) -> usize {
    // Files are about to leave these lanes outside the reservation path: recount before the next PUT.
    shelf::invalidate(root);
    let mut n = 0usize;
    let mut remove = |paths: Vec<PathBuf>| {
        for p in paths {
            if std::fs::remove_file(&p).is_ok() {
                crate::dircache::note_mtime_changed(&p);
                n += 1;
            }
        }
    };
    if let Ok(dir) = safe_path(root, INVITE_PREFIX) {
        let mut doomed = Vec::new();
        walk_keys(root, &dir, &mut |_, path| {
            let old = idle_age_secs(&path) >= INVITE_MAX_AGE.as_secs();
            let expired =
                std::fs::read(&path).ok().and_then(|b| invite_expiry(&b)).map(|e| e <= now_secs).unwrap_or(true);
            if old || expired {
                doomed.push(path);
            }
        });
        remove(doomed);
        prune_empty_dirs(&dir);
    }
    if let Ok(dir) = safe_path(root, "haven/self") {
        let mut doomed = Vec::new();
        walk_keys(root, &dir, &mut |_, path| {
            if idle_age_secs(&path) >= SELF_SLOT_MAX_AGE.as_secs() {
                doomed.push(path);
            }
        });
        remove(doomed);
        prune_empty_dirs(&dir);
    }
    if let Ok(dir) = safe_path(root, crate::discovery::DISCOVERY_PREFIX) {
        let mut doomed = Vec::new();
        walk_keys(root, &dir, &mut |key, path| {
            let keep = crate::discovery::discovery_node(&key)
                .and_then(|node| crate::discovery::AddrRecord::verify(node, &std::fs::read(&path).ok()?))
                .map(|r| r.expires.saturating_add(3600) > now_secs)
                .unwrap_or(false);
            if !keep {
                doomed.push(path);
            }
        });
        remove(doomed);
    }
    n
}

/// 32 raw bytes vs 64 lowercase hex, no allocation.
fn hex32_eq(b: &[u8], hexs: &str) -> bool {
    let h = hexs.as_bytes();
    if b.len() != 32 || h.len() != 64 {
        return false;
    }
    const T: &[u8; 16] = b"0123456789abcdef";
    b.iter().enumerate().all(|(i, x)| h[2 * i] == T[(x >> 4) as usize] && h[2 * i + 1] == T[(x & 15) as usize])
}

/// Key prefix for the ENROLL control op: `haven/enroll/<circle>`. Nothing is ever STORED under it —
/// it is a control channel that happens to ride the same header shape as the storage verbs, so it
/// inherits `handle_request`'s namespace gate for free instead of inventing a second one.
pub(crate) const ENROLL_PREFIX: &str = "haven/enroll/";
/// Tag byte on the self-sync roster wire (mirror of haven-ffi `TAG_DEVICE_ROSTER`).
const TAG_DEVICE_ROSTER: u8 = 0x04;

/// Parse + CRYPTOGRAPHICALLY VERIFY a self-describing device-roster blob written to
/// `haven/devroster/<account>`. The blob is the same wire self-sync publishes under `roster:<acct>`:
/// a `TAG_DEVICE_ROSTER` byte, then `lp(account_bundle) ‖ lp(device_list) ‖ …` (u32-LE lengths).
/// Returns the account's currently-authorized device hexes ONLY when the carried bundle's node id
/// equals `expect_account` (the key) AND the DeviceList carries a valid HYBRID (ed25519+ML-DSA)
/// account signature. The relay holds only account NODE ids (from the link), which are insufficient
/// to verify the hybrid signature, so the blob is self-describing (carries the full bundle); binding
/// bundle→account via the key + verifying the signature means a stranger can neither impersonate the
/// account nor inject device ids for it. Returns `(account, live_devices, revoked_devices)` —
/// revoked ids are excluded from the live list and carried separately, because revocation is a
/// positive signed fact the union persistence must honor (see [`record_devroster`]).
fn verify_devroster(expect_account: &str, body: &[u8]) -> Option<(String, Vec<String>, Vec<String>)> {
    let (account, devices, revoked, _version) = verify_devroster_full(expect_account, body)?;
    Some((account, devices, revoked))
}

/// Like [`verify_devroster`] but also returns the DeviceList `version`, so a write gate can enforce
/// rollback defense (higher-version-wins; a replayed OLD roster must never overwrite a newer one).
fn verify_devroster_full(
    expect_account: &str,
    body: &[u8],
) -> Option<(String, Vec<String>, Vec<String>, u64)> {
    use haven_p2p::device::DeviceList;
    use haven_p2p::identity::HavenId;
    let body = match body.split_first() {
        Some((&TAG_DEVICE_ROSTER, rest)) => rest,
        _ => return None,
    };
    fn lp(b: &[u8]) -> Option<(&[u8], &[u8])> {
        if b.len() < 4 {
            return None;
        }
        let n = u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize;
        let b = &b[4..];
        if b.len() < n {
            return None;
        }
        Some((&b[..n], &b[n..]))
    }
    let (bundle_bytes, rest) = lp(body)?;
    let (dl_bytes, _) = lp(rest)?;
    let bundle = HavenId::from_bytes(bundle_bytes).ok()?;
    if hex(&bundle.node_id_bytes()) != expect_account {
        return None; // the bundle must be the very account named in the key
    }
    let dl = DeviceList::from_bytes(dl_bytes).ok()?;
    dl.verify(&bundle).ok()?; // hybrid account signature — unforgeable
    let devices = dl
        .devices
        .iter()
        .filter(|d| !dl.revoked.contains(d))
        .map(|d| hex(d))
        .collect();
    let revoked = dl.revoked.iter().map(|d| hex(d)).collect();
    Some((expect_account.to_string(), devices, revoked, dl.version))
}

/// Outcome of gating a device-roster PUT to `haven/devroster/<account>` (see
/// [`verify_devroster_put`]). BOTH transports (iroh + HTTP) branch on this so neither can drift.
pub(crate) enum DevrosterPut {
    /// Unsigned, malformed, or wrong-account body — refuse the write, authorize nothing.
    Refused,
    /// Account-signed AND `version` ≥ the stored blob's: STORE the bytes and record the full
    /// effect — authorize `devices`, apply the explicit `revoked` set.
    Store { account: String, devices: Vec<String>, revoked: Vec<String> },
    /// Account-signed but `version` STRICTLY OLDER than the stored blob's. The newer blob stays on
    /// disk (never downgraded), but the hybrid signature proves `devices` genuinely belong to
    /// `account`, so authorizing them discloses nothing and cannot be spoofed by a non-account
    /// party — add them to the authorization union anyway. This is the chicken-and-egg fix: a
    /// device that comes online AFTER a sibling published a higher-versioned roster (that omits it)
    /// can't self-heal by GET+merge+republish (devroster GET is member-gated and it isn't a member
    /// yet), so its own signed — but version-losing — PUT is the only proof of membership the relay
    /// will ever see. `devices` is PURELY ADDITIVE: any id the NEWER stored roster EXPLICITLY
    /// REVOKES has already been filtered out (a stale replay must never resurrect a revoked device),
    /// and the stale roster's OWN `revoked` set is dropped entirely (an older roster must never prune
    /// newer state — that would reopen the roster flip-flop). Absence never revokes; only the newest
    /// stored roster's explicit signed revocation prunes.
    AuthOnly { account: String, devices: Vec<String> },
}

/// Gate a device-roster PUT to `haven/devroster/<expect_account>` BEFORE the bytes are stored.
/// Returns a [`DevrosterPut`] telling the caller whether to store the blob and which verified
/// device ids to feed [`record_devroster`].
///
/// This is the write-side twin of the read gate, and it fails CLOSED exactly the same way: an
/// unsigned, malformed, or wrong-account body → [`DevrosterPut::Refused`]. The write is deliberately
/// un-gated by [`blob_forbidden`] (a device the relay has never heard of must be able to publish its
/// first roster), so this signature check is the ONLY thing standing between a stranger and a
/// victim's roster on disk. Without it a self-minted key could rename garbage over any account's
/// roster (audit R6).
///
/// Rollback defense (the roster flip-flop bug — see `DeviceList::adopt_if_newer`): a validly-signed
/// body whose `version` is strictly OLDER than the roster already on disk NEVER overwrites the newer
/// blob, and never contributes its own revocations. A same-version re-publish is accepted (only the
/// account key could produce a different signed list at one version, so the bytes are effectively
/// identical) — that keeps a device's routine re-publish to a freshly-dialed relay working.
///
/// The older-signed body still yields [`DevrosterPut::AuthOnly`] so its listed device ids expand the
/// authorization union (the account signature vouches for them), MINUS anything the newer stored
/// roster explicitly revokes. This is what lets a late-joining linked device escape the chicken-and-
/// egg lockout without ever letting a stale roster downgrade the stored blob or resurrect a revoked
/// device.
pub(crate) fn verify_devroster_put(
    root: &Path,
    expect_account: &str,
    body: &[u8],
) -> DevrosterPut {
    let Some((account, devices, revoked, version)) = verify_devroster_full(expect_account, body)
    else {
        return DevrosterPut::Refused;
    };
    // Compare against the stored blob (if any). Versions only grow and both bodies are
    // account-signed, so "newer wins" can't be forged and a replay can only lose the DISK — but a
    // signed replay's device ids are still genuine, so they join the auth union (minus ids the
    // newer stored roster explicitly revokes) rather than being dropped on the floor.
    if let Ok(path) = safe_path(root, &format!("{DEVROSTER_PREFIX}{expect_account}")) {
        if let Ok(existing) = std::fs::read(&path) {
            if let Some((_, _, stored_revoked, cur)) = verify_devroster_full(expect_account, &existing)
            {
                if version < cur {
                    let revoked_by_newer: HashSet<String> =
                        stored_revoked.iter().map(|d| d.to_lowercase()).collect();
                    let live: Vec<String> = devices
                        .into_iter()
                        .filter(|d| !revoked_by_newer.contains(&d.to_lowercase()))
                        .collect();
                    return DevrosterPut::AuthOnly { account, devices: live };
                }
            }
        }
    }
    DevrosterPut::Store { account, devices, revoked }
}

/// Re-apply every stored `haven/devroster/<account>` blob to `auth` — so a relay that authorizes
/// circles fresh on startup/reconfigure (account ids only) re-expands to the accounts' device ids
/// without waiting for the apps to re-publish. Best-effort; unverifiable blobs are skipped.
///
/// The stored blob alone is NOT enough: it is the LAST WRITER'S view (each device publishes its
/// own account-signed list, and the newest wholesale-replaces the file), while the authorization
/// this relay actually granted is the UNION of every verified PUT. That union is persisted
/// separately (see [`DEVROSTER_DEVICES_FILE`]) and merged back here — minus any id the stored
/// blob REVOKES, so a revocation that arrived by mesh replication (a blob synced from a sibling,
/// never PUT here) still prunes, and a stale union can never resurrect a revoked device.
pub(crate) fn rehydrate_device_rosters(root: &Path, auth: &Arc<Mutex<RelayAuth>>) {
    let mut revoked_by_acct: HashMap<String, HashSet<String>> = HashMap::new();
    if let Ok(dir) = safe_path(root, DEVROSTER_PREFIX) {
        if let Ok(entries) = std::fs::read_dir(&dir) {
            for e in entries.flatten() {
                let acct = e.file_name().to_string_lossy().to_string();
                if let Ok(body) = std::fs::read(e.path()) {
                    if let Some((account, devices, revoked)) = verify_devroster(&acct, &body) {
                        plock(&auth).authorize_devices(&account, &devices);
                        revoked_by_acct
                            .insert(account.to_lowercase(), revoked.into_iter().collect());
                    }
                }
            }
        }
    }
    for (account, devices) in load_devroster_devices(root) {
        let revoked = revoked_by_acct.get(&account.to_lowercase());
        let live: Vec<String> = devices
            .into_iter()
            .filter(|d| revoked.map_or(true, |r| !r.contains(&d.to_lowercase())))
            .collect();
        if !live.is_empty() {
            plock(&auth).authorize_devices(&account, &live);
        }
    }
}

// --- devroster union persistence (restart survival for multi-device fleets) -------------------

/// Where a relay remembers the UNION of verified device ids per account. The blob at
/// `haven/devroster/<acct>` is one device's own account-signed list and is wholesale-replaced by
/// the last writer — correct for the blob (it must stay byte-for-byte signature-verifiable, and a
/// relay-synthesized merge could never be), but the AUTHORIZATION built up from every verified PUT
/// is the union, and it lived only in memory. After a restart, rehydrate replayed the last
/// writer's partial view alone, so the account's OTHER devices answered `ERR forbidden`/403 until
/// their own heal re-published — a NAS relay that restarts nightly broke half the fleet every
/// morning. This file persists the verified device-id SET separately from the blobs (never an
/// unverifiable synthesized "signed" roster): it is the relay's own record of what it verified,
/// exactly what `RelayAuth::account_devices` holds, disclosing nothing the served blob doesn't.
///
/// Like [`LEARNED_GRANTS_FILE`], it lives at the store ROOT and **not** under `haven/`: no member
/// can read or overwrite it over the wire, and mesh sync can never replicate one relay's
/// authorization memory into another's.
const DEVROSTER_DEVICES_FILE: &str = "devroster-devices.json";

fn devroster_devices_path(root: &Path) -> PathBuf {
    root.join(DEVROSTER_DEVICES_FILE)
}

/// Read the persisted device unions: `(account, devices)` pairs. Best-effort — a missing or
/// corrupt file means "no union remembered", never a startup failure (the stored blobs still
/// rehydrate the last writer, and each device's heal re-publishes the rest).
pub(crate) fn load_devroster_devices(root: &Path) -> Vec<(String, Vec<String>)> {
    let Ok(bytes) = std::fs::read(devroster_devices_path(root)) else { return Vec::new() };
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(&bytes) else { return Vec::new() };
    let Some(arr) = v.get("accounts").and_then(|a| a.as_array()) else { return Vec::new() };
    let mut out = Vec::new();
    for e in arr {
        let Some(acct) = e.get("a").and_then(|a| a.as_str()) else { continue };
        let Some(ds) = e.get("d").and_then(|d| d.as_array()) else { continue };
        // Re-validate on the way IN as well as on the way out, same as the learned grants: a relay
        // that trusts its own disk blindly would turn a corrupted byte into an authorized node id.
        if acct.len() != 64 || !acct.bytes().all(|b| b.is_ascii_hexdigit()) {
            continue;
        }
        let devices: Vec<String> = ds
            .iter()
            .filter_map(|d| d.as_str())
            .filter(|d| d.len() == 64 && d.bytes().all(|b| b.is_ascii_hexdigit()))
            .map(String::from)
            .collect();
        if devices.is_empty() {
            continue;
        }
        out.push((acct.to_string(), devices));
    }
    out
}

/// Persist the CURRENT in-memory device unions (every account). A snapshot of memory rather than
/// a file read-modify-write: memory is the serving truth, so the file can never disagree with it,
/// and concurrent verified PUTs for different accounts can't lose each other's entry the way two
/// interleaved file merges could. Atomic temp+rename, same as [`save_learned_grant`].
pub(crate) fn save_devroster_devices(root: &Path, auth: &Arc<Mutex<RelayAuth>>) {
    let unions = plock(&auth).device_unions();
    let doc = serde_json::json!({
        "v": 1,
        "accounts": unions
            .iter()
            .map(|(a, d)| serde_json::json!({ "a": a, "d": d }))
            .collect::<Vec<_>>(),
    });
    let Ok(bytes) = serde_json::to_vec(&doc) else { return };
    let path = devroster_devices_path(root);
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let tmp = path.with_extension("part");
    if write_then_rename(&tmp, &path, &bytes, true).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// Apply one VERIFIED devroster's effect — expand the account's device authorization, drop its
/// explicitly-revoked ids — and persist the resulting union. The single post-PUT chokepoint for
/// BOTH transports (iroh + HTTP), so neither can drift: same expansion, same prune, same file.
/// Only ever call this with `verify_devroster_put` output, never with raw wire input — the file
/// must never contain a device id no account signature vouched for.
/// Most accounts whose device rosters a relay records. A roster PUT is open to anyone holding an
/// account key (that is how a device the relay has never seen becomes known), and keys are free to
/// mint, so the account map needs a ceiling. Accounts already recorded, and accounts a circle this
/// relay serves names, are always accepted.
const MAX_ROSTER_ACCOUNTS: usize = 4096;
/// Most device ids recorded for one account (a person's phones, tablets and computers).
const MAX_DEVICES_PER_ACCOUNT: usize = 256;

/// May a verified roster for `account` naming `devices` be recorded (and stored)?
pub(crate) fn devroster_room(auth: &Arc<Mutex<RelayAuth>>, account: &str, devices: &[String]) -> bool {
    if devices.len() > MAX_DEVICES_PER_ACCOUNT {
        return false;
    }
    let a = plock(auth);
    let acct = account.to_lowercase();
    a.account_devices.contains_key(&acct) || a.is_known(&acct) || a.account_devices.len() < MAX_ROSTER_ACCOUNTS
}

pub(crate) fn record_devroster(
    root: &Path,
    auth: &Arc<Mutex<RelayAuth>>,
    account: &str,
    devices: &[String],
    revoked: &[String],
) {
    {
        let mut a = plock(&auth);
        a.authorize_devices(account, devices);
        a.revoke_devices(account, revoked);
    }
    save_devroster_devices(root, auth);
}

// --- learned circle grants (the pairing handshake's persistent half) --------------------------

/// Where a relay remembers the circles its MEMBERS taught it (as opposed to the ones its operator
/// pasted in a link).
///
/// Deliberately at the store ROOT and **not** under `haven/`: keys under `haven/` are LISTable by
/// sibling relays and mesh-replicate between them, so a grants file living there would let one
/// relay in a mesh inject circles into every other relay's policy. Membership must only ever be
/// widened by a member that authenticated to THIS relay. It is also outside the namespace
/// `blob_forbidden` gates, so no member can read or overwrite it over the wire either.
const LEARNED_GRANTS_FILE: &str = "enrolled-circles.json";

fn learned_grants_path(root: &Path) -> PathBuf {
    root.join(LEARNED_GRANTS_FILE)
}

/// Read the persisted learned grants: `(circle, members)` pairs. Best-effort — a missing or corrupt
/// file simply means "nothing learned yet", never a startup failure. A relay that cannot read its
/// learned grants must still serve everything its LINK grants.
pub fn load_learned_grants(root: &Path) -> Vec<(String, Vec<String>)> {
    let Ok(bytes) = std::fs::read(learned_grants_path(root)) else { return Vec::new() };
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(&bytes) else { return Vec::new() };
    let Some(arr) = v.get("grants").and_then(|g| g.as_array()) else { return Vec::new() };
    let mut out = Vec::new();
    for g in arr {
        let Some(circle) = g.get("c").and_then(|c| c.as_str()) else { continue };
        let Some(ms) = g.get("m").and_then(|m| m.as_array()) else { continue };
        // Re-validate on the way IN as well as on the way out. The file is ours, but a relay that
        // trusts its own disk blindly would turn a corrupted byte into an authorized node id.
        let members: Vec<String> = ms
            .iter()
            .filter_map(|m| m.as_str())
            .filter(|m| m.len() == 64 && m.bytes().all(|b| b.is_ascii_hexdigit()))
            .map(String::from)
            .collect();
        if circle.is_empty() || circle.len() > MAX_CIRCLE_ID || members.is_empty() {
            continue;
        }
        out.push((circle.to_string(), members));
    }
    out
}

/// Persist one learned grant (upserting the circle's full member set). Atomic temp+rename so a
/// crash mid-write can never leave a half-written policy file that reads as "no grants".
pub fn save_learned_grant(root: &Path, circle: &str, members: &[String]) {
    save_learned_grant_with(root, circle, members, None);
}

/// The creator's removals per circle (`"x"` in the grants file) — see [`RelayAuth::replace_members`].
pub fn load_learned_revocations(root: &Path) -> Vec<(String, Vec<String>)> {
    let Ok(bytes) = std::fs::read(learned_grants_path(root)) else { return Vec::new() };
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(&bytes) else { return Vec::new() };
    let Some(arr) = v.get("grants").and_then(|g| g.as_array()) else { return Vec::new() };
    arr.iter()
        .filter_map(|g| {
            let c = g.get("c")?.as_str()?;
            let x: Vec<String> = g
                .get("x")?
                .as_array()?
                .iter()
                .filter_map(|m| m.as_str())
                .filter(|m| m.len() == 64 && m.bytes().all(|b| b.is_ascii_hexdigit()))
                .map(String::from)
                .collect();
            (!c.is_empty() && c.len() <= MAX_CIRCLE_ID && !x.is_empty()).then(|| (c.to_string(), x))
        })
        .collect()
}

/// [`save_learned_grant`], also recording the circle's revocations when `revoked` is given (an
/// existing record is kept otherwise).
pub fn save_learned_grant_with(root: &Path, circle: &str, members: &[String], revoked: Option<&[String]>) {
    // A file that cannot be read says nothing about who was enrolled, and this write would replace
    // it with one circle. Keep the old one beside it so an operator can still recover the rest.
    let current = learned_grants_path(root);
    if std::fs::read(&current).is_ok_and(|b| serde_json::from_slice::<serde_json::Value>(&b).is_err()) {
        let _ = std::fs::rename(&current, current.with_extension("json.damaged"));
    }
    let mut grants = load_learned_grants(root);
    let mut revs: std::collections::BTreeMap<String, Vec<String>> = load_learned_revocations(root).into_iter().collect();
    match grants.iter_mut().find(|(c, _)| c == circle) {
        Some(entry) => entry.1 = members.to_vec(),
        None => grants.push((circle.to_string(), members.to_vec())),
    }
    if let Some(x) = revoked {
        revs.insert(circle.to_string(), x.to_vec());
    }
    let doc = serde_json::json!({
        "v": 1,
        "grants": grants
            .iter()
            .map(|(c, m)| match revs.get(c).filter(|x| !x.is_empty()) {
                Some(x) => serde_json::json!({ "c": c, "m": m, "x": x }),
                None => serde_json::json!({ "c": c, "m": m }),
            })
            .collect::<Vec<_>>(),
    });
    let Ok(bytes) = serde_json::to_vec(&doc) else { return };
    let path = learned_grants_path(root);
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let tmp = path.with_extension("part");
    if write_then_rename(&tmp, &path, &bytes, true).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// MERGE the persisted learned grants back into `auth`. Called after the link grants are applied,
/// never instead of them: `authorize()` REPLACES a circle's member set, so a learned expansion of a
/// link circle would be silently dropped on every restart (and on every reconfigure) if we did not
/// re-union it here. Same shape, and the same reason, as [`rehydrate_device_rosters`].
fn learned_relays_path(root: &Path) -> std::path::PathBuf {
    root.join("learned-relays.json")
}

/// Sibling relays this relay has been taught (see [`VERB_ENROLL_RELAYS`]). Re-validated on read:
/// the file is ours, but a relay that trusts its own disk blindly would turn a corrupted byte into
/// a host it dials on a timer.
pub fn load_learned_relays(root: &Path) -> Vec<String> {
    let Ok(bytes) = std::fs::read(learned_relays_path(root)) else { return Vec::new() };
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(&bytes) else { return Vec::new() };
    let Some(arr) = v.get("relays").and_then(|r| r.as_array()) else { return Vec::new() };
    arr.iter()
        .filter_map(|r| r.as_str())
        .filter(|r| r.len() == 64 && r.bytes().all(|b| b.is_ascii_hexdigit()))
        .map(|r| r.to_lowercase())
        .take(MAX_LEARNED_RELAYS)
        .collect()
}

/// The per-circle half of the learned-siblings file: `(circle, relays)` pairs, re-validated on read
/// like everything else in it. A file written before circles were recorded has none — its relays
/// are still dialed (the flat list) but are siblings for nothing until a member teaches them again.
pub fn load_learned_siblings(root: &Path) -> Vec<(String, Vec<String>)> {
    let Ok(bytes) = std::fs::read(learned_relays_path(root)) else { return Vec::new() };
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(&bytes) else { return Vec::new() };
    let Some(map) = v.get("by_circle").and_then(|m| m.as_object()) else { return Vec::new() };
    map.iter()
        .filter(|(c, _)| !c.is_empty() && c.len() <= MAX_CIRCLE_ID)
        .filter_map(|(c, rs)| {
            let rs: Vec<String> = rs
                .as_array()?
                .iter()
                .filter_map(|r| r.as_str())
                .filter(|r| r.len() == 64 && r.bytes().all(|b| b.is_ascii_hexdigit()))
                .map(|r| r.to_lowercase())
                .take(MAX_LEARNED_RELAYS_PER_CIRCLE)
                .collect();
            (!rs.is_empty()).then(|| (c.clone(), rs))
        })
        .take(MAX_LEARNED_CIRCLES)
        .collect()
}

/// Union `relays` into the learned-siblings file (idempotent, capped) — and, when the teacher named
/// the circle they serve, record them as siblings FOR that circle.
pub fn save_learned_relays(root: &Path, relays: &[String]) {
    save_learned_siblings(root, None, relays);
}

/// [`save_learned_relays`], remembering which circle the relays were taught for.
pub fn save_learned_siblings(root: &Path, circle: Option<&str>, relays: &[String]) {
    let mut all = load_learned_relays(root);
    let mut by_circle: std::collections::BTreeMap<String, Vec<String>> = load_learned_siblings(root).into_iter().collect();
    let valid = |r: &String| r.len() == 64 && r.bytes().all(|b| b.is_ascii_hexdigit());
    // Per-circle accounting: what a circle's members teach counts against THAT circle's allowance
    // ([`MAX_LEARNED_RELAYS_PER_CIRCLE`]), so one circle filling its pool never blocks another's.
    // A relay joins the flat dial list only once some circle (or the legacy, circle-less path)
    // accepted it, and the flat list has its own ceiling.
    let mut admitted: Vec<String> = Vec::new();
    match circle.filter(|c| !c.is_empty() && c.len() <= MAX_CIRCLE_ID) {
        Some(c) if by_circle.contains_key(c) || by_circle.len() < MAX_LEARNED_CIRCLES => {
            let set = by_circle.entry(c.to_string()).or_default();
            for r in relays.iter().map(|r| r.to_lowercase()).filter(valid) {
                if set.contains(&r) {
                    admitted.push(r);
                } else if set.len() < MAX_LEARNED_RELAYS_PER_CIRCLE {
                    set.push(r.clone());
                    admitted.push(r);
                }
            }
        }
        Some(_) => {}
        None => admitted = relays.iter().map(|r| r.to_lowercase()).filter(valid).take(MAX_LEARNED_RELAYS_PER_CIRCLE).collect(),
    }
    for r in admitted {
        if !all.contains(&r) && all.len() < MAX_LEARNED_RELAYS {
            all.push(r);
        }
    }
    let doc = serde_json::json!({ "v": 2, "relays": all, "by_circle": by_circle });
    let Ok(bytes) = serde_json::to_vec(&doc) else { return };
    let path = learned_relays_path(root);
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let tmp = path.with_extension("part");
    if write_then_rename(&tmp, &path, &bytes, true).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

fn sibling_teachers_path(root: &Path) -> PathBuf {
    root.join("sibling-teachers.json")
}

/// `(circle, relay, teachers)` — who vouched for each learned sibling (see
/// `RelayAuth::sibling_teachers`). Re-validated on read; a missing file means "no teacher known",
/// which keeps a sibling forever, exactly the behavior before teachers were recorded.
pub fn load_sibling_teachers(root: &Path) -> Vec<(String, String, Vec<String>)> {
    let Ok(bytes) = std::fs::read(sibling_teachers_path(root)) else { return Vec::new() };
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(&bytes) else { return Vec::new() };
    let Some(map) = v.get("by_circle").and_then(|m| m.as_object()) else { return Vec::new() };
    let is_hex = |r: &str| r.len() == 64 && r.bytes().all(|b| b.is_ascii_hexdigit());
    let mut out = Vec::new();
    for (c, relays) in map.iter().filter(|(c, _)| !c.is_empty() && c.len() <= MAX_CIRCLE_ID).take(MAX_LEARNED_CIRCLES) {
        let Some(relays) = relays.as_object() else { continue };
        for (r, ts) in relays.iter().filter(|(r, _)| is_hex(r)).take(MAX_LEARNED_RELAYS_PER_CIRCLE) {
            let ts: Vec<String> = ts
                .as_array()
                .map(|a| a.iter().filter_map(|t| t.as_str()).filter(|t| is_hex(t)).map(|t| t.to_lowercase()).take(MAX_ENROLL_MEMBERS).collect())
                .unwrap_or_default();
            if !ts.is_empty() {
                out.push((c.clone(), r.to_lowercase(), ts));
            }
        }
    }
    out
}

/// Union `teacher` into the teachers of each of `relays` for `circle` (capped, atomic).
pub fn save_sibling_teacher(root: &Path, circle: &str, relays: &[String], teacher: &str) {
    if circle.is_empty() || circle.len() > MAX_CIRCLE_ID {
        return;
    }
    let mut map: std::collections::BTreeMap<String, std::collections::BTreeMap<String, Vec<String>>> =
        std::collections::BTreeMap::new();
    for (c, r, ts) in load_sibling_teachers(root) {
        map.entry(c).or_default().insert(r, ts);
    }
    if !map.contains_key(circle) && map.len() >= MAX_LEARNED_CIRCLES {
        return;
    }
    let by_relay = map.entry(circle.to_string()).or_default();
    let teacher = teacher.to_lowercase();
    for r in relays {
        let r = r.to_lowercase();
        if r.len() != 64 || (!by_relay.contains_key(&r) && by_relay.len() >= MAX_LEARNED_RELAYS_PER_CIRCLE) {
            continue;
        }
        let ts = by_relay.entry(r).or_default();
        if !ts.contains(&teacher) && ts.len() < MAX_ENROLL_MEMBERS {
            ts.push(teacher.clone());
        }
    }
    let doc = serde_json::json!({ "v": 1, "by_circle": map });
    let Ok(bytes) = serde_json::to_vec(&doc) else { return };
    let path = sibling_teachers_path(root);
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let tmp = path.with_extension("part");
    if write_then_rename(&tmp, &path, &bytes, true).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// Cap on remembered siblings. A circle's relay pool is a handful of hosts; the cap exists only so
/// a compromised member can't grow the file (and our dial loop) without bound.
const MAX_LEARNED_RELAYS: usize = 128;
/// What one circle's members may teach this relay, so a single circle cannot use up the pool every
/// other circle depends on.
const MAX_LEARNED_RELAYS_PER_CIRCLE: usize = 16;

pub(crate) fn rehydrate_learned_grants(root: &Path, auth: &Arc<Mutex<RelayAuth>>) {
    let grants = load_learned_grants(root);
    let siblings = load_learned_siblings(root);
    let revocations = load_learned_revocations(root);
    let teachers = load_sibling_teachers(root);
    if grants.is_empty() && siblings.is_empty() && revocations.is_empty() {
        return;
    }
    let mut a = plock(&auth);
    for (circle, members) in grants {
        a.merge_members(&circle, &members);
    }
    // After every union (the link's roster included): the creator's removals win.
    // Who vouched for each learned sibling — before the siblings are re-added, so one that only
    // removed members vouched for stays out (see `RelayAuth::sibling_teachers`).
    for (circle, relay, ts) in teachers {
        for t in ts {
            a.record_teacher(&circle, std::slice::from_ref(&relay), &t);
        }
    }
    for (circle, revoked) in revocations {
        a.apply_revocations(&circle, &revoked);
    }
    // Relays members taught us for a circle may replicate THAT circle's mailbox from us (and we
    // from them — the mesh loop dials the flat list). Without this two headless relays that the
    // same members use never meshed at all: each learned whom to pull from, and each refused the
    // other's pull, because only `--peer` flags ever made a relay a sibling on the serving side.
    for (circle, relays) in siblings {
        for r in relays {
            a.add_sibling(&r, &circle);
        }
    }
}

/// Authorization for one `haven/` blob op. Returns true if `peer` may NOT touch `key`.
///
/// Shared by BOTH transports: the iroh path passes the QUIC-verified `conn.remote_id()`, the HTTP
/// path passes the node hex proven by a per-request signature (see [`crate::httprelay`]). Neither
/// transport gets its own policy — a relay may not be a stronger boundary on one port than another.
///
/// Every branch is an explicit allow; the fallthrough is DENY (audit F4 — the old `None => false`
/// meant an unrecognized key, and every key outside `haven/mailbox/`, was public).
pub(crate) fn blob_forbidden(auth: &Arc<Mutex<RelayAuth>>, peer: &str, verb: u8, key: &str) -> bool {
    let a = plock(&auth);
    if a.is_sibling(peer) && sibling_may(&a, peer, verb, key) {
        return false;
    }
    // Anything a sibling's role does not cover is judged exactly as for anyone else below: a
    // sibling that is also a member (an in-app host's relay id is its owner's device id) keeps
    // precisely its member rights, and a pure relay gets nothing more.
    // A device roster is self-authenticating: `verify_devroster` refuses any blob whose signature
    // doesn't bind it to the account named in the key, so an unauthenticated write can inject
    // nothing. It must stay open — publishing the roster is how a device that the headless relay
    // has never heard of (it holds account ids only) becomes authorized in the first place.
    if verb == VERB_PUT && key.starts_with(DEVROSTER_PREFIX) && key.len() > DEVROSTER_PREFIX.len() {
        return false;
    }
    // A discovery record (`haven/disc/<node-hex>`) is self-authenticating for exactly the same
    // reason, and open for the same reason: a node no relay has heard of must be able to say where
    // it is, or it can never be found. Writes are re-verified by `verify_discovery_put` before any
    // bytes are stored; reads carry only routing hints the node published about ITSELF, which is
    // strictly less exposure than today's n0 DNS (where anyone on the internet may resolve any node
    // id). `discovery_node` matches ONE exact node key — never a prefix — so LIST/TOUCH/AGES fall
    // through to the membership + broad-prefix gates below and a relay cannot be enumerated for the
    // social graph.
    if matches!(verb, VERB_PUT | VERB_GET | VERB_HAS) && crate::discovery::discovery_node(key).is_some() {
        return false;
    }
    // Self-sync slots (`haven/self/<acct>/…`) are private to their owning ACCOUNT: the verified
    // peer must be the account id itself OR a device in the account's stored account-signed
    // devroster (audit F3 — nobody else may read, write, or even enumerate them; the scoped LIST
    // prefix names the account, so it goes through this same gate). No circle membership is
    // required — same contract as the legacy bare `self/` gate: a fleet syncs itself through any
    // relay it can reach. These keys used to fall through to the catch-all deny below (clients
    // key `haven/self/…`, the old gate only knew bare `self/…`), which is why the self-sync lane
    // was dead over every relay. Storage verbs only — ENROLL keeps its "must name an enroll key"
    // rule below regardless of who the caller is.
    if matches!(verb, VERB_PUT | VERB_GET | VERB_HAS | VERB_LIST | VERB_TOUCH | VERB_AGES) {
        if let Some(acct) = self_sync_account(key) {
            return !a.is_self_sync_owner(acct, peer);
        }
    }
    // Offline friend invites: PUT/GET/HAS open — the acceptor is BY DEFINITION not yet known
    // here (that is the whole feature), and the unguessable token-derived path is the write
    // capability. Bodies are structurally verified before storing on BOTH transports
    // (`verify_invite_put`), so the lane cannot become anonymous general storage. LIST is
    // owner-only (the inviter polling its own prefix) — same contract as `haven/self/**` — so
    // the lane cannot be enumerated.
    if matches!(verb, VERB_PUT | VERB_GET | VERB_HAS) && invite_key(key).is_some() {
        return false;
    }
    if verb == VERB_LIST {
        if let Some(acct) = invite_list_account(key) {
            return !a.is_self_sync_owner(acct, peer);
        }
    }
    // Everything below requires the caller to be a member of SOME circle this relay serves. This
    // is the check that was entirely absent on the HTTP transport, and it is what a shared bearer
    // token can never establish: the token says "someone gave me a secret", not "I am Alice".
    let known = a.is_known(peer);
    if !known {
        return true;
    }
    // ENROLL — the second half of the pairing handshake. Being *already served by this relay* is the
    // entire front-door test, and a stranger can never satisfy it: `known` is false for them and we
    // returned deny one line above. The substantive rules (the caller must name itself, may not
    // escalate into a circle it isn't in, and is bounded by per-relay caps) need the request BODY,
    // so they live in `RelayAuth::learn` rather than here.
    if verb == VERB_ENROLL || verb == VERB_ENROLL_RELAYS {
        // Same shape gate for both teaching verbs; ENROLL_RELAYS' substantive rule (the caller must
        // already be in the circle) needs the request body and lives in the handler.
        return !key.starts_with(ENROLL_PREFIX) || key.len() <= ENROLL_PREFIX.len();
    }
    if (verb == VERB_LIST || verb == VERB_AGES || verb == VERB_TOUCH) && is_broad_prefix(key) {
        return true; // a non-relay may not enumerate (or keep-alive) across circles
    }
    // A media scope marker (`haven/media/<ref>.c/<circle>`) is gated like its circle's mailbox: only
    // a member may say "this ref belongs to my circle" (so nobody can widen where someone else's
    // media replicates), and a relay that doesn't serve the circle refuses it — which is how an
    // uploader learns that relay is not a destination for that circle's media.
    if let Some(circle) = key_circle(key) {
        // DM mailboxes (`dm:<a>-<b>[-<c>…]`) are keyed by their PARTICIPANTS' account ids and are never
        // registered via authorize() on a SHARED/default relay whose host isn't a DM participant — so
        // `members.get("dm:…")` is None and every DM op returns ERR forbidden, silently breaking offline
        // DM store-and-forward. Gate DMs on known-membership instead (already established above). DM
        // bodies are E2E-sealed and keys are content-addressed, so a co-member can neither read nor forge
        // another member's DM — only relay it. (Real circle keys keep the exact per-circle check.)
        // Audit F18 tracks narrowing this to the participants via a keyed mailbox prefix.
        if circle.starts_with("dm:") {
            return false;
        }
        let p = peer.to_lowercase();
        return !a.members.get(circle).map(|m| m.contains(&p)).unwrap_or(false);
    }
    // Media refs and device rosters are not per-circle addressable (a ref is an opaque handle that
    // names no circle), so members-of-this-relay is the tightest boundary available here. It is
    // still the difference between "any stranger" and "someone we serve".
    if key.starts_with("haven/media/") || key.starts_with(DEVROSTER_PREFIX) {
        return false;
    }
    // The relay's own interface document (its public HTTP URLs + bearer token + DERP/TURN),
    // written LOCALLY by the relay process at startup — READ-ONLY to anyone we serve. This is how
    // a client that can still dial the relay over iroh learns the CURRENT front door after a
    // restart rotated the free-tunnel URL: without it, a CLI relay's HTTP interface only ever
    // reached clients as a pasted wire string, so every tunnel rotation stranded all media
    // ("Waiting for sender…" while the blob sat on the relay). Members already receive exactly
    // these fields via sealed frame-19 announces, so serving them behind the same members-only
    // floor widens nothing. Remote writes stay denied (fallthrough): only `relay_local_put`
    // from inside the relay process can publish it.
    if key == RELAY_INTERFACE_KEY && matches!(verb, VERB_GET | VERB_HAS) {
        return false;
    }
    // The relay's shared custom-emoji pack (`haven/emoji/index`, `haven/emoji/<id>`,
    // `haven/emoji/<id>.img/<ref>`): READ-ONLY to anyone this relay serves. Only the operator
    // publishes it — the `haven-relay emoji` CLI writes the store on the relay's own disk, so no
    // remote write verb is ever needed — and a client verifies the signed manifest and each image's
    // hash before drawing, so serving it to members widens nothing. LIST/TOUCH/PUT stay denied.
    if key.starts_with(EMOJI_PREFIX) && matches!(verb, VERB_GET | VERB_HAS) {
        return false;
    }
    true // unrecognized key under haven/ → deny
}

/// What a sibling relay's ROLE lets it do with `key` (on top of whatever it may do as a member).
///
/// The mesh is pull-only: a sibling lists (LIST/AGES) and fetches (GET/HAS). Writes, TOUCH and the
/// teaching verbs are never part of replication, so no sibling gets them from its role.
///
/// * A sibling the relay's own configuration named (see `RelayAuth::operator_relays`) replicates
///   the namespaces that name no circle — except the relay's own interface document, its emoji
///   pack and the ENROLL control keys, which are never replicated — plus the mailboxes of the
///   circles it is a sibling for.
/// * A sibling a member TAUGHT replicates only mailbox and media keys of the circles it was taught
///   for, and may list only the namespace roots those live under. Self-sync slots, invites,
///   discovery records and device rosters stay behind their own rules.
fn sibling_may(a: &RelayAuth, peer: &str, verb: u8, key: &str) -> bool {
    if !matches!(verb, VERB_LIST | VERB_AGES | VERB_GET | VERB_HAS) {
        return false;
    }
    if let Some(c) = key_circle(key) {
        return a.is_sibling_for(peer, c);
    }
    if key == RELAY_INTERFACE_KEY
        || key.starts_with("haven/relay/")
        || key.starts_with(EMOJI_PREFIX)
        || key.starts_with(ENROLL_PREFIX)
    {
        return false;
    }
    if a.is_operator_sibling(peer) {
        return true;
    }
    match verb {
        // Listings are filtered per key afterwards (`listing_retain`), so a broad root is safe to
        // answer: only what the sibling may fetch comes back.
        VERB_LIST | VERB_AGES => matches!(
            key,
            "haven" | "haven/" | "haven/mailbox" | "haven/mailbox/" | "haven/media" | "haven/media/"
        ),
        _ => key.starts_with(MEDIA_PREFIX),
    }
}

/// May `peer` see the circle-less `key` in a listing? Mirrors what it could fetch: a taught sibling
/// (or a member asking narrowly) never sees another account's self-sync slots or invites, nor the
/// discovery shelf, the device-roster index, or the relay's own documents.
fn namespace_listable(a: &RelayAuth, peer: &str, key: &str) -> bool {
    if key_circle(key).is_some() || key.starts_with(MEDIA_PREFIX) {
        return true; // judged per circle / per scope in `listing_retain`
    }
    if key == RELAY_INTERFACE_KEY || key.starts_with("haven/relay/") || key.starts_with(EMOJI_PREFIX) {
        return false;
    }
    if let Some(acct) = self_sync_account(key) {
        if a.is_self_sync_owner(acct, peer) {
            return true;
        }
    }
    if let Some((acct, _, _)) = invite_key(key) {
        if a.is_self_sync_owner(acct, peer) {
            return true;
        }
    }
    if key.starts_with(DEVROSTER_PREFIX) && !a.is_sibling(peer) {
        return true; // a member's narrow roster LIST (the gate already confined it)
    }
    a.is_operator_sibling(peer)
}

/// The relay operator's shared custom-emoji pack (see `haven_p2p::emoji`, `haven-relay emoji`).
pub const EMOJI_PREFIX: &str = "haven/emoji/";

/// Reserved key under which a relay publishes its OWN current interface (JSON:
/// `{v, gen, node, urls, token, derp, turn, turnUser, turnPass}`). Written locally by the relay
/// process at startup / front-door change; served read-only to any peer the relay serves.
pub const RELAY_INTERFACE_KEY: &str = "haven/relay/__interface__";

/// Serve one request stream against the on-disk store. Pure ciphertext I/O — the body is
/// stored and returned verbatim, never inspected.
pub(crate) async fn handle_request(
    root: PathBuf,
    peer: String,
    auth: Arc<Mutex<RelayAuth>>,
    mut send: iroh::endpoint::SendStream,
    mut recv: iroh::endpoint::RecvStream,
) -> Result<()> {
    let verb = recv.read_u8().await.ah()?;
    let klen = recv.read_u16().await.ah()? as usize;
    if klen == 0 || klen > MAX_KEY {
        let _ = send.write_all(b"ERR bad key").await;
        let _ = send.finish();
        return Ok(());
    }
    let mut kbuf = vec![0u8; klen];
    recv.read_exact(&mut kbuf).await.ah()?;
    let key = match std::str::from_utf8(&kbuf) {
        Ok(k) => k.to_string(),
        Err(_) => {
            let _ = send.write_all(b"ERR key utf8").await;
            let _ = send.finish();
            return Ok(());
        }
    };

    // Self-sync slots are private to their owning account — only the account's OWN fleet (the
    // account id, or a device in its stored account-signed devroster: device-id-everywhere means
    // the verified peer is a device id) may read/write/list them (audit F3). Without this, any
    // node that learns the relay id could enumerate + fetch another account's device slots.
    // The CANONICAL keys are `haven/self/<acct>/…` and gate inside `blob_forbidden`
    // (self_sync_account) so both transports share one policy; this branch keeps the legacy bare
    // `self/…` namespace on the identical owner-or-roster-device rule. A key in neither namespace
    // belongs to no one and is refused, so a new namespace can't arrive pre-authorized (audit F4).
    let allowed = if let Some(rest) = key.strip_prefix("self/") {
        let acct = rest.split('/').next().unwrap_or("");
        !acct.is_empty() && plock(&auth).is_self_sync_owner(acct, &peer)
    } else if key == SYNC_PREFIX || key.starts_with("haven/") {
        // Circle-membership authorization: only a circle's members (or a sibling relay) may touch
        // its keys (audit F2/F4). `peer` here is the QUIC-verified endpoint id.
        !blob_forbidden(&auth, &peer, verb, &key)
    } else {
        false
    };
    if !allowed {
        let _ = send.write_all(b"ERR forbidden").await;
        let _ = send.finish();
        return Ok(());
    }

    match verb {
        VERB_PUT => {
            let blen = recv.read_u64().await.ah()?;
            // Per-namespace cap, from the key alone: refused before a byte of body is read.
            if blen > max_put_len(&key) {
                let _ = send.write_all(b"ERR too big").await;
                let _ = send.finish();
                return Ok(());
            }
            // Space on a stranger-writable shelf is reserved atomically here and held across the
            // write (undone if the PUT is refused or fails): see `shelf`.
            let mut shelf_hold: Option<shelf::Reservation> = None;
            if self_sync_account(&key).is_some() {
                let (a2, p2) = (auth.clone(), peer.clone());
                let (r2, k2) = (root.clone(), key.clone());
                shelf_hold = tokio::task::spawn_blocking(move || {
                    shelf::self_reserve(&r2, &k2, blen, &|owner| serves_self_account(&a2, owner, &p2))
                })
                .await
                .unwrap_or(None);
                if shelf_hold.is_none() {
                    let _ = send.write_all(b"ERR insufficient storage").await;
                    let _ = send.finish();
                    return Ok(());
                }
            }
            if !put_allowed(&root, blen) {
                // Disk guard: refused before the body is read, so a full disk costs nothing.
                let _ = send.write_all(b"ERR insufficient storage").await;
                let _ = send.finish();
                return Ok(());
            }
            let path = match safe_path(&root, &key) {
                Ok(p) => p,
                Err(_) => {
                    let _ = send.write_all(b"ERR bad key").await;
                    let _ = send.finish();
                    return Ok(());
                }
            };
            // Read the (opaque) body fully, then write atomically via a temp file +
            // rename so a concurrent GET never sees a half-written blob. The buffer is taken from
            // the process-wide body budget first, so many large uploads at once queue rather than
            // exhaust memory.
            let Some(_mem) = acquire_body(&peer, blen).await else {
                let _ = send.write_all(b"ERR busy").await;
                let _ = send.finish();
                return Ok(());
            };
            let mut body = vec![0u8; blen as usize];
            // A total deadline for the whole body (see `body_deadline`): a slow trickle cannot
            // hold the budget indefinitely.
            tokio::time::timeout(body_deadline(blen), recv.read_exact(&mut body))
                .await
                .map_err(|_| anyhow!("body too slow"))?
                .ah()?;

            // A devroster PUT is un-gated by `blob_forbidden` (any signed peer may publish, so a
            // never-seen device can enroll), so the ACCOUNT SIGNATURE — not the write gate — is the
            // trust. Verify it BEFORE renaming over the target, or a stranger clobbers a victim's
            // roster on disk (audit R6). Refuse an unsigned/forged/stale roster; carry the verified
            // devices forward to expand membership after the write.
            let roster = if let Some(acct) = key.strip_prefix(DEVROSTER_PREFIX) {
                match verify_devroster_put(&root, acct, &body) {
                    DevrosterPut::Store { account, devices, .. } | DevrosterPut::AuthOnly { account, devices }
                        if !devroster_room(&auth, &account, &devices) =>
                    {
                        let _ = send.write_all(b"ERR insufficient storage").await;
                        let _ = send.finish();
                        return Ok(());
                    }
                    DevrosterPut::Store { account, devices, revoked } => {
                        Some((account, devices, revoked))
                    }
                    DevrosterPut::AuthOnly { account, devices } => {
                        // Lost the version race: the newer stored roster stays on disk (do NOT
                        // overwrite it), but the body is account-SIGNED, so its device ids genuinely
                        // belong to `account` — add them to the authorization union so a device that
                        // came online after a sibling published a higher-versioned roster can still
                        // be authorized (the chicken-and-egg lockout). Additive only: no revocations
                        // from the stale roster, and ids the newer roster revokes were already
                        // filtered out. Report OK — the PUT was legitimate; the relay simply had a
                        // newer blob to keep.
                        if !devices.is_empty() {
                            record_devroster(&root, &auth, &account, &devices, &[]);
                        }
                        let _ = send.write_all(b"OK").await;
                        let _ = send.finish();
                        return Ok(());
                    }
                    DevrosterPut::Refused => {
                        let _ = send.write_all(b"ERR forbidden").await;
                        let _ = send.finish();
                        return Ok(());
                    }
                }
            } else {
                None
            };

            // Same obligation for discovery records: `blob_forbidden` lets an unknown node PUT one,
            // so the record's SELF-signature is the only trust. Verify (with rollback defense) on
            // THIS transport too — a relay must never be a weaker boundary on iroh than on HTTP.
            if let Some(node) = crate::discovery::discovery_node(&key) {
                if crate::discovery::verify_discovery_put(&root, node, &body).is_none() {
                    let _ = send.write_all(b"ERR forbidden").await;
                    let _ = send.finish();
                    return Ok(());
                }
                let known = plock(&auth).is_known(&peer);
                match shelf::discovery_reserve(&root, &key, known) {
                    Some(r) => shelf_hold = Some(r),
                    None => {
                        let _ = send.write_all(b"ERR insufficient storage").await;
                        let _ = send.finish();
                        return Ok(());
                    }
                }
            }

            // Invite blobs are un-gated the same way (the token path is the capability) and carry
            // the same obligation: verify the structure before storing, on THIS transport too.
            if key.starts_with(INVITE_PREFIX) {
                let now = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_secs())
                    .unwrap_or(0);
                if !verify_invite_put(&key, &body, now) {
                    let _ = send.write_all(b"ERR forbidden").await;
                    let _ = send.finish();
                    return Ok(());
                }
                match shelf::invite_reserve(&root, &key) {
                    Some(r) => shelf_hold = Some(r),
                    None => {
                        let _ = send.write_all(b"ERR insufficient storage").await;
                        let _ = send.finish();
                        return Ok(());
                    }
                }
            }


            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent).ok();
            }
            let tmp = unique_tmp(&path);
            let write_res = write_then_rename(&tmp, &path, &body, must_reach_disk(&key));
            match write_res {
                Ok(()) => {
                    if let Some(hold) = shelf_hold.take() {
                        hold.commit();
                    }
                    let _ = send.write_all(b"OK").await;
                    // Device-roster authorization: expand this account's circle membership to include
                    // its (now-verified) device ids — so a HEADLESS relay (which only knows account
                    // ids from the operator's link) stops ERR-forbidding the account's devices' mailbox
                    // ops. The blob mesh-replicates to siblings; the UNION of every verified PUT is
                    // persisted alongside so a restart re-authorizes the whole fleet, not just this
                    // (partial) last writer (see `record_devroster` / `rehydrate_device_rosters`).
                    if let Some((account, devices, revoked)) = roster {
                        record_devroster(&root, &auth, &account, &devices, &revoked);
                    }
                }
                Err(_) => {
                    let _ = std::fs::remove_file(&tmp);
                    let _ = send.write_all(b"ERR write").await;
                }
            }
            let _ = send.finish();
        }
        VERB_GET => {
            let path = match safe_path(&root, &key) {
                Ok(p) => p,
                Err(_) => {
                    let _ = send.write_all(MISS).await;
                    let _ = send.finish();
                    return Ok(());
                }
            };
            let read_key = key.clone();
            // Streamed from disk in small chunks (as the HTTP path does): many parallel GETs of
            // large blobs cost a small buffer each instead of the whole blob each.
            match tokio::task::spawn_blocking(move || {
                let f = std::fs::File::open(&path)?;
                let m = f.metadata()?;
                if !m.is_file() || m.len() == 0 {
                    return Err(std::io::Error::other("no stored blob")); // see `holds_blob`
                }
                note_media_read(&path, &read_key);
                Ok(f)
            })
            .await
            .unwrap_or_else(|e| Err(std::io::Error::other(e)))
            {
                Ok(f) => {
                    let mut f = tokio::fs::File::from_std(f);
                    let mut buf = vec![0u8; 256 * 1024];
                    loop {
                        match f.read(&mut buf).await {
                            Ok(0) => break,
                            Ok(n) => {
                                if send.write_all(&buf[..n]).await.is_err() {
                                    break;
                                }
                            }
                            Err(_) => break,
                        }
                    }
                }
                Err(_) => {
                    let _ = send.write_all(MISS).await;
                }
            }
            let _ = send.finish();
        }
        VERB_HAS => {
            let ttl = auth.lock().map(|a| a.mailbox_ttl()).unwrap_or(None);
            let exists = match safe_path(&root, &key) {
                // Expired-but-unswept: a MISS, never a revival (see `local_touch`).
                Ok(p) if holds_blob(&p) && mailbox_expired(&root, &key, &p, ttl) => false,
                Ok(p) if holds_blob(&p) => {
                    // A HAS hit is proof the caller still cares about this entry —
                    // refresh its liveness stamp so mailbox GC keeps it. Not a control-plane
                    // entry's: those age on their own clock (see `ControlClass`).
                    if control_class(&key).is_none() {
                        touch_now(&p);
                    }
                    true
                }
                _ => false,
            };
            let _ = send.write_all(if exists { b"HIT" } else { b"MISS" }).await;
            let _ = send.finish();
        }
        VERB_TOUCH => {
            // Body = newline-joined keys to refresh; every key must live under the header
            // prefix (so per-circle membership auth above covers all of them). Reply:
            // "OK" + the keys we do NOT hold (the caller re-PUTs those — refresh = repair).
            let blen = recv.read_u64().await.ah()?;
            if blen > MAX_TOUCH_BODY {
                let _ = send.write_all(b"ERR too big").await;
                let _ = send.finish();
                return Ok(());
            }
            let mut body = vec![0u8; blen as usize];
            recv.read_exact(&mut body).await.ah()?;
            // Confine to the authorized prefix as a DIRECTORY ("fam" must not match "famX").
            let want = if key.ends_with('/') { key.clone() } else { format!("{key}/") };
            let keys: Vec<String> = String::from_utf8_lossy(&body)
                .lines()
                .filter(|k| k.starts_with(&want))
                .map(|k| k.to_string())
                .collect();
            let ttl = auth.lock().map(|a| a.mailbox_ttl()).unwrap_or(None);
            // A file open + mtime write per key: blocking work, off the async workers.
            let misses = tokio::task::spawn_blocking(move || local_touch(&root, &keys, ttl)).await.unwrap_or_default();
            let mut reply = String::from("OK");
            for m in &misses {
                reply.push('\n');
                reply.push_str(m);
            }
            let _ = send.write_all(reply.as_bytes()).await;
            let _ = send.finish();
        }
        VERB_LIST => {
            // `key` is treated as a prefix directory under the store root. The walk is
            // filesystem work: off the async workers (`spawn_blocking`), so a big listing never
            // stalls every other stream this relay is serving.
            let body = tokio::task::spawn_blocking(move || {
                let mut keys = Vec::new();
                if let Ok(base) = safe_path(&root, &key) {
                    collect_keys(&root, &base, &mut keys);
                }
                {
                    let a = plock(&auth);
                    listing_retain(&root, &a, &peer, &mut keys, |k| k.as_str());
                }
                keys.sort();
                keys.join("\n")
            })
            .await
            .unwrap_or_default();
            let _ = send.write_all(body.as_bytes()).await;
            let _ = send.finish();
        }
        VERB_AGES => {
            // LIST with idle ages: "<age-secs> <key>" per line — the age-preserving mesh
            // sync inventory. Same auth shape as LIST (checked above). A bad prefix yields
            // an empty reply — local_list's fall-back-to-root would enumerate self/ slots.
            let body = tokio::task::spawn_blocking(move || {
                let mut pairs =
                    if safe_path(&root, &key).is_ok() { local_list_ages(&root, &key) } else { Vec::new() };
                {
                    let a = plock(&auth);
                    listing_retain(&root, &a, &peer, &mut pairs, |(k, _)| k.as_str());
                }
                pairs.sort();
                pairs.into_iter().map(|(k, age)| format!("{age} {k}")).collect::<Vec<_>>().join("\n")
            })
            .await
            .unwrap_or_default();
            let _ = send.write_all(body.as_bytes()).await;
            let _ = send.finish();
        }
        VERB_ENROLL => {
            // Body = newline-joined member node hexes for `haven/enroll/<circle>`. Nothing is
            // written to the store: this only widens the in-memory policy and appends to the
            // learned-grants file, so a relay's disk can't be filled through this verb.
            let blen = recv.read_u64().await.ah()?;
            if blen > MAX_ENROLL_BODY {
                let _ = send.write_all(b"ERR too big").await;
                let _ = send.finish();
                return Ok(());
            }
            let mut body = vec![0u8; blen as usize];
            recv.read_exact(&mut body).await.ah()?;
            let circle = key.strip_prefix(ENROLL_PREFIX).unwrap_or("").to_string();
            let mut members: Vec<String> = String::from_utf8_lossy(&body)
                .lines()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            // `!replace` first: the circle's CREATOR stating the whole member set (a removal).
            // A relay predating it reads the marker as a malformed id and refuses the whole
            // request, so an old relay simply keeps its current set.
            if members.first().map(|m| m == ENROLL_REPLACE_MARKER).unwrap_or(false) {
                members.remove(0);
                let replaced = plock(&auth).replace_members(&circle, &peer, &members);
                match replaced {
                    Some((set, revoked)) => {
                        save_learned_grant_with(&root, &circle, &set, Some(&revoked));
                        let _ = send.write_all(b"OK").await;
                    }
                    None => {
                        let _ = send.write_all(b"ERR forbidden").await;
                    }
                }
                let _ = send.finish();
                return Ok(());
            }
            // `learn` holds the authorization rule and returns the circle's resulting member set
            // only when it accepted. Persist EXACTLY what it accepted — never the raw request —
            // so the file can only ever contain grants that passed the gate.
            let learned = plock(&auth).learn(&circle, &peer, &members);
            match learned {
                Some(set) => {
                    save_learned_grant(&root, &circle, &set);
                    let _ = send.write_all(b"OK").await;
                }
                None => {
                    let _ = send.write_all(b"ERR forbidden").await;
                }
            }
            let _ = send.finish();
        }
        VERB_ENROLL_RELAYS => {
            // Body = newline-joined relay node hexes. Like ENROLL, nothing is stored: this only
            // records who else serves the circle so the mesh loop can pull from them.
            let blen = recv.read_u64().await.ah()?;
            if blen > MAX_ENROLL_BODY {
                let _ = send.write_all(b"ERR too big").await;
                let _ = send.finish();
                return Ok(());
            }
            let mut body = vec![0u8; blen as usize];
            recv.read_exact(&mut body).await.ah()?;
            let circle = key.strip_prefix(ENROLL_PREFIX).unwrap_or("").to_string();
            let relays: Vec<String> = String::from_utf8_lossy(&body)
                .lines()
                .map(|s| s.trim().to_lowercase())
                .filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
                .take(MAX_ENROLL_MEMBERS)
                .collect();
            // Same trust rule as ENROLL: only someone ALREADY inside the circle may teach us about
            // it. Without this any stranger who learned our node id could point our mesh loop at
            // arbitrary hosts and make us dial them on a timer.
            let ok = !circle.is_empty()
                && !relays.is_empty()
                && plock(&auth).is_member_of(&circle, &peer);
            if ok {
                save_learned_siblings(&root, Some(&circle), &relays);
                // Only what the circle's allowance admitted is taught on (see `save_learned_siblings`).
                let kept: std::collections::HashSet<String> = load_learned_siblings(&root)
                    .into_iter()
                    .find(|(c, _)| *c == circle)
                    .map(|(_, rs)| rs.into_iter().collect())
                    .unwrap_or_default();
                let relays: Vec<String> = relays.into_iter().filter(|r| kept.contains(r)).collect();
                save_sibling_teacher(&root, &circle, &relays, &peer);
                // Records the siblings (and who vouched for them), lifts their dial cooldown and —
                // for a sibling new to this circle — pulls from it NOW (the mesh loop wakes).
                plock(&auth).teach_siblings(&circle, &relays, &peer);
                let _ = send.write_all(b"OK").await;
            } else {
                let _ = send.write_all(b"ERR forbidden").await;
            }
            let _ = send.finish();
        }
        _ => {
            let _ = send.write_all(b"ERR verb").await;
            let _ = send.finish();
        }
    }
    Ok(())
}

/// Recursively collect store-relative key strings under `dir` (best-effort). Served from the
/// per-store directory cache ([`crate::dircache`]): one `stat` per directory, not per file.
fn collect_keys(root: &Path, dir: &Path, out: &mut Vec<String>) {
    walk_keys(root, dir, &mut |key, _| out.push(key));
}

/// Visit every stored key under `dir` as `(wire key, on-disk path)`. Each on-disk component is
/// decoded back to its wire form (see [`encode_comp`]); `.part` temp files are skipped.
fn walk_keys(root: &Path, dir: &Path, f: &mut dyn FnMut(String, PathBuf)) {
    let mut last_dir: Option<PathBuf> = None;
    let mut prefix = String::new();
    crate::dircache::walk(root, dir, &mut |d, name| {
        if last_dir.as_deref() != Some(d) {
            prefix = key_prefix_of(root, d);
            last_dir = Some(d.to_path_buf());
        }
        f(format!("{prefix}{}", decode_comp(name)), d.join(name));
    });
}

/// The wire-key prefix (`a/b/`) of an on-disk directory under `root` (empty for `root` itself).
fn key_prefix_of(root: &Path, dir: &Path) -> String {
    let Ok(rel) = dir.strip_prefix(root) else { return String::new() };
    let mut prefix = rel
        .components()
        .map(|c| decode_comp(&c.as_os_str().to_string_lossy()))
        .collect::<Vec<_>>()
        .join("/");
    if !prefix.is_empty() {
        prefix.push('/');
    }
    prefix
}

// --- client side ---------------------------------------------------------------------

/// A consumer-side client for a remote [`BlobServer`], reachable by the volunteer's node
/// id over iroh (discovery resolves it; same NAT-traversal as everything else).
pub struct BlobClient {
    endpoint: Endpoint,
    dest: EndpointAddr,
    /// ONE warm QUIC connection to `dest`, reused across every get/put/list. Without this, `conn()`
    /// re-dialed a fresh connection on EVERY call — a 297 MB chunked video is 1 manifest + 36 chunk gets =
    /// 37 cold dials to the relay, ×N videos = hundreds of connections, each spinning up iroh's connect +
    /// (failing) hole-punch machinery. That connection storm is what made cross-NAT media sync collapse
    /// under load (early fetches succeed, later ones TimedOut). Reuse keeps it to one connection per relay.
    conn: Arc<tokio::sync::Mutex<Option<Connection>>>,
    /// Whether WE bound `endpoint` (cold `connect_addr`) or borrowed a long-lived one
    /// (`over_endpoint`). `close()` must never shut down a borrowed endpoint — closing the
    /// node's shared messaging endpoint kills the whole transport.
    owns_endpoint: bool,
    /// When the last dial to `dest` failed, so a sick peer costs ONE dial per cooldown instead of one
    /// per operation. `conn()` re-dials whenever the cached connection has a close reason, and with a
    /// peer that is timing out that means every op starts a fresh dial: a field trace caught 1,320
    /// `haven/blob/1` connects in five minutes (~4-5/sec) plus 943 DNS lookups, each spinning up
    /// hole-punch machinery. That is why the phone ran hot. Failing fast during the cooldown also
    /// stops a doomed op from occupying its caller for the full 12s dial timeout.
    last_dial_fail: Arc<std::sync::Mutex<Option<std::time::Instant>>>,
    /// Consecutive dial failures to `dest` (reset on success). Drives escalating cooldown so a
    /// permanently-dead relay id doesn't re-enter path discovery every mailbox poll.
    dial_fails: Arc<std::sync::atomic::AtomicU32>,
    /// Circles we have already tried to ENROLL with this relay, so a relay that refuses (or an OLD
    /// relay that answers `ERR verb`) costs one extra round trip per circle per process — not one on
    /// every mailbox op forever.
    enrolled: Arc<std::sync::Mutex<HashSet<String>>>,
}

/// Base cooldown after a blob dial failure. Escalates with `dial_fails` (see `blob_dial_cooldown`).
/// Was 5s — short enough that a 20–45s mailbox poll re-armed doomed dials continuously.
const DIAL_COOLDOWN_BASE: std::time::Duration = std::time::Duration::from_secs(60);
const DIAL_COOLDOWN_CAP: std::time::Duration = std::time::Duration::from_secs(900);

fn blob_dial_cooldown(fails: u32) -> std::time::Duration {
    let f = fails.max(1);
    let secs = (DIAL_COOLDOWN_BASE.as_secs() << (f.min(5) - 1)).min(DIAL_COOLDOWN_CAP.as_secs());
    std::time::Duration::from_secs(secs)
}

impl BlobClient {
    /// Connect by the volunteer's hex node id (discovery resolves a live address).
    pub async fn connect(secret: [u8; 32], volunteer_node_hex: &str) -> Result<Self> {
        let dest = EndpointAddr::new(parse_node_id(volunteer_node_hex)?);
        Self::connect_addr(secret, dest).await
    }

    /// Connect to an explicit address (loopback for same-machine tests, or a resolved
    /// discovery address).
    pub async fn connect_addr(secret: [u8; 32], dest: EndpointAddr) -> Result<Self> {
        let endpoint = crate::haven_endpoint_builder()
            .secret_key(SecretKey::from_bytes(&secret))
            .alpns(vec![])
            .bind()
            .await
            .ah()?;
        // NEVER dial our OWN id. The relay client connects under our ACCOUNT identity (`secret`), so a
        // relay-list entry equal to our account id (e.g. left over from the pre-device-seed transport, when
        // the relay WAS the account id) would be the account dialing itself → the iroh path-discovery leak.
        if endpoint.id() == dest.id {
            anyhow::bail!("refusing to dial our own node id (blob self-connect guard)");
        }
        Ok(Self {
            endpoint,
            dest,
            conn: Arc::new(tokio::sync::Mutex::new(None)),
            owns_endpoint: true,
            last_dial_fail: Arc::new(std::sync::Mutex::new(None)),
            dial_fails: Arc::new(std::sync::atomic::AtomicU32::new(0)),
            enrolled: Arc::new(std::sync::Mutex::new(HashSet::new())),
        })
    }

    /// Reuse an EXISTING, warm endpoint (the messaging node's) instead of binding a fresh one. The
    /// fresh-per-connection endpoint (`connect_addr`) had to cold-start its OWN DERP relay handshake +
    /// discovery on every fetch, so a cross-network relay GET timed out (30s) even though the long-lived
    /// messaging endpoint on the SAME node was already DERP-connected ("Connected · Relay"). Dialing the
    /// blob ALPN over that warm endpoint uses the established DERP path, so media fetches actually complete.
    pub fn over_endpoint(endpoint: Endpoint, dest: EndpointAddr) -> Result<Self> {
        if endpoint.id() == dest.id {
            anyhow::bail!("refusing to dial our own node id (blob self-connect guard)");
        }
        Ok(Self {
            endpoint,
            dest,
            conn: Arc::new(tokio::sync::Mutex::new(None)),
            owns_endpoint: false,
            last_dial_fail: Arc::new(std::sync::Mutex::new(None)),
            dial_fails: Arc::new(std::sync::atomic::AtomicU32::new(0)),
            enrolled: Arc::new(std::sync::Mutex::new(HashSet::new())),
        })
    }

    /// Drop (and close) the cached connection after a failed op. On an ASYMMETRICALLY dead path
    /// — inbound keep-alives still arrive, our outbound goes into a void — `close_reason()` stays
    /// `None` forever, so the reuse check in `conn()` keeps handing every retry the same doomed
    /// connection and every op burns its full timeout. Evicting on failure makes the next op
    /// re-dial (the dial-cooldown machinery still rate-limits a truly dead relay). App-level
    /// refusals (Forbidden) skip this: the connection demonstrably works.
    async fn evict_conn_after_failure(&self) {
        let mut guard = self.conn.lock().await;
        if let Some(c) = guard.take() {
            c.close(0u32.into(), b"op-failed");
        }
    }

    /// Return the ONE warm connection to `dest`, reusing it if still open, else dialing (and caching) a
    /// fresh one. Reusing avoids a cold dial per get/put — the connection storm that broke cross-NAT media.
    async fn conn(&self) -> Result<Connection> {
        let mut guard = self.conn.lock().await;
        if let Some(c) = guard.as_ref() {
            if c.close_reason().is_none() {
                return Ok(c.clone());
            }
        }
        // Escalating cooldown after failures — see `dial_fails` / `blob_dial_cooldown`.
        let fails = self.dial_fails.load(std::sync::atomic::Ordering::Relaxed);
        if fails > 0 {
            if let Ok(g) = self.last_dial_fail.lock() {
                if let Some(t) = *g {
                    if t.elapsed() < blob_dial_cooldown(fails) {
                        bail!("relay dial in cooldown");
                    }
                }
            }
        }
        let dialed = tokio::time::timeout(DIAL_TIMEOUT, self.endpoint.connect(self.dest.clone(), BLOB_ALPN))
            .await
            .map_err(|_| anyhow!("relay dial timed out"))
            .and_then(|r| r.ah());
        match dialed {
            Ok(c) => {
                if let Ok(mut g) = self.last_dial_fail.lock() { *g = None; }
                self.dial_fails.store(0, std::sync::atomic::Ordering::Relaxed);
                *guard = Some(c.clone());
                Ok(c)
            }
            Err(e) => {
                if let Ok(mut g) = self.last_dial_fail.lock() { *g = Some(std::time::Instant::now()); }
                let _ = self.dial_fails.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                Err(e)
            }
        }
    }

    /// Forget earlier dial failures to `dest`, so the next op dials at once. For callers holding
    /// FRESH evidence the peer is reachable (it was just taught to us, or it just connected to us);
    /// the escalating cooldown exists for peers with no such evidence.
    pub fn reset_dial_backoff(&self) {
        self.dial_fails.store(0, std::sync::atomic::Ordering::Relaxed);
        if let Ok(mut g) = self.last_dial_fail.lock() {
            *g = None;
        }
    }

    /// Our own node id as hex — what an ENROLL must name (the self-inclusion rule).
    pub fn my_node_hex(&self) -> String {
        hex(self.endpoint.id().as_bytes())
    }

    /// Teach this relay a circle + members — the client half of the pairing handshake. The relay
    /// applies [`RelayAuth::learn`]'s rule: we must already be one of its members, we must name
    /// OURSELVES in `members`, and we may only extend a circle we are already in.
    ///
    /// Failure is informational, never fatal. An OLDER relay has no ENROLL verb and answers
    /// `ERR verb` — that is exactly the "new client, old relay" degrade path, and the caller simply
    /// keeps using whatever the relay's link already authorized, as it did before this verb existed.
    /// Tell a relay who ELSE serves `circle`, so it can mesh-replicate with them. Best-effort:
    /// an older relay has no such verb and answers `ERR verb`, which is not an error worth
    /// surfacing — it simply keeps meshing with whatever its operator configured.
    pub async fn enroll_relays(&self, circle: &str, relays: &[String]) -> Result<()> {
        let key = format!("{ENROLL_PREFIX}{circle}");
        let body = relays.join("\n");
        if body.is_empty() || body.len() as u64 > MAX_ENROLL_BODY {
            bail!("relay list empty or too large");
        }
        with_timeout("enroll_relays", async {
            let conn = self.conn().await?;
            let (mut send, mut recv) = conn.open_bi().await.ah()?;
            write_header(&mut send, VERB_ENROLL_RELAYS, &key).await?;
            send.write_u64(body.len() as u64).await.ah()?;
            send.write_all(body.as_bytes()).await.ah()?;
            send.finish().ah()?;
            let reply = recv.read_to_end(64).await.ah()?;
            if reply == b"OK" {
                Ok(())
            } else {
                bail!("relay refused sibling list: {}", String::from_utf8_lossy(&reply))
            }
        })
        .await
    }

    pub async fn enroll(&self, circle: &str, members: &[String]) -> Result<()> {
        let key = format!("{ENROLL_PREFIX}{circle}");
        let body = members.join("\n");
        if body.len() as u64 > MAX_ENROLL_BODY {
            bail!("enroll member list too large");
        }
        with_timeout("enroll", async {
            let conn = self.conn().await?;
            let (mut send, mut recv) = conn.open_bi().await.ah()?;
            write_header(&mut send, VERB_ENROLL, &key).await?;
            send.write_u64(body.len() as u64).await.ah()?;
            send.write_all(body.as_bytes()).await.ah()?;
            send.finish().ah()?;
            let reply = recv.read_to_end(64).await.ah()?;
            if reply == b"OK" {
                Ok(())
            } else {
                bail!("enroll refused: {}", String::from_utf8_lossy(&reply))
            }
        })
        .await
    }

    /// The circle's CREATOR tells the relay the circle's whole member set, so members it removed
    /// lose access here (see `RelayAuth::replace_members`). `members` must include our own id.
    pub async fn enroll_replace(&self, circle: &str, members: &[String]) -> Result<()> {
        let mut body: Vec<String> = Vec::with_capacity(members.len() + 1);
        body.push(ENROLL_REPLACE_MARKER.to_string());
        body.extend(members.iter().cloned());
        self.enroll(circle, &body).await
    }

    /// A mailbox op was refused. Before giving up, teach the relay this key's circle (naming only
    /// OURSELVES, which is all a transport-layer client can honestly assert) and report whether it
    /// is worth retrying.
    ///
    /// This is the self-healing path for the frozen-relay incident: a relay learned its circles once,
    /// from the operator's link, so every circle created afterwards — above all the `dm:` circles,
    /// which are minted the first time two people message — was refused forever and had NO
    /// store-and-forward. A DM then only arrived if both devices were online at the same moment.
    ///
    /// At most one attempt per circle per process (see `enrolled`), so an old relay that answers
    /// `ERR verb`, or one that legitimately refuses, costs one round trip rather than one per op.
    async fn recover_forbidden(&self, key: &str) -> bool {
        let Some(circle) = mailbox_circle(key) else { return false };
        let circle = circle.to_string();
        {
            let mut seen = match self.enrolled.lock() {
                Ok(g) => g,
                Err(_) => return false,
            };
            if !seen.insert(circle.clone()) {
                return false;
            }
        }
        let me = self.my_node_hex();
        self.enroll(&circle, std::slice::from_ref(&me)).await.is_ok()
    }

    /// Store a (sealed) blob at `key`. The relay stores it verbatim.
    ///
    /// If the relay refuses because it has never heard of this key's circle, teach it (ENROLL) and
    /// retry ONCE — see [`Self::recover_forbidden`]. That retry is the whole point of the pairing
    /// handshake: before it, a circle minted after the operator pasted their link was `ERR forbidden`
    /// forever and had no store-and-forward at all.
    pub async fn put(&self, key: &str, body: &[u8]) -> Result<()> {
        if body.len() as u64 > MAX_BLOB {
            bail!("blob too large");
        }
        let out = match self.put_once(key, body).await {
            Err(e) if is_forbidden(&e) && self.recover_forbidden(key).await => {
                self.put_once(key, body).await
            }
            other => other,
        };
        if let Err(e) = &out {
            if !is_forbidden(e) {
                self.evict_conn_after_failure().await;
            }
        }
        out
    }

    async fn put_once(&self, key: &str, body: &[u8]) -> Result<()> {
        let (conn, mut send, mut recv) = with_timeout("put", async {
            let conn = self.conn().await?;
            let (mut send, recv) = conn.open_bi().await.ah()?;
            write_header(&mut send, VERB_PUT, key).await?;
            send.write_u64(body.len() as u64).await.ah()?;
            Ok((conn, send, recv))
        })
        .await?;
        with_upload_progress(&conn, body.len() as u64, async {
            send.write_all(body).await.ah()?;
            send.finish().ah()?;
            let reply = recv.read_to_end(64).await.ah()?;
            if reply == b"OK" {
                Ok(())
            } else {
                bail!("put failed: {}", String::from_utf8_lossy(&reply))
            }
        })
        .await
    }

    /// Fetch the (sealed) blob at `key`, or `None` if the relay doesn't have it.
    pub async fn get(&self, key: &str) -> Result<Option<Vec<u8>>> {
        let out = async {
            let mut recv = with_timeout("get", async {
                let conn = self.conn().await?;
                let (mut send, recv) = conn.open_bi().await.ah()?;
                write_header(&mut send, VERB_GET, key).await?;
                send.write_u64(0).await.ah()?;
                send.finish().ah()?;
                Ok(recv)
            })
            .await?;
            let bytes = read_while_moving(&mut recv).await?;
            if bytes == MISS {
                Ok(None)
            } else if bytes == b"ERR forbidden" {
                // The server's refusal, not a blob. Returned as `Some(bytes)` this was handed to the
                // caller as 13 bytes of "sealed" content — and a mesh pull would have STORED it as
                // the blob. An error is what every other verb already reports.
                Err(anyhow!("ERR forbidden"))
            } else {
                Ok(Some(bytes))
            }
        }
        .await;
        if let Err(e) = &out {
            if !is_forbidden(e) {
                self.evict_conn_after_failure().await;
            }
        }
        out
    }

    /// Existence check for `key`.
    pub async fn has(&self, key: &str) -> Result<bool> {
        with_timeout("has", async {
            let conn = self.conn().await?;
            let (mut send, mut recv) = conn.open_bi().await.ah()?;
            write_header(&mut send, VERB_HAS, key).await?;
            send.write_u64(0).await.ah()?;
            send.finish().ah()?;
            let reply = recv.read_to_end(16).await.ah()?;
            Ok(reply == b"HIT")
        })
        .await
    }

    /// Refresh the liveness of `keys` (all under `prefix`, a single circle's mailbox path)
    /// so mailbox GC keeps them; returns the keys the relay does NOT hold — the caller
    /// re-PUTs those (refresh doubles as repair). One request for the whole batch.
    ///
    /// Split into requests the relay accepts ([`touch_batches`]): one body used to carry every
    /// key, and a circle past ~2,500 keys bailed with "touch batch too large" — so the keep-alive
    /// of exactly the busiest circles never reached any remote relay, whose copies then aged out
    /// while the in-app relay (touched locally, no cap) kept its own fresh.
    pub async fn touch(&self, prefix: &str, keys: &[String]) -> Result<Vec<String>> {
        let mut misses = Vec::new();
        for batch in touch_batches(keys) {
            let m = match self.touch_once(prefix, batch).await {
                Err(e) if is_forbidden(&e) && self.recover_forbidden(prefix).await => {
                    self.touch_once(prefix, batch).await
                }
                other => other,
            }?;
            misses.extend(m);
        }
        Ok(misses)
    }

    async fn touch_once(&self, prefix: &str, keys: &[String]) -> Result<Vec<String>> {
        let body = keys.join("\n");
        if body.len() as u64 > MAX_TOUCH_BODY {
            bail!("touch batch too large");
        }
        with_timeout("touch", async {
            let conn = self.conn().await?;
            let (mut send, mut recv) = conn.open_bi().await.ah()?;
            write_header(&mut send, VERB_TOUCH, prefix).await?;
            send.write_u64(body.len() as u64).await.ah()?;
            send.write_all(body.as_bytes()).await.ah()?;
            send.finish().ah()?;
            let reply = recv.read_to_end(MAX_TOUCH_BODY as usize + 16).await.ah()?;
            let text = String::from_utf8_lossy(&reply);
            let mut lines = text.lines();
            match lines.next() {
                Some("OK") => Ok(lines.map(|s| s.to_string()).collect()),
                other => bail!("touch failed: {}", other.unwrap_or("empty reply")),
            }
        })
        .await
    }

    /// Keys under `prefix` with idle ages ("seconds since last write/touch") — the
    /// age-preserving mesh-sync inventory. Errors against a pre-GC relay that doesn't
    /// speak AGES; callers fall back to [`Self::list`] (age 0 = fresh).
    pub async fn list_ages(&self, prefix: &str) -> Result<Vec<(String, u64)>> {
        with_timeout("ages", async {
            let conn = self.conn().await?;
            let (mut send, mut recv) = conn.open_bi().await.ah()?;
            write_header(&mut send, VERB_AGES, prefix).await?;
            send.write_u64(0).await.ah()?;
            send.finish().ah()?;
            let bytes = recv.read_to_end(MAX_BLOB as usize).await.ah()?;
            let text = String::from_utf8_lossy(&bytes);
            if text.starts_with("ERR") {
                bail!("ages failed: {text}");
            }
            let mut out = Vec::new();
            for line in text.lines() {
                let Some((age, key)) = line.split_once(' ') else { bail!("bad ages line") };
                out.push((key.to_string(), age.parse::<u64>().map_err(|_| anyhow!("bad age"))?));
            }
            Ok(out)
        })
        .await
    }

    /// List stored keys under `prefix` (e.g. a circle's mailbox path). Used to poll the
    /// mailbox for new sealed posts.
    pub async fn list(&self, prefix: &str) -> Result<Vec<String>> {
        match self.list_once(prefix).await {
            Err(e) if is_forbidden(&e) && self.recover_forbidden(prefix).await => {
                self.list_once(prefix).await
            }
            other => other,
        }
    }

    async fn list_once(&self, prefix: &str) -> Result<Vec<String>> {
        with_timeout("list", async {
            let conn = self.conn().await?;
            let (mut send, mut recv) = conn.open_bi().await.ah()?;
            write_header(&mut send, VERB_LIST, prefix).await?;
            send.write_u64(0).await.ah()?;
            send.finish().ah()?;
            let bytes = recv.read_to_end(MAX_BLOB as usize).await.ah()?;
            if bytes.is_empty() {
                return Ok(Vec::new());
            }
            let text = String::from_utf8_lossy(&bytes);
            // An error reply is NOT a key list. Before this check `list` handed the caller
            // `["ERR forbidden"]` as though the relay held a blob by that name, which is how a
            // refusal could look like an empty-but-healthy mailbox instead of a policy problem.
            // Store keys always begin with the `haven/` (or `self/`) namespace, so no real listing
            // can collide with this.
            if text.starts_with("ERR ") {
                bail!("list failed: {}", text.lines().next().unwrap_or("ERR"));
            }
            Ok(text.lines().map(|s| s.to_string()).collect())
        })
        .await
    }

    pub async fn close(self) {
        if let Some(c) = self.conn.lock().await.take() {
            c.close(0u32.into(), b"done");
        }
        // Only shut down an endpoint WE bound. A borrowed (shared messaging) endpoint must
        // keep running — closing it would kill the node's whole transport.
        if self.owns_endpoint {
            self.endpoint.close().await;
        }
    }
}

/// Did the relay refuse this op on policy grounds (rather than fail on transport)? Only a policy
/// refusal is worth answering with an ENROLL — a timeout or a dead connection must not be turned
/// into a retry storm.
/// Split TOUCH keys into consecutive batches whose newline-joined body fits [`MAX_TOUCH_BODY`].
/// Always at least one batch (an empty TOUCH is still one request, as before).
pub(crate) fn touch_batches(keys: &[String]) -> Vec<&[String]> {
    let mut out = Vec::new();
    let (mut start, mut size) = (0usize, 0u64);
    for (i, k) in keys.iter().enumerate() {
        let add = k.len() as u64 + u64::from(i > start); // + the joining newline
        if i > start && size + add > MAX_TOUCH_BODY {
            out.push(&keys[start..i]);
            start = i;
            size = k.len() as u64;
        } else {
            size += add;
        }
    }
    out.push(&keys[start..]);
    out
}

fn is_forbidden(e: &anyhow::Error) -> bool {
    e.to_string().contains("ERR forbidden")
}

async fn write_header(send: &mut iroh::endpoint::SendStream, verb: u8, key: &str) -> Result<()> {
    if key.is_empty() || key.len() > MAX_KEY {
        bail!("bad key length");
    }
    send.write_u8(verb).await.ah()?;
    send.write_u16(key.len() as u16).await.ah()?;
    send.write_all(key.as_bytes()).await.ah()?;
    Ok(())
}

/// Parse a 64-hex node id into an iroh `EndpointId`.
pub fn parse_node_id(hex: &str) -> Result<EndpointId> {
    let h = hex.trim();
    if h.len() != 64 {
        bail!("volunteer node id must be 64 hex chars");
    }
    let mut id = [0u8; 32];
    for i in 0..32 {
        id[i] = u8::from_str_radix(&h[i * 2..i * 2 + 2], 16).map_err(|_| anyhow!("bad hex"))?;
    }
    EndpointId::from_bytes(&id).ah()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn safe_path_confines_to_root() {
        let root = Path::new("/store");
        assert!(safe_path(root, "mailbox/fam/abc123").is_ok());
        assert!(safe_path(root, "../etc/passwd").is_err());
        assert!(safe_path(root, "/etc/passwd").is_err());
        assert!(safe_path(root, "a/../../b").is_err());
        assert!(safe_path(root, "").is_err());
        assert!(safe_path(root, "ok").is_ok());
        let resolved = safe_path(root, "mailbox/fam/abc123").unwrap();
        assert!(resolved.starts_with(root));
    }

    #[test]
    fn dm_circle_keys_store_and_list() {
        // DM circle ids contain a colon ("dm:<a>-<b>") — previously REJECTED by safe_path, which
        // silently made every DM mailbox key unstorable on every relay. Keys keep the colon on the
        // wire; the disk mapping escapes it (Windows-safe).
        let root = Path::new("/store");
        let p = safe_path(root, "haven/mailbox/dm:aaa-bbb/hash1").unwrap();
        assert!(p.to_string_lossy().contains("dm%3Aaaa-bbb"));
        assert!(!p.to_string_lossy().contains(':'));
        // Round-trip through a real store: put under a dm key, list it back with the colon intact.
        let dir = std::env::temp_dir().join(format!("haven-dmkey-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        local_put(&dir, "haven/mailbox/dm:aaa-bbb/hash1", b"sealed").unwrap();
        let keys = local_list(&dir, "haven/mailbox/dm:aaa-bbb/");
        assert_eq!(keys, vec!["haven/mailbox/dm:aaa-bbb/hash1".to_string()]);
        // A trailing-slash LIST prefix must also work for ordinary circles.
        local_put(&dir, "haven/mailbox/fam/hash2", b"sealed").unwrap();
        assert_eq!(local_list(&dir, "haven/mailbox/fam/"), vec!["haven/mailbox/fam/hash2".to_string()]);
        // Escape round-trip sanity.
        assert_eq!(decode_comp(&encode_comp("dm:a%3Ab")), "dm:a%3Ab");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn keys_to_pull_skips_local_unsafe_and_expired() {
        let dir = std::env::temp_dir().join(format!("haven-sync-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("haven/mailbox/fam")).unwrap();
        // We already hold this one.
        std::fs::write(dir.join("haven/mailbox/fam/have"), b"x").unwrap();

        let ttl = MAILBOX_TTL.as_secs();
        let peer: Vec<(String, u64)> = vec![
            ("haven/mailbox/fam/have".to_string(), 0),    // already local → skip
            ("haven/mailbox/fam/missing".to_string(), 0), // we lack it → pull
            ("haven/media/blob1".to_string(), 0),         // we lack it → pull
            ("../etc/passwd".to_string(), 0),             // path traversal → never
            ("/abs/evil".to_string(), 0),                 // absolute → never
            // Mailbox entry already past the GC TTL on the peer → dying/deleted everywhere
            // else; pulling it would RESURRECT it. Never pull.
            ("haven/mailbox/fam/expired".to_string(), ttl + 5),
            // Media has no TTL by DEFAULT → an old age never blocks replication.
            ("haven/media/ancient".to_string(), ttl + 5),
        ];
        let want = keys_to_pull(&dir, &peer, &Retention::default(), &|_| true);
        assert_eq!(
            want,
            vec![
                ("haven/mailbox/fam/missing".to_string(), 0),
                ("haven/media/blob1".to_string(), 0),
                ("haven/media/ancient".to_string(), ttl + 5),
            ]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn touch_refreshes_ages_and_reports_misses() {
        let dir = std::env::temp_dir().join(format!("haven-touch-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        local_put(&dir, "haven/mailbox/fam/live", b"sealed").unwrap();
        let path = safe_path(&dir, "haven/mailbox/fam/live").unwrap();
        backdate(&path, 10 * 24 * 3600);
        assert!(idle_age_secs(&path) > 9 * 24 * 3600, "backdate applies");
        // local_list_ages reports the idle age alongside the key.
        let ages = local_list_ages(&dir, "haven/mailbox/fam/");
        assert_eq!(ages.len(), 1);
        assert!(ages[0].0 == "haven/mailbox/fam/live" && ages[0].1 > 9 * 24 * 3600);
        // TOUCH refreshes what exists, reports what doesn't, ignores unsafe keys.
        let misses = local_touch(
            &dir,
            &[
                "haven/mailbox/fam/live".to_string(),
                "haven/mailbox/fam/gone".to_string(),
                "../etc/passwd".to_string(),
            ],
            None,
        );
        assert_eq!(misses, vec!["haven/mailbox/fam/gone".to_string()]);
        assert!(idle_age_secs(&path) < 60, "touch resets the liveness clock");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn disk_guard_limits_are_per_store_and_stale_parts_are_swept_everywhere() {
        let a = std::env::temp_dir().join(format!("dg-a-{}", std::process::id()));
        let b = std::env::temp_dir().join(format!("dg-b-{}", std::process::id()));
        assert!(put_allowed(&a, u64::MAX) && !under_disk_pressure(&a));
        set_put_limit(&a, Some(100));
        assert!(put_allowed(&a, 100) && !put_allowed(&a, 101) && under_disk_pressure(&a));
        assert!(put_allowed(&b, u64::MAX), "another store is unaffected");
        set_put_limit(&a, None);
        assert!(put_allowed(&a, u64::MAX) && !under_disk_pressure(&a));

        // Stale `.part` temps anywhere in the store go; fresh ones and real blobs stay.
        let dir = std::env::temp_dir().join(format!("parts-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let media = dir.join("haven/media");
        std::fs::create_dir_all(&media).unwrap();
        std::fs::write(media.join("old.part"), b"x").unwrap();
        std::fs::write(media.join("new.part"), b"x").unwrap();
        std::fs::write(media.join("blob"), b"x").unwrap();
        let old = std::time::SystemTime::now() - std::time::Duration::from_secs(7200);
        std::fs::File::options().write(true).open(media.join("old.part")).unwrap().set_modified(old).unwrap();
        assert_eq!(sweep_stale_parts(&dir, 3600), 1);
        assert!(!media.join("old.part").exists());
        assert!(media.join("new.part").exists() && media.join("blob").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// One 8 MB part of a video at 1 Mbps takes 67 s. Both directions used to stop at 30 s.
    #[test]
    fn a_video_part_has_time_to_cross_a_slow_link() {
        let part = 8u64 << 20;
        let at_1_mbps = std::time::Duration::from_secs(part / 125_000);
        assert!(get_deadline(part) > at_1_mbps && body_deadline(part) > at_1_mbps);
        assert_eq!(get_deadline(0), OP_TIMEOUT, "a relay that sends nothing is still given up on at 30 s");
        assert!(body_deadline(2048) <= OP_TIMEOUT + std::time::Duration::from_secs(1), "small blobs too");
    }

    #[test]
    fn self_sync_lane_is_quota_bound_and_swept() {
        let dir = std::env::temp_dir().join(format!("self-room-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let acct = "ab".repeat(32);
        let key = |i: usize| format!("haven/self/{acct}/state/{i}");
        let stranger = |_: &str| false;
        // One slot may not be a large blob.
        assert_eq!(max_put_len(&key(0)), MAX_SELF_BLOB);
        assert!(!self_room(&dir, &key(0), MAX_SELF_BLOB + 1, &stranger));
        // A stranger's account holds only a few keys, then is refused.
        for i in 0..SELF_STRANGER_KEYS {
            assert!(self_room(&dir, &key(i), 10, &stranger), "{i}");
            local_put(&dir, &key(i), b"0123456789").unwrap();
        }
        assert!(!self_room(&dir, &key(SELF_STRANGER_KEYS), 10, &stranger), "stranger key cap");
        assert!(self_room(&dir, &key(0), 10, &stranger), "a held slot may be re-written");
        // An account the relay serves gets the larger shelf.
        assert!(self_room(&dir, &key(SELF_STRANGER_KEYS), 10, &|_: &str| true));
        // The byte budget binds too.
        assert!(!self_room(&dir, &key(999), SELF_STRANGER_BYTES, &stranger));
        // Idle slots are swept.
        backdate(&safe_path(&dir, &key(0)).unwrap(), SELF_SLOT_MAX_AGE.as_secs() + 10);
        assert!(sweep_expiring(&dir, 0) >= 1);
        assert!(!safe_path(&dir, &key(0)).unwrap().exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn one_peer_cannot_hold_more_than_its_share_of_the_body_budget() {
        let a = "aa".repeat(32);
        let g1 = acquire_body(&a, 200 << 20).await.expect("first fits");
        assert!(acquire_body(&a, 100 << 20).await.is_none(), "over the per-peer share");
        let other = "bb".repeat(32);
        assert!(acquire_body(&other, 10 << 20).await.is_some(), "another peer is unaffected");
        drop(g1);
        assert!(acquire_body(&a, 100 << 20).await.is_some(), "share returns on drop");
        assert!(body_deadline(256 << 20) < std::time::Duration::from_secs(3600));
    }

    #[test]
    fn learned_circle_ids_are_plain_and_cannot_alias() {
        assert!(plain_circle_id("c1ABCDEF234"));
        assert!(plain_circle_id(&format!("dm:{}-{}", "a".repeat(30), "b".repeat(30))));
        for bad in ["", "a b", "a.", "a/b", "a\\b", "NUL", "com1", "x\0", "../x", "ünï"] {
            assert!(!plain_circle_id(bad), "{bad:?}");
        }
        let member = "11".repeat(32);
        let mut auth = RelayAuth::default();
        auth.authorize("c1VICTIMCIRCLE", vec![member.clone()], vec![]);
        // A case-variant of a served circle is refused, even from a member.
        assert!(auth.learn("c1victimcircle", &member, &[member.clone()]).is_none());
        // A fresh plain id is accepted.
        assert!(auth.learn("c1OTHER", &member, &[member.clone()]).is_some());
    }

    #[test]
    fn temp_names_are_unique_and_part_keys_refused() {
        let root = Path::new("/r");
        let p = safe_path(root, "haven/mailbox/c/a.b").unwrap();
        assert_ne!(unique_tmp(&p), unique_tmp(&p));
        assert_ne!(unique_tmp(&safe_path(root, "haven/mailbox/c/a.c").unwrap()), unique_tmp(&p));
        assert!(safe_path(root, "haven/mailbox/c/a.part").is_err());
    }

    #[test]
    fn gc_sweeps_only_stale_mailbox_entries_after_grace() {
        let dir = std::env::temp_dir().join(format!("haven-gc-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        local_put(&dir, "haven/mailbox/fam/stale", b"x").unwrap();
        local_put(&dir, "haven/mailbox/dm:a-b/stale", b"x").unwrap();
        local_put(&dir, "haven/mailbox/fam/live", b"x").unwrap();
        local_put(&dir, "haven/media/ancient", b"x").unwrap();
        std::fs::write(dir.join("self-slot"), b"x").unwrap();
        let ttl_plus = MAILBOX_TTL.as_secs() + 24 * 3600;
        for key in ["haven/mailbox/fam/stale", "haven/mailbox/dm:a-b/stale", "haven/media/ancient"] {
            backdate(&safe_path(&dir, key).unwrap(), ttl_plus);
        }
        backdate(&dir.join("self-slot"), ttl_plus);
        // First call only plants the marker; nothing may be deleted inside the grace window.
        assert_eq!(gc_sweep(&dir, MAILBOX_TTL, GC_GRACE), 0);
        assert!(local_has(&dir, "haven/mailbox/fam/stale"));
        assert_eq!(gc_sweep(&dir, MAILBOX_TTL, GC_GRACE), 0, "still inside grace");
        // Age the marker past the grace → stale mailbox entries (and ONLY those) go.
        backdate(&dir.join(".haven-gc-enabled"), GC_GRACE.as_secs() + 3600);
        assert_eq!(gc_sweep(&dir, MAILBOX_TTL, GC_GRACE), 2);
        assert!(!local_has(&dir, "haven/mailbox/fam/stale"));
        assert!(!local_has(&dir, "haven/mailbox/dm:a-b/stale"));
        assert!(local_has(&dir, "haven/mailbox/fam/live"), "fresh entries survive");
        assert!(local_has(&dir, "haven/media/ancient"), "media is never swept");
        assert!(dir.join("self-slot").is_file(), "non-mailbox files are never swept");
        // The emptied dm circle directory is pruned; the still-populated one remains.
        assert!(!safe_path(&dir, "haven/mailbox/dm:a-b").unwrap().exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A fresh store with the given media entries at the given backdated ages; both grace
    /// markers pre-aged past the window so sweeps act immediately (the grace behavior itself
    /// is pinned by `gc_sweeps_only_stale_mailbox_entries_after_grace` +
    /// `media_age_sweep_waits_for_its_own_grace`).
    fn retention_store(tag: &str, entries: &[(&str, &[u8], u64)]) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("haven-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        for (key, body, age) in entries {
            local_put(&dir, key, body).unwrap();
            backdate(&safe_path(&dir, key).unwrap(), *age);
        }
        for marker in [".haven-gc-enabled", ".haven-media-gc-enabled"] {
            std::fs::write(dir.join(marker), b"").unwrap();
            backdate(&dir.join(marker), GC_GRACE.as_secs() + 3600);
        }
        std::fs::write(dir.join(SWEEP_CLOCK), b"").unwrap(); // running until just now
        dir
    }

    /// A relay that was switched off for longer than the mailbox limit deleted its whole mailbox in
    /// the first sweep after it came back: nobody could touch anything while it was off.
    #[test]
    fn a_relay_that_was_off_for_weeks_waits_for_its_members_before_it_deletes() {
        let ttl = MAILBOX_TTL.as_secs();
        let entries: &[(&str, &[u8], u64)] =
            &[("haven/mailbox/fam/post", b"x", ttl + 5 * 86_400), ("haven/media/photo", b"x", ttl + 5 * 86_400)];
        let retention = Retention { media_max_age: Some(MAILBOX_TTL), ..Retention::default() };
        // `None`: the store was last run by a version that kept no stamp.
        for off_for in [Some(ttl + 5 * 86_400), None] {
            let dir = retention_store("off-for-weeks", entries);
            match off_for {
                Some(age) => backdate(&dir.join(SWEEP_CLOCK), age),
                None => std::fs::remove_file(dir.join(SWEEP_CLOCK)).unwrap(),
            }
            plant_gc_markers(&dir, &retention, GC_GRACE); // attach
            for _ in 0..3 {
                let s = gc_sweep_with(&dir, &retention, GC_GRACE);
                assert_eq!((s.mailbox_deleted, s.media_deleted_age), (0, 0), "off for {off_for:?}");
            }
            // A member comes back and touches what they still want; it is held, not a miss.
            let keys = vec!["haven/mailbox/fam/post".to_string()];
            let expiry = Some(MailboxExpiry { ttl: MAILBOX_TTL, grace: GC_GRACE });
            assert!(local_touch(&dir, &keys, expiry).is_empty());
            // Once the grace is over (and the relay stayed up) only what nobody wanted goes.
            for m in [".haven-gc-enabled", ".haven-media-gc-enabled"] {
                backdate(&dir.join(m), GC_GRACE.as_secs() + 3600);
            }
            let s = gc_sweep_with(&dir, &retention, GC_GRACE);
            assert_eq!((s.mailbox_deleted, s.media_deleted_age), (0, 1));
            assert!(local_has(&dir, "haven/mailbox/fam/post"));
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    /// Off overnight or for a weekend is not a gap: such a relay must still clean up.
    #[test]
    fn a_relay_that_is_off_now_and_then_still_sweeps() {
        let dir = retention_store("off-weekend", &[("haven/mailbox/fam/dead", b"x", MAILBOX_TTL.as_secs() + 86_400)]);
        backdate(&dir.join(SWEEP_CLOCK), 3 * 86_400);
        assert_eq!(gc_sweep(&dir, MAILBOX_TTL, GC_GRACE), 1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// What a power cut leaves of a write is an empty file. It must read as absent, so the person
    /// who still has the bytes sends them again.
    #[test]
    fn an_empty_file_is_not_a_stored_blob() {
        let dir = retention_store("empty-blob", &[("haven/mailbox/fam/cut", b"x", 0)]);
        let key = "haven/mailbox/fam/cut".to_string();
        std::fs::write(safe_path(&dir, &key).unwrap(), b"").unwrap();
        assert!(!local_has(&dir, &key));
        assert_eq!(local_touch(&dir, &[key.clone()], None), vec![key.clone()], "reported as missing");
        local_put(&dir, &key, b"sealed").unwrap();
        assert_eq!(local_get(&dir, &key).as_deref(), Some(&b"sealed"[..]));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_damaged_grants_file_is_kept_beside_the_new_one() {
        let dir = retention_store("damaged-grants", &[]);
        std::fs::write(learned_grants_path(&dir), b"{\"v\":1,\"grants\":[{\"c\":\"fam\"").unwrap();
        save_learned_grant(&dir, "new", &["ab".repeat(32)]);
        assert_eq!(load_learned_grants(&dir).len(), 1);
        assert!(std::fs::read(dir.join("enrolled-circles.json.damaged")).unwrap().ends_with(b"\"fam\""));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// e2e `multirelay` ("an expired key on R_C is never pulled into R_A"): a member TOUCHes every
    /// mailbox key it has ever LISTed, so an entry already idle past the TTL — dead, only not yet
    /// swept — came back to life, and the mesh then replicated it to every sibling as fresh.
    #[test]
    fn touch_and_has_never_revive_an_expired_mailbox_entry() {
        let ttl = std::time::Duration::from_secs(3600);
        let expiry = Some(MailboxExpiry { ttl, grace: GC_GRACE });
        let dir = retention_store(
            "touch-expired",
            &[
                ("haven/mailbox/fam/dead", b"x", 2 * 3600),
                ("haven/mailbox/fam/live", b"x", 60),
                ("haven/media/old", b"x", 2 * 3600),
            ],
        );
        let keys: Vec<String> =
            ["haven/mailbox/fam/dead", "haven/mailbox/fam/live", "haven/media/old"].iter().map(|k| k.to_string()).collect();
        let misses = local_touch(&dir, &keys, expiry);
        assert_eq!(misses, vec!["haven/mailbox/fam/dead".to_string()], "a dead entry answers as a miss");
        let dead = safe_path(&dir, "haven/mailbox/fam/dead").unwrap();
        assert!(idle_age_secs(&dead) > ttl.as_secs(), "…and keeps its age, so the sweep and the mesh still see it dead");
        assert!(idle_age_secs(&safe_path(&dir, "haven/mailbox/fam/live").unwrap()) < 5, "live entries are refreshed");
        assert!(idle_age_secs(&safe_path(&dir, "haven/media/old").unwrap()) < 5, "media never expires here");
        // The mesh agrees: a sibling pulling from this store is told the dead entry's real age.
        let ages: HashMap<String, u64> = local_list_ages(&dir, "haven/mailbox/").into_iter().collect();
        assert!(ages["haven/mailbox/fam/dead"] > ttl.as_secs());
        // No expiry configured (a bare BlobServer) = today's behavior: everything held is touched.
        assert!(local_touch(&dir, &keys, None).is_empty());
    }

    /// Inside the first-enable grace nothing is dead yet: that window is how members stamp the live
    /// entries of a relay that just started sweeping, so a TOUCH there must still revive.
    #[test]
    fn inside_the_grace_a_touch_still_revives() {
        let ttl = std::time::Duration::from_secs(3600);
        let dir = retention_store("touch-grace", &[("haven/mailbox/fam/old", b"x", 2 * 3600)]);
        touch_now(&dir.join(".haven-gc-enabled")); // grace just started
        let misses =
            local_touch(&dir, &["haven/mailbox/fam/old".to_string()], Some(MailboxExpiry { ttl, grace: GC_GRACE }));
        assert!(misses.is_empty());
        assert!(idle_age_secs(&safe_path(&dir, "haven/mailbox/fam/old").unwrap()) < 5);
    }

    /// The grace protects entries that PREDATE the sweep. A relay whose store has no mailbox when it
    /// first enables GC has none, so it starts past the grace; one that already holds entries waits.
    #[test]
    fn only_a_store_with_existing_mailbox_entries_waits_out_the_grace() {
        let fresh = std::env::temp_dir().join(format!("haven-gc-fresh-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&fresh);
        std::fs::create_dir_all(&fresh).unwrap();
        local_put(&fresh, "haven/media/m", b"x").unwrap(); // media doesn't count
        let _ = gc_sweep(&fresh, MAILBOX_TTL, GC_GRACE);
        assert!(idle_age_secs(&fresh.join(".haven-gc-enabled")) >= GC_GRACE.as_secs());
        // A headless relay's first start: the store directory does not even exist yet.
        let absent = std::env::temp_dir().join(format!("haven-gc-absent-{}", std::process::id())).join("store");
        let _ = std::fs::remove_dir_all(absent.parent().unwrap());
        let _ = gc_sweep(&absent, MAILBOX_TTL, GC_GRACE);
        assert!(
            idle_age_secs(&absent.join(".haven-gc-enabled")) >= GC_GRACE.as_secs(),
            "a relay whose store did not exist yet must not start inside the grace"
        );
        let _ = std::fs::remove_dir_all(absent.parent().unwrap());
        let old = std::env::temp_dir().join(format!("haven-gc-upgraded-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&old);
        std::fs::create_dir_all(&old).unwrap();
        local_put(&old, "haven/mailbox/fam/k", b"x").unwrap();
        let _ = gc_sweep(&old, MAILBOX_TTL, GC_GRACE);
        assert!(idle_age_secs(&old.join(".haven-gc-enabled")) < 5, "an upgraded relay still gets the grace");
        let _ = std::fs::remove_dir_all(&fresh);
        let _ = std::fs::remove_dir_all(&old);
    }

    #[test]
    fn media_age_sweep_deletes_stale_spares_touched_and_fresh() {
        let day = 24 * 3600;
        let dir = retention_store(
            "media-age",
            &[
                ("haven/media/old", b"xxxx", 10 * day),     // past the limit → deleted
                ("haven/media/touched", b"xxxx", 10 * day), // past, but TOUCHed below → survives
                ("haven/media/fresh", b"xxxx", 1 * day),    // under the limit → survives
                ("haven/mailbox/fam/live", b"x", 0),        // mailbox untouched by media limits
            ],
        );
        // The TOUCH discipline: a client refreshing a ref resets its liveness clock, exactly
        // like the mailbox sweep honors.
        assert!(local_touch(&dir, &["haven/media/touched".to_string()], None).is_empty());
        let ret = Retention {
            media_max_age: Some(std::time::Duration::from_secs(7 * day)),
            ..Retention::default()
        };
        let stats = gc_sweep_with(&dir, &ret, GC_GRACE);
        assert_eq!(stats.media_deleted_age, 1);
        assert_eq!(stats.media_deleted_size, 0);
        assert_eq!(stats.media_bytes_freed, 4);
        assert_eq!(stats.media_bytes_total, 8, "two 4-byte blobs remain");
        assert!(!local_has(&dir, "haven/media/old"));
        assert!(local_has(&dir, "haven/media/touched"), "TOUCH resets the eviction clock");
        assert!(local_has(&dir, "haven/media/fresh"));
        assert!(local_has(&dir, "haven/mailbox/fam/live"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn manifest_chunks_reads_the_declared_window_count() {
        // Exactly what SharedStore.makeManifest writes, including the real field order.
        let real = b"HVCHUNK1\n{\"v\":1,\"chunks\":5,\"total\":40342326,\"sizes\":[8388608]}";
        assert_eq!(manifest_chunks(real), Some(5));
        assert_eq!(manifest_chunks(b"HVCHUNK1\n{\"chunks\":137}"), Some(137));
        // Anything that isn't a manifest is stored as-is — the safe direction.
        assert_eq!(manifest_chunks(b"\x00\x01\x02 sealed bytes"), None);
        assert_eq!(manifest_chunks(b"HVCHUNK1\n{\"v\":1}"), None, "no chunks field");
        assert_eq!(manifest_chunks(b"HVCHUNK1\n{\"chunks\":0}"), None, "0 is not a chunked blob");
    }

    #[test]
    fn mesh_sync_ranks_chunk_windows_ahead_of_their_manifest() {
        // The ordering that stops a manifest landing before the windows it promises. Plain
        // lexicographic order puts `<ref>` before `<ref>.p/0`, which is exactly backwards.
        assert!(mesh_pull_rank("haven/media/vid_a.p/0") < mesh_pull_rank("haven/media/vid_a"));
        assert!(mesh_pull_rank("haven/mailbox/fam/e1") < mesh_pull_rank("haven/media/vid_a.p/0"));
        assert!("haven/media/vid_a" < "haven/media/vid_a.p/0", "the order the rank has to override");
        let pass = mesh_pass_selection(vec![
            ("haven/media/vid_a".into(), 1),
            ("haven/media/vid_a.p/0".into(), 1),
            ("haven/mailbox/fam/e1".into(), 1),
        ]);
        let keys: Vec<&str> = pass.iter().map(|(k, _)| k.as_str()).collect();
        assert_eq!(keys, ["haven/mailbox/fam/e1", "haven/media/vid_a.p/0", "haven/media/vid_a"]);
    }

    /// e2e `multirelay` "R_A pulls a fresh key from R_C" went from intermittent to never: the
    /// sibling's backlog of older `__relay__` announces outgrew the per-pass window, and the window
    /// always started at the same lexicographic keys, so a fresh event whose name sorted late never
    /// crossed. Freshest first, with a window sized for small keys.
    #[test]
    fn a_fresh_key_crosses_on_the_next_pass_whatever_the_backlog() {
        let mut want: Vec<(String, u64)> = (0..300)
            .map(|i| (format!("haven/mailbox/cs/__relay__/aa/{i:064x}"), 3_600 + i as u64))
            .collect();
        let fresh = format!("haven/mailbox/cs/{}", "f".repeat(64));
        want.push((fresh.clone(), 2));
        for i in 0..40 {
            want.push((format!("haven/media/img_{i:04}"), 5));
        }
        let pass = mesh_pass_selection(want);
        assert_eq!(pass.first().map(|(k, _)| k.as_str()), Some(fresh.as_str()), "the freshest key goes first");
        let small = pass.iter().filter(|(k, _)| k.starts_with("haven/mailbox/")).count();
        let media = pass.iter().filter(|(k, _)| k.starts_with("haven/media/")).count();
        assert_eq!(small, MAX_MESH_SMALL_PULLS_PER_PASS);
        assert_eq!(media, MAX_MESH_PULLS_PER_PASS, "big blobs keep their own, smaller window");
    }

    #[test]
    fn media_age_sweep_waits_for_its_own_grace() {
        // A relay that has run for months (ancient mailbox marker) and JUST enabled a media
        // limit must still give members 48h to stamp live media before anything is deleted.
        let dir = retention_store("media-grace", &[("haven/media/old", b"x", 400 * 24 * 3600)]);
        std::fs::remove_file(dir.join(".haven-media-gc-enabled")).unwrap();
        let ret = Retention {
            media_max_age: Some(std::time::Duration::from_secs(7 * 24 * 3600)),
            ..Retention::default()
        };
        // First sighting plants the media marker; nothing may be deleted yet.
        let stats = gc_sweep_with(&dir, &ret, GC_GRACE);
        assert_eq!(stats.media_deleted_age, 0);
        assert!(local_has(&dir, "haven/media/old"), "inside the media-enable grace window");
        // Past the grace → the stale blob goes.
        backdate(&dir.join(".haven-media-gc-enabled"), GC_GRACE.as_secs() + 3600);
        assert_eq!(gc_sweep_with(&dir, &ret, GC_GRACE).media_deleted_age, 1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn media_size_sweep_evicts_oldest_until_under_cap() {
        let day = 24 * 3600;
        let dir = retention_store(
            "media-size",
            &[
                ("haven/media/oldest", b"aaaa", 30 * day),
                ("haven/media/middle", b"bbbb", 20 * day),
                ("haven/media/newest", b"cccc", 10 * day),
            ],
        );
        // Under the cap → nothing deleted.
        let lax = Retention { media_max_bytes: Some(100), ..Retention::default() };
        let stats = gc_sweep_with(&dir, &lax, GC_GRACE);
        assert_eq!(stats.media_deleted_size, 0);
        assert_eq!(stats.media_bytes_total, 12);
        // Cap of 8 bytes with 12 stored → exactly the OLDEST blob is evicted.
        let capped = Retention { media_max_bytes: Some(8), ..Retention::default() };
        let stats = gc_sweep_with(&dir, &capped, GC_GRACE);
        assert_eq!(stats.media_deleted_size, 1);
        assert_eq!(stats.media_bytes_freed, 4);
        assert_eq!(stats.media_bytes_total, 8);
        assert!(!local_has(&dir, "haven/media/oldest"));
        assert!(local_has(&dir, "haven/media/middle"));
        assert!(local_has(&dir, "haven/media/newest"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn media_age_then_size_least_space_wins() {
        let day = 24 * 3600;
        let dir = retention_store(
            "media-both",
            &[
                ("haven/media/ancient", b"aaaa", 30 * day), // over the age limit
                ("haven/media/older", b"bbbb", 6 * day),    // under age; oldest survivor
                ("haven/media/newer", b"cccc", 2 * day),
                ("haven/media/newest", b"dddd", 1 * day),
            ],
        );
        let ret = Retention {
            media_max_age: Some(std::time::Duration::from_secs(7 * day)),
            media_max_bytes: Some(8),
            ..Retention::default()
        };
        let stats = gc_sweep_with(&dir, &ret, GC_GRACE);
        // Age deletes `ancient` (1 blob), THEN size sees 12 bytes > 8 and evicts the oldest
        // survivor (`older`). Net effect: the stricter combined rule — least space — wins.
        assert_eq!(stats.media_deleted_age, 1);
        assert_eq!(stats.media_deleted_size, 1);
        assert_eq!(stats.media_bytes_freed, 8);
        assert_eq!(stats.media_bytes_total, 8);
        assert!(local_has(&dir, "haven/media/newer") && local_has(&dir, "haven/media/newest"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn keys_to_pull_respects_own_media_retention() {
        let day = 24 * 3600;
        let dir = retention_store("media-pull", &[]);
        let ret = Retention {
            media_max_age: Some(std::time::Duration::from_secs(7 * day)),
            media_max_bytes: Some(1024),
            ..Retention::default()
        };
        let peer: Vec<(String, u64)> = vec![
            ("haven/media/fresh".to_string(), 1 * day),      // under our limit → pull
            ("haven/media/aged_out".to_string(), 10 * day),  // past OUR media age limit → never re-pull
            ("haven/mailbox/fam/ok".to_string(), 1 * day),   // mailbox unaffected by media limits
        ];
        assert_eq!(
            keys_to_pull(&dir, &peer, &ret, &|_| true),
            vec![
                ("haven/media/fresh".to_string(), 1 * day),
                ("haven/mailbox/fam/ok".to_string(), 1 * day),
            ],
            "an aged-out media key is not re-pulled under the same relay's config"
        );
        // The DEFAULT config (no media limits) still pulls ancient media — today's behavior.
        assert!(keys_to_pull(&dir, &peer, &Retention::default(), &|_| true)
            .contains(&("haven/media/aged_out".to_string(), 10 * day)));

        // Size-eviction horizon: once the cap evicted blobs written up to time T, media at
        // or older than T is never re-pulled (otherwise every mesh tick would re-pull the
        // oldest blobs just for the next sweep to evict them again).
        local_put(&dir, "haven/media/big", &[0u8; 2000]).unwrap();
        backdate(&safe_path(&dir, "haven/media/big").unwrap(), 3 * day);
        let stats = gc_sweep_with(&dir, &ret, GC_GRACE);
        assert_eq!(stats.media_deleted_size, 1, "over the 1 KB cap → evicted");
        let peer2: Vec<(String, u64)> = vec![
            ("haven/media/big".to_string(), 3 * day),      // just evicted for size → don't re-pull
            ("haven/media/brand_new".to_string(), 0),      // newer than the horizon → pull
        ];
        assert_eq!(
            keys_to_pull(&dir, &peer2, &ret, &|_| true),
            vec![("haven/media/brand_new".to_string(), 0)]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_relays_emoji_pack_is_never_pulled_by_the_mesh() {
        let dir = std::env::temp_dir().join(format!("haven-emoji-mesh-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let held: HashSet<String> = HashSet::new();
        let peer: Vec<(String, u64)> = [
            "haven/emoji/index",
            "haven/emoji/0123456789abcdef",
            "haven/emoji/0123456789abcdef.img/ab12",
            "haven/media/some_ref",
        ].iter().map(|k| (k.to_string(), 0)).collect();
        let retention = Retention::default();
        let got = keys_to_pull_held(&dir, &held, &peer, &retention, &|_| true);
        let keys: Vec<&str> = got.iter().map(|(k, _)| k.as_str()).collect();
        assert!(!keys.iter().any(|k| k.starts_with("haven/emoji/")), "emoji pack replicated: {keys:?}");
        assert!(keys.contains(&"haven/media/some_ref"), "ordinary keys still replicate: {keys:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn relay_emoji_pack_is_read_only_to_served_members_and_closed_to_strangers() {
        let auth: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        let member = "aa".repeat(32);
        let stranger = "bb".repeat(32);
        auth.lock().unwrap().authorize("fam", vec![member.clone()], vec![]);
        for key in ["haven/emoji/index", "haven/emoji/0123456789abcdef", "haven/emoji/0123456789abcdef.img/ab12"] {
            // A member of any circle this relay serves may read it…
            assert!(!blob_forbidden(&auth, &member, VERB_GET, key), "member GET {key}");
            assert!(!blob_forbidden(&auth, &member, VERB_HAS, key), "member HAS {key}");
            // …but nobody can write, enumerate or keep-alive it remotely, and strangers get nothing.
            assert!(blob_forbidden(&auth, &member, VERB_PUT, key), "member PUT {key}");
            assert!(blob_forbidden(&auth, &member, VERB_TOUCH, key), "member TOUCH {key}");
            assert!(blob_forbidden(&auth, &stranger, VERB_GET, key), "stranger GET {key}");
            assert!(blob_forbidden(&auth, &stranger, VERB_HAS, key), "stranger HAS {key}");
        }
        assert!(blob_forbidden(&auth, &member, VERB_LIST, "haven/emoji/"), "no remote enumeration");
        // A neighbouring namespace is not opened by accident.
        assert!(blob_forbidden(&auth, &member, VERB_GET, "haven/emojis/index"));
        assert!(blob_forbidden(&auth, &member, VERB_PUT, "haven/emoji"), "the bare prefix key is not a pack key");
    }

    #[test]
    fn invite_lane_open_for_strangers_but_list_is_owner_only() {
        use haven_p2p::friend_invite::{invite_drop_wire, invite_grant_wire, FriendTicket};
        let auth: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        let stranger = "bb".repeat(32);
        let t = FriendTicket {
            account_id: [0xaa; 32],
            verification: [1u8; 16],
            secret: [42u8; 32],
            issued_at: 1_000,
            relays: vec![],
            device_hints: vec![],
        };
        let (dk, gk) = (t.drop_key(), t.grant_key());

        // A stranger — the acceptor, by definition unknown here — may PUT/GET/HAS invite keys…
        assert!(!blob_forbidden(&auth, &stranger, VERB_PUT, &dk));
        assert!(!blob_forbidden(&auth, &stranger, VERB_GET, &gk));
        assert!(!blob_forbidden(&auth, &stranger, VERB_HAS, &dk));
        // …but may NOT enumerate the lane, and malformed invite keys stay denied.
        let acct_hex = dk.split('/').nth(2).unwrap().to_string();
        assert!(blob_forbidden(&auth, &stranger, VERB_LIST, &format!("haven/invite/{acct_hex}/")));
        assert!(blob_forbidden(&auth, &stranger, VERB_PUT, "haven/invite/short/alsoshort"));
        assert!(blob_forbidden(&auth, &stranger, VERB_PUT, &format!("{dk}/extra")));
        assert!(blob_forbidden(&auth, &stranger, VERB_PUT, &format!("{dk}.other")));

        // The OWNER (the account id itself) may LIST its own invite prefix.
        let owner = acct_hex.clone();
        assert!(!blob_forbidden(&auth, &owner, VERB_LIST, &format!("haven/invite/{acct_hex}/")));

        // LOCK-STEP: the relay's structural check accepts exactly what core produces…
        let drop = invite_drop_wire(&t, 5_000, b"acceptance");
        let grant = invite_grant_wire(&t, 5_000, b"grant");
        assert!(verify_invite_put(&dk, &drop, 100));
        assert!(verify_invite_put(&gk, &grant, 100));
        // …and refuses direction swaps, expired bodies, truncation, and foreign paths.
        assert!(!verify_invite_put(&gk, &drop, 100));
        assert!(!verify_invite_put(&dk, &grant, 100));
        assert!(!verify_invite_put(&dk, &drop, 5_000));
        assert!(!verify_invite_put(&dk, &drop[..drop.len() - 1], 100));
        let mut other = t.clone();
        other.secret = [43u8; 32];
        assert!(!verify_invite_put(&other.drop_key(), &drop, 100));

        // Key parsing corners.
        // One friend's own slot on the link is the same shape under its own key: stored for a
        // stranger, listed for the inviter, and refused at anybody else's key.
        let slot = haven_p2p::friend_invite::new_slot();
        let mine = t.for_slot(&slot);
        let sd = haven_p2p::friend_invite::owner_drop_wire(&t, &slot, 5_000, &[7u8; 7_000]).unwrap();
        assert!(!blob_forbidden(&auth, &stranger, VERB_PUT, &mine.drop_key()));
        assert!(verify_invite_put(&mine.drop_key(), &sd, 100));
        assert!(verify_invite_put(&mine.grant_key(), &invite_grant_wire(&mine, 5_000, b"yes"), 100));
        assert!(!verify_invite_put(&dk, &sd, 100));
        assert!(!verify_invite_put(&mine.drop_key(), &drop, 100));
        assert_eq!(invite_key(&mine.drop_key()).unwrap().0, acct_hex);

        assert!(invite_key(&dk).is_some_and(|(_, _, g)| !g));
        assert!(invite_key(&gk).is_some_and(|(_, _, g)| g));
        assert!(invite_key("haven/invite/AA/bb").is_none());
        assert!(invite_list_account(&format!("haven/invite/{acct_hex}")).is_some());
        assert!(invite_list_account("haven/invite/").is_none());
    }

    #[test]
    fn membership_auth_gates_strangers_but_allows_members_and_relays() {
        let auth: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        let member = "aa".repeat(32);
        let stranger = "bb".repeat(32);
        let sibling = "cc".repeat(32);
        let mbkey = format!("haven/mailbox/fam/{}", "00".repeat(32));

        // An unconfigured relay knows no members, so it serves nobody. (This asserted the
        // OPPOSITE before audit F4: "unconfigured" was read as "allow everything".)
        assert!(blob_forbidden(&auth, &stranger, VERB_GET, &mbkey));

        // Configure circle 'fam' with one member + one sibling relay.
        auth.lock().unwrap().members.insert("fam".into(), [member.clone()].into_iter().collect());
        auth.lock().unwrap().add_sibling(&sibling, "fam");

        // The member may read their circle; a stranger may not (read, nor scoped enumerate).
        assert!(!blob_forbidden(&auth, &member, VERB_GET, &mbkey));
        assert!(blob_forbidden(&auth, &stranger, VERB_GET, &mbkey));
        assert!(blob_forbidden(&auth, &stranger, VERB_LIST, "haven/mailbox/fam/"));

        // A stranger can't enumerate across circles; a sibling relay can (mesh anti-entropy).
        assert!(blob_forbidden(&auth, &stranger, VERB_LIST, "haven/"));
        assert!(!blob_forbidden(&auth, &sibling, VERB_LIST, "haven/"));
        assert!(!blob_forbidden(&auth, &sibling, VERB_GET, &mbkey));

        // A member may not enumerate a whole namespace either — only a sibling relay may.
        assert!(blob_forbidden(&auth, &member, VERB_LIST, "haven/media/"));
        assert!(blob_forbidden(&auth, &member, VERB_LIST, "haven/devroster/"));
        assert!(!blob_forbidden(&auth, &member, VERB_LIST, "haven/mailbox/fam/"));

        // Media and rosters are readable by the members this relay serves — and by no one else.
        // (F4: the stranger cases below both asserted "allowed" before the fix.)
        assert!(!blob_forbidden(&auth, &member, VERB_GET, "haven/media/blob1"));
        assert!(blob_forbidden(&auth, &stranger, VERB_GET, "haven/media/blob1"));
        assert!(!blob_forbidden(&auth, &member, VERB_GET, "haven/devroster/deadbeef"));
        assert!(blob_forbidden(&auth, &stranger, VERB_GET, "haven/devroster/deadbeef"));
        assert!(blob_forbidden(&auth, &stranger, VERB_GET, "haven/mailbox/other/xyz"));

        // A roster WRITE stays open — that is how an unknown device becomes known, and
        // `verify_devroster` (not this gate) is what makes it unforgeable.
        assert!(!blob_forbidden(&auth, &stranger, VERB_PUT, "haven/devroster/deadbeef"));
        assert!(blob_forbidden(&auth, &stranger, VERB_PUT, DEVROSTER_PREFIX), "the prefix is not a roster");

        // Unrecognized keys under haven/ are denied rather than defaulted open.
        assert!(blob_forbidden(&auth, &member, VERB_GET, "haven/whatever/new"));

        // DMs are keyed by participant, never authorize()d, so they gate on known-membership.
        assert!(!blob_forbidden(&auth, &member, VERB_GET, "haven/mailbox/dm:a-b/x"));
        assert!(blob_forbidden(&auth, &stranger, VERB_GET, "haven/mailbox/dm:a-b/x"));

        // ENROLL's front door: a member the relay already serves may reach the verb; a stranger
        // never does. This is the ONLY thing standing between "a relay learns its user's circles"
        // and "any relay on the internet is free storage for anybody who learns its node id".
        let ekey = "haven/enroll/dm:a-b";
        assert!(!blob_forbidden(&auth, &member, VERB_ENROLL, ekey));
        assert!(blob_forbidden(&auth, &stranger, VERB_ENROLL, ekey), "an unpaired caller may not enroll");
        // …and the key must actually name a circle.
        assert!(blob_forbidden(&auth, &member, VERB_ENROLL, ENROLL_PREFIX));
        assert!(blob_forbidden(&auth, &member, VERB_ENROLL, "haven/mailbox/fam/x"));
    }

    /// A sibling relay is enrolled on any one member's word, so it may pull (read) the non-circle
    /// namespaces for the mesh but must never WRITE them: overwriting the relay's own interface
    /// document would redirect every member's media, DERP and TURN to a host the attacker picks.
    #[test]
    fn sibling_may_read_but_not_write_the_relay_interface() {
        let auth: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        let sibling = "ab".repeat(32);
        auth.lock().unwrap().add_sibling(&sibling, "fam");
        // The relay's own interface document is never replicated (it is each relay's own address
        // book), so a sibling cannot even pull it; broad listings still work for the mesh.
        assert!(blob_forbidden(&auth, &sibling, VERB_GET, RELAY_INTERFACE_KEY), "the interface is never replicated");
        assert!(!blob_forbidden(&auth, &sibling, VERB_LIST, "haven"), "mesh listing still works");
        assert!(blob_forbidden(&auth, &sibling, VERB_PUT, RELAY_INTERFACE_KEY), "no remote write of the interface");
        assert!(blob_forbidden(&auth, &sibling, VERB_PUT, "haven/emoji/index"));
        assert!(!blob_forbidden(&auth, &sibling, VERB_GET, "haven/mailbox/fam/x"), "it pulls its own circle's mailbox");
        assert!(blob_forbidden(&auth, &sibling, VERB_PUT, "haven/mailbox/fam/x"), "but a pure sibling writes nothing");
    }

    /// The self-sync lane: `haven/self/<acct>/**` serves the account's OWN fleet — the account id
    /// itself, or a device its stored account-signed devroster names — and nobody else. This is
    /// the gate whose absence killed self-sync on every platform: the clients key `haven/self/…`,
    /// which used to fall to the catch-all deny, and the legacy owner test (`peer == acct`) never
    /// matched a device-id peer.
    #[test]
    fn self_sync_slots_gate_on_account_or_roster_device() {
        let auth: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        let acct = "aa".repeat(32);
        let dev = "bb".repeat(32);
        let stranger = "cc".repeat(32);
        let key = format!("haven/self/{acct}/state/{dev}");
        let prefix = format!("haven/self/{acct}/state/");

        // The account itself passes — even on a relay that serves it in no circle (the old bare
        // `self/` contract), and before any roster has landed.
        assert!(!blob_forbidden(&auth, &acct, VERB_PUT, &key));
        assert!(!blob_forbidden(&auth, &acct, VERB_GET, &key));
        assert!(!blob_forbidden(&auth, &acct, VERB_LIST, &prefix));

        // A device the relay holds NO roster for is denied — device-id-everywhere without the
        // roster is exactly the dead lane, and the deny is what makes publishing the roster the
        // remedy (RelayForbidden → heal → retry).
        assert!(blob_forbidden(&auth, &dev, VERB_GET, &key));
        assert!(blob_forbidden(&auth, &stranger, VERB_GET, &key));

        // The verified devroster lands (both transports call authorize_devices after
        // verify_devroster_put; rehydrate replays it on restart) → the listed device passes.
        auth.lock().unwrap().authorize_devices(&acct, &[dev.clone()]);
        assert!(!blob_forbidden(&auth, &dev, VERB_PUT, &key));
        assert!(!blob_forbidden(&auth, &dev, VERB_GET, &key));
        assert!(!blob_forbidden(&auth, &dev, VERB_LIST, &prefix), "scoped LIST works for the fleet");

        // …but a non-roster peer stays denied, and a roster device may not cross accounts.
        assert!(blob_forbidden(&auth, &stranger, VERB_GET, &key));
        assert!(blob_forbidden(&auth, &stranger, VERB_LIST, &prefix), "F3: no cross-account enumerate");
        let other = format!("haven/self/{}/state/{dev}", "dd".repeat(32));
        assert!(blob_forbidden(&auth, &dev, VERB_GET, &other));

        // The namespace ROOT is never enumerable by a non-relay — only mesh siblings (F3).
        assert!(blob_forbidden(&auth, &acct, VERB_LIST, "haven/self"));
        assert!(blob_forbidden(&auth, &acct, VERB_LIST, "haven/self/"));
        // A sibling the operator configured replicates it; one a member merely TAUGHT does not.
        let operator_sibling = "ee".repeat(32);
        auth.lock().unwrap().authorize("fam", vec![acct.clone()], vec![operator_sibling.clone()]);
        assert!(!blob_forbidden(&auth, &operator_sibling, VERB_LIST, "haven/self/"), "operator mesh replicates");
        let taught = "ff".repeat(32);
        auth.lock().unwrap().add_sibling(&taught, "fam");
        assert!(blob_forbidden(&auth, &taught, VERB_LIST, "haven/self/"));
        assert!(blob_forbidden(&auth, &taught, VERB_GET, &key), "a taught sibling reads no one's self-sync");
    }

    /// A sibling relay a member taught (ENROLL_RELAYS) is a replication peer for that circle's
    /// mail and media — not a superuser. It reads no self-sync slot, invite or roster, may not
    /// write the relay's interface, and the relay never takes its own documents from any sibling.
    #[test]
    fn taught_sibling_is_scoped_to_mailbox_and_media() {
        let auth: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        let member = "aa".repeat(32);
        let other = "cc".repeat(32);
        let sibling = "dd".repeat(32);
        auth.lock().unwrap().authorize("fam", vec![member.clone()], vec![]);
        auth.lock().unwrap().add_sibling(&sibling, "fam");

        let self_key = format!("haven/self/{other}/state/x");
        assert!(blob_forbidden(&auth, &sibling, VERB_GET, &self_key));
        assert!(blob_forbidden(&auth, &sibling, VERB_PUT, RELAY_INTERFACE_KEY));
        assert!(blob_forbidden(&auth, &sibling, VERB_PUT, "haven/relay/__interface__"));
        assert!(blob_forbidden(&auth, &sibling, VERB_LIST, INVITE_PREFIX));
        assert!(blob_forbidden(&auth, &sibling, VERB_LIST, DEVROSTER_PREFIX));
        // Its replication lane still works.
        assert!(!blob_forbidden(&auth, &sibling, VERB_LIST, "haven/mailbox/fam/"));
        assert!(!blob_forbidden(&auth, &sibling, VERB_GET, "haven/mailbox/fam/x"));

        // Even an operator-configured sibling may not write the interface.
        let op = "ee".repeat(32);
        auth.lock().unwrap().authorize("fam", vec![member], vec![op.clone()]);
        assert!(blob_forbidden(&auth, &op, VERB_PUT, RELAY_INTERFACE_KEY));

        // Pull side: never the relay's own documents; untrusted peers give only mail and media.
        assert!(!pull_allowed(RELAY_INTERFACE_KEY, true));
        assert!(!pull_allowed("haven/emoji/index", true));
        assert!(!pull_allowed(&self_key, false));
        assert!(!pull_allowed(&format!("{INVITE_PREFIX}{other}/{other}"), false));
        assert!(pull_allowed("haven/mailbox/fam/x", false));
        assert!(pull_allowed(&self_key, true));
    }

    /// Invite blobs: per-account cap, re-PUT of a held key always fits, and the sweep drops
    /// expired ones.
    #[test]
    fn invite_caps_and_expiry_sweep() {
        let dir = std::env::temp_dir().join(format!("haven-invite-cap-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let acct = "ab".repeat(32);
        let key = |i: usize| format!("{INVITE_PREFIX}{acct}/{:064x}", i);
        for i in 0..MAX_INVITES_PER_ACCOUNT {
            assert!(invite_room(&dir, &key(i)));
            let p = safe_path(&dir, &key(i)).unwrap();
            std::fs::create_dir_all(p.parent().unwrap()).unwrap();
            // expires field at 70..78: half already expired, half far future.
            let mut body = vec![0u8; 120];
            let exp: u64 = if i % 2 == 0 { 1 } else { u64::MAX / 2 };
            body[70..78].copy_from_slice(&exp.to_le_bytes());
            std::fs::write(&p, &body).unwrap();
        }
        assert!(!invite_room(&dir, &key(MAX_INVITES_PER_ACCOUNT)), "per-account cap");
        assert!(invite_room(&dir, &key(0)), "a held key may be re-written");
        let removed = sweep_expiring(&dir, 1_000);
        assert_eq!(removed, MAX_INVITES_PER_ACCOUNT / 2);
        assert!(invite_room(&dir, &key(MAX_INVITES_PER_ACCOUNT)), "room again after the sweep");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Per-namespace size caps apply before the body is read.
    #[test]
    fn small_namespaces_have_small_put_caps() {
        let acct = "ab".repeat(32);
        assert_eq!(max_put_len(&format!("{INVITE_PREFIX}{acct}/{acct}")), MAX_INVITE_BLOB as u64);
        assert!(max_put_len(&format!("{DEVROSTER_PREFIX}{acct}")) < MAX_BLOB);
        assert!(max_put_len(&format!("haven/disc/{acct}")) < 64 * 1024);
        assert_eq!(max_put_len("haven/mailbox/fam/x"), MAX_BLOB);
    }

    /// e2e `multirelay` ("R_A pulls a fresh key from R_C": 10 s one run, never inside 420 s the
    /// next): a taught sibling waited for the mesh loop's next tick AND for whatever dial cooldown
    /// earlier failures had armed. Teaching a NEW sibling wakes the loop at once; every taught or
    /// inbound sibling is marked fresh so its cooldown is lifted on the very next pass.
    #[tokio::test]
    async fn teaching_a_new_sibling_wakes_the_mesh_and_lifts_its_cooldown() {
        let mut a = RelayAuth::default();
        let (b, rc, stranger) = ("bb".repeat(32), "cc".repeat(32), "dd".repeat(32));
        a.authorize("shared", vec![b.clone()], vec![]);
        let kick = a.mesh_kick();
        assert!(a.teach_siblings("shared", std::slice::from_ref(&rc), &b), "new sibling");
        tokio::time::timeout(std::time::Duration::from_millis(50), kick.notified())
            .await
            .expect("a newly taught sibling wakes the mesh loop");
        assert!(a.take_fresh(&rc), "its dial cooldown is lifted on the next pass");
        assert!(!a.take_fresh(&rc), "once");
        // Re-teaching a known sibling is not news (no wake), but it is fresh evidence again.
        assert!(!a.teach_siblings("shared", std::slice::from_ref(&rc), &b));
        assert!(tokio::time::timeout(std::time::Duration::from_millis(50), kick.notified()).await.is_err());
        assert!(a.take_fresh(&rc));
        // A sibling that connects to us is reachable; a stranger's connection proves nothing.
        a.note_contact(&rc);
        a.note_contact(&stranger);
        assert!(a.take_fresh(&rc));
        assert!(!a.take_fresh(&stranger));
    }

    /// Removing B from C_R must also end the replication of C_R by every relay ONLY B vouched for
    /// (B's second relay) — and nothing else: C_R's other siblings, and that relay's other
    /// circles, are untouched. Survives a restart.
    #[test]
    fn a_removal_drops_the_siblings_only_the_removed_member_vouched_for() {
        let (a_acct, b_acct, b_dev) = ("aa".repeat(32), "bb".repeat(32), "b1".repeat(32));
        let (rc, ra2, both) = ("cc".repeat(32), "a2".repeat(32), "ab".repeat(32));
        let dir = std::env::temp_dir().join(format!("haven-sib-teachers-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut a = RelayAuth::default();
        a.authorize("cR", vec![a_acct.clone(), b_acct.clone()], vec![]);
        a.authorize("cS", vec![a_acct.clone(), b_acct.clone()], vec![]);
        a.authorize_devices(&b_acct, std::slice::from_ref(&b_dev));
        let teach = |a: &mut RelayAuth, c: &str, r: &str, t: &str| {
            let rs = vec![r.to_string()];
            save_learned_siblings(&dir, Some(c), &rs);
            save_sibling_teacher(&dir, c, &rs, t);
            a.teach_siblings(c, &rs, t);
        };
        teach(&mut a, "cR", &rc, &b_dev); // B's device vouched for its second relay
        teach(&mut a, "cS", &rc, &b_dev);
        teach(&mut a, "cR", &ra2, &a_acct);
        teach(&mut a, "cR", &both, &b_dev);
        teach(&mut a, "cR", &both, &a_acct);
        a.apply_revocations("cR", std::slice::from_ref(&b_acct));
        save_learned_grant_with(&dir, "cR", &[a_acct.clone()], Some(std::slice::from_ref(&b_acct)));
        assert!(!a.is_sibling_for(&rc, "cR"), "only the removed member vouched for it");
        assert!(a.is_sibling_for(&rc, "cS"), "its other circle is untouched");
        assert!(a.is_sibling_for(&ra2, "cR") && a.is_sibling_for(&both, "cR"), "others vouched for these");
        // The removed member can't re-teach it (not a member any more → refused upstream), and the
        // relay's own replay keeps it out after a restart.
        let auth = Arc::new(Mutex::new(RelayAuth::default()));
        auth.lock().unwrap().authorize("cR", vec![a_acct.clone(), b_acct.clone()], vec![]);
        auth.lock().unwrap().authorize("cS", vec![a_acct.clone(), b_acct.clone()], vec![]);
        auth.lock().unwrap().authorize_devices(&b_acct, std::slice::from_ref(&b_dev));
        rehydrate_learned_grants(&dir, &auth);
        let r = auth.lock().unwrap();
        assert!(!r.is_sibling_for(&rc, "cR"), "still out after a restart");
        assert!(r.is_sibling_for(&rc, "cS"));
        assert!(r.is_sibling_for(&ra2, "cR") && r.is_sibling_for(&both, "cR"));
        drop(r);
        // A remaining member vouching for it again brings it back.
        let mut a2 = auth.lock().unwrap();
        a2.teach_siblings("cR", std::slice::from_ref(&rc), &a_acct);
        assert!(a2.is_sibling_for(&rc, "cR"));
        drop(a2);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// One circle teaching many relays fills ITS OWN allowance only: another circle can still
    /// teach its relays, and the flat dial list never grows past its ceiling.
    #[test]
    fn learned_relays_are_accounted_per_circle() {
        let dir = std::env::temp_dir().join(format!("haven-learn-cap-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let junk: Vec<String> = (0..100).map(|n| format!("{:064x}", n + 1)).collect();
        save_learned_siblings(&dir, Some("cBad"), &junk);
        let by: std::collections::HashMap<_, _> = load_learned_siblings(&dir).into_iter().collect();
        assert_eq!(by["cBad"].len(), MAX_LEARNED_RELAYS_PER_CIRCLE, "one circle stops at its allowance");
        assert_eq!(by["cBad"][0], junk[0], "the earliest stay (nothing is evicted to make room)");
        // A different circle is unaffected by the first one's flood.
        let mine = "ee".repeat(32);
        save_learned_siblings(&dir, Some("cGood"), std::slice::from_ref(&mine));
        let by: std::collections::HashMap<_, _> = load_learned_siblings(&dir).into_iter().collect();
        assert_eq!(by["cGood"], vec![mine.clone()]);
        assert!(load_learned_relays(&dir).contains(&mine));
        assert!(load_learned_relays(&dir).len() <= MAX_LEARNED_RELAYS);
        // Many circles flooding cannot push the flat list past its ceiling.
        for c in 0..40 {
            let rs: Vec<String> = (0..16).map(|n| format!("{:064x}", 10_000 + c * 100 + n)).collect();
            save_learned_siblings(&dir, Some(&format!("c{c}")), &rs);
        }
        assert!(load_learned_relays(&dir).len() <= MAX_LEARNED_RELAYS);
        assert!(load_learned_relays(&dir).contains(&mine), "an admitted relay is never evicted");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Friends who each run their own relay and share ONE circle must not mirror each other's
    /// other circles. A sibling is registered per circle; it may replicate that circle's mailbox,
    /// never another's (read or listed), and a mesh pull never takes a mailbox we don't serve.
    #[test]
    fn a_sibling_replicates_only_the_circles_it_is_a_sibling_for() {
        let auth: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        let (b, a_relay) = ("bb".repeat(32), "aa".repeat(32));
        // B's relay serves B's private circle and the circle B shares with A (whose relay is a
        // sibling for the shared circle only).
        auth.lock().unwrap().authorize("private", vec![b.clone()], vec![]);
        auth.lock().unwrap().authorize("shared", vec![b.clone()], vec![a_relay.clone()]);
        let shared_key = format!("haven/mailbox/shared/{}", "01".repeat(32));
        let private_key = format!("haven/mailbox/private/{}", "02".repeat(32));
        let dm_key = format!("haven/mailbox/dm:{}-{}/{}", b, "cc".repeat(32), "03".repeat(32));
        assert!(!blob_forbidden(&auth, &a_relay, VERB_GET, &shared_key));
        assert!(blob_forbidden(&auth, &a_relay, VERB_GET, &private_key), "another circle's mailbox");
        assert!(blob_forbidden(&auth, &a_relay, VERB_LIST, "haven/mailbox/private/"));
        assert!(blob_forbidden(&auth, &a_relay, VERB_GET, &dm_key), "B's DMs are not the shared circle");
        // Broad listings stay allowed for mesh inventory, but carry only its circles.
        assert!(!blob_forbidden(&auth, &a_relay, VERB_AGES, "haven"));
        let a = auth.lock().unwrap();
        assert!(a.listing_visible(&a_relay, &shared_key));
        assert!(!a.listing_visible(&a_relay, &private_key));
        assert!(!a.listing_visible(&a_relay, &dm_key));
        assert!(a.listing_visible(&a_relay, "haven/media/img_x"), "media names no circle");
        // Members see their own circle's keys in a listing, as before.
        assert!(a.listing_visible(&b, &private_key));
        drop(a);
        // Pull side: never take a mailbox this relay doesn't serve.
        let dir = std::env::temp_dir().join(format!("haven-sibling-scope-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let peer = vec![(shared_key.clone(), 5), (private_key.clone(), 5), ("haven/media/img_x".to_string(), 5)];
        let serves = |c: &str| c == "shared";
        let want: Vec<String> = keys_to_pull(&dir, &peer, &Retention::default(), &serves).into_iter().map(|(k, _)| k).collect();
        assert_eq!(want, vec![shared_key.clone(), "haven/media/img_x".to_string()]);
        // Deauthorizing the shared circle ends the sibling relationship with it.
        auth.lock().unwrap().deauthorize("shared");
        assert!(blob_forbidden(&auth, &a_relay, VERB_GET, &shared_key));
        assert!(blob_forbidden(&auth, &a_relay, VERB_AGES, "haven"), "no longer a sibling for anything");
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ---- media scope markers ----------------------------------------------------------------

    #[test]
    fn media_scope_keys_parse() {
        let k = media_scope_key("img_1", "fam");
        assert_eq!(k, "haven/media/img_1.c/fam");
        assert_eq!(media_scope_marker(&k), Some(("img_1", "fam")));
        assert_eq!(key_circle(&k), Some("fam"));
        let dm = media_scope_key("img_1", "dm:aa-bb");
        assert_eq!(key_circle(&dm), Some("dm:aa-bb"));
        assert_eq!(media_ref(&k), Some("img_1"));
        assert_eq!(media_ref("haven/media/img_1"), Some("img_1"));
        assert_eq!(media_ref("haven/media/img_1.p/3"), Some("img_1"));
        assert_eq!(media_ref("haven/mailbox/fam/x"), None);
        assert_eq!(media_scope_marker("haven/media/img_1"), None);
        assert_eq!(media_scope_marker("haven/media/img_1.p/0"), None);
        assert_eq!(key_circle("haven/media/img_1.p/0"), None, "a chunk window names no circle");
    }

    /// B's relay serves B's private circle and the circle B shares with A; A's relay is a sibling for
    /// the shared circle only. Media scoped to the private circle never reaches A's relay — not in
    /// a listing, not through a pull from an older sibling that lists everything — while shared,
    /// reshared (scoped to both) and legacy (unscoped) media still replicate.
    #[test]
    fn a_sibling_never_replicates_media_scoped_to_a_circle_it_does_not_serve() {
        let (b, a_relay, a) = ("bb".repeat(32), "aa".repeat(32), "a1".repeat(32));
        let mut auth = RelayAuth::default();
        auth.authorize("private", vec![b.clone()], vec![]);
        auth.authorize("shared", vec![b.clone(), a.clone()], vec![a_relay.clone()]);
        let auth = Arc::new(Mutex::new(auth));

        let dir = std::env::temp_dir().join(format!("haven-media-scope-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let put = |k: &str, body: &[u8]| local_put(&dir, k, body).unwrap();
        // Private (chunked), shared, reshared into both, and a legacy ref with no marker at all.
        put(&media_scope_key("priv", "private"), MEDIA_SCOPE_BODY);
        put("haven/media/priv.p/0", b"w0");
        put("haven/media/priv", b"manifest");
        put(&media_scope_key("shr", "shared"), MEDIA_SCOPE_BODY);
        put("haven/media/shr", b"s");
        put(&media_scope_key("both", "private"), MEDIA_SCOPE_BODY);
        put(&media_scope_key("both", "shared"), MEDIA_SCOPE_BODY);
        put("haven/media/both", b"r");
        put("haven/media/legacy", b"l");

        // Serving side: A's relay's broad listing.
        let mut listed = local_list(&dir, "haven");
        listing_retain(&dir, &auth.lock().unwrap(), &a_relay, &mut listed, |k| k.as_str());
        listed.sort();
        assert_eq!(
            listed,
            vec![
                "haven/media/both".to_string(),
                "haven/media/both.c/shared".to_string(),
                "haven/media/legacy".to_string(),
                "haven/media/shr".to_string(),
                "haven/media/shr.c/shared".to_string(),
            ],
            "nothing of the private circle, not even its marker on a reshared ref"
        );
        // B (a member of both) sees all of it.
        let mut b_view = local_list(&dir, "haven");
        let n = b_view.len();
        listing_retain(&dir, &auth.lock().unwrap(), &b, &mut b_view, |k| k.as_str());
        assert_eq!(b_view.len(), n);
        // A sibling may not read another circle's marker; only members may write one.
        assert!(blob_forbidden(&auth, &a_relay, VERB_GET, &media_scope_key("priv", "private")));
        assert!(!blob_forbidden(&auth, &a_relay, VERB_GET, &media_scope_key("shr", "shared")));
        assert!(!blob_forbidden(&auth, &b, VERB_PUT, &media_scope_key("x", "private")));
        assert!(
            blob_forbidden(&auth, &a, VERB_PUT, &media_scope_key("x", "private")),
            "A (served here, but not in B's private circle) cannot scope media into it — that refusal \
             is how an uploader learns this relay is no destination for that circle"
        );
        assert!(!blob_forbidden(&auth, &a, VERB_PUT, &media_scope_key("x", "shared")));
        assert!(!blob_forbidden(&auth, &a, VERB_PUT, "haven/media/x"), "blob writes are unchanged");

        // Pull side: an OLDER sibling lists everything, markers included; A's relay (serving only
        // the shared circle) must take none of the private media.
        let a_dir = std::env::temp_dir().join(format!("haven-media-scope-a-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&a_dir);
        std::fs::create_dir_all(&a_dir).unwrap();
        // A ref A's relay already knows to be private (its marker is local) but the peer lists bare.
        local_put(&a_dir, &media_scope_key("known_priv", "private"), MEDIA_SCOPE_BODY).unwrap();
        let mut peer: Vec<(String, u64)> = local_list(&dir, "haven").into_iter().map(|k| (k, 5)).collect();
        peer.push(("haven/media/known_priv".to_string(), 5));
        let serves = |c: &str| c == "shared";
        let mut want: Vec<String> =
            keys_to_pull(&a_dir, &peer, &Retention::default(), &serves).into_iter().map(|(k, _)| k).collect();
        want.sort();
        assert_eq!(
            want,
            vec![
                "haven/media/both".to_string(),
                "haven/media/both.c/shared".to_string(),
                "haven/media/legacy".to_string(),
                "haven/media/shr".to_string(),
                "haven/media/shr.c/shared".to_string(),
            ]
        );
        // The private circle's own relay pulls it all (it serves that circle).
        let serves_both = |c: &str| c == "shared" || c == "private";
        let empty = std::env::temp_dir().join(format!("haven-media-scope-b2-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&empty);
        std::fs::create_dir_all(&empty).unwrap();
        assert_eq!(keys_to_pull(&empty, &peer, &Retention::default(), &serves_both).len(), peer.len());
        for d in [&dir, &a_dir, &empty] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    /// Over the wire: A's relay mesh-pulls from B's relay (iroh AGES + GET, the real pull loop) and
    /// ends up with the shared, reshared and legacy media — each scoped ref WITH its shared marker —
    /// and nothing of B's private circle.
    #[tokio::test]
    async fn mesh_pull_between_relays_honors_media_scope() {
        let b = haven_p2p::identity::Identity::generate();
        let rb = haven_p2p::identity::Identity::generate();
        let ra = haven_p2p::identity::Identity::generate();
        let hex = |id: &haven_p2p::identity::Identity| -> String {
            id.public().node_id_bytes().iter().map(|x| format!("{x:02x}")).collect()
        };
        let b_dir = std::env::temp_dir().join(format!("haven-scope-wire-b-{}", std::process::id()));
        let a_dir = std::env::temp_dir().join(format!("haven-scope-wire-a-{}", std::process::id()));
        for d in [&b_dir, &a_dir] {
            let _ = std::fs::remove_dir_all(d);
            std::fs::create_dir_all(d).unwrap();
        }
        let server = BlobServer::spawn(rb.node_secret_bytes(), b_dir.clone()).await.unwrap();
        server.authorize("private", vec![hex(&b)], vec![]);
        server.authorize("shared", vec![hex(&b)], vec![hex(&ra)]);
        let addr = server.local_dial_addr().await.unwrap();
        let bc = BlobClient::connect_addr(b.node_secret_bytes(), addr.clone()).await.unwrap();
        // The uploader's order: marker first, then the blob.
        for (r, circles) in [("priv", &["private"][..]), ("shr", &["shared"][..]), ("both", &["private", "shared"][..])] {
            for c in circles {
                bc.put(&media_scope_key(r, c), MEDIA_SCOPE_BODY).await.unwrap();
            }
            bc.put(&format!("haven/media/{r}"), r.as_bytes()).await.unwrap();
        }
        bc.put("haven/media/legacy", b"l").await.unwrap();

        let ac = BlobClient::connect_addr(ra.node_secret_bytes(), addr).await.unwrap();
        let serves = |c: &str| c == "shared";
        let pulled = pull_missing_from_peer(&a_dir, &ac, &Retention::default(), &serves, true).await;
        let mut held = local_list(&a_dir, "haven");
        held.sort();
        assert_eq!(
            held,
            vec![
                "haven/media/both".to_string(),
                "haven/media/both.c/shared".to_string(),
                "haven/media/legacy".to_string(),
                "haven/media/shr".to_string(),
                "haven/media/shr.c/shared".to_string(),
            ]
        );
        assert_eq!(pulled, 5);
        assert!(ac.get("haven/media/priv.c/private").await.is_err(), "another circle's marker is out of reach");
        for d in [&b_dir, &a_dir] {
            let _ = std::fs::remove_dir_all(d);
        }
    }

    /// Scope markers live as long as their blob: the media age sweep and the size cap never take
    /// one on its own (a live blob left without its marker would replicate to every sibling), and
    /// once the blob is gone its idle markers go too.
    #[test]
    fn media_retention_keeps_scope_markers_with_their_blob() {
        let day = 24 * 3600;
        let dir = retention_store(
            "media-scope-gc",
            &[
                ("haven/media/live", b"xxxx", 1 * day),
                ("haven/media/live.c/fam", MEDIA_SCOPE_BODY, 30 * day), // ancient marker, live blob
                ("haven/media/gone.c/fam", MEDIA_SCOPE_BODY, 30 * day), // orphan → pruned
                ("haven/media/uploading.c/fam", MEDIA_SCOPE_BODY, 0),   // blob not here YET → kept
            ],
        );
        let ret = Retention { media_max_age: Some(std::time::Duration::from_secs(7 * day)), ..Retention::default() };
        let stats = gc_sweep_with(&dir, &ret, GC_GRACE);
        assert_eq!(stats.media_deleted_age, 0, "no marker is aged out on its own");
        assert!(local_has(&dir, "haven/media/live.c/fam"));
        assert!(!local_has(&dir, "haven/media/gone.c/fam"), "an orphaned marker is pruned");
        assert!(local_has(&dir, "haven/media/uploading.c/fam"), "an upload in flight keeps its marker");
        assert_eq!(stats.media_bytes_total, 4, "markers are not counted as media");
        // The size cap evicts blobs only; the evicted blob's marker is then an orphan.
        let ret = Retention { media_max_bytes: Some(1), ..Retention::default() };
        let stats = gc_sweep_with(&dir, &ret, GC_GRACE);
        assert_eq!(stats.media_deleted_size, 1);
        assert!(!local_has(&dir, "haven/media/live"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ---- the pairing handshake: learning circles after the link ----------------------------

    fn learn_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("haven-learn-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// The authorization rule, clause by clause. Each rejected case here is a way the relay would
    /// otherwise become storage for people its operator never agreed to serve.
    #[test]
    fn learn_enforces_the_pairing_rule() {
        let mut auth = RelayAuth::default();
        let alice = "aa".repeat(32);
        let bob = "bb".repeat(32);
        let mallory = "cc".repeat(32);
        auth.authorize("default", vec![alice.clone()], vec![]);
        // Mallory is a legitimate user of this relay too — she is in a circle of her own. That is
        // what makes her the interesting attacker: she is PAIRED, so clause (1) doesn't stop her.
        auth.authorize("mal", vec![mallory.clone()], vec![]);

        // (1) an UNPAIRED caller is refused even though the wire gate would have caught them first.
        let nobody = "dd".repeat(32);
        assert!(auth.learn("free-storage", &nobody, &[nobody.clone()]).is_none());
        assert!(!auth.knows_circle("free-storage"));

        // (2) the enroller must name ITSELF — otherwise a trusted member could point the relay at a
        // circle of pure strangers and walk away.
        assert!(auth.learn("dm:a-b", &alice, &[bob.clone()]).is_none());

        // A NEW circle, anchored by the caller: accepted, and co-members come along.
        let set = auth.learn("dm:a-b", &alice, &[alice.clone(), bob.clone()]).expect("new circle");
        assert_eq!(set.len(), 2);
        assert!(auth.is_member_of("dm:a-b", &bob));

        // (3) an EXISTING circle may only be extended from the inside. Mallory is known to this
        // relay (we add her to a circle of her own below) but is not in dm:a-b, so she may not
        // insert herself into it — that would be reading someone else's mailbox by declaration.
        assert!(auth.learn("dm:a-b", &mallory, &[mallory.clone()]).is_none());
        assert!(!auth.is_member_of("dm:a-b", &mallory));
        // Nor may she extend the OPERATOR'S link-granted circle.
        assert!(auth.learn("default", &mallory, &[mallory.clone()]).is_none());
        assert!(!auth.is_member_of("default", &mallory));

        // A member of the circle may extend it, and learning is ADDITIVE — the operator's link
        // grant is never evicted by one device's partial view of the roster.
        assert!(auth.learn("default", &alice, &[alice.clone(), bob.clone()]).is_some());
        assert!(auth.is_member_of("default", &alice));
        assert!(auth.is_member_of("default", &bob));

        // Malformed ids and empty tags are refused outright.
        assert!(auth.learn("", &alice, &[alice.clone()]).is_none());
        assert!(auth.learn("x", &alice, &[alice.clone(), "nothex".into()]).is_none());
        assert!(auth.learn("x", &alice, &[alice.clone(), "aa".repeat(40)]).is_none());
    }

    /// A relay may not be minted into unbounded circles by one compromised-but-trusted member.
    #[test]
    fn learn_is_capped() {
        let mut auth = RelayAuth::default();
        let alice = "aa".repeat(32);
        auth.authorize("default", vec![alice.clone()], vec![]);
        let mut accepted = 0;
        for i in 0..(MAX_LEARNED_CIRCLES + 50) {
            if auth.learn(&format!("c{i}"), &alice, &[alice.clone()]).is_some() {
                accepted += 1;
            }
        }
        assert!(accepted < MAX_LEARNED_CIRCLES + 50, "circle minting must hit a cap");
        assert!(auth.circle_count() <= MAX_LEARNED_CIRCLES);
        // An over-long member list is refused rather than truncated silently.
        let many: Vec<String> =
            std::iter::once(alice.clone()).chain((0..MAX_ENROLL_MEMBERS).map(|i| format!("{:064x}", i))).collect();
        assert!(auth.learn("big", &alice, &many).is_none());
    }

    /// A learned circle must survive a restart, and must MERGE with (never be replaced by) the
    /// operator's link grants. A relay that forgot what it learned on every restart is the frozen
    /// relay again — and the Docker footgun re-applied the link on every container start.
    #[test]
    fn learned_grants_persist_and_merge_with_link_grants() {
        let dir = learn_dir("persist");
        let alice = "aa".repeat(32);
        let bob = "bb".repeat(32);

        // --- run 1: link grants "default", alice teaches it a new DM circle -------------
        let auth1: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        auth1.lock().unwrap().authorize("default", vec![alice.clone()], vec![]);
        let set = auth1.lock().unwrap().learn("dm:a-b", &alice, &[alice.clone(), bob.clone()]).unwrap();
        save_learned_grant(&dir, "dm:a-b", &set);
        // alice also widens the link circle to bob (she is in it, so she may).
        let set2 = auth1.lock().unwrap().learn("default", &alice, &[alice.clone(), bob.clone()]).unwrap();
        save_learned_grant(&dir, "default", &set2);

        // --- run 2: fresh process, link re-applied verbatim (the Docker case) ----------
        let auth2: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        auth2.lock().unwrap().authorize("default", vec![alice.clone()], vec![]);
        // Before the merge the restart has thrown bob out of "default" and forgotten dm:a-b —
        // exactly the regression this replay exists to prevent.
        assert!(!auth2.lock().unwrap().is_member_of("default", &bob));
        assert!(!auth2.lock().unwrap().knows_circle("dm:a-b"));
        rehydrate_learned_grants(&dir, &auth2);
        assert!(auth2.lock().unwrap().knows_circle("dm:a-b"), "learned circle survives restart");
        assert!(auth2.lock().unwrap().is_member_of("dm:a-b", &bob));
        assert!(auth2.lock().unwrap().is_member_of("default", &bob), "learned members merge into a link circle");
        assert!(auth2.lock().unwrap().is_member_of("default", &alice), "the link grant itself survives");

        // The grants file lives OUTSIDE `haven/`, so members can't read it and mesh sync can't
        // replicate one relay's policy into another's.
        assert!(dir.join(LEARNED_GRANTS_FILE).is_file());
        assert!(!dir.join("haven").join(LEARNED_GRANTS_FILE).exists());
        let mut keys = Vec::new();
        collect_keys(&dir, &dir.join("haven"), &mut keys);
        assert!(keys.is_empty(), "the grants file must not be enumerable as a store key");

        // A corrupt file degrades to "nothing learned", never to a startup failure.
        std::fs::write(dir.join(LEARNED_GRANTS_FILE), b"{ not json").unwrap();
        assert!(load_learned_grants(&dir).is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Only what `learn` ACCEPTED may reach the file — the persisted policy can never be wider than
    /// the live one, or a restart would grant what the gate refused.
    #[test]
    fn only_accepted_grants_are_persisted() {
        let dir = learn_dir("accepted");
        let alice = "aa".repeat(32);
        let mallory = "cc".repeat(32);
        let mut auth = RelayAuth::default();
        auth.authorize("default", vec![alice.clone()], vec![]);
        // mallory has never been served by this relay → refused, so nothing is written. The handler
        // only calls `save_learned_grant` with the set `learn` RETURNED, so a refusal cannot leave a
        // grant behind that a restart would then honour.
        assert!(auth.learn("mal", &mallory, &[mallory.clone()]).is_none());
        assert!(load_learned_grants(&dir).is_empty(), "a refused enroll persists nothing");
        assert!(!auth.knows_circle("mal"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ---- devroster union persistence: a restart must keep the WHOLE fleet authorized ---------

    /// The self-sync roster wire exactly as `haven-ffi::encode_roster` builds it (and as
    /// `tests/http_relay_probe.rs` drives it over HTTP): a `TAG_DEVICE_ROSTER` byte, then
    /// `lp(account_bundle) ‖ lp(device_list) ‖ u32(n_creds = 0)`.
    fn signed_roster_wire(
        account: &haven_p2p::identity::Identity,
        version: u64,
        devices: Vec<[u8; 32]>,
        revoked: Vec<[u8; 32]>,
    ) -> Vec<u8> {
        let dl = haven_p2p::device::DeviceList::signed(account, version, 1000, devices, revoked);
        let lp = |out: &mut Vec<u8>, b: &[u8]| {
            out.extend_from_slice(&(b.len() as u32).to_le_bytes());
            out.extend_from_slice(b);
        };
        let mut body = vec![TAG_DEVICE_ROSTER];
        lp(&mut body, &account.public().to_bytes());
        lp(&mut body, &dl.to_bytes());
        body.extend_from_slice(&0u32.to_le_bytes());
        body
    }

    /// Drive one devroster PUT exactly as BOTH transports do: verify (with rollback defense),
    /// store the blob when it wins, record the verified effect. Returns whether the blob was STORED
    /// (a version-losing but signed roster still expands the auth union, but its bytes never
    /// overwrite the newer blob, so it returns `false`).
    fn put_roster(dir: &Path, auth: &Arc<Mutex<RelayAuth>>, acct: &str, body: &[u8]) -> bool {
        match verify_devroster_put(dir, acct, body) {
            DevrosterPut::Store { account, devices, revoked } => {
                local_put(dir, &format!("{DEVROSTER_PREFIX}{acct}"), body).unwrap();
                record_devroster(dir, auth, &account, &devices, &revoked);
                true
            }
            DevrosterPut::AuthOnly { account, devices } => {
                // Newer blob stays put; still authorize the (newer-revoked-filtered) signed ids.
                if !devices.is_empty() {
                    record_devroster(dir, auth, &account, &devices, &[]);
                }
                false
            }
            DevrosterPut::Refused => false,
        }
    }

    /// Two devices each publish their OWN partial account-signed roster. The last writer's blob
    /// wholesale-replaces the first on disk — correct for the blob (a relay-merged roster could
    /// never carry a verifiable signature) — but the relay's AUTHORIZATION is the union, and the
    /// union must survive a restart. Before it was persisted, rehydrate replayed only the last
    /// writer's partial view, so the account's other device answered forbidden on every gate
    /// until its own heal re-published — a nightly-restart NAS relay broke half the fleet every
    /// morning.
    #[test]
    fn devroster_union_survives_restart_for_both_devices() {
        let dir = learn_dir("roster-union");
        let account = haven_p2p::identity::Identity::generate();
        let acct_hex = hex(&account.public().node_id_bytes());
        let (dev_a, dev_b) = ([0xA5u8; 32], [0xB6u8; 32]);
        let (a_hex, b_hex) = (hex(&dev_a), hex(&dev_b));

        // --- run 1: each device publishes its own PARTIAL roster (B's is newer → owns the disk).
        let auth1: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        assert!(put_roster(&dir, &auth1, &acct_hex, &signed_roster_wire(&account, 1, vec![dev_a], vec![])));
        assert!(put_roster(&dir, &auth1, &acct_hex, &signed_roster_wire(&account, 2, vec![dev_b], vec![])));
        // The stored blob is the last writer's alone — exactly the bug's setup.
        let stored =
            std::fs::read(safe_path(&dir, &format!("{DEVROSTER_PREFIX}{acct_hex}")).unwrap()).unwrap();
        let (_, stored_devices, _) = verify_devroster(&acct_hex, &stored).unwrap();
        assert_eq!(stored_devices, vec![b_hex.clone()], "last writer wholesale-replaced the blob");
        assert!(auth1.lock().unwrap().is_self_sync_owner(&acct_hex, &a_hex));
        assert!(auth1.lock().unwrap().is_self_sync_owner(&acct_hex, &b_hex));

        // --- run 2 (restart): fresh auth, link re-applied (ACCOUNT ids only), rehydrate.
        let auth2: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        auth2.lock().unwrap().authorize("fam", vec![acct_hex.clone()], vec![]);
        rehydrate_device_rosters(&dir, &auth2);

        // BOTH devices pass the self-sync gate AND the mailbox gate — not just the last writer.
        let self_key = format!("haven/self/{acct_hex}/state/x");
        for d in [&a_hex, &b_hex] {
            assert!(
                auth2.lock().unwrap().is_self_sync_owner(&acct_hex, d),
                "device {d} lost self-sync across the restart"
            );
            assert!(!blob_forbidden(&auth2, d, VERB_GET, &self_key));
            assert!(!blob_forbidden(&auth2, d, VERB_PUT, &self_key));
            assert!(
                !blob_forbidden(&auth2, d, VERB_GET, "haven/mailbox/fam/msg1"),
                "device {d} lost the mailbox across the restart"
            );
        }
        // A stranger still gets nothing — the union widens the fleet, never the world.
        assert!(blob_forbidden(&auth2, &"cc".repeat(32), VERB_GET, &self_key));

        // The union file lives OUTSIDE `haven/`, so members can't touch it over the wire and mesh
        // sync can't replicate one relay's authorization memory into another's.
        assert!(dir.join(DEVROSTER_DEVICES_FILE).is_file());
        let mut keys = Vec::new();
        collect_keys(&dir, &dir.join("haven"), &mut keys);
        assert!(
            !keys.iter().any(|k| k.contains(DEVROSTER_DEVICES_FILE)),
            "the union file must not be enumerable as a store key"
        );

        // A corrupt union file degrades to "last writer only", never to a startup failure.
        std::fs::write(dir.join(DEVROSTER_DEVICES_FILE), b"{ not json").unwrap();
        assert!(load_devroster_devices(&dir).is_empty());
        let auth3: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        rehydrate_device_rosters(&dir, &auth3);
        assert!(auth3.lock().unwrap().is_self_sync_owner(&acct_hex, &b_hex));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Explicit revocation must prune the persisted union — an additive-forever file would keep a
    /// revoked device authorized across restarts, which is exactly the rollback the signed
    /// `revoked` set exists to prevent. ABSENCE stays non-destructive: a device's partial roster
    /// never evicts its siblings; only the positive, account-signed revoked entry prunes.
    #[test]
    fn devroster_union_prunes_revoked_but_not_absent_devices() {
        let dir = learn_dir("roster-revoke");
        let account = haven_p2p::identity::Identity::generate();
        let acct_hex = hex(&account.public().node_id_bytes());
        let (dev_a, dev_b, dev_c) = ([1u8; 32], [2u8; 32], [3u8; 32]);
        let (a_hex, b_hex, c_hex) = (hex(&dev_a), hex(&dev_b), hex(&dev_c));
        let auth: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        auth.lock().unwrap().authorize("fam", vec![acct_hex.clone()], vec![]);

        // A and B union; A's ABSENCE from B's newer partial roster prunes nothing…
        assert!(put_roster(&dir, &auth, &acct_hex, &signed_roster_wire(&account, 1, vec![dev_a], vec![])));
        assert!(put_roster(&dir, &auth, &acct_hex, &signed_roster_wire(&account, 2, vec![dev_b], vec![])));
        assert!(auth.lock().unwrap().is_self_sync_owner(&acct_hex, &a_hex));

        // …but an explicit account-signed REVOCATION prunes A everywhere: the live gates…
        assert!(put_roster(&dir, &auth, &acct_hex, &signed_roster_wire(&account, 3, vec![dev_b], vec![dev_a])));
        assert!(!auth.lock().unwrap().is_self_sync_owner(&acct_hex, &a_hex));
        assert!(
            blob_forbidden(&auth, &a_hex, VERB_GET, "haven/mailbox/fam/msg1"),
            "a revoked device kept its mailbox access"
        );
        assert!(auth.lock().unwrap().is_self_sync_owner(&acct_hex, &b_hex));

        // …the persisted union…
        assert_eq!(load_devroster_devices(&dir), vec![(acct_hex.clone(), vec![b_hex.clone()])]);

        // …and a restart (neither the blob nor the union file may resurrect A).
        let auth2: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        rehydrate_device_rosters(&dir, &auth2);
        assert!(!auth2.lock().unwrap().is_self_sync_owner(&acct_hex, &a_hex));
        assert!(auth2.lock().unwrap().is_self_sync_owner(&acct_hex, &b_hex));

        // A revocation that arrived by MESH SYNC (blob landed on disk, never PUT here, so the
        // union file was never updated) still prunes on rehydrate — the stale union must not
        // resurrect a device the newest signed blob revokes.
        let synced = signed_roster_wire(&account, 4, vec![dev_c], vec![dev_a, dev_b]);
        std::fs::write(safe_path(&dir, &format!("{DEVROSTER_PREFIX}{acct_hex}")).unwrap(), &synced)
            .unwrap();
        let auth3: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        rehydrate_device_rosters(&dir, &auth3);
        assert!(auth3.lock().unwrap().is_self_sync_owner(&acct_hex, &c_hex));
        assert!(
            !auth3.lock().unwrap().is_self_sync_owner(&acct_hex, &b_hex),
            "a stale union resurrected a mesh-revoked device"
        );
        assert!(!auth3.lock().unwrap().is_self_sync_owner(&acct_hex, &a_hex));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Only what `verify_devroster_put` ACCEPTED reaches the union file — a forged or stale
    /// roster must not leave device ids behind that a restart would then honour. The write-side
    /// twin of `only_accepted_grants_are_persisted`.
    #[test]
    fn refused_roster_puts_persist_no_devices() {
        let dir = learn_dir("roster-refused");
        let auth: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        let account = haven_p2p::identity::Identity::generate();
        let acct_hex = hex(&account.public().node_id_bytes());
        let (dev_a, dev_b) = ([1u8; 32], [2u8; 32]);

        // Unsigned garbage → refused; nothing stored, nothing persisted.
        assert!(!put_roster(&dir, &auth, &acct_hex, b"POISONED-NOT-A-SIGNED-ROSTER"));
        assert!(!dir.join(DEVROSTER_DEVICES_FILE).exists(), "a refused PUT persisted a union");

        // A validly-signed but STALE replay (v1 after v2 revoked its device) never overwrites the
        // newer blob, and — crucially — its version-losing device id is NOT re-authorized because
        // the newer stored roster EXPLICITLY revokes it. So the blob isn't stored (`false`) and the
        // union keeps exactly v2's effect: a stale replay can never resurrect a revoked device.
        assert!(put_roster(&dir, &auth, &acct_hex, &signed_roster_wire(&account, 2, vec![dev_b], vec![dev_a])));
        assert!(!put_roster(&dir, &auth, &acct_hex, &signed_roster_wire(&account, 1, vec![dev_a], vec![])));
        assert_eq!(load_devroster_devices(&dir), vec![(acct_hex.clone(), vec![hex(&dev_b)])]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The linked-device lockout (the live bug): a device that comes ONLINE at a relay AFTER a
    /// sibling published a higher-versioned account roster there could never get authorized for
    /// CUSTOM circles. The relay maps device→account only from the account-signed roster; the
    /// sibling's newer roster (its own device set) wins the version race and OMITS the late device,
    /// and the late device's own signed PUT LOSES the rollback check — yet it can't self-heal
    /// (devroster GET is member-gated and it isn't a member yet). Fix: a version-LOSING but
    /// account-signed PUT still contributes its listed device ids to the auth union (the signature
    /// proves they belong to the account), while the newer blob stays stored. ABSENCE — not
    /// revocation — is why the late device was missing, so it must be admitted.
    #[test]
    fn version_losing_signed_roster_still_authorizes_its_devices() {
        let dir = learn_dir("roster-late-join");
        let account = haven_p2p::identity::Identity::generate();
        let acct_hex = hex(&account.public().node_id_bytes());
        let (dev_b, dev_c) = ([0xB1u8; 32], [0xC2u8; 32]);
        let (b_hex, c_hex) = (hex(&dev_b), hex(&dev_c));
        let auth: Arc<Mutex<RelayAuth>> = Arc::new(Mutex::new(RelayAuth::default()));
        auth.lock().unwrap().authorize("fam", vec![acct_hex.clone()], vec![]);

        // Sibling B publishes the HIGHER-versioned roster first (its own device set, omitting C).
        assert!(put_roster(&dir, &auth, &acct_hex, &signed_roster_wire(&account, 2, vec![dev_b], vec![])));

        // Late device C publishes its OWN account-signed roster, but at a LOWER version → it loses
        // the rollback race, so the stored blob must stay B's v2 (never downgraded)…
        assert!(!put_roster(&dir, &auth, &acct_hex, &signed_roster_wire(&account, 1, vec![dev_c], vec![])));
        let stored =
            std::fs::read(safe_path(&dir, &format!("{DEVROSTER_PREFIX}{acct_hex}")).unwrap()).unwrap();
        let (_, stored_devices, _) = verify_devroster(&acct_hex, &stored).unwrap();
        assert_eq!(stored_devices, vec![b_hex.clone()], "a version-losing PUT must not downgrade the blob");

        // …yet BOTH B and C are now authorized — C escaped the chicken-and-egg lockout via its own
        // signed (but version-losing) PUT. Self-sync owner gate AND the custom-circle mailbox gate.
        let self_key = format!("haven/self/{acct_hex}/state/x");
        for d in [&b_hex, &c_hex] {
            assert!(auth.lock().unwrap().is_self_sync_owner(&acct_hex, d), "device {d} is not a self-sync owner");
            assert!(!blob_forbidden(&auth, d, VERB_GET, &self_key), "device {d} blocked from its self slot");
            assert!(!blob_forbidden(&auth, d, VERB_PUT, &self_key), "device {d} blocked from its self slot");
            assert!(
                !blob_forbidden(&auth, d, VERB_GET, "haven/mailbox/fam/msg1"),
                "device {d} blocked from the custom-circle mailbox"
            );
        }

        // The union PERSISTS both, so a restart keeps C authorized without a re-publish.
        assert_eq!(load_devroster_devices(&dir), vec![(acct_hex.clone(), vec![b_hex.clone(), c_hex.clone()])]);

        // A stranger still gets nothing — the union widens the fleet, never the world.
        assert!(blob_forbidden(&auth, &"dd".repeat(32), VERB_GET, &self_key));

        // An UNSIGNED older body contributes nothing (Refused, not AuthOnly).
        assert!(!put_roster(&dir, &auth, &acct_hex, b"POISONED-NOT-A-SIGNED-ROSTER"));

        // A WRONG-ACCOUNT older roster (validly self-signed, but by a DIFFERENT account, PUT under
        // acct's key) contributes nothing: the signature does not vouch for `acct`'s devices.
        let intruder = haven_p2p::identity::Identity::generate();
        let dev_x = [0x99u8; 32];
        let x_hex = hex(&dev_x);
        assert!(!put_roster(&dir, &auth, &acct_hex, &signed_roster_wire(&intruder, 1, vec![dev_x], vec![])));
        assert!(
            !auth.lock().unwrap().is_self_sync_owner(&acct_hex, &x_hex),
            "a wrong-account roster authorized a device it does not own"
        );
        // Union unchanged — still exactly {B, C}.
        assert_eq!(load_devroster_devices(&dir), vec![(acct_hex.clone(), vec![b_hex.clone(), c_hex.clone()])]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    // --- mailbox control plane (relay announces + live-lane call frames) -------------------

    const R1: &str = "1111111111111111111111111111111111111111111111111111111111111111";
    const R2: &str = "2222222222222222222222222222222222222222222222222222222222222222";

    fn announce(circle: &str, relay: &str, i: usize) -> String {
        format!("haven/mailbox/{circle}/__relay__/{relay}/{i:064x}")
    }

    fn live(circle: &str, i: usize) -> String {
        format!("haven/mailbox/{circle}/__live__/{R1}/{i:064x}")
    }

    #[test]
    fn control_class_matches_exactly_the_shapes_the_apps_write() {
        assert_eq!(control_class(&announce("c1X", R1, 1)), Some(ControlClass::Announce));
        assert_eq!(control_class(&announce("dm:a-b", R1, 1)), Some(ControlClass::Announce));
        assert_eq!(control_class(&live("default", 1)), Some(ControlClass::Live));
        for not in [
            "haven/mailbox/c1X/abcd",                          // a post
            "haven/mailbox/default/__hello__/a/b/c",           // a hello
            "haven/mailbox/c1X/__relay__/r",                   // too short
            "haven/mailbox/c1X/__relay__/r/id/extra",          // too long
            "haven/mailbox/c1X/__relay__//id",                 // empty component
            "haven/media/__relay__/r/id",                      // not the mailbox
            "haven/mailbox/__relay__/x/y/z",                   // `__relay__` as the circle
        ] {
            assert_eq!(control_class(not), None, "{not}");
        }
    }

    /// The immortality bug: every Apple device TOUCHes every key it has ingested, announces and
    /// call frames included, so the relay's idle clock never ran for them. A TOUCH / HAS still
    /// reports them held (no re-PUT invited) but leaves their age alone; posts still refresh.
    #[test]
    fn touch_and_has_never_refresh_control_entries() {
        let a = announce("fam", R1, 1);
        let l = live("fam", 1);
        let post = "haven/mailbox/fam/post".to_string();
        let day = 24 * 3600;
        let dir = retention_store("touch-control", &[(&a, b"x", 5 * day), (&l, b"x", 5 * day), (&post, b"x", 5 * day)]);
        let misses = local_touch(&dir, &[a.clone(), l.clone(), post.clone()], None);
        assert!(misses.is_empty(), "all three are held: {misses:?}");
        let ages: HashMap<String, u64> = local_list_ages(&dir, "haven/mailbox/").into_iter().collect();
        assert!(ages[&a] >= 5 * day, "a TOUCH must not refresh a relay announce");
        assert!(ages[&l] >= 5 * day, "a TOUCH must not refresh a call frame");
        assert!(ages[&post] < 60, "a post is refreshed as before");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn control_sweep_keeps_newest_announces_and_drops_stale_call_frames() {
        let (h, day) = (3600u64, 24 * 3600u64);
        let mut entries: Vec<(String, u64)> = Vec::new();
        // fam/R1: 12 announces, ages 3..14 days → only the newest ANNOUNCE_KEEP survive.
        for i in 0..12 {
            entries.push((announce("fam", R1, i), (3 + i as u64) * day));
        }
        // fam/R2: one announce idle 40 days (past the mailbox TTL) — the newest of its group,
        // so it stays: it is how an away member learns R2's current front door.
        entries.push((announce("fam", R2, 0), 40 * day));
        // dm/R1: a burst of 9 within the fresh window → all kept.
        for i in 0..9 {
            entries.push((announce("dm:a-b", R1, i), h * (1 + i as u64)));
        }
        // Call frames: 10 min (kept) vs 2 h (gone).
        entries.push((live("fam", 1), 600));
        entries.push((live("fam", 2), 2 * h));
        // Posts and hellos are not control-plane: only the mailbox TTL applies to them.
        entries.push(("haven/mailbox/fam/post-old".to_string(), 10 * day));
        entries.push(("haven/mailbox/default/__hello__/a/b/c".to_string(), 10 * day));
        let refs: Vec<(&str, &[u8], u64)> = entries.iter().map(|(k, a)| (k.as_str(), b"x".as_slice(), *a)).collect();
        let dir = retention_store("control-sweep", &refs);

        let stats = gc_sweep_with(&dir, &Retention::default(), GC_GRACE);
        assert_eq!(stats.control_deleted, (12 - ANNOUNCE_KEEP) + 1);
        assert_eq!(stats.mailbox_deleted, 0, "nothing else was past the 30-day TTL");
        let held: HashSet<String> = local_list(&dir, "haven/mailbox/").into_iter().collect();
        for i in 0..12 {
            assert_eq!(held.contains(&announce("fam", R1, i)), i < ANNOUNCE_KEEP, "fam/R1 #{i}");
        }
        assert!(held.contains(&announce("fam", R2, 0)), "the newest announce outlives the mailbox TTL");
        for i in 0..9 {
            assert!(held.contains(&announce("dm:a-b", R1, i)), "fresh announce #{i}");
        }
        assert!(held.contains(&live("fam", 1)) && !held.contains(&live("fam", 2)));
        assert!(held.contains("haven/mailbox/fam/post-old"));
        assert!(held.contains("haven/mailbox/default/__hello__/a/b/c"));
        // Idempotent: a second pass finds nothing more.
        assert_eq!(gc_sweep_with(&dir, &Retention::default(), GC_GRACE).control_deleted, 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The resurrection loop: a sibling that still refreshes superseded announces on TOUCH
    /// advertises all of them as fresh; we used to pull every one back, sweep it, pull it again.
    /// Now a pass takes only its newest ANNOUNCE_KEEP per (circle, relay) and call frames young
    /// enough to matter — and once we hold those, later passes pull NOTHING.
    #[test]
    fn mesh_pull_takes_only_newest_announces_and_young_call_frames() {
        let dir = std::env::temp_dir().join(format!("haven-control-pull-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut peer: Vec<(String, u64)> = Vec::new();
        for i in 0..1000 {
            peer.push((announce("fam", R1, i), 300 + (i as u64 % 7))); // all TOUCH-fresh
        }
        peer.push((announce("fam", R2, 0), 50 * 24 * 3600)); // lone, old: still the newest of R2
        peer.push((live("fam", 1), 30));
        peer.push((live("fam", 2), LIVE_PULL_MAX_AGE.as_secs() + 1));
        peer.push(("haven/mailbox/fam/post".to_string(), 60));
        let first = keys_to_pull(&dir, &peer, &Retention::default(), &|_| true);
        let n_r1 = first.iter().filter(|(k, _)| k.contains(&format!("/__relay__/{R1}/"))).count();
        assert_eq!(n_r1, ANNOUNCE_KEEP);
        assert!(first.iter().any(|(k, _)| *k == announce("fam", R2, 0)));
        assert!(first.iter().any(|(k, _)| *k == live("fam", 1)));
        assert!(!first.iter().any(|(k, _)| *k == live("fam", 2)));
        assert!(first.iter().any(|(k, _)| k == "haven/mailbox/fam/post"));
        assert_eq!(first.len(), ANNOUNCE_KEEP + 3);
        // Land them (as the pass would), sweep, and ask again: steady state is zero pulls.
        for (k, age) in &first {
            local_put(&dir, k, b"x").unwrap();
            backdate(&safe_path(&dir, k).unwrap(), *age);
        }
        for _ in 0..5 {
            gc_sweep_with(&dir, &Retention::default(), GC_GRACE);
            let again = keys_to_pull(&dir, &peer, &Retention::default(), &|_| true);
            assert!(again.is_empty(), "a quiet mesh pass must pull nothing: {again:?}");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The write rate of a relay announce is pinned app-side by its key (a hash of the PLAINTEXT
    /// — `RelayAnnounceKey`): re-announcing an unchanged relay N times is one overwrite of one
    /// entry, so N quiet ticks leave the store exactly as they found it.
    #[test]
    fn repeated_unchanged_announces_never_grow_the_store() {
        let dir = std::env::temp_dir().join(format!("haven-announce-rate-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let key = announce("fam", R1, 7);
        for _ in 0..50 {
            local_put(&dir, &key, b"sealed-announce").unwrap();
        }
        assert_eq!(local_list(&dir, "haven/mailbox/"), vec![key]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn touch_batches_fit_the_relay_limit_and_cover_every_key() {
        assert_eq!(touch_batches(&[]).len(), 1, "an empty TOUCH is still one request");
        let keys: Vec<String> = (0..10_000).map(|i| format!("haven/mailbox/fam/{i:064x}")).collect();
        let batches = touch_batches(&keys);
        assert!(batches.len() >= 3);
        for b in &batches {
            assert!(!b.is_empty());
            assert!(b.join("\n").len() as u64 <= MAX_TOUCH_BODY);
        }
        let joined: Vec<String> = batches.iter().flat_map(|b| b.iter().cloned()).collect();
        assert_eq!(joined, keys);
        let small: Vec<String> = keys[..10].to_vec();
        assert_eq!(touch_batches(&small), vec![small.as_slice()]);
    }


    /// Writes `haven/media/<key>` and sets how long ago it was last used.
    fn media_file(dir: &Path, key: &str, len: usize, idle_secs: u64) -> PathBuf {
        let path = safe_path(dir, &format!("{MEDIA_PREFIX}{key}")).unwrap();
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, vec![0u8; len]).unwrap();
        let then = std::time::SystemTime::now() - std::time::Duration::from_secs(idle_secs);
        std::fs::File::options().write(true).open(&path).unwrap().set_modified(then).unwrap();
        path
    }

    /// A video is its manifest and its chunk windows. The windows are written first, so they are
    /// the oldest files: limits applied one file at a time deleted a window and kept the manifest,
    /// and the browser got 404 for chunk 1 for ever.
    #[test]
    fn the_age_and_size_limits_never_leave_half_a_video() {
        let day = 24 * 3600;
        let dir = std::env::temp_dir().join(format!("haven-whole-media-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let clip = |name: &str, window_age: u64, manifest_age: u64| {
            [
                media_file(&dir, &format!("{name}.p/0"), 100, window_age),
                media_file(&dir, &format!("{name}.p/1"), 100, window_age),
                media_file(&dir, name, 10, manifest_age),
            ]
        };
        let all = |files: &[PathBuf]| files.iter().all(|p| p.is_file());
        let none = |files: &[PathBuf]| files.iter().all(|p| !p.is_file());
        // Age: one file used lately keeps the whole item; nothing used lately takes all of it.
        let used = clip("vid_used", 40 * day, day);
        let unused = clip("vid_unused", 40 * day, 35 * day);
        let mut ret = Retention { media_max_age: Some(std::time::Duration::from_secs(30 * day)), ..Retention::default() };
        plant_gc_markers(&dir, &ret, std::time::Duration::ZERO);
        gc_sweep_with(&dir, &ret, std::time::Duration::ZERO);
        let stats = gc_sweep_with(&dir, &ret, std::time::Duration::ZERO);
        assert!(all(&used), "a video in use keeps its old windows");
        assert!(none(&unused), "an unused one goes whole");
        assert!(stats.media_bytes_total == 210, "{stats:?}");
        // Size: the longest-unused item goes whole, even to free a few bytes.
        let newer = clip("vid_newer", 60, 60);
        ret = Retention { media_max_bytes: Some(400), ..Retention::default() };
        let stats = gc_sweep_with(&dir, &ret, std::time::Duration::ZERO);
        assert_eq!((stats.media_deleted_size, none(&used), all(&newer)), (3, true, true), "{stats:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Opening media is using it. The stamp moves at most once a day, so it is not a record of when
    /// anyone read it.
    #[test]
    fn a_read_keeps_media_alive_and_stamps_it_no_finer_than_a_day() {
        let dir = std::env::temp_dir().join(format!("haven-read-media-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let stale = media_file(&dir, "img_stale", 10, 29 * 24 * 3600);
        let recent = media_file(&dir, "img_recent", 10, 3600);
        let before = std::fs::metadata(&recent).unwrap().modified().unwrap();
        note_media_read(&stale, "haven/media/img_stale");
        note_media_read(&recent, "haven/media/img_recent");
        assert!(idle_age_secs(&stale) < 60, "a read of month-old media restarts its clock");
        assert_eq!(std::fs::metadata(&recent).unwrap().modified().unwrap(), before, "read within the day: nothing written");
        let envelope = media_file(&dir, "x", 1, 0).with_file_name("mail");
        std::fs::write(&envelope, b"m").unwrap();
        std::fs::File::options().write(true).open(&envelope).unwrap()
            .set_modified(std::time::SystemTime::now() - std::time::Duration::from_secs(5 * 24 * 3600)).unwrap();
        note_media_read(&envelope, "haven/mailbox/fam/mail");
        assert!(idle_age_secs(&envelope) > 4 * 24 * 3600, "reading mail is not what keeps mail");
        let _ = std::fs::remove_dir_all(&dir);
    }
}

// Unix only: it measures with getrusage, and on Windows that kept every other test here from building.
#[cfg(all(test, unix))]
#[path = "blobstore_bench.rs"]
mod bench;

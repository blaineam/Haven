//! Durable record of a half-finished chunked media transfer, so a 99%-complete download survives a
//! relaunch instead of restarting from chunk 0. Port of the iOS `ReassemblyStore`.
//!
//! A serve is slow by construction — 32 KB chunks, a seal each — so a 50 MB video is ~1,600 chunks
//! and interruptions are the norm, not the exception. Before this, every one of them threw the whole
//! transfer away: the desktop receive path accumulated chunks in a `HashMap<u32, Vec<u8>>` in RAM and
//! only touched disk once the LAST chunk arrived, so a process exit, a dropped link, or the 1 GB
//! in-memory cap silently discarded everything. That is why large media "never loaded" here — it
//! wasn't failing once, it was restarting forever.
//!
//! Two changes make resume real, and this module is the second. Chunk N's plaintext is now written
//! POSITIONALLY at offset N × chunkSize, so the partial is a valid sparse file with holes in exactly
//! the right places; this index remembers, across launches, WHICH holes.
//!
//! Bounded on three axes so it can't become the next unbounded-state leak (this codebase has already
//! lost a machine to one):
//!   * a partial with no progress in [`EXPIRY_SECS`] expires — its bytes and its record both go
//!   * the index is capped at [`MAX_RECORDS`], oldest-progress evicted first
//!   * a record whose part file has vanished is DROPPED, never resumed into: a bitmap without the
//!     bytes it describes is a lie, and resuming on it would leave permanent holes
//!
//! A partial can never be mistaken for a complete blob: it lives at `incoming_p2p_<bare id>.part`,
//! which is not a name `LocalMedia::has` (or any storage key) can produce.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

/// A transfer nobody has fed in a day is one whose sender is gone; its bytes are unaccountable disk.
pub const EXPIRY_SECS: u64 = 24 * 3600;

/// Cap on how many half-finished transfers we track at once. A peer that starts thousands of
/// transfers we never finish must not grow this without limit.
pub const MAX_RECORDS: usize = 512;

/// The bitmap is rewritten as chunks land — at hundreds of chunks a second, saving on every one
/// would be pure write churn. Debounced instead. Persisted progress may therefore LAG the file by up
/// to this interval, which is safe in exactly ONE direction: understating what we have costs a few
/// re-sent chunks (a positional rewrite of identical bytes), while overstating it would leave a
/// permanent hole. Nothing here may record a chunk before its bytes are on disk.
const SAVE_INTERVAL_SECS: u64 = 2;

fn now_secs() -> u64 {
    web_time::SystemTime::now()
        .duration_since(web_time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// One in-progress reassembly.
#[derive(Clone, Debug)]
pub struct Reassembly {
    /// The part file's NAME, not its path — the media dir moves between installs and platforms, so
    /// an absolute path persisted today may not resolve tomorrow. Rejoined with the index's `dir`.
    pub part: String,
    pub total: u32,
    /// Indices whose plaintext is CONFIRMED on disk.
    pub got: HashSet<u32>,
    /// Epoch seconds of the last chunk written — drives the [`EXPIRY_SECS`] abandonment sweep.
    pub updated: u64,
}

impl Reassembly {
    pub fn is_complete(&self) -> bool {
        self.got.len() as u32 >= self.total
    }
}

/// The persisted set of in-progress reassemblies, keyed by ref.
///
/// Lives in `DynState` behind the engine's state mutex, and persists as one line-delimited text file
/// alongside `mailbox-seen.txt` / `notified.txt` / `media-backed-up.txt` — the idiom this engine
/// already uses for exactly this kind of "cursor that must survive a restart" state.
#[derive(Default)]
pub struct ReassemblyIndex {
    /// The `media-reassembly.txt` path. Empty on a `Default` instance (never persisted) — see `save`.
    path: PathBuf,
    /// The media dir the part names resolve against.
    dir: PathBuf,
    records: HashMap<String, Reassembly>,
    last_save_secs: u64,
    dirty: bool,
}

impl ReassemblyIndex {
    /// Load the persisted transfers, dropping every one that can no longer be resumed into, and
    /// deleting the bytes of the ones that expired. Call once at engine construction.
    pub fn load(path: PathBuf, dir: PathBuf) -> Self {
        let mut me = Self { path, dir, ..Default::default() };
        if let Ok(text) = crate::fs::read_to_string(&me.path) {
            for line in text.lines() {
                if let Some((reference, rec)) = parse_line(line) {
                    me.records.insert(reference, rec);
                }
            }
        }
        me.expire();
        me
    }

    /// Drop every record we must not resume into, deleting its bytes: expired (no progress in
    /// [`EXPIRY_SECS`]) or orphaned (its part file is gone). Returns how many were dropped.
    ///
    /// Run at load AND before each orphan sweep, so `live_parts` never names a file the sweep should
    /// have reclaimed and the sweep never reclaims a file a record still points at.
    pub fn expire(&mut self) -> usize {
        let cutoff = now_secs().saturating_sub(EXPIRY_SECS);
        let dir = self.dir.clone();
        let mut dropped = Vec::new();
        for (reference, r) in self.records.iter() {
            if !part_name_is_safe(&r.part) {
                dropped.push(reference.clone()); // never join or delete an unvetted name
                continue;
            }
            let p = dir.join(&r.part);
            let exists = crate::fs::exists(&p);
            if !exists || r.updated < cutoff {
                if exists {
                    let _ = crate::fs::remove_file(&p);
                }
                dropped.push(reference.clone());
            }
        }
        for reference in &dropped {
            self.records.remove(reference);
        }
        if !dropped.is_empty() {
            self.dirty = true;
            self.save();
        }
        dropped.len()
    }

    pub fn get(&self, reference: &str) -> Option<&Reassembly> {
        self.records.get(reference)
    }

    /// Every live part-file name with when it last made progress — what the orphan sweep must NOT
    /// reclaim. Keyed by NAME because that is what the sweep sees walking the media dir.
    pub fn live_parts(&self) -> HashMap<String, u64> {
        self.records.iter().map(|(_, r)| (r.part.clone(), r.updated)).collect()
    }

    /// Register a transfer that is starting, or hand back the one already in flight (which is what a
    /// resumed transfer's first chunk hits). Returns `(part name, true if this call created it)` —
    /// the caller creates/truncates the part file only when it is new, so a RESUMED transfer never
    /// truncates away the 99% it already has.
    ///
    /// A `total` that disagrees with the record's restarts the transfer: the bitmap indexes a
    /// different chunking of different bytes, so honouring it would leave permanent holes.
    pub fn begin(&mut self, reference: &str, part: String, total: u32) -> (String, bool) {
        if let Some(r) = self.records.get(reference) {
            if r.total == total {
                return (r.part.clone(), false);
            }
        }
        self.records.insert(
            reference.to_string(),
            Reassembly { part: part.clone(), total, got: HashSet::new(), updated: now_secs() },
        );
        self.enforce_cap();
        self.dirty = true;
        self.save_now();
        (part, true)
    }

    /// Record that chunk `index`'s bytes are ON DISK. Returns `Some(true)` once every chunk is in.
    ///
    /// Called only AFTER the positional write succeeded — see the note on `SAVE_INTERVAL_SECS`: the
    /// persisted bitmap may lag reality, but it must never lead it.
    pub fn mark(&mut self, reference: &str, index: u32) -> Option<bool> {
        let r = self.records.get_mut(reference)?;
        if index >= r.total {
            return Some(false);
        }
        r.got.insert(index);
        r.updated = now_secs();
        let complete = r.is_complete();
        self.dirty = true;
        if complete {
            self.save_now();
        } else {
            self.save();
        }
        Some(complete)
    }

    /// Forget a transfer — adopted, or its partial rejected — and flush immediately, so a relaunch
    /// never resurrects a reassembly whose bytes are already in place (or already thrown away).
    pub fn clear(&mut self, reference: &str) -> Option<Reassembly> {
        let gone = self.records.remove(reference)?;
        self.dirty = true;
        self.save_now();
        Some(gone)
    }

    /// How many chunks we hold for `reference` — the progress signal the frame-33 fallback watches.
    pub fn progress(&self, reference: &str) -> Option<u32> {
        self.records.get(reference).map(|r| r.got.len() as u32)
    }

    /// The `(total, bitmap)` for a resume ask, or `None` when there is nothing to resume — no
    /// record, or one with no chunks yet, in which case the caller must send a plain frame 3 so the
    /// common path stays byte-for-byte compatible with every peer in the field.
    pub fn resume_hint(&self, reference: &str) -> Option<(u32, HashSet<u32>)> {
        let r = self.records.get(reference)?;
        if r.got.is_empty() || r.total == 0 {
            return None;
        }
        Some((r.total, r.got.clone()))
    }

    /// Oldest progress goes first once we're over [`MAX_RECORDS`].
    fn enforce_cap(&mut self) {
        if self.records.len() <= MAX_RECORDS {
            return;
        }
        let mut by_age: Vec<(String, u64)> =
            self.records.iter().map(|(k, r)| (k.clone(), r.updated)).collect();
        by_age.sort_by_key(|(_, t)| *t);
        for (reference, _) in by_age.into_iter().take(self.records.len() - MAX_RECORDS) {
            if let Some(r) = self.records.remove(&reference) {
                let _ = crate::fs::remove_file(self.dir.join(&r.part));
            }
        }
    }

    /// Debounced write — see [`SAVE_INTERVAL_SECS`].
    fn save(&mut self) {
        if now_secs().saturating_sub(self.last_save_secs) < SAVE_INTERVAL_SECS {
            return;
        }
        self.save_now();
    }

    fn save_now(&mut self) {
        if !self.dirty || self.path.as_os_str().is_empty() {
            return;
        }
        self.dirty = false;
        self.last_save_secs = now_secs();
        let body: Vec<String> =
            self.records.iter().map(|(reference, r)| encode_line(reference, r)).collect();
        let _ = crate::fs::write(&self.path, body.join("\n"));
    }

    /// Flush whatever the debounce is still holding. Cheap and idempotent.
    pub fn flush(&mut self) {
        self.save_now();
    }
}

// ---- Line format ----------------------------------------------------------------------------
// `<ref>\t<part name>\t<total>\t<updated secs>\t<bitmap hex>` — one line per transfer, matching the
// engine's other line-delimited cursors. Tab-separated because a ref may contain ':' (`v:`/`dm:`)
// but never a tab or a newline. A line that doesn't parse is dropped, not guessed at.

fn encode_line(reference: &str, r: &Reassembly) -> String {
    let bits = crate::wire::bitmap(&r.got, r.total);
    let hex: String = bits.iter().map(|b| format!("{b:02x}")).collect();
    format!("{}\t{}\t{}\t{}\t{}", reference, r.part, r.total, r.updated, hex)
}

/// `incoming_p2p_<[A-Za-z0-9_-]+>.part` — a single path component, never a path.
fn part_name_is_safe(part: &str) -> bool {
    let Some(stem) = part.strip_prefix("incoming_p2p_").and_then(|r| r.strip_suffix(".part")) else { return false };
    !stem.is_empty() && stem.len() <= 200 && stem.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn parse_line(line: &str) -> Option<(String, Reassembly)> {
    let mut f = line.split('\t');
    let reference = f.next()?.to_string();
    let part = f.next()?.to_string();
    let total: u32 = f.next()?.parse().ok()?;
    let updated: u64 = f.next()?.parse().ok()?;
    let hex = f.next()?;
    // Same bounds a PEER's frame 33 gets, applied to our own file too: a corrupt or hand-edited line
    // must not be able to make us allocate a half-gigabyte bitmap at startup.
    // The part name is only ever `incoming_p2p_<stem>.part` and gets joined to the media dir (and
    // possibly deleted): refuse anything with a separator or traversal, whatever the file says.
    if !part_name_is_safe(&part) || !haven_p2p::mediaref::is_safe(&reference) {
        return None;
    }
    if reference.is_empty() || part.is_empty() || total == 0 || total > crate::wire::MAX_RESUME_CHUNKS {
        return None;
    }
    if hex.len() != ((total as usize + 7) / 8) * 2 {
        return None;
    }
    let mut bits = Vec::with_capacity(hex.len() / 2);
    for i in (0..hex.len()).step_by(2) {
        bits.push(u8::from_str_radix(hex.get(i..i + 2)?, 16).ok()?);
    }
    Some((reference, Reassembly { part, total, got: crate::wire::bitmap_indices(&bits, total), updated }))
}

// ---- The UPLOAD side of resume ------------------------------------------------------------------
//
// Everything above resumes a chunked DOWNLOAD. This half resumes a chunked UPLOAD, which fails in a
// different way and needs a guard the download side does not.
//
// Why resume at all: a large sealed video rides as 8 MB windows written IN ORDER to
// `haven/media/<ref>.p/<i>`, then an `HVCHUNK1` manifest at `haven/media/<ref>`. The uploader used to
// re-send every window from 0 on each attempt. On a phone, leaving the app IS an interruption, so
// past a certain size the upload could never finish: each retry discarded what the last achieved, and
// the blob was simply larger than one uninterrupted session could push. That is the difference
// between "slow" and "never". Desktop is interrupted less often, but a laptop lid, a sleep, or a
// dropped link produce exactly the same non-convergence, and the wire format is shared — a window
// this machine already pushed is a window an iPhone must not push again either.
//
// Why the probe is a PREFIX scan: windows are written strictly in order and the loop stops at the
// first failure, so a destination's progress is always a PREFIX — never a hole in the middle. Probing
// sequentially and stopping at the first miss costs exactly (skipped + 1) probes, i.e. ONE when there
// is no prior progress. That is what keeps it affordable on destinations (S3, the relay's HTTP
// interface) whose only existence check is a full GET.
//
// Why a probe is NOT enough — the correctness half, and it is not optional. Sealing is NOT
// byte-stable. The envelope carries per-recipient key material (so its length moves as device rosters
// arrive) AND a fresh nonce — so for an IDENTICAL recipient set the bytes differ while the length
// matches EXACTLY. iOS meets this by re-sealing per attempt; here the at-rest file IS the seal, but it
// is still rewritten for an existing ref: a ref is the digest of the PLAINTEXT, so re-storing the same
// photo re-seals it under the same ref with a new nonce, and a local wipe and re-post, or repairing a
// stored blob that won't decrypt, does the same.
//
// Splice windows from one seal onto windows from another and the blob reassembles to precisely the
// right length and decrypts to nothing. The equal-length case is the COMMON one, so it corrupts
// SILENTLY, presents as "media won't open", and — the key being content-addressed and write-once — is
// then frozen in place. One such blob is already in the field.
//
// The trap is that asking a destination "do you hold window i?" cannot distinguish "present" from
// "present AND sliced from these bytes". Two ways to get a YES that must NOT be trusted:
//
//   * the seal was replaced PART-WAY through an upload. The destination now holds a mix — the leading
//     windows this attempt rewrote, and a tail left from the old seal. Every one of them probes present.
//   * another device of the same account uploaded the same ref. Same plaintext, same ref, an entirely
//     different seal — and own-device media sync makes that ordinary, not a corner case.
//
// So a window is skipped only when WE wrote it, from THESE bytes: `trusted_prefix` caps the skip at the
// high-water mark recorded for that destination under this exact fingerprint, and the probe then
// confirms the bytes are still there (a relay may have swept them). Both must agree. The asymmetry is
// the whole point — a cap that is too LOW costs a re-upload of bytes that were fine, one that is too
// HIGH is permanent corruption. When in doubt, re-send.

/// 8 MB — well under the relay's 256 MB MAX_BLOB, and identical on iOS/Android so the three platforms
/// slice the same sealed blob into the same chunk keys.
pub const UPLOAD_CHUNK_BYTES: usize = 8 * 1024 * 1024;

/// Byte ranges of each window over a blob of `size` bytes: `(from, to_exclusive)`, in wire order.
pub fn upload_windows(size: usize, chunk: usize) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    let mut off = 0;
    while off < size {
        let end = (off + chunk).min(size);
        out.push((off, end));
        off = end;
    }
    out
}

/// Identity of the exact sealed bytes an upload is made of. Hashing a few hundred MB costs about a
/// second — trivial next to the tens of windows of network this decision gates, and it runs only when
/// a reachable destination actually needs the blob.
pub fn seal_fingerprint(blob: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let mut h = Sha256::new();
    h.update(blob);
    h.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

/// How many leading windows a destination may be ASKED about — the count we ourselves wrote to it from
/// these exact sealed bytes, and nothing beyond. Windows past this point may well be present; they are
/// simply not provably ours (see the two YES-you-must-not-trust cases above).
///
/// `force` is the recovery path, whose whole purpose is to OVERWRITE what is stored, so it trusts
/// nothing. A destination with no record for this ref (first attempt, another device's upload, or an
/// eviction from the bounded record) also trusts nothing and re-sends everything — the safe direction,
/// and the only one that is safe.
pub fn trusted_prefix(
    force: bool,
    recorded_fp: Option<&str>,
    current_fp: &str,
    recorded_windows: usize,
    total: usize,
) -> usize {
    if force || recorded_fp != Some(current_fp) {
        return 0;
    }
    recorded_windows.min(total)
}

/// Index of the first window that still has to be sent, given the probe answers gathered so far.
/// Anything after the first miss is ignored even if it is `true`: a gap means the "progress is a
/// prefix" invariant did not hold, and re-sending is the safe reading of that.
pub fn upload_skip_count(probed: &[bool]) -> usize {
    probed.iter().take_while(|held| **held).count()
}

/// How large the next part of an upload is, by how fast the parts before it went.
///
/// A relay takes a part only whole, and drops one that takes longer than half a minute plus a second for every 128 KB
/// (`body_deadline` in haven-net). An 8 MB part then needs 90 KB/s. On two bars of 5G no part was ever through in time,
/// each try began it again, and the video never got anywhere (Dec 30, 2026).
///
/// Readers go by the manifest or simply join what is there: parts need not be alike. The same numbers as in
/// `MediaUploadPlan.swift` and `MediaUploadPlan.kt`.
#[derive(Clone, Debug, PartialEq)]
pub struct UploadParts {
    /// Bytes a second.
    rate: Option<f64>,
    at_most: usize,
}

impl Default for UploadParts {
    fn default() -> Self {
        UploadParts { rate: None, at_most: Self::FIRST }
    }
}

impl UploadParts {
    pub const LARGEST: usize = UPLOAD_CHUNK_BYTES;
    /// 8 KB/s is enough for one of these. Not below the 64 KB a file's key is looked for in.
    pub const SMALLEST: usize = 256 * 1024;
    /// With nothing known yet: quickly through where the connection is good, and in time where it is poor.
    pub const FIRST: usize = 1024 * 1024;
    const AIM_SECONDS: f64 = 15.0;

    /// The longest a relay waits for all of a part.
    pub fn limit(bytes: usize) -> f64 {
        30.0 + bytes as f64 / 131_072.0
    }

    /// The next part.
    pub fn size(&self) -> usize {
        let Some(rate) = self.rate else { return self.at_most.min(Self::FIRST) };
        let mut s = Self::SMALLEST;
        while s < Self::LARGEST && (s * 2) as f64 <= rate * Self::AIM_SECONDS {
            s *= 2;
        }
        s.min(self.at_most)
    }

    /// Whether a file goes as one: a photo needs no parts, unless the connection is known to be too slow for it.
    pub fn as_one(&self, bytes: usize) -> bool {
        bytes <= Self::LARGEST && self.rate.is_none_or(|r| bytes as f64 / r <= Self::limit(bytes) / 2.0)
    }

    pub fn landed(&mut self, bytes: usize, seconds: f64) {
        if bytes < Self::SMALLEST {
            return; // a last scrap says more about the answer than about the speed
        }
        self.rate = Some(bytes as f64 / seconds.max(0.01));
        self.at_most = self.at_most.max((bytes * 4).min(Self::LARGEST));
    }

    /// Dropped or too slow, the next one is smaller either way.
    pub fn failed(&mut self, bytes: usize, seconds: f64) {
        self.at_most = self.at_most.min(bytes / 2).max(Self::SMALLEST);
        if seconds >= 10.0 {
            // Cut off at once says nothing about the speed.
            let r = (bytes / 2).max(1) as f64 / seconds;
            self.rate = Some(self.rate.map_or(r, |k| k.min(r)));
        }
    }
}

/// How far a chunked upload got on one destination, and how each part was cut. `sending`: the one that was on its way
/// last. Its answer may be lost and the part there all the same, and another relay may have copied it by now: it must go
/// again exactly as it was cut.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct PartRecord {
    pub fp: String,
    pub sizes: Vec<usize>,
    pub sending: Option<usize>,
}

impl PartRecord {
    pub fn done(&self) -> usize {
        self.sizes.iter().sum()
    }

    /// `<fp>:<parts>;1048576*1,8388608*70;<sending>`. An older version can't read it, and sends everything again.
    pub fn encode(&self) -> String {
        let mut runs: Vec<(usize, usize)> = Vec::new();
        for s in &self.sizes {
            match runs.last_mut() {
                Some((size, n)) if size == s => *n += 1,
                _ => runs.push((*s, 1)),
            }
        }
        let cuts: Vec<String> = runs.iter().map(|(s, n)| format!("{s}*{n}")).collect();
        format!("{}:{};{};{}", self.fp, self.sizes.len(), cuts.join(","), self.sending.unwrap_or(0))
    }

    /// What `encode` wrote, or an older `<fp>:<windows>` with windows of 8 MB. Anything else is dropped, not guessed at.
    pub fn decode(v: &str) -> Option<PartRecord> {
        let mut f = v.split(';');
        let (fp, n) = f.next()?.rsplit_once(':')?;
        let n: usize = n.parse().ok().filter(|n| *n <= 100_000)?;
        if fp.is_empty() {
            return None;
        }
        let Some(cuts) = f.next() else {
            return Some(PartRecord { fp: fp.into(), sizes: vec![UPLOAD_CHUNK_BYTES; n], sending: None });
        };
        let mut sizes = Vec::new();
        for run in cuts.split(',').filter(|r| !r.is_empty()) {
            let (s, k) = run.split_once('*')?;
            let (s, k): (usize, usize) = (s.parse().ok()?, k.parse().ok()?);
            if s == 0 || k == 0 || sizes.len() + k > n {
                return None;
            }
            sizes.extend(std::iter::repeat_n(s, k));
        }
        let sending = f.next()?.parse::<usize>().ok()?;
        (sizes.len() == n).then(|| PartRecord { fp: fp.into(), sizes, sending: (sending > 0).then_some(sending) })
    }
}

/// One upload in parts, as a state machine without any network of its own: `send_parts` drives it.
pub struct PartsUpload<'a> {
    pub size: usize,
    pub fp: &'a str,
    /// Nothing that is there may be trusted: it is what this upload came to replace.
    pub force: bool,
    pub prior: Option<PartRecord>,
    /// Leading parts put there minutes ago, so there is no need to ask for each of a hundred at every try.
    pub seen: usize,
}

/// Pauses before a part is sent again.
pub const PART_RETRY_GAPS_MS: [u64; 2] = [400, 1_500];

/// Send `u` in parts, going on where an earlier try stopped, and answer how it was cut: the manifest is the caller's, and
/// last. `exists` says whether part `i` is there (`None`: no answer to that), `put` sends bytes `from..to` as part `i`,
/// `connection` whether an error is the way there and not the relay's word, `record` keeps what is known after each step.
#[allow(clippy::too_many_arguments)]
pub async fn send_parts<Er, X, XF, P, PF, N, NF>(
    u: PartsUpload<'_>,
    speed: &mut UploadParts,
    exists: X,
    put: P,
    connection: fn(&Er) -> bool,
    mut record: impl FnMut(&PartRecord),
    now: impl Fn() -> f64,
    nap: N,
) -> Result<Vec<usize>, Er>
where
    X: Fn(usize) -> XF,
    XF: std::future::Future<Output = Option<bool>>,
    P: Fn(usize, usize, usize) -> PF,
    PF: std::future::Future<Output = Result<(), Er>>,
    N: Fn(u64) -> NF,
    NF: std::future::Future<Output = ()>,
{
    let known = u.prior.filter(|p| !u.force && !u.fp.is_empty() && p.fp == u.fp && p.done() <= u.size).unwrap_or_default();
    let mut skip = 0;
    while skip < known.sizes.len() && (skip < u.seen || exists(skip).await == Some(true)) {
        skip += 1;
    }
    // Part `skip` as it was cut before, while it may be there: see `PartRecord`.
    let mut held = known.sizes.get(skip).copied().or(known.sending);
    let mut rec = PartRecord { fp: u.fp.into(), sizes: known.sizes[..skip].to_vec(), sending: None };
    let mut at = rec.done();
    record(&rec);
    while at < u.size {
        let i = rec.sizes.len();
        if held.is_some() && exists(i).await == Some(false) {
            held = None;
        }
        let mut gaps = PART_RETRY_GAPS_MS.iter();
        let length = loop {
            let length = held.unwrap_or_else(|| speed.size()).min(u.size - at);
            rec.sending = Some(length);
            record(&rec);
            let asked = now();
            match put(i, at, at + length).await {
                Ok(()) => {
                    speed.landed(length, now() - asked);
                    break length;
                }
                Err(e) if !connection(&e) => return Err(e),
                Err(e) => {
                    speed.failed(length, now() - asked);
                    let Some(gap) = gaps.next() else { return Err(e) };
                    nap(*gap).await;
                    held = if exists(i).await == Some(false) { None } else { Some(length) };
                }
            }
        };
        held = None;
        at += length;
        // After the part is on the far side, never before.
        rec.sizes.push(length);
        rec.sending = None;
        record(&rec);
    }
    Ok(rec.sizes)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp_dir(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!(
            "haven-reassembly-{tag}-{}-{}",
            std::process::id(),
            web_time::SystemTime::now().duration_since(web_time::UNIX_EPOCH).unwrap().as_nanos()
        ));
        crate::fs::create_dir_all(&p).unwrap();
        p
    }

    fn index(dir: &PathBuf) -> ReassemblyIndex {
        ReassemblyIndex::load(dir.join("media-reassembly.txt"), dir.clone())
    }

    /// The whole point: a transfer that died on its last chunk resumes there, not at chunk 0.
    #[test]
    fn a_1599_of_1600_partial_survives_a_relaunch() {
        let dir = tmp_dir("relaunch");
        crate::fs::write(dir.join("incoming_p2p_x.part"), b"bytes").unwrap();
        {
            let mut ix = index(&dir);
            ix.begin("img_x", "incoming_p2p_x.part".into(), 1600);
            for i in 0..1599 {
                assert_eq!(ix.mark("img_x", i), Some(false));
            }
            ix.flush();
        }
        // Simulated relaunch: a fresh index off the same file.
        let ix = index(&dir);
        let (total, got) = ix.resume_hint("img_x").unwrap();
        assert_eq!(total, 1600);
        assert_eq!(got.len(), 1599);
        let missing: Vec<u32> = (0..1600).filter(|i| !got.contains(i)).collect();
        assert_eq!(missing, vec![1599], "a resume must ask for exactly the one chunk it lacks");
        crate::fs::remove_dir_all(&dir).ok();
    }

    /// A forged index line (path in the part field, or a ref carrying a tab/newline) is never
    /// loaded, and a victim file outside the media dir survives the expiry sweep.
    #[test]
    fn a_forged_index_line_can_never_delete_outside_the_media_dir() {
        let dir = tmp_dir("forged");
        let victim = dir.parent().unwrap().join(format!("victim-{}", std::process::id()));
        crate::fs::write(&victim, b"keep").unwrap();
        let rel = format!("../{}", victim.file_name().unwrap().to_string_lossy());
        let abs = victim.to_string_lossy().into_owned();
        crate::fs::write(
            dir.join("media-reassembly.txt"),
            format!("img_a\t{rel}\t1\t0\t00\nimg_b\t{abs}\t1\t0\t00\nimg_c\tincoming_p2p_c.part\t1\t0\t00"),
        )
        .unwrap();
        let ix = index(&dir);
        assert!(ix.get("img_a").is_none() && ix.get("img_b").is_none());
        assert!(crate::fs::exists(&victim), "the file outside the media dir is untouched");
        assert!(parse_line("a\tb").is_none());
        crate::fs::remove_file(&victim).ok();
        crate::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_record_whose_part_vanished_is_dropped_not_resumed_into() {
        let dir = tmp_dir("vanished");
        crate::fs::write(dir.join("incoming_p2p_y.part"), b"bytes").unwrap();
        {
            let mut ix = index(&dir);
            ix.begin("img_y", "incoming_p2p_y.part".into(), 8);
            ix.mark("img_y", 0);
            ix.flush();
        }
        crate::fs::remove_file(dir.join("incoming_p2p_y.part")).unwrap();
        // The bitmap without the bytes it describes is a lie — resuming on it leaves permanent holes.
        let ix = index(&dir);
        assert!(ix.get("img_y").is_none());
        assert!(ix.resume_hint("img_y").is_none());
        crate::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn an_abandoned_partial_expires_with_its_bytes() {
        let dir = tmp_dir("expire");
        let part = dir.join("incoming_p2p_z.part");
        crate::fs::write(&part, b"bytes").unwrap();
        let stale = now_secs() - EXPIRY_SECS - 60;
        crate::fs::write(
            dir.join("media-reassembly.txt"),
            format!("img_z\tincoming_p2p_z.part\t8\t{stale}\t01"),
        )
        .unwrap();
        let ix = index(&dir);
        assert!(ix.get("img_z").is_none());
        assert!(!part.exists(), "an expired partial's bytes must go too, not just its record");
        crate::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn the_index_is_capped_and_evicts_oldest_progress_first() {
        let dir = tmp_dir("cap");
        let mut ix = index(&dir);
        for i in 0..(MAX_RECORDS + 10) {
            let part = format!("incoming_p2p_{i}.part");
            crate::fs::write(dir.join(&part), b"b").unwrap();
            ix.begin(&format!("img_{i}"), part, 8);
            // Stamp ages by hand so the eviction order is deterministic (all inserts land in the
            // same second otherwise).
            ix.records.get_mut(&format!("img_{i}")).unwrap().updated = 1_000_000 + i as u64;
        }
        // The cap runs on insert, so the last insert trims to exactly MAX_RECORDS.
        assert!(ix.records.len() <= MAX_RECORDS, "index grew to {}", ix.records.len());
        crate::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn live_parts_names_only_resumable_partials() {
        let dir = tmp_dir("live");
        crate::fs::write(dir.join("incoming_p2p_a.part"), b"b").unwrap();
        let mut ix = index(&dir);
        ix.begin("img_a", "incoming_p2p_a.part".into(), 4);
        assert!(ix.live_parts().contains_key("incoming_p2p_a.part"));
        ix.clear("img_a");
        assert!(ix.live_parts().is_empty(), "a cleared reassembly must stop sparing its scratch");
        crate::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_disagreeing_total_restarts_rather_than_reusing_a_bitmap_for_other_bytes() {
        let dir = tmp_dir("total");
        crate::fs::write(dir.join("incoming_p2p_b.part"), b"b").unwrap();
        let mut ix = index(&dir);
        ix.begin("img_b", "incoming_p2p_b.part".into(), 100);
        ix.mark("img_b", 7);
        let (_, fresh) = ix.begin("img_b", "incoming_p2p_b.part".into(), 200);
        assert!(fresh, "a different chunking is a different transfer");
        assert_eq!(ix.progress("img_b"), Some(0));
        crate::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn mark_ignores_an_out_of_range_index_and_completes_exactly_once() {
        let dir = tmp_dir("mark");
        crate::fs::write(dir.join("incoming_p2p_c.part"), b"b").unwrap();
        let mut ix = index(&dir);
        ix.begin("img_c", "incoming_p2p_c.part".into(), 2);
        assert_eq!(ix.mark("img_c", 99), Some(false)); // past `total` — never counts toward completion
        assert_eq!(ix.mark("img_c", 0), Some(false));
        assert_eq!(ix.mark("img_c", 0), Some(false)); // a duplicate chunk is not progress
        assert_eq!(ix.mark("img_c", 1), Some(true));
        assert_eq!(ix.mark("img_nope", 0), None);
        crate::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_corrupt_persisted_line_is_dropped_not_guessed_at() {
        let dir = tmp_dir("corrupt");
        crate::fs::write(dir.join("incoming_p2p_d.part"), b"b").unwrap();
        crate::fs::write(
            dir.join("media-reassembly.txt"),
            // In order: absurd total (a 536 MB bitmap if believed), zero total, bitmap too short for
            // the total, non-hex bitmap, missing fields — then one good line.
            format!(
                "img_d\tincoming_p2p_d.part\t4294967295\t{now}\t00\n\
                 img_d\tincoming_p2p_d.part\t0\t{now}\t\n\
                 img_d\tincoming_p2p_d.part\t64\t{now}\t01\n\
                 img_d\tincoming_p2p_d.part\t8\t{now}\tzz\n\
                 img_d\tincoming_p2p_d.part\n\
                 img_d\tincoming_p2p_d.part\t8\t{now}\t81",
                now = now_secs()
            ),
        )
        .unwrap();
        let ix = index(&dir);
        let (total, got) = ix.resume_hint("img_d").unwrap();
        assert_eq!(total, 8);
        assert_eq!(got, [0u32, 7].into_iter().collect::<HashSet<u32>>());
        crate::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_partial_with_no_chunks_yet_has_no_resume_hint() {
        // Nothing to tell the server, so the caller must fall back to a plain frame 3 — the common
        // path stays byte-for-byte what every peer in the field already understands.
        let dir = tmp_dir("empty");
        crate::fs::write(dir.join("incoming_p2p_e.part"), b"b").unwrap();
        let mut ix = index(&dir);
        ix.begin("img_e", "incoming_p2p_e.part".into(), 4);
        assert!(ix.resume_hint("img_e").is_none());
        crate::fs::remove_dir_all(&dir).ok();
    }

    // ---- Upload-side resume ------------------------------------------------------------------

    #[test]
    fn windows_cover_the_blob_exactly_with_a_short_tail() {
        let c = UPLOAD_CHUNK_BYTES;
        let size = c * 3 + 12_345;
        let w = upload_windows(size, c);
        assert_eq!(w.len(), 4);
        assert_eq!(w[0].0, 0);
        assert_eq!(w[w.len() - 1].1, size);
        // Contiguous — a gap or an overlap here is a corrupt blob on the far side.
        for i in 1..w.len() {
            assert_eq!(w[i - 1].1, w[i].0);
        }
        assert_eq!(w[3].1 - w[3].0, 12_345);
    }

    #[test]
    fn an_exact_multiple_produces_no_empty_trailing_window() {
        assert_eq!(upload_windows(UPLOAD_CHUNK_BYTES * 2, UPLOAD_CHUNK_BYTES).len(), 2);
    }

    #[test]
    fn an_empty_blob_produces_no_windows() {
        assert!(upload_windows(0, UPLOAD_CHUNK_BYTES).is_empty());
    }

    #[test]
    fn the_leading_run_already_stored_is_skipped() {
        assert_eq!(upload_skip_count(&[true, true, true, false]), 3);
        assert_eq!(upload_skip_count(&[false]), 0);
        assert_eq!(upload_skip_count(&[]), 0);
    }

    #[test]
    fn a_gap_stops_the_skip_rather_than_jumping_it() {
        // Progress is a prefix by construction. A hole means that did not hold, so re-send from the
        // hole — skipping past it would leave a window nothing ever writes.
        assert_eq!(upload_skip_count(&[true, true, false, true, true]), 2);
    }

    #[test]
    fn windows_we_wrote_from_these_bytes_may_be_skipped() {
        let fp = seal_fingerprint(b"sealed");
        assert_eq!(trusted_prefix(false, Some(&fp), &fp, 20, 75), 20);
    }

    #[test]
    fn a_reseal_of_the_same_length_must_not_be_resumed_across() {
        // The trap: sealing carries a fresh nonce, so re-sealing the same plaintext to the same
        // recipients yields bytes that DIFFER while the length matches exactly. Resuming across that
        // boundary produces a blob of precisely the right size that decrypts to nothing — silently,
        // and permanently, since the key is content-addressed and write-once.
        let first = vec![7u8; 1024];
        let mut resealed = vec![7u8; 1024];
        resealed[0] = 9;
        assert_eq!(first.len(), resealed.len());
        let a = seal_fingerprint(&first);
        let b = seal_fingerprint(&resealed);
        assert_ne!(a, b, "a same-length re-seal must not fingerprint the same");
        assert_eq!(trusted_prefix(false, Some(&a), &b, 40, 75), 0);
    }

    #[test]
    fn a_destination_we_have_never_uploaded_to_gets_everything() {
        // Covers the first attempt AND the case a probe alone gets wrong: ANOTHER device of this
        // account uploaded the same ref. Same plaintext, same ref, a completely different seal — its
        // windows all probe present, and trusting them would splice two seals together.
        let fp = seal_fingerprint(b"x");
        assert_eq!(trusted_prefix(false, None, &fp, 0, 75), 0);
    }

    #[test]
    fn trust_never_exceeds_the_windows_that_exist() {
        // A record left over from a LARGER earlier blob must not authorise skipping past the end.
        let fp = seal_fingerprint(b"x");
        assert_eq!(trusted_prefix(false, Some(&fp), &fp, 900, 3), 3);
    }

    #[test]
    fn the_recovery_overwrite_never_resumes() {
        // `force` exists to REPLACE what a destination holds (the 1.0.7 frozen-blob repair). Skipping
        // windows it already has would leave exactly the bytes we came to overwrite.
        let fp = seal_fingerprint(b"x");
        assert_eq!(trusted_prefix(true, Some(&fp), &fp, 40, 75), 0);
    }

    // ---- Parts that fit the connection ---------------------------------------------------------

    use std::cell::RefCell;

    /// A relay behind two bars of 5G, on a clock of its own. `rate` in bytes a second, every `breaks`th part breaks off.
    struct TwoBars { rate: f64, breaks: usize, clock: RefCell<f64>, n: RefCell<usize>, there: RefCell<Vec<Option<Vec<u8>>>>,
                     puts: RefCell<Vec<(usize, usize, bool)>>, gone_after: usize, lost_answer: usize }
    impl TwoBars {
        fn new(rate: f64, breaks: usize) -> Self {
            TwoBars { rate, breaks, clock: RefCell::new(0.0), n: RefCell::new(0), there: RefCell::new(vec![]), puts: RefCell::new(vec![]), gone_after: usize::MAX, lost_answer: usize::MAX }
        }
        fn put(&self, i: usize, d: &[u8]) -> Result<(), bool> {
            *self.n.borrow_mut() += 1;
            let n = *self.n.borrow();
            if n > self.gone_after { return Err(true) }
            let needs = d.len() as f64 / self.rate;
            let cut = n % self.breaks == 0 || needs > UploadParts::limit(d.len());
            *self.clock.borrow_mut() += needs.min(UploadParts::limit(d.len()));
            self.puts.borrow_mut().push((i, d.len(), !cut));
            if cut { return Err(true) }
            let mut t = self.there.borrow_mut();
            if t.len() <= i { t.resize(i + 1, None) }
            t[i] = Some(d.to_vec());
            if n == self.lost_answer { Err(true) } else { Ok(()) }
        }
        fn joined(&self) -> Vec<u8> { self.there.borrow().iter().flat_map(|p| p.clone().unwrap()).collect() }
    }
    async fn send(net: &TwoBars, blob: &[u8], speed: &mut UploadParts, rec: &RefCell<Option<PartRecord>>) -> Result<Vec<usize>, bool> {
        let prior = rec.borrow().clone();
        send_parts(
            PartsUpload { size: blob.len(), fp: "fp", force: false, prior, seen: 0 },
            speed,
            |i| async move { Some(net.there.borrow().get(i).is_some_and(|p| p.is_some())) },
            |i, from, to| async move { net.put(i, &blob[from..to]) },
            |e| *e,
            |r| *rec.borrow_mut() = Some(PartRecord::decode(&r.encode()).unwrap()),
            || *net.clock.borrow(),
            |_| async {},
        )
        .await
    }
    fn video(n: usize) -> Vec<u8> { (0..n).map(|i| ((i * 31 + i / 977) % 251) as u8).collect() }

    /// 95 MB over 60 KB/s, one part in seven lost: all of it gets there, once, whatever it takes.
    #[tokio::test]
    async fn a_two_minute_video_gets_there_over_two_bars() {
        let (net, blob, rec) = (TwoBars::new(60_000.0, 7), video(95 << 20), RefCell::new(None));
        let mut speed = UploadParts::default();
        let mut tries = 1;
        let sizes = loop {
            match send(&net, &blob, &mut speed, &rec).await {
                Ok(s) => break s,
                Err(_) => tries += 1,
            }
            assert!(tries < 50);
        };
        assert_eq!(net.joined(), blob);
        assert_eq!(sizes.iter().sum::<usize>(), blob.len());
        assert_eq!(net.puts.borrow().iter().filter(|p| p.2).count(), sizes.len(), "no part twice");
        assert!(*net.clock.borrow() < 1.6 * blob.len() as f64 / 60_000.0, "{}", net.clock.borrow());
    }

    /// What was wrong: a part of 8 MB is never through in time at 60 KB/s.
    #[test]
    fn an_eight_megabyte_part_never_makes_it_over_two_bars() {
        let net = TwoBars::new(60_000.0, usize::MAX);
        for _ in 0..300 { assert!(net.put(0, &video(UPLOAD_CHUNK_BYTES)).is_err()); }
        assert!(*net.clock.borrow() > 7.0 * 3600.0);
    }

    #[tokio::test]
    async fn a_fast_connection_still_gets_large_parts() {
        let (net, blob) = (TwoBars::new(5e6, usize::MAX), video(40 << 20));
        let sizes = send(&net, &blob, &mut UploadParts::default(), &RefCell::new(None)).await.unwrap();
        assert_eq!(sizes.iter().map(|s| s >> 20).collect::<Vec<_>>(), [1, 4, 8, 8, 8, 8, 3]);
    }

    /// The connection goes and Haven is closed: it goes on where it was, also when an answer was lost.
    #[tokio::test]
    async fn it_goes_on_where_it_was_and_a_part_whose_answer_was_lost_goes_as_it_was_cut() {
        let (mut net, blob, rec) = (TwoBars::new(100_000.0, usize::MAX), video(20 << 20), RefCell::new(None));
        net.lost_answer = 3;
        net.gone_after = 3;
        assert!(send(&net, &blob, &mut UploadParts::default(), &rec).await.is_err());
        let had = rec.borrow().clone().unwrap();
        assert_eq!(had.sizes.len(), 2);
        let on_its_way = had.sending.unwrap();
        net.gone_after = usize::MAX;
        let mut slower = UploadParts::default();   // after a restart, and it would cut smaller now
        slower.failed(1 << 20, 60.0);
        assert!(slower.size() < on_its_way);
        let sizes = send(&net, &blob, &mut slower, &rec).await.unwrap();
        assert_eq!(sizes[..3], [had.sizes[0], had.sizes[1], on_its_way]);
        assert_eq!(net.joined(), blob);
        assert_eq!(net.puts.borrow().iter().filter(|p| p.0 < 2).count(), 2, "what was there stayed there");
    }

    #[test]
    fn a_photo_goes_in_one_unless_the_connection_is_known_to_be_too_slow() {
        let mut p = UploadParts::default();
        assert!(p.as_one(7_000_000) && !p.as_one(9_000_000));
        p.landed(300_000, 0.8);
        assert!(p.as_one(7_000_000), "a short wait for the answer is no slow connection");
        p.failed(7_000_000, 83.0);
        assert!(!p.as_one(7_000_000) && p.as_one(300_000));
        for _ in 0..9 { p.failed(p.size(), 0.1) }
        assert_eq!(p.size(), UploadParts::SMALLEST);
        for _ in 0..5 { p.landed(p.size(), 0.1) }
        assert_eq!(p.size(), UploadParts::LARGEST);
    }

    #[test]
    fn a_record_knows_how_each_part_was_cut_and_older_ones_are_read() {
        let r = PartRecord { fp: "ab".into(), sizes: vec![1 << 20, 4 << 20, 4 << 20], sending: Some(300_000) };
        assert_eq!(PartRecord::decode(&r.encode()), Some(r));
        let none = PartRecord { fp: "ab".into(), ..Default::default() };
        assert_eq!(PartRecord::decode(&none.encode()), Some(none));
        assert_eq!(PartRecord::decode("ab:2").unwrap().sizes, [UPLOAD_CHUNK_BYTES; 2]);
        for bad in ["", "ab", ":3", "ab:x", "ab:2;5*1;0", "ab:1;5*9999999999;0", "ab:1;0*1;0", "ab:1;5*1", "ab:999999999"] {
            assert_eq!(PartRecord::decode(bad), None, "{bad}");
        }
    }
}

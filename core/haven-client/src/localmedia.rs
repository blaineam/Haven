//! On-device media store, byte-compatible with the iOS `MediaStore` and Android `LocalMedia`:
//! photos/videos/voice/files are content-addressed (sha-256 of the plaintext, so the ref is identical
//! on every device for the cross-device MediaReq/Chunk fetch) and kept **sealed at rest** to the
//! circle. Modern prefixes are `img_` / `vid_` / `aud_` / `file_` (Apple/Android parity); legacy
//! single-letter schemes `v:` / `a:` / `i:` remain readable.
//!
//! Being content-addressed was never enough on its own: nothing CHECKED that the bytes behind a ref
//! were the bytes it named, so a relay operator could serve one member's photo under another's ref
//! and it rendered. Refs are minted and verified through `haven_p2p::mediaref` now — one definition of
//! the address shared with iOS, Android and the relay-side tests, rather than three that can drift.

use crate::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use haven_ffi::HavenSocial;
use haven_p2p::mediaref;
use sha2::{Digest, Sha256};

pub struct LocalMedia {
    dir: PathBuf,
    /// Refs with a relay fetch in flight — the single-flight set behind [`LocalMedia::claim_fetch`].
    fetching: parking_lot::Mutex<std::collections::HashSet<String>>,
}

/// Exclusive right to fetch one ref; releases on drop, INCLUDING when the owning future is
/// cancelled (the prefetch lane wraps fetches in a 5s timeout), so a claim can never leak and
/// wedge a ref as permanently "in flight".
pub struct FetchClaim<'a> {
    media: &'a LocalMedia,
    reference: String,
}

impl Drop for FetchClaim<'_> {
    fn drop(&mut self) {
        self.media.fetching.lock().remove(&self.reference);
    }
}

/// What kind of media a ref points at — drives the ref prefix and the rendered player.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MediaKind {
    Image,
    Video,
    Audio,
    /// Zip / file attachment — modern `file_` prefix (Apple/Android parity).
    File,
}

impl MediaKind {
    fn prefix(self) -> &'static str {
        match self {
            MediaKind::Image => "img_",
            MediaKind::Video => "vid_",
            MediaKind::Audio => "aud_",
            MediaKind::File => "file_",
        }
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    h.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

/// Name every unsafe ref collapses to. It can never match a content address, so loads fail the
/// hash check and a delete of it touches at most a file nobody references.
pub const INVALID_REF_NAME: &str = "_invalid_ref";

/// True when `id` is safe to use as ONE file name under the media dir: no separators, no `..`, no
/// leading dot (dot-files hold the GC stamp), no NUL or drive/stream colon, and not empty.
pub fn is_safe_storage_name(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 255
        && !id.starts_with('.')
        && !id.contains(['/', '\\', '\0', ':'])
}

/// The bare id of a ref, used as the on-disk file name. Refs arrive from other circle members, so
/// this is the single choke point that keeps a hostile ref (`../x`, `a/b`) from naming a file
/// outside the media dir: anything unsafe maps to [`INVALID_REF_NAME`].
pub fn bare_id(reference: &str) -> &str {
    let mut id = reference;
    for p in ["img_", "vid_", "aud_", "file_", "v:", "a:", "i:"] {
        if let Some(rest) = reference.strip_prefix(p) {
            id = rest;
            break;
        }
    }
    if is_safe_storage_name(id) { id } else { INVALID_REF_NAME }
}

/// The kind-qualified storage name of a ref: the modern prefix of its kind plus the id
/// (`i:X` -> `img_X`, `v:X` -> `vid_X`, `a:X` -> `aud_X`); a ref with no kind prefix is its own name.
pub fn qualified_name(reference: &str) -> String {
    for (p, q) in [("img_", "img_"), ("vid_", "vid_"), ("aud_", "aud_"), ("file_", "file_"), ("i:", "img_"), ("v:", "vid_"), ("a:", "aud_")] {
        if let Some(rest) = reference.strip_prefix(p) {
            return format!("{q}{rest}");
        }
    }
    reference.to_string()
}

const PREFIXES: [&str; 4] = ["img_", "vid_", "aud_", "file_"];

pub fn is_file(reference: &str) -> bool {
    reference.starts_with("file_")
}

pub fn is_video(reference: &str) -> bool {
    reference.starts_with("vid_") || reference.starts_with("v:")
}

/// Sniff an audio container so the WebView gets a playable `data:` MIME. MediaRecorder in
/// WebKitGTK/WebView2 emits WebM/Opus or Ogg/Opus; Safari/macOS emits MP4/AAC.
/// Sniff an image's real type from its magic bytes. Refs carry no format, only a kind prefix, so a
/// hardcoded `image/jpeg` mislabels every PNG we hold (attachments arrive from other platforms and
/// from the clipboard, not just the JPEG-producing picker).
pub fn image_mime(bytes: &[u8]) -> &'static str {
    if bytes.starts_with(&[0x89, b'P', b'N', b'G']) {
        "image/png"
    } else if bytes.starts_with(b"GIF8") {
        "image/gif"
    } else if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        "image/webp"
    } else if bytes.len() >= 12 && &bytes[4..8] == b"ftyp" {
        "image/heic"
    } else {
        "image/jpeg" // the picker's own output, and the safe default
    }
}

pub fn audio_mime(bytes: &[u8]) -> &'static str {
    if bytes.starts_with(b"OggS") {
        "audio/ogg"
    } else if bytes.starts_with(&[0x1A, 0x45, 0xDF, 0xA3]) {
        "audio/webm"
    } else if bytes.len() >= 12 && &bytes[4..8] == b"ftyp" {
        "audio/mp4"
    } else if bytes.starts_with(b"ID3") || bytes.starts_with(&[0xFF, 0xFB]) {
        "audio/mpeg"
    } else {
        "audio/webm"
    }
}

impl LocalMedia {
    /// The file name a ref is stored under, or `None` when the ref is not a well-formed media ref
    /// ([`mediaref::is_safe`]). Refs come from peers; nothing here builds a path from one that has
    /// not passed this, so a malformed ref can never name a file outside the media directory.
    ///
    /// The name is KIND-QUALIFIED (`img_X`, `vid_X`, `aud_X`, `file_X`; legacy `i:`/`v:`/`a:` map to
    /// the same modern prefix), so a photo and a video that share a hash string can never share, read
    /// or overwrite one another's file. Files written before this (named by the bare id alone) are
    /// moved to the qualified name the first time a ref of that kind touches them
    /// ([`Self::adopt_legacy_name`]) and during the sweeps.
    fn file_name(reference: &str) -> Option<String> {
        mediaref::is_safe(reference).then(|| qualified_name(reference))
    }

    /// Move a pre-qualification file (named by the bare id) to `reference`'s qualified name, if that
    /// name is free and the old file is there. A move, not a copy: nothing is read or rewritten, and
    /// nothing is lost — the data is the same file under its new name. No-op once migrated.
    fn adopt_legacy_name(&self, reference: &str) {
        let Some(q) = Self::file_name(reference) else { return };
        let legacy = bare_id(reference);
        if q == legacy {
            return;
        }
        let (qp, lp) = (self.dir.join(&q), self.dir.join(legacy));
        if !fs::exists(&qp) && fs::is_file(&lp) {
            let _ = fs::rename(&lp, &qp);
        }
    }

    /// The name a LEGACY (bare-id) file should now carry, judged by `wanted` (the caller's keep/pin
    /// sets, which hold qualified names): moves it there and returns the new name. `None` when the
    /// file is not legacy-named or nothing wants it (it then stays a plain orphan candidate).
    fn promote_legacy(&self, name: &str, wanted: &dyn Fn(&str) -> bool) -> Option<String> {
        if PREFIXES.iter().any(|p| name.starts_with(p)) {
            return None;
        }
        let lp = self.dir.join(name);
        if wanted(name) {
            return None; // a kind-less ref names it as it is
        }
        for p in ["img_", "vid_", "aud_", "file_"] {
            let cand = format!("{p}{name}");
            if wanted(&cand) {
                let cp = self.dir.join(&cand);
                if !fs::exists(&cp) && fs::rename(&lp, &cp).is_ok() {
                    return Some(cand);
                }
                return None;
            }
        }
        None
    }

    /// One-time marker: every referenced legacy file has been moved to its qualified name.
    pub fn names_migrated(&self) -> bool {
        fs::exists(self.dir.join(".names-qualified"))
    }

    pub fn mark_names_migrated(&self) {
        let _ = fs::write(self.dir.join(".names-qualified"), b"");
    }

    /// Migrate every legacy-named file the given refs point at (called with the refs of the live
    /// feed/comments/scheduled sends before an inventory or sweep, and once at startup).
    pub fn adopt_legacy_names<'a>(&self, refs: impl IntoIterator<Item = &'a String>) {
        for r in refs {
            self.adopt_legacy_name(r);
        }
    }

    /// A scratch-file stem for a ref: its file name when it is safe, else a digest of it (which can
    /// never be a stored blob's name, and the adopt step refuses such a ref anyway).
    fn scratch_stem(reference: &str) -> String {
        match Self::file_name(reference) {
            Some(n) => n.to_string(),
            None => format!("invalid-{}", &sha256_hex(reference.as_bytes())[..32]),
        }
    }

    pub fn new(dir: PathBuf) -> Self {
        let _ = fs::create_dir_all(&dir);
        Self { dir, fetching: Default::default() }
    }

    /// Claim the relay fetch of `reference`, or `None` when another task already holds it.
    ///
    /// Up to three lanes start fetching the same small companion the instant a post lands
    /// (prefetch-before-notify, the missing-media sweep, push-ahead on announce). Running them
    /// concurrently bought nothing and raced each other on the same on-disk file — the loser's
    /// open-check read a half-written blob, declared it corrupt and blacklisted the ref for the
    /// session. One fetch per ref; the others wait for it (see [`Self::fetch_in_flight`]).
    pub fn claim_fetch(&self, reference: &str) -> Option<FetchClaim<'_>> {
        let key = qualified_name(reference);
        if self.fetching.lock().insert(key.clone()) {
            Some(FetchClaim { media: self, reference: key })
        } else {
            None
        }
    }

    /// Whether some task currently holds [`Self::claim_fetch`] for `reference`.
    pub fn fetch_in_flight(&self, reference: &str) -> bool {
        self.fetching.lock().contains(&qualified_name(reference))
    }

    pub fn is_video(reference: &str) -> bool {
        is_video(reference)
    }

    pub fn is_audio(reference: &str) -> bool {
        reference.starts_with("aud_") || reference.starts_with("a:")
    }

    pub fn is_file_ref(reference: &str) -> bool {
        is_file(reference)
    }

    /// True if `reference` is a synthetic, non-fetchable attachment (e.g. a `geo:<lat>,<lon>,<label>`
    /// location pin) rather than real media bytes. Location shares ride inside a post's `media`
    /// array, but no peer or relay can EVER serve them — blobstore safe_path (core/haven-net) rejects
    /// ':' in a key component, so such a key was never storable — so the missing-media sweep would
    /// re-enqueue a doomed S3-404 + ~30s iroh dial for them every cycle and the pending count would
    /// never settle to 0. Real media refs are `img_`/`vid_`/`aud_` or a bare content hash; the legacy
    /// single-letter media schemes `v:`/`i:`/`a:` stay fetchable, so we key off a MULTI-char URI
    /// scheme (a ':' at index > 1) rather than a bare "contains ':'".
    pub fn is_synthetic(reference: &str) -> bool {
        reference.find(':').is_some_and(|i| i > 1)
    }

    /// Store plaintext bytes sealed to `circle_id` under a typed ref.
    pub fn store_kind(&self, social: &Arc<HavenSocial>, circle_id: &str, bytes: &[u8], kind: MediaKind) -> String {
        let hash = sha256_hex(bytes);
        let to_write = social
            .seal_circle_media(circle_id.to_string(), bytes.to_vec())
            .unwrap_or_else(|_| bytes.to_vec());
        let _ = fs::write(self.dir.join(format!("{}{hash}", kind.prefix())), &to_write);
        format!("{}{hash}", kind.prefix())
    }

    /// Store plaintext bytes sealed to `circle_id`; returns a media ref.
    pub fn store(&self, social: &Arc<HavenSocial>, circle_id: &str, bytes: &[u8], is_video: bool) -> String {
        self.store_kind(social, circle_id, bytes, if is_video { MediaKind::Video } else { MediaKind::Image })
    }

    /// Store a media FILE already on disk, sealed to `circle_id`, using the core's off-heap file→file
    /// seal (`seal_circle_media_file`) so the plaintext is NEVER loaded into a `Vec` here and the whole
    /// plaintext + whole sealed envelope are never co-resident in this process — a large video (hundreds
    /// of MB) otherwise doubled peak RAM through the `store` path (read whole file → seal whole → write).
    /// The content address is the sha-256 of the PLAINTEXT, STREAMED in 1 MB windows, so the ref is
    /// byte-identical to an in-memory `store` of the same bytes. Mirrors the iOS `seal_circle_media_file`
    /// backup path. Returns the media ref, or an IO error.
    pub fn store_file(
        &self,
        social: &Arc<HavenSocial>,
        circle_id: &str,
        src: &Path,
        kind: MediaKind,
    ) -> std::io::Result<String> {
        use std::io::Read;
        let mut hasher = Sha256::new();
        let mut f = fs::File::open(src)?;
        let mut buf = vec![0u8; 1024 * 1024];
        loop {
            let n = f.read(&mut buf)?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
        }
        let hash: String = hasher.finalize().iter().map(|b| format!("{b:02x}")).collect();
        let dst = self.dir.join(format!("{}{hash}", kind.prefix()));
        let sealed = social.seal_circle_media_file(
            circle_id.to_string(),
            src.to_string_lossy().into_owned(),
            dst.to_string_lossy().into_owned(),
        );
        if !sealed {
            // Fallback (unknown circle / IO error in the file seal): mirror `store_kind` — seal in
            // memory, or store plaintext if even that fails, so the media is at least available locally.
            let bytes = fs::read(src)?;
            let to_write = social
                .seal_circle_media(circle_id.to_string(), bytes.clone())
                .unwrap_or(bytes);
            fs::write(&dst, &to_write)?;
        }
        Ok(format!("{}{hash}", kind.prefix()))
    }

    /// Load + decrypt a stored media ref, or `None` if we don't have it — or if the bytes we hold
    /// are not the bytes the ref names.
    ///
    /// Verification lives on the READ side here, not the write side, because this store keeps media
    /// sealed at rest: the plaintext only exists at open time, so that's the one place it can be
    /// hashed without paying for an extra decrypt. It also means a blob is checked at the point it
    /// is USED, so tampering with the at-rest file is caught too, not just tampering in flight. The
    /// digest is a few ms against a decrypt of the same bytes we just did.
    pub fn load(&self, social: &Arc<HavenSocial>, circle_id: &str, reference: &str) -> Option<Vec<u8>> {
        self.adopt_legacy_name(reference);
        let f = self.dir.join(Self::file_name(reference)?);
        let stored = fs::read(&f).ok()?;
        let opened = social
            .open_circle_media(circle_id.to_string(), stored.clone())
            .unwrap_or(stored);
        Self::checked(reference, opened)
    }

    /// Gate plaintext on it accounting for the ref that named it. `None` = a substitution: the seal
    /// opened, but these are not the bytes the signed post pointed at, so nothing may render them.
    /// Legacy (non-content-addressed) refs pass — see `haven_p2p::mediaref`.
    fn checked(reference: &str, plaintext: Vec<u8>) -> Option<Vec<u8>> {
        if mediaref::verify(reference, &plaintext) {
            Some(plaintext)
        } else {
            eprintln!(
                "media REJECTED {}: {} plaintext bytes do not match its content address",
                &reference[..reference.len().min(12)],
                plaintext.len()
            );
            None
        }
    }

    pub fn has(&self, reference: &str) -> bool {
        self.adopt_legacy_name(reference);
        Self::file_name(reference).is_some_and(|n| fs::exists(self.dir.join(n)))
    }

    /// Load decrypted bytes trying every circle's key (for serving a media request). Verified too:
    /// we must never RE-SERVE a substituted blob onward as if it were the ref it claims — that would
    /// make every honest device a second-hop launderer for the relay's swap.
    pub fn load_any_circle(&self, social: &Arc<HavenSocial>, reference: &str) -> Option<Vec<u8>> {
        self.adopt_legacy_name(reference);
        let f = self.dir.join(Self::file_name(reference)?);
        let stored = fs::read(&f).ok()?;
        for c in social.circles() {
            if let Some(open) = social.open_circle_media(c.id, stored.clone()) {
                return Self::checked(reference, open);
            }
        }
        Self::checked(reference, stored)
    }

    /// The on-disk path of the at-rest SEALED blob for a ref, when we hold it. For callers that must
    /// work off the file rather than read it into RAM (a several-hundred-MB video).
    pub fn sealed_path(&self, reference: &str) -> Option<PathBuf> {
        self.adopt_legacy_name(reference);
        let p = self.dir.join(Self::file_name(reference)?);
        if fs::exists(&p) { Some(p) } else { None }
    }

    /// The at-rest sealed blob for a ref — uploaded to the relay verbatim.
    pub fn raw_sealed(&self, reference: &str) -> Option<Vec<u8>> {
        self.adopt_legacy_name(reference);
        fs::read(self.dir.join(Self::file_name(reference)?)).ok()
    }

    /// Write a sealed blob fetched from the relay to disk, ATOMICALLY. Returns false (and writes
    /// nothing) for an empty body or an IO error — the caller treats that as a miss.
    ///
    /// Several lanes fetch the same small companion at the same moment (prefetch-before-notify, the
    /// missing-media sweep, push-ahead on announce). A plain `fs::write` truncates the live file
    /// before refilling it, so a sibling task's open-check could read 0 bytes mid-write, declare the
    /// copy "found but OPEN FAILED", delete it and blacklist the ref for the session — a satellite
    /// post's preview then never rendered on desktop. Write to a per-call temp and rename over the
    /// target instead: readers see the old file or the new one, never a truncated one. The temp is
    /// `incoming_*.part`-named so the cleanup inventory skips it and the orphan sweep reclaims a
    /// leaked one after its grace window.
    pub fn write_raw_sealed(&self, reference: &str, blob: &[u8]) -> bool {
        use std::sync::atomic::{AtomicU64, Ordering};
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let Some(name) = Self::file_name(reference) else { return false };
        if blob.is_empty() {
            return false;
        }
        let tmp = self.dir.join(format!(
            "incoming_{name}.{}-{}.raw.part",
            proc_tag(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        if fs::write(&tmp, blob).and_then(|_| fs::rename(&tmp, self.dir.join(name))).is_ok() {
            true
        } else {
            let _ = fs::remove_file(&tmp);
            false
        }
    }

    // ---- Chunked reassembly (large-media fix) -----------------------------------------------
    // A relay/S3 blob is capped at MAX_BLOB = 256 MB, so large sealed videos are transferred as 8 MB
    // chunks (see engine::upload_media / fetch_media_from_relay). On download we APPEND each chunk to a
    // temp file on disk — the full sealed blob is NEVER held in RAM at once — then adopt it.

    /// The (deterministic) reassembly file for an incoming chunked (sealed) transfer of
    /// `reference` — WITHOUT touching whatever partial is already there. The resumable relay
    /// restore appends to it across attempts; `new_sealed_part` is the start-fresh variant.
    pub fn sealed_part_path(&self, reference: &str) -> PathBuf {
        self.dir.join(format!("incoming_{}.part", Self::scratch_stem(reference)))
    }

    /// A fresh empty temp file to reassemble an incoming chunked (sealed) transfer for `reference`.
    pub fn new_sealed_part(&self, reference: &str) -> PathBuf {
        let p = self.sealed_part_path(reference);
        let _ = fs::remove_file(&p);
        let _ = fs::File::create(&p);
        p
    }

    /// Append one sealed chunk's bytes to the temp reassembly file (streaming — no full blob in RAM).
    pub fn append_sealed_part(&self, part: &Path, bytes: &[u8]) -> bool {
        use std::io::Write;
        fs::OpenOptions::new()
            .append(true)
            .open(part)
            .and_then(|mut f| f.write_all(bytes))
            .is_ok()
    }

    /// Move a fully-reassembled sealed temp file into place under `reference`.
    pub fn adopt_sealed_part(&self, reference: &str, part: &Path) -> bool {
        let Some(name) = Self::file_name(reference) else {
            let _ = fs::remove_file(part);
            return false;
        };
        fs::rename(part, self.dir.join(name)).is_ok()
    }

    // ---- Positional (peer-to-peer) reassembly ----------------------------------------------
    // The peer chunk path (frames 3/5/33) is different from the relay one above in two ways that
    // matter: its chunks are PLAINTEXT (each is opened on arrival) and they arrive OUT OF ORDER and
    // with gaps. So it can't append — it seeks to `index * chunkSize` and writes there, leaving a
    // sparse file with holes in exactly the right places. That is what makes a transfer resumable:
    // the partial is a real, restartable artifact rather than a `HashMap<u32, Vec<u8>>` in RAM that
    // dies with the process (which is what this replaced — along with its silent 1 GB cap, above
    // which a completed transfer was simply thrown away).
    //
    // Its scratch is named `incoming_p2p_…` — distinct from the sealed relay part for the same ref,
    // which would otherwise be the SAME file holding sealed bytes, and still `incoming_`-prefixed so
    // no sweep or inventory mistakes it for a stored blob. Nothing can name it as a storage key, so
    // `has(ref)` stays false until the whole thing is adopted.

    /// The scratch file name a peer reassembly of `reference` uses. Persisted (a NAME, not a path —
    /// the media dir differs per install) and matched by the orphan sweep's spare-list.
    pub fn part_name(reference: &str) -> String {
        format!("incoming_p2p_{}.part", Self::scratch_stem(reference))
    }

    pub fn part_path(&self, name: &str) -> PathBuf {
        self.dir.join(name)
    }

    /// A fresh, EMPTY part file for a peer reassembly starting from nothing. Truncating on purpose:
    /// leftovers from an abandoned transfer of the same ref would sit at offsets we never rewrite
    /// and fail the content-address check at adoption. Only ever called when no record exists —
    /// resuming an existing transfer must never come through here.
    pub fn new_plain_part(&self, reference: &str) -> PathBuf {
        let p = self.dir.join(Self::part_name(reference));
        let _ = fs::File::create(&p);
        p
    }

    /// Write one chunk's plaintext at its own offset. `false` on any IO failure, and the caller MUST
    /// treat that as "this chunk did not arrive": recording a chunk whose bytes aren't on disk is the
    /// one direction the persisted bitmap can be wrong in that leaves a permanent hole.
    pub fn write_part_at(&self, part: &Path, offset: u64, bytes: &[u8]) -> bool {
        use std::io::{Seek, SeekFrom, Write};
        fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .open(part)
            .and_then(|mut f| {
                f.seek(SeekFrom::Start(offset))?;
                f.write_all(bytes)
            })
            .is_ok()
    }

    /// Adopt a fully-reassembled PLAINTEXT part file as `reference`'s stored blob.
    ///
    /// The content address is verified BEFORE the seal and STREAMED, so a substituted or short
    /// partial is rejected without a hundreds-of-MB video ever landing in a `Vec` here — the same
    /// gate `store_under_ref` applies, minus its whole-file buffer. A rejected partial is deleted:
    /// its bytes can never become the ref they claim, so keeping them only strands the transfer.
    pub fn adopt_plain_part(
        &self,
        social: &Arc<HavenSocial>,
        circle_id: &str,
        reference: &str,
        part: &Path,
    ) -> bool {
        let Some(name) = Self::file_name(reference) else {
            let _ = fs::remove_file(part);
            return false;
        };
        if !mediaref::verify_file(reference, part) {
            eprintln!(
                "media REJECTED {}: reassembled bytes do not match its content address",
                &reference[..reference.len().min(12)]
            );
            let _ = fs::remove_file(part);
            return false;
        }
        let dst = self.dir.join(name);
        let sealed = social.seal_circle_media_file(
            circle_id.to_string(),
            part.to_string_lossy().into_owned(),
            dst.to_string_lossy().into_owned(),
        );
        if !sealed {
            // Same fallback as `store_file` (unknown circle / IO error in the file seal): seal in
            // memory, or keep the plaintext, rather than losing media we just spent a transfer on.
            let Ok(bytes) = fs::read(part) else { return false };
            let to_write = social
                .seal_circle_media(circle_id.to_string(), bytes.clone())
                .unwrap_or(bytes);
            if fs::write(&dst, &to_write).is_err() {
                return false;
            }
        }
        let _ = fs::remove_file(part);
        true
    }

    /// Re-seal an already-stored blob so EVERY circle in `targets` can open it — one blob, one
    /// content-addressed key, one upload (multi-circle posting with attachments).
    ///
    /// Attach time seals to the ORIGIN circle only; a post fanned out to several circles then
    /// references a blob the other circles' members cannot open. This opens the stored copy (origin
    /// circle first, then any circle), checks the plaintext still IS the ref (a tampered at-rest file
    /// is refused, never re-sealed into a fresh valid envelope), seals it once for `targets` via the
    /// core's `seal_circle_media[_file]_multi` and atomically replaces the file under the SAME hash
    /// name. The content address is the plaintext hash, so the ref never changes. The first target
    /// is the primary circle (`origin` when it is among them). Returns false, leaving the stored
    /// file untouched, when the blob is missing / unopenable / fails verification, or when any
    /// target is an unknown circle.
    pub fn reseal_for_circles(
        &self,
        social: &Arc<HavenSocial>,
        origin: &str,
        reference: &str,
        targets: &[String],
    ) -> bool {
        use std::sync::atomic::{AtomicU64, Ordering};
        static SEQ: AtomicU64 = AtomicU64::new(0);
        if Self::is_synthetic(reference) || targets.is_empty() {
            return false;
        }
        let mut ids: Vec<String> = Vec::new();
        if targets.iter().any(|t| t == origin) {
            ids.push(origin.to_string());
        }
        for t in targets {
            if !ids.contains(t) {
                ids.push(t.clone());
            }
        }
        let Some(name) = Self::file_name(reference) else { return false };
        self.adopt_legacy_name(reference);
        let dst = self.dir.join(name.as_str());
        let Ok(md) = fs::metadata(&dst) else { return false };
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let tag = format!("{}-{n}", proc_tag());
        if md.len() > 64 * 1024 * 1024 {
            // Big video: stay file→file so neither plaintext nor envelope is ever whole in RAM here.
            let plain = self.dir.join(format!("incoming_{name}.{tag}.plain.part"));
            let out = self.dir.join(format!("incoming_{name}.{tag}.reseal.part"));
            let cleanup = || {
                let _ = fs::remove_file(&plain);
                let _ = fs::remove_file(&out);
            };
            let opened = social.open_circle_media_file(
                origin.to_string(),
                dst.to_string_lossy().into_owned(),
                plain.to_string_lossy().into_owned(),
            );
            if !opened || !mediaref::verify_file(reference, &plain) {
                cleanup();
                return false;
            }
            let sealed = social.seal_circle_media_file_multi(
                ids,
                plain.to_string_lossy().into_owned(),
                out.to_string_lossy().into_owned(),
            );
            let ok = sealed && fs::rename(&out, &dst).is_ok();
            cleanup();
            return ok;
        }
        let Ok(stored) = fs::read(&dst) else { return false };
        let opened = social
            .open_circle_media(origin.to_string(), stored.clone())
            .or_else(|| social.circles().into_iter().find_map(|c| social.open_circle_media(c.id, stored.clone())))
            .unwrap_or(stored);
        let Some(plain) = Self::checked(reference, opened) else { return false };
        match social.seal_circle_media_multi(ids, plain) {
            Ok(blob) => self.write_raw_sealed(reference, &blob),
            Err(_) => false,
        }
    }

    /// Delete every stored media file (part of "start over").
    pub fn clear(&self) {
        if let Ok(entries) = fs::read_dir(&self.dir) {
            for e in entries.flatten() {
                let _ = fs::remove_file(e.path());
            }
        }
    }

    // ---- Deletion & GC ------------------------------------------------------------------
    // Blobs never deleted themselves: `purge_expired` drops the EVENTS but the sealed bytes lived
    // forever. Deletion is ref-driven — the engine hands back purged refs, the engine subtracts
    // anything a live event anywhere still names, and the rest is removed here. The orphan sweep
    // covers what purging can't reach (unsent/abandoned staging, stale `incoming_*.part` scratch).

    /// The on-disk file name a ref is stored under. Storage has always keyed on the LOCAL `bare_id`
    /// (desktop mints strip `v:`/`a:`/`i:`; inbound `img_`/`vid_`/`aud_` refs keep their prefix), so
    /// this is the one mapping both [`Self::delete`] and the sweep's keep-set must share.
    pub fn storage_name(reference: &str) -> String {
        // A ref from another member may be hostile: it never names a file outside the media dir.
        if bare_id(reference) != INVALID_REF_NAME { qualified_name(reference) } else { INVALID_REF_NAME.to_string() }
    }

    /// The key a ref was stored under before names carried the kind (the bare id). Only for reading
    /// state written by an older build (the evicted-media map); nothing new is ever written under it.
    pub fn legacy_storage_name(reference: &str) -> String {
        bare_id(reference).to_string()
    }

    /// Remove a ref's blob from disk. Only call with refs no live event references — the caller
    /// owns the in-use check. Returns the bytes freed.
    pub fn delete(&self, reference: &str) -> u64 {
        if Self::is_synthetic(reference) {
            return 0;
        }
        let Some(name) = Self::file_name(reference) else { return 0 };
        self.adopt_legacy_name(reference);
        let p = self.dir.join(name);
        let len = fs::metadata(&p).map(|m| m.len()).unwrap_or(0);
        if fs::remove_file(&p).is_ok() {
            len
        } else {
            0
        }
    }

    /// How many files past the grace window `keep` does not name, and how many there are at all (partials and
    /// dot files aside).
    pub fn orphan_count(&self, keep: &std::collections::HashSet<String>, grace_secs: u64) -> (usize, usize) {
        let cutoff = web_time::SystemTime::now().checked_sub(std::time::Duration::from_secs(grace_secs));
        let (mut orphans, mut stored) = (0, 0);
        for e in fs::read_dir(&self.dir).into_iter().flatten().flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            let Ok(md) = e.metadata() else { continue };
            if !md.is_file() || name.starts_with('.') || name.starts_with("incoming_") {
                continue;
            }
            stored += 1;
            let old = matches!((md.modified().ok(), cutoff), (Some(m), Some(c)) if m <= c);
            // (`promote_legacy` renames a file still under its old name; it is no orphan.)
            let named = keep.contains(&name) || PREFIXES.iter().any(|p| keep.contains(&format!("{p}{name}")));
            if old && !named {
                orphans += 1;
            }
        }
        (orphans, stored)
    }

    /// Delete every stored file whose name is not in `keep` (built by the caller from every
    /// circle's feed + comments + scheduled sends via [`Self::storage_name`]). A GRACE window skips
    /// anything modified recently: media staged in a composer but not yet posted and an in-flight
    /// `incoming_*.part` reassembly have fresh mtimes and no referencing event YET — age, not
    /// referencedness, is what makes those safe to judge. Dot-files (the GC stamp) are never touched.
    ///
    /// `live_parts` (part file NAME → epoch secs of its last progress, from
    /// [`crate::mediaresume::ReassemblyIndex::live_parts`]) names the partials belonging to a
    /// RESUMABLE peer transfer. Those are 99%-complete downloads waiting for the rest, not leaked
    /// scratch, and deleting them was half of why large media never arrived: the transfer survived
    /// in principle, and then this sweep threw the bytes away. They are spared until ABANDONED — no
    /// progress in [`crate::mediaresume::EXPIRY_SECS`] — after which they expire here regardless of
    /// the (longer) mtime grace, so a stalled transfer can't accumulate disk either.
    ///
    /// Returns (bytes_freed, files_removed).
    pub fn sweep_orphans(
        &self,
        keep: &std::collections::HashSet<String>,
        grace_secs: u64,
        live_parts: &std::collections::HashMap<String, u64>,
    ) -> (u64, usize) {
        let cutoff = web_time::SystemTime::now()
            .checked_sub(std::time::Duration::from_secs(grace_secs));
        let abandoned = web_time::SystemTime::now()
            .duration_since(web_time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0)
            .saturating_sub(crate::mediaresume::EXPIRY_SECS);
        let mut bytes = 0u64;
        let mut files = 0usize;
        if let Ok(entries) = fs::read_dir(&self.dir) {
            for e in entries.flatten() {
                let path = e.path();
                let Ok(md) = e.metadata() else { continue };
                if !md.is_file() {
                    continue;
                }
                let Some(name) = path.file_name().and_then(|n| n.to_str()) else { continue };
                if name.starts_with('.') || keep.contains(name) {
                    continue;
                }
                // A file still under its pre-qualification name that a live ref wants is MOVED to
                // that ref's qualified name, never judged an orphan.
                if self.promote_legacy(name, &|n| keep.contains(n)).is_some() {
                    continue;
                }
                match live_parts.get(name) {
                    Some(&progressed) if progressed > abandoned => continue, // live transfer — spare it
                    // Abandoned: judged by its own 24h expiry, not the 48h grace.
                    Some(_) => {}
                    None => {
                        let fresh = match (md.modified().ok(), cutoff) {
                            (Some(m), Some(c)) => m > c,
                            _ => true, // unreadable mtime = treat as fresh (never judge it)
                        };
                        if fresh {
                            continue;
                        }
                    }
                }
                bytes += md.len();
                files += 1;
                let _ = fs::remove_file(&path);
            }
        }
        (bytes, files)
    }

    // ---- Cleanup screen (#1) + local-limit sweep (#4) -----------------------------------
    // Storage keys on the LOCAL `bare_id` (== `storage_name`), so a stored file's basename IS the
    // storage_name a ref maps to. Both the size-sorted cleanup inventory and the age/size limit sweep
    // walk the dir; the caller joins the names back to events (and to the pinned/in-use/evicted sets).

    /// Every stored media blob with its size + mtime (unix secs), for the size-sorted "Manage media"
    /// screen and as the raw material the caller joins to owning events. Skips in-flight reassembly
    /// scratch (`incoming_*.part`) and hidden/dot files (the `.gc-stamp`). Returns (name, bytes,
    /// mtime_secs). Mirrors iOS `MediaStore.storedBlobs`.
    pub fn stored_blobs(&self) -> Vec<(String, u64, u64)> {
        let mut out = Vec::new();
        if let Ok(entries) = fs::read_dir(&self.dir) {
            for e in entries.flatten() {
                let Ok(md) = e.metadata() else { continue };
                if !md.is_file() {
                    continue;
                }
                let path = e.path();
                let Some(name) = path.file_name().and_then(|n| n.to_str()) else { continue };
                if name.starts_with('.') || name.starts_with("incoming_") {
                    continue;
                }
                let mtime = md
                    .modified()
                    .ok()
                    .and_then(|m| m.duration_since(web_time::UNIX_EPOCH).ok())
                    .map(|d| d.as_secs())
                    .unwrap_or(0);
                out.push((name.to_string(), md.len(), mtime));
            }
        }
        out
    }

    /// The client sibling of the relay's retention: evict this device's cached blobs by AGE then SIZE
    /// (oldest first) until under the caps. Unlike the orphan sweep, a blob a live event still
    /// references IS eligible here — it just becomes a re-downloadable placeholder (the caller records
    /// such refs in the evicted set so the missing-media sweep doesn't auto-refetch them). `pinned`
    /// (device-pin storage names) and composer-staged / in-flight media (fresh mtime, grace window)
    /// are never touched. `in_use` (feed+comment storage names) decides which evicted refs to record.
    /// Returns (bytes_freed, files_removed, evict-map of referenced deleted names -> bytes). Mirrors
    /// iOS `MediaStore.performLimitSweep`.
    pub fn perform_limit_sweep(
        &self,
        max_days: u32,
        max_gb: u32,
        pinned: &std::collections::HashSet<String>,
        in_use: &std::collections::HashSet<String>,
        grace_secs: u64,
    ) -> (u64, usize, std::collections::HashMap<String, u64>) {
        // Convert the user-facing whole-day / whole-GB caps into the raw seconds / bytes the walk
        // uses (0 = that cap is off). Splitting the unit conversion out keeps the walk testable with
        // small values (whole-GB / whole-day caps can't express a KB-scale unit test otherwise).
        let max_age_secs = (max_days as u64).saturating_mul(86_400);
        let max_bytes = (max_gb as u64).saturating_mul(1_000_000_000);
        self.limit_sweep_raw(max_age_secs, max_bytes, pinned, in_use, grace_secs)
    }

    /// [`Self::perform_limit_sweep`] with a size cap in BYTES and no age cap — for a host whose
    /// whole media cache lives in memory (a browser tab), where whole-gigabyte steps are too coarse.
    pub fn perform_size_sweep(
        &self,
        max_bytes: u64,
        pinned: &std::collections::HashSet<String>,
        in_use: &std::collections::HashSet<String>,
        grace_secs: u64,
    ) -> (u64, usize, std::collections::HashMap<String, u64>) {
        self.limit_sweep_raw(0, max_bytes, pinned, in_use, grace_secs)
    }

    /// The unit-testable core of [`Self::perform_limit_sweep`]: caps expressed as raw seconds / bytes
    /// (0 = off). Same age-then-size, oldest-first, pinned-skip semantics.
    fn limit_sweep_raw(
        &self,
        max_age_secs: u64,
        max_bytes: u64,
        pinned: &std::collections::HashSet<String>,
        in_use: &std::collections::HashSet<String>,
        grace_secs: u64,
    ) -> (u64, usize, std::collections::HashMap<String, u64>) {
        let mut evict: std::collections::HashMap<String, u64> = std::collections::HashMap::new();
        if max_age_secs == 0 && max_bytes == 0 {
            return (0, 0, evict);
        }
        let now = web_time::SystemTime::now()
            .duration_since(web_time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        struct Cand {
            path: PathBuf,
            name: String,
            bytes: u64,
            mtime: u64,
        }
        let mut cands: Vec<Cand> = Vec::new();
        let mut pinned_bytes = 0u64;
        if let Ok(entries) = fs::read_dir(&self.dir) {
            for e in entries.flatten() {
                let Ok(md) = e.metadata() else { continue };
                if !md.is_file() {
                    continue;
                }
                let path = e.path();
                let Some(name) = path.file_name().and_then(|n| n.to_str()).map(|s| s.to_string()) else { continue };
                if name.starts_with('.') || name.starts_with("incoming_") {
                    continue;
                }
                let (name, path) = match self.promote_legacy(&name, &|n| pinned.contains(n) || in_use.contains(n)) {
                    Some(q) => {
                        let p = self.dir.join(&q);
                        (q, p)
                    }
                    None => (name, path),
                };
                let bytes = md.len();
                if pinned.contains(&name) {
                    pinned_bytes += bytes; // device-pinned: never evict, but still counts toward the size cap
                    continue;
                }
                // Unreadable mtime → treat as fresh (never judge it).
                let Some(mtime) = md
                    .modified()
                    .ok()
                    .and_then(|m| m.duration_since(web_time::UNIX_EPOCH).ok())
                    .map(|d| d.as_secs())
                else {
                    continue;
                };
                if mtime + grace_secs > now {
                    continue; // too fresh to judge (composer-staged / in-flight)
                }
                cands.push(Cand { path, name, bytes, mtime });
            }
        }
        let mut marked: std::collections::HashSet<usize> = std::collections::HashSet::new();
        let mut order: Vec<usize> = Vec::new();
        // Age pass: anything older than the age cap.
        if max_age_secs > 0 {
            let age_cutoff = now.saturating_sub(max_age_secs);
            for (i, c) in cands.iter().enumerate() {
                if c.mtime < age_cutoff && marked.insert(i) {
                    order.push(i);
                }
            }
        }
        // Size pass: oldest-first until the (pinned + surviving) total is under the cap.
        if max_bytes > 0 {
            let cap = max_bytes;
            let mut survivors: Vec<usize> = (0..cands.len()).filter(|i| !marked.contains(i)).collect();
            survivors.sort_by_key(|&i| cands[i].mtime); // oldest first
            let mut total = pinned_bytes + survivors.iter().map(|&i| cands[i].bytes).sum::<u64>();
            let mut k = 0;
            while total > cap && k < survivors.len() {
                let i = survivors[k];
                if marked.insert(i) {
                    order.push(i);
                    total = total.saturating_sub(cands[i].bytes);
                }
                k += 1;
            }
        }
        let mut freed = 0u64;
        let mut files = 0usize;
        for i in order {
            let c = &cands[i];
            if fs::remove_file(&c.path).is_ok() {
                freed += c.bytes;
                files += 1;
                if in_use.contains(&c.name) {
                    evict.insert(c.name.clone(), c.bytes);
                }
            }
        }
        (freed, files, evict)
    }

    /// True when the persisted GC stamp is older than `min_interval_secs` (or absent) — gates the
    /// startup-throttled weekly sweep.
    pub fn gc_due(&self, min_interval_secs: u64) -> bool {
        let stamp = self.dir.join(".gc-stamp");
        match fs::metadata(&stamp).and_then(|m| m.modified()) {
            Ok(m) => web_time::SystemTime::now()
                .duration_since(m)
                .map(|d| d.as_secs() >= min_interval_secs)
                .unwrap_or(false),
            Err(_) => true,
        }
    }

    /// Record "a sweep just ran" (see [`Self::gc_due`]).
    pub fn touch_gc_stamp(&self) {
        let _ = fs::write(self.dir.join(".gc-stamp"), b"");
    }
}


/// A tag that keeps one process's temporary media files apart from another's. A browser has no
/// process id (asking for one PANICS there, and a panic stops the page's whole engine), and no
/// second process sharing its store either, so there the tag is a constant; the per-call
/// counter beside every use still keeps the names unique.
fn proc_tag() -> u32 {
    #[cfg(not(target_arch = "wasm32"))]
    {
        std::process::id()
    }
    #[cfg(target_arch = "wasm32")]
    {
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ref_kind_classification() {
        assert!(LocalMedia::is_video("v:abc"));
        assert!(!LocalMedia::is_video("a:abc"));
        assert!(!LocalMedia::is_video("abc"));
        assert!(LocalMedia::is_audio("a:abc"));
        assert!(!LocalMedia::is_audio("v:abc"));
        assert!(!LocalMedia::is_audio("abc"));
    }

    #[test]
    fn hostile_refs_never_escape_the_media_dir() {
        for bad in ["../state.json", "img_../../x", "a/b", "vid_/etc/passwd", "..", "img_..\\x", ".stamp", "", "img_", "x\0y", "C:evil"] {
            assert_eq!(bare_id(bad), INVALID_REF_NAME, "{bad:?}");
            assert_eq!(LocalMedia::storage_name(bad), INVALID_REF_NAME);
        }
        assert_eq!(bare_id("img_deadbeef"), "deadbeef");
        assert_eq!(bare_id("v:deadbeef"), "deadbeef");
        assert_eq!(bare_id("deadbeef"), "deadbeef");
    }

    #[test]
    fn synthetic_excludes_geo_but_keeps_media() {
        // geo: location pins carry no bytes and were never relay-storable → skip in sweeps.
        assert!(LocalMedia::is_synthetic("geo:36.213,-118.687,Place Name"));
        // Compose-time pairing markers (MediaVariants parity) — never fetchable, and the qa-dump's
        // real-refs reduction relies on this predicate covering every marker scheme.
        assert!(LocalMedia::is_synthetic("poster:vid_a:img_b"));
        assert!(LocalMedia::is_synthetic("orig:vid_a:vid_b"));
        assert!(LocalMedia::is_synthetic("thumb:img_a:img_b"));
        // Real media refs stay fetchable — img_/vid_/aud_, bare hashes, and legacy v:/i:/a:.
        assert!(!LocalMedia::is_synthetic("img_deadbeef"));
        assert!(!LocalMedia::is_synthetic("vid_deadbeef"));
        assert!(!LocalMedia::is_synthetic("aud_deadbeef"));
        assert!(!LocalMedia::is_synthetic("deadbeefcafe"));
        assert!(!LocalMedia::is_synthetic("v:deadbeef"));
        assert!(!LocalMedia::is_synthetic("i:deadbeef"));
        assert!(!LocalMedia::is_synthetic("a:deadbeef"));
    }

    #[test]
    fn malformed_refs_never_name_a_path() {
        // The media dir sits one level under a parent we can watch for escapes.
        let (_, base) = tmp_media();
        let media = LocalMedia::new(base.join("media"));
        let outside = base.join("x");
        let long = format!("img_{}", "a".repeat(200));
        for bad in ["../x", "/etc/passwd", "a/../../b", "..\\x", "img_../x", "img_", "", long.as_str()] {
            assert!(!media.write_raw_sealed(bad, b"sealed"), "{bad:?} must be refused");
            assert!(!media.has(bad));
            assert!(media.raw_sealed(bad).is_none());
            assert!(media.sealed_path(bad).is_none());
            assert_eq!(media.delete(bad), 0);
            let part = media.new_sealed_part(bad);
            assert_eq!(part.parent(), Some(base.join("media").as_path()), "scratch stays in the media dir");
            assert!(!media.adopt_sealed_part(bad, &part));
            assert!(!LocalMedia::part_name(bad).contains(['/', '\\']));
        }
        assert!(!outside.exists(), "nothing was written outside the media dir");
        // A legitimate ref still round-trips.
        let good = format!("img_{}", "ab".repeat(32));
        assert!(media.write_raw_sealed(&good, b"sealed"));
        assert!(media.has(&good));
        assert_eq!(media.raw_sealed(&good).as_deref(), Some(&b"sealed"[..]));
        std::fs::remove_dir_all(&base).ok();
    }

    #[test]
    fn bare_id_strips_every_prefix() {
        assert_eq!(bare_id("v:deadbeef"), "deadbeef");
        assert_eq!(bare_id("a:deadbeef"), "deadbeef");
        assert_eq!(bare_id("i:deadbeef"), "deadbeef");
        assert_eq!(bare_id("img_deadbeef"), "deadbeef");
        assert_eq!(bare_id("vid_deadbeef"), "deadbeef");
        assert_eq!(bare_id("aud_deadbeef"), "deadbeef");
        assert_eq!(bare_id("file_deadbeef"), "deadbeef");
        assert_eq!(bare_id("deadbeef"), "deadbeef");
    }

    #[test]
    fn kind_prefixes() {
        assert_eq!(MediaKind::Image.prefix(), "img_");
        assert_eq!(MediaKind::Video.prefix(), "vid_");
        assert_eq!(MediaKind::Audio.prefix(), "aud_");
        assert_eq!(MediaKind::File.prefix(), "file_");
    }

    #[test]
    fn modern_and_legacy_kind_detection() {
        assert!(LocalMedia::is_video("vid_abc"));
        assert!(LocalMedia::is_video("v:abc"));
        assert!(LocalMedia::is_audio("aud_abc"));
        assert!(LocalMedia::is_audio("a:abc"));
        assert!(LocalMedia::is_file_ref("file_abc"));
        assert!(!LocalMedia::is_video("img_abc"));
        assert!(!LocalMedia::is_file_ref("img_abc"));
    }

    #[test]
    fn audio_mime_sniffing() {
        assert_eq!(audio_mime(b"OggS\x00\x02..."), "audio/ogg");
        assert_eq!(audio_mime(&[0x1A, 0x45, 0xDF, 0xA3, 0x01]), "audio/webm");
        assert_eq!(audio_mime(b"\x00\x00\x00\x20ftypM4A "), "audio/mp4");
        assert_eq!(audio_mime(b"ID3\x03..."), "audio/mpeg");
        assert_eq!(audio_mime(b"unknownbytes"), "audio/webm"); // safe default
    }

    #[test]
    fn image_mime_sniffing() {
        assert_eq!(image_mime(&[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]), "image/png");
        assert_eq!(image_mime(b"GIF89a..."), "image/gif");
        assert_eq!(image_mime(b"RIFF\x00\x00\x00\x00WEBPVP8 "), "image/webp");
        assert_eq!(image_mime(b"\x00\x00\x00\x18ftypheic"), "image/heic");
        assert_eq!(image_mime(&[0xFF, 0xD8, 0xFF, 0xE0]), "image/jpeg");
        assert_eq!(image_mime(b"unknownbytes"), "image/jpeg"); // safe default
    }

    // ---- #1/#4 cleanup + limit-sweep primitives -------------------------------------------

    use std::collections::HashSet;

    /// A LocalMedia backed by a fresh unique temp dir.
    /// A scratch dir this test and no other owns.
    ///
    /// The nanosecond clock alone was NOT enough: `SystemTime::now()` is coarser than a nanosecond
    /// here, so two tests starting on different threads at the same instant got the SAME directory
    /// and swept each other's files — `limit_sweep_grace_protects_fresh_even_when_over_cap` deleted a
    /// 40-day-old blob belonging to `limit_sweep_age_...`, and both then failed by exactly one file.
    /// Intermittently, and only under `--test-threads > 1`, which is the default. A monotonic counter
    /// makes the name unique by construction.
    fn tmp_media() -> (LocalMedia, PathBuf) {
        static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let base = std::env::temp_dir().join(format!(
            "haven-localmedia-test-{}-{}-{}",
            std::process::id(),
            web_time::SystemTime::now().duration_since(web_time::UNIX_EPOCH).unwrap().as_nanos(),
            SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        (LocalMedia::new(base.clone()), base)
    }

    /// Write a `size`-byte blob whose mtime is `age_secs` in the past (portable via
    /// `File::set_modified`, stable since Rust 1.75).
    fn write_aged(dir: &Path, name: &str, size: usize, age_secs: u64) {
        let p = dir.join(name);
        fs::write(&p, vec![0u8; size]).unwrap();
        let when = web_time::SystemTime::now() - std::time::Duration::from_secs(age_secs);
        let f = fs::OpenOptions::new().write(true).open(&p).unwrap();
        f.set_modified(when).unwrap();
    }

    #[test]
    fn stored_blobs_lists_files_skipping_scratch_and_dotfiles() {
        let (m, dir) = tmp_media();
        fs::write(dir.join("aaaa"), vec![0u8; 1000]).unwrap();
        fs::write(dir.join("bbbb"), vec![0u8; 2000]).unwrap();
        fs::write(dir.join("incoming_cccc.part"), vec![0u8; 500]).unwrap(); // in-flight scratch → skip
        fs::write(dir.join(".gc-stamp"), b"").unwrap(); // dot-file → skip
        let mut blobs = m.stored_blobs();
        blobs.sort_by(|a, b| a.0.cmp(&b.0));
        let names: Vec<&str> = blobs.iter().map(|(n, _, _)| n.as_str()).collect();
        assert_eq!(names, vec!["aaaa", "bbbb"]);
        assert_eq!(blobs.iter().find(|(n, _, _)| n == "aaaa").unwrap().1, 1000);
        assert_eq!(blobs.iter().find(|(n, _, _)| n == "bbbb").unwrap().1, 2000);
        let _ = fs::remove_dir_all(&dir);
    }

    /// The half of the resume fix that lives here: the sweep that reclaims leaked scratch must not
    /// reclaim a 99%-complete download waiting for its last chunk — that was the second reason large
    /// media never arrived (the transfer survived, then the sweep threw the bytes away).
    #[test]
    fn sweep_spares_a_live_partial_and_expires_an_abandoned_one() {
        let (m, dir) = tmp_media();
        let now = web_time::SystemTime::now()
            .duration_since(web_time::UNIX_EPOCH).unwrap().as_secs();
        // Both are old enough for the 48h grace to judge them.
        write_aged(&dir, "incoming_p2p_live.part", 1000, 72 * 3600);
        write_aged(&dir, "incoming_p2p_dead.part", 1000, 72 * 3600);
        write_aged(&dir, "incoming_p2p_untracked.part", 1000, 72 * 3600);
        let live: std::collections::HashMap<String, u64> = [
            ("incoming_p2p_live.part".to_string(), now - 60), // progress a minute ago
            ("incoming_p2p_dead.part".to_string(), now - crate::mediaresume::EXPIRY_SECS - 60),
        ]
        .into_iter()
        .collect();
        let (_, files) = m.sweep_orphans(&HashSet::new(), 48 * 3600, &live);
        assert!(dir.join("incoming_p2p_live.part").exists(), "a live reassembly's bytes must survive");
        assert!(!dir.join("incoming_p2p_dead.part").exists(), "no progress in 24h = abandoned");
        // A partial with no record at all (e.g. the sealed relay reassembly) keeps the old 48h rule.
        assert!(!dir.join("incoming_p2p_untracked.part").exists());
        assert_eq!(files, 2);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_partial_is_never_mistaken_for_a_stored_blob() {
        // `has(ref)` must stay FALSE until every chunk is in, or the feed renders a hole and the
        // missing-media sweep stops asking for the rest. The part name is unreachable as a
        // storage key: storage keys are `bare_id(ref)`, which can never grow an `incoming_p2p_`
        // prefix or a `.part` suffix.
        let (m, dir) = tmp_media();
        let reference = "vid_deadbeef";
        let part = m.new_plain_part(reference);
        assert!(m.write_part_at(&part, 0, b"first chunk"));
        assert!(part.exists());
        assert!(!m.has(reference), "a partial must not answer has()");
        assert!(m.stored_blobs().is_empty(), "nor appear in the media inventory");
        // Built on `bare_id` / `storage_name`, which strips modern img_/vid_/aud_/file_ and legacy
        // v:/a:/i: so the part name matches the on-disk content hash the finished blob is stored under.
        assert_eq!(LocalMedia::part_name(reference), "incoming_p2p_vid_deadbeef.part");
        assert_eq!(LocalMedia::part_name("v:deadbeef"), "incoming_p2p_vid_deadbeef.part");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn positional_writes_fill_holes_in_any_order() {
        // Chunks arrive out of order and with gaps; the partial is a sparse file whose holes are in
        // exactly the right places, which is the whole basis of resuming one.
        let (m, dir) = tmp_media();
        let part = m.new_plain_part("img_x");
        assert!(m.write_part_at(&part, 8, b"CCCC")); // chunk 2 first
        assert!(m.write_part_at(&part, 0, b"AAAA")); // then chunk 0
        assert!(m.write_part_at(&part, 4, b"BBBB")); // then the hole between them
        assert_eq!(fs::read(&part).unwrap(), b"AAAABBBBCCCC");
        // A re-sent chunk is a rewrite of identical bytes at the same offset — never an append.
        assert!(m.write_part_at(&part, 4, b"BBBB"));
        assert_eq!(fs::read(&part).unwrap().len(), 12);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn limit_sweep_off_when_both_caps_zero() {
        let (m, dir) = tmp_media();
        write_aged(&dir, "aaaa", 1000, 100 * 86_400); // ancient, but caps off → untouched
        let (freed, files, evict) = m.perform_limit_sweep(0, 0, &HashSet::new(), &HashSet::new(), 0);
        assert_eq!((freed, files, evict.len()), (0, 0, 0));
        assert!(dir.join("aaaa").exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn limit_sweep_age_deletes_old_skips_fresh_and_pinned_records_evict() {
        let (m, dir) = tmp_media();
        write_aged(&dir, "old_ref", 1000, 40 * 86_400); // 40 days — older than the 30-day cap
        write_aged(&dir, "old_orphan", 1000, 40 * 86_400); // old, but not referenced
        write_aged(&dir, "old_pinned", 1000, 40 * 86_400); // old, but device-pinned
        write_aged(&dir, "fresh_ref", 1000, 1 * 86_400); // 1 day — under the cap
        let pinned: HashSet<String> = ["old_pinned".into()].into_iter().collect();
        let in_use: HashSet<String> = ["old_ref".into(), "fresh_ref".into()].into_iter().collect();
        // 30-day age cap, no size cap, small grace so nothing is "too fresh to judge".
        let (freed, files, evict) = m.perform_limit_sweep(30, 0, &pinned, &in_use, 3600);
        assert_eq!(files, 2); // old_ref + old_orphan
        assert_eq!(freed, 2000);
        assert!(!dir.join("old_ref").exists() && !dir.join("old_orphan").exists()); // both deleted
        assert!(dir.join("old_pinned").exists()); // pinned never touched
        assert!(dir.join("fresh_ref").exists()); // fresh never touched
        // Only the REFERENCED deletion is recorded evicted (→ "Download" placeholder); the orphan isn't.
        assert_eq!(evict.get("old_ref"), Some(&1000));
        assert!(!evict.contains_key("old_orphan"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn limit_sweep_size_evicts_oldest_first_and_skips_pinned() {
        let (m, dir) = tmp_media();
        // Use the raw (bytes/secs) core so a KB-scale size cap is expressible.
        write_aged(&dir, "oldest", 1000, 30 * 86_400);
        write_aged(&dir, "middle_pinned", 1000, 20 * 86_400);
        write_aged(&dir, "newest_ref", 1000, 10 * 86_400);
        let pinned: HashSet<String> = ["middle_pinned".into()].into_iter().collect();
        let in_use: HashSet<String> = ["oldest".into(), "newest_ref".into()].into_iter().collect();
        // Cap 1500 bytes: pinned (1000) counts toward the total, so 500 of budget remains for the two
        // candidates (2000 bytes). Oldest-first eviction removes "oldest" (1000) → total 2000 ≤ 1500? no.
        // total starts pinned(1000)+cands(2000)=3000; remove oldest → 2000; still > 1500 → remove
        // newest_ref → 1000 ≤ 1500 stop. Both candidates evicted; pinned retained.
        let (freed, files, evict) = m.limit_sweep_raw(0, 1500, &pinned, &in_use, 3600);
        assert_eq!(files, 2);
        assert_eq!(freed, 2000);
        assert!(dir.join("middle_pinned").exists()); // pinned never evicted
        assert!(!dir.join("oldest").exists() && !dir.join("newest_ref").exists());
        assert_eq!(evict.get("oldest"), Some(&1000)); // referenced → recorded
        assert_eq!(evict.get("newest_ref"), Some(&1000));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn limit_sweep_size_under_cap_removes_nothing() {
        let (m, dir) = tmp_media();
        write_aged(&dir, "a", 1000, 30 * 86_400);
        write_aged(&dir, "b", 1000, 30 * 86_400);
        // 5000-byte cap, 2000 bytes on disk → nothing over cap.
        let (freed, files, evict) = m.limit_sweep_raw(0, 5000, &HashSet::new(), &HashSet::new(), 3600);
        assert_eq!((freed, files, evict.len()), (0, 0, 0));
        assert!(dir.join("a").exists() && dir.join("b").exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn limit_sweep_grace_protects_fresh_even_when_over_cap() {
        let (m, dir) = tmp_media();
        write_aged(&dir, "a", 1000, 10); // 10s old
        write_aged(&dir, "b", 1000, 10);
        // Tiny cap but a 1-day grace window → both are too fresh to judge, nothing removed.
        let (freed, files, _e) = m.limit_sweep_raw(0, 1, &HashSet::new(), &HashSet::new(), 86_400);
        assert_eq!((freed, files), (0, 0));
        assert!(dir.join("a").exists() && dir.join("b").exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn bare_id_matches_prefixed_and_bare_refs() {
        // Storage names carry the KIND: legacy single-letter refs map to their modern prefix, and
        // `legacy_storage_name` is the bare id older builds keyed their state on.
        assert_eq!(LocalMedia::storage_name("v:deadbeef"), "vid_deadbeef");
        assert_eq!(LocalMedia::storage_name("a:deadbeef"), "aud_deadbeef");
        assert_eq!(LocalMedia::storage_name("i:deadbeef"), "img_deadbeef");
        assert_eq!(LocalMedia::storage_name("deadbeef"), "deadbeef");
        assert_eq!(LocalMedia::storage_name("img_deadbeef"), "img_deadbeef");
        assert_eq!(LocalMedia::storage_name("vid_deadbeef"), "vid_deadbeef");
        assert_eq!(LocalMedia::storage_name("aud_deadbeef"), "aud_deadbeef");
        assert_eq!(LocalMedia::storage_name("file_deadbeef"), "file_deadbeef");
        for r in ["v:deadbeef", "a:deadbeef", "i:deadbeef", "deadbeef", "img_deadbeef", "vid_deadbeef", "aud_deadbeef", "file_deadbeef"] {
            assert_eq!(LocalMedia::legacy_storage_name(r), "deadbeef");
        }
        assert_eq!(bare_id("v:deadbeef"), "deadbeef");
        assert_eq!(bare_id("img_deadbeef"), "deadbeef");
        assert_eq!(bare_id("vid_abc"), "abc");
    }

    /// The satellite-preview race: several lanes fetch the same companion at once. A reader must
    /// never observe the stored blob truncated — that is what produced "found (0B) but OPEN FAILED"
    /// and blacklisted a perfectly good preview for the session.
    #[test]
    fn raw_sealed_write_is_atomic_under_concurrent_writers() {
        let (m, dir) = tmp_media();
        let m = Arc::new(m);
        let blob = vec![0x5au8; 64 * 1024];
        assert!(m.write_raw_sealed("img_cafef00d", &blob));
        let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let writers: Vec<_> = (0..3)
            .map(|_| {
                let (m, blob, stop) = (m.clone(), blob.clone(), stop.clone());
                std::thread::spawn(move || {
                    while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                        assert!(m.write_raw_sealed("img_cafef00d", &blob));
                    }
                })
            })
            .collect();
        for _ in 0..2000 {
            let got = m.raw_sealed("img_cafef00d").expect("never missing mid-rewrite");
            assert_eq!(got.len(), blob.len(), "a reader saw a truncated blob");
        }
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        for w in writers {
            w.join().unwrap();
        }
        // No temp files left behind, and the cleanup inventory only ever sees the blob itself.
        let names: Vec<String> = fs::read_dir(&dir)
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(names, vec!["img_cafef00d".to_string()], "stray temp files: {names:?}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn empty_raw_sealed_body_is_a_miss_not_a_stored_copy() {
        let (m, dir) = tmp_media();
        assert!(!m.write_raw_sealed("img_beef", b""));
        assert!(!m.has("img_beef"), "an empty relay body must not become a held (\"corrupt\") blob");
        assert!(m.write_raw_sealed("img_beef", b"sealed"));
        assert!(m.has("img_beef"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn fetch_claim_is_single_flight_and_released_on_drop() {
        let (m, dir) = tmp_media();
        let first = m.claim_fetch("img_abc").expect("first claim wins");
        assert!(m.fetch_in_flight("img_abc"));
        // Same storage key for a modern and a legacy spelling of one kind — they race on one file.
        assert!(m.claim_fetch("i:abc").is_none());
        // A different kind is a different file, so it is its own claim.
        assert!(m.claim_fetch("vid_abc").is_some());
        assert!(m.claim_fetch("img_abc").is_none());
        // Other refs are independent.
        assert!(m.claim_fetch("img_def").is_some());
        drop(first); // also what a cancelled (timed-out) future does
        assert!(!m.fetch_in_flight("img_abc"));
        assert!(m.claim_fetch("img_abc").is_some());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_photo_and_a_video_with_one_id_never_share_a_file() {
        let (m, dir) = tmp_media();
        let id = "ab".repeat(32);
        assert!(m.write_raw_sealed(&format!("img_{id}"), b"photo-bytes"));
        assert!(!m.has(&format!("vid_{id}")), "a video ref must not find the photo's file");
        assert!(m.write_raw_sealed(&format!("vid_{id}"), b"video-bytes"));
        assert_eq!(m.raw_sealed(&format!("img_{id}")).unwrap(), b"photo-bytes");
        assert_eq!(m.raw_sealed(&format!("vid_{id}")).unwrap(), b"video-bytes");
        // Legacy single-letter refs of a kind are the same file as the modern ref of that kind.
        assert_eq!(m.raw_sealed(&format!("i:{id}")).unwrap(), b"photo-bytes");
        assert_eq!(m.raw_sealed(&format!("v:{id}")).unwrap(), b"video-bytes");
        assert_eq!(LocalMedia::storage_name(&format!("v:{id}")), format!("vid_{id}"));
        let mut names: Vec<String> = m.stored_blobs().into_iter().map(|b| b.0).collect();
        names.sort();
        assert_eq!(names, vec![format!("img_{id}"), format!("vid_{id}")]);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn files_stored_under_the_old_bare_name_are_moved_without_loss() {
        let (m, dir) = tmp_media();
        fs::create_dir_all(&dir).unwrap();
        let id = "cd".repeat(32);
        // Three pre-migration files, named by the bare id only.
        let (a, b, c) = ("11".repeat(32), "22".repeat(32), "33".repeat(32));
        for (n, bytes) in [(&id, &b"sealed-photo"[..]), (&a, &b"sealed-a"[..]), (&b, &b"sealed-b"[..]), (&c, &b"orphan"[..])] {
            fs::write(dir.join(n), bytes).unwrap();
        }
        // Read path: the first ref that asks moves the file; the other kind then misses.
        assert!(m.has(&format!("img_{id}")));
        assert_eq!(m.raw_sealed(&format!("img_{id}")).unwrap(), b"sealed-photo", "no data lost");
        assert!(!fs::exists(dir.join(&id)), "the old name is gone");
        assert!(!m.has(&format!("vid_{id}")), "and the file does not answer for another kind");
        // Startup path: referenced refs are moved in bulk, by their own kind.
        let refs = vec![format!("v:{a}"), format!("aud_{b}")];
        m.adopt_legacy_names(refs.iter());
        assert_eq!(m.raw_sealed(&format!("vid_{a}")).unwrap(), b"sealed-a");
        assert_eq!(m.raw_sealed(&format!("aud_{b}")).unwrap(), b"sealed-b");
        // Sweep path: a still-bare file that a live ref wants is moved, not deleted; a true orphan goes.
        let d = "44".repeat(32);
        fs::write(dir.join(&d), b"sealed-d").unwrap();
        let keep: HashSet<String> =
            [format!("file_{d}"), format!("img_{id}"), format!("vid_{a}"), format!("aud_{b}")].into_iter().collect();
        let (_, files) = m.sweep_orphans(&keep, 0, &std::collections::HashMap::new());
        assert_eq!(files, 1, "only the unreferenced bare file {c} is removed");
        assert!(!fs::exists(dir.join(&c)));
        assert_eq!(m.raw_sealed(&format!("file_{d}")).unwrap(), b"sealed-d");
        // Limit sweep: a pinned bare-named file is recognised through its qualified pin and survives.
        let e = "55".repeat(32);
        fs::write(dir.join(&e), b"sealed-e").unwrap();
        let pinned: HashSet<String> = [format!("img_{e}")].into_iter().collect();
        let (_, removed, _) = m.limit_sweep_raw(0, 1, &pinned, &HashSet::new(), 0);
        assert!(fs::exists(dir.join(format!("img_{e}"))), "the pinned file was kept ({removed} others went)");
        let _ = fs::remove_dir_all(&dir);
    }
}

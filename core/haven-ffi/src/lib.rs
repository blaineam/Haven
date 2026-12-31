//! `haven_ffi` — the UniFFI surface that bridges `haven-p2p` to Swift (and Kotlin).
//!
//! Keeps the exposed API tiny and Swift-friendly: an [`Account`] object, a couple of
//! free functions, and plain records. All the security-critical logic stays in
//! `haven-p2p`; this is only the boundary.

use std::sync::{Arc, Mutex};

use std::collections::{HashMap, HashSet};

#[cfg(not(target_arch = "wasm32"))]
use haven_net::Node;
#[cfg(not(target_arch = "wasm32"))]
use haven_net::blobstore::BlobClient;
#[cfg(not(target_arch = "wasm32"))]
use std::path::PathBuf;
use haven_p2p::crypto::{decapsulate, encapsulate_to, open, seal, Encapsulation, SealBuffer};
use haven_p2p::device::{
    admin_closure, circle_fully_compact_wire_capable, circle_fully_mls_capable,
    circle_fully_seed_drop_capable, circle_id_binds_creator,
    mint_owned_circle_id, recipients_with_devices_gated_where, recipients_with_devices_where, AdminGrant,
    CircleUpgrade, ContactDevices, DeviceCredential, DeviceList, SeedDropCapability,
};
use haven_p2p::webpolicy::CircleWebPolicy;
// Only the golden reference bundle builder (`bundle_reference.rs`, tests) still calls the unfiltered form.
#[cfg(test)]
use haven_p2p::device::recipients_with_devices_gated;
use haven_p2p::treekem;
use haven_p2p::transport;
use haven_p2p::identity::{Identity, HavenId};
use haven_p2p::link::HavenLink;
use haven_p2p::social::{
    content_key_from_tail, open_bytes_with_content_key, open_item_key_grant, seal_item_key_grant, sealed_blob_id,
    open_bytes_with_epoch, seal_buffer, seal_buffer_with_epochs, seal_bytes_with_epochs,
    build_activity, build_feed, is_expired, open_bytes, open_event, seal_bytes, seal_event, Event,
    EventKind, FeedPoll, Group, SealedEnvelope, SealedParts, TrackRef,
};
use haven_p2p::groupkey::{
    mailbox_prefix, new_circle_secret, new_epoch_key, open_event_in_epoch_authored, open_key_commit,
    seal_event_in_epoch, seal_event_ratcheted, seal_key_commit, EpochEnvelope, OpenedKeyCommit,
};

/// The seed-drop protocol version this build advertises (S0). A build with the S1 receive-side verifier
/// advertises v1 so peers can NEGOTIATE the migration; nothing in this release *acts* on it to change
/// what gets sealed or who signs — it is the rail a later release flips on.
const SEED_DROP_VERSION: u32 = 1;

/// The MLS (TreeKEM) protocol version this build advertises (M0, docs/TREEKEM-DESIGN.md §7.1). Rides
/// the signed profile beside `sd` so peers can NEGOTIATE the per-circle migration; nothing in this
/// release *acts* on it to change what gets sealed or who signs — it is the rail a later release
/// flips on. Advertised in the PROFILE only: the roster trailer is not appendable
/// (`SeedDropCapability::from_bytes` consumes the rest as signature, so appending would break every
/// existing peer's seed-drop verify mid-migration).
///
/// `2` = this build also runs version 2 of the tree (docs/formal/PROTOCOL-SPEC.md §16): its own leaf
/// key in a signed key package, one-time Welcome keys. Shipped builds test `ml >= 1`, so `2` still
/// counts as MLS-capable for them. The marker is ACCOUNT-level: it gates only whether a device
/// publishes a key package; the v2 genesis itself needs a key package from every authorized device.
const MLS_VERSION: u32 = 2;

#[cfg(test)]
thread_local! {
    /// Tests only: the `ml` version engines created on this thread advertise (and seed for their own
    /// account). The v1-tree tests pin it to 1 so they keep exercising a fleet that never migrates.
    static TEST_MLS_VERSION: std::cell::Cell<u32> = const { std::cell::Cell::new(MLS_VERSION) };
}

/// The `ml` value this engine advertises in its profile card.
fn mls_version_advertised() -> u32 {
    #[cfg(test)]
    {
        TEST_MLS_VERSION.with(|v| v.get())
    }
    #[cfg(not(test))]
    {
        MLS_VERSION
    }
}

/// Compact-envelope capability version (`docs/SATELLITE-DESIGN.md` §6, S0 write-side). Advertised as
/// `cw` in the account-signed profile card, exactly like `sd` and `ml`. `1` means "this build can
/// READ the tagged binary `EpochEnvelope` container"; a circle whose every member advertises it
/// starts being WRITTEN that container, which is ~3.5x smaller on the wire.
const COMPACT_WIRE_VERSION: u32 = 1;

/// Wire tags prefixed to an envelope so `receive` can route it. Legacy (untagged) envelopes are raw
/// JSON beginning with `{` (0x7b), so any tag byte we choose that isn't `{` is unambiguous.
const TAG_EPOCH_EVENT: u8 = 0x02; // an EpochEnvelope (event sealed under a circle epoch key)
const TAG_KEY_COMMIT: u8 = 0x03; // a SealedEnvelope carrying a circle epoch key (KeyCommit)
const TAG_DEVICE_ROSTER: u8 = 0x04; // an account's signed device roster (DeviceList + DeviceCredentials)
// TreeKEM M2 SHADOW wire tags (docs/TREEKEM-DESIGN.md §3.4, continuing 0x02/0x03/0x04). They ride
// the same mailbox as everything else and are only EMITTED for fully-MLS-capable circles (§7.3), so
// a legacy/non-MLS peer essentially never fetches one; if it does, its tag byte isn't `{` (0x7b) so
// the raw-JSON `receive_legacy` arm fails the parse and returns a harmless per-envelope error — the
// exact unknown-tag behavior every corrupt envelope already gets. An M2 peer routes them to the
// SHADOW handlers below, which never touch content state (the tree is compared, never consumed).
const TAG_MLS_COMMIT: u8 = 0x05; // a treekem::Commit (a ratchet-tree commit; genesis carries the Adds)
const TAG_MLS_WELCOME: u8 = 0x06; // a SealedEnvelope delivering a joiner's shadow secrets to its device
const TAG_MLS_PROPOSAL: u8 = 0x07; // a treekem::Proposal (reserved; unbundled proposals — M4 roster path)
// MLS M3 wire tags (docs/TREEKEM-DESIGN.md §7.2 join gate, §4.3 authority). Same additive contract:
// any non-`{` tag a legacy peer fetches fails its raw-JSON parse and errors per-envelope harmlessly.
const TAG_MLS_JOIN: u8 = 0x08; // a signed join ack: "device D holds genesis G's Welcome" (the §7.2 gate)
const TAG_ADMIN_GRANT: u8 = 0x09; // an account-signed device::AdminGrant riding the circle control lane
const TAG_CIRCLE_UPGRADE: u8 = 0x0a; // a device::CircleUpgrade offer: legacy circle → creator-bound successor
// Per-circle consent to web devices (docs/WEB-PARITY.md). Same additive contract as the tags above:
// a build that predates it fails the raw-JSON parse of this envelope and moves on.
const TAG_WEB_POLICY: u8 = 0x0b; // an account-signed webpolicy::CircleWebPolicy riding the circle control lane
// Version 2 of the tree (docs/formal/PROTOCOL-SPEC.md §16, `keying_v2.rs`). Its OWN tag family, so a
// build that only speaks the v1 tree never parses a v2 wire: there an unknown tag falls to the
// raw-JSON `receive_legacy` arm, fails the parse and returns a per-envelope error — it is neither
// stored nor parked for retry (`TREE_RETRYABLE` is only ever set by the v1 handlers). Emitted only
// once every member account advertises `ml >= 2`.
const TAG_MLS2_KEYPACKAGE: u8 = 0x10; // a keypackage::KeyPackage: a device's own leaf key + one-time Welcome key
const TAG_MLS2_COMMIT: u8 = 0x11; // a treekem::Commit on a v2 chain
const TAG_MLS2_WELCOME: u8 = 0x12; // a SealedEnvelope to a key package's one-time init key (keypackage::WelcomeV2)
const TAG_MLS2_JOIN: u8 = 0x13; // a signed v2 join ack: "device D entered at commit C"

/// An upgrade offer awaiting the user's decision: "`from_hex` says this legacy circle's creator-bound
/// successor is `new_circle_id`". The signature and the successor's binding to `from_hex` are already
/// verified; what CANNOT be verified is that `from_hex` created the legacy circle, because legacy
/// circles never recorded an owner. Show who is claiming it and let the user choose.
/// One custom emoji in a circle's shared set (see `haven_p2p::emoji`).
#[derive(uniffi::Record, Clone, Debug)]
pub struct CircleEmojiFfi {
    pub name: String,
    pub content_ref: String,
    pub animated: bool,
    pub w: u32,
    pub h: u32,
    pub bytes: u64,
    pub author: String,
    /// The `:name#ref8:` string used as a reaction and as the inline token in message text.
    pub token: String,
}

#[derive(uniffi::Record, Clone, Debug)]
pub struct CircleUpgradeOffer {
    pub legacy_circle_id: String,
    pub new_circle_id: String,
    /// The account offering the upgrade — show this identity to the user before they accept.
    pub from_hex: String,
    pub name: String,
    /// True when I authored this offer (my own circle) — no confirmation needed.
    pub mine: bool,
}

/// One blob a post, comment or edit names, with the circle it was posted in.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct MediaRefFfi {
    pub circle_id: String,
    pub reference: String,
}

/// One page of a circle's history for OWN-DEVICE handoff (`export_history_page`): the sealed bundle,
/// plus the paging cursor the caller passes back as `before_ms` for the next (older) page.
#[derive(uniffi::Record, Clone, Debug)]
pub struct HistoryPageFfi {
    /// Roster + key commit + tree wires + the page's events, re-sealed under my current epoch.
    pub envelopes: Vec<Vec<u8>>,
    /// `created_at` of the oldest event on this page — the next page's `before_ms`.
    pub oldest_ms: u64,
    /// Events on this page. 0 = the beginning of this circle's history has been reached.
    pub events: u32,
    /// Every media-list entry the page's events carry (posts, comments, edits) — content refs AND
    /// the variant markers (`thumb:…`, `poster:…`) exactly as signed, deduped. The handoff sends
    /// the blobs these name alongside the page, so the new device isn't left fetching them lazily.
    pub media_refs: Vec<String>,
}

/// Content-epoch namespace for MLS-keyed circles (M3, §4.5). When the keying flip is live, the
/// circle's content seals under `MLS_EPOCH_BASE + tree_epoch` instead of a legacy sender-keys epoch.
/// The huge offset keeps tree epochs from ever colliding with the small legacy epoch numbers already
/// in `my_epoch_keys` — so PARK (revert to legacy) never confuses a stale legacy key with a tree key,
/// and the two epoch spaces coexist in the SAME maps with zero change to the content path's lookups.
const MLS_EPOCH_BASE: u64 = 1 << 40;

/// Content-epoch namespace of the v2 tree: `MLS2_EPOCH_BASE + tree_epoch`. Above the v1 namespace,
/// so a v2 key never collides with a v1 or sender-keys key in the same maps and sorts after them.
const MLS2_EPOCH_BASE: u64 = 1 << 41;

/// Which key lane a content epoch belongs to: 0 = sender keys (KeyCommit), 1 = the v1 tree, 2 = the
/// v2 tree.
fn epoch_lane(epoch: u64) -> u8 {
    if epoch >= MLS2_EPOCH_BASE {
        2
    } else if epoch >= MLS_EPOCH_BASE {
        1
    } else {
        0
    }
}

/// Which of `epochs` (one author's key slots) the pruner keeps.
///
/// The retention window is applied PER LANE: each lane keeps its own `keep` most recent epochs.
/// One numeric window over all lanes cannot work — a tree key's epoch number is 2^40 or more, so
/// four tree keys evicted every sender key, including the current one, and a circle that parked
/// back to sender keys after four tree epochs had nothing to seal under (and its peers pruned each
/// sender key the moment it arrived).
///
/// A lane that is NOT keying the circle shrinks to its single newest key once the active lane
/// holds a full window: by then every post has been re-sealed under the active lane several times
/// over, and a lane nothing is added to would otherwise keep four old keys for ever. That newest
/// key is what a park (or the flip to the next tree) picks up from. `protect` (my current
/// sender-keys epoch) is never pruned.
fn epochs_to_keep(epochs: &[u64], active_lane: u8, keep: usize, protect: Option<u64>) -> HashSet<u64> {
    let active_full = epochs.iter().filter(|e| epoch_lane(**e) == active_lane).count() >= keep;
    let mut kept: HashSet<u64> = HashSet::new();
    for lane in 0..=2u8 {
        let mut of_lane: Vec<u64> = epochs.iter().copied().filter(|e| epoch_lane(*e) == lane).collect();
        of_lane.sort_unstable_by_key(|e| std::cmp::Reverse(*e));
        let n = if lane == active_lane || !active_full { keep } else { 1 };
        kept.extend(of_lane.into_iter().take(n));
    }
    if let Some(p) = protect.filter(|p| epochs.contains(p)) {
        kept.insert(p);
    }
    kept
}

uniffi::setup_scaffolding!();

/// DIAGNOSTIC: install a tracing subscriber that appends iroh/noq connection-level logs to
/// `<dir>/iroh-trace.log`, so a specific relay dial can be watched step-by-step (candidate paths,
/// hole-punch attempts, DERP fallback, connect, and the blob accept/serve on the far side). Idempotent;
/// safe no-op if a subscriber is already set. Never panics (falls back to a sink on file error).
#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export]
pub fn init_logging(dir: String) {
    use std::sync::Once;
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let path = std::path::PathBuf::from(&dir).join("iroh-trace.log");
        // Cap the file: it appends debug-level connection logs for the app's whole life and had
        // grown unbounded (370MB observed on a daily-driver Mac). Start fresh past ~16MB.
        if std::fs::metadata(&path).map(|m| m.len() > 16 * 1024 * 1024).unwrap_or(false) {
            let _ = std::fs::remove_file(&path);
        }
        let filter = tracing_subscriber::EnvFilter::new(
            "iroh=debug,iroh_relay=debug,iroh_net=debug,noq=info,haven_net=debug",
        );
        // One shared handle (Mutex<File> is a MakeWriter) — the previous per-line open/append/close
        // was needless I/O churn during connection storms (exactly when this log is busiest).
        let file: Box<dyn std::io::Write + Send> =
            match std::fs::OpenOptions::new().create(true).append(true).open(&path) {
                Ok(f) => Box::new(f),
                Err(_) => Box::new(std::io::sink()),
            };
        let _ = tracing_subscriber::fmt()
            .with_env_filter(filter)
            .with_ansi(false)
            .with_writer(std::sync::Mutex::new(file))
            .try_init();
    });
}

/// What an image's header says (see `haven_p2p::emoji::sniff_image`). `format` is `png|gif|webp|jpeg`.
#[derive(uniffi::Record, Clone, Debug)]
pub struct EmojiImageInfoFfi {
    pub format: String,
    pub w: u32,
    pub h: u32,
    pub animated: bool,
}

/// Read dimensions + animation from the first bytes of a PNG / GIF / WebP / JPEG. `None` = not a
/// supported image (reject it; never guess). Shared so every platform agrees on what "animated" is.
#[uniffi::export]
pub fn emoji_sniff_image(bytes: Vec<u8>) -> Option<EmojiImageInfoFfi> {
    use haven_p2p::emoji::{sniff_image, ImageFormat};
    sniff_image(&bytes).map(|i| EmojiImageInfoFfi {
        format: match i.format { ImageFormat::Png => "png", ImageFormat::Gif => "gif", ImageFormat::Webp => "webp", ImageFormat::Jpeg => "jpeg" }.into(),
        w: i.w, h: i.h, animated: i.animated,
    })
}

/// What became of an animated picture (`haven_anim::Done`).
#[derive(uniffi::Enum, Clone, Debug, PartialEq)]
pub enum AnimatedImageFfi {
    /// It doesn't move (or can't be read): treat it as a photo.
    Still,
    /// Nothing to win. The same picture, without its comments and camera data.
    Kept { data: Vec<u8> },
    Smaller { data: Vec<u8> },
    /// Over `most` whatever is done.
    TooLarge,
}

/// Makes a GIF, animated WebP or APNG smaller with all its frames, their timing, how often it repeats and what is
/// see-through. Never answers with a still picture of it. `smaller` off: only what isn't picture comes out.
/// `high_quality`: the finer picture, chosen per post. Takes seconds for a long one: never on the main thread.
#[uniffi::export]
pub fn animated_image_prepare(bytes: Vec<u8>, smaller: bool, high_quality: bool, most: u64) -> AnimatedImageFfi {
    use haven_anim::{Done, Options};
    let most = most.min(usize::MAX as u64) as usize;
    let options = if !smaller { Options::as_it_is(most) } else if high_quality { Options::fine(most) } else { Options::usual(most) };
    match haven_anim::prepare(bytes, options) {
        Done::Still => AnimatedImageFfi::Still,
        Done::Kept(data) => AnimatedImageFfi::Kept { data },
        Done::Smaller(data) => AnimatedImageFfi::Smaller { data },
        Done::TooLarge => AnimatedImageFfi::TooLarge,
    }
}

/// Is `reference` a well-formed, fetchable media ref that is safe to use as a file name or storage
/// key? A known kind prefix (`img_` `vid_` `aud_` `file_` `i:` `v:` `a:`) followed by 1-128 chars of
/// `[0-9A-Za-z_-]`, or a kindless lowercase sha-256 hex digest. Apps must check every peer-supplied
/// ref with this before building a path from it, and refuse the ref when it answers false.
#[uniffi::export]
pub fn media_ref_is_safe(reference: String) -> bool {
    haven_p2p::mediaref::is_safe(&reference)
}

/// What a post says about the pieces of one of its videos, so readers may play it while it is still on its way:
/// one more entry for the post's `media` (`haven_p2p::mediastream`). `path` is the finished video. `None` when it
/// can't be read or a ref is malformed: the post goes without, and the video plays once it is all there.
#[uniffi::export]
pub fn media_pieces_entry(video: String, poster: String, path: String) -> Option<String> {
    let file = std::fs::File::open(path).ok()?;
    let total = file.metadata().ok()?.len();
    Some(haven_p2p::mediastream::Pieces::of(&video, &poster, file, total)?.entry())
}

/// The video an entry of a post's `media` lists the pieces of; `None` for every other entry.
#[uniffi::export]
pub fn media_pieces_video(entry: String) -> Option<String> {
    haven_p2p::mediastream::Pieces::parse(&entry).map(|p| p.video)
}

/// A sealed video being read from the front ([`HavenSocial::open_media_stream`]). It gives out no byte that the
/// signed post does not vouch for.
#[derive(uniffi::Object)]
pub struct MediaStreamFfi(haven_p2p::mediastream::MediaStream);

#[uniffi::export]
impl MediaStreamFfi {
    /// The video's size in bytes.
    pub fn total(&self) -> u64 {
        self.0.pieces().total
    }

    pub fn piece_bytes(&self) -> u64 {
        self.0.pieces().piece
    }

    pub fn count(&self) -> u32 {
        self.0.pieces().count() as u32
    }

    /// Where piece `index` begins in the sealed file. Its length is `piece_bytes`, less for the last one.
    pub fn sealed_start(&self, index: u32) -> Option<u64> {
        self.0.sealed_range(index as usize).map(|r| r.start)
    }

    /// Decrypt piece `index` from exactly its sealed bytes. `None` unless it is what the author signed.
    pub fn open_piece(&self, index: u32, sealed: Vec<u8>) -> Option<Vec<u8>> {
        self.0.open_piece(index as usize, sealed)
    }
}

fn state_key(key: &[u8]) -> Option<&[u8; 32]> {
    key.try_into().ok()
}

/// Seal an `export_state` document for storage at rest: `HSS1` magic, random 96-bit nonce,
/// AES-256-GCM under `key` (exactly 32 bytes, held by the platform's key store) with a fixed
/// purpose label as associated data. Errors only for a key that is not 32 bytes.
#[uniffi::export]
pub fn seal_state(key: Vec<u8>, plaintext: Vec<u8>) -> Result<Vec<u8>, HavenError> {
    let k = state_key(&key).ok_or_else(|| HavenError::Invalid { msg: "state key must be 32 bytes".into() })?;
    Ok(haven_p2p::statebox::seal(k, &plaintext))
}

/// Open bytes made by [`seal_state`]. `None` for a wrong key, damaged or truncated bytes, a key
/// that is not 32 bytes, or bytes that are not sealed state at all. Use [`state_is_sealed`] first
/// to tell legacy plaintext state (read it as before, then re-save it sealed) from a failure.
#[uniffi::export]
pub fn open_state(key: Vec<u8>, bytes: Vec<u8>) -> Option<Vec<u8>> {
    haven_p2p::statebox::open(state_key(&key)?, &bytes).ok()
}

/// A state opened with its generation (see [`seal_state_gen`]).
#[derive(uniffi::Record)]
pub struct OpenedState {
    pub generation: u64,
    pub plaintext: Vec<u8>,
}

/// Seal at `generation` (anti-rollback form). The platform stores the generation it wrote in its
/// key store and passes `stored + 1` next time; see `haven_p2p::statebox`.
#[uniffi::export]
pub fn seal_state_gen(key: Vec<u8>, plaintext: Vec<u8>, generation: u64) -> Result<Vec<u8>, HavenError> {
    let k = state_key(&key).ok_or_else(|| HavenError::Invalid { msg: "state key must be 32 bytes".into() })?;
    Ok(haven_p2p::statebox::seal_gen(k, &plaintext, generation))
}

/// Open a sealed state of either form, with its generation (0 for the original form).
#[uniffi::export]
pub fn open_state_gen(key: Vec<u8>, bytes: Vec<u8>) -> Option<OpenedState> {
    let (generation, plaintext) = haven_p2p::statebox::open_gen(state_key(&key)?, &bytes).ok()?;
    Some(OpenedState { generation, plaintext })
}

/// What a load may do: 0 = use the sealed state, 1 = migrate legacy plaintext (first sealing only),
/// 2 = refuse (plaintext or unreadable after this device sealed once), 3 = refuse (older than the
/// last generation this device wrote). `opened_generation` is the generation `open_state_gen`
/// returned, or -1 when the file did not open. `stored_generation` / `sealed_once` come from the
/// platform key store. Anything but 0 or 1 must NOT import, overwrite, or mint a new identity.
#[uniffi::export]
pub fn state_load_check(file_is_sealed: bool, opened_generation: i64, stored_generation: u64, sealed_once: bool) -> u8 {
    use haven_p2p::statebox::LoadVerdict::*;
    let g = if opened_generation < 0 { None } else { Some(opened_generation as u64) };
    match haven_p2p::statebox::check_load(file_is_sealed, g, stored_generation, sealed_once) {
        UseSealed => 0,
        MigratePlaintext => 1,
        RefuseDowngrade => 2,
        RefuseRollback => 3,
    }
}

/// Do these stored state bytes carry the sealed-state header? `false` for legacy plaintext JSON.
#[uniffi::export]
pub fn state_is_sealed(bytes: Vec<u8>) -> bool {
    haven_p2p::statebox::is_sealed(&bytes)
}

/// Is `s` a well-formed reaction string (unicode, `:name#ref8:` or `gif:<ref>`)?
#[uniffi::export]
pub fn emoji_reaction_valid(s: String) -> bool {
    haven_p2p::emoji::valid_reaction(&s)
}

/// A relay's emoji pack after signature + size-cap verification.
#[derive(uniffi::Record, Clone, Debug)]
pub struct RelayEmojiPackFfi {
    pub name: String,
    pub rev: u64,
    pub entries: Vec<CircleEmojiFfi>,
}

/// Verify a pack manifest fetched from a relay (`haven/emoji/<id>`) against the pack id learned from
/// the relay's `haven/emoji/index`. Entries over the caps are dropped. Each entry's `token` is the
/// `:name#ref8:` string; `author` is the pack id. Images must be checked with [`emoji_image_matches`].
#[uniffi::export]
pub fn emoji_verify_relay_pack(json: Vec<u8>, expected_id: String) -> Result<RelayEmojiPackFfi, HavenError> {
    let sp: haven_p2p::emoji::SignedPack = serde_json::from_slice(&json)
        .map_err(|_| HavenError::Invalid { msg: "malformed emoji pack".into() })?;
    let m = haven_p2p::emoji::verify_pack(&expected_id, &sp)
        .map_err(|e| HavenError::Invalid { msg: e.to_string() })?;
    Ok(RelayEmojiPackFfi {
        name: m.name, rev: m.rev,
        entries: m.entries.into_iter().filter_map(|e| {
            let token = haven_p2p::emoji::custom_reaction(&e.name, &e.content_ref)?;
            Some(CircleEmojiFfi { name: e.name, content_ref: e.content_ref, animated: e.animated, w: e.w, h: e.h, bytes: e.bytes, author: expected_id.clone(), token })
        }).collect(),
    })
}

/// Does `bytes` hash to the content ref a relay pack entry names? (Relay pack images are public and
/// unsealed, so this is how a client knows what the relay served is what the signed manifest says.)
#[uniffi::export]
pub fn emoji_image_matches(bytes: Vec<u8>, content_ref: String) -> bool {
    haven_p2p::emoji::image_matches_ref(&bytes, &content_ref)
}

/// Install known circle DERP HTTPS URLs as the process-wide iroh fabric policy.
///
/// Empty → stock n0 only. Non-empty → Haven-only (n0 off). Call **before** [`HavenNode::start`]
/// when prefs already know a fabric, and again whenever frame 19 / adopt learns a `derp` URL.
///
/// **Limit:** iroh binds `RelayMap` at endpoint construct time. This updates the process policy
/// for the *next* bind. Live messaging nodes must be stopped and re-started (see
/// [`HavenNode::shutdown`]) to pick up a new map — desktop does this via soft rebind when fabric
/// is first learned mid-session. WebRTC ICE still follows app-side fabric prefs
/// (Apple `HavenFabric` / Android `haven.fabric`).
#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export]
pub fn apply_derp_urls(urls: Vec<String>) {
    haven_net::apply_derp_urls(urls);
}

/// True when ≥1 Haven DERP URL is installed in the process policy (n0 is not sole fabric).
#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export]
pub fn haven_fabric_active() -> bool {
    haven_net::haven_fabric_active()
}

/// Active custom DERP URLs from the process policy (empty when n0-only).
#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export]
pub fn active_derp_urls() -> Vec<String> {
    haven_net::active_derp_urls()
}

// ── Low-data mode (docs/SATELLITE-DESIGN.md §5) ──────────────────────────────────────────────────
//
// The policy lives in `haven_p2p::transport` and is mirrored here rather than reimplemented on each
// client. Apple detects the constraint with `NWPath` and Android with `NetworkCapabilities`, but
// BOTH then ask `low_data_allowance` what may cross — so the two platforms cannot drift into
// different ideas of what low-data mode means, which is the failure mode the parity rule exists to
// prevent.

/// How little bandwidth the current path can be trusted with. Mirrors
/// [`haven_p2p::transport::LinkConstraint`].
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum LinkConstraint {
    /// Ordinary Wi-Fi or cellular — nothing is withheld.
    Normal,
    /// Low Data Mode, a metered hotspot, or a bandwidth-constrained cell.
    Low,
    /// A carrier satellite bearer or anything else the OS calls ultra-constrained.
    Ultra,
}

/// A kind of traffic the app is about to generate. Mirrors [`haven_p2p::transport::Traffic`].
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum Traffic {
    Text,
    KeyConvergence,
    Presence,
    /// The 512px AVIF preview tier — the only media that crosses a satellite link.
    Preview,
    Media,
    Thumbnail,
    LinkPreview,
    Story,
    Call,
    HistoryBackfill,
    SelfSync,
    Enrollment,
}

/// What the policy permits. Mirrors [`haven_p2p::transport::Allowance`].
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum Allowance {
    /// Proceed.
    Allow,
    /// Proceed only behind an explicit per-item user action, having shown the cost.
    AskFirst,
    /// Emit no bytes. A refusal, not a throttle.
    Deny,
}

impl From<LinkConstraint> for transport::LinkConstraint {
    fn from(v: LinkConstraint) -> Self {
        match v {
            LinkConstraint::Normal => transport::LinkConstraint::Normal,
            LinkConstraint::Low => transport::LinkConstraint::Low,
            LinkConstraint::Ultra => transport::LinkConstraint::Ultra,
        }
    }
}

impl From<Traffic> for transport::Traffic {
    fn from(v: Traffic) -> Self {
        match v {
            Traffic::Text => transport::Traffic::Text,
            Traffic::KeyConvergence => transport::Traffic::KeyConvergence,
            Traffic::Presence => transport::Traffic::Presence,
            Traffic::Preview => transport::Traffic::Preview,
            Traffic::Media => transport::Traffic::Media,
            Traffic::Thumbnail => transport::Traffic::Thumbnail,
            Traffic::LinkPreview => transport::Traffic::LinkPreview,
            Traffic::Story => transport::Traffic::Story,
            Traffic::Call => transport::Traffic::Call,
            Traffic::HistoryBackfill => transport::Traffic::HistoryBackfill,
            Traffic::SelfSync => transport::Traffic::SelfSync,
            Traffic::Enrollment => transport::Traffic::Enrollment,
        }
    }
}

impl From<transport::Allowance> for Allowance {
    fn from(v: transport::Allowance) -> Self {
        match v {
            transport::Allowance::Allow => Allowance::Allow,
            transport::Allowance::AskFirst => Allowance::AskFirst,
            transport::Allowance::Deny => Allowance::Deny,
        }
    }
}

/// The process-wide current link constraint, as last reported by the platform. `u8` so the read is
/// a relaxed atomic load: core paths (self-sync scheduling, history backfill) consult it often and
/// must never take a lock to do it.
static LINK_CONSTRAINT: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0);

/// Report the current path constraint. Called by the platform's path monitor whenever it changes:
/// `NWPathMonitor` on Apple, a `ConnectivityManager.NetworkCallback` on Android.
#[uniffi::export]
pub fn set_link_constraint(link: LinkConstraint) {
    let v = match link {
        LinkConstraint::Normal => 0,
        LinkConstraint::Low => 1,
        LinkConstraint::Ultra => 2,
    };
    LINK_CONSTRAINT.store(v, std::sync::atomic::Ordering::Relaxed);
}

/// The constraint last reported by the platform.
#[uniffi::export]
pub fn link_constraint() -> LinkConstraint {
    match LINK_CONSTRAINT.load(std::sync::atomic::Ordering::Relaxed) {
        1 => LinkConstraint::Low,
        2 => LinkConstraint::Ultra,
        _ => LinkConstraint::Normal,
    }
}

/// What the policy permits for this traffic kind on the link the platform last reported.
///
/// This is the call sites' entry point: ask before generating traffic, not after.
#[uniffi::export]
pub fn low_data_allowance(traffic: Traffic) -> Allowance {
    transport::allowance(link_constraint().into(), traffic.into()).into()
}

/// [`low_data_allowance`] against an explicitly supplied link, for callers that already hold one
/// (and for tests that must not depend on process state).
#[uniffi::export]
pub fn low_data_allowance_on(link: LinkConstraint, traffic: Traffic) -> Allowance {
    transport::allowance(link.into(), traffic.into()).into()
}

/// True when low-data behaviour applies at all right now — for the UI banner.
#[uniffi::export]
pub fn low_data_active() -> bool {
    !matches!(link_constraint(), LinkConstraint::Normal)
}

/// Wall and monotonic clocks. `std::time` has no clock on `wasm32-unknown-unknown` (both `now()`s
/// panic), so the browser build reads the page's clock instead; every other target is `std`.
mod clock {
    #[cfg(not(target_arch = "wasm32"))]
    pub(crate) use std::time::{Instant, SystemTime, UNIX_EPOCH};
    #[cfg(target_arch = "wasm32")]
    pub(crate) use web_time::{Instant, SystemTime, UNIX_EPOCH};
}

/// Multi-device (D16): device-credential + account-state self-sync FFI surface.
/// `pub` so the desktop backend (which links this crate directly) can call the shared
/// circle encoder + S3 helpers without going through UniFFI.
pub mod multidevice;

/// The `contact:` self-sync record: one set of rules for every app.
pub mod contact_sync;

/// `pub` so the desktop backend can call the shared seed-drop S4 enrollment codec directly.
pub mod enroll;
pub mod friend_invite;
/// The relay-address predicate for circle announcements, shared with Apple and Android.
pub mod relay_url;
/// "Load history from your relays": the deep mailbox resync's planner + ingested-key journal.
/// `pub` so the desktop backend drives the same planner directly.
pub mod history_resync;
mod key_handoff;
/// Version 2 of the circle tree: key packages, v2 Welcome, v2 genesis, the v1→v2 migration.
mod keying_v2;

/// Android only: receive the app's `Context` (and, via it, the `JavaVM`) from Kotlin and hand
/// both to `ndk-context`. iroh's TLS stack (rustls platform verifier) reads the system trust
/// store through JNI, which panics with "android context was not initialized" if this isn't done.
/// Called once at startup by `com.blaineam.haven.core.NativeBridge.nativeInitAndroidContext`.
#[cfg(target_os = "android")]
#[no_mangle]
pub extern "system" fn Java_com_blaineam_haven_core_NativeBridge_nativeInitAndroidContext<'local>(
    env: jni::JNIEnv<'local>,
    _class: jni::objects::JClass<'local>,
    context: jni::objects::JObject<'local>,
) {
    if let Ok(vm) = env.get_java_vm() {
        if let Ok(global) = env.new_global_ref(&context) {
            unsafe {
                ndk_context::initialize_android_context(
                    vm.get_java_vm_pointer() as *mut std::ffi::c_void,
                    global.as_obj().as_raw() as *mut std::ffi::c_void,
                );
            }
            // Leak the global ref so the Context stays valid for the whole process.
            std::mem::forget(global);
        }
    }
}

/// Errors crossing the FFI boundary.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum HavenError {
    #[error("{msg}")]
    Invalid { msg: String },
}

/// A Haven account: a no-PII identity backed by a hybrid post-quantum keypair.
/// Wraps `haven_p2p::identity::Identity`.
#[derive(uniffi::Object)]
pub struct Account {
    inner: Identity,
}

#[uniffi::export]
impl Account {
    /// Create a brand-new account (random master seed).
    #[uniffi::constructor]
    pub fn generate() -> Arc<Self> {
        Arc::new(Self { inner: Identity::generate() })
    }

    /// Restore an account from its 32-byte master seed (e.g. read from the Keychain).
    #[uniffi::constructor]
    pub fn from_seed(seed: Vec<u8>) -> Result<Arc<Self>, HavenError> {
        let seed: [u8; 32] = seed
            .try_into()
            .map_err(|_| HavenError::Invalid { msg: "seed must be exactly 32 bytes".into() })?;
        Ok(Arc::new(Self { inner: Identity::from_seed(&seed) }))
    }

    /// The 32-byte master seed — the secret to persist in the Keychain / Secure
    /// Enclave and to back up for recovery. Reconstructs the whole identity.
    pub fn secret_seed(&self) -> Vec<u8> {
        self.inner.secret_seed().to_vec()
    }

    /// The routable node id (Ed25519 public key) as hex.
    pub fn node_id_hex(&self) -> String {
        hex(&self.inner.public().node_id_bytes())
    }

    /// Tamper-check fingerprint of the full hybrid public bundle, as hex.
    pub fn verification_hex(&self) -> String {
        hex(&self.inner.public().verification())
    }

    /// `haven://u/<id>#<verify>` — the deep-link / QR form of the reach-me link.
    pub fn haven_uri(&self) -> String {
        HavenLink::from_identity(&self.inner.public()).to_uri()
    }

    /// `https://<domain>/u/<id>#<verify>` — the website form of the reach-me link.
    pub fn haven_link(&self, domain: String) -> String {
        HavenLink::from_identity(&self.inner.public()).to_web(&domain)
    }

    /// The full public identity bundle (for publishing to discovery).
    pub fn public_bundle(&self) -> Vec<u8> {
        self.inner.public().to_bytes()
    }

    /// Sign a push-registration challenge so the blind push worker can verify a registration really
    /// comes from this identity (audit F5) — stops anyone registering their device token under another
    /// node id (token hijack / eviction). Domain-separated + purpose-specific (NOT a raw signing
    /// oracle). Returns the Ed25519 signature (the worker verifies it against the node id, which IS
    /// the Ed25519 public key) over a message binding the node id, the token, and a timestamp.
    pub fn sign_push_registration(&self, token: String, ts_secs: u64) -> Vec<u8> {
        let node_hex = hex(&self.inner.public().node_id_bytes());
        let msg = format!("haven-push-register-v1:{node_hex}:{token}:{ts_secs}");
        let sig = self.inner.sign(msg.as_bytes());
        sig[..64.min(sig.len())].to_vec() // the Ed25519 half — what the worker can verify
    }

    /// Signature (lowercase hex) for a call-hairpin join: put it in the join JSON as `"sig"` together
    /// with the same `ts` (unix seconds) and `"peer"` = this node id. Purpose-specific and domain
    /// separated (`haven-hairpin-join-v1`), covers session, peer, remote and ts. The relay accepts
    /// the join only from circle members and devices it serves.
    #[cfg(not(target_arch = "wasm32"))]
    pub fn sign_hairpin_join(&self, session: String, remote: String, ts_secs: u64) -> String {
        let peer = hex(&self.inner.public().node_id_bytes());
        let t = haven_net::ws_hairpin::join_transcript(&session, &peer, &remote, ts_secs);
        let sig = self.inner.sign(&t);
        hex(&sig[..64.min(sig.len())])
    }

    // NOTE: a raw `sign(msg)` was deliberately removed (audit H3). Exposing an unrestricted hybrid
    // signing oracle over the FFI let any caller obtain a signature over chosen bytes, which could be
    // replayed into a domain that expects a signature of the same shape. Signing now happens only
    // through purpose-specific, domain-separated paths inside the engine (envelopes, profile cards,
    // key commits, device lists), never over arbitrary input.
}

/// Parsed contents of a reach-me link.
#[derive(uniffi::Record)]
pub struct LinkInfo {
    pub id_hex: String,
    pub verification_hex: String,
    pub uri: String,
}

/// Parse a `haven://` or `https://…/u/…#…` reach-me link.
#[uniffi::export]
pub fn parse_link(s: String) -> Result<LinkInfo, HavenError> {
    let link = HavenLink::parse(&s).map_err(|e| HavenError::Invalid { msg: format!("{e}") })?;
    Ok(LinkInfo {
        id_hex: hex(&link.id),
        verification_hex: hex(&link.verification),
        uri: link.to_uri(),
    })
}

/// Result of the on-device cryptographic self-test.
#[derive(uniffi::Record)]
pub struct SelfTestReport {
    pub identity_ok: bool,
    pub hybrid_kem_ok: bool,
    pub signature_ok: bool,
    pub link_ok: bool,
    pub all_ok: bool,
    pub node_id_hex: String,
    pub summary: String,
}

/// Run the full hybrid-PQ pipeline **on this device** and report what passed:
/// generate an identity, seal a payload to itself (X25519+ML-KEM-768 → AES-256-GCM)
/// and reopen it, sign+verify (Ed25519+ML-DSA), and round-trip a reach-me link.
#[uniffi::export]
pub fn self_test() -> SelfTestReport {
    let id = Identity::generate();
    let pubid = id.public();
    let payload = b"on-device hybrid post-quantum self-test";

    let identity_ok = pubid.node_id_bytes() != [0u8; 32];

    let hybrid_kem_ok = match encapsulate_to(&pubid) {
        Ok((enc, key)) => {
            let sealed = seal(&key, payload);
            match decapsulate(&id, &enc) {
                Ok(k2) => open(&k2, &sealed).map(|p| p == payload).unwrap_or(false),
                Err(_) => false,
            }
        }
        Err(_) => false,
    };

    let sig = id.sign(payload);
    let signature_ok = pubid.verify(payload, &sig).is_ok()
        && pubid.verify(b"different message", &sig).is_err();

    let link = HavenLink::from_identity(&pubid);
    let link_ok = HavenLink::parse(&link.to_uri()).map(|l| l == link).unwrap_or(false);

    let all_ok = identity_ok && hybrid_kem_ok && signature_ok && link_ok;
    let summary = if all_ok {
        "All hybrid post-quantum checks passed on this device.".to_string()
    } else {
        "One or more on-device checks failed.".to_string()
    };

    SelfTestReport {
        identity_ok,
        hybrid_kem_ok,
        signature_ok,
        link_ok,
        all_ok,
        node_id_hex: hex(&pubid.node_id_bytes()),
        summary,
    }
}

/// Open a blob sealed to us by `seal_media`, using ONLY our 32-byte master seed —
/// no loaded circle/account state required. This is for the iOS Notification Service
/// Extension, which runs in its own process (often on the lock screen) with nothing
/// but the seed read from the shared Keychain: it must decrypt the push payload and
/// rewrite the alert without spinning up the whole engine or touching disk.
///
/// The wire layout matches `seal_media` exactly:
/// `[32 eph_x_pub][u32 LE pq_len][pq_ct][aes-gcm ciphertext]`. Returns the plaintext,
/// or `None` if the seed is the wrong length, the blob is malformed, or it wasn't
/// sealed to us (decapsulation/AEAD fails) — the NSE then shows a generic alert.
#[uniffi::export]
pub fn open_sealed_with_seed(seed: Vec<u8>, sealed: Vec<u8>) -> Option<Vec<u8>> {
    let seed: [u8; 32] = seed.try_into().ok()?;
    let me = Identity::from_seed(&seed);
    if sealed.len() < 36 {
        return None;
    }
    let eph_x_pub: [u8; 32] = sealed[0..32].try_into().ok()?;
    let pq_len = u32::from_le_bytes(sealed[32..36].try_into().ok()?) as usize;
    if pq_len > sealed.len() - 36 {
        return None;
    }
    let pq_ct = sealed[36..36 + pq_len].to_vec();
    let ct = &sealed[36 + pq_len..];
    let enc = Encapsulation { eph_x_pub, pq_ct };
    let key = decapsulate(&me, &enc).ok()?;
    open(&key, ct).ok()
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Parse a 64-char lowercase-hex account/node id into 32 bytes (the inverse of [`hex`] for ids).
/// The first `n` characters of a hex id for a log line — the whole string when it is shorter, never
/// a panic (ids reach diagnostics from peer-supplied bytes).
fn hex_prefix(s: &str, n: usize) -> &str {
    s.get(..n).unwrap_or(s)
}

fn decode_hex32(s: &str) -> Result<[u8; 32], ()> {
    if s.len() != 64 {
        return Err(());
    }
    let mut out = [0u8; 32];
    for (i, b) in out.iter_mut().enumerate() {
        *b = u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).map_err(|_| ())?;
    }
    Ok(out)
}

/// An opened, sender-authenticated push notification (audit H2).
/// A contact's signed device roster, wire-tagged for sharing, plus the contact's account hex so a
/// receiving own-device can key it in self-sync (one entry per known contact roster).
#[derive(uniffi::Record)]
pub struct ContactRosterWire {
    pub account_hex: String,
    pub wire: Vec<u8>,
}

/// A circle-sealed blob opened together with its authenticated sender (a member's account or device
/// id hex) — for callers that must judge the ANNOUNCER, not just read the payload (owner-gated relay
/// announces). `sender_hex` is EMPTY when the sender could not be proven by signature.
#[derive(uniffi::Record)]
pub struct OpenedCircleBlobFfi {
    pub sender_hex: String,
    pub data: Vec<u8>,
}

#[derive(uniffi::Record)]
pub struct SignedNotification {
    /// The verified author's node id (hex). The receiver should still confirm it's a known contact
    /// before trusting the display name — the signature proves authenticity, not authorization.
    pub sender_hex: String,
    pub data: Vec<u8>,
}

/// The bytes a notification signature covers: a domain tag ‖ the recipient node id ‖ the plaintext.
/// Binding the recipient stops a captured notification being replayed at a different user.
fn notif_signing_bytes(recipient_hex: &str, plaintext: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(14 + recipient_hex.len() + plaintext.len());
    v.extend_from_slice(b"haven-notif-v1");
    v.extend_from_slice(recipient_hex.as_bytes());
    v.extend_from_slice(plaintext);
    v
}

/// A call-signaling frame opened + cryptographically verified: the PROVEN sender account hex and the
/// plaintext body. The caller still gates the sender against its roster / contact list (that is
/// *authorization*), but `sender_hex` is now proven by an Ed25519 signature, not a self-declared
/// prefix a relay could forge (audit R1).
#[derive(uniffi::Record)]
pub struct SignedCallFrame {
    pub sender_hex: String,
    pub data: Vec<u8>,
}

/// The bytes a call-frame signature covers: a domain tag ‖ the recipient node id ‖ the wire frame
/// type ‖ the plaintext. Binding the recipient stops a captured frame being replayed at a different
/// user; binding the frame type stops a captured offer (16) being replayed as, say, a hangup (12) or
/// an answer (17). Distinct domain tag from `notif_signing_bytes` so the two signature families can
/// never be cross-replayed.
fn call_signing_bytes(recipient_hex: &str, frame_type: u8, plaintext: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(13 + 1 + recipient_hex.len() + plaintext.len());
    v.extend_from_slice(b"haven-call-v1");
    v.extend_from_slice(recipient_hex.as_bytes());
    v.push(frame_type);
    v.extend_from_slice(plaintext);
    v
}

/// Version marker for the APNs-sized notification envelope. v1 (no marker) began with a u32
/// bundle length whose first byte was 0x80, so the two can never be confused: a v1 blob reaching a
/// v2 reader is refused here, and a v2 blob reaching a v1 reader fails its length check. Both drop
/// rather than misparse — acceptable because v1 blobs were never delivered at all (APNs 413'd every
/// one; see `seal_signed_notification`), so there is no working traffic to stay compatible with.
const NOTIF_V2: u8 = 0x02;
/// `[version 1][node id 32][ed25519 sig 64]`.
const NOTIF_V2_PREFIX_LEN: usize = 1 + 32 + 64;

/// NSE/recipient side: open a SIGNED push notification with the seed alone, verifying the sender
/// named by the carried node id actually authored it. Defeats the spoof where anyone holding the
/// recipient's public key seals an arbitrary "Alice|…" alert — a forger can only sign as
/// *themselves*, never as a contact, and the bound recipient prevents replay. Ed25519-only, for
/// the payload-size reason documented on `seal_signed_notification`.
/// Layout: `[NOTIF_V2][sender node id (32)][ed25519 sig (64)][seal_media output]`.
#[uniffi::export]
pub fn open_signed_notification_with_seed(seed: Vec<u8>, blob: Vec<u8>) -> Option<SignedNotification> {
    let seed_arr: [u8; 32] = seed.clone().try_into().ok()?;
    let me = Identity::from_seed(&seed_arr);
    let recipient_hex = hex(&me.public().node_id_bytes());
    if blob.len() <= NOTIF_V2_PREFIX_LEN || blob[0] != NOTIF_V2 {
        return None;
    }
    let node_id: [u8; 32] = blob[1..33].try_into().ok()?;
    let sig = &blob[33..NOTIF_V2_PREFIX_LEN];
    let sealed = blob[NOTIF_V2_PREFIX_LEN..].to_vec();
    let plaintext = open_sealed_with_seed(seed, sealed)?;
    // Verify BEFORE trusting anything inside the plaintext (the caller name / `h` field the UI
    // renders): the signature is what promotes a self-declared sender into a proven one.
    HavenId::verify_ed25519_only(&node_id, &notif_signing_bytes(&recipient_hex, &plaintext), sig).ok()?;
    Some(SignedNotification { sender_hex: hex(&node_id), data: plaintext })
}

/// Replay guard for signed push notifications (see `haven_p2p::notifguard`). The notification
/// extension is a short-lived process, so the guard is keyed state the platform keeps in its shared
/// container: `from_state(stored)` at the start of a push, `to_state()` after, stored again.
#[derive(uniffi::Object)]
pub struct NotificationReplayGuard {
    inner: std::sync::Mutex<haven_p2p::notifguard::ReplayGuard>,
}

#[uniffi::export]
impl NotificationReplayGuard {
    /// An empty guard.
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self { inner: std::sync::Mutex::new(haven_p2p::notifguard::ReplayGuard::new()) })
    }

    /// A guard loaded from bytes previously returned by `to_state`. Empty or damaged bytes give an
    /// empty guard (never an error).
    #[uniffi::constructor]
    pub fn from_state(state: Vec<u8>) -> Arc<Self> {
        Arc::new(Self { inner: std::sync::Mutex::new(haven_p2p::notifguard::ReplayGuard::from_bytes(&state)) })
    }

    /// The bytes to store for the next launch (bounded: at most 512 senders x 256 digests).
    pub fn to_state(&self) -> Vec<u8> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).to_bytes()
    }

    /// Check one already-verified notification: `sender_hex` from `open_signed_notification_with_seed`,
    /// `blob` the sealed bytes as delivered, `data` the opened plaintext, `now_ms` the device clock
    /// (unix ms). Returns 0 = fresh (now recorded), 1 = replay, 2 = stale (its own `"ts"` is too old
    /// or too far ahead). Show the notification only on 0.
    pub fn check(&self, sender_hex: String, blob: Vec<u8>, data: Vec<u8>, now_ms: u64) -> u8 {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).check(&sender_hex, &blob, &data, now_ms).code()
    }
}

/// [`open_signed_notification_with_seed`] plus the replay/freshness check in one call: opens and
/// verifies the push, then returns it only when `guard` judges it fresh. `None` for anything that
/// does not verify, was already shown, or is stale. The caller stores `guard.to_state()` afterwards.
#[uniffi::export]
pub fn open_signed_notification_guarded(
    seed: Vec<u8>,
    blob: Vec<u8>,
    guard: Arc<NotificationReplayGuard>,
    now_ms: u64,
) -> Option<SignedNotification> {
    let n = open_signed_notification_with_seed(seed, blob.clone())?;
    (guard.check(n.sender_hex.clone(), blob, n.data.clone(), now_ms) == 0).then_some(n)
}

// ===== Circle relay / mailbox (haven-relay blob store over Haven Net) =====

/// A parsed relay link: which circle, and the member node ids the relay serves.
#[derive(uniffi::Record)]
pub struct RelayLinkInfo {
    pub circle: String,
    pub members: Vec<String>,
}

/// Build a `haven-relay://circle#<base32(json)>` link to hand to a relay (the Mac app's
/// built-in relay, or a standalone `haven-relay`). Mirrors `haven-relay`'s `RelayLink` format.
#[uniffi::export]
pub fn make_relay_link(circle: String, members: Vec<String>) -> String {
    let v = serde_json::json!({ "v": 1, "c": circle, "m": members });
    let json = serde_json::to_vec(&v).unwrap_or_default();
    format!("haven-relay://circle#{}", data_encoding::BASE32_NOPAD.encode(&json))
}

/// A relay link granting MANY circles at once — parallel arrays, one entry per circle.
///
/// A relay authorizes exactly what its link grants, and the apps let a user point every circle at
/// one relay. A single-circle link therefore left every OTHER circle permanently `ERR forbidden`,
/// with no way to recover: publishing a device roster only expands device ids into circles the
/// relay already knows, so a circle it was never granted has nothing to expand into. That is what
/// made media unreachable on a relay that was holding it.
///
/// v2 keeps `c`/`m` set to the FIRST circle so a link pasted into an older relay binary still
/// authorizes that one rather than failing outright.
#[uniffi::export]
pub fn make_relay_link_multi(circles: Vec<String>, members_per_circle: Vec<String>) -> String {
    // `members_per_circle[i]` is circle i's members, comma-separated — UniFFI has no Vec<Vec<String>>.
    let grants: Vec<serde_json::Value> = circles
        .iter()
        .enumerate()
        .map(|(i, c)| {
            let m: Vec<&str> = members_per_circle
                .get(i)
                .map(|s| s.split(',').filter(|x| !x.is_empty()).collect())
                .unwrap_or_default();
            serde_json::json!({ "c": c, "m": m })
        })
        .collect();
    let first_c = circles.first().cloned().unwrap_or_default();
    let first_m: Vec<&str> = members_per_circle
        .first()
        .map(|s| s.split(',').filter(|x| !x.is_empty()).collect())
        .unwrap_or_default();
    let v = serde_json::json!({ "v": 2, "c": first_c, "m": first_m, "g": grants });
    let json = serde_json::to_vec(&v).unwrap_or_default();
    format!("haven-relay://circle#{}", data_encoding::BASE32_NOPAD.encode(&json))
}

/// Parse a relay link (the `haven-relay://` form or a bare base32 payload).
#[uniffi::export]
pub fn parse_relay_link(uri: String) -> Option<RelayLinkInfo> {
    let s = uri.trim();
    let payload = s.rsplit_once('#').map(|(_, f)| f).unwrap_or(s);
    if payload.is_empty() {
        return None;
    }
    let json = data_encoding::BASE32_NOPAD.decode(payload.as_bytes()).ok()?;
    let v: serde_json::Value = serde_json::from_slice(&json).ok()?;
    if v.get("v").and_then(|x| x.as_u64()) != Some(1) {
        return None;
    }
    let circle = v.get("c")?.as_str()?.to_string();
    let members = v
        .get("m")?
        .as_array()?
        .iter()
        .filter_map(|x| x.as_str().map(String::from))
        .collect();
    Some(RelayLinkInfo { circle, members })
}

/// Build the `Authorization` header value for ONE request to a relay's HTTP media interface
/// (`http://<relay>:8674`) — the default cross-NAT media transport.
///
/// Every HTTP client on every platform must call this per request; there is no longer a static
/// credential to reuse. `seed` is the account master seed (the node key is derived from it, so the
/// relay sees the same identity it sees over iroh); `token` is the relay's shared secret from the
/// sealed relay announce; `method` is the HTTP verb; `key` is the STORE KEY, i.e. the request path
/// with its `/k/`, `/l/`, or `/t/` prefix removed; `body` is the exact request body (empty for
/// GET/HEAD/LIST). The result goes in `Authorization:` verbatim.
///
/// The signature is bound to method+key+body+time+nonce, so it authorizes that one request and
/// nothing else: it cannot be replayed, retargeted at another key, or reused after ~5 minutes.
/// Requests must therefore be signed at send time, not cached.
#[uniffi::export]
pub fn http_auth_header(seed: Vec<u8>, token: String, method: String, key: String, body: Vec<u8>) -> Result<String, HavenError> {
    let seed: [u8; 32] = seed.try_into().map_err(|_| HavenError::Invalid { msg: "seed must be 32 bytes".into() })?;
    let ts = clock::SystemTime::now().duration_since(clock::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    Ok(haven_p2p::httpauth::auth_header_at(&auth_node_secret(&seed), &token, &method, &key, &body, ts))
}

/// Accept or refuse the legacy (`Haven`, node-id-free) request signature on a relay THIS app hosts.
/// On by default through 2.3.x for members still on an older build; an owner whose members have all
/// updated turns it off. Process-wide. (The standalone relay uses `--legacy-auth off`.)
#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export]
pub fn set_hosted_relay_legacy_auth(allowed: bool) {
    haven_net::httprelay::set_legacy_auth_allowed(allowed);
}

/// Decide and apply the legacy-signature setting for the relay this app hosts, before it starts
/// serving: the owner's explicit choice (`explicit`: `Some(true)` / `Some(false)`; `None` when they
/// never touched the switch) first, then `HAVEN_RELAY_LEGACY_AUTH`, then the dated default. The date
/// rule keeps the legacy form ON for an install that existed before 2027-03-01 (`installed_ms` is
/// when this install first ran, or `0` when it predates the record) and turns it OFF for an install
/// created on or after that date. Returns whether the legacy form is accepted.
#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export]
pub fn apply_hosted_relay_legacy_auth(explicit: Option<bool>, installed_ms: u64) -> bool {
    haven_net::httprelay::apply_legacy_auth_setting(explicit, installed_ms)
}

/// Is the legacy request signature currently accepted by a relay this app hosts?
#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export]
pub fn hosted_relay_legacy_auth_allowed() -> bool {
    haven_net::httprelay::legacy_auth_allowed()
}

/// seed → node-signing-secret, cached. `Identity::from_seed` derives the FULL hybrid identity —
/// classical + post-quantum keypairs, real CPU and a burst of small allocations — and clients sign
/// EVERY HTTP request (per-request transcripts are the design; see `http_auth_header`). Deriving
/// per call put `Identity::from_seed` at the top of a main-thread beachball sample while a client
/// drained a large mailbox backlog (hundreds of signed GETs per poll, ~10 GB of Malloc-Small churn).
/// Only the derivation is cached — the SIGNATURE stays strictly per-request. Bounded: an app holds
/// at most its account seed + device seed (+ QA stubs), so four slots cover everyone.
fn auth_node_secret(seed: &[u8; 32]) -> [u8; 32] {
    static CACHE: std::sync::Mutex<Vec<([u8; 32], [u8; 32])>> = std::sync::Mutex::new(Vec::new());
    let mut cache = CACHE.lock().unwrap();
    if let Some((_, sec)) = cache.iter().find(|(s, _)| s == seed) {
        return *sec;
    }
    let sec = Identity::from_seed(seed).node_secret_bytes();
    if cache.len() >= 4 {
        cache.remove(0);
    }
    cache.push((*seed, sec));
    sec
}

/// Client to a circle's blob mailbox (a relay's local-disk store, reached over Haven Net /
/// iroh). Used to upload a circle-sealed media blob and fetch it later — no shared bucket
/// credentials, just the relay's node id. The relay never sees content (blobs are sealed).
#[cfg(not(target_arch = "wasm32"))]
#[derive(uniffi::Object)]
pub struct RelayClient {
    /// Shared with the node's per-peer cache (`blob_client_cached`) so the app and the relay mesh use
    /// ONE warm connection per relay instead of each holding their own. A connection that keeps being
    /// rebuilt never lives long enough for iroh to promote it to a direct path, which is what left the
    /// mailbox unable to cross NAT at all.
    inner: Arc<BlobClient>,
}

#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export(async_runtime = "tokio")]
impl RelayClient {
    /// Tell this relay who ELSE serves `circleId`, so it mesh-replicates with them instead of only
    /// with hexes its operator typed by hand. Best-effort and silent on failure: an older relay has
    /// no such verb, and a relay that refuses simply keeps its existing peer set.
    ///
    /// This is what makes replication symmetric. The apps already pull from every relay they know;
    /// a headless relay knew nobody, so anything uploaded while it was offline stayed missing there.
    pub async fn teach_relays(&self, circle_id: String, relays: Vec<String>) -> bool {
        self.inner.enroll_relays(&circle_id, &relays).await.is_ok()
    }

    /// Tell this relay who the MEMBERS of `circleId` are, so a peer the operator never typed into
    /// the relay link can still be served. Best-effort and silent on failure, like `teach_relays`.
    ///
    /// The relay half of this (`RelayAuth::learn`) was already written, with its authorization rules
    /// spelled out: a caller the relay already serves may enroll a circle additively, must include
    /// ITSELF in the member list, and may only extend an existing circle from the inside. What was
    /// missing is this — the client half was never exported through the FFI, so no app on any
    /// platform could reach the verb. The result was that circle membership only ever reached a
    /// relay through the operator pasting a link: invite a new person and the relay refuses them
    /// forever, which reads as "media never loads and DMs never send" rather than as a permissions
    /// gap. `members` must include our own id or the relay declines by rule (2).
    pub async fn enroll_members(&self, circle_id: String, members: Vec<String>) -> bool {
        self.inner.enroll(&circle_id, &members).await.is_ok()
    }

    /// The circle's CREATOR states its whole member set after removing someone, so the removed
    /// member loses access to the circle's mailbox on this relay (a relay only ever ADDED members
    /// before — a removed friend kept listing and fetching there). Refused unless we speak for the
    /// circle's creator; a relay predating the verb keeps its set. `members` must include our id.
    pub async fn enroll_members_replace(&self, circle_id: String, members: Vec<String>) -> bool {
        self.inner.enroll_replace(&circle_id, &members).await.is_ok()
    }

    /// Connect to a relay by its node id (from the relay link). `seed` is this device's
    /// 32-byte identity (its own transport key).
    #[uniffi::constructor]
    pub async fn connect(seed: Vec<u8>, relay_node_hex: String) -> Result<Arc<Self>, HavenError> {
        let s: [u8; 32] = seed
            .try_into()
            .map_err(|_| HavenError::Invalid { msg: "seed must be 32 bytes".into() })?;
        let inner = BlobClient::connect(s, &relay_node_hex)
            .await
            .map_err(|e| HavenError::Invalid { msg: format!("relay connect: {e}") })?;
        Ok(Arc::new(Self { inner: Arc::new(inner) }))
    }

    /// Store a sealed blob under `key` (e.g. `mailbox/<circle>/<hash>`).
    pub async fn put(&self, key: String, data: Vec<u8>) -> Result<(), HavenError> {
        self.inner
            .put(&key, &data)
            .await
            .map_err(|e| HavenError::Invalid { msg: format!("relay put: {e}") })
    }

    /// Fetch a sealed blob (None if the relay doesn't have it).
    pub async fn get(&self, key: String) -> Option<Vec<u8>> {
        self.inner.get(&key).await.ok().flatten()
    }

    /// Does the relay hold `key`? Failures SURFACE — same contract, and same reason, as `list`
    /// below. `unwrap_or(false)` reported an unreachable relay as "reachable, and it does not have
    /// this blob", which is the most expensive lie this API can tell: the media backfill read that
    /// as a genuine miss, queued an upload, and the put then bailed instantly on the very dial
    /// cooldown the failed probe had just re-armed. Each pass re-sealed the whole file (~2× its
    /// size in RAM) to reach a relay it had already been told was down, and since the author's own
    /// in-process relay counted as `landed`, the job was reported a SUCCESS and dropped. Callers
    /// must treat an error as "unknown, try later", never as "missing".
    pub async fn has(&self, key: String) -> Result<bool, HavenError> {
        self.inner
            .has(&key)
            .await
            .map_err(|e| HavenError::Invalid { msg: format!("relay has: {e}") })
    }

    /// List keys under a prefix (e.g. `mailbox/<circle>`) to poll the mailbox.
    ///
    /// Failures SURFACE as an error — an empty Vec means the relay really holds nothing under
    /// the prefix. The old `unwrap_or_default()` made every transport failure (dial cooldown,
    /// unreachable relay) indistinguishable from an empty mailbox, so callers with an HTTP
    /// fallback rung never took it: an HTTP-only device "polled successfully" forever while
    /// its mailbox sat full on the relay. Kotlin call sites already `runCatching` this.
    pub async fn list(&self, prefix: String) -> Result<Vec<String>, HavenError> {
        self.inner
            .list(&prefix)
            .await
            .map_err(|e| HavenError::Invalid { msg: format!("relay list: {e}") })
    }

    /// Refresh the liveness of `keys` (all under `prefix`, one circle's mailbox path) so the
    /// relay's mailbox GC keeps them; returns the keys the relay does NOT hold — re-PUT those
    /// (the daily refresh doubles as repair). Errors against an unreachable or pre-GC relay.
    pub async fn touch(&self, prefix: String, keys: Vec<String>) -> Result<Vec<String>, HavenError> {
        self.inner
            .touch(&prefix, &keys)
            .await
            .map_err(|e| HavenError::Invalid { msg: format!("relay touch: {e}") })
    }
}

/// The built-in relay/mailbox the app runs in-process. It now ATTACHES to the messaging node's
/// existing endpoint (one iroh node, two ALPNs) instead of spawning its own — running a second
/// in-process iroh node made iroh's path manager churn unboundedly (the tens-of-GB leak). Its
/// `node_id_hex` is therefore the ACCOUNT node id; that's the `volunteer_node_id` for the relay link.
/// Hold the object to keep serving; drop it (or call `disable`) to stop.
#[cfg(not(target_arch = "wasm32"))]
#[derive(uniffi::Object)]
pub struct RelayServerHandle {
    node: Arc<HavenNode>,
}

#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export(async_runtime = "tokio")]
impl RelayServerHandle {
    /// Attach the relay/mailbox to a running [`HavenNode`], serving blobs from `dir` on that node's
    /// endpoint (under the blob ALPN). No second iroh node, no self-connection, no path-churn leak.
    #[uniffi::constructor]
    pub fn attach(node: Arc<HavenNode>, dir: String) -> Arc<Self> {
        node.node.enable_relay(PathBuf::from(dir));
        Arc::new(Self { node })
    }

    /// [`Self::attach`] with the limits the HOST chose for how much of their circles' media they're
    /// willing to keep, and for how long — the in-app equivalent of the headless binary's
    /// `--media-max-age-days` / `--media-max-bytes`. Someone volunteering a laptop should be able to
    /// say "help my circles, but not with my whole disk", and until now the app-hosted relay had no
    /// way to say it: it always ran unlimited media.
    ///
    /// `0` means "no limit" for that dimension, so either can be set independently. When BOTH are
    /// set the sweep applies whichever frees space first — an old blob goes on age even if there's
    /// room, and a fresh one goes on size if the cap is hit. The mailbox TTL is deliberately not
    /// exposed: it's a delivery guarantee for undelivered messages, not disposable cache.
    #[uniffi::constructor]
    pub fn attach_with_limits(
        node: Arc<HavenNode>,
        dir: String,
        media_max_age_days: u32,
        media_max_bytes: u64,
    ) -> Arc<Self> {
        let mut retention = haven_net::blobstore::Retention::default();
        if media_max_age_days > 0 {
            retention.media_max_age =
                Some(std::time::Duration::from_secs(u64::from(media_max_age_days) * 86_400));
        }
        if media_max_bytes > 0 {
            retention.media_max_bytes = Some(media_max_bytes);
        }
        node.node.enable_relay_with_retention(PathBuf::from(dir), retention);
        Arc::new(Self { node })
    }

    /// The relay's node id (hex) — now equal to the account/messaging node id. Put it in the relay link.
    pub fn node_id_hex(&self) -> String {
        self.node.node.node_id_hex()
    }

    /// Authorize a circle's mailbox to exactly `members` (node hexes) + its sibling `relays` (audit
    /// transport-F4). Call on attach and on every membership change.
    pub fn authorize_circle(&self, circle_id: String, members: Vec<String>, relays: Vec<String>) {
        self.node.node.relay_authorize(&circle_id, members, relays);
    }

    /// Stop serving a circle's mailbox (we left it / no longer host it).
    pub fn deauthorize_circle(&self, circle_id: String) {
        self.node.node.relay_deauthorize(&circle_id);
    }

    /// Store the host's OWN sealed event/media directly into the local mailbox — no iroh self-connection
    /// (the thing that exploded). Returns true on success. Idempotent (content-addressed keys).
    pub fn local_put(&self, key: String, data: Vec<u8>) -> bool {
        self.node.node.relay_local_put(&key, &data)
    }

    /// True if our mailbox already holds `key`.
    pub fn local_has(&self, key: String) -> bool {
        self.node.node.relay_local_has(&key)
    }

    /// Read a blob from our OWN mailbox (what a sibling device or a friend uploaded to us), without
    /// dialing ourselves. None if absent. Lets the host ingest its own relay store.
    pub fn local_get(&self, key: String) -> Option<Vec<u8>> {
        self.node.node.relay_local_get(&key)
    }

    /// Every key under `prefix` our OWN mailbox holds — so the host can enumerate + ingest blobs others
    /// uploaded to it (it can't poll itself over iroh).
    pub fn local_list(&self, prefix: String) -> Vec<String> {
        self.node.node.relay_local_list(&prefix)
    }

    /// Refresh the liveness of `keys` in our OWN hosted mailbox (the host's daily refresh can't
    /// TOUCH itself over iroh — self-dial guard). Returns the keys the store does NOT hold so the
    /// caller re-PUTs them via `local_put`.
    pub fn local_touch(&self, keys: Vec<String>) -> Vec<String> {
        self.node.node.relay_local_touch(&keys)
    }

    /// Serve this relay's store over plain HTTP on `bind` (e.g. "0.0.0.0:8674"; port 0 =
    /// ephemeral) — the DEFAULT cross-NAT media transport (the iroh blob ALPN drops datagrams on
    /// pure-relay cross-NAT paths). Returns the bound port. Idempotent while serving.
    ///
    /// Requests are authorized by the caller's per-request node-key signature against this relay's
    /// circle membership — the same gate as the iroh path. `token` is the shared relay secret from
    /// the sealed relay announce, folded into each signature (never sent). Clients build their
    /// header with [`http_auth_header`]. Canonical self-sync slots (`haven/self/…`) are served
    /// under the owner-or-roster-device gate (same rule as iroh); legacy bare `self/…` keys stay
    /// iroh-only.
    pub async fn serve_http(&self, bind: String, token: String) -> Result<u16, HavenError> {
        self.node
            .node
            .relay_serve_http(&bind, &token)
            .await
            .map_err(|e| HavenError::Invalid { msg: format!("serve http: {e}") })
    }

    /// Stop hosting the relay on this node (drops the attachment).
    pub fn disable(&self) {
        self.node.node.disable_relay();
    }

    /// Mesh anti-entropy: pull every sealed blob a SIBLING relay holds that we lack. Returns the
    /// number of new blobs pulled (0 if unreachable). Content-addressed + sealed → conflict-free.
    pub async fn sync_from(&self, peer_node_hex: String) -> u32 {
        self.node.node.relay_sync_from(&peer_node_hex).await as u32
    }
}

/// Embedded circle-hosted iroh-relay (DERP) — Haven fabric NAT fallback.
///
/// Separate listen socket from the messaging node (same-key second-endpoint scar). Hold this
/// object while hosting; drop stops the server. Desktop / macOS hosts call this; iOS usually does not.
#[cfg(not(target_arch = "wasm32"))]
#[derive(uniffi::Object)]
pub struct DerpServerHandle {
    public_url: String,
    local_addr: String,
    local_port: u16,
    _server: haven_net::DerpServer,
}

#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export(async_runtime = "tokio")]
impl DerpServerHandle {
    /// Start DERP on `bind` (e.g. `127.0.0.1:3340`). `public_url` may be empty until a tunnel is up.
    #[uniffi::constructor]
    pub async fn spawn(bind: String, public_url: String) -> Result<Arc<Self>, HavenError> {
        let cfg = haven_net::DerpConfig {
            enabled: true,
            bind,
            public_url: public_url.trim().trim_end_matches('/').to_string(),
        };
        let server = haven_net::DerpServer::spawn(&cfg)
            .await
            .map_err(|e| HavenError::Invalid {
                msg: format!("derp spawn: {e}"),
            })?
            .ok_or_else(|| HavenError::Invalid {
                msg: "derp disabled".into(),
            })?;
        let local_addr = server.local_addr.to_string();
        let local_port = server.local_port();
        let public_url = server.public_url.clone();
        Ok(Arc::new(Self {
            public_url,
            local_addr,
            local_port,
            _server: server,
        }))
    }

    /// Public HTTPS base for RelayMap / frame-19 `derp` (may be empty until tunnel assigns one).
    pub fn public_url(&self) -> String {
        self.public_url.clone()
    }

    /// Local bind address actually used.
    pub fn local_addr(&self) -> String {
        self.local_addr.clone()
    }

    /// Local TCP port for a second cloudflared quick tunnel.
    pub fn local_port(&self) -> u16 {
        self.local_port
    }
}

/// Local path-based reverse proxy: one public origin → media mailbox + iroh DERP by path.
///
/// `/relay`, `/derp`, `/ping` → DERP backend; everything else → media. Used so free trycloudflare
/// and single-hostname named tunnels front both roles without a second cloudflared process.
#[cfg(not(target_arch = "wasm32"))]
#[derive(uniffi::Object)]
pub struct PathRouterHandle {
    local_addr: String,
    local_port: u16,
    _router: haven_net::PathRouter,
}

#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export(async_runtime = "tokio")]
impl PathRouterHandle {
    /// Bind `bind` (e.g. `127.0.0.1:8675`) and proxy to media/derp host:port backends.
    /// Also serves `/webrtc/hairpin` WebSocket call-media hairpin (free Cloudflare OK).
    /// `http_token` optional: if join JSON includes `token`, it must match.
    #[uniffi::constructor]
    pub async fn spawn(
        bind: String,
        media_backend: String,
        derp_backend: String,
        http_token: String,
    ) -> Result<Arc<Self>, HavenError> {
        let cfg = haven_net::PathRouterConfig {
            bind,
            media_backend,
            derp_backend,
            http_token,
            web_app: None,
            members: haven_net::members::Gate::Global,
        };
        let router = haven_net::PathRouter::spawn(&cfg)
            .await
            .map_err(|e| HavenError::Invalid {
                msg: format!("path router spawn: {e}"),
            })?
            .ok_or_else(|| HavenError::Invalid {
                msg: "path router disabled".into(),
            })?;
        let local_addr = router.local_addr.to_string();
        let local_port = router.local_port();
        Ok(Arc::new(Self {
            local_addr,
            local_port,
            _router: router,
        }))
    }

    /// [`spawn`](Self::spawn), also serving the Haven web client under `/app/` from `web_app_dir`
    /// (a built `web-client/dist`, read into memory once, here). For a host whose user turned
    /// "Web access" ON — it is off unless the host calls this instead of `spawn`. Fails, rather
    /// than quietly serving without it, if the directory is not a web client build.
    #[uniffi::constructor]
    pub async fn spawn_with_web_app(
        bind: String,
        media_backend: String,
        derp_backend: String,
        http_token: String,
        web_app_dir: String,
    ) -> Result<Arc<Self>, HavenError> {
        let bundle = haven_net::webbundle_dir::load(std::path::Path::new(&web_app_dir))
            .map_err(|e| HavenError::Invalid { msg: format!("web client: {e}") })?;
        let cfg = haven_net::PathRouterConfig {
            bind,
            media_backend,
            derp_backend,
            http_token,
            web_app: Some(Arc::new(bundle)),
            members: haven_net::members::Gate::Global,
        };
        let router = haven_net::PathRouter::spawn(&cfg)
            .await
            .map_err(|e| HavenError::Invalid { msg: format!("path router spawn: {e}") })?
            .ok_or_else(|| HavenError::Invalid { msg: "path router disabled".into() })?;
        let local_addr = router.local_addr.to_string();
        let local_port = router.local_port();
        Ok(Arc::new(Self { local_addr, local_port, _router: router }))
    }

    pub fn local_addr(&self) -> String {
        self.local_addr.clone()
    }

    pub fn local_port(&self) -> u16 {
        self.local_port
    }
}

/// The digest of a web client build on disk (what a relay serving it reports in `/_haven`), or an
/// error if the directory is not one. Lets a host show the user exactly which build it would serve.
#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export]
pub fn web_app_digest(web_app_dir: String) -> Result<String, HavenError> {
    haven_net::webbundle_dir::load(std::path::Path::new(&web_app_dir))
        .map(|b| b.digest())
        .map_err(|e| HavenError::Invalid { msg: format!("web client: {e}") })
}

// ===== Live social demo =====
//
// A local, on-device demonstration of the social engine: every post / comment /
// reaction is really sealed end-to-end to the group and reopened (loopback), then
// reduced into a feed. It pairs your real account with a deterministic "friend"
// identity so you can see two-party interaction. (Networking between real devices
// is the next milestone; the crypto and feed logic here are the real thing.)

const FRIEND_SEED: [u8; 32] = *b"haven-demo-friend-seed-v1-padxxx";

struct DemoState {
    me: Identity,
    friend: Identity,
    group: Group,
    events: Vec<Event>,
}

/// A live local social session over the real hybrid-PQ social engine.
#[derive(uniffi::Object)]
pub struct SocialDemo {
    state: Mutex<DemoState>,
}

#[uniffi::export]
impl SocialDemo {
    /// Start a demo session from your account seed (your real identity) paired with a
    /// stable demo "friend".
    #[uniffi::constructor]
    pub fn new(account_seed: Vec<u8>) -> Result<Arc<Self>, HavenError> {
        let seed: [u8; 32] = account_seed
            .try_into()
            .map_err(|_| HavenError::Invalid { msg: "seed must be 32 bytes".into() })?;
        let me = Identity::from_seed(&seed);
        let friend = Identity::from_seed(&FRIEND_SEED);
        let group = Group::new("demo", vec![me.public(), friend.public()]);
        Ok(Arc::new(Self { state: Mutex::new(DemoState { me, friend, group, events: vec![] }) }))
    }

    pub fn my_node_hex(&self) -> String {
        hex(&self.state.lock().unwrap().me.public().node_id_bytes())
    }

    pub fn post(
        &self,
        body: String,
        media: Vec<String>,
        music: Option<TrackRefFfi>,
        retention_secs: Option<u64>,
        created_at: u64,
    ) -> String {
        let music = music.map(|m| m.into_core());
        self.author_event(true, created_at, EventKind::Post { body, media, music, retention_secs, story: false, mute_video: false })
    }
    pub fn friend_post(&self, body: String, created_at: u64) -> String {
        self.author_event(false, created_at, EventKind::Post { body, media: vec![], music: None, retention_secs: None, story: false, mute_video: false })
    }
    pub fn comment(&self, target: String, body: String, media: Vec<String>, created_at: u64) -> String {
        self.author_event(true, created_at, EventKind::Comment { target, body, media })
    }
    pub fn friend_comment(&self, target: String, body: String, created_at: u64) -> String {
        self.author_event(false, created_at, EventKind::Comment { target, body, media: vec![] })
    }
    pub fn react(&self, target: String, emoji: String, created_at: u64) -> String {
        self.author_event(true, created_at, EventKind::Reaction { target, emoji })
    }
    pub fn unreact(&self, target: String, emoji: String, created_at: u64) -> String {
        self.author_event(true, created_at, EventKind::Unreact { target, emoji })
    }
    pub fn friend_react(&self, target: String, emoji: String, created_at: u64) -> String {
        self.author_event(false, created_at, EventKind::Reaction { target, emoji })
    }
    pub fn edit(&self, target: String, body: String, created_at: u64) -> String {
        self.author_event(true, created_at, EventKind::Edit { target, body, media: vec![], music: None, mute_video: false })
    }
    pub fn unsend(&self, target: String, created_at: u64) -> String {
        self.author_event(true, created_at, EventKind::Unsend { target })
    }

    /// The current feed (newest first), with comments and reactions resolved.
    /// Clone out under the lock, reduce with it released — see `HavenSocial::feed`, which had the
    /// same defect and the measurement that motivated fixing both.
    pub fn feed(&self, now_ms: u64, viewer_retention_secs: Option<u64>) -> Vec<FeedItemFfi> {
        let (me, events) = {
            let st = self.state.lock().unwrap();
            (hex(&st.me.public().node_id_bytes()), st.events.clone())
        };
        build_feed(events, now_ms, viewer_retention_secs, None)
            .into_iter()
            .map(|it| FeedItemFfi {
                id: it.id,
                author_short: short(&it.author),
                is_me: it.author == me,
                created_at: it.created_at,
                body: it.body,
                media: it.media,
                music: it.music.map(TrackRefFfi::from_core),
                edited: it.edited,
                unsent: it.unsent,
                story: it.story,
                mute_video: it.mute_video,
                comments: it
                    .comments
                    .into_iter()
                    .map(|c| FeedCommentFfi {
                        id: c.id,
                        author_short: short(&c.author),
                        is_me: c.author == me,
                        created_at: c.created_at,
                        body: c.body,
                        media: c.media,
                        edited: c.edited,
                        unsent: c.unsent,
                        reactions: c.reactions.into_iter().map(|r| ReactionFfi {
                            emoji: r.emoji, count: r.count, mine: r.authors.contains(&me), authors: r.authors,
                        }).collect(),
                    })
                    .collect(),
                reactions: it
                    .reactions
                    .into_iter()
                    .map(|r| ReactionFfi {
                        emoji: r.emoji,
                        count: r.count,
                        mine: r.authors.contains(&me),
                        authors: r.authors,
                    })
                    .collect(),
                poll: it.poll.map(|p| poll_ffi(&p, &me)),
            })
            .collect()
    }

}

// Non-exported helpers (kept out of the UniFFI surface).
impl SocialDemo {
    /// Author an event as me or the friend: really seal it E2E to the group and
    /// reopen it (proving the crypto), then record it. Returns the event id.
    fn author_event(&self, as_me: bool, created_at: u64, kind: EventKind) -> String {
        let mut st = self.state.lock().unwrap();
        let author_pub = if as_me { st.me.public() } else { st.friend.public() };
        let event = Event::new(&author_pub.node_id_bytes(), created_at, kind);
        // Seal to the whole group, then reopen as me — the real E2E round-trip.
        let opened = {
            let author = if as_me { &st.me } else { &st.friend };
            let env = seal_event(author, &st.group, &event).expect("seal");
            open_event(&st.me, &author_pub, &env).expect("open")
        };
        let id = opened.id.clone();
        st.events.push(opened);
        id
    }
}

/// A reaction aggregate for the UI.
#[derive(uniffi::Record)]
pub struct ReactionFfi {
    pub emoji: String,
    pub count: u32,
    pub mine: bool,
    /// Node-id hexes of who reacted with this emoji (so the UI can show names).
    pub authors: Vec<String>,
}

/// A comment for the UI.
#[derive(uniffi::Record)]
pub struct FeedCommentFfi {
    pub id: String,
    pub author_short: String,
    pub is_me: bool,
    pub created_at: u64,
    pub body: String,
    pub media: Vec<String>,
    pub edited: bool,
    pub unsent: bool,
    pub reactions: Vec<ReactionFfi>,
}

/// An attached Apple Music track (reference only — never audio).
#[derive(uniffi::Record, Clone)]
pub struct TrackRefFfi {
    pub catalog_id: String,
    pub title: String,
    pub artist: String,
    pub artwork_url: String,
    pub duration_ms: u64,
}

impl TrackRefFfi {
    fn into_core(self) -> TrackRef {
        TrackRef {
            catalog_id: self.catalog_id,
            title: self.title,
            artist: self.artist,
            artwork_url: self.artwork_url,
            duration_ms: self.duration_ms,
        }
    }
    fn from_core(t: TrackRef) -> Self {
        Self {
            catalog_id: t.catalog_id,
            title: t.title,
            artist: t.artist,
            artwork_url: t.artwork_url,
            duration_ms: t.duration_ms,
        }
    }
}

/// A feed item (post/message) for the UI.
#[derive(uniffi::Record)]
pub struct FeedItemFfi {
    pub id: String,
    pub author_short: String,
    pub is_me: bool,
    pub created_at: u64,
    pub body: String,
    pub media: Vec<String>,
    pub music: Option<TrackRefFfi>,
    pub edited: bool,
    pub unsent: bool,
    pub story: bool,
    pub mute_video: bool,
    pub comments: Vec<FeedCommentFfi>,
    pub reactions: Vec<ReactionFfi>,
    /// Present when this item is a poll.
    pub poll: Option<PollFfi>,
}

/// One poll option with its tally for the UI.
#[derive(uniffi::Record)]
pub struct PollOptionFfi {
    pub text: String,
    pub votes: u32,
}

/// A poll on a feed item for the UI.
#[derive(uniffi::Record)]
pub struct PollFfi {
    pub question: String,
    pub options: Vec<PollOptionFfi>,
    pub total_votes: u32,
    /// Epoch millis the poll closes (0 = never). After close, results are locked.
    pub close_at_ms: u64,
    pub closed: bool,
    /// The option index the viewer voted for, if any.
    pub my_vote: Option<u32>,
}

/// Map a reduced poll to the UI record, resolving the viewer's own vote from the option authors.
fn poll_ffi(p: &FeedPoll, me_hex: &str) -> PollFfi {
    let mut my_vote = None;
    for (i, o) in p.options.iter().enumerate() {
        if o.authors.iter().any(|a| a == me_hex) {
            my_vote = Some(i as u32);
        }
    }
    PollFfi {
        question: p.question.clone(),
        options: p.options.iter().map(|o| PollOptionFfi { text: o.text.clone(), votes: o.votes }).collect(),
        total_votes: p.total_votes,
        close_at_ms: p.close_at_ms,
        closed: p.closed,
        my_vote,
    }
}

/// A member-filed content report for the UI (see `EventKind::Report`). Circles have no owner, so
/// every member receives every report and acts with the power they already hold.
#[derive(uniffi::Record)]
pub struct ReportFfi {
    /// The report event's own id.
    pub id: String,
    /// Who filed it (FULL node hex + 8-char display prefix for contact lookup).
    pub reporter: String,
    pub reporter_short: String,
    /// The reported event id.
    pub target: String,
    /// The reported event's author — FULL node hex, usable directly for block().
    pub author: String,
    pub reason: String,
    pub comment: String,
    pub created_at: u64,
}

/// One activity row for the UI — who did what to my content, and where (see
/// `HavenSocial::activity`).
#[derive(uniffi::Record)]
pub struct ActivityItemFfi {
    /// The originating event's id.
    pub id: String,
    /// `"react" | "comment" | "vote" | "post" | "story" | "dm"`.
    pub kind: String,
    /// Which circle it happened in (`dm:`-prefixed for DMs).
    pub circle_id: String,
    /// The actor's FULL node hex + 8-char display prefix for contact lookup.
    pub actor_hex: String,
    pub actor_short: String,
    /// The parent post/comment/poll id where applicable (reactions, comments, votes).
    pub target_id: Option<String>,
    /// Body prefix (~120 chars) for the preview line.
    pub snippet: String,
    pub created_at: u64,
    /// The reaction emoji (kind == "react").
    pub emoji: Option<String>,
}

fn short(node_hex: &str) -> String {
    node_hex.chars().take(8).collect()
}


// ===== Networking: a live P2P node =====

/// Foreign listener that receives inbound sealed-envelope bytes.
#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export(with_foreign)]
pub trait InboundListener: Send + Sync {
    /// `from_hex` is the sender's AUTHENTICATED transport node id (the iroh connection's remote
    /// endpoint id — proof of key possession), or "" when the frame wasn't received over a direct
    /// peer connection. Apps use it to learn a dialable DEVICE id for a contact from any frame they
    /// deliver (the reply-path bootstrap: an invitee holds no dial hints for the initiator, so
    /// their hello-back/DMs otherwise depend on roster propagation that itself needs a route).
    fn on_inbound(&self, from_hex: String, payload: Vec<u8>);
}

/// A live peer-to-peer node: listens for inbound sealed posts and dials peers by
/// ticket. The bytes it moves are already E2E-encrypted by `haven-p2p`.
#[cfg(not(target_arch = "wasm32"))]
#[derive(uniffi::Object)]
pub struct HavenNode {
    node: Node,
}

#[cfg(not(target_arch = "wasm32"))]
#[uniffi::export(async_runtime = "tokio")]
impl HavenNode {
    /// Start a node bound to the given transport seed (so its node id == that seed's Haven id); inbound
    /// payloads are delivered to `listener`. NOTE: callers will pass the per-DEVICE transport seed
    /// (Apple: DeviceKeyStore) once the device-id dialing path lands, so every device gets a distinct,
    /// collision-free iroh node id; the account identity stays the trust/sealing anchor in HavenSocial.
    #[uniffi::constructor]
    pub async fn start(account_seed: Vec<u8>, listener: Arc<dyn InboundListener>) -> Result<Arc<Self>, HavenError> {
        let seed: [u8; 32] = account_seed
            .try_into()
            .map_err(|_| HavenError::Invalid { msg: "seed must be 32 bytes".into() })?;
        let identity = Identity::from_seed(&seed);
        let l = listener.clone();
        let handler: haven_net::InboundHandler = Arc::new(move |from: [u8; 32], payload| {
            // All-zeros = not a direct peer connection (relay-routed) → empty sender hex.
            let from_hex = if from == [0u8; 32] { String::new() } else { hex(&from) };
            // Never let a panic cross back into the foreign (Swift) callback and abort.
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| l.on_inbound(from_hex.clone(), payload)));
        });
        let node = Node::spawn(identity.node_secret_bytes(), handler)
            .await
            .map_err(|e| HavenError::Invalid { msg: e.to_string() })?;
        Ok(Arc::new(Self { node }))
    }

    /// Close the underlying iroh endpoint so a same-seed restart is safe (no dual endpoint
    /// under one key). Await this, drop all app references, then call [`HavenNode::start`] again
    /// after [`apply_derp_urls`] when fabric is learned mid-session.
    pub async fn shutdown(&self) {
        self.node.shutdown().await;
    }

    /// This node's id (== the account's Haven id), as hex.
    pub fn node_id_hex(&self) -> String {
        self.node.node_id_hex()
    }

    /// Clear the dial backoff for one peer (hex node id) — call on fresh reachability evidence: a
    /// friend added / approved, or an inbound frame from them. Returns whether a gate was cleared.
    pub fn forgive_dial(&self, node_hex: String) -> bool {
        self.node.forgive_dial(&node_hex.to_lowercase())
    }

    /// Re-open all gated peers once (network path changed). Strike counts are kept, so a still-dead
    /// peer fails once and returns to its long cooldown. Returns how many gates were re-opened.
    pub fn forgive_all_dials(&self) -> u32 {
        self.node.forgive_all_dials() as u32
    }

    /// A relay client that dials `relay_node_hex` over THIS node's WARM, DERP-established endpoint, instead
    /// of RelayClient::connect binding a fresh endpoint that cold-starts DERP on every fetch (the reason a
    /// cross-network relay GET timed out at 30s while messaging showed "Connected · Relay"). Reuses the
    /// same endpoint that keeps the messaging/relay path alive, so media fetches actually complete.
    pub async fn relay_client(&self, relay_node_hex: String) -> Result<Arc<RelayClient>, HavenError> {
        // The CACHED client — see `Node::blob_client_cached`. Building a fresh one per call meant the
        // connection restarted cold (on the DERP relay path) whenever the caller's own cache dropped
        // it, and a cold blob connection that is torn down before it can hole-punch never carries
        // anything cross-NAT.
        let inner = self
            .node
            .blob_client_cached(&relay_node_hex)
            .await
            .map_err(|e| HavenError::Invalid { msg: format!("relay client: {e}") })?;
        Ok(Arc::new(RelayClient { inner }))
    }

    /// Publish MY account's device ids to the public pkarr directory, keyed by my ACCOUNT id.
    ///
    /// This is what makes relays optional. A contact holds my account id (that's what an invite/QR
    /// carries) but dials my DEVICE ids — and until now the only ways to learn those were my signed
    /// roster or an invite `?d=` hint, both of which need a route to arrive in the first place. If
    /// the two of us shared no relay, that route never existed and nothing flowed, even with both
    /// devices online and iroh perfectly able to hole-punch between them. Publishing the mapping
    /// under the account key closes the loop: account id → device ids → iroh's own address lookup.
    ///
    /// Idempotent and cheap — call it on launch and whenever the roster changes. Returns the ids
    /// published (empty on a seedless device, which has no account key: its primary publishes).
    pub async fn publish_account_devices(&self, social: Arc<HavenSocial>) -> Result<Vec<String>, HavenError> {
        let Some(secret) = social.account_secret_bytes() else { return Ok(Vec::new()) };
        let ids = social.discovery_device_ids();
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        self.node
            .publish_account_devices(&secret, &ids)
            .map_err(|e| HavenError::Invalid { msg: format!("publish devices: {e}") })?;
        Ok(ids)
    }

    /// Look up a contact's device ids by their ACCOUNT id. Empty when they've never published (any
    /// build older than this one), so callers must keep every existing dial path — this only ADDS
    /// targets when we'd otherwise have none.
    ///
    /// The record is a pkarr signed packet under the account key, so only that account can write it.
    /// Even so, treat the result as a dial HINT, never an authorization: content stays sealed to the
    /// circle epoch key and inbound frames stay gated on the signed roster, so a stale or hostile
    /// record costs a wasted connect attempt and nothing else.
    pub async fn resolve_account_devices(&self, account_hex: String) -> Result<Vec<String>, HavenError> {
        self.node
            .resolve_account_devices(&account_hex)
            .await
            .map_err(|e| HavenError::Invalid { msg: format!("resolve devices: {e}") })
    }

    /// A shareable ticket a peer dials to reach this node (full address form).
    pub async fn ticket(&self) -> Result<String, HavenError> {
        self.node.ticket().await.map_err(|e| HavenError::Invalid { msg: e.to_string() })
    }

    /// Send sealed bytes to a contact by their hex node id (== their Haven id),
    /// resolving the live address via discovery.
    pub async fn send_to_node(&self, node_id_hex: String, payload: Vec<u8>) -> Result<(), HavenError> {
        self.node
            .send_to_node(&node_id_hex, &payload)
            .await
            .map_err(|e| HavenError::Invalid { msg: e.to_string() })
    }

    /// Send bytes to a node listening on a named relay (`relay_url`), which need not be one this
    /// node knows. For the scan-to-link offer: see [`crate::pair`].
    pub async fn send_to_node_via(
        &self,
        node_id_hex: String,
        relay_url: String,
        payload: Vec<u8>,
    ) -> Result<(), HavenError> {
        self.node
            .send_to_node_via(&node_id_hex, &relay_url, &payload)
            .await
            .map_err(|e| HavenError::Invalid { msg: e.to_string() })
    }

    /// Send sealed bytes to a peer identified by their full-address ticket.
    pub async fn send(&self, ticket: String, payload: Vec<u8>) -> Result<(), HavenError> {
        self.node
            .send_ticket(&ticket, &payload)
            .await
            .map_err(|e| HavenError::Invalid { msg: e.to_string() })
    }
}

// ===== Real networked social store =====

/// Maps the core feed reducer output into the UI record type.
fn map_feed(events: Vec<Event>, me: &str, now_ms: u64, viewer_retention_secs: Option<u64>, keep_own: bool) -> Vec<FeedItemFfi> {
    build_feed(events, now_ms, viewer_retention_secs, if keep_own { Some(me) } else { None })
        .into_iter()
        .map(|it| FeedItemFfi {
            id: it.id,
            author_short: short(&it.author),
            is_me: it.author == me,
            created_at: it.created_at,
            body: it.body,
            media: it.media,
            music: it.music.map(TrackRefFfi::from_core),
            edited: it.edited,
            unsent: it.unsent,
            story: it.story,
            mute_video: it.mute_video,
            comments: it
                .comments
                .into_iter()
                .map(|c| FeedCommentFfi {
                    id: c.id,
                    author_short: short(&c.author),
                    is_me: c.author == me,
                        created_at: c.created_at,
                    body: c.body,
                    media: c.media,
                    edited: c.edited,
                    unsent: c.unsent,
                    reactions: c.reactions.into_iter().map(|r| ReactionFfi {
                        emoji: r.emoji, count: r.count, mine: r.authors.contains(&me.to_string()), authors: r.authors,
                    }).collect(),
                })
                .collect(),
            reactions: it
                .reactions
                .into_iter()
                .map(|r| ReactionFfi {
                    emoji: r.emoji,
                    count: r.count,
                    mine: r.authors.contains(&me.to_string()),
                    authors: r.authors,
                })
                .collect(),
            poll: it.poll.map(|p| poll_ffi(&p, me)),
        })
        .collect()
}

/// One circle: its own membership, event log, and dedup set, plus the **sender-keys** epoch ratchet
/// (see `docs/GROUP-KEYING.md`). Each member runs their OWN epoch sequence: I seal my posts under my
/// current key (`my_epoch` / `my_epoch_keys`) and distribute it in a key commit; I store each PEER's
/// keys by `(author_hex, epoch)` so I can open their epoch events. Removing a member rotates MY epoch
/// (the new commit excludes them), so my future posts are unreadable to them. `pending_epoch` buffers
/// epoch events that arrived before their author's key commit (eventual consistency).
/// MLS M6 (§6.5): per-circle in-session state for the DM/live-lane per-message ratchet. NOT
/// persisted — a pure session cache like `cached_commit`/`mls_live_epoch`. Keeping it out of the
/// state blob is BOTH the OFF-byte-identical guarantee (persistence is untouched) AND a stronger FS
/// posture: skipped keys never hit disk, and a restart re-derives the in-order chain from the
/// (persisted) epoch `sender_key` while any window missed while offline is recovered by the
/// epoch-keyed re-seal backstop (§6.1). Chains are keyed by CONTENT epoch, so an epoch rotation
/// naturally strands the old chain for pruning ("epoch rotation resets the chain").
#[derive(Default)]
struct RatchetLanes {
    /// My OUTGOING DM ratchet per content epoch (`SenderChain`).
    send: HashMap<u64, treekem::SenderChain>,
    /// A peer's INCOMING DM ratchet per (peer account hex, content epoch) — the skipped-key cache
    /// lives here, bounded per `treekem::RATCHET_MAX_SKIPPED`.
    recv: HashMap<(String, u64), treekem::RatchetReceiver>,
}

struct Circle {
    /// Set when this circle's epoch ADVANCES, cleared by `take_epoch_moved`. Deliberately absent
    /// from `PersistCircle`: it is a signal about THIS session, and a restart re-seals anyway.
    epoch_moved: bool,
    /// Tree envelopes (MLS commit / welcome / join) that arrived and did NOT apply — usually
    /// out-of-order under churn. The THIRD instance of the mark-seen-on-failure trap: content got
    /// `pending_epoch`, rosters got a status code, and tree envelopes had NOTHING — a burned commit
    /// forked the fleet (A's devices sealing at epoch N while the joiner sat at N+1, each side
    /// parking the other's content forever). Replayed by `drain_pending_tree` whenever any tree
    /// envelope APPLIES or a roster is stored. Bounded + deduped; persisted like `pending_epoch`.
    pending_tree: Vec<Vec<u8>>,
    /// Per-poll replay attempts since the buffer last CHANGED — bounds the poll-driven retry.
    pending_tree_retries: u8,
    /// Key commits from a committer I can't resolve YET (not a member, no verified roster naming the
    /// signing device) — the FOURTH instance of the mark-seen-on-failure trap. A brand-new friend's
    /// first commit routinely lands in my mailbox BEFORE their bundle is added to the circle (the
    /// grant/hello and the commit race); dropping it stranded every post they sealed under that epoch
    /// in `pending_epoch` until the next periodic history resend (minutes to an hour). Parked here and
    /// replayed by `drain_pending_commits` whenever a member is added, a roster is stored, or state is
    /// imported. Bounded + deduped; persisted (additive) like `pending_epoch`.
    pending_commit: Vec<Vec<u8>>,
    id: String,
    name: String,
    members: Vec<HavenId>,
    /// Members explicitly removed from this circle — a durable tombstone the ENGINE honors, so a
    /// removal survives a state merge instead of being silently re-grown. `members` is unioned on
    /// every `merge_circle` (multi-device sync / reload), and without this a member you removed on one
    /// device reappears the moment another device's still-has-them state merges back. Removal adds to
    /// this set; an explicit re-add (`add_contact_bundle` / `add_existing_to_circle`) clears it.
    removed_members: Vec<HavenId>,
    events: Vec<Event>,
    seen: HashSet<String>,
    my_epoch: u64,
    my_epoch_keys: HashMap<u64, [u8; 32]>,
    peer_epoch_keys: HashMap<(String, u64), [u8; 32]>,
    /// LOSING candidates for an epoch slot, kept so content sealed under them still opens.
    /// Since device-signed commits (seed-drop S3), an account's devices each mint a RANDOM key for
    /// the same (account, epoch) until they converge on the numerically-larger one — so COMPETING
    /// commits for one slot are the NORM, not a glitch. The primary maps hold the deterministic
    /// winner (max), these hold the bounded losers ([`ALT_KEYS_PER_SLOT`]). Adopting last-writer
    /// into the primary instead used to FLIP the slot on every re-offered commit and report
    /// "changed" each time — the relay-hosting Mac turned that into an infinite re-ingest storm
    /// (16.8 GB / 5 min) and every other platform silently kept whichever key polled last.
    my_epoch_keys_alt: HashMap<u64, Vec<[u8; 32]>>,
    peer_epoch_keys_alt: HashMap<(String, u64), Vec<[u8; 32]>>,
    /// Parked epoch envelopes, each kept with its parse (see [`ParkedEpoch`]); only the bytes persist.
    pending_epoch: Vec<ParkedEpoch>,
    /// My STABLE circle secret (zeros = not yet generated) — derives opaque storage-key prefixes for
    /// my blobs; distributed in my key commits. Peers' secrets are stored so I can find their blobs.
    my_circle_secret: [u8; 32],
    peer_circle_secrets: HashMap<String, [u8; 32]>,
    /// Unix seconds when my epoch last advanced (0 = not yet stamped — legacy state, or a circle that
    /// has never rotated). Drives the periodic rotation in [`Circle::rotate_if_stale`]; persisted, so
    /// relaunching doesn't restart the window.
    rotated_at: u64,
    /// Session cache of the last sealed key commit: (context hash over epoch/key/secret/recipients,
    /// tagged wire bytes). The KEM inside a commit is necessarily random, so re-sealing one for the
    /// SAME context produces different bytes — and the content-addressed mailbox then stores a new
    /// copy per backfill run. Reusing the cached bytes while the context is unchanged keeps the
    /// mailbox key stable (events are handled separately: their sealing is fully deterministic).
    cached_commit: Option<([u8; 32], Vec<u8>)>,
    /// MLS M3: the PINNED circle creator (root of Remove/Add authority, §4.3), as an account node id.
    /// `None` on a circle whose creator we haven't learned. Set locally when we create a circle and
    /// carried on the control lane; every member agrees on it (or the authority set is empty and no
    /// tree Remove is accepted). Persisted (additive).
    creator: Option<[u8; 32]>,
    /// AUDIT M2: is `creator` bound to the AUTHENTICATED circle definition (established at creation /
    /// via `set_circle_creator` / adopted from a signed circle-sync record), rather than TOFU-learned
    /// from the first admin grant? A grant can only ever *weakly* TOFU-learn a creator when we hold
    /// none (and never sets this flag); it can NEVER override a definition-pinned creator. This closes
    /// the first-grant-wins wedge (`receive_admin_grant`): a malicious member can no longer race a
    /// self-signed grant to install itself as a victim's authority root and permanently reject the real
    /// creator. Persisted (additive; defaults false so old state = today's TOFU semantics).
    creator_pinned: bool,
    /// MLS M3: verified [`AdminGrant`] wire bytes riding the roster/control lane — the delegation edges
    /// `admin_closure` walks from the creator. Higher-version-wins per (admin_account); a forged/stale
    /// grant never reaches this vec (verified at ingest). Persisted (additive) and re-broadcast.
    admin_grants: Vec<Vec<u8>>,
    /// Verified [`CircleWebPolicy`] wire bytes — each account's signed position on web devices in
    /// this circle, at most one per signer (its highest version). Evaluated by `circle_allows_web`;
    /// nothing here is trusted beyond "this signer said this" (who may decide is checked there).
    /// Persisted (additive) and re-broadcast like the admin grants.
    web_policies: Vec<Vec<u8>>,
    /// Verified [`CircleUpgrade`] offers seen on THIS (legacy) circle's lane — "my creator-bound
    /// successor is X". Each is signature-verified and successor-binding-checked at ingest, but is
    /// deliberately NOT acted on: a legacy circle has no authority root, so nothing can prove the
    /// offerer owned it. They are surfaced for the user to accept (`accept_circle_upgrade`), and more
    /// than one competing offer is a legitimate state the UI must show rather than resolve. Persisted
    /// (additive); an offer I authored also rides the bundle so members receive it.
    upgrade_offers: Vec<Vec<u8>>,
    /// The successor I FOLLOWED for this circle, if any — set only by my own `accept_circle_upgrade`.
    /// An offer is hidden on this and nothing else. Inferring "followed" from the successor merely
    /// existing with its creator pinned looked equivalent but wasn't: both of those are things a peer
    /// can arrange (it can hand me a circle id to stand up, and a grant naming the real creator pins
    /// it), which let a member permanently bury the offer they least want followed. Only my own act
    /// counts. Persisted (additive) so a restart doesn't resurface an offer I already took.
    followed_upgrade: Option<String>,
    /// MLS M3: the live tree-derived content epoch (`MLS_EPOCH_BASE + tree_epoch`) when the keying flip
    /// is active for this circle (§4.5), else `None` (shadow or parked). Set by `mls_refresh_keying`,
    /// read by the author/re-seal paths so content seals under the tree key. NOT persisted — it is a
    /// pure function of the tree chain + the master switch, recomputed every bundle/receive.
    mls_live_epoch: Option<u64>,
    /// MLS M6 (§6.5): DM/live-lane per-message ratchet chains. NOT persisted (see [`RatchetLanes`]).
    mls_ratchet: RatchetLanes,
}

/// How long an epoch may live before the periodic rotation retires it (audit C2). SEVEN DAYS —
/// chosen against the delivery model, not for feel:
///
/// * **Floor — it must not outrun the full re-seal.** Only a full-history bundle carries the new key
///   commit *and* every one of my events re-sealed under it. Between a rotation and the next full
///   bundle, a relay-only peer holds mailbox envelopes sealed under an epoch whose commit it may not
///   have (they sit in `pending_epoch`). Clients run the full bundle roughly daily, so a weekly
///   rotation leaves ~7x margin. Rotating *faster* than the re-seal cadence would strand readers.
/// * **Offline peers are safe at any cadence.** A peer gone for weeks is handed the CURRENT commit
///   plus my whole history re-sealed under it — it never needs a key it slept through. That's what
///   frees the interval to be conservative; correctness doesn't pull it shorter.
/// * **Ceiling — cost.** Every rotation re-seals and re-uploads my history (a hybrid signature per
///   event, then a fresh content-addressed mailbox entry per envelope). Weekly keeps that bounded on
///   phone batteries and metered data; daily would pay it 7x to shrink a window that
///   `prune_epoch_keys` (KEEP_EPOCHS = 4) already bounds.
///
/// Net effect: a later seed compromise decrypts at most the current epoch plus the 3 retained ones
/// (~4 weeks) of captured wire/relay ciphertext, instead of the circle's entire history.
const ROTATE_INTERVAL_SECS: u64 = 7 * 24 * 60 * 60;

/// Wall clock in unix seconds (0 if the clock predates the epoch — treated as "unstamped").
/// Rotation is time-driven, so tests override this to jump weeks ahead without sleeping.
fn now_secs() -> u64 {
    let real = clock::SystemTime::now()
        .duration_since(clock::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    #[cfg(test)]
    {
        real + TEST_CLOCK_SKEW.load(std::sync::atomic::Ordering::Relaxed)
    }
    #[cfg(not(test))]
    real
}

/// Test-only clock offset in seconds — lets the rotation tests advance time deliberately.
#[cfg(test)]
mod low_data_ffi_tests {
    use super::*;

    const LINKS: [LinkConstraint; 3] =
        [LinkConstraint::Normal, LinkConstraint::Low, LinkConstraint::Ultra];
    const TRAFFIC: [Traffic; 12] = [
        Traffic::Text,
        Traffic::KeyConvergence,
        Traffic::Presence,
        Traffic::Preview,
        Traffic::Media,
        Traffic::Thumbnail,
        Traffic::LinkPreview,
        Traffic::Story,
        Traffic::Call,
        Traffic::HistoryBackfill,
        Traffic::SelfSync,
        Traffic::Enrollment,
    ];

    /// The FFI enums are a hand-written mirror of `haven_p2p::transport`, so the one thing that can
    /// rot is the mapping. Sweep the whole cross-product and require the mirror to agree with the
    /// source table on every cell — a mis-wired `From` arm cannot survive this.
    #[test]
    fn the_ffi_mirror_agrees_with_the_core_table_on_every_cell() {
        for link in LINKS {
            for t in TRAFFIC {
                let via_ffi = low_data_allowance_on(link, t);
                let via_core: Allowance = transport::allowance(link.into(), t.into()).into();
                assert_eq!(via_ffi, via_core, "{link:?} x {t:?}");
            }
        }
    }

    /// The reported constraint round-trips, and drives the no-argument entry point the call sites
    /// actually use.
    #[test]
    fn reported_constraint_drives_the_default_entry_point() {
        set_link_constraint(LinkConstraint::Normal);
        assert_eq!(link_constraint(), LinkConstraint::Normal);
        assert!(!low_data_active());
        assert_eq!(low_data_allowance(Traffic::Story), Allowance::Allow);

        set_link_constraint(LinkConstraint::Ultra);
        assert_eq!(link_constraint(), LinkConstraint::Ultra);
        assert!(low_data_active());
        assert_eq!(low_data_allowance(Traffic::Story), Allowance::Deny);
        assert_eq!(low_data_allowance(Traffic::Text), Allowance::Allow);
        assert_eq!(low_data_allowance(Traffic::Media), Allowance::AskFirst);

        // Leave the process as we found it — this is global state shared with every other test.
        set_link_constraint(LinkConstraint::Normal);
    }
}

#[cfg(test)]
static TEST_CLOCK_SKEW: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

impl Circle {
    fn bare(id: String, name: String) -> Self {
        Circle {
            epoch_moved: false,
            pending_tree: vec![],
            pending_tree_retries: 0,
            pending_commit: vec![],
            id,
            name,
            members: vec![],
            removed_members: vec![],
            events: vec![],
            seen: HashSet::new(),
            my_epoch: 0,
            my_epoch_keys: HashMap::new(),
            peer_epoch_keys: HashMap::new(),
            my_epoch_keys_alt: HashMap::new(),
            peer_epoch_keys_alt: HashMap::new(),
            pending_epoch: vec![],
            my_circle_secret: [0u8; 32],
            peer_circle_secrets: HashMap::new(),
            rotated_at: 0,
            cached_commit: None,
            creator: None,
            creator_pinned: false,
            admin_grants: vec![],
            web_policies: vec![],
            upgrade_offers: vec![],
            followed_upgrade: None,
            mls_live_epoch: None,
            mls_ratchet: RatchetLanes::default(),
        }
    }
    /// Ensure I have a current epoch key for my own posts AND a stable circle secret (bootstrap on
    /// first use).
    fn ensure_epoch(&mut self) {
        if self.my_epoch_keys.is_empty() {
            self.my_epoch = 0;
            self.my_epoch_keys.insert(0, new_epoch_key());
        }
        if self.my_circle_secret == [0u8; 32] {
            self.my_circle_secret = new_circle_secret();
        }
    }
    /// The circle secret to derive `member_hex`'s opaque storage prefix — mine or a stored peer's.
    fn circle_secret_for(&self, me_hex: &str, member_hex: &str) -> Option<[u8; 32]> {
        if member_hex == me_hex {
            (self.my_circle_secret != [0u8; 32]).then_some(self.my_circle_secret)
        } else {
            self.peer_circle_secrets.get(member_hex).copied()
        }
    }
    /// Advance MY epoch on a membership change — my next key commit seals only to the remaining
    /// members, so a removed node can't read my future posts.
    fn rotate_epoch(&mut self) {
        self.ensure_epoch();
        self.my_epoch += 1;
        self.epoch_moved = true;
        self.my_epoch_keys.insert(self.my_epoch, new_epoch_key());
        // ANY rotation restarts the periodic window — a membership change already gave us a fresh
        // epoch, so the timer shouldn't immediately hand out another.
        self.rotated_at = now_secs();
        self.prune_epoch_keys();
    }

    /// Advance the epoch if the current one has outlived [`ROTATE_INTERVAL_SECS`] — the PERIODIC case
    /// of forward secrecy (audit C2). Returns true if it rotated.
    ///
    /// Callers must only invoke this where a FULL re-seal of my history follows in the same bundle
    /// (see [`HavenSocial::epoch_sync_bundle_inner`]); rotating anywhere else publishes an epoch
    /// without the re-seal that makes old content readable under it.
    fn rotate_if_stale(&mut self) -> bool {
        self.ensure_epoch();
        let now = now_secs();
        // Not yet stamped (legacy state / first bundle), or a wall clock that jumped BACKWARDS: start
        // the window here. Without the backwards guard a clock skew would rotate on every call.
        if self.rotated_at == 0 || self.rotated_at > now {
            self.rotated_at = now;
            return false;
        }
        if now - self.rotated_at < ROTATE_INTERVAL_SECS {
            return false;
        }
        self.rotate_epoch(); // stamps rotated_at
        true
    }

    /// PCS cadence window (§6.4): true iff the current epoch has outlived [`ROTATE_INTERVAL_SECS`] —
    /// the SAME weekly window `rotate_if_stale` uses, so the MLS leaf-Update cadence inherits the one
    /// safe chokepoint with no new timer. Mirrors `rotate_if_stale`'s handling of an unstamped /
    /// backwards clock (stamp here, don't fire) but performs NO legacy rotation: when the tree keys
    /// content the committer authors a leaf Update instead of minting a random epoch key. Shares
    /// `rotated_at` with the legacy path and with roster commits, so the two never double-rotate.
    fn pcs_window_elapsed(&mut self) -> bool {
        self.ensure_epoch();
        let now = now_secs();
        if self.rotated_at == 0 || self.rotated_at > now {
            self.rotated_at = now;
            return false;
        }
        now - self.rotated_at >= ROTATE_INTERVAL_SECS
    }

    /// Bounded forward secrecy (audit C2): keep only the most recent epoch keys (mine + each peer's)
    /// and DELETE the rest. A later seed/device compromise then can't decrypt OLD ciphertext captured
    /// from the wire/relay under a now-deleted key. My own posts always re-seal under the current
    /// epoch on sync, so dropping old keys never blocks re-delivery.
    fn prune_epoch_keys(&mut self) {
        const KEEP_EPOCHS: usize = 4;
        // The lane keying this circle's content right now (see `epochs_to_keep`).
        let active = self.mls_live_epoch.map(epoch_lane).unwrap_or(0);
        if self.my_epoch_keys.len() > KEEP_EPOCHS {
            let epochs: Vec<u64> = self.my_epoch_keys.keys().copied().collect();
            let keep = epochs_to_keep(&epochs, active, KEEP_EPOCHS, Some(self.my_epoch));
            self.my_epoch_keys.retain(|e, _| keep.contains(e));
        }
        let mut by_peer: HashMap<String, Vec<u64>> = HashMap::new();
        for (peer, epoch) in self.peer_epoch_keys.keys() {
            by_peer.entry(peer.clone()).or_default().push(*epoch);
        }
        for (peer, epochs) in by_peer {
            if epochs.len() > KEEP_EPOCHS {
                let keep = epochs_to_keep(&epochs, active, KEEP_EPOCHS, None);
                for e in epochs.iter().filter(|e| !keep.contains(e)) {
                    self.peer_epoch_keys.remove(&(peer.clone(), *e));
                }
            }
        }
        // Alt (loser) keys live and die with their slot's primary — same retention window.
        self.my_epoch_keys_alt.retain(|e, _| self.my_epoch_keys.contains_key(e));
        self.peer_epoch_keys_alt.retain(|k, _| self.peer_epoch_keys.contains_key(k));
        // M6 (§6.5): drop any ratchet chain whose content epoch fell out of the retained window —
        // the chains age out on the SAME pruner as their epoch key, and dropping wipes them (the
        // `Drop` impls on `SenderChain`/`RatchetReceiver` zero every held key, incl. cached skipped
        // keys). This is the FS + bounded-memory discipline: no chain (and no skipped-key cache) can
        // outlive its epoch. `send` is keyed by my own content epoch; `recv` by (peer, content
        // epoch), matching the pruned key stores above.
        self.mls_ratchet.send.retain(|e, _| self.my_epoch_keys.contains_key(e));
        self.mls_ratchet
            .recv
            .retain(|(peer, e), _| self.peer_epoch_keys.contains_key(&(peer.clone(), *e)));
    }
    fn current_key(&self) -> Option<[u8; 32]> {
        self.my_epoch_keys.get(&self.my_epoch).copied()
    }
    /// Every epoch key of this circle that may open a media blob's epoch entry: my own, and every
    /// author's that I hold. A blob is wrapped under ITS SEALER's current key, so trying only my own
    /// opened a friend's media through the recipient list alone, which a device linked after the
    /// blob was sealed is not on: a new browser could open none of a friend's photos or videos,
    /// even ones sealed under a key it had just been handed.
    fn media_epoch_keys(&self) -> impl Iterator<Item = [u8; 32]> + '_ {
        self.current_key()
            .into_iter()
            .chain(self.my_epoch_keys.values().copied())
            .chain(self.my_epoch_keys_alt.values().flatten().copied())
            .chain(self.peer_epoch_keys.values().copied())
            .chain(self.peer_epoch_keys_alt.values().flatten().copied())
    }
    /// Called where the sender-keys lane is about to key content (no tree is live): make sure the
    /// current sender-keys epoch still HAS its key. A circle a tree keyed for four or more epochs
    /// has pruned every sender key, including the one `my_epoch` names; parking it back then found
    /// no key to seal under (an empty bundle, and a panic on the next post). A fresh epoch is the
    /// honest answer — the old key is gone on every device.
    fn ensure_lane_key(&mut self) {
        self.ensure_epoch();
        if !self.my_epoch_keys.contains_key(&self.my_epoch) {
            self.rotate_epoch();
        }
    }
    /// Is a parked envelope sealed by `author_hex` at `epoch` provably unopenable — its key pruned
    /// on every device? Within one key lane: more than KEEP_EPOCHS behind the newest key held for
    /// that author. Across lanes (an envelope from a LOWER lane than a key held): only while a tree
    /// keys this circle. A parked circle is back on sender keys, whose small epoch numbers always
    /// sit "behind" any tree key still held; judging those by number dropped every parked post of a
    /// parked circle.
    fn parked_is_fossil(&self, author_hex: &str, epoch: u64) -> bool {
        let lane = epoch_lane(epoch);
        let mut same: Option<u64> = None;
        let mut higher = false;
        for (a, e) in self.peer_epoch_keys.keys() {
            if a != author_hex {
                continue;
            }
            match epoch_lane(*e).cmp(&lane) {
                std::cmp::Ordering::Equal => same = Some(same.map_or(*e, |m: u64| m.max(*e))),
                std::cmp::Ordering::Greater => higher = true,
                std::cmp::Ordering::Less => {}
            }
        }
        if same.is_some_and(|n| epoch + 4 < n) {
            return true;
        }
        higher && self.mls_live_epoch.map(epoch_lane).is_some_and(|l| l > lane)
    }
    /// File a TREE-derived content key: `author`'s (an account id; `mine` = my own account) at
    /// `epoch`. A tree epoch NUMBER is shared by every branch of a fork, so the key under it can
    /// change when this device moves to another branch. The DM ratchets were derived from the key
    /// that was there: one that outlived it would seal my next DM under a key no one on the new
    /// branch holds, and never open a peer's. Drop them with the key they came from.
    fn set_tree_key(&mut self, author: &[u8; 32], mine: bool, epoch: u64, key: [u8; 32]) {
        if mine {
            if self.my_epoch_keys.insert(epoch, key).is_some_and(|old| old != key) {
                self.mls_ratchet.send.remove(&epoch);
            }
        } else {
            let slot = (hex(author), epoch);
            if self.peer_epoch_keys.insert(slot.clone(), key).is_some_and(|old| old != key) {
                self.mls_ratchet.recv.remove(&slot);
            }
        }
    }
    /// The epoch key to open an event authored by `author_hex` at `epoch` — mine or a stored peer's.
    fn key_for(&self, me_hex: &str, author_hex: &str, epoch: u64) -> Option<[u8; 32]> {
        if author_hex == me_hex {
            self.my_epoch_keys.get(&epoch).copied()
        } else {
            self.peer_epoch_keys.get(&(author_hex.to_string(), epoch)).copied()
        }
    }
    /// LOSING keys retained for the slot (see the alt maps on [`Circle`]): tried in order when the
    /// primary fails to open a non-ratcheted envelope — content sealed pre-convergence stays readable.
    fn alt_keys_for(&self, me_hex: &str, author_hex: &str, epoch: u64) -> Vec<[u8; 32]> {
        if author_hex == me_hex {
            self.my_epoch_keys_alt.get(&epoch).cloned().unwrap_or_default()
        } else {
            self.peer_epoch_keys_alt.get(&(author_hex.to_string(), epoch)).cloned().unwrap_or_default()
        }
    }
}

/// Losers kept per epoch slot. Two devices per account is the norm, three the realistic ceiling —
/// beyond that the weekly rotation + re-seal backstop recovers anything sealed under a dropped key.
const ALT_KEYS_PER_SLOT: usize = 4;

/// Deterministically converge an epoch-key slot on a new candidate: the numerically-larger key wins
/// the primary (every device applies the same rule, so all replicas agree without coordination); the
/// loser is retained in `alts` (bounded) so envelopes sealed under it still open. Returns whether
/// this candidate taught us anything new (primary changed, or a previously-unknown loser was kept) —
/// re-applying a known key is a reported no-op, which is what makes mailbox re-offers convergent
/// instead of an infinite "state changed" loop.
fn converge_epoch_key(primary: &mut Option<[u8; 32]>, alts: &mut Vec<[u8; 32]>, candidate: [u8; 32]) -> bool {
    match *primary {
        None => {
            *primary = Some(candidate);
            true
        }
        Some(cur) if cur == candidate => false,
        Some(cur) => {
            let (winner, loser) = if candidate > cur { (candidate, cur) } else { (cur, candidate) };
            let mut changed = false;
            if winner != cur {
                *primary = Some(winner);
                changed = true;
            }
            if !alts.contains(&loser) {
                if alts.len() >= ALT_KEYS_PER_SLOT {
                    alts.remove(0);
                }
                alts.push(loser);
                changed = true;
            }
            changed
        }
    }
}

struct NetState {
    /// My ACCOUNT public bundle — ALWAYS present: authorship id, my node id, the contact id friends pin,
    /// the roster verification anchor, and every `hex(...)` display site. Seed-drop S4 split the old
    /// `me: Identity` into this always-present public half plus [`Self::me_secret`], so every account
    /// *private-key* use became a compile-checked decision (see `me_secret_or`).
    me_pub: HavenId,
    /// My ACCOUNT signing identity: `Some` on a primary/legacy device (holds the master seed), `None` on a
    /// SEEDLESS device (seed-drop S4 — enrolled with a device key + credential + granted self-sync key, but
    /// NEVER the account seed). A seedless device therefore cannot sign a roster, mint a profile card, or
    /// author under the account key — every such site branches on this `Option`, which is the whole point of
    /// the refactor (a missed guard is a compile error, not a runtime forgery).
    me_secret: Option<Arc<Identity>>,
    /// The primary-signed roster WIRE bytes (tagged `TAG_DEVICE_ROSTER`, incl. the SeedDropCapability
    /// trailer) that a SEEDLESS device holds for its OWN account (A3). A seedless device cannot re-mint this
    /// (no account key), so it persists + rebroadcasts these exact bytes VERBATIM — re-encoding would strip
    /// the primary-signed trailer and stall the circle's capability convergence (§7). `None` on a primary
    /// (which signs its roster fresh at each emit) and until the grant/sync delivers my roster.
    seedless_roster_wire: Option<Vec<u8>>,
    /// My signed profile "business card" — cached so a SEEDLESS device (which cannot sign one, D8) can
    /// rebroadcast the primary's card verbatim, and so a primary re-serves the same bytes across launches.
    /// The primary mints + caches it in `my_signed_profile`; a seedless device receives the primary's card
    /// via self-sync / full-state push and installs it with `set_cached_profile`. `None` until first set.
    cached_profile: Option<Vec<u8>>,
    /// Parts of the saved state this build could not read (see [`UnreadState`]), carried along unchanged.
    unread: Vec<UnreadState>,
    /// This DEVICE's identity (Option 1). `None` until the app calls `use_device_identity` (then every
    /// device on the account has a distinct transport id and opens content sealed to its own bundle, so a
    /// revoked device is cut off cryptographically). Content is dual-opened: device key first, then `me`.
    device: Option<Arc<Identity>>,
    circles: Vec<Circle>,
    /// Verified multi-device rosters keyed by account node id — MINE (so my own linked devices receive
    /// content) and each contact's (so I seal to their devices, never a revoked one). Empty for any
    /// account whose devices I haven't learned yet → that member falls back to its account key, so
    /// pre-multidevice peers keep working. See `recipients_with_devices`.
    device_lists: std::collections::HashMap<[u8; 32], ContactDevices>,
    /// Version ties on CONTACTS' rosters (PROTOCOL-SPEC §17, finding F5) — see [`RosterTie`]. Empty
    /// unless two verified rosters of one account carried the same version and different contents.
    roster_ties: std::collections::HashMap<[u8; 32], RosterTie>,
    /// Accounts we have AFFIRMATIVELY verified as seed-drop-capable (their signed `seedDrop` marker
    /// checked out), keyed by account node id (D16 Phase 2 / S0). **Monotonic — insert only, never
    /// remove**: a missing entry means "unknown, treat as legacy," never "downgraded" (absence is never
    /// information). Populated as signed rosters/profiles arrive; consulted by the dual-seal GATE, which is
    /// OFF this release, so nothing here changes what a circle seals to yet. Not persisted — it rebuilds
    /// as rosters/profiles re-sync.
    seed_drop_capable: std::collections::HashSet<[u8; 32]>,
    /// Accounts we have AFFIRMATIVELY verified as MLS(TreeKEM)-capable — their signed profile carried
    /// `ml >= 1` (TreeKEM M0, docs/TREEKEM-DESIGN.md §7.1) — keyed by account node id. **Monotonic —
    /// insert only, never remove**: a missing entry means "unknown, treat as legacy," never
    /// "downgraded" (absence is never information). Carried in the signed PROFILE only, never the
    /// roster trailer (see `MLS_VERSION`). Consulted by nothing in production yet
    /// (`circle_fully_mls_capable` ships OFF); populated so the fleet's capability picture is already
    /// converged when a later release flips the gate. Not persisted — rebuilds as profiles re-sync.
    mls_capable: std::collections::HashSet<[u8; 32]>,
    /// Accounts whose verified profile carried `ml >= 2` (version 2 of the tree, `keying_v2.rs`).
    /// Same rules as `mls_capable`: monotonic, learned-never-inferred, not persisted. ACCOUNT-level,
    /// so it only gates whether this device publishes a key package for a circle; whether a v2
    /// genesis can be built is decided per DEVICE, by holding a key package from each one.
    mls2_capable: std::collections::HashSet<[u8; 32]>,
    /// Accounts we have AFFIRMATIVELY verified as able to READ the compact envelope container —
    /// their signed profile carried `cw >= 1` (docs/SATELLITE-DESIGN.md §6). Keyed by account node
    /// id. **Monotonic — insert only, never remove**: a missing entry means "unknown, treat as
    /// legacy," never "downgraded." Unlike `seed_drop_capable` / `mls_capable`, this one is LIVE:
    /// `circle_fully_compact_wire_capable` consults it on every send, and a single unknown member
    /// keeps that circle on JSON. Not persisted — it rebuilds as profiles re-sync, and rebuilding
    /// empty is the safe direction (we fall back to the container everyone can read).
    compact_wire_capable: std::collections::HashSet<[u8; 32]>,
    /// Viewer preference: keep MY OWN posts in the feed even when viewer auto-delete would age them
    /// out for others (my personal archive). Read by `feed`; set via `set_keep_own_posts`. Not
    /// persisted here — the app owns the toggle and re-applies it on launch.
    keep_own_posts: bool,
    /// Posts of mine that friends must not be sent yet (`set_held_events`): the app is still
    /// getting their video somewhere those friends can play it. Not persisted: the app owns the
    /// list and re-applies it on launch.
    held_events: std::collections::HashSet<String>,
    /// Seed-drop RETIREMENT master switch (D16 Phase 2 / S5). When true, a circle whose every member is
    /// affirmatively seed-drop-capable (`circle_fully_seed_drop_capable`) stops sealing to the bare
    /// per-member ACCOUNT key and seals ONLY to authorized device bundles — so a revoked device is cut off
    /// even from a member who still holds the account seed. Defaults **false**: the sealing set is then
    /// byte-identical to today's dual-seal, keeping the wiring strictly additive. Flipped on (per staged
    /// beta, after a dual-seal soak) via `set_seed_drop_retire`; a mixed-version circle with a single
    /// non-capable member never drops the account key regardless (all-present-positive gate). Not persisted
    /// — the app re-applies it on launch, same as `keep_own_posts`.
    retire_account_key: bool,
    /// TreeKEM M2 SHADOW state, per circle id (`docs/TREEKEM-DESIGN.md` §9 row M2). For a circle
    /// where `circle_fully_mls_capable` holds, the elected creator builds a ratchet tree from the
    /// SAME roster/membership the sender-keys epoch runs on, and every device derives the tree's
    /// epoch secret in PARALLEL. It is **never consumed for content keys** (that flip is M3) — it
    /// exists only to be COMPARED via `mls_shadow_status` telemetry (the soak signal). Empty for a
    /// non-capable circle (shadow doesn't run). Not persisted: it rebuilds from the commit + welcome
    /// re-emitted in every bundle, exactly like `mls_capable`/`seed_drop_capable` rebuild from sync.
    shadow_trees: std::collections::HashMap<String, ShadowTree>,
    /// Version 2 of the tree, per circle id (`keying_v2.rs`, docs/formal/STAGE3-V2-TREE.md). Lives
    /// BESIDE the v1 tree above while a circle migrates: the v1 tree keeps keying content until the
    /// v2 tree is all-joined, and only then is the v1 entry removed (wiped). Persisted.
    v2_trees: std::collections::HashMap<String, ShadowTree>,
    /// MLS M3 KEYING master switch (docs/TREEKEM-DESIGN.md §4.5/§7.2). Mirrors `retire_account_key`
    /// EXACTLY: default **false**, NOT persisted, the app re-applies it on launch. When false the tree
    /// runs in M2 shadow only and content is byte-identical to today (the no-regression proof). When
    /// true, a circle that is fully-MLS-capable AND all-joined (§7.2) draws its content epoch key from
    /// the tree (§4.5) and STOPS emitting the legacy KeyCommit; a circle that isn't all-joined stays
    /// dual-stack, and one a legacy device (re)joins PARKS back to KeyCommit within one bundle (§7.3).
    /// Ships DARK so this lands like seed-drop retirement; flipped ON per staged cohort after soak.
    mls_keying: bool,
    /// MLS M6 (§6.5): circle ids the app has marked as the DM / LIVE lane — the ONLY lane the
    /// per-message ratchet engages on (feed circles stay epoch-keyed, per the task scope). Session
    /// state, NOT persisted: the app re-marks its DM circles on launch, mirroring `mls_keying` /
    /// `retire_account_key`. Consulted ONLY inside the `mls_keying`-ON author path, so with the
    /// master switch OFF this set is never read and content is byte-identical to today.
    live_lane_circles: std::collections::HashSet<String>,
    /// Content keys of single blobs, by [`sealed_blob_id`]: handed to THIS device by my account for
    /// media older than any circle key it can be given (DECISIONS D27). Each opens one blob.
    item_keys: HashMap<[u8; 32], [u8; 32]>,
}

impl NetState {
    /// My account public bundle — always present (authorship id, contact id, roster verification anchor).
    /// The `st.me.public()` sites collapse to `st.me()`; sites needing an owned bundle use `st.me().clone()`.
    fn me(&self) -> &HavenId {
        &self.me_pub
    }

    /// The identity that signs outgoing content when the account key is available — the ACCOUNT key on a
    /// primary/legacy device, the DEVICE key on a seedless one (which holds no account key). Preferring the
    /// account key when present keeps a seeded device's output byte-identical AND readable by pre-S4 peers;
    /// a seedless device has only its device key, so account-attributed artifacts it signs need the S4.4/S4.5
    /// receive-side device→account acceptance to be openable (a documented, bounded follow-on).
    fn account_or_device_signer(&self) -> &Identity {
        self.me_secret
            .as_ref()
            .or(self.device.as_ref())
            .expect("a seedless device always holds its device identity")
    }

    /// My own roster wire to broadcast. A primary re-signs it fresh (minting the capability trailer live);
    /// a SEEDLESS device (no account key) rebroadcasts the primary-signed wire it was granted, VERBATIM, so
    /// the trailer survives (§7 capability fidelity). `None` until I hold my roster.
    /// The state half of [`Self::own_roster_wire`] — see [`OwnRosterPlan`].
    fn own_roster_plan(&self) -> Option<OwnRosterPlan> {
        match &self.me_secret {
            Some(me) => self
                .device_lists
                .get(&self.me_pub.node_id_bytes())
                .map(|cd| OwnRosterPlan::Sign { encoded: encode_roster(&self.me_pub, cd), account_seed: me.secret_seed() }),
            None => self.seedless_roster_wire.clone().map(OwnRosterPlan::Verbatim),
        }
    }

    fn own_roster_wire(&self) -> Option<Vec<u8>> {
        match &self.me_secret {
            Some(me) => {
                let me_pub = self.me_pub.clone();
                self.device_lists
                    .get(&me_pub.node_id_bytes())
                    .map(|cd| my_roster_wire(me, &me_pub, cd))
            }
            None => self.seedless_roster_wire.clone(),
        }
    }
}

const DEFAULT_CIRCLE: &str = "default";

/// The event id a kind points at (a comment/reaction/edit/unsend/sensitive-flag target), if any.
fn event_target(kind: &EventKind) -> Option<&str> {
    match kind {
        EventKind::Comment { target, .. }
        | EventKind::Reaction { target, .. }
        | EventKind::Unreact { target, .. }
        | EventKind::Edit { target, .. }
        | EventKind::Unsend { target }
        | EventKind::SensitiveFlag { target }
        | EventKind::Report { target, .. }
        | EventKind::Vote { target, .. } => Some(target.as_str()),
        EventKind::Post { .. } | EventKind::Message { .. } | EventKind::Poll { .. }
        | EventKind::EmojiAdd { .. } | EventKind::EmojiRemove { .. } => None,
    }
}

/// Remove a member from a circle **completely** — their membership, every event they authored,
/// and (transitively) every event that targets one of those: other members' comments, reactions,
/// edits, and flags on the removed member's now-gone posts. Without the transitive sweep those
/// orphans linger in the log, so the circle is left in a fragmented state at the time of removal.
///
/// The `seen` dedup set is intentionally left intact: a still-present member could re-deliver one
/// of these orphan events, and keeping its id in `seen` makes `receive` drop it instead of
/// resurrecting the fragment.
fn purge_member_from_circle(c: &mut Circle, node_hex: &str) {
    let removed_id = c.members.iter().find(|m| hex(&m.node_id_bytes()) == node_hex).cloned();
    let was_member = removed_id.is_some();
    c.members.retain(|m| hex(&m.node_id_bytes()) != node_hex);
    // Tombstone the removal so a later state merge can't silently re-grow them (multi-device sync).
    if let Some(id) = removed_id {
        if !c.removed_members.iter().any(|m| m.node_id_bytes() == id.node_id_bytes()) {
            c.removed_members.push(id);
        }
    }
    // Removing a member advances the circle to a fresh epoch whose key is sealed (in the next key
    // commit) only to the REMAINING members — so the removed node can never open content posted
    // afterward. This is the cryptographic revocation the audit required.
    if was_member {
        c.rotate_epoch();
    }
    let mut doomed: HashSet<String> = c
        .events
        .iter()
        .filter(|e| e.author == node_hex)
        .map(|e| e.id.clone())
        .collect();
    if doomed.is_empty() {
        return;
    }
    // Fixpoint: keep dooming events that point at an already-doomed event (a reaction on a comment
    // on their post, etc.) until nothing new is caught.
    loop {
        let before = doomed.len();
        for e in &c.events {
            if !doomed.contains(&e.id) {
                if let Some(t) = event_target(&e.kind) {
                    if doomed.contains(t) {
                        doomed.insert(e.id.clone());
                    }
                }
            }
        }
        if doomed.len() == before {
            break;
        }
    }
    c.events.retain(|e| !doomed.contains(&e.id));
}

/// The media content-refs an event carries — what a purge must hand back for blob GC.
fn event_media_refs(kind: &EventKind) -> &[String] {
    match kind {
        EventKind::Post { media, .. }
        | EventKind::Comment { media, .. }
        | EventKind::Edit { media, .. } => media,
        _ => &[],
    }
}

/// REAL deletion behind auto-delete. `build_feed` only HIDES expired items; without this sweep
/// they sit in `Circle.events` forever and get re-sealed into every sync/backfill bundle —
/// "deleted" content that still ships to every peer breaks the feature's privacy promise.
///
/// Sender-set retention (`Post.retention_secs`) purges unconditionally: it's the author's promise
/// to the whole circle. `viewer_retention_secs` is the circle's configured auto-delete (the app
/// passes its per-circle setting, NOT an individual viewer's whim), and `keep_own_author` mirrors
/// the feed's keep-my-posts exemption so a personal archive isn't destroyed by the circle default.
/// The effective window is the shorter of the two — the same `is_expired` the feed hides with, so
/// purge and display can never disagree. Messages and Polls carry no sender retention and get no
/// keep-own exemption, exactly as in `build_feed` (DMs are Messages — circle retention cleans them
/// too). Events targeting a purged event (comments, reactions, edits, unsends, votes, flags…) go
/// transitively via the same fixpoint as [`purge_member_from_circle`], and — same reasoning as
/// there — the `seen` dedup set is left intact so a re-delivered purged event is dropped by
/// `receive`, not resurrected.
///
/// Returns the purged events' media content-refs so the caller can GC blobs (blob deletion itself
/// is outside the core). Persistence needs nothing extra: `export_state` serializes
/// `Circle.events` (see `PersistCircle`), so the next save simply writes the smaller log.
fn purge_expired_from_circle(
    c: &mut Circle,
    viewer_retention_secs: Option<u64>,
    keep_own_author: Option<&str>,
    now_ms: u64,
) -> Vec<String> {
    let mut doomed: HashSet<String> = c
        .events
        .iter()
        .filter(|e| match &e.kind {
            EventKind::Post { retention_secs, .. } => {
                let viewer = if keep_own_author == Some(e.author.as_str()) {
                    None
                } else {
                    viewer_retention_secs
                };
                is_expired(e.created_at, *retention_secs, viewer, now_ms)
            }
            EventKind::Message { .. } | EventKind::Poll { .. } => {
                is_expired(e.created_at, None, viewer_retention_secs, now_ms)
            }
            // Targeted kinds live and die with their target — the fixpoint below catches them.
            _ => false,
        })
        .map(|e| e.id.clone())
        .collect();
    if doomed.is_empty() {
        return vec![];
    }
    loop {
        let before = doomed.len();
        for e in &c.events {
            if !doomed.contains(&e.id) {
                if let Some(t) = event_target(&e.kind) {
                    if doomed.contains(t) {
                        doomed.insert(e.id.clone());
                    }
                }
            }
        }
        if doomed.len() == before {
            break;
        }
    }
    let mut refs: Vec<String> = c
        .events
        .iter()
        .filter(|e| doomed.contains(&e.id))
        .flat_map(|e| event_media_refs(&e.kind).iter().cloned())
        .collect();
    refs.sort();
    refs.dedup();
    c.events.retain(|e| !doomed.contains(&e.id));
    refs
}

// ═══════════════════════════════════════════════════════════════════════════════════════════
// TreeKEM M2 — SHADOW mode (docs/TREEKEM-DESIGN.md §4, §5, §7, §9 row M2).
//
// For a circle where `circle_fully_mls_capable` holds, an elected creator builds a ratchet tree
// over the SAME roster the sender-keys epoch runs on, and every device derives the tree's epoch
// secret IN PARALLEL. That secret is NEVER consumed for content keys — content still seals under
// today's sender-keys + epochs (M0/M1/seed-drop, untouched). The tree is compared against reality
// via `mls_shadow_status` telemetry; the keying flip is M3. Every function below is inert with
// respect to content: it stores/derives shadow state and returns `false` from `receive` (no
// content change), so zero existing behavior moves.
//
// Genesis shape (§4.1, simplified for shadow): the creator builds an add-only commit (empty tree
// → one Add per authorized device of every member, no UpdatePath ⇒ commit_secret = 0, RFC 9420
// §12.4) and Welcomes every device its epoch's `joiner_secret`. A receiver reconstructs the tree
// from the commit's Adds (verifying `tree_hash`) and derives the identical epoch secret from the
// delivered `joiner_secret` — `treekem::welcome_epoch_schedule`. No UpdatePath decryption is on
// the wiring path: path-based key agreement is proven exhaustively in the pure M1 tests; M2's job
// is the chain/fork/welcome/telemetry plumbing. Creator election is per §4.1 (lowest ACCOUNT id);
// when the lowest account has multiple devices they each create, which forks at genesis and
// resolves via §5.1 `select_chain` — a real, observable soak signal, not an error.
// ═══════════════════════════════════════════════════════════════════════════════════════════

/// One received (or self-authored) Welcome: the secrets a device needs to derive the epoch secret
/// of the commit it is keyed to. In M2/M3 this is a GENESIS Welcome (`tree_bytes` empty ⇒ the tree
/// is reconstructed from the genesis Adds). M4 adds SELF-CONTAINED entry (`docs/TREEKEM-DESIGN.md`
/// §4.2 mid-life Add, §5.5 sleeper re-entry): a mid-chain / re-entry Welcome carries `cth` (the
/// confirmed transcript hash at its epoch) and `tree_bytes` (the public tree as a content-addressed
/// blob) so a joiner enters at the LIVE epoch WITHOUT replaying the chain — never a genesis rebuild.
struct ShadowWelcome {
    epoch: u64,
    leaf_index: u32,
    /// The epoch's `joiner_secret` (§3.3) — with the public context this yields `epoch_secret`.
    joiner_secret: [u8; 32],
    /// This device's leaf secret (for participating in future path updates/removes).
    leaf_secret: [u8; 32],
    /// M4: the confirmed transcript hash at this Welcome's epoch. Empty-array for a genesis Welcome
    /// (reconstructed instead); set for a self-contained mid-chain / re-entry Welcome.
    cth: [u8; 32],
    /// M4: the serialized public tree at this epoch (a content-addressed blob, §4.6/design point 4).
    /// Empty for a genesis Welcome. Present ⇒ the joiner bootstraps epoch n directly from it (§5.5),
    /// so a sleeper past the mailbox TTL — which can no longer replay the pruned chain — still enters.
    tree_bytes: Vec<u8>,
}

/// A Welcome is `joiner_secret` + `leaf_secret` in the clear: when one is superseded by the
/// checkpoint (or simply dropped) both are zeroed, not left in freed memory.
impl Drop for ShadowWelcome {
    fn drop(&mut self) {
        treekem::wipe_secret(&mut self.joiner_secret);
        treekem::wipe_secret(&mut self.leaf_secret);
    }
}

/// The inputs of a commit THIS device authored (docs/formal/STAGE1-STORED-STATE.md (c)). A device
/// cannot apply its own commit — the path secrets are wrapped to everyone else — so a walk that
/// passes through one rebuilds it. The inputs used to be derived from the long-term device seed;
/// they are random now, so they are kept here until the checkpoint reaches the commit's epoch.
#[derive(Clone)]
struct OwnBuild {
    /// The tip the commit extends. Also the authoring guard: one own commit per tip.
    parent: [u8; 32],
    epoch: u64,
    new_leaf: [u8; 32],
    entropy: [u8; 32],
}

impl Drop for OwnBuild {
    fn drop(&mut self) {
        treekem::wipe_secret(&mut self.new_leaf);
        treekem::wipe_secret(&mut self.entropy);
    }
}

/// This device's keying state at one epoch of the chain it is on — a locally minted entry point
/// that `replay_walk` continues from exactly as it continues from a self-contained Welcome
/// (STAGE1-STORED-STATE.md (a)). Everything older than it has been wiped.
#[derive(Clone)]
struct KeyingCheckpoint {
    state: KeyingState,
    /// The epoch-1 commit the state descends from, recorded when the checkpoint was taken.
    genesis: Option<[u8; 32]>,
}

/// How deep a branch must be before the fork it grew from is final, and how many epoch states a
/// device keeps behind its tip (STAGE1-STORED-STATE.md (b)). The same window the content keys use.
const KEYING_FINAL_DEPTH: usize = treekem::PersistTree::KEEP_EPOCHS;

#[cfg(test)]
thread_local! {
    /// Tests only: author and persist keying state the way builds before stage 1 did (every secret
    /// derived from the device seed, Welcomes kept, the root persisted, no checkpoint), so the
    /// upgrade tests have a real pre-change device to load.
    static KEYING_LEGACY_MODE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

fn keying_legacy_mode() -> bool {
    #[cfg(test)]
    {
        KEYING_LEGACY_MODE.with(|f| f.get())
    }
    #[cfg(not(test))]
    {
        false
    }
}

/// Per-circle shadow ratchet-tree state. Holds the known genesis commit(s) — more than one is a
/// §5 fork — and the Welcomes this device holds. `mls_shadow_status` resolves the fork with
/// `select_chain` and derives the winner's epoch secret. PERSISTED with the circle state
/// ([`PersistShadow`]): with keying live the tree IS the circle's key schedule, and a creator that
/// relaunched without it built a SECOND genesis with fresh randomness, re-sealed every Welcome under
/// new mailbox keys, and could never re-learn its own earlier commits (their keys were already
/// marked seen) — its friends stayed on the old chain and the two sides stopped reading each other
/// (e2e `launch` kill → `multirelay`: 4 geneses in one circle, 83 re-Welcomes to one device).
struct ShadowTree {
    /// The TreeKEM group id = the circle id bytes.
    group_id: Vec<u8>,
    /// Known genesis commits by `commit_hash` → full signed bytes. Two+ = a fork at epoch 1.
    commits: std::collections::BTreeMap<[u8; 32], Vec<u8>>,
    /// Welcomes I hold, keyed by the genesis commit hash they belong to.
    my_welcomes: std::collections::BTreeMap<[u8; 32], ShadowWelcome>,
    /// The genesis commit I authored (as elected creator), so I don't re-create every bundle.
    my_genesis: Option<[u8; 32]>,
    /// Cached tagged wire bytes I re-emit each bundle. Byte-stable so the content-addressed
    /// mailbox doesn't accumulate a copy per backfill (Welcomes wrap via a random KEM, so they
    /// MUST be cached — the same reasoning as `Circle::cached_commit`).
    emit_cache: Vec<Vec<u8>>,
    /// MLS M3: device ids that have emitted a JOIN ack for a genesis they hold the Welcome to — the
    /// §7.2 all-joined gate. A device joins by broadcasting `TAG_MLS_JOIN` once it holds its Welcome;
    /// the creator auto-joins on build. `all-joined` = every device leaf in the CURRENT tree is here.
    /// This is the second all-present-positive gate on top of `circle_fully_mls_capable`, so a member
    /// who never fetched its Welcome can never strand the circle in the flipped state.
    joined: std::collections::HashSet<[u8; 32]>,
    /// Which genesis each joined device announced (JOIN ack `gh`). A device not on the winning
    /// genesis is on the losing branch of an election fork; the committer re-Welcomes it. Not persisted.
    joined_genesis: std::collections::HashMap<[u8; 32], [u8; 32]>,
    /// The seed-derived keying root builds before stage 1 kept (and persisted) here. Always `None`
    /// now outside the tests' pre-change mode: leaf secrets and the genesis init are random, and the
    /// root is recomputed from the seed only to rebuild commits authored before the change.
    my_secret_root: Option<[u8; 32]>,
    /// MLS M3: the sorted device-id leaf set my_genesis was built over. When the authorized device
    /// set GROWS (a straggler upgrades → §7.3 resume), this differs and the creator rebuilds genesis
    /// so the newcomer is Welcomed and the circle can re-flip. (A Remove SHRINKS the tree via a
    /// chained commit, not a rebuild, so the removed device stays cryptographically excluded.)
    genesis_devices: Vec<[u8; 32]>,
    /// (device, the divergent genesis it announced) pairs already re-Welcomed by the fork heal. A
    /// device re-sends its JOIN ack in every bundle, and each one re-recorded the divergent genesis,
    /// so a device that could not take the re-Welcome (it sits on a longer chain the committer
    /// lacks) got a FRESH one — a new random KEM, a new mailbox key — on every bundle, forever.
    /// Once per sighting now.
    rewelcomed: std::collections::HashSet<([u8; 32], [u8; 32])>,
    /// Memo for [`mls_replay`], keyed by a digest of EVERY input it reads (group id, the full
    /// commit set, every held Welcome, the device seed). A replay walks and re-verifies the whole
    /// chain — O(commits²) parses plus the tree crypto per epoch — and every bundle (each post's
    /// head export included) and every tree envelope received ran it two or three times under the
    /// engine lock, with inputs that had not changed since the last call. Exact-input keyed, so it
    /// can never serve a stale state: any new commit/Welcome changes the digest. At most two entries
    /// (the with-seed and without-seed callers). Lives and dies with this tree; never persisted.
    replay_memo: std::sync::Mutex<Vec<([u8; 32], ReplayOutcome)>>,
    /// Stage 1: where replay starts once the chain is deep enough (see [`KeyingCheckpoint`]).
    checkpoint: Option<KeyingCheckpoint>,
    /// Stage 1: the inputs of my own commits above the checkpoint, by commit hash.
    own_builds: std::collections::BTreeMap<[u8; 32], OwnBuild>,
    /// Stage 1: the leaf secret I assigned to each device I added (device id → secret, WRAPPED under
    /// a pad derived from my device seed — `keying_wrap_assigned_leaf`). The Welcome wire carries a
    /// device's leaf secret, so a committer has to be able to produce it again for a re-Welcome.
    /// Random now instead of `H(root, device)`; still recoverable by the committer (seed + this map)
    /// until devices make their own leaf keys (a later stage).
    assigned_leaves: std::collections::BTreeMap<[u8; 32], [u8; 32]>,
    /// Is this a version-2 tree (`NetState::v2_trees`)? Decides the genesis constants, and that
    /// nothing in its replay is ever derived from the device seed.
    is_v2: bool,
    /// What only a v2 tree holds: key packages, their secrets, join acks by entry commit.
    x: keying_v2::V2State,
}

/// What one replay produces: the live state; when the winning path is at least
/// [`KEYING_FINAL_DEPTH`] states long, the state the checkpoint may advance to, with its genesis;
/// and (v2 trees only) the commits the walk found VOID — public checks passed, the confirmation
/// MAC did not (`keying_v2::note_void`).
type ReplayOutcome = (Option<KeyingState>, Option<KeyingCheckpoint>, Vec<[u8; 32]>);

impl ShadowTree {
    fn new(group_id: Vec<u8>) -> Self {
        Self {
            group_id,
            commits: std::collections::BTreeMap::new(),
            my_welcomes: std::collections::BTreeMap::new(),
            my_genesis: None,
            emit_cache: Vec::new(),
            joined: std::collections::HashSet::new(),
            joined_genesis: std::collections::HashMap::new(),
            my_secret_root: None,
            genesis_devices: Vec::new(),
            rewelcomed: std::collections::HashSet::new(),
            replay_memo: std::sync::Mutex::new(Vec::new()),
            checkpoint: None,
            own_builds: std::collections::BTreeMap::new(),
            assigned_leaves: std::collections::BTreeMap::new(),
            is_v2: false,
            x: keying_v2::V2State::default(),
        }
    }

    /// An empty version-2 tree.
    fn new_v2(group_id: Vec<u8>) -> Self {
        Self { is_v2: true, ..Self::new(group_id) }
    }
}

/// The genesis parent hash / base transcript hash of THIS tree's version. A v2 tree uses its own
/// domain strings, so a v1 and a v2 chain can never be spliced.
fn keying_genesis_parent(shadow: &ShadowTree) -> [u8; 32] {
    if shadow.is_v2 {
        shadow_domain_hash(keying_v2::GENESIS_PARENT_DOMAIN, &shadow.group_id)
    } else {
        shadow_genesis_parent(&shadow.group_id)
    }
}

/// Deterministic per-group genesis constants (§5.1/§3.3): the genesis parent hash the first
/// commit chains to, the base transcript hash, and the base init secret. All must be identical on
/// every device, so each is a pure function of the group id alone.
fn shadow_domain_hash(domain: &[u8], gid: &[u8]) -> [u8; 32] {
    let mut h = blake3::Hasher::new();
    h.update(domain);
    h.update(gid);
    *h.finalize().as_bytes()
}
fn shadow_genesis_parent(gid: &[u8]) -> [u8; 32] {
    shadow_domain_hash(b"haven-mls-shadow-genesis-parent-v1", gid)
}
fn shadow_genesis_cth(gid: &[u8]) -> [u8; 32] {
    shadow_domain_hash(b"haven-mls-shadow-genesis-cth-v1", gid)
}
/// A committer's SECRET keying root, derived from its DEVICE secret seed (M3). Unlike the public
/// per-group genesis constants above, this is the secrecy anchor the removal re-key rests on: the
/// leaf secrets and genesis init the creator derives from it are UNKNOWABLE to a removed device,
/// even though the genesis commit itself is public. It stays DETERMINISTIC (a pure function of the
/// creator's device seed + group id), so the creator reproduces the same genesis across relaunches
/// (no self-fork); two different creator devices produce different roots ⇒ a §5.1 fork that resolves.
fn keying_secret_root(device_secret_seed: &[u8; 32], gid: &[u8]) -> [u8; 32] {
    let mut h = blake3::Hasher::new();
    h.update(b"haven-mls-keying-root-v1");
    h.update(device_secret_seed);
    h.update(gid);
    *h.finalize().as_bytes()
}
/// The SECRET leaf secret the committer assigns to `device_id` (derived from its secret root). Known
/// only to the committer (who generated it) and the device it is Welcomed to — so a removed device
/// cannot derive any OTHER remaining leaf's key and is excluded from the re-key path (§4.3).
fn keying_leaf_secret(secret_root: &[u8; 32], device_id: &[u8; 32]) -> [u8; 32] {
    let mut h = blake3::Hasher::new();
    h.update(b"haven-mls-keying-leaf-v1");
    h.update(secret_root);
    h.update(device_id);
    *h.finalize().as_bytes()
}
/// The SECRET genesis init secret (`init_secret_0`) the committer feeds `build_commit` — secret, so
/// the genesis `joiner_secret` is delivered ONLY via the Welcome and is NOT derivable from the public
/// commit (contrast the shadow's public constant). This is what makes epoch 2's one-way link real.
fn keying_base_init(secret_root: &[u8; 32]) -> [u8; 32] {
    let mut h = blake3::Hasher::new();
    h.update(b"haven-mls-keying-init-v1");
    h.update(secret_root);
    *h.finalize().as_bytes()
}
/// A committer's fresh leaf secret + encapsulation entropy for the UpdatePath it builds at `epoch`
/// (M3 removal re-key). Deterministic from its secret root + epoch so a REPLAY of its own commit
/// reproduces identical bytes (the rebuild-each-bundle model has no separate stored build state).
fn keying_update_material(secret_root: &[u8; 32], epoch: u64) -> ([u8; 32], [u8; 32]) {
    let mut h = blake3::Hasher::new();
    h.update(b"haven-mls-keying-upd-leaf-v1");
    h.update(secret_root);
    h.update(&epoch.to_le_bytes());
    let leaf = *h.finalize().as_bytes();
    let mut h = blake3::Hasher::new();
    h.update(b"haven-mls-keying-upd-ent-v1");
    h.update(secret_root);
    h.update(&epoch.to_le_bytes());
    (leaf, *h.finalize().as_bytes())
}

// ── Stage 1: random secrets (docs/formal/STAGE1-STORED-STATE.md) ───────────────────────────────
// The four derivations above made every committer secret a function of the long-term device seed.
// New material is random. The derivations stay ONLY as the fallback for what was authored before
// the change: an own commit with no stored build record, and a leaf assigned as `H(root, device)`.

/// 32 bytes from the OS RNG.
fn keying_random_secret() -> [u8; 32] {
    haven_p2p::groupkey::new_epoch_key()
}

/// The fresh leaf secret + encapsulation entropy for a commit I am about to author at `epoch`.
fn keying_new_update_material(seed: &[u8; 32], gid: &[u8], epoch: u64) -> ([u8; 32], [u8; 32]) {
    if keying_legacy_mode() {
        return keying_update_material(&keying_secret_root(seed, gid), epoch);
    }
    (keying_random_secret(), keying_random_secret())
}

/// Wrap (or unwrap — it is an XOR pad) a leaf secret I assigned to `device_id` for storage in
/// `assigned_leaves`. The pad is a function of my device seed, so the stored map alone does not
/// give a member's leaf secret (a stolen state blob does not open my later commits' path secrets),
/// and — the leaf secret being random — neither does the seed alone. It takes both. One pad per
/// (seed, group, device) and one leaf secret per device (`keying_new_leaf_secret` never reassigns),
/// so a pad is never reused over two values.
fn keying_wrap_assigned_leaf(seed: &[u8; 32], gid: &[u8], device_id: &[u8; 32], leaf: &[u8; 32]) -> [u8; 32] {
    let mut h = blake3::Hasher::new();
    h.update(b"haven-mls-assigned-leaf-wrap-v1");
    h.update(seed);
    h.update(&(gid.len() as u64).to_le_bytes());
    h.update(gid);
    h.update(device_id);
    let mut out = *h.finalize().as_bytes();
    for (o, l) in out.iter_mut().zip(leaf.iter()) {
        *o ^= l;
    }
    out
}

/// The leaf secret to assign to `device_id` in a commit I am about to author: the one I already
/// assigned it if any (a device keeps one leaf secret across my commits, as before), else random.
fn keying_new_leaf_secret(shadow: Option<&ShadowTree>, seed: &[u8; 32], gid: &[u8], device_id: &[u8; 32]) -> [u8; 32] {
    if keying_legacy_mode() {
        return keying_leaf_secret(&keying_secret_root(seed, gid), device_id);
    }
    shadow
        .and_then(|s| s.assigned_leaves.get(device_id))
        .map(|wrapped| keying_wrap_assigned_leaf(seed, gid, device_id, wrapped))
        .unwrap_or_else(keying_random_secret)
}

/// Every leaf secret I may have assigned `device_id`: the stored one, then the seed-derived one a
/// build before stage 1 would have used. A re-Welcome takes whichever matches the tree's leaf key.
fn keying_known_leaf_secrets(shadow: &ShadowTree, seed: &[u8; 32], gid: &[u8], device_id: &[u8; 32]) -> Vec<[u8; 32]> {
    let mut out = Vec::with_capacity(2);
    if let Some(wrapped) = shadow.assigned_leaves.get(device_id) {
        out.push(keying_wrap_assigned_leaf(seed, gid, device_id, wrapped));
    }
    out.push(keying_leaf_secret(&keying_secret_root(seed, gid), device_id));
    out
}

/// The genesis init secret for a genesis I am about to build.
fn keying_new_base_init(seed: &[u8; 32], gid: &[u8]) -> [u8; 32] {
    if keying_legacy_mode() {
        return keying_base_init(&keying_secret_root(seed, gid));
    }
    keying_random_secret()
}

/// Have I already authored a commit on `tip` that I still hold the inputs of? Seed derivation made
/// re-authoring harmless (same inputs, same commit, "already authored"); with random inputs a
/// replay that could not move past my own commit would mint a new sibling on every bundle.
///
/// It also refuses when the tip already has a child authored from MY OWN leaf that I hold no build
/// record for — a committer restored from an older blob, or killed between sending a commit and
/// saving it. The walk cannot pass that commit (it cannot be rebuilt), and without this the next
/// due commit would be a competing sibling on the same tip, forking every device that took the
/// first one.
fn keying_already_authored_on(shadow: &ShadowTree, cur: &KeyingState) -> bool {
    let tip = &cur.tip_hash;
    if shadow.own_builds.values().any(|b| b.parent == *tip) {
        return true;
    }
    let Some(mp) = cur.my_private.as_ref() else { return false };
    let mine = cur.tree.leaf(mp.leaf_index).and_then(|l| leaf_credential_ids(&l.device_credential)).map(|(d, _)| d);
    shadow.commits.values().any(|b| {
        treekem::Commit::from_bytes(b).is_ok_and(|c| {
            c.epoch == cur.epoch + 1
                && c.parent_commit_hash == *tip
                && c.sender_leaf == mp.leaf_index
                && c.update_path.as_ref().and_then(|up| leaf_credential_ids(&up.leaf_node.device_credential)).map(|(d, _)| d)
                    == mine
        })
    })
}

/// Zero a builder's own copies of a commit's fresh leaf secret + entropy once they are recorded.
/// (The arrays are `Copy`; this takes the caller's bindings by value and wipes that storage — the
/// optimizer may keep others, so it narrows the window rather than closing it.)
fn keying_wipe_material(mut new_leaf: [u8; 32], mut entropy: [u8; 32]) {
    treekem::wipe_secret(&mut new_leaf);
    treekem::wipe_secret(&mut entropy);
}

/// Record the inputs of the commit I just authored, so a later walk can rebuild it.
fn keying_record_own_build(shadow: &mut ShadowTree, hash: [u8; 32], parent: [u8; 32], epoch: u64, new_leaf: [u8; 32], entropy: [u8; 32]) {
    if keying_legacy_mode() {
        return; // a pre-change build stored nothing: it re-derived from the seed
    }
    shadow.own_builds.insert(hash, OwnBuild { parent, epoch, new_leaf, entropy });
}

/// The account members whose devices populate the shadow tree (me + circle members).
fn circle_mls_accounts(st: &NetState, idx: usize) -> Vec<HavenId> {
    let mut accounts = vec![st.me().clone()];
    accounts.extend(st.circles[idx].members.iter().cloned());
    accounts
}

/// Does the all-present-positive MLS gate hold for this circle? (§7.2.) Composes seed-drop
/// capability (nested) with `ml`-capability + a known roster for every member.
/// Should this circle's outbound envelopes use the COMPACT container?
///
/// Only when every member has affirmatively advertised `cw` (docs/SATELLITE-DESIGN.md §6). One
/// unknown member — a contact still on an older build, or one whose profile has not reached us yet —
/// keeps the whole circle on JSON, because a client that cannot parse the container loses the
/// message outright and there is no renegotiation once the bytes are in the mailbox.
///
/// Note this also moves the circle's mailbox keys, which are `SHA256` over the envelope's exact wire
/// bytes. That is safe precisely BECAUSE the flip is all-or-nothing per circle: the author computes
/// the key from the bytes it uploads and seals that key into the push hint, so author and reader
/// agree, and event-id dedupe (`seen`) absorbs the one-time re-upload of anything re-sealed across
/// the boundary.
fn circle_is_compact_wire_capable(st: &NetState, idx: usize) -> bool {
    let accounts: Vec<HavenId> = st.circles[idx].members.clone();
    circle_fully_compact_wire_capable(&accounts, &st.compact_wire_capable)
}

fn circle_is_mls_capable(st: &NetState, idx: usize) -> bool {
    let accounts = circle_mls_accounts(st, idx);
    circle_fully_mls_capable(&accounts, &st.device_lists, &st.seed_drop_capable, &st.mls_capable)
}

/// Every authorized device (bundle + credential) of every member, deterministically ordered by
/// device node id — the tree's leaf set. Ordering is identical on all devices, so the leaf
/// indices agree.
fn shadow_device_leaves(st: &NetState, idx: usize) -> Vec<(HavenId, DeviceCredential)> {
    let accounts = circle_mls_accounts(st, idx);
    let mut out: Vec<(HavenId, DeviceCredential)> = Vec::new();
    let mut seen: HashSet<[u8; 32]> = HashSet::new();
    // A web device is a leaf only where the circle allows web devices (asked once, and only if a
    // web device is actually among them).
    let mut allow_web: Option<bool> = None;
    for a in &accounts {
        if let Some(cd) = st.device_lists.get(&a.node_id_bytes()) {
            for c in &cd.credentials {
                if !cd.list.is_authorized(&c.device_id()) {
                    continue;
                }
                if c.is_web() && !*allow_web.get_or_insert_with(|| circle_allows_web(st, idx)) {
                    continue;
                }
                if seen.insert(c.device_id()) {
                    out.push((c.device.clone(), c.clone()));
                }
            }
        }
    }
    out.sort_by(|a, b| a.0.node_id_bytes().cmp(&b.0.node_id_bytes()));
    out
}

/// Am I the elected genesis creator for this circle? Per §4.1: the member with the
/// lexicographically-smallest ACCOUNT id creates. (A member with multiple devices under the
/// lowest account has each device create; the resulting genesis fork resolves via §5.1.)
fn am_shadow_creator(st: &NetState, idx: usize) -> bool {
    let my_acct = st.me().node_id_bytes();
    circle_mls_accounts(st, idx)
        .iter()
        .map(|a| a.node_id_bytes())
        .min()
        == Some(my_acct)
}

/// Encode a Welcome's secret payload (delivered sealed to a joiner's device bundle):
/// `commit_hash(32) ‖ epoch(8) ‖ leaf_index(4) ‖ joiner_secret(32) ‖ leaf_secret(32) ‖ cth(32)
/// ‖ u32 tree_len ‖ tree_bytes` (M4 appended `cth` + the content-addressed tree blob).
fn encode_shadow_welcome(commit_hash: &[u8; 32], w: &ShadowWelcome) -> Vec<u8> {
    let mut v = Vec::with_capacity(32 + 8 + 4 + 32 + 32 + 32 + 4 + w.tree_bytes.len());
    v.extend_from_slice(commit_hash);
    v.extend_from_slice(&w.epoch.to_le_bytes());
    v.extend_from_slice(&w.leaf_index.to_le_bytes());
    v.extend_from_slice(&w.joiner_secret);
    v.extend_from_slice(&w.leaf_secret);
    v.extend_from_slice(&w.cth);
    v.extend_from_slice(&(w.tree_bytes.len() as u32).to_le_bytes());
    v.extend_from_slice(&w.tree_bytes);
    v
}
fn decode_shadow_welcome(b: &[u8]) -> Option<([u8; 32], ShadowWelcome)> {
    // Fixed head + a length-prefixed tree blob; exact-consumption (no trailing bytes) so a
    // tampered/truncated payload fails closed rather than decoding into a plausible Welcome.
    const HEAD: usize = 32 + 8 + 4 + 32 + 32 + 32 + 4;
    if b.len() < HEAD {
        return None;
    }
    let commit_hash: [u8; 32] = b[0..32].try_into().ok()?;
    let epoch = u64::from_le_bytes(b[32..40].try_into().ok()?);
    let leaf_index = u32::from_le_bytes(b[40..44].try_into().ok()?);
    let joiner_secret: [u8; 32] = b[44..76].try_into().ok()?;
    let leaf_secret: [u8; 32] = b[76..108].try_into().ok()?;
    let cth: [u8; 32] = b[108..140].try_into().ok()?;
    let tree_len = u32::from_le_bytes(b[140..144].try_into().ok()?) as usize;
    if b.len() != HEAD + tree_len {
        return None;
    }
    let tree_bytes = b[HEAD..].to_vec();
    Some((commit_hash, ShadowWelcome { epoch, leaf_index, joiner_secret, leaf_secret, cth, tree_bytes }))
}

/// Resolve a shadow commit/welcome signer's device/account hex to its verifying bundle — the
/// same three-case resolution `receive_key_commit` uses (my account, a member account, or an
/// authorized device of a member/mine).
fn resolve_shadow_sender_ref<'a>(st: &'a NetState, idx: usize, sender_hex: &str) -> Option<&'a HavenId> {
    let me_hex = hex(&st.me().node_id_bytes());
    if sender_hex == me_hex {
        return Some(st.me());
    }
    if let Some(m) = st.circles[idx].members.iter().find(|m| hex(&m.node_id_bytes()) == sender_hex) {
        return Some(m);
    }
    authorized_device_and_account_ref(st, idx, sender_hex).map(|(bundle, _)| bundle)
}

/// Build (once) the elected creator's genesis commit + a Welcome for every device, and cache the
/// tagged wire bytes for idempotent re-emission. SHADOW — the derived epoch secret is stored for
/// telemetry only, never consumed for content. No-op if a genesis is already cached.
fn build_shadow_genesis(st: &mut NetState, idx: usize) {
    let circle_id = st.circles[idx].id.clone();
    let gid = circle_id.as_bytes().to_vec();
    let devices = shadow_device_leaves(st, idx);
    if devices.len() < 2 {
        return; // a 1-leaf shadow group carries no signal; wait for the roster to fill in
    }
    let device_ids: Vec<[u8; 32]> = devices.iter().map(|(b, _)| b.node_id_bytes()).collect();
    // Idempotent. With KEYING ON (M4), build the genesis ONCE: when the authorized device set later
    // GROWS we no longer rebuild a superseding genesis (which reset the epoch and re-Welcomed the whole
    // fleet) — `mls_grow_tree` chains an Add+Welcome at the NEXT epoch instead, so a newcomer enters the
    // LIVE tree at the current epoch and existing members keep their epoch continuity (§4.2, §9 M4).
    // With keying OFF (M2 SHADOW), the superseding-genesis rebuild-on-growth is PRESERVED so OFF stays
    // byte-identical to pre-M4 (the switch-gated no-regression guarantee).
    if let Some(s) = st.shadow_trees.get(&circle_id) {
        if s.my_genesis.is_some() && (st.mls_keying || s.genesis_devices == device_ids) {
            return;
        }
    }
    // Own an Identity to sign with, so the immutable borrow of `st` ends before we mutate it.
    // Sign with THIS DEVICE's key (leaves are devices, §3.1): it scopes the genesis so two sibling
    // devices of one account produce DISTINCT commits (a real §5 fork that resolves), and it lets a
    // receiver resolve the creator device→account via the roster. Falls back to the account key only
    // on a seeded device that never adopted a device identity (an edge case; not a capable fleet).
    let signer = match &st.device {
        Some(d) => Identity::from_seed(&d.secret_seed()),
        None => Identity::from_seed(&st.account_or_device_signer().secret_seed()),
    };
    // Creator scope for leaf secrets + my own leaf: the signing device's id.
    let creator_id = signer.public().node_id_bytes();
    let my_device_id = Some(creator_id);
    // The leaf secrets and the genesis init are RANDOM (stage 1) — they used to be functions of my
    // device seed, which made every epoch of the circle recomputable from that one long-term key.
    let signer_seed = signer.secret_seed();

    // One Add per device, in the deterministic leaf order. leaf_index = position in the order.
    let mut adds: Vec<treekem::Proposal> = Vec::with_capacity(devices.len());
    let mut leaf_secrets: Vec<[u8; 32]> = Vec::with_capacity(devices.len());
    for (li, (bundle, cred)) in devices.iter().enumerate() {
        let ls = keying_new_leaf_secret(st.shadow_trees.get(&circle_id), &signer_seed, &gid, &bundle.node_id_bytes());
        leaf_secrets.push(ls);
        let kp = treekem::node_keypair_from_path_secret(&ls);
        let payload = treekem::leaf_binding_payload(&gid, &kp.kem_x, &kp.kem_pq);
        // SHADOW: the leaf binding is not DEVICE-signed (the creator generated these leaf
        // secrets; a device can't sign a key it doesn't hold). M2 does not verify it — that is a
        // later stage where each device publishes its own leaf. The account-signed
        // DeviceCredential still travels, so the leaf→account chain is present for the future.
        let leaf = treekem::LeafNode {
            leaf_kem_x: kp.kem_x,
            leaf_kem_pq: kp.kem_pq,
            device_credential: cred.to_bytes(),
            leaf_binding_sig: signer.sign(&payload),
        };
        adds.push(treekem::build_add_proposal(&gid, 0, li as u32, leaf, |m| signer.sign(m)));
    }
    // The creator's own leaf index (its device's position in the order). Fall back to 0 if this
    // build has no device identity (shouldn't happen for a capable circle).
    let creator_leaf = my_device_id
        .and_then(|d| devices.iter().position(|(b, _)| b.node_id_bytes() == d))
        .unwrap_or(0) as u32;

    let parent = shadow_genesis_parent(&gid);
    let base_cth = shadow_genesis_cth(&gid);
    let mut base_init = keying_new_base_init(&signer_seed, &gid);
    let built = treekem::build_commit(
        &treekem::RatchetTree { slots: vec![] },
        &gid,
        1,
        parent,
        &base_cth,
        &base_init,
        creator_leaf,
        adds,
        None, // add-only ⇒ commit_secret = 0
        |m| signer.sign(m),
        |m| signer.sign(m),
    );
    // Consumed: the genesis epoch is entered through the Welcome's `joiner_secret`, never through
    // this again, so it is not kept anywhere.
    treekem::wipe_secret(&mut base_init);
    let build = match built {
        Ok(b) => b,
        Err(_) => return,
    };
    let commit_bytes = build.commit.to_bytes();
    let commit_hash = treekem::commit_hash(&commit_bytes);
    let joiner_secret = build.schedule.joiner_secret;

    // Cache the tagged commit + a Welcome sealed to each device's bundle (except my own device,
    // whose Welcome I store directly so my status is converged without a round-trip). A GENESIS
    // Welcome carries no `tree_bytes` — every holder reconstructs the tree from the genesis Adds.
    let mut emit_cache: Vec<Vec<u8>> = vec![tagged(TAG_MLS_COMMIT, &commit_bytes)];
    let mut my_welcome: Option<ShadowWelcome> = None;
    for (li, (bundle, _)) in devices.iter().enumerate() {
        let w = ShadowWelcome {
            epoch: 1,
            leaf_index: li as u32,
            joiner_secret,
            leaf_secret: leaf_secrets[li],
            cth: build.confirmed_transcript_hash,
            tree_bytes: Vec::new(),
        };
        if my_device_id == Some(bundle.node_id_bytes()) {
            my_welcome = Some(w);
            continue; // stored directly below
        }
        let plaintext = encode_shadow_welcome(&commit_hash, &w);
        let group = Group::new("mls-welcome", vec![bundle.clone()]);
        if let Ok(env) = seal_bytes(&signer, &group, &plaintext) {
            emit_cache.push(tagged(TAG_MLS_WELCOME, &env.to_bytes()));
        }
    }

    // Commit shadow state (the signer borrow of `st` has ended).
    let shadow = st.shadow_trees.entry(circle_id).or_insert_with(|| ShadowTree::new(gid.clone()));
    shadow.group_id = gid;
    shadow.commits.insert(commit_hash, commit_bytes);
    shadow.my_genesis = Some(commit_hash);
    if keying_legacy_mode() {
        shadow.my_secret_root = Some(keying_secret_root(&signer_seed, &shadow.group_id));
    } else {
        // Not my own: I never re-Welcome myself, and my genesis leaf is replaced by my first Update.
        for (id, ls) in device_ids.iter().zip(leaf_secrets.iter()).filter(|(id, _)| **id != creator_id) {
            let wrapped = keying_wrap_assigned_leaf(&signer_seed, &shadow.group_id, id, ls);
            shadow.assigned_leaves.insert(*id, wrapped);
        }
    }
    shadow.genesis_devices = device_ids;
    // The creator auto-joins its own genesis (§7.2): it holds the Welcome by construction.
    shadow.joined.insert(creator_id);
    if let Some(w) = my_welcome {
        shadow.my_welcomes.insert(commit_hash, w);
    }
    shadow.emit_cache = emit_cache;
}

/// The tagged shadow wire bytes to append to a circle's sync bundle (§4.5 — alongside, never
/// replacing, today's key commit). Gated on `circle_fully_mls_capable`; empty otherwise, so a
/// non-capable circle emits nothing and behaves exactly as today.
fn shadow_emit_bundle(st: &mut NetState, idx: usize, full_bundle: bool) -> Vec<Vec<u8>> {
    if !circle_is_mls_capable(st, idx) {
        return vec![];
    }
    // A circle whose v2 tree took over emits no v1 tree wire and builds no v1 genesis; the v2
    // wires (empty unless the circle runs, or is building, a v2 tree) follow the v1 ones.
    let mut out = if keying_v2::v1_suppressed(st, idx) { Vec::new() } else { shadow_emit_bundle_v1(st, idx, full_bundle) };
    out.extend(keying_v2::emit_bundle(st, idx, full_bundle));
    out
}

/// The v1 tree's share of [`shadow_emit_bundle`].
fn shadow_emit_bundle_v1(st: &mut NetState, idx: usize, full_bundle: bool) -> Vec<Vec<u8>> {
    if am_shadow_creator(st, idx) {
        build_shadow_genesis(st, idx);
        // M4 roster automation: once a genesis exists, reconcile the LIVE tree with the roster —
        // chained Add for a newly-authorized device, authority-checked Remove for a revoked one.
        // Gated inside on `mls_am_committer`, so this is inert with the keying switch OFF (M2/M3).
        mls_sync_roster_to_tree(st, idx);
        // M5 PCS cadence (§6.4): on a FULL bundle only (the same chokepoint as `rotate_if_stale`),
        // if no roster change already re-keyed my leaf this bundle and the weekly window elapsed, the
        // committer authors a leaf Update so a past leaf compromise heals. Must land BEFORE the
        // `emit_cache` clone below so the new commit rides THIS bundle. Gated inside on the switch +
        // live-keying, so it is inert with keying OFF (byte-identical to M4).
        if full_bundle {
            mls_pcs_leaf_update(st, idx);
        }
    }
    let circle_id = st.circles[idx].id.clone();
    st.shadow_trees.get(&circle_id).map(|s| s.emit_cache.clone()).unwrap_or_default()
}

/// Ingest a shadow Commit (§5.2): store it under its hash so `mls_shadow_status` can resolve the
/// chain/fork. SHADOW — returns `false` (no content change) always. Ignored harmlessly for a
/// non-capable circle or malformed bytes (no panic, no state change) — the legacy-peer contract.
fn receive_mls_commit(st: &mut NetState, idx: usize, body: &[u8]) -> Result<bool, HavenError> {
    if !circle_is_mls_capable(st, idx) || keying_v2::v1_suppressed(st, idx) {
        return Ok(false); // shadow doesn't run here (or the v2 tree took over); ignore harmlessly
    }
    let Ok(commit) = treekem::Commit::from_bytes(body) else { return Ok(false) };
    let circle_id = st.circles[idx].id.clone();
    let gid = circle_id.as_bytes().to_vec();
    if commit.group_id != gid {
        return Ok(false);
    }
    let is_genesis = commit.epoch == 1 && commit.parent_commit_hash == shadow_genesis_parent(&gid);
    // Already stored (same bytes — the key is their hash) with its parent held: every path below then
    // answers `false` without retry and the store is a no-op, so the signature / credential / authority
    // checks cannot change anything. Tree wires ride every bundle, so this is the common case — and
    // those checks are hybrid-signature verifications under the engine lock.
    if st.shadow_trees.get(&circle_id).is_some_and(|s| {
        s.commits.contains_key(&treekem::commit_hash(body))
            && (is_genesis || s.commits.contains_key(&commit.parent_commit_hash))
    }) {
        return Ok(false);
    }
    if is_genesis {
        // AUDIT L1 — authenticate the genesis to the elected creator/admin. Selection is otherwise by
        // leaf-count (`keying_winning_genesis`) with NO signer check, so any mls-capable member could
        // inject a competing genesis. Require the genesis commit's hybrid signature to verify under an
        // authorized device (or the account key) of the ELECTED creator — the lowest-account member
        // that §4.1 elects to build — or of a current admin. An unauthenticated genesis is dropped and
        // never enters the shadow store, closing the door the all-joined gate only guarded.
        if !genesis_signer_authorized(st, idx, &commit) {
            return Ok(false);
        }
    } else {
        // A chained commit (M3 Remove, §4.3). It participates only if (a) it extends a commit we
        // already hold (a known parent — otherwise it is an orphan we can't place) AND (b) it is
        // AUTHORIZED: its committer must be the circle creator or a current admin, or the commit must
        // remove only the committer's own account (self-removal). A Remove from a non-admin is
        // REJECTED here by EVERY receiver — the authority guarantee — so it never enters the chain.
        let parent_known = st
            .shadow_trees
            .get(&circle_id)
            .map(|s| s.commits.contains_key(&commit.parent_commit_hash))
            .unwrap_or(false);
        if !parent_known {
            // ORPHAN: extends a commit we don't hold yet. The ONE commit outcome worth retrying —
            // its parent may be in flight. Everything else that returns false here is terminal
            // (wrong circle, unauthorized, not capable) or is a SUCCESSFUL store that reports false
            // by design, and parking those poisoned the retry buffer with entries that can never
            // change outcome: gate 3 measured ~20 permanent residents per leg, re-verified under
            // the engine lock on every poll.
            TREE_RETRYABLE.with(|f| f.set(true));
            return Ok(false);
        }
        if !mls_commit_authorized(st, idx, &commit) {
            return Ok(false);
        }
    }
    let h = treekem::commit_hash(body);
    let shadow = st.shadow_trees.entry(circle_id).or_insert_with(|| ShadowTree::new(gid));
    shadow.commits.entry(h).or_insert_with(|| body.to_vec());
    Ok(false)
}

/// Authorize a chained (non-genesis) commit (§4.3): resolve the committer device→account from its
/// UpdatePath leaf credential (verified against the account's pinned bundle + roster), verify the
/// commit's hybrid signature under that device bundle, then require the account to be a current admin
/// (creator or creator-delegated) — UNLESS the commit removes only its own account's leaves (leave).
/// Any failure (no path, forged credential, bad signature, non-admin) is `false` ⇒ the commit is
/// dropped by this receiver, exactly as a corrupt envelope is.
fn mls_commit_authorized(st: &NetState, idx: usize, commit: &treekem::Commit) -> bool {
    let Some(up) = &commit.update_path else { return false }; // a Remove always re-keys (carries a path)
    let Ok(cred) = DeviceCredential::from_bytes(&up.leaf_node.device_credential) else { return false };
    // The committer's account must be a member (or me) with a known, verifying bundle + roster.
    let acct = cred.account_id;
    let Some(acct_bundle) = mls_account_bundle(st, idx, &acct) else { return false };
    if cred.verify(&acct_bundle).is_err() {
        return false; // the device→account credential must chain to the pinned account key
    }
    let device_bundle = cred.device.clone();
    // The committing device must be currently authorized by that account's roster (not revoked).
    let authorized_device = st
        .device_lists
        .get(&acct)
        .map(|cd| cd.list.is_authorized(&device_bundle.node_id_bytes()))
        .unwrap_or(false);
    if !authorized_device {
        return false;
    }
    // The commit's hybrid signature must verify under the committing device's bundle.
    if device_bundle.verify(&treekem::commit_signing_bytes(commit), &commit.sig).is_err() {
        return false;
    }
    // Self-removal (leave) is always allowed: every removed leaf belongs to the committer's account.
    let removes: Vec<u32> = commit
        .proposals
        .iter()
        .filter_map(|p| match &p.body {
            treekem::ProposalBody::Remove { leaf_index } => Some(*leaf_index),
            _ => None,
        })
        .collect();
    // Otherwise the committer must be a current admin (creator or creator-delegated).
    match circle_admin_set(st, idx) {
        Some(admins) if admins.contains(&acct) => true,
        _ => {
            // Not an admin: only a self-removal is allowed. Resolve each removed leaf's account from
            // the reconstructed genesis tree; all must equal the committer's account.
            !removes.is_empty()
                && removes.iter().all(|li| {
                    committer_removes_own_leaf(st, idx, &commit.parent_commit_hash, *li, &acct)
                })
        }
    }
}

/// AUDIT L1 — is this GENESIS commit signed by the elected creator (or a current admin)?
///
/// The genesis commit (epoch 1, `parent = genesis_parent`) is add-only and carries no UpdatePath, so
/// `mls_commit_authorized`'s device→account resolution (which reads the UpdatePath leaf) does not apply.
/// Instead we authenticate the SIGNER directly: gather the verifying bundles of the elected creator
/// account (§4.1: the lowest-account member, the one that legitimately builds genesis) plus every
/// current admin, and require the commit's hybrid signature to verify under one of them — an authorized
/// device bundle of that account (the normal device-signed genesis) or the account key itself (the
/// seeded-no-device-identity fallback `build_shadow_genesis` uses). Any genesis signed by anyone else is
/// unauthenticated and rejected. Legitimate §5.1 forks (two sibling devices of the elected-creator
/// account each building) still pass — both sign under authorized devices of that account.
fn genesis_signer_authorized(st: &NetState, idx: usize, commit: &treekem::Commit) -> bool {
    // Elected creator = lowest ACCOUNT id among the circle's mls accounts (me + members), matching
    // `am_shadow_creator`. `None` only for an empty account set (never, since me is always present).
    let Some(elected) = circle_mls_accounts(st, idx).iter().map(|a| a.node_id_bytes()).min() else {
        return false;
    };
    // Candidate signer accounts: the elected creator plus any current admin (creator-delegated).
    let mut candidates: HashSet<[u8; 32]> = HashSet::new();
    candidates.insert(elected);
    if let Some(admins) = circle_admin_set(st, idx) {
        candidates.extend(admins);
    }
    let msg = treekem::commit_signing_bytes(commit);
    for acct in &candidates {
        // The account key itself (seeded fallback).
        if let Some(acct_bundle) = mls_account_bundle(st, idx, acct) {
            if acct_bundle.verify(&msg, &commit.sig).is_ok() {
                return true;
            }
        }
        // Any device the account currently authorizes (the normal device-signed genesis).
        if let Some(cd) = st.device_lists.get(acct) {
            for cred in &cd.credentials {
                if cd.list.is_authorized(&cred.device_id())
                    && cred.device.verify(&msg, &commit.sig).is_ok()
                {
                    return true;
                }
            }
        }
    }
    false
}

/// Whether removed leaf `li` (as located in the tree at `parent_hash`) belongs to `acct` — used to
/// permit self-removal by a non-admin. Reconstructs the tree by replaying the chain from genesis.
fn committer_removes_own_leaf(
    st: &NetState,
    idx: usize,
    parent_hash: &[u8; 32],
    li: u32,
    acct: &[u8; 32],
) -> bool {
    let circle_id = st.circles[idx].id.clone();
    let Some(shadow) = st.shadow_trees.get(&circle_id) else { return false };
    // A pure-receiver replay (no device seed) reconstructs the public tree up to the parent.
    let Some(state) = mls_replay(shadow, None) else { return false };
    // Walk is bounded to the current tip; if the parent is the current tip the tree matches.
    if state.tip_hash != *parent_hash {
        // Fall back to the genesis tree (the common case: first Remove chains off genesis).
        let Some((gh, gbytes)) = keying_winning_genesis(shadow) else { return false };
        if gh != *parent_hash {
            return false;
        }
        let Ok(gc) = treekem::Commit::from_bytes(&gbytes) else { return false };
        let mut leaves = Vec::new();
        for p in &gc.proposals {
            if let treekem::ProposalBody::Add { leaf_node } = &p.body {
                leaves.push(leaf_node.clone());
            }
        }
        let tree = treekem::RatchetTree::from_leaves(leaves);
        return tree
            .leaf(li)
            .and_then(|l| DeviceCredential::from_bytes(&l.device_credential).ok())
            .map(|c| c.account_id == *acct)
            .unwrap_or(false);
    }
    state
        .tree
        .leaf(li)
        .and_then(|l| DeviceCredential::from_bytes(&l.device_credential).ok())
        .map(|c| c.account_id == *acct)
        .unwrap_or(false)
}

/// Ingest a shadow Welcome (§4.2): open it with my device/account key and store the delivered
/// secrets under the genesis commit hash they belong to. SHADOW — returns `false` always;
/// unopenable (not addressed to me) or non-capable circles are ignored harmlessly.
fn receive_mls_welcome(st: &mut NetState, idx: usize, body: &[u8]) -> Result<bool, HavenError> {
    if !circle_is_mls_capable(st, idx) || keying_v2::v1_suppressed(st, idx) {
        return Ok(false);
    }
    let Ok(env) = SealedEnvelope::from_bytes(body) else { return Ok(false) };
    let sender_hex = env.sender_hex();
    let Some(sender) = resolve_shadow_sender_ref(st, idx, &sender_hex) else {
        // Roster lag: we can't verify the sender YET. Retryable — the roster may be in flight.
        TREE_RETRYABLE.with(|f| f.set(true));
        return Ok(false);
    };
    // Dual-open: my device key first (the Welcome is sealed to my device bundle), then account key.
    // An OPEN failure below is NOT retryable: the overwhelmingly common cause is a Welcome sealed to
    // a DIFFERENT device sharing our mailbox prefix — someone else's mail, never ours to apply.
    // (Answered from the receive memo when `receive` already opened it with the lock released.)
    let digest = if recv_ctx_active() { *blake3::hash(body).as_bytes() } else { [0u8; 32] };
    let opened = commit_openers(st).iter().find_map(|me| open_sealed_memo(me, sender, &env, &digest));
    let Some(plaintext) = opened else { return Ok(false) };
    let Some((commit_hash, welcome)) = decode_shadow_welcome(&plaintext) else { return Ok(false) };
    // FAIL CLOSED (§4.2 revoked-in-the-meantime): reject a SELF-CONTAINED Welcome unless MY device is
    // still authorized in my own roster (not revoked) AND my leaf is present in the delivered tree
    // with a key matching the delivered secret. A device revoked while its Welcome was in flight
    // cannot enter — the tree does not admit it, and I never store a Welcome that would key me to a
    // membership I've been cut from. (A genesis Welcome carries no tree; the genesis path re-checks.)
    if !welcome.tree_bytes.is_empty() {
        let my_dev = st.device.as_ref().map(|d| d.public().node_id_bytes());
        let my_acct = st.me().node_id_bytes();
        let authorized_here = my_dev
            .map(|d| {
                st.device_lists.get(&my_acct).map(|cd| cd.list.is_authorized(&d)).unwrap_or(true)
            })
            .unwrap_or(false);
        let leaf_ok = treekem::RatchetTree::from_bytes(&welcome.tree_bytes)
            .ok()
            .and_then(|t| t.leaf(welcome.leaf_index).cloned())
            .map(|l| {
                let kp = treekem::node_keypair_from_path_secret(&welcome.leaf_secret);
                kp.kem_x == l.leaf_kem_x && kp.kem_pq[..] == l.leaf_kem_pq[..]
            })
            .unwrap_or(false);
        if !authorized_here || !leaf_ok {
            return Ok(false);
        }
    }
    let circle_id = st.circles[idx].id.clone();
    let gid = circle_id.as_bytes().to_vec();
    let shadow = st.shadow_trees.entry(circle_id).or_insert_with(|| ShadowTree::new(gid));
    // Stage 1: a Welcome my checkpoint already supersedes is an old `joiner_secret` coming back
    // (the mailbox re-delivered it, or a peer re-sent its bundle). Drop it — wiped on drop.
    if keying_welcome_superseded(shadow, &mut None, &commit_hash, &welcome) {
        return Ok(false);
    }
    shadow.my_welcomes.entry(commit_hash).or_insert(welcome);
    Ok(false)
}

// ═══════════════════════════════════════════════════════════════════════════════════════════
// MLS M3 — the KEYING FLIP + removal RE-KEY + creator/admin authority
// (docs/TREEKEM-DESIGN.md §4.3 Remove, §4.5 keying flip, §7.2 all-joined gate, §7.3 park/resume).
//
// Everything below is gated behind the `mls_keying` master switch (default OFF ⇒ these paths are
// inert and content is byte-identical to M2). When ON, and a circle is fully-MLS-capable AND
// all-joined, the tree's per-account `sender_key_n` fills `my/peer_epoch_keys` and the legacy
// KeyCommit stops (§4.5); the content path (seal/open/dedup/feed) is UNCHANGED — only the key
// source moves. A removed device is cut off by a chained Remove+UpdatePath commit whose
// `commit_secret` it cannot derive (its leaf is excluded from the path encryption). If a legacy or
// not-yet-joined device (re)joins, the gate recomputes false and the circle PARKS back to KeyCommit
// within one bundle (§7.3) — both gate directions are recomputed from verified state, never edge-
// triggered, so park/resume is idempotent and crash-safe.
// ═══════════════════════════════════════════════════════════════════════════════════════════

/// Resolve an account node id to its verifying public bundle (me or a circle member).
fn mls_account_bundle(st: &NetState, idx: usize, acct: &[u8; 32]) -> Option<HavenId> {
    mls_account_bundle_ref(st, idx, acct).cloned()
}

fn mls_account_bundle_ref<'a>(st: &'a NetState, idx: usize, acct: &[u8; 32]) -> Option<&'a HavenId> {
    if *acct == st.me().node_id_bytes() {
        return Some(st.me());
    }
    st.circles[idx].members.iter().find(|m| m.node_id_bytes() == *acct)
}

thread_local! {
    /// [`admin_grant_verifies`] answers, by the grant wire's digest, with the grantor bundle checked.
    static ADMIN_GRANT_VERIFIED: std::cell::RefCell<HashMap<[u8; 32], (Arc<HavenId>, bool)>> =
        std::cell::RefCell::new(HashMap::new());
}

/// `g.verify(grantor).is_ok()` for the grant decoded from `wire`, memoized: a pure function of the wire
/// and the grantor's bundle (compared key-for-key on every hit). `circle_admin_set` re-verifies every
/// grant — a hybrid ML-DSA check each — on every keying refresh, i.e. after every tree envelope.
fn admin_grant_verifies(wire: &[u8], g: &AdminGrant, grantor: &HavenId) -> bool {
    let digest = *blake3::hash(wire).as_bytes();
    let hit = ADMIN_GRANT_VERIFIED.with_borrow(|m| match m.get(&digest) {
        Some((b, ok)) if same_bundle(b, grantor) => Some(*ok),
        _ => None,
    });
    if let Some(ok) = hit {
        return ok;
    }
    let ok = g.verify(grantor).is_ok();
    let bundle = shared_bundle(grantor);
    ADMIN_GRANT_VERIFIED.with_borrow_mut(|m| {
        if m.len() >= 1024 {
            m.clear();
        }
        m.insert(digest, (bundle, ok));
    });
    ok
}

/// The current admin set for a circle (§4.3): the pinned creator plus every account reachable by a
/// chain of VERIFIED admin grants (`admin_closure`). `None` when no creator is pinned — then no tree
/// Remove is authorized by anyone (a circle with no established authority root can't cut members).
/// Can this circle be carried onto a successor at all? ONLY when it has no provable owner.
///
/// The whole reason following an offer is left to the user is that a legacy circle's creator can't be
/// established from anything — so a signed claim is all anyone has, and a person must judge it. That
/// argument holds only where it's true. On a circle whose id already binds a creator, the app CAN
/// check, and any other member's claim is provably not the creator's — so the offer must never be
/// authored, ingested, surfaced, or followed there. Without this the flow would let a member ask
/// others to follow them off a circle that is demonstrably someone else's.
fn upgradable_circle(st: &NetState, idx: usize) -> bool {
    !st.circles[idx].id.starts_with(haven_p2p::device::OWNED_CIRCLE_PREFIX)
        && circle_admin_set(st, idx).is_none()
}

/// Ingest a [`CircleUpgrade`] offer on a legacy circle's control lane: "my creator-bound successor to
/// this circle is X". Verified here (the signer authored it; the successor id binds the signer; the
/// signer is a member of this circle), then STORED AS AN OFFER ONLY — never acted on.
///
/// This is the load-bearing restraint. A legacy circle has no authority root, so no signature can
/// prove the offerer created it; auto-following one would just re-introduce first-claim-wins with
/// extra steps. Competing offers from different members are both legitimate records — the user picks
/// via `accept_circle_upgrade`. Higher-version-wins per (legacy circle, offerer) so a re-offer
/// supersedes rather than duplicating. Control lane ⇒ never touches content, returns `false`.
fn receive_circle_upgrade(st: &mut NetState, idx: usize, body: &[u8]) -> Result<bool, HavenError> {
    let Ok(up) = CircleUpgrade::from_bytes(body) else { return Ok(false) };
    if up.legacy_circle_id != st.circles[idx].id.as_bytes() {
        return Ok(false); // not an offer for this circle
    }
    // This circle already names its creator ⇒ there is nothing to carry it onto, and an offer here is
    // a member trying to draw others off a circle provably not theirs. Drop it before it can be shown.
    if !upgradable_circle(st, idx) {
        return Ok(false);
    }
    // The offerer must be someone in this circle (me or a member) with a known, pinned bundle, and
    // `verify` re-checks that the successor id actually binds them.
    let Some(offerer) = mls_account_bundle(st, idx, &up.creator) else { return Ok(false) };
    if up.verify(&offerer).is_err() {
        return Ok(false);
    }
    let offers = &mut st.circles[idx].upgrade_offers;
    for w in offers.iter_mut() {
        if let Ok(existing) = CircleUpgrade::from_bytes(w) {
            if existing.legacy_circle_id == up.legacy_circle_id && existing.creator == up.creator {
                if up.version > existing.version {
                    *w = up.to_bytes();
                }
                return Ok(false); // known offerer — superseded or stale, either way no content change
            }
        }
    }
    offers.push(up.to_bytes());
    Ok(false)
}

// ── Per-circle consent to web devices (docs/WEB-PARITY.md; `haven_p2p::webpolicy`) ─────────────

/// Does this circle allow web devices? **Always.** (docs/DECISIONS.md, D22 withdrawn.)
///
/// A circle used to have to say yes first (its admins, every member of an unowned circle, the
/// account for its own My Circle). In practice that left a linked browser empty: every contact
/// and every conversation partner had to update and opt in before anything of theirs appeared,
/// and the person who linked the browser had already made the only decision that is theirs to
/// make: which of their own devices they trust. A browser is now a device like any other in the
/// roster. The signed positions are still stored and exchanged, so nothing on the wire changed
/// and an older app goes on applying its own rule; this build just no longer consults them.
fn circle_allows_web(_st: &NetState, _idx: usize) -> bool {
    true
}

/// Is `device_hex` a web device of any account whose roster I hold (mine included)?
fn device_is_web(st: &NetState, device_hex: &str) -> bool {
    let Ok(id) = decode_hex32(device_hex) else { return false };
    st.device_lists.values().any(|cd| cd.credentials.iter().any(|c| c.device_id() == id && c.is_web()))
}

/// Is this a web device in a circle that has not allowed web devices — so key material offered to
/// it for this circle is held unopened?
fn web_keys_held(st: &NetState, idx: usize) -> bool {
    self_is_web(st) && !circle_allows_web(st, idx)
}

/// Is THIS device a web device — does my own account-signed credential carry the web mark?
fn self_is_web(st: &NetState) -> bool {
    let Some(me) = st.device.as_ref().map(|d| d.public().node_id_bytes()) else { return false };
    st.device_lists
        .get(&st.me().node_id_bytes())
        .is_some_and(|cd| cd.credentials.iter().any(|c| c.device_id() == me && c.is_web()))
}

/// Verify one [`CircleWebPolicy`] wire against its signer's pinned bundle and keep it if it is that
/// signer's newest word on this circle. Returns whether the circle's ANSWER changed as a result —
/// the caller then re-keys, exactly as it would for a device joining or leaving the roster, so a
/// web device stops (or starts) receiving this circle's keys from the next commit on.
///
/// The signer must be me or a member whose bundle is pinned; anyone else's record is dropped.
/// Whether the signer is ENTITLED to decide is not judged here — `circle_allows_web` does that
/// from current state, so a member who becomes an admin later is already on record.
fn store_web_policy(st: &mut NetState, idx: usize, body: &[u8]) -> bool {
    let Ok(p) = CircleWebPolicy::from_bytes(body) else { return false };
    if p.circle_id != st.circles[idx].id.as_bytes() {
        return false;
    }
    let Some(signer_pub) = mls_account_bundle(st, idx, &p.signer) else { return false };
    if p.verify(&signer_pub).is_err() {
        return false;
    }
    let before = circle_allows_web(st, idx);
    let records = &mut st.circles[idx].web_policies;
    let mut placed = false;
    for w in records.iter_mut() {
        let Ok(existing) = CircleWebPolicy::from_bytes(w) else { continue };
        if existing.signer != p.signer {
            continue;
        }
        placed = true;
        // Newer wins. The same version saying the opposite is kept as the NO (a signer who has
        // said both has not said yes), so every device settles on the same record.
        if p.version > existing.version || (p.version == existing.version && existing.allow && !p.allow) {
            *w = p.to_bytes();
        }
        break;
    }
    if !placed {
        records.push(p.to_bytes());
    }
    let after = circle_allows_web(st, idx);
    if before != after {
        // Same step a roster change takes: a fresh epoch, sealed to the new recipient set.
        st.circles[idx].rotate_epoch();
    }
    before != after
}

/// Ingest a web-device position riding the control lane. Never touches content: returns `false`.
fn receive_web_policy(st: &mut NetState, idx: usize, body: &[u8]) -> Result<bool, HavenError> {
    if store_web_policy(st, idx, body) {
        // The answer changed. On a web device that was holding this circle's keys unopened, they
        // can be opened now (and if the answer went the other way, the replay holds them again).
        drain_pending_commits(st, idx);
        drain_pending_tree(st, idx);
        // The leaf set just changed for this circle; let the tree catch up and re-drain.
        mls_refresh_keying(st, idx);
        drain_pending(st, idx);
    }
    Ok(false)
}

fn circle_admin_set(st: &NetState, idx: usize) -> Option<std::collections::HashSet<[u8; 32]>> {
    let creator = st.circles[idx].creator?;
    // Creator/admin authority is honored only when the circle id cryptographically binds to the
    // creator (an owned `c1…` id). A legacy/ownerless circle has no such binding and therefore
    // confers no admin authority — those circles use the legacy (roster / block) removal path; the
    // cryptographic-eviction path is available on owned circles, whose creator is fixed by the id.
    if !circle_id_binds_creator(&st.circles[idx].id, &creator) {
        return None;
    }
    let gid = st.circles[idx].id.as_bytes().to_vec();
    let mut edges: Vec<([u8; 32], [u8; 32])> = Vec::new();
    for w in &st.circles[idx].admin_grants {
        let Ok(g) = AdminGrant::from_bytes(w) else { continue };
        // Bind the grant to THIS circle + THIS authority root; verify against the grantor's bundle.
        if g.circle_id != gid || g.creator != creator {
            continue;
        }
        let Some(grantor_pub) = mls_account_bundle_ref(st, idx, &g.grantor_account) else { continue };
        if admin_grant_verifies(w, &g, grantor_pub) {
            edges.push((g.grantor_account, g.admin_account));
        }
    }
    Some(admin_closure(creator, &edges))
}

/// Ingest an admin grant riding the control lane (§4.3): verify it against the grantor's pinned
/// bundle, bind it to this circle, learn the pinned creator if we don't have one, and store the wire
/// (higher-version-wins per admin_account). A forged/unverifiable/wrong-circle grant is dropped.
/// SHADOW-lane: never touches content, returns `false`.
fn receive_admin_grant(st: &mut NetState, idx: usize, body: &[u8]) -> Result<bool, HavenError> {
    let Ok(g) = AdminGrant::from_bytes(body) else { return Ok(false) };
    let gid = st.circles[idx].id.as_bytes().to_vec();
    if g.circle_id != gid {
        return Ok(false);
    }
    let Some(grantor_pub) = mls_account_bundle(st, idx, &g.grantor_account) else { return Ok(false) };
    if g.verify(&grantor_pub).is_err() {
        return Ok(false);
    }
    // AUDIT M2 — bind the creator to the authenticated circle DEFINITION, never first-grant-wins TOFU:
    //   * A grant that DISAGREES with a creator we already hold is rejected outright — and if that
    //     creator is DEFINITION-pinned (established at creation / via `set_circle_creator` / a signed
    //     circle-sync record), the grant can never dislodge it. This is the wedge fix: a self-signed
    //     `AdminGrant{creator=Mallory}` reaching a victim who already knows the real creator is dropped.
    //   * Only when we hold NO creator at all do we *weakly* TOFU-learn one from the grant (the legacy
    //     fallback the audit permits) — but WITHOUT marking it definition-pinned, so a later authentic
    //     definition can still override it (see `set_circle_creator` / `merge_circle`). A grant never
    //     sets `creator_pinned`.
    // A creator is learned from a grant only if the circle id cryptographically binds to it (an
    // owned `c1…` id). A grant on a legacy/ownerless circle, or one whose claimed creator doesn't
    // match the id commitment, never establishes a creator — the id is the source of authority.
    match st.circles[idx].creator {
        None => {
            if circle_id_binds_creator(&st.circles[idx].id, &g.creator) {
                st.circles[idx].creator = Some(g.creator);
                st.circles[idx].creator_pinned = true; // id-bound ⇒ authenticated
            }
        }
        Some(c) if c == g.creator => {}
        Some(_) => return Ok(false), // a grant for a different authority root is not ours
    }
    // Higher-version-wins per (admin_account): replace a stale stored grant, else append a new one.
    let grants = &mut st.circles[idx].admin_grants;
    let mut replaced = false;
    for w in grants.iter_mut() {
        if let Ok(mut existing) = AdminGrant::from_bytes(w) {
            if existing.circle_id == g.circle_id
                && existing.creator == g.creator
                && existing.admin_account == g.admin_account
            {
                if existing.adopt_if_newer(&g) {
                    *w = existing.to_bytes();
                }
                replaced = true;
                break;
            }
        }
    }
    if !replaced {
        grants.push(g.to_bytes());
    }
    Ok(false)
}

/// The device ids present as leaves in `tree` (parsing each leaf's account-signed credential). Used
/// by the all-joined gate and by sender-key derivation to enumerate the circle's live devices.
fn tree_leaf_device_ids(tree: &treekem::RatchetTree) -> Vec<[u8; 32]> {
    let mut out = Vec::new();
    for slot in &tree.slots {
        if let treekem::TreeSlot::Leaf(l) = slot {
            if let Some((device, _)) = leaf_credential_ids(&l.device_credential) {
                out.push(device);
            }
        }
    }
    out
}

thread_local! {
    /// [`leaf_credential_ids`] answers, by the credential bytes' digest.
    static LEAF_CREDENTIAL_IDS: std::cell::RefCell<HashMap<[u8; 32], Option<([u8; 32], [u8; 32])>>> =
        std::cell::RefCell::new(HashMap::new());
}

/// (device node id, account id) of a tree leaf's credential — `DeviceCredential::from_bytes`, memoized by
/// the bytes it decodes (a pure function of them). The decode expands the device's full ML-DSA/ML-KEM
/// bundle just to read two ids (~3 ms per leaf unoptimized), and the keying refresh that runs after
/// EVERY tree envelope asks for every leaf twice, under the engine lock.
fn leaf_credential_ids(bytes: &[u8]) -> Option<([u8; 32], [u8; 32])> {
    let digest = *blake3::hash(bytes).as_bytes();
    if let Some(hit) = LEAF_CREDENTIAL_IDS.with_borrow(|m| m.get(&digest).copied()) {
        return hit;
    }
    let ids = DeviceCredential::from_bytes(bytes).ok().map(|c| (c.device.node_id_bytes(), c.account_id));
    LEAF_CREDENTIAL_IDS.with_borrow_mut(|m| {
        if m.len() >= 4096 {
            m.clear();
        }
        m.insert(digest, ids);
    });
    ids
}

/// The distinct ACCOUNT ids present as leaves in `tree` (a member's leaves resolve to its account —
/// the account-keyed slot the content path already uses). Resolving §3.3's per-leaf sender key to a
/// per-ACCOUNT key here is the deliberate simplification (§4.5 ambiguity) that keeps `my/peer_epoch_keys`
/// keyed by `(account, epoch)` BYTE-IDENTICALLY: every member derives the same shared `sender_root`, so
/// every member computes the identical account-scoped key, and the content path needs no map widening.
fn tree_leaf_accounts(tree: &treekem::RatchetTree) -> Vec<[u8; 32]> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for slot in &tree.slots {
        if let treekem::TreeSlot::Leaf(l) = slot {
            if let Some((_, account_id)) = leaf_credential_ids(&l.device_credential) {
                if seen.insert(account_id) {
                    out.push(account_id);
                }
            }
        }
    }
    out
}

/// The winning genesis commit for the KEYING layer. Among the epoch-1 commits (parent =
/// genesis_parent), prefer the one with the MOST leaves, then the larger hash. The leaf-count
/// preference makes §7.3 RESUME deterministic: when a straggler upgrades, the creator rebuilds a
/// genesis that is a strict SUPERSET, and that larger genesis wins on every device — so the newcomer
/// is never stranded behind a smaller stale genesis. (The M2 `mls_shadow_status` telemetry keeps its
/// own pure `select_chain` view, unchanged, so nothing about the shadow soak signal moves.)
/// How many chained commits extend `tip` in this shadow store (longest path).
///
/// The genesis election needs it: every device of the creator ACCOUNT validly authors a competing
/// genesis (the authority check binds to the account, and multi-master means several devices race
/// at circle birth), so a store commonly holds 2–4 candidates. Electing by (adds, hash) alone
/// ignored which candidate the chain actually GREW on — a committer's epoch-2 Add extends one
/// specific genesis, and when that one lost the election every member's chain walk found no child
/// of the winner and froze at epoch 1, while any device holding a direct Welcome onto the grown
/// branch entered at epoch 2. One leg at 778, three at 777, both directions dark: the gauntlet's
/// recurring fork. Chain height is shared state (same commit set ⇒ same heights on every leg), so
/// preferring it keeps the election deterministic AND pointed at the branch that is actually alive.
fn keying_chain_height(shadow: &ShadowTree, tip: [u8; 32], epoch: u64) -> usize {
    let mut best = 0usize;
    for (h, b) in shadow.commits.iter() {
        let Ok(c) = treekem::Commit::from_bytes(b) else { continue };
        if c.epoch == epoch + 1 && c.parent_commit_hash == tip {
            best = best.max(1 + keying_chain_height(shadow, *h, c.epoch));
        }
    }
    best
}

fn keying_winning_genesis(shadow: &ShadowTree) -> Option<([u8; 32], Vec<u8>)> {
    let gid = &shadow.group_id;
    let parent = keying_genesis_parent(shadow);
    // (chain height, leaf count, hash) — height FIRST. See keying_chain_height for why.
    let mut best: Option<(usize, usize, [u8; 32], Vec<u8>)> = None;
    for b in shadow.commits.values() {
        let Ok(c) = treekem::Commit::from_bytes(b) else { continue };
        if c.epoch != 1 || c.parent_commit_hash != parent || &c.group_id != gid {
            continue;
        }
        let adds = c
            .proposals
            .iter()
            .filter(|p| matches!(p.body, treekem::ProposalBody::Add { .. }))
            .count();
        let h = treekem::commit_hash(b);
        let height = keying_chain_height(shadow, h, 1);
        let better = match &best {
            None => true,
            Some((bht, bn, bh, _)) => {
                height > *bht
                    || (height == *bht && adds > *bn)
                    || (height == *bht && adds == *bn && h > *bh)
            }
        };
        if better {
            best = Some((height, adds, h, b.clone()));
        }
    }
    best.map(|(_, _, h, b)| (h, b))
}

/// This device's keying state after replaying the tree commit chain from its Welcome (§4.5, §5.1).
#[derive(Clone)]
struct KeyingState {
    /// Tree epoch (1 = genesis; +1 per applied Add/Remove commit).
    epoch: u64,
    tree: treekem::RatchetTree,
    /// My private tree state at the current epoch, or `None` if I was removed / can't derive.
    my_private: Option<treekem::TreePrivate>,
    /// The current epoch's `sender_root` — `None` if I am the removed device (cut off from the epoch).
    sender_root: Option<[u8; 32]>,
    /// The current epoch's `init_secret` (feeds the next commit's advance).
    init_secret: Option<[u8; 32]>,
    /// M4: the current epoch's `joiner_secret` — what a committer re-delivers to Welcome a mid-life
    /// joiner or re-admit a sleeper AT the live epoch (§4.2/§5.5). `None` if I can't derive the epoch.
    joiner_secret: Option<[u8; 32]>,
    cth: [u8; 32],
    tip_hash: [u8; 32],
    /// Set when a Remove in this chain targeted THIS device. Retained for diagnosis and for the
    /// symmetry of the struct; nothing reads it yet.
    #[allow(dead_code)]
    removed_me: bool,
    /// M4: device ids ever cut from this chain by a Remove (removal-STICKY, the LWW-removal shape the
    /// codebase uses elsewhere). The roster→Add automation skips these so a deliberately-removed device
    /// is never silently re-Added just because it is still "authorized" in a stale roster view. Only
    /// meaningful when replayed from genesis (the creator's vantage); a mid-chain entrant leaves it empty.
    removed_devices: std::collections::HashSet<[u8; 32]>,
}

/// Deletion discipline (§6.2, the commit-CHAIN row of the M5 pruner extension). `mls_replay` walks
/// the chain by REPLACING `cur` at each epoch (`cur = KeyingState { .. }`); the superseded epoch's
/// state drops here. Its `init_secret`/`sender_root`/`joiner_secret` are live epoch secrets — a
/// dropped-not-wiped `Option<[u8; 32]>` would leave the prior epoch's material in freed memory,
/// exactly the "pruned-epoch's material must be wiped, not just dropped" obligation. `tree`/`cth`/
/// `tip_hash` are public and need no wipe; `my_private` (a `TreePrivate`) wipes itself via its own
/// Drop. Nothing downstream needs the superseded epoch: the replay has already advanced past it.
impl Drop for KeyingState {
    fn drop(&mut self) {
        for s in [&mut self.sender_root, &mut self.init_secret, &mut self.joiner_secret] {
            if let Some(v) = s.as_mut() {
                treekem::wipe_secret(v);
            }
        }
    }
}

/// Rebuild MY OWN commit to recover its post-commit tree/schedule/private state (`apply_commit`
/// refuses self-application: the path secrets are wrapped to everyone but me). `material` is the
/// fresh leaf secret + entropy the commit was authored with — the stored [`OwnBuild`], or for a
/// commit authored before stage 1 the seed-derived pair — so the tree + schedule + transcript
/// reproduce EXACTLY; the signature is irrelevant to state (the transcript blanks it), so a dummy
/// signer is used. The result is CHECKED against the stored commit: wrong material used to yield a
/// silently different state, which was unreachable only while the material was a pure function of
/// the seed.
fn keying_rebuild_own_commit(
    prev: &KeyingState,
    gid: &[u8],
    target: &treekem::Commit,
    my_leaf: u32,
    material: &([u8; 32], [u8; 32]),
) -> Option<treekem::CommitBuild> {
    let up = target.update_path.as_ref()?;
    let cred = up.leaf_node.device_credential.clone();
    let (new_leaf, entropy) = material;
    let init = prev.init_secret?;
    // Reproduce the EXACT commit CONTENT so the schedule matches the real broadcast commit (which
    // receivers apply): the confirmed-transcript hash covers the proposals AND the UpdatePath's
    // leaf-binding signature, so both must be byte-identical. We reuse the stored proposals as-is
    // and feed back the stored leaf-binding signature (a hybrid sig need not be deterministic, so
    // re-signing could diverge). Only the commit's OWN signature is outside the transcript ⇒ dummy.
    let props: Vec<treekem::Proposal> = target.proposals.clone();
    let stored_leaf_sig = up.leaf_node.leaf_binding_sig.clone();
    let build = treekem::build_commit(
        &prev.tree,
        gid,
        target.epoch,
        prev.tip_hash,
        &prev.cth,
        &init,
        my_leaf,
        props,
        Some((new_leaf, &cred, entropy)),
        move |_| stored_leaf_sig,
        |_| Vec::new(),
    )
    .ok()?;
    (build.commit.tree_hash == target.tree_hash && build.commit.confirmation_mac == target.confirmation_mac)
        .then_some(build)
}

/// Replay the tree commit chain to the current epoch (§5.1, §4.2/§5.5). Pure function of {known
/// commits, my checkpoint, my Welcomes, my own build records, my device seed}. The seed is read
/// only to rebuild own commits authored before stage 1. Entry modes, unified:
///   * CHECKPOINT (stage 1): my own stored state at an epoch the chain has grown
///     `KEYING_FINAL_DEPTH - 1` past — once it exists, the Welcomes behind it are gone.
///   * SELF-CONTAINED (M4): if I hold a mid-chain / re-entry Welcome carrying `tree_bytes` (the
///     highest-epoch one wins), I bootstrap at THAT epoch directly from the delivered tree +
///     `joiner_secret` + `cth` — no chain replay. This is how a mid-life joiner enters at the LIVE
///     epoch (never a genesis rebuild) and how a sleeper past the mailbox TTL re-enters (§5.5).
///   * GENESIS (M2/M3): else I bootstrap from the winning genesis Welcome and reconstruct its tree
///     from the genesis Adds — the original path, byte-identical.
/// Either way I then walk each subsequent epoch's winning commit — applying it (or rebuilding it if
/// I authored it) — until the chain ends. Returns `None` if I hold no usable Welcome (I haven't
/// joined), or if a self-contained Welcome FAILS CLOSED (my leaf absent / key mismatch ⇒ revoked).
fn mls_replay(shadow: &ShadowTree, my_device_seed: Option<[u8; 32]>) -> Option<KeyingState> {
    mls_replay_outcome(shadow, my_device_seed).0
}

/// The memoized replay: the live state plus the checkpoint candidate (see [`ReplayOutcome`]).
fn mls_replay_outcome(shadow: &ShadowTree, my_device_seed: Option<[u8; 32]>) -> ReplayOutcome {
    let digest = mls_replay_input_digest(shadow, my_device_seed);
    let mut memo = shadow.replay_memo.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((_, hit)) = memo.iter().find(|(d, _)| *d == digest) {
        return hit.clone();
    }
    let out = mls_replay_outcome_uncached(shadow, my_device_seed);
    if memo.len() >= 2 {
        memo.remove(0);
    }
    memo.push((digest, out.clone()));
    out
}

/// Everything [`mls_replay_uncached`] reads, hashed — the memo key. Adding an input to the replay
/// without adding it here would let the memo serve a stale state, so keep the two in step.
fn mls_replay_input_digest(shadow: &ShadowTree, my_device_seed: Option<[u8; 32]>) -> [u8; 32] {
    let mut h = blake3::Hasher::new();
    h.update(b"haven-mls-replay-memo-v2");
    h.update(&(shadow.group_id.len() as u64).to_le_bytes());
    h.update(&shadow.group_id);
    match my_device_seed {
        Some(seed) => {
            h.update(&[1]);
            h.update(&seed);
        }
        None => {
            h.update(&[0]);
        }
    }
    h.update(&(shadow.commits.len() as u64).to_le_bytes());
    for (k, v) in &shadow.commits {
        h.update(k);
        h.update(&(v.len() as u64).to_le_bytes());
        h.update(v);
    }
    h.update(&(shadow.my_welcomes.len() as u64).to_le_bytes());
    for (k, w) in &shadow.my_welcomes {
        h.update(k);
        h.update(&w.epoch.to_le_bytes());
        h.update(&w.leaf_index.to_le_bytes());
        h.update(&w.joiner_secret);
        h.update(&w.leaf_secret);
        h.update(&w.cth);
        h.update(&(w.tree_bytes.len() as u64).to_le_bytes());
        h.update(&w.tree_bytes);
    }
    // The checkpoint is identified by its encoding (every field the walk continues from), the own
    // build records by hash + inputs.
    match &shadow.checkpoint {
        Some(ck) => {
            // The encoding holds the checkpoint's secrets: zero the buffer once it is hashed.
            let mut enc = encode_keying_checkpoint(ck);
            h.update(&[1]);
            h.update(&(enc.len() as u64).to_le_bytes());
            h.update(&enc);
            enc.iter_mut().for_each(|b| *b = 0);
        }
        None => {
            h.update(&[0]);
        }
    }
    h.update(&(shadow.own_builds.len() as u64).to_le_bytes());
    for (k, b) in &shadow.own_builds {
        h.update(k);
        h.update(&b.new_leaf);
        h.update(&b.entropy);
    }
    if shadow.is_v2 {
        // The fork rule never selects a void commit, so the void set is an input too.
        keying_v2::digest_void(shadow, &mut h);
    }
    *h.finalize().as_bytes()
}

/// The chain replay itself; callers go through the memoized [`mls_replay`].
#[cfg(test)]
fn mls_replay_uncached(shadow: &ShadowTree, my_device_seed: Option<[u8; 32]>) -> Option<KeyingState> {
    mls_replay_outcome_uncached(shadow, my_device_seed).0
}

fn mls_replay_outcome_uncached(shadow: &ShadowTree, my_device_seed: Option<[u8; 32]>) -> ReplayOutcome {
    let gid = shadow.group_id.clone();
    // Only the fallback for own commits authored before stage 1 (no stored build record). A v2
    // tree never had seed-derived commits: nothing in its replay reads the device seed.
    let my_secret_root = if shadow.is_v2 { None } else { my_device_seed.map(|s| keying_secret_root(&s, &gid)) };
    // Every entry point I hold — my checkpoint, the elected genesis's Welcome, and every
    // SELF-CONTAINED Welcome (a mid-life Add or a re-entry) — walked forward along the chain; then
    // the best end state wins.
    //
    // This used to take the highest-epoch self-contained Welcome UNCONDITIONALLY. A committer that
    // re-Welcomes a divergent device does so toward ITS election winner at that moment — and when
    // several creator devices race at circle birth, a committer's early winner can be a genesis that
    // later LOSES (the chain grew on another one). The device then held a self-contained Welcome onto
    // the dead branch, replayed from it forever, and froze at that branch's epoch while the fleet moved
    // on (e2e: the phone and the tablet stuck at MLS epoch 1 on the desktop's genesis, friend and
    // desktop at epoch 2 on the phone's — both directions parked).
    let winner = keying_winning_genesis(shadow).map(|(h, _)| h);
    // (start state, the genesis it is known to descend from when the parent links can't say)
    let mut starts: Vec<(KeyingState, Option<[u8; 32]>)> = Vec::new();
    if let Some(ck) = &shadow.checkpoint {
        starts.push((ck.state.clone(), ck.genesis));
    }
    for (tip_hash, welcome) in shadow.my_welcomes.iter().filter(|(_, w)| !w.tree_bytes.is_empty()) {
        if let Some(mut k) = replay_start_self_contained(&gid, tip_hash, welcome) {
            if shadow.is_v2 {
                keying_v2::entry_path_secrets(shadow, tip_hash, &mut k);
            }
            starts.push((k, None));
        }
    }
    // (Every v2 Welcome carries its tree, genesis included — there is no tree-less start.)
    if !shadow.is_v2 {
        if let Some(k) = replay_start_genesis(shadow, &gid) {
            starts.push((k, None));
        }
    }
    let mut best: Option<((bool, bool, u64, [u8; 32]), KeyingState, Option<KeyingCheckpoint>)> = None;
    let mut void: Vec<[u8; 32]> = Vec::new();
    // v2 tree: of several ends (one per entry point held) the one on the AGREED tip wins. The
    // agreed chain is the heaviest, which is not always the longest, so epoch alone cannot rank
    // them. `None` on a v1 tree: the flag is then false for every end and changes nothing.
    let agreed = if shadow.is_v2 { keying_v2::agreed_tip(shadow) } else { None };
    for (start, start_genesis) in starts {
        let (end, window_start) = replay_walk(shadow, &gid, my_secret_root, start, &mut void);
        let genesis = keying_genesis_of(shadow, end.tip_hash).or(start_genesis);
        let on_winner = winner.is_some() && genesis == winner;
        let rank = (on_winner, agreed == Some(end.tip_hash), end.epoch, end.tip_hash);
        if best.as_ref().map(|(r, _, _)| rank > *r).unwrap_or(true) {
            best = Some((rank, end, window_start.map(|state| KeyingCheckpoint { state, genesis })));
        }
    }
    match best {
        Some((_, mut end, mut candidate)) => {
            if shadow.is_v2 {
                // A v2 device never re-delivers a `joiner_secret` (there is no re-Welcome: a device
                // that lost its place re-enters with a fresh key package), so the live state and
                // the checkpoint do not keep one.
                for k in [Some(&mut end), candidate.as_mut().map(|c| &mut c.state)].into_iter().flatten() {
                    if let Some(j) = k.joiner_secret.as_mut() {
                        treekem::wipe_secret(j);
                    }
                    k.joiner_secret = None;
                }
            }
            (Some(end), candidate, void)
        }
        None => (None, None, void),
    }
}

/// The epoch-1 genesis a commit descends from, following parent links through the commits I hold.
/// `None` when the chain leaves what I hold.
fn keying_genesis_of(shadow: &ShadowTree, mut tip: [u8; 32]) -> Option<[u8; 32]> {
    let parent0 = keying_genesis_parent(shadow);
    for _ in 0..4096 {
        let c = treekem::Commit::from_bytes(shadow.commits.get(&tip)?).ok()?;
        if c.epoch == 1 && c.parent_commit_hash == parent0 {
            return Some(tip);
        }
        tip = c.parent_commit_hash;
    }
    None
}

/// Replay entry from a self-contained Welcome (tree blob + epoch context).
fn replay_start_self_contained(gid: &[u8], tip_hash: &[u8; 32], welcome: &ShadowWelcome) -> Option<KeyingState> {
    let gid = gid.to_vec();
    let tree = treekem::RatchetTree::from_bytes(&welcome.tree_bytes).ok()?;
    let th = treekem::tree_hash(&tree);
    // FAIL CLOSED (§4.2 revoked-in-the-meantime): my leaf must be present AND its public key must
    // match the delivered leaf secret. A removed device (blanked leaf) or a mismatched secret is
    // rejected here — the tree refuses to admit it, no separate policy check to forget.
    let leaf_ok = tree
        .leaf(welcome.leaf_index)
        .map(|l| {
            let kp = treekem::node_keypair_from_path_secret(&welcome.leaf_secret);
            kp.kem_x == l.leaf_kem_x && kp.kem_pq[..] == l.leaf_kem_pq[..]
        })
        .unwrap_or(false);
    if !leaf_ok {
        return None;
    }
    let sched =
        treekem::welcome_epoch_schedule(&welcome.joiner_secret, &gid, welcome.epoch, &th, &welcome.cth);
    Some(KeyingState {
        epoch: welcome.epoch,
        tree,
        my_private: Some(treekem::TreePrivate::new(welcome.leaf_index, welcome.leaf_secret)),
        sender_root: Some(sched.sender_root),
        init_secret: Some(sched.init_secret),
        joiner_secret: Some(sched.joiner_secret),
        cth: welcome.cth,
        tip_hash: *tip_hash,
        removed_me: false,
        removed_devices: std::collections::HashSet::new(),
    })
}

/// Replay entry from the elected genesis via my genesis Welcome.
fn replay_start_genesis(shadow: &ShadowTree, gid: &[u8]) -> Option<KeyingState> {
    let gid = gid.to_vec();
    let (gh, gbytes) = keying_winning_genesis(shadow)?;
    let welcome = shadow.my_welcomes.get(&gh)?;
    let gc = treekem::Commit::from_bytes(&gbytes).ok()?;
    // Reconstruct the genesis tree from its Add proposals (add-only ⇒ from_leaves).
    let mut leaves = Vec::new();
    for p in &gc.proposals {
        if let treekem::ProposalBody::Add { leaf_node } = &p.body {
            leaves.push(leaf_node.clone());
        }
    }
    let tree = treekem::RatchetTree::from_leaves(leaves);
    if treekem::tree_hash(&tree) != gc.tree_hash {
        return None;
    }
    let cth1 = treekem::next_confirmed_transcript_hash(&shadow_genesis_cth(&gid), &gc);
    let sched1 =
        treekem::welcome_epoch_schedule(&welcome.joiner_secret, &gid, 1, &gc.tree_hash, &cth1);
    Some(KeyingState {
        epoch: 1,
        tree,
        my_private: Some(treekem::TreePrivate::new(welcome.leaf_index, welcome.leaf_secret)),
        sender_root: Some(sched1.sender_root),
        init_secret: Some(sched1.init_secret),
        joiner_secret: Some(sched1.joiner_secret),
        cth: cth1,
        tip_hash: gh,
        removed_me: false,
        removed_devices: std::collections::HashSet::new(),
    })
}

/// Is there a line of at least `more` further commits below `tip` (a commit at `epoch`) in this
/// store? Depth-bounded, so it costs at most `more` passes over the commit set.
fn keying_chain_reaches(shadow: &ShadowTree, tip: [u8; 32], epoch: u64, more: usize) -> bool {
    if more == 0 {
        return true;
    }
    shadow.commits.iter().any(|(h, b)| {
        treekem::Commit::from_bytes(b)
            .map(|c| c.epoch == epoch + 1 && c.parent_commit_hash == tip)
            .unwrap_or(false)
            // A void commit (v2 trees only; the set is empty on a v1 tree) is not part of any chain.
            && !keying_v2::is_void(shadow, h)
            && keying_chain_reaches(shadow, *h, epoch + 1, more - 1)
    })
}

/// The child of `tip` the walk follows at epoch `next` (hash + bytes), by THE FORK RULE documented
/// on [`replay_walk`]. `None` when the chain ends here. Shared with the v2 tree's secret-less view
/// of the chain (`keying_v2::canonical`), so both always agree on the branch.
fn keying_best_child(shadow: &ShadowTree, tip: &[u8; 32], next: u64) -> Option<([u8; 32], Vec<u8>)> {
    keying_best_child_skipping(shadow, tip, next, &[])
}

/// [`keying_best_child`], never selecting a commit in `skip` (the commits this very walk found
/// void) nor one already recorded as void. Both are empty on a v1 tree.
fn keying_best_child_skipping(
    shadow: &ShadowTree,
    tip: &[u8; 32],
    next: u64,
    skip: &[[u8; 32]],
) -> Option<([u8; 32], Vec<u8>)> {
    if shadow.is_v2 {
        // The v2 tree's fork rule is by chain weight, not by depth-capped finality.
        return keying_v2::best_child(shadow, tip, next, skip);
    }
    // Children of the current tip at the next epoch (a §5 fork at this level).
    let mut children: Vec<([u8; 32], Vec<u8>)> = shadow
        .commits
        .iter()
        .filter(|(h, _)| !skip.contains(*h) && !keying_v2::is_void(shadow, h))
        .filter(|(_, b)| {
            treekem::Commit::from_bytes(b)
                .map(|c| c.epoch == next && c.parent_commit_hash == *tip)
                .unwrap_or(false)
        })
        .map(|(h, b)| (*h, b.clone()))
        .collect();
    if children.len() > 1 {
        // (final, hash): see THE FORK RULE. Only evaluated at an actual fork.
        let mut ranked: Vec<(bool, [u8; 32], Vec<u8>)> = children
            .into_iter()
            .map(|(h, b)| (keying_chain_reaches(shadow, h, next, KEYING_FINAL_DEPTH - 1), h, b))
            .collect();
        ranked.sort_by(|a, b| (a.0, a.1).cmp(&(b.0, b.1)));
        children = ranked.into_iter().map(|(_, h, b)| (h, b)).collect();
    }
    children.pop()
}

/// Walk the commit chain forward from `cur`, applying each epoch's winning commit. Returns the end
/// state and, when the walk covered at least [`KEYING_FINAL_DEPTH`] states (the start included),
/// the state `KEYING_FINAL_DEPTH - 1` epochs behind the end — where the checkpoint may advance to.
///
/// (A v2 tree does not use the rule below: it follows the child with the heaviest chain under it —
/// `keying_v2::best_child`, docs/formal/STAGE4-MEMBER-UPDATES.md §5.)
///
/// THE FORK RULE. Among the children of a tip the largest commit hash wins — except that a child
/// whose branch is already [`KEYING_FINAL_DEPTH`] commits deep is FINAL and beats any that is not
/// (docs/formal/STAGE1-STORED-STATE.md (b); `TREEKEM-DESIGN.md` §5.1 "chain extension beats hash",
/// applied only at that depth). With no such branch — every fork at circle birth, every ordinary
/// race — this is the hash rule exactly as before. It exists because a device that has wiped the
/// state below its checkpoint cannot follow a late, short branch that out-hashes a long one, while
/// a device still holding that state would; finality makes both stay on the long branch.
fn replay_walk(
    shadow: &ShadowTree,
    gid: &[u8],
    my_secret_root: Option<[u8; 32]>,
    mut cur: KeyingState,
    void: &mut Vec<[u8; 32]>,
) -> (KeyingState, Option<KeyingState>) {
    let gid = gid.to_vec();
    // The last KEYING_FINAL_DEPTH states of the walk, oldest first; `cur` is pushed when superseded.
    let mut trail: std::collections::VecDeque<KeyingState> = std::collections::VecDeque::new();
    loop {
        let next = cur.epoch + 1;
        let Some((tip, cbytes)) = keying_best_child_skipping(shadow, &cur.tip_hash, next, void) else { break };
        let Ok(c) = treekem::Commit::from_bytes(&cbytes) else { break };
        // Removal-sticky (M4): before this commit mutates the tree, record the device id of every leaf
        // it Removes (resolved against the PRE-commit tree) so the roster→Add automation never re-Adds it.
        let mut removed_devices = cur.removed_devices.clone();
        for p in &c.proposals {
            if let treekem::ProposalBody::Remove { leaf_index } = &p.body {
                if let Some(l) = cur.tree.leaf(*leaf_index) {
                    if let Ok(dc) = DeviceCredential::from_bytes(&l.device_credential) {
                        removed_devices.insert(dc.device.node_id_bytes());
                    }
                }
            }
        }
        if shadow.is_v2 {
            // A v2 commit that Adds a device it (or an earlier commit) Removed is that device's
            // RE-ENTRY with a fresh key package, not a removal: it is not sticky-removed.
            for p in &c.proposals {
                if let treekem::ProposalBody::Add { leaf_node } = &p.body {
                    if let Some((device, _)) = leaf_credential_ids(&leaf_node.device_credential) {
                        removed_devices.remove(&device);
                    }
                }
            }
        }
        let i_committed = cur.my_private.as_ref().map(|p| p.leaf_index) == Some(c.sender_leaf);
        let (stepped, cut_off) = if i_committed {
            let Some(mp) = cur.my_private.as_ref() else { break };
            let my_leaf = mp.leaf_index;
            // The inputs I stored when I authored it; else (a commit from before stage 1) the pair
            // the old build derived from the device seed.
            let stored = shadow.own_builds.get(&tip).map(|b| (b.new_leaf, b.entropy));
            let legacy = my_secret_root.map(|r| keying_update_material(&r, c.epoch));
            let Some(build) = [stored, legacy]
                .into_iter()
                .flatten()
                .find_map(|m| keying_rebuild_own_commit(&cur, &gid, &c, my_leaf, &m))
            else {
                break;
            };
            (
                KeyingState {
                    epoch: next,
                    tree: build.tree.clone(),
                    sender_root: Some(build.schedule.sender_root),
                    init_secret: Some(build.schedule.init_secret),
                    joiner_secret: Some(build.schedule.joiner_secret),
                    cth: build.confirmed_transcript_hash,
                    tip_hash: tip,
                    my_private: Some(build.my_private.clone()),
                    removed_me: false,
                    removed_devices,
                },
                false,
            )
        } else {
            let Some(init) = cur.init_secret else { break };
            let applied =
                match treekem::apply_commit(&cur.tree, &gid, &cur.cth, &init, &c, cur.my_private.as_ref()) {
                    Ok(a) => a,
                    // v2 tree: the commit passed every public check when it was stored, I opened
                    // its path secret, and its confirmation MAC is still wrong. That verdict is
                    // the same on every device holding this epoch, so the commit is VOID: the walk
                    // carries on with the next-best child instead of stopping behind a commit the
                    // public view would move past (STAGE4-MEMBER-UPDATES.md §6).
                    Err(haven_p2p::CoreError::Crypto(treekem::ERR_CONFIRMATION_MAC)) if shadow.is_v2 => {
                        void.push(tip);
                        continue;
                    }
                    Err(_) => break, // a commit we can't apply cleanly: stop at the current epoch
                };
            if applied.removed_me {
                // I am the removed device: I cannot derive this epoch. Freeze cut off from here.
                (
                    KeyingState {
                        epoch: next,
                        tree: applied.tree.clone(),
                        sender_root: None,
                        init_secret: None,
                        joiner_secret: None,
                        cth: applied.confirmed_transcript_hash,
                        tip_hash: tip,
                        my_private: None,
                        removed_me: true,
                        removed_devices,
                    },
                    true,
                )
            } else {
                let Some(sched) = applied.schedule.as_ref() else { break };
                (
                    KeyingState {
                        epoch: next,
                        tree: applied.tree.clone(),
                        sender_root: Some(sched.sender_root),
                        init_secret: Some(sched.init_secret),
                        joiner_secret: Some(sched.joiner_secret),
                        cth: applied.confirmed_transcript_hash,
                        tip_hash: tip,
                        my_private: applied.my_private.clone(),
                        removed_me: false,
                        removed_devices,
                    },
                    false,
                )
            }
        };
        trail.push_back(std::mem::replace(&mut cur, stepped));
        if trail.len() >= KEYING_FINAL_DEPTH {
            trail.pop_front();
        }
        if cut_off {
            break;
        }
    }
    // `trail` holds the up-to-(DEPTH-1) states before `cur`; full ⇒ its front is DEPTH-1 behind.
    let window_start = (trail.len() == KEYING_FINAL_DEPTH - 1).then(|| trail.pop_front()).flatten();
    (cur, window_start)
}

// ── Stage 1: the checkpoint (docs/formal/STAGE1-STORED-STATE.md (a), (b)) ──────────────────────

const KEYING_CHECKPOINT_V1: u8 = 1;

/// Serialize a checkpoint for the state blob:
/// `ver(1) ‖ epoch(8) ‖ u32 tree_len ‖ tree ‖ has_private(1) [‖ leaf_index(4) ‖ leaf_secret(32)
/// ‖ u32 n ‖ (node(4) ‖ path_secret(32))×n] ‖ opt(sender_root) ‖ opt(init_secret) ‖ opt(joiner_secret)
/// ‖ cth(32) ‖ tip(32) ‖ opt(genesis) ‖ removed_me(1) ‖ u32 n ‖ device(32)×n`, `opt(x) = 0 | 1 ‖ x(32)`.
fn encode_keying_checkpoint(ck: &KeyingCheckpoint) -> Vec<u8> {
    fn opt(v: &mut Vec<u8>, x: &Option<[u8; 32]>) {
        match x {
            Some(b) => {
                v.push(1);
                v.extend_from_slice(b);
            }
            None => v.push(0),
        }
    }
    let k = &ck.state;
    let tree = k.tree.to_bytes();
    let mut v = Vec::with_capacity(tree.len() + 512);
    v.push(KEYING_CHECKPOINT_V1);
    v.extend_from_slice(&k.epoch.to_le_bytes());
    v.extend_from_slice(&(tree.len() as u32).to_le_bytes());
    v.extend_from_slice(&tree);
    match &k.my_private {
        Some(p) => {
            v.push(1);
            v.extend_from_slice(&p.leaf_index.to_le_bytes());
            v.extend_from_slice(&p.leaf_secret);
            v.extend_from_slice(&(p.path_secrets.len() as u32).to_le_bytes());
            for (node, secret) in &p.path_secrets {
                v.extend_from_slice(&node.to_le_bytes());
                v.extend_from_slice(secret);
            }
        }
        None => v.push(0),
    }
    opt(&mut v, &k.sender_root);
    opt(&mut v, &k.init_secret);
    opt(&mut v, &k.joiner_secret);
    v.extend_from_slice(&k.cth);
    v.extend_from_slice(&k.tip_hash);
    opt(&mut v, &ck.genesis);
    v.push(k.removed_me as u8);
    let mut removed: Vec<&[u8; 32]> = k.removed_devices.iter().collect();
    removed.sort();
    v.extend_from_slice(&(removed.len() as u32).to_le_bytes());
    for d in removed {
        v.extend_from_slice(d);
    }
    v
}

/// Exact-consumption decode: an unknown version, a truncated or over-long blob all fail closed.
fn decode_keying_checkpoint(b: &[u8]) -> Option<KeyingCheckpoint> {
    struct R<'a>(&'a [u8]);
    impl<'a> R<'a> {
        fn take(&mut self, n: usize) -> Option<&'a [u8]> {
            if self.0.len() < n {
                return None;
            }
            let (a, rest) = self.0.split_at(n);
            self.0 = rest;
            Some(a)
        }
        fn u8(&mut self) -> Option<u8> {
            self.take(1).map(|b| b[0])
        }
        fn u32(&mut self) -> Option<u32> {
            Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
        }
        fn u64(&mut self) -> Option<u64> {
            Some(u64::from_le_bytes(self.take(8)?.try_into().ok()?))
        }
        fn arr(&mut self) -> Option<[u8; 32]> {
            self.take(32)?.try_into().ok()
        }
        fn opt(&mut self) -> Option<Option<[u8; 32]>> {
            match self.u8()? {
                0 => Some(None),
                1 => Some(Some(self.arr()?)),
                _ => None,
            }
        }
    }
    let mut r = R(b);
    if r.u8()? != KEYING_CHECKPOINT_V1 {
        return None;
    }
    let epoch = r.u64()?;
    let tree_len = r.u32()? as usize;
    let tree = treekem::RatchetTree::from_bytes(r.take(tree_len)?).ok()?;
    let my_private = match r.u8()? {
        0 => None,
        1 => {
            let leaf_index = r.u32()?;
            let mut p = treekem::TreePrivate::new(leaf_index, r.arr()?);
            for _ in 0..r.u32()? {
                let node = r.u32()?;
                p.path_secrets.insert(node, r.arr()?);
            }
            Some(p)
        }
        _ => return None,
    };
    let sender_root = r.opt()?;
    let init_secret = r.opt()?;
    let joiner_secret = r.opt()?;
    let cth = r.arr()?;
    let tip_hash = r.arr()?;
    let genesis = r.opt()?;
    let removed_me = match r.u8()? {
        0 => false,
        1 => true,
        _ => return None,
    };
    let mut removed_devices = std::collections::HashSet::new();
    for _ in 0..r.u32()? {
        removed_devices.insert(r.arr()?);
    }
    if !r.0.is_empty() {
        return None;
    }
    Some(KeyingCheckpoint {
        state: KeyingState {
            epoch,
            tree,
            my_private,
            sender_root,
            init_secret,
            joiner_secret,
            cth,
            tip_hash,
            removed_me,
            removed_devices,
        },
        genesis,
    })
}

/// `hash(32) ‖ parent(32) ‖ epoch(8) ‖ new_leaf(32) ‖ entropy(32)`.
fn encode_own_build(hash: &[u8; 32], b: &OwnBuild) -> Vec<u8> {
    let mut v = Vec::with_capacity(136);
    v.extend_from_slice(hash);
    v.extend_from_slice(&b.parent);
    v.extend_from_slice(&b.epoch.to_le_bytes());
    v.extend_from_slice(&b.new_leaf);
    v.extend_from_slice(&b.entropy);
    v
}

fn decode_own_build(b: &[u8]) -> Option<([u8; 32], OwnBuild)> {
    if b.len() != 136 {
        return None;
    }
    Some((
        b[0..32].try_into().ok()?,
        OwnBuild {
            parent: b[32..64].try_into().ok()?,
            epoch: u64::from_le_bytes(b[64..72].try_into().ok()?),
            new_leaf: b[72..104].try_into().ok()?,
            entropy: b[104..136].try_into().ok()?,
        },
    ))
}

/// Is the Welcome keyed to `tip` superseded by my checkpoint — i.e. is everything it could give me
/// already behind (or exactly at) the state I continue from? Such a Welcome is an old epoch's
/// `joiner_secret` and nothing else, so it is wiped, and refused if it is delivered again.
///
/// One exception keeps the existing fork heal working: while my checkpoint sits on a genesis that
/// is NOT the elected one, a Welcome onto the elected genesis is my door to the branch the fleet is
/// on, whatever its epoch (`mls_refresh_keying` FORK HEALING issues exactly that).
///
/// `winner` caches the genesis election across calls (it is only consulted for a Welcome that is
/// behind the checkpoint, and costs a pass over the commit set).
fn keying_welcome_superseded(
    shadow: &ShadowTree,
    winner: &mut Option<Option<[u8; 32]>>,
    tip: &[u8; 32],
    w: &ShadowWelcome,
) -> bool {
    let Some(ck) = &shadow.checkpoint else { return false };
    if !(w.epoch < ck.state.epoch || *tip == ck.state.tip_hash) {
        return false;
    }
    let winner = *winner.get_or_insert_with(|| keying_winning_genesis(shadow).map(|(h, _)| h));
    let my_genesis = keying_genesis_of(shadow, ck.state.tip_hash).or(ck.genesis);
    if winner.is_some() && winner != my_genesis && keying_genesis_of(shadow, *tip) == winner {
        return false;
    }
    true
}

/// Wipe what the checkpoint supersedes: Welcomes behind it and own build records at or below it.
/// Also run after a restore, so an older blob cannot put a wiped secret back (§6.3-5).
fn keying_prune_superseded(shadow: &mut ShadowTree) {
    let Some(floor) = shadow.checkpoint.as_ref().map(|ck| ck.state.epoch) else { return };
    shadow.own_builds.retain(|_, b| b.epoch > floor);
    let mut winner = None;
    let dead: Vec<[u8; 32]> = shadow
        .my_welcomes
        .iter()
        .filter(|(tip, w)| keying_welcome_superseded(shadow, &mut winner, tip, w))
        .map(|(tip, _)| *tip)
        .collect();
    for tip in dead {
        shadow.my_welcomes.remove(&tip); // wiped by `Drop for ShadowWelcome`
    }
}

/// Advance the checkpoint to where the last replay says it may go, then wipe what it supersedes.
/// The replay decides (see [`replay_walk`]): only a winning path at least [`KEYING_FINAL_DEPTH`]
/// states long yields a candidate, so a new circle or a fresh Welcome keeps today's behaviour —
/// every entry point retained — for its first epochs. Idempotent; a no-op when nothing moved.
fn keying_checkpoint_pass(shadow: &mut ShadowTree, my_device_seed: Option<[u8; 32]>) {
    if keying_legacy_mode() {
        return;
    }
    let (_, candidate, void) = mls_replay_outcome(shadow, my_device_seed);
    if shadow.is_v2 {
        keying_v2::note_void(shadow, &void);
    }
    if let Some(next) = candidate {
        if shadow.checkpoint.as_ref().map(|ck| ck.state.tip_hash) != Some(next.state.tip_hash) {
            shadow.checkpoint = Some(next); // the old one wipes itself (`Drop for KeyingState`)
            // The memo still holds the states of the walk that led here — among them epochs the
            // checkpoint has now passed, with the leaf and path secrets of that time. They are
            // only a cache: drop them (each wipes itself) so "wiped at the checkpoint" is true of
            // memory too, not just of the next saved blob.
            shadow.replay_memo.lock().unwrap_or_else(|e| e.into_inner()).clear();
        }
    }
    keying_prune_superseded(shadow);
}

/// The §7.2 all-joined gate: every device leaf in the CURRENT tree has broadcast a join ack. A
/// device that never fetched its Welcome (and so never joined) keeps this false, so it can never
/// strand the circle in the flipped state. Empty tree ⇒ false.
fn keying_all_joined(shadow: &ShadowTree, tree: &treekem::RatchetTree) -> bool {
    let leaves = tree_leaf_device_ids(tree);
    !leaves.is_empty() && leaves.iter().all(|d| shadow.joined.contains(d))
}

/// The join-ack signing preimage: `domain ‖ genesis_hash ‖ device_id`.
fn keying_join_payload(genesis_hash: &[u8; 32], device_id: &[u8; 32]) -> Vec<u8> {
    let mut v = Vec::with_capacity(20 + 64);
    v.extend_from_slice(b"haven-mls-join-v1");
    v.extend_from_slice(genesis_hash);
    v.extend_from_slice(device_id);
    v
}

/// Emit my join ack for the winning genesis (§7.2), and mark myself joined locally, once I can
/// DERIVE the current epoch. The ack is keyed by the (public) genesis hash — a stable per-group
/// anchor all members agree on — but M4 attests on "I can replay to an active deriving membership,"
/// not "I hold the genesis Welcome," so a device that entered mid-life (or re-entered as a sleeper,
/// §5.5) via a self-contained Welcome — and so holds no GENESIS Welcome — can still join the gate.
/// `None` if there is no genesis, I can't derive the epoch, or I have no device identity.
// Production signs the ack outside the engine lock via the two halves below; this joined form
// remains for the verbatim pre-refactor bundle builder the golden test compares against.
#[cfg(test)]
fn keying_emit_join(st: &mut NetState, idx: usize) -> Option<Vec<u8>> {
    keying_emit_join_plan(st, idx).map(|(gh, seed)| keying_join_wire(&gh, &seed))
}

/// The state half of [`keying_emit_join`]: decides whether I attest (and records my own join) and
/// returns what the ack signs over — (winning genesis hash, my device seed). The signature itself is
/// [`keying_join_wire`], a pure function, so a bundle can sign it with the engine lock released.
fn keying_emit_join_plan(st: &mut NetState, idx: usize) -> Option<([u8; 32], [u8; 32])> {
    if !st.mls_keying || keying_v2::v1_suppressed(st, idx) {
        return None; // join acks only flow once keying is switched on — OFF stays byte-identical to M2
    }
    let circle_id = st.circles[idx].id.clone();
    let seed = st.device.as_ref().map(|d| d.secret_seed())?;
    let shadow = st.shadow_trees.get(&circle_id)?;
    let (gh, _) = keying_winning_genesis(shadow)?;
    // I attest only if I can actually derive the live epoch (active member, not removed) — via the
    // genesis Welcome OR a self-contained mid-chain / re-entry Welcome.
    let can_derive = mls_replay(shadow, Some(seed))
        .map(|s| s.my_private.is_some() && s.sender_root.is_some())
        .unwrap_or(false);
    if !can_derive {
        return None;
    }
    let did = st.device.as_ref()?.public().node_id_bytes();
    st.shadow_trees.get_mut(&circle_id)?.joined.insert(did);
    Some((gh, seed))
}

/// The signed join-ack wire for genesis `gh`, from my device seed. Pure (hybrid signature, the
/// deterministic ML-DSA variant) — no engine state.
fn keying_join_wire(gh: &[u8; 32], seed: &[u8; 32]) -> Vec<u8> {
    let signer = Identity::from_seed(seed);
    let did = signer.public().node_id_bytes();
    let sig = signer.sign(&keying_join_payload(gh, &did));
    let mut body = Vec::with_capacity(64 + sig.len());
    body.extend_from_slice(gh);
    body.extend_from_slice(&did);
    body.extend_from_slice(&sig);
    tagged(TAG_MLS_JOIN, &body)
}

/// Ingest a join ack (§7.2): verify the device's signature against its authorized bundle and record
/// it joined. SHADOW-lane: never touches content, returns `false`. Malformed / unauthorized / bad
/// signature are all ignored harmlessly (the legacy-peer contract).
fn receive_mls_join(st: &mut NetState, idx: usize, body: &[u8]) -> Result<bool, HavenError> {
    if !circle_is_mls_capable(st, idx) || body.len() < 64 || keying_v2::v1_suppressed(st, idx) {
        return Ok(false);
    }
    let gh: [u8; 32] = body[0..32].try_into().unwrap();
    let did: [u8; 32] = body[32..64].try_into().unwrap();
    let sig = &body[64..];
    let did_hex = hex(&did);
    let Some(bundle) = resolve_shadow_sender_ref(st, idx, &did_hex) else {
        TREE_RETRYABLE.with(|f| f.set(true));
        return Ok(false);
    };
    // Already recorded exactly: applying it again changes nothing and answers `false` whatever its
    // signature says — so skip the hybrid verify. Peers re-send their join ack in every bundle.
    if st
        .shadow_trees
        .get(&st.circles[idx].id)
        .is_some_and(|sh| sh.joined.contains(&did) && sh.joined_genesis.get(&did) == Some(&gh))
    {
        return Ok(false);
    }
    if bundle.verify(&keying_join_payload(&gh, &did), sig).is_err() {
        return Ok(false);
    }
    let circle_id = st.circles[idx].id.clone();
    let gid = circle_id.as_bytes().to_vec();
    let shadow = st.shadow_trees.entry(circle_id).or_insert_with(|| ShadowTree::new(gid));
    shadow.joined.insert(did);
    shadow.joined_genesis.insert(did, gh);
    Ok(false)
}

/// Author a creator/admin Remove commit that re-keys the tree so the removed device is cut off
/// (§4.3): a chained Remove+UpdatePath at the next epoch. Returns `false` (no-op) if I'm not an
/// active member, not authorized (creator/admin — or removing my own leaf, always allowed), or the
/// circle isn't running the tree. The removed device cannot derive the new `commit_secret` (its leaf
/// is excluded from the path encryption) so it cannot open any content sealed at the new epoch.
fn mls_build_remove(st: &mut NetState, idx: usize, removed_leaves: &[u32]) -> bool {
    if removed_leaves.is_empty() {
        return false;
    }
    let circle_id = st.circles[idx].id.clone();
    let gid = circle_id.as_bytes().to_vec();
    let Some(seed) = st.device.as_ref().map(|d| d.secret_seed()) else { return false };
    let signer = Identity::from_seed(&seed);
    let Some(shadow) = st.shadow_trees.get(&circle_id) else { return false };
    let Some(cur) = mls_replay(shadow, Some(seed)) else { return false };
    let Some(mp) = &cur.my_private else { return false }; // I must be an active member
    let Some(init) = cur.init_secret else { return false };
    if keying_already_authored_on(shadow, &cur) {
        return false; // one own commit per tip (see `keying_already_authored_on`)
    }
    let my_leaf = mp.leaf_index;
    // Authority: I must be the creator/an admin, OR every removed leaf is my OWN account's (self-
    // removal / leave, always allowed). Accounts come from the tree's leaf credentials, so this is
    // checked against the same verified chain receivers use.
    let my_account = st.me().node_id_bytes();
    let removed_accounts: Vec<Option<[u8; 32]>> = removed_leaves
        .iter()
        .map(|li| {
            cur.tree
                .leaf(*li)
                .and_then(|l| DeviceCredential::from_bytes(&l.device_credential).ok().map(|c| c.account_id))
        })
        .collect();
    let authorized = match circle_admin_set(st, idx) {
        Some(admins) if admins.contains(&my_account) => true,
        _ => removed_accounts.iter().all(|a| *a == Some(my_account)),
    };
    if !authorized {
        return false;
    }
    let next = cur.epoch + 1;
    let (new_leaf, entropy) = keying_new_update_material(&seed, &gid, next);
    let Some(cred) = cur.tree.leaf(my_leaf).map(|l| l.device_credential.clone()) else { return false };
    let props: Vec<treekem::Proposal> = removed_leaves
        .iter()
        .map(|li| treekem::build_remove_proposal(&gid, next, my_leaf, *li, |m| signer.sign(m)))
        .collect();
    let build = match treekem::build_commit(
        &cur.tree,
        &gid,
        next,
        cur.tip_hash,
        &cur.cth,
        &init,
        my_leaf,
        props,
        Some((&new_leaf, &cred, &entropy)),
        |m| signer.sign(m),
        |m| signer.sign(m),
    ) {
        Ok(b) => b,
        Err(_) => return false,
    };
    let cbytes = build.commit.to_bytes();
    let ch = treekem::commit_hash(&cbytes);
    let shadow = st.shadow_trees.get_mut(&circle_id).unwrap();
    if shadow.commits.contains_key(&ch) {
        return false; // already authored (idempotent)
    }
    shadow.commits.insert(ch, cbytes.clone());
    shadow.emit_cache.push(tagged(TAG_MLS_COMMIT, &cbytes));
    keying_record_own_build(shadow, ch, cur.tip_hash, next, new_leaf, entropy);
    keying_wipe_material(new_leaf, entropy);
    // A Remove re-keys the committer's own leaf too, so it resets the PCS window (§6.4): the leaf
    // was just refreshed — the periodic leaf Update shouldn't also fire this bundle.
    st.circles[idx].rotated_at = now_secs();
    true
}

// ═══════════════════════════════════════════════════════════════════════════════════════════
// MLS M4 — offline / mid-chain Welcomes + roster→Add/Remove automation
// (docs/TREEKEM-DESIGN.md §4.2 Add, §4.3 Remove, §4.4/§5.5 Welcome + sleeper re-entry, §9 row M4).
//
// This is the roster INTEGRATION: `register_device`/revocation, which already drive today's
// sender-keys `rotate_epoch`, now ALSO drive the tree — the creator chains an Add+Welcome for a
// newly-authorized device (entering it at the LIVE epoch, not a superseding genesis) and an
// authority-checked Remove for a revoked one. All of it is GATED: it fires only for a circle with
// the keying switch ON that is fully-MLS-capable and has a live tree; an OFF / shadow / non-capable
// circle is byte-identical to before (M3). Idempotent + crash-safe: it is recomputed each bundle
// from verified state (the "absence is never information" discipline), never edge-triggered.
// ═══════════════════════════════════════════════════════════════════════════════════════════

/// True iff I am the tree's committing authority (the elected creator) for this circle AND the
/// keying switch is ON — the gate on every M4 automation write. Only the creator maintains the tree
/// (chained Add/Remove), so two admins never race concurrent membership commits (§4.1 election).
fn mls_am_committer(st: &NetState, idx: usize) -> bool {
    st.mls_keying && circle_is_mls_capable(st, idx) && am_shadow_creator(st, idx)
}

/// Build one chained Add+Welcome commit admitting `new_devices` (bundle + credential) to the LIVE
/// tree at the next epoch (§4.2): the creator adds each device's leaf, re-keys its own path, and
/// Welcomes each newcomer a SELF-CONTAINED Welcome (GroupInfo epoch n + the tree blob) so the
/// joiner enters at epoch n WITHOUT replaying the chain — the replacement for M3's superseding
/// genesis. The added leaf secrets are random and recorded in `assigned_leaves`; the commit's own
/// inputs are recorded in `own_builds`, so a replay of this own commit reproduces identical state. No-op (returns false) if I'm not the
/// committer, can't derive the epoch, or the build fails.
fn mls_grow_tree(st: &mut NetState, idx: usize, new_devices: &[(HavenId, DeviceCredential)]) -> bool {
    if new_devices.is_empty() || !mls_am_committer(st, idx) {
        return false;
    }
    let circle_id = st.circles[idx].id.clone();
    let gid = circle_id.as_bytes().to_vec();
    let Some(seed) = st.device.as_ref().map(|d| d.secret_seed()) else { return false };
    let signer = Identity::from_seed(&seed);
    let Some(shadow) = st.shadow_trees.get(&circle_id) else { return false };
    let Some(cur) = mls_replay(shadow, Some(seed)) else { return false };
    let Some(mp) = &cur.my_private else { return false }; // I must be an active member to commit
    let Some(init) = cur.init_secret else { return false };
    if keying_already_authored_on(shadow, &cur) {
        return false; // one own commit per tip (see `keying_already_authored_on`)
    }
    let my_leaf = mp.leaf_index;
    let next = cur.epoch + 1;

    // One Add proposal per new device; the leaf secret is derived from MY secret root (I generate it
    // and deliver it in the Welcome), so a device can't be admitted with a key it doesn't receive.
    let mut adds: Vec<treekem::Proposal> = Vec::with_capacity(new_devices.len());
    let mut joiners: Vec<(HavenId, [u8; 32])> = Vec::with_capacity(new_devices.len()); // (bundle, leaf_secret)
    for (bundle, cred) in new_devices {
        let ls = keying_new_leaf_secret(Some(shadow), &seed, &gid, &bundle.node_id_bytes());
        let kp = treekem::node_keypair_from_path_secret(&ls);
        let payload = treekem::leaf_binding_payload(&gid, &kp.kem_x, &kp.kem_pq);
        let leaf = treekem::LeafNode {
            leaf_kem_x: kp.kem_x,
            leaf_kem_pq: kp.kem_pq,
            device_credential: cred.to_bytes(),
            leaf_binding_sig: signer.sign(&payload),
        };
        adds.push(treekem::build_add_proposal(&gid, next, my_leaf, leaf, |m| signer.sign(m)));
        joiners.push((bundle.clone(), ls));
    }
    let (new_leaf, entropy) = keying_new_update_material(&seed, &gid, next);
    let Some(cred) = cur.tree.leaf(my_leaf).map(|l| l.device_credential.clone()) else { return false };
    let build = match treekem::build_commit(
        &cur.tree, &gid, next, cur.tip_hash, &cur.cth, &init, my_leaf, adds,
        Some((&new_leaf, &cred, &entropy)), |m| signer.sign(m), |m| signer.sign(m),
    ) {
        Ok(b) => b,
        Err(_) => return false,
    };
    let cbytes = build.commit.to_bytes();
    let ch = treekem::commit_hash(&cbytes);
    let tree_bytes = build.tree.to_bytes();
    let joiner_secret = build.schedule.joiner_secret;
    let cth = build.confirmed_transcript_hash;
    // A Welcome per newcomer: self-contained (carries the tree blob + epoch n context) so a joiner —
    // or a sleeper past the TTL — enters at epoch n without the chain (§4.2/§5.5).
    let mut welcome_wires: Vec<Vec<u8>> = Vec::new();
    for (bundle, ls) in &joiners {
        // The leaf index the Add placed this device at, located by its (unique) leaf key.
        let kp = treekem::node_keypair_from_path_secret(ls);
        let Some(li) = build.tree.slots.iter().enumerate().find_map(|(i, s)| match s {
            treekem::TreeSlot::Leaf(l) if l.leaf_kem_x == kp.kem_x => Some((i / 2) as u32),
            _ => None,
        }) else { continue };
        let w = ShadowWelcome {
            epoch: next,
            leaf_index: li,
            joiner_secret,
            leaf_secret: *ls,
            cth,
            tree_bytes: tree_bytes.clone(),
        };
        let plaintext = encode_shadow_welcome(&ch, &w);
        let group = Group::new("mls-welcome", vec![bundle.clone()]);
        if let Ok(env) = seal_bytes(&signer, &group, &plaintext) {
            welcome_wires.push(tagged(TAG_MLS_WELCOME, &env.to_bytes()));
        }
    }
    let shadow = st.shadow_trees.get_mut(&circle_id).unwrap();
    if shadow.commits.contains_key(&ch) {
        return false; // already authored (idempotent across bundles)
    }
    shadow.commits.insert(ch, cbytes.clone());
    shadow.emit_cache.push(tagged(TAG_MLS_COMMIT, &cbytes));
    shadow.emit_cache.extend(welcome_wires);
    keying_record_own_build(shadow, ch, cur.tip_hash, next, new_leaf, entropy);
    keying_wipe_material(new_leaf, entropy);
    if !keying_legacy_mode() {
        for (bundle, ls) in &joiners {
            let id = bundle.node_id_bytes();
            shadow.assigned_leaves.insert(id, keying_wrap_assigned_leaf(&seed, &gid, &id, ls));
        }
    }
    // An Add re-keys the committer's own leaf (its UpdatePath rides the commit), so it resets the
    // PCS window (§6.4): the periodic leaf Update shouldn't also fire this same bundle.
    st.circles[idx].rotated_at = now_secs();
    true
}

/// Re-Welcome a device that is STILL in the tree but can no longer derive the live epoch — a sleeper
/// past the mailbox TTL whose chain was pruned and whose private tree state lapsed (§5.5). The
/// creator hands it a FRESH self-contained Welcome at the CURRENT epoch (the tree blob + the live
/// `joiner_secret` it already holds in its replay + the device's leaf secret, which the creator
/// stored when it assigned it — or re-derives from its seed for a leaf assigned before stage 1), so the sleeper jumps straight to the live epoch and reads
/// history from the ordinary re-seal backfill — no chain replay. No-op if I'm not the committer, the
/// device isn't a current tree leaf, or I can't derive the live epoch.
fn mls_rewelcome_device(st: &mut NetState, idx: usize, device_id: &[u8; 32]) -> bool {
    if !mls_am_committer(st, idx) {
        return false;
    }
    let circle_id = st.circles[idx].id.clone();
    let gid = circle_id.as_bytes().to_vec();
    let Some(seed) = st.device.as_ref().map(|d| d.secret_seed()) else { return false };
    let signer = Identity::from_seed(&seed);
    let Some(shadow) = st.shadow_trees.get(&circle_id) else { return false };
    let Some(cur) = mls_replay(shadow, Some(seed)) else { return false };
    let Some(joiner_secret) = cur.joiner_secret else { return false }; // I must derive the live epoch
    // The device must be a CURRENT leaf (still admitted), and its leaf key must match a secret I
    // assigned it — the same fail-closed binding the joiner re-checks (a revoked device is blanked).
    // Stored assignment first; the seed-derived one covers leaves assigned before stage 1.
    let mut known = keying_known_leaf_secrets(shadow, &seed, &gid, device_id);
    let found = known.iter().find_map(|ls| {
        let kp = treekem::node_keypair_from_path_secret(ls);
        cur.tree.slots.iter().enumerate().find_map(|(i, s)| match s {
            treekem::TreeSlot::Leaf(l)
                if i % 2 == 0 && l.leaf_kem_x == kp.kem_x && l.leaf_kem_pq[..] == kp.kem_pq[..] =>
            {
                Some((*ls, (i / 2) as u32))
            }
            _ => None,
        })
    });
    known.iter_mut().for_each(treekem::wipe_secret); // the candidates' heap copies
    let Some((ls, li)) = found else { return false };
    let Some(bundle) = mls_device_bundle(st, idx, device_id) else { return false };
    let w = ShadowWelcome {
        epoch: cur.epoch,
        leaf_index: li,
        joiner_secret,
        leaf_secret: ls,
        cth: cur.cth,
        tree_bytes: cur.tree.to_bytes(),
    };
    let plaintext = encode_shadow_welcome(&cur.tip_hash, &w);
    let group = Group::new("mls-welcome", vec![bundle]);
    let Ok(env) = seal_bytes(&signer, &group, &plaintext) else { return false };
    let shadow = st.shadow_trees.get_mut(&circle_id).unwrap();
    shadow.emit_cache.push(tagged(TAG_MLS_WELCOME, &env.to_bytes()));
    true
}

/// Resolve a device node id to its public bundle among the circle's authorized devices (mine or a
/// member's) — the seal target for a re-Welcome.
fn mls_device_bundle(st: &NetState, idx: usize, device_id: &[u8; 32]) -> Option<HavenId> {
    for (bundle, _) in shadow_device_leaves(st, idx) {
        if bundle.node_id_bytes() == *device_id {
            return Some(bundle);
        }
    }
    None
}

/// Reconcile the LIVE tree with the verified roster (§4.2/§4.3 roster automation), creator-driven and
/// recomputed each bundle. Adds authorized devices missing from the tree (chained Add+Welcome) and
/// Removes tree leaves whose device is no longer authorized (revoked) via the authority-checked
/// re-key. One structural change per call (Removes first, then Adds) — the sync loop converges over
/// successive bundles. Gated on `mls_am_committer`, so OFF/shadow/non-capable circles are untouched.
fn mls_sync_roster_to_tree(st: &mut NetState, idx: usize) {
    if !mls_am_committer(st, idx) {
        return;
    }
    let circle_id = st.circles[idx].id.clone();
    let Some(shadow) = st.shadow_trees.get(&circle_id) else { return };
    if shadow.my_genesis.is_none() {
        return; // no live tree yet — genesis builds first, growth follows
    }
    let seed = st.device.as_ref().map(|d| d.secret_seed());
    let Some(cur) = mls_replay(shadow, seed) else { return };
    let tree_devices: HashSet<[u8; 32]> = tree_leaf_device_ids(&cur.tree).into_iter().collect();
    let authorized = shadow_device_leaves(st, idx);
    let auth_ids: HashSet<[u8; 32]> = authorized.iter().map(|(b, _)| b.node_id_bytes()).collect();

    // REVOKED first: any tree leaf whose device is no longer authorized is Removed (re-key). This is
    // the revocation→Remove wiring; `mls_build_remove` enforces the same authority gate receivers do.
    let mut revoked_leaves: Vec<u32> = Vec::new();
    let mut revoked_accounts: HashSet<[u8; 32]> = HashSet::new();
    for (i, slot) in cur.tree.slots.iter().enumerate() {
        if i % 2 != 0 {
            continue;
        }
        if let treekem::TreeSlot::Leaf(l) = slot {
            if let Ok(c) = DeviceCredential::from_bytes(&l.device_credential) {
                if !auth_ids.contains(&c.device.node_id_bytes()) {
                    revoked_leaves.push((i / 2) as u32);
                    revoked_accounts.insert(c.account_id);
                }
            }
        }
    }
    if !revoked_leaves.is_empty() {
        if mls_build_remove(st, idx, &revoked_leaves) {
            // Keep membership consistent (§4.3): a member whose devices are ALL revoked has no remaining
            // authorized device — drop it from circle membership so the circle recomputes capability over
            // the members that remain (and the growth pass never tries to re-Add a device-less member).
            let still_authorized: HashSet<[u8; 32]> =
                shadow_device_leaves(st, idx).iter().map(|(_, cred)| cred.account_id).collect();
            for acct in &revoked_accounts {
                if !still_authorized.contains(acct) {
                    purge_member_from_circle(&mut st.circles[idx], &hex(acct));
                }
            }
        }
        return; // one structural change per call
    }

    // Then ADD authorized devices missing from the tree (the register_device→Add wiring) — but NEVER
    // a device that was deliberately Removed (removal-sticky): re-admitting a cut-off device is an
    // explicit act, not an automation side effect of it still lingering in a roster view.
    // The one exception is a WEB device: it is in `authorized` only while the circle allows web
    // devices, and it was Removed (if it was) because the circle stopped allowing them. The circle
    // saying yes again IS the explicit act, signed by whoever may decide.
    let missing: Vec<(HavenId, DeviceCredential)> = authorized
        .into_iter()
        .filter(|(b, cred)| {
            !tree_devices.contains(&b.node_id_bytes())
                && (cred.is_web() || !cur.removed_devices.contains(&b.node_id_bytes()))
        })
        .collect();
    if !missing.is_empty() {
        mls_grow_tree(st, idx, &missing);
    }
}

/// PCS leaf-Update cadence (§6.4) — the M5 headline. Piggybacks the `rotate_if_stale` chokepoint
/// (no new timer): when a LIVE MLS circle's weekly window elapses, the committer authors a LEAF-ONLY
/// Update commit — a fresh leaf secret + UpdatePath, NO membership proposals — at the next epoch.
/// This HEALS a past compromise of the committer's leaf: the fresh leaf secret is entropy an attacker
/// who exfiltrated the old tree state does not hold, so the fresh `commit_secret` it induces mixes
/// into `epoch_secret_{n+1}` and the stolen epoch-n state opens nothing from n+1 on (the PCS test).
///
/// Fires only on the FULL bundle that also re-seals my history under the new epoch (the caller gates
/// `full_bundle`), so a leaf Update never strands a relay-only reader — the exact reason
/// `rotate_if_stale` is the one safe rotation point. No-op (returns false) unless I am the committer,
/// the window has elapsed, the circle is actually LIVE (all-joined — in shadow mode content isn't
/// tree-keyed, so a leaf Update would heal nothing and just add epoch noise), and I can derive the
/// current epoch. The fresh leaf secret and entropy are RANDOM (stage 1) and recorded in `own_builds`
/// until the checkpoint passes them, so a replay reconstructs this own commit via
/// `keying_rebuild_own_commit` — and nothing about the new epoch is a function of the device seed.
fn mls_pcs_leaf_update(st: &mut NetState, idx: usize) -> bool {
    if !mls_am_committer(st, idx) {
        return false; // switch OFF / not capable / not the committer ⇒ inert (byte-identical to M4)
    }
    // Reuse the legacy rotation window + stamp: a roster Add/Remove already re-keyed my leaf and
    // stamped `rotated_at`, so the two paths never double-commit in one bundle.
    if !st.circles[idx].pcs_window_elapsed() {
        return false;
    }
    let circle_id = st.circles[idx].id.clone();
    let gid = circle_id.as_bytes().to_vec();
    let Some(seed) = st.device.as_ref().map(|d| d.secret_seed()) else { return false };
    let signer = Identity::from_seed(&seed);
    let Some(shadow) = st.shadow_trees.get(&circle_id) else { return false };
    let Some(cur) = mls_replay(shadow, Some(seed)) else { return false };
    if keying_already_authored_on(shadow, &cur) {
        return false; // one own commit per tip (see `keying_already_authored_on`)
    }
    // Only heal a circle that is actually LIVE-keying — shadow content isn't tree-keyed, so there is
    // nothing for a leaf Update to heal and advancing the shadow epoch would be pure noise.
    if !keying_all_joined(shadow, &cur.tree) {
        return false;
    }
    let Some(mp) = &cur.my_private else { return false }; // I must be an active member
    let Some(init) = cur.init_secret else { return false };
    let my_leaf = mp.leaf_index;
    let next = cur.epoch + 1;
    let (new_leaf, entropy) = keying_new_update_material(&seed, &gid, next);
    let Some(cred) = cur.tree.leaf(my_leaf).map(|l| l.device_credential.clone()) else { return false };
    // A LEAF-ONLY Update: empty proposal set, path = Some(fresh) ⇒ a fresh UpdatePath over my direct
    // path (§6.4). Every other member decrypts it and advances; the fresh leaf secret is the healing
    // entropy. `build_commit` already covers this shape (no dedicated helper needed).
    let build = match treekem::build_commit(
        &cur.tree, &gid, next, cur.tip_hash, &cur.cth, &init, my_leaf, vec![],
        Some((&new_leaf, &cred, &entropy)), |m| signer.sign(m), |m| signer.sign(m),
    ) {
        Ok(b) => b,
        Err(_) => return false,
    };
    let cbytes = build.commit.to_bytes();
    let ch = treekem::commit_hash(&cbytes);
    let shadow = st.shadow_trees.get_mut(&circle_id).unwrap();
    if shadow.commits.contains_key(&ch) {
        return false; // already authored (idempotent across bundles)
    }
    shadow.commits.insert(ch, cbytes.clone());
    shadow.emit_cache.push(tagged(TAG_MLS_COMMIT, &cbytes));
    keying_record_own_build(shadow, ch, cur.tip_hash, next, new_leaf, entropy);
    keying_wipe_material(new_leaf, entropy);
    // Stamp the window so the next bundle doesn't immediately re-Update — the weekly cadence.
    st.circles[idx].rotated_at = now_secs();
    true
}

/// The keying flip (§4.5) / park-resume (§7.3), recomputed every bundle and receive. Returns the
/// live content epoch when the circle is flipped (switch ON + fully-MLS-capable + all-joined + I can
/// derive the current epoch), else `None` (shadow or parked). When live it fills `my/peer_epoch_keys`
/// with the tree-derived, ACCOUNT-scoped sender keys under `MLS_EPOCH_BASE + tree_epoch`, so the
/// unchanged content path seals/opens under the tree — and it sets `Circle::mls_live_epoch`, which
/// the author + re-seal paths read. When NOT live it clears `mls_live_epoch`, so content reverts to
/// the legacy sender-keys epoch within one bundle (park). Idempotent: pure function of verified state.
fn mls_refresh_keying(st: &mut NetState, idx: usize) -> Option<u64> {
    // The v2 tree first: once it is all-joined it keys the content, and that is the moment the v1
    // tree is wiped (docs/formal/STAGE3-V2-TREE.md). Until then the v1 tree below carries on.
    if let Some(content_epoch) = keying_v2::refresh(st, idx) {
        return Some(content_epoch);
    }
    if keying_v2::v1_suppressed(st, idx) {
        // The v2 tree took over but cannot key right now (a device without a key package joined,
        // or a new leaf has not acked): the sender-keys lane carries the circle (§7.3 park).
        st.circles[idx].mls_live_epoch = None;
        return None;
    }
    let clear = |st: &mut NetState, idx: usize| {
        st.circles[idx].mls_live_epoch = None;
    };
    if !st.mls_keying || !circle_is_mls_capable(st, idx) {
        clear(st, idx);
        return None;
    }
    // Tree keying requires a circle whose authority root is established by its id (an owned circle).
    // Without one there are no admins, so `mls_build_remove` refuses and the roster→Remove wiring
    // (`mls_sync_roster_to_tree`) cannot cut a removed member's leaf — they would keep deriving epoch
    // keys and reading new content. A legacy/ownerless circle therefore stays on the KeyCommit path,
    // where removal rotates the epoch and cuts them off exactly as it does today.
    if circle_admin_set(st, idx).is_none() {
        clear(st, idx);
        return None;
    }
    let circle_id = st.circles[idx].id.clone();
    let gid = circle_id.as_bytes().to_vec();
    let seed = st.device.as_ref().map(|d| d.secret_seed());
    // Stage 1: this is the chokepoint every bundle and every tree envelope passes, so it is where
    // the checkpoint advances and superseded secrets are wiped.
    if let Some(shadow) = st.shadow_trees.get_mut(&circle_id) {
        keying_checkpoint_pass(shadow, seed);
    }
    let Some(shadow) = st.shadow_trees.get(&circle_id) else {
        clear(st, idx);
        return None;
    };
    let Some(cur) = mls_replay(shadow, seed) else {
        clear(st, idx);
        return None;
    };
    if !keying_all_joined(shadow, &cur.tree) {
        clear(st, idx);
        return None;
    }
    let Some(sender_root) = cur.sender_root else {
        clear(st, idx);
        return None;
    };
    let content_epoch = MLS_EPOCH_BASE + cur.epoch;
    // The TREE drives the epoch on a keying-live circle — `rotate_epoch` is gated off there — so this
    // is where "the epoch moved" actually happens for MLS, and it is the case that was stranding
    // peers: content sealed at N while a member who joined or advanced sits at N+1, holding envelopes
    // it can never open. Flag it so the client re-seals its history under the new epoch.
    if st.circles[idx].my_epoch < content_epoch && !st.circles[idx].my_epoch_keys.contains_key(&content_epoch) {
        st.circles[idx].epoch_moved = true;
    }
    let me_acct = st.me().node_id_bytes();
    // Derive the account-scoped content key for every account still present in the tree. Every member
    // holds the same `sender_root`, so every member computes the identical key for each account.
    for acct in tree_leaf_accounts(&cur.tree) {
        let key = treekem::sender_key(&sender_root, &acct, &gid, cur.epoch);
        st.circles[idx].set_tree_key(&acct, acct == me_acct, content_epoch, key);
    }
    st.circles[idx].mls_live_epoch = Some(content_epoch);
    // The content keys age out on the same window as the tree state (§6.2 "sender_key … same
    // 4-epoch window"). On the KeyCommit path `rotate_epoch` / `receive_key_commit` call the pruner;
    // on this path nothing did, so every tree-derived content key a device ever held stayed in its
    // state blob — which would make the checkpoint's deletion of old epoch secrets moot.
    st.circles[idx].prune_epoch_keys();
    // FORK HEALING (committer only). A JOIN ack names the genesis its sender is on; any admitted
    // device announcing a DIFFERENT genesis than my current tip's chain joined the LOSING branch of
    // a genesis election and holds a Welcome my epoch chain will never reach. It seals at its branch
    // epoch, I seal at mine, and both sides park each other's content forever — the gauntlet's
    // signature (one leg at 778, three at 777, every cross-account step red both ways).
    //
    // The M4 re-Welcome (`mls_rewelcome_device`) already hands a device a self-contained Welcome at
    // MY live epoch; it was only ever invoked manually, for sleepers. Fire it automatically here for
    // every join-acked device whose genesis disagrees with the winning one, and for any device whose
    // announced genesis I don't even hold. Once per divergent (device, genesis) sighting: the
    // re-Welcome rides the next sync bundle, the laggard's Welcome-first entry door then takes the
    // HIGHER epoch, and the fleet converges instead of splitting.
    if mls_am_committer(st, idx) {
        let winning = {
            let shadow = st.shadow_trees.get(&st.circles[idx].id.clone());
            shadow.and_then(keying_winning_genesis).map(|(h, _)| h)
        };
        if let Some(win) = winning {
            let divergent: Vec<[u8; 32]> = st
                .shadow_trees
                .get(&st.circles[idx].id.clone())
                .map(|sh| {
                    sh.joined_genesis
                        .iter()
                        .filter(|(_, gh)| **gh != win)
                        .map(|(did, _)| *did)
                        .collect()
                })
                .unwrap_or_default();
            for did in divergent {
                let cid = st.circles[idx].id.clone();
                let announced = st.shadow_trees.get(&cid).and_then(|sh| sh.joined_genesis.get(&did).copied());
                let Some(announced) = announced else { continue };
                if st.shadow_trees.get(&cid).is_some_and(|sh| sh.rewelcomed.contains(&(did, announced))) {
                    continue; // already healed this sighting — its ack just repeated
                }
                if mls_rewelcome_device(st, idx, &did) {
                    // Recorded only once a Welcome was actually issued: a heal that could not be built
                    // yet (the device not a leaf of my tree yet, my epoch not derivable) is retried.
                    if let Some(sh) = st.shadow_trees.get_mut(&cid) {
                        sh.rewelcomed.insert((did, announced));
                    }
                    // Record the heal against the winning tip so we do not re-emit every refresh:
                    // point the device at the genesis we just welcomed it toward.
                    if let Some(sh) = st.shadow_trees.get_mut(&st.circles[idx].id.clone()) {
                        sh.joined_genesis.insert(did, win);
                    }
                }
            }
        }
    }
    Some(content_epoch)
}

/// Apply a received key commit: store the epoch key (if new) and unlock any buffered events.
fn receive_key_commit(st: &mut NetState, idx: usize, body: &[u8]) -> Result<bool, HavenError> {
    let env = SealedEnvelope::from_bytes(body)
        .map_err(|e| HavenError::Invalid { msg: format!("bad commit: {e}") })?;
    let sender_hex = env.sender_hex();
    let me_hex = hex(&st.me().node_id_bytes());
    // On a web device, in a circle that has not allowed web devices: hold the commit unopened (see
    // `receive_locked`). Replayed from here when the circle's answer changes.
    if web_keys_held(st, idx) {
        park_pending_commit(&mut st.circles[idx], body);
        return Ok(false);
    }
    let Some((committer, committer_account_hex)) = resolve_committer(st, idx, &sender_hex, &me_hex) else {
        // Committer not resolvable YET (a new friend whose bundle/roster hasn't landed). Park it —
        // the mailbox already marked its key seen, so dropping it here lost the key until a resend.
        park_pending_commit(&mut st.circles[idx], body);
        return Ok(false);
    };
    // A WEB device has no say in a circle's keys unless the circle allows web devices. Devices of
    // one account converge on the larger of the keys they each mint, so without this a browser
    // could simply OFFER a key for the next epoch, have its account's other devices adopt it, and
    // read everything they then seal under it — leaving it out of the recipients would mean
    // nothing. Terminal, not parked: when the circle's answer changes it re-keys, and the browser
    // commits afresh.
    if device_is_web(st, &sender_hex) && !circle_allows_web(st, idx) {
        return Ok(false);
    }
    // Dual-open: try this DEVICE's key first (content sealed to my device bundle — Option 1), then fall
    // back to the ACCOUNT key (older account-sealed content, or peers who don't know my roster yet). On a
    // SEEDLESS device the account arm is simply ABSENT (`me_secret` is `None`) — everything relevant is
    // sealed to its device bundle (C), so device-only opening is complete (§2.2 E).
    let openers = commit_openers(st);
    let digest = if recv_ctx_active() { *blake3::hash(body).as_bytes() } else { [0u8; 32] };
    // A parked commit replayed by a drain inside `receive`: open it with the lock RELEASED instead
    // (re-park now, replay once the result is memoized — see `RecvCtx`).
    if defer_commit_open(&openers, &committer, &env, &digest) {
        park_pending_commit(&mut st.circles[idx], body);
        note_deferred(&st.circles[idx].id, None);
        return Ok(false);
    }
    let opened = openers.iter().find_map(|me| open_key_commit_memo(me, &committer, &env, &digest));
    let Some(opened) = opened else {
        return Ok(false); // not addressed to me, or I was excluded from this epoch
    };
    // Circle binding (formal model P4, docs/formal): the commit's signed-and-sealed payload names the
    // circle it was minted for. The envelope signature does not cover that id (it is inside the
    // ciphertext), and `idx` is only where the bytes ARRIVED — which a relay or any member of two
    // circles controls. Without this, a genuine commit copied into another circle's mailbox filed its
    // key under the wrong circle. Terminal, not parked: it can never become valid here.
    if opened.circle_id != st.circles[idx].id {
        return Ok(false);
    }
    let is_new;
    {
        let c = &mut st.circles[idx];
        if committer_account_hex == me_hex {
            // OWN-DEVICE convergence — my own account key OR one of my authorized devices (seed-drop S3).
            // `ensure_epoch` mints a RANDOM key per epoch on each device, so my iPhone and Mac each
            // generated a DIFFERENT key for the same circle+epoch. Converge on the numerically-larger
            // key (both devices pick the SAME winner independently) and RETAIN the loser as an alt so
            // events my sibling sealed pre-convergence still open. Re-applying a known key is a
            // reported no-op — see `converge_epoch_key`.
            let mut primary = c.my_epoch_keys.get(&opened.epoch).copied();
            let alts = c.my_epoch_keys_alt.entry(opened.epoch).or_default();
            is_new = converge_epoch_key(&mut primary, alts, opened.epoch_key);
            if let Some(k) = primary {
                c.my_epoch_keys.insert(opened.epoch, k);
            }
            if opened.circle_secret != [0u8; 32]
                && (c.my_circle_secret == [0u8; 32] || opened.circle_secret > c.my_circle_secret)
            {
                c.my_circle_secret = opened.circle_secret;
            }
            if opened.epoch > c.my_epoch {
                c.my_epoch = opened.epoch;
            }
        } else {
            // A contact's epoch key, stored under their ACCOUNT (whether they committed under their
            // account key or an authorized device) — the same slot the read path looks up by the
            // event's author. Since device-signed commits (S3), a contact's OWN devices routinely
            // mint different keys for the same (account, epoch), and BOTH commits sit in the
            // content-addressed mailbox forever. The old last-writer-wins insert flipped this slot on
            // every re-offer — each flip reported "state changed", which the relay-hosting Mac
            // amplified into an endless re-ingest storm — and left every replica holding whichever
            // key it happened to apply last. Converge exactly like the own-device path: larger key
            // wins the primary (the committer's own devices agree on the same winner and seal future
            // content under it), losers are retained as alts so pre-convergence seals still open.
            let slot = (committer_account_hex.clone(), opened.epoch);
            let mut primary = c.peer_epoch_keys.get(&slot).copied();
            let alts = c.peer_epoch_keys_alt.entry(slot.clone()).or_default();
            is_new = converge_epoch_key(&mut primary, alts, opened.epoch_key);
            if let Some(k) = primary {
                c.peer_epoch_keys.insert(slot, k);
            }
            // The committer's stable circle secret (opaque storage-prefix derivation). Converge by
            // the same larger-wins rule the account's own devices use for their secret — a plain
            // overwrite flip-flopped between two devices' secrets on every competing commit.
            if opened.circle_secret != [0u8; 32] {
                match c.peer_circle_secrets.get(&committer_account_hex) {
                    Some(cur) if *cur >= opened.circle_secret => {}
                    _ => {
                        c.peer_circle_secrets.insert(committer_account_hex.clone(), opened.circle_secret);
                    }
                }
            }
        }
        c.prune_epoch_keys(); // bounded forward secrecy: drop stale keys
    }
    if is_new {
        drain_pending(st, idx); // a newly-learned key may unlock events that arrived early
    }
    Ok(is_new)
}

/// Max parked key commits per circle. Commits are one per (committer device, epoch), so even a large
/// circle's worth of not-yet-known joiners fits; evict-oldest like `park_pending`.
const PENDING_COMMIT_CAP: usize = 64;

/// Park a key commit (untagged body) whose committer isn't resolvable yet (capped + de-duped).
fn park_pending_commit(c: &mut Circle, body: &[u8]) {
    if c.pending_commit.iter().any(|p| p == body) {
        return;
    }
    if c.pending_commit.len() >= PENDING_COMMIT_CAP {
        c.pending_commit.remove(0);
    }
    c.pending_commit.push(body.to_vec());
}

/// Replay parked key commits after the circle learned a member / roster. Still-unresolvable ones go
/// straight back into the buffer (`receive_key_commit` re-parks them); ones whose committer is now
/// known but that don't open for me are dropped (terminal). A newly-applied key drains `pending_epoch`
/// inside `receive_key_commit`. Returns whether any key was newly learned.
fn drain_pending_commits(st: &mut NetState, idx: usize) -> bool {
    let pending = std::mem::take(&mut st.circles[idx].pending_commit);
    let mut learned = false;
    let _drain = DrainScope::enter();
    for raw in pending {
        if let Ok(true) = receive_key_commit(st, idx, &raw) {
            learned = true;
        }
    }
    learned
}

/// Park an epoch-sealed envelope in the circle's durable pending buffer (capped + de-duped).
/// EVICT-OLDEST when full: the old `if len < 512` drop-NEWEST policy guaranteed that once a
/// circle wedged at cap (hundreds of permanently-dead entries starved by epoch-key skew — the
/// live field state of both stuck DM circles), every FRESH event — the DM just sent, whose key
/// commit lands seconds later — was the one silently discarded, while its mailbox key was still
/// marked seen: deterministic permanent loss of exactly the newest content.
fn park_pending(c: &mut Circle, body: &[u8], parsed: Option<ParsedEpoch>) {
    // De-dupe by digest where both sides have one (a drain re-parks up to 512 entries against each
    // other); byte comparison otherwise. Same answer either way.
    let dup = match &parsed {
        Some(n) => c.pending_epoch.iter().any(|p| match &p.parsed {
            Some(q) => q.digest == n.digest,
            None => p.raw == body,
        }),
        None => c.pending_epoch.iter().any(|p| p.raw == body),
    };
    if dup {
        return;
    }
    if c.pending_epoch.len() >= 512 {
        c.pending_epoch.remove(0);
    }
    c.pending_epoch.push(ParkedEpoch { raw: body.to_vec(), parsed });
}

/// An epoch envelope decoded once, with the digest of its bytes (the receive memo's body key).
///
/// Decoding is NOT cheap: the legacy JSON container spells ~3.6 KB of bytes as ~12 KB of decimal
/// arrays — ~35 µs per envelope in a release build, and many times that unoptimized. The receive path
/// used to decode each envelope under the engine lock, and every drain re-decoded the WHOLE parked
/// buffer (twice: replay + fossil GC) — per key commit, per tree envelope, per roster. So an envelope
/// is decoded once, outside the lock where it arrives, and a parked one keeps its decode.
#[derive(Clone)]
struct ParsedEpoch {
    env: Arc<EpochEnvelope>,
    digest: [u8; 32],
}

impl ParsedEpoch {
    /// `digest` is BLAKE3 over the TAGGED envelope (`TAG_EPOCH_EVENT ‖ body`) — the very hash `receive`
    /// already takes for its re-delivery filter, so an arriving envelope is hashed once.
    fn parse(body: &[u8]) -> Result<Self, HavenError> {
        let mut h = blake3::Hasher::new();
        h.update(&[TAG_EPOCH_EVENT]);
        h.update(body);
        Self::parse_with_digest(body, *h.finalize().as_bytes())
    }

    fn parse_with_digest(body: &[u8], digest: [u8; 32]) -> Result<Self, HavenError> {
        let env = EpochEnvelope::from_bytes(body)
            .map_err(|e| HavenError::Invalid { msg: format!("bad epoch envelope: {e}") })?;
        Ok(Self { env: Arc::new(env), digest })
    }
}

/// One parked epoch envelope: the bytes (what persists and what is replayed) and their decode (`None`
/// only if they never decoded — replay then drops them exactly as a failed decode always did).
struct ParkedEpoch {
    raw: Vec<u8>,
    parsed: Option<ParsedEpoch>,
}

impl ParkedEpoch {
    fn from_raw(raw: Vec<u8>) -> Self {
        let parsed = ParsedEpoch::parse(&raw).ok();
        Self { raw, parsed }
    }
}

/// Apply (or buffer, if its epoch key hasn't arrived yet) an epoch-sealed event.
///
/// `pre` is the envelope already decoded (outside the lock, or when it was parked); `None` decodes here.
fn receive_epoch_event(st: &mut NetState, idx: usize, body: &[u8], pre: Option<ParsedEpoch>) -> Result<bool, HavenError> {
    let parsed = match pre {
        Some(p) => p,
        None => ParsedEpoch::parse(body)?,
    };
    let env: &EpochEnvelope = &parsed.env;
    // Circle binding (formal model P4, docs/formal): the signed envelope names its circle, and the
    // event key is derived from that name — but the key is looked up by where the bytes ARRIVED. An
    // event sealed for another circle must not be accepted (or parked) here, or a post made to one
    // circle could be replayed into another circle a reader shares with its author.
    if env.circle_id != st.circles[idx].id {
        return Ok(false);
    }
    let sender_hex = env.sender_hex();
    let me_hex = hex(&st.me().node_id_bytes());
    let (sender, expected_author) = resolve_epoch_sender(st, idx, &sender_hex, &me_hex);
    let Some(sender) = sender else {
        // Unknown sender — most often a member's authorized device whose signed ROSTER hasn't
        // reached us yet (multi-device roster lag). Previously we DROPPED here; combined with the
        // mailbox marking the key seen at fetch time, the event was then lost forever even after we
        // learned their roster. Buffer it instead — `verify_and_store_roster`/import drains pending,
        // so once the roster arrives the event is recovered. (A genuinely-removed sender's event
        // simply never opens and ages out of the buffer.)
        let c = &mut st.circles[idx];
        park_pending(c, body, Some(parsed.clone()));
        return Ok(false);
    };
    // The epoch key is keyed by the ACCOUNT (the committer), not the signing device — so a device-signed
    // event (S1) looks up under its account (`expected_author`), the same slot the account's key commit
    // filled. For a member's own account key or my own device this is unchanged (account == sender / me).
    let key_author_hex = expected_author.as_deref().unwrap_or(&me_hex);
    let Some(key) = st.circles[idx].key_for(&me_hex, key_author_hex, env.epoch) else {
        // Epoch key not learned yet — buffer (capped + de-duped); a later key commit unlocks it.
        let c = &mut st.circles[idx];
        park_pending(c, body, Some(parsed.clone()));
        return Ok(false);
    };
    // A parked event replayed by a drain inside `receive`: verify + decrypt it with the lock RELEASED
    // instead (re-park now, replay once the result is memoized — see `RecvCtx`). Ratcheted lanes are
    // excluded: `message_key` below advances the receiver, so a replay would not re-derive the key.
    if env.ratchet_index().is_none() && deferring() {
        let mut keys = vec![key];
        keys.extend(st.circles[idx].alt_keys_for(&me_hex, key_author_hex, env.epoch));
        if defer_event_open(&sender, &keys, expected_author.as_deref(), &parsed) {
            park_pending(&mut st.circles[idx], body, Some(parsed.clone()));
            note_deferred(&st.circles[idx].id, Some(parsed.digest));
            return Ok(false);
        }
    }
    // M6 (§6.5): a DM sealed under the sender ratchet carries an AUTHENTICATED index. Re-derive its
    // per-message key `MK_i` from the epoch sender `key` via a per-(sender account, epoch)
    // `RatchetReceiver`, whose bounded skipped-key cache tolerates OUT-OF-ORDER and DAYS-LATE
    // delivery (the mailbox contract). A non-ratcheted envelope — feed post, the epoch-keyed re-seal
    // backstop, or any legacy/OFF traffic — opens under `key` unchanged (the switch-OFF no-op).
    //
    // The ratchet is only PEEKED here: deriving `MK_i` consumes nothing until the envelope's hybrid
    // signature has verified and the AEAD has opened under it. Consuming first let any forged
    // envelope naming index `i` advance the chain (and evict skipped keys), so the genuine message
    // `i` then found its key gone.
    let mut open_key = key;
    let ratchet_slot = (key_author_hex.to_string(), env.epoch);
    if let Some(i) = env.ratchet_index() {
        let peeked = match st.circles[idx].mls_ratchet.recv.get(&ratchet_slot) {
            Some(r) => r.peek_message_key(i),
            None => treekem::RatchetReceiver::new(&key, st.circles[idx].id.as_bytes(), env.epoch).peek_message_key(i),
        };
        match peeked {
            Some(mk) => open_key = mk,
            None => {
                // Beyond the cache horizon, or a rejected out-of-cap jump: this ratcheted copy can't
                // open, and re-buffering would deterministically miss again. Drop it — the
                // epoch-keyed re-seal backstop (§6.1) recovers the content under the plain epoch key
                // on the next backfill. (Honest reliability caveat: a DM that is BOTH beyond the
                // ratchet horizon AND never re-sealed is unreadable — the horizon is documented on
                // `RATCHET_MAX_SKIPPED`.)
                return Ok(false);
            }
        }
    }
    // The device's hybrid signature is verified inside; the author is then bound to `expected_author`
    // (its authorizing account for a contact device, itself for a member account, or unbound for my own
    // self-forwards). A device of account A can only produce author==A, so no re-attribution is possible.
    let opened = open_epoch_event_memo(&sender, &open_key, &parsed, expected_author.as_deref());
    if let (Some(i), true) = (env.ratchet_index(), opened.is_ok()) {
        // Verified and opened: NOW consume `MK_i` (advance / cache the skipped keys / delete-on-use).
        // It yields the same key that was peeked; wipe that copy too.
        let gid = st.circles[idx].id.as_bytes().to_vec();
        let recv = st.circles[idx]
            .mls_ratchet
            .recv
            .entry(ratchet_slot)
            .or_insert_with(|| treekem::RatchetReceiver::new(&key, &gid, env.epoch));
        if let Some(mut used) = recv.message_key(i) {
            treekem::wipe_secret(&mut used);
        }
    }
    // FS: wipe the derived per-message key the instant it has been used (or failed). A no-op-ish
    // wipe of the plain epoch-key copy in the non-ratcheted path is harmless (the map still holds it).
    if env.ratchet_index().is_some() {
        treekem::wipe_secret(&mut open_key);
    }
    let event = match opened {
        Ok(e) => e,
        Err(_) => {
            // Pre-convergence seal: the author used a key that LOST the slot convergence (its
            // sibling's larger key won the primary). Try the bounded alt (loser) keys before giving
            // up. Ratcheted lanes stay primary-only — their chain derives from the slot winner, and
            // the epoch-keyed re-seal backstop recovers anything the ratchet can't.
            if env.ratchet_index().is_some() {
                return Ok(false);
            }
            let alts = st.circles[idx].alt_keys_for(&me_hex, key_author_hex, env.epoch);
            match alts
                .iter()
                .find_map(|k| open_epoch_event_memo(&sender, k, &parsed, expected_author.as_deref()).ok())
            {
                Some(e) => e,
                None => {
                    // Holding A key under this epoch number is not the same as holding THE key.
                    // On a tree lane it may be another branch's: a fork gives two branches the same
                    // number and different keys. On the sender-keys lane it may be a SIBLING
                    // device's: every device of an account mints its own random key per epoch
                    // (`ensure_epoch`) and they only converge once each has seen the other's key
                    // commit — so an event a sibling sealed under ITS key, arriving before that
                    // commit, cannot open under the one I hold for the same account and epoch.
                    // Each frame is its own stream, so that order is ordinary.
                    //
                    // Either way the envelope would open once the right key lands — but it is not
                    // offered again (the mailbox serves identical bytes once, a re-seal under the
                    // same key is identical bytes, and `receive` records these bytes as seen). So
                    // keep it, like one whose key I do not hold yet: the commit that supplies the
                    // key drains the buffer, and it ages out with its epoch (`drain_pending`).
                    // Dropping it here lost the event for the rest of the session however many
                    // times the peer re-sent it.
                    park_pending(&mut st.circles[idx], body, Some(parsed.clone()));
                    return Ok(false);
                }
            }
        }
    };
    let c = &mut st.circles[idx];
    if c.seen.contains(&event.id) {
        history_resync::note_primary_duplicate();
        return Ok(false);
    }
    c.seen.insert(event.id.clone());
    c.events.push(event);
    Ok(true)
}

/// Legacy per-recipient envelope (read-path compatibility while older clients/posts migrate).
fn receive_legacy(st: &mut NetState, idx: usize, body: &[u8]) -> Result<bool, HavenError> {
    let env = SealedEnvelope::from_bytes(body)
        .map_err(|e| HavenError::Invalid { msg: format!("bad envelope: {e}") })?;
    let sender_hex = env.sender_hex();
    let sender = st.circles[idx]
        .members
        .iter()
        .find(|m| hex(&m.node_id_bytes()) == sender_hex)
        .cloned();
    let Some(sender) = sender else { return Ok(false) };
    // Dual-open: device key (Option 1), then account key (legacy account-sealed). Seedless: no account arm.
    let event = match st.device.as_ref().and_then(|d| open_event(d, &sender, &env).ok()) {
        Some(e) => e,
        None => st
            .me_secret
            .as_ref()
            .and_then(|m| open_event(m, &sender, &env).ok())
            .ok_or_else(|| HavenError::Invalid { msg: "open failed".into() })?,
    };
    let c = &mut st.circles[idx];
    if c.seen.contains(&event.id) {
        history_resync::note_primary_duplicate();
        return Ok(false);
    }
    c.seen.insert(event.id.clone());
    c.events.push(event);
    Ok(true)
}

/// Re-process buffered epoch events after learning a new epoch key (single pass; still-locked
/// events return to the buffer).
fn drain_pending(st: &mut NetState, idx: usize) {
    let pending = std::mem::take(&mut st.circles[idx].pending_epoch);
    {
        let _drain = DrainScope::enter();
        for p in pending {
            let _ = receive_epoch_event(st, idx, &p.raw, p.parsed);
        }
    }
    // GC provably-DEAD parked entries so they can't starve the 512-slot buffer. An envelope
    // sealed at epoch E is unrecoverable once every key-holder has pruned past E: senders keep
    // only the last KEEP_EPOCHS(4) epochs (`prune_epoch_keys`), so when the newest epoch we know
    // for that sender is > E + 4, the commit that opens E can never be re-offered. The field
    // failure state was two circles wedged AT cap with exactly such fossils (peer events at
    // epoch 5 against a held window of 7–10) while fresh DMs bounced off the full buffer.
    let me_hex = hex(&st.me().node_id_bytes());
    let c = &mut st.circles[idx];
    let my_epoch = c.my_epoch;
    let known_authors: HashSet<String> = c.peer_epoch_keys.keys().map(|(a, _)| a.clone()).collect();
    let deferred = deferred_bodies();
    let mut pending = std::mem::take(&mut c.pending_epoch);
    pending.retain(|p| {
        let Some(parsed) = &p.parsed else { return false };
        // Re-parked only to be opened with the lock released: it is NOT stale, whatever its epoch —
        // the replay decides its fate exactly as an in-place open would have.
        if deferred.contains(&parsed.digest) {
            return true;
        }
        let env = &parsed.env;
        let author = env.sender_hex();
        // Keep anything whose sealing epoch is still within (or ahead of) the recoverable window;
        // drop fossils more than KEEP_EPOCHS behind the newest key we hold (`parked_is_fossil`).
        if author == me_hex {
            env.epoch + 4 >= my_epoch
        } else if known_authors.contains(&author) {
            !c.parked_is_fossil(&author, env.epoch)
        } else {
            // Unknown author (roster not learned yet) — keep; the roster drain recovers it.
            true
        }
    });
    c.pending_epoch = pending;
}

thread_local! {
    /// Set by the tree handlers when a false return is RETRYABLE (orphan commit, roster lag) rather
    /// than terminal (not mine, unauthorized, stored-by-design). Consumed by the receive() arms to
    /// decide parking. Thread-local because the handlers' public signatures are stable API.
    static TREE_RETRYABLE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Park an unapplied TREE envelope (raw, tagged) for replay. Deduped, capped at 128 — tree traffic
/// is a few dozen envelopes per membership change, not a content stream.
fn park_pending_tree(c: &mut Circle, raw: &[u8]) {
    if c.pending_tree.iter().any(|p| p == raw) {
        return;
    }
    if c.pending_tree.len() >= 128 {
        c.pending_tree.remove(0);
    }
    c.pending_tree.push(raw.to_vec());
    c.pending_tree_retries = 0;   // new material — the poll-driven retry gets a fresh allowance
}

/// Replay parked tree envelopes until a full pass applies nothing. Each application can unlock the
/// next (commits are ordered by epoch), so loop-while-progress rather than single-pass. Envelopes
/// that still don't apply go back in the buffer and wait for the next trigger.
fn drain_pending_tree(st: &mut NetState, idx: usize) {
    for _ in 0..16 {
        let pending = std::mem::take(&mut st.circles[idx].pending_tree);
        if pending.is_empty() {
            return;
        }
        let mut progressed = false;
        for raw in pending {
            TREE_RETRYABLE.with(|f| f.set(false));
            // A Welcome held on a web device stays held until its circle allows web devices.
            if matches!(raw.first(), Some(&TAG_MLS_WELCOME | &TAG_MLS2_WELCOME)) && web_keys_held(st, idx) {
                park_pending_tree(&mut st.circles[idx], &raw);
                continue;
            }
            let applied = match raw.first() {
                Some(&TAG_MLS_COMMIT) => receive_mls_commit(st, idx, &raw[1..]).unwrap_or(false),
                Some(&TAG_MLS_WELCOME) => receive_mls_welcome(st, idx, &raw[1..]).unwrap_or(false),
                Some(&TAG_MLS_JOIN) => receive_mls_join(st, idx, &raw[1..]).unwrap_or(false),
                // A v2 wire: "applied" = it stored something, so another parked wire may now fit.
                Some(&tag @ (TAG_MLS2_KEYPACKAGE | TAG_MLS2_COMMIT | TAG_MLS2_WELCOME | TAG_MLS2_JOIN)) => {
                    keying_v2::receive(st, idx, tag, &raw[1..])
                }
                _ => false,
            };
            if applied {
                progressed = true;
            } else if TREE_RETRYABLE.with(|f| f.get()) {
                park_pending_tree(&mut st.circles[idx], &raw);
            } else {
                // Terminal on replay too (e.g. its roster arrived and revealed it as someone
                // else's, or it stored) — drop it from the buffer rather than churn forever.
                progressed = true;
            }
        }
        if progressed {
            mls_refresh_keying(st, idx);
            drain_pending(st, idx);
        } else {
            return;
        }
    }
}

/// Drain the retry buffer of EVERY circle — called after a roster is learned (a member's newly-known
/// device can now be matched as a valid sender) and after a state import (a persisted buffer meets
/// the keys/rosters we already hold). Returns whether anything newly ingested.
fn drain_all_pending(st: &mut NetState) -> bool {
    let before: usize = st.circles.iter().map(|c| c.events.len()).sum();
    for idx in 0..st.circles.len() {
        // Parked key commits first: a roster/member that just landed may resolve their committer,
        // and each newly-applied key unlocks `pending_epoch` content below.
        if !st.circles[idx].pending_commit.is_empty() {
            drain_pending_commits(st, idx);
        }
        drain_pending(st, idx);
    }
    let after: usize = st.circles.iter().map(|c| c.events.len()).sum();
    after > before
}

// ── Receive-path crypto off the engine lock ──────────────────────────────────────────────────────
//
// Every incoming envelope used to verify its hybrid signature (Ed25519 + ML-DSA) and decrypt under the
// ONE engine lock — and so did every drain it triggered: a key commit that unlocks a few hundred parked
// events opened all of them inside that single hold (633 ms for one commit in a debug build at 500
// envelopes; the e2e desktop logged 58 s holds in `receive_locked`). Same discipline as the bundle
// sealer: the crypto is a PURE function of its inputs, so it runs with the lock released and the locked
// apply only looks the answer up.
//
//   * Before the apply, `receive` snapshots the inputs of the envelope's own open (sender bundle, epoch
//     key + alt keys, or committer + my identities) under a short hold and opens it unlocked.
//   * During the apply, a DRAIN (parked events / parked commits) that meets an open it has no answer for
//     re-parks the entry instead of opening it, and records the exact inputs as a job.
//   * After the apply, `receive` runs the jobs unlocked, then re-drains the affected circles under the
//     lock — memo hits now — until nothing is deferred.
//
// The memo is keyed by EVERY input of the call it answers (the sender/committer bundle — checked for
// equality on lookup — the key or my identity seed, the expected author, the envelope bytes), so a state
// change between phases can only MISS, and a miss opens under the lock exactly as before. It lives for
// one `receive` (or `import_state`) call on one thread.

/// One deferred epoch-event open: the exact inputs of the locked call (primary key, then alts, in order).
struct EventOpenJob {
    sender: Arc<HavenId>,
    keys: Vec<[u8; 32]>,
    expected: Option<String>,
    parsed: ParsedEpoch,
}

/// One deferred key-commit open: my identities in dual-open order (device, then account).
struct CommitOpenJob {
    openers: Vec<Arc<Identity>>,
    committer: Arc<HavenId>,
    env: Arc<SealedEnvelope>,
    digest: [u8; 32],
}

impl EventOpenJob {
    /// Run the open chain exactly as the locked code would (stop at the first key that opens) and
    /// memoize every attempt.
    fn run(mut self) {
        for k in &self.keys {
            let r = open_event_in_epoch_authored(&self.sender, k, &self.parsed.env, self.expected.as_deref()).ok();
            let done = r.is_some();
            let mk = event_memo_key(&self.sender, k, self.expected.as_deref(), &self.parsed.digest);
            let sender = self.sender.clone();
            with_recv_ctx(|c| {
                c.event_memo.insert(mk, (sender, r));
            });
            if done {
                break;
            }
        }
        // Key copies (a ratcheted DM's is a per-message key) die with the job.
        for k in self.keys.iter_mut() {
            treekem::wipe_secret(k);
        }
    }
}

impl CommitOpenJob {
    fn run(self) {
        for me in &self.openers {
            let r = open_key_commit(me, &self.committer, &self.env).ok();
            let done = r.is_some();
            let mk = commit_memo_key(me, &self.committer, &self.digest);
            let committer = self.committer.clone();
            with_recv_ctx(|c| {
                c.commit_memo.insert(mk, (committer, r));
            });
            if done {
                return;
            }
        }
    }
}

#[derive(Default)]
struct RecvCtx {
    /// Answers keyed by [`event_memo_key`], with the sender bundle they were computed for.
    event_memo: HashMap<[u8; 32], (Arc<HavenId>, Option<Event>)>,
    commit_memo: HashMap<[u8; 32], (Arc<HavenId>, Option<OpenedKeyCommit>)>,
    /// `open_bytes` answers for a TreeKEM Welcome (same key shape as `commit_memo`, own domain).
    sealed_memo: HashMap<[u8; 32], (Arc<HavenId>, Option<Vec<u8>>)>,
    /// Drain depth — only a DRAIN defers (an envelope's own open decides `receive`'s return value).
    in_drain: u32,
    /// Off for the last re-drain round, so a pathological churn still terminates (opening in place).
    defer: bool,
    event_jobs: Vec<EventOpenJob>,
    commit_jobs: Vec<CommitOpenJob>,
    /// Circles with an entry re-parked for an unlocked open (re-drained after the jobs run).
    deferred_circles: HashSet<String>,
    /// The subset whose deferred entry is a parked KEY COMMIT (that buffer is re-drained first).
    deferred_commit_circles: HashSet<String>,
    /// Digests of the re-parked event bodies: the drain's fossil GC must not drop them meanwhile.
    deferred_bodies: HashSet<[u8; 32]>,
}

#[cfg(test)]
thread_local! {
    // Opens this thread deferred out of a drain (events, commits) — lets a test prove its fixture
    // actually exercised the deferral rather than trusting that it did.
    static DEFERRED_OPENS: std::cell::Cell<(u64, u64)> = const { std::cell::Cell::new((0, 0)) };
}

thread_local! {
    static RECV_CTX: std::cell::RefCell<Option<RecvCtx>> = const { std::cell::RefCell::new(None) };
    /// Shared copies of the peer bundles this thread has resolved, by node id (see [`shared_bundle`]).
    static BUNDLES: std::cell::RefCell<HashMap<[u8; 32], Arc<HavenId>>> = std::cell::RefCell::new(HashMap::new());
}

fn with_recv_ctx<R>(f: impl FnOnce(&mut RecvCtx) -> R) -> Option<R> {
    RECV_CTX.with_borrow_mut(|c| c.as_mut().map(f))
}

fn recv_ctx_active() -> bool {
    RECV_CTX.with_borrow(|c| c.is_some())
}

/// Installs a fresh [`RecvCtx`] for the current thread; restores the previous one on drop (panic-safe).
struct RecvCtxScope {
    prev: Option<RecvCtx>,
}

impl RecvCtxScope {
    fn install() -> Self {
        let fresh = RecvCtx { defer: true, ..Default::default() };
        Self { prev: RECV_CTX.with_borrow_mut(|c| c.replace(fresh)) }
    }
}

impl Drop for RecvCtxScope {
    fn drop(&mut self) {
        let prev = self.prev.take();
        RECV_CTX.with_borrow_mut(|c| *c = prev);
    }
}

/// Marks a drain for its duration (see [`RecvCtx::in_drain`]).
struct DrainScope;

impl DrainScope {
    fn enter() -> Self {
        with_recv_ctx(|c| c.in_drain += 1);
        DrainScope
    }
}

impl Drop for DrainScope {
    fn drop(&mut self) {
        with_recv_ctx(|c| c.in_drain = c.in_drain.saturating_sub(1));
    }
}

fn deferring() -> bool {
    with_recv_ctx(|c| c.defer && c.in_drain > 0).unwrap_or(false)
}

/// `digest` is the re-parked event body's (the GC exemption); `None` for a key commit.
fn note_deferred(circle_id: &str, digest: Option<[u8; 32]>) {
    with_recv_ctx(|c| {
        c.deferred_circles.insert(circle_id.to_string());
        match digest {
            Some(d) => {
                c.deferred_bodies.insert(d);
            }
            None => {
                c.deferred_commit_circles.insert(circle_id.to_string());
            }
        }
    });
}

fn deferred_bodies() -> HashSet<[u8; 32]> {
    with_recv_ctx(|c| c.deferred_bodies.clone()).unwrap_or_default()
}

/// Every public key of two bundles is equal (`==` on the keys — no re-encoding).
fn same_bundle(a: &HavenId, b: &HavenId) -> bool {
    a.signing == b.signing && a.kem_x == b.kem_x && a.sig_pq == b.sig_pq && a.kem_pq == b.kem_pq
}

/// An `Arc` copy of a bundle held in engine state, shared per node id on this thread.
///
/// A `HavenId` carries the expanded ML-DSA / ML-KEM public keys: cloning one is ~160 µs in a debug
/// build, and the receive path used to clone the sender's bundle under the lock for every envelope —
/// and every bundle of every roster to resolve a device sender. A key comparison is several times
/// cheaper, and the cached copy is only ever handed out when EVERY key equals the state's bundle.
fn shared_bundle(b: &HavenId) -> Arc<HavenId> {
    let id = b.node_id_bytes();
    BUNDLES.with_borrow_mut(|m| {
        if let Some(a) = m.get(&id) {
            if same_bundle(a, b) {
                return a.clone();
            }
        }
        if m.len() >= 1024 {
            m.clear();
        }
        let a = Arc::new(b.clone());
        m.insert(id, a.clone());
        a
    })
}

fn memo_len_prefixed(h: &mut blake3::Hasher, b: &[u8]) {
    h.update(&(b.len() as u64).to_le_bytes());
    h.update(b);
}

/// Memo key of one epoch-event open. The sender enters by node id; the rest of its bundle is compared
/// on lookup (see [`memo_sender_matches`]).
fn event_memo_key(sender: &HavenId, key: &[u8; 32], expected: Option<&str>, body_digest: &[u8; 32]) -> [u8; 32] {
    let mut h = blake3::Hasher::new_derive_key("haven-ffi recv memo: epoch event open v1");
    h.update(&sender.node_id_bytes());
    h.update(key);
    match expected {
        Some(a) => {
            h.update(&[1]);
            memo_len_prefixed(&mut h, a.as_bytes());
        }
        None => {
            h.update(&[0]);
        }
    }
    h.update(body_digest);
    *h.finalize().as_bytes()
}

fn commit_memo_key(me: &Identity, committer: &HavenId, body_digest: &[u8; 32]) -> [u8; 32] {
    let mut h = blake3::Hasher::new_derive_key("haven-ffi recv memo: key commit open v1");
    h.update(&me.secret_seed());
    h.update(&committer.node_id_bytes());
    h.update(body_digest);
    *h.finalize().as_bytes()
}

fn sealed_memo_key(me: &Identity, sender: &HavenId, body_digest: &[u8; 32]) -> [u8; 32] {
    let mut h = blake3::Hasher::new_derive_key("haven-ffi recv memo: sealed open v1");
    h.update(&me.secret_seed());
    h.update(&sender.node_id_bytes());
    h.update(body_digest);
    *h.finalize().as_bytes()
}

/// `open_bytes(me, …).ok()`, answered from the receive memo when possible.
fn open_sealed_memo(me: &Identity, sender: &HavenId, env: &SealedEnvelope, digest: &[u8; 32]) -> Option<Vec<u8>> {
    if recv_ctx_active() {
        let mk = sealed_memo_key(me, sender, digest);
        let hit = with_recv_ctx(|c| match c.sealed_memo.get(&mk) {
            Some((s, r)) if memo_sender_matches(s, sender) => Some(r.clone()),
            _ => None,
        })
        .flatten();
        if let Some(r) = hit {
            return r;
        }
    }
    open_bytes(me, sender, env).ok()
}

/// A Welcome's dual open, run with the lock released (see `plan_primary_open`).
struct SealedOpenJob {
    openers: Vec<Arc<Identity>>,
    sender: Arc<HavenId>,
    env: SealedEnvelope,
    digest: [u8; 32],
}

impl SealedOpenJob {
    fn run(self) {
        for me in &self.openers {
            let r = open_bytes(me, &self.sender, &self.env).ok();
            let done = r.is_some();
            let mk = sealed_memo_key(me, &self.sender, &self.digest);
            let sender = self.sender.clone();
            with_recv_ctx(|c| {
                c.sealed_memo.insert(mk, (sender, r));
            });
            if done {
                return;
            }
        }
    }
}

fn memo_sender_matches(stored: &Arc<HavenId>, sender: &HavenId) -> bool {
    std::ptr::eq(Arc::as_ptr(stored), sender) || same_bundle(stored, sender)
}

/// A memoized epoch-event open for these exact inputs, if one was computed.
fn event_memo_get(sender: &HavenId, key: &[u8; 32], expected: Option<&str>, digest: &[u8; 32]) -> Option<Option<Event>> {
    let mk = event_memo_key(sender, key, expected, digest);
    with_recv_ctx(|c| match c.event_memo.get(&mk) {
        Some((s, r)) if memo_sender_matches(s, sender) => Some(r.clone()),
        _ => None,
    })
    .flatten()
}

fn commit_memo_get(me: &Identity, committer: &HavenId, digest: &[u8; 32]) -> Option<Option<OpenedKeyCommit>> {
    let mk = commit_memo_key(me, committer, digest);
    with_recv_ctx(|c| match c.commit_memo.get(&mk) {
        Some((s, r)) if memo_sender_matches(s, committer) => Some(r.clone()),
        _ => None,
    })
    .flatten()
}

/// `open_event_in_epoch_authored`, answered from the receive memo when these exact inputs were already
/// opened with the lock released.
fn open_epoch_event_memo(
    sender: &HavenId, key: &[u8; 32], parsed: &ParsedEpoch, expected: Option<&str>,
) -> Result<Event, haven_p2p::CoreError> {
    if recv_ctx_active() {
        if let Some(hit) = event_memo_get(sender, key, expected, &parsed.digest) {
            return hit.ok_or(haven_p2p::CoreError::Crypto("epoch event did not open"));
        }
    }
    open_event_in_epoch_authored(sender, key, &parsed.env, expected)
}

/// `open_key_commit(me, …).ok()`, answered from the receive memo when possible.
fn open_key_commit_memo(me: &Identity, committer: &HavenId, env: &SealedEnvelope, digest: &[u8; 32]) -> Option<OpenedKeyCommit> {
    if recv_ctx_active() {
        if let Some(hit) = commit_memo_get(me, committer, digest) {
            return hit;
        }
    }
    open_key_commit(me, committer, env).ok()
}

/// In a deferring drain: is this open chain NOT answerable from the memo? If so it is recorded as a
/// job and the caller re-parks the entry.
fn defer_event_open(sender: &Arc<HavenId>, keys: &[[u8; 32]], expected: Option<&str>, parsed: &ParsedEpoch) -> bool {
    if !deferring() {
        return false;
    }
    for k in keys {
        match event_memo_get(sender, k, expected, &parsed.digest) {
            Some(Some(_)) => return false,
            Some(None) => continue,
            None => {
                #[cfg(test)]
                DEFERRED_OPENS.with(|d| d.set((d.get().0 + 1, d.get().1)));
                with_recv_ctx(|c| {
                    c.event_jobs.push(EventOpenJob {
                        sender: sender.clone(),
                        keys: keys.to_vec(),
                        expected: expected.map(str::to_string),
                        parsed: parsed.clone(),
                    })
                });
                return true;
            }
        }
    }
    false
}

fn defer_commit_open(openers: &[Arc<Identity>], committer: &Arc<HavenId>, env: &SealedEnvelope, digest: &[u8; 32]) -> bool {
    if !deferring() {
        return false;
    }
    for me in openers {
        match commit_memo_get(me, committer, digest) {
            Some(Some(_)) => return false,
            Some(None) => continue,
            None => {
                #[cfg(test)]
                DEFERRED_OPENS.with(|d| d.set((d.get().0, d.get().1 + 1)));
                with_recv_ctx(|c| {
                    c.commit_jobs.push(CommitOpenJob {
                        openers: openers.to_vec(),
                        committer: committer.clone(),
                        env: Arc::new(env.clone()),
                        digest: *digest,
                    })
                });
                return true;
            }
        }
    }
    false
}

/// My identities in key-commit dual-open order: this DEVICE's key, then the ACCOUNT key (absent on a
/// seedless device).
fn commit_openers(st: &NetState) -> Vec<Arc<Identity>> {
    st.device.iter().chain(st.me_secret.iter()).cloned().collect()
}

/// Resolve a key commit's committer to its verifying bundle AND the ACCOUNT it commits for. The epoch
/// key is keyed by the committer's ACCOUNT, never the signing device — so a device-signed commit
/// (seed-drop S3) lands in the very slot the account's own commits fill, and the read path (which looks
/// the key up by the event's author account) finds it. `None` = not resolvable yet.
fn resolve_committer(st: &NetState, idx: usize, sender_hex: &str, me_hex: &str) -> Option<(Arc<HavenId>, String)> {
    if sender_hex == me_hex {
        Some((shared_bundle(st.me()), me_hex.to_string())) // my own account-key re-synced commit (multi-device / backfill)
    } else if let Some(m) = st.circles[idx].members.iter().find(|m| hex(&m.node_id_bytes()) == sender_hex) {
        Some((shared_bundle(m), sender_hex.to_string())) // a member's own account key: account == sender
    } else {
        // An AUTHORIZED DEVICE of a member — or of MINE. Its credential chain to `acct` was verified at
        // roster ingest, so it commits FOR `acct`; store under `acct`. My own sibling device resolves to MY
        // account here, so its device-signed commit converges into my own-device epoch keys, not a peer
        // slot — preserving multi-device convergence now that siblings sign commits under device keys.
        authorized_device_and_account_ref(st, idx, sender_hex).map(|(bundle, acct)| (shared_bundle(bundle), hex(&acct)))
    }
}

/// Resolve an epoch event's SENDER to (verifying bundle, expected author account). Three cases, all
/// preserving today's behavior for existing traffic:
///   • my own account/device  → self-forward: the event's internal author (me or a friend I forwarded) is
///     preserved, no author bind (`expected_author = None`).
///   • a circle member's ACCOUNT key → strict bind, author must == that account (unchanged).
///   • a circle member's AUTHORIZED DEVICE (seed-drop S1) → the device signs for its account, so bind
///     author == that account. The credential chain proving device→account was checked at roster ingest.
fn resolve_epoch_sender(st: &NetState, idx: usize, sender_hex: &str, me_hex: &str) -> (Option<Arc<HavenId>>, Option<String>) {
    if sender_hex == me_hex {
        (Some(shared_bundle(st.me())), None)
    } else if let Some(m) = st.circles[idx].members.iter().find(|m| hex(&m.node_id_bytes()) == sender_hex) {
        (Some(shared_bundle(m)), Some(sender_hex.to_string()))
    } else if let Some((bundle, acct_id)) = authorized_device_and_account_ref(st, idx, sender_hex) {
        (Some(shared_bundle(bundle)), Some(hex(&acct_id)))
    } else {
        (None, None)
    }
}

/// The unlocked work an envelope's own apply will need (see [`plan_primary_open`]).
enum PrimaryJob {
    Event(EventOpenJob),
    Commit(CommitOpenJob),
    Welcome(SealedOpenJob),
}

impl PrimaryJob {
    fn run(self) {
        match self {
            PrimaryJob::Event(j) => j.run(),
            PrimaryJob::Commit(j) => j.run(),
            PrimaryJob::Welcome(j) => j.run(),
        }
    }
}

/// An envelope decoded outside the lock for [`plan_primary_open`].
enum PrimaryWire<'a> {
    Event(&'a ParsedEpoch),
    Sealed(SealedEnvelope, [u8; 32]),
}

/// The unlocked open an envelope's own apply will need, planned from a short read of the state. `None`
/// when there is nothing worth doing ahead (not openable yet, not addressed to a tree, another tag).
fn plan_primary_open(st: &NetState, idx: usize, tag: u8, wire: PrimaryWire<'_>) -> Option<PrimaryJob> {
    let me_hex = hex(&st.me().node_id_bytes());
    match (tag, wire) {
        (TAG_EPOCH_EVENT, PrimaryWire::Event(parsed)) => {
            let env = &parsed.env;
            let (sender, expected) = resolve_epoch_sender(st, idx, &env.sender_hex(), &me_hex);
            let sender = sender?;
            let key_author = expected.clone().unwrap_or_else(|| me_hex.clone());
            let key = st.circles[idx].key_for(&me_hex, &key_author, env.epoch)?;
            let keys = match env.ratchet_index() {
                // A ratcheted DM opens under MK_i only (no alt fallback). Derive it from the receiver
                // WITHOUT consuming: the apply then consumes it for real and gets this same key.
                Some(i) => {
                    let slot = (key_author.clone(), env.epoch);
                    let mk = match st.circles[idx].mls_ratchet.recv.get(&slot) {
                        Some(r) => r.peek_message_key(i),
                        None => treekem::RatchetReceiver::new(&key, st.circles[idx].id.as_bytes(), env.epoch)
                            .peek_message_key(i),
                    }?;
                    vec![mk]
                }
                None => {
                    let mut keys = vec![key];
                    keys.extend(st.circles[idx].alt_keys_for(&me_hex, &key_author, env.epoch));
                    keys
                }
            };
            Some(PrimaryJob::Event(EventOpenJob { sender, keys, expected, parsed: parsed.clone() }))
        }
        (TAG_KEY_COMMIT, PrimaryWire::Sealed(env, digest)) => {
            let (committer, _) = resolve_committer(st, idx, &env.sender_hex(), &me_hex)?;
            Some(PrimaryJob::Commit(CommitOpenJob { openers: commit_openers(st), committer, env: Arc::new(env), digest }))
        }
        (TAG_MLS_WELCOME, PrimaryWire::Sealed(env, digest)) => {
            if !circle_is_mls_capable(st, idx) {
                return None;
            }
            let sender = shared_bundle(resolve_shadow_sender_ref(st, idx, &env.sender_hex())?);
            Some(PrimaryJob::Welcome(SealedOpenJob { openers: commit_openers(st), sender, env, digest }))
        }
        _ => None,
    }
}

/// A circle summary for the UI.
#[derive(uniffi::Record)]
pub struct CircleInfoFfi {
    pub id: String,
    pub name: String,
    pub member_count: u32,
}

/// TreeKEM M2 SHADOW telemetry (`docs/TREEKEM-DESIGN.md` §9 row M2) — the soak signal. Reports
/// this device's view of the parallel ratchet tree for a circle: the epoch it resolved, the
/// winning tree's hash (hex), whether it converged (holds the winning genesis's Welcome and could
/// derive its epoch secret), and how many extra genesis commits it saw (a §5 fork count). NONE of
/// this is consumed for content keys — it exists only to be compared across the fleet during the
/// M2 beta soak. `converged=false` with an empty hash means the shadow tree isn't running here (a
/// non-capable circle, or no genesis yet).
#[derive(uniffi::Record)]
pub struct MlsShadowStatusFfi {
    pub epoch: u64,
    pub tree_hash_hex: String,
    pub converged: bool,
    pub fork_count: u32,
}

/// TreeKEM M3 KEYING telemetry (`docs/TREEKEM-DESIGN.md` §4.5/§7.2/§7.3). Reports which keying regime
/// a circle is in on THIS device and the tree epoch that keys its content:
///   * `"off"`    — the master switch is off (M2 shadow only, if capable), or the circle isn't MLS.
///   * `"shadow"` — switch on + capable, but not yet all-joined ⇒ dual-stack (KeyCommit still keys).
///   * `"parked"` — was flippable but a non-capable / not-yet-joined device is present ⇒ reverted to
///                  KeyCommit within one bundle (§7.3), tree state preserved for a later re-flip.
///   * `"live"`   — flipped: content is keyed by the tree (§4.5), the legacy KeyCommit has stopped.
/// `epoch` is the tree epoch (1 = genesis; +1 per applied Remove) when live, else 0.
/// `name` carrying the web-device mark (idempotent) — what a primary signs into the credential of
/// a device it knows to be a browser (one that linked by showing a code), and what a browser calls
/// itself. See `haven_p2p::webpolicy` for what the mark is and is not.
#[uniffi::export]
pub fn web_device_name(name: String) -> String {
    haven_p2p::webpolicy::mark_web_device_name(&name)
}

/// Does this device name carry the web-device mark?
#[uniffi::export]
pub fn is_web_device_name(name: String) -> bool {
    haven_p2p::webpolicy::is_web_device_name(&name)
}

/// Where a circle stands on web devices (browsers linked to a member's account).
#[derive(uniffi::Record)]
pub struct CircleWebAccessFfi {
    /// The circle's answer right now: web devices receive its keys only when this is true.
    pub allowed: bool,
    /// My account's own current position.
    pub mine: bool,
    /// This device can state a position (it holds the account seed). A linked device cannot.
    pub can_sign: bool,
    /// True: a creator-bound circle, decided by its admins' newest word. False: a circle nobody
    /// provably owns (a legacy circle, a direct message), where every member has to say yes.
    pub decided_by_admins: bool,
    /// My position counts toward the answer (I am an admin, or every member's does).
    pub i_decide: bool,
    /// Where every member has to agree: the accounts (hex) that have not said yes, me included.
    pub waiting_on: Vec<String>,
}

#[derive(uniffi::Record)]
pub struct MlsKeyingStatusFfi {
    pub state: String,
    pub epoch: u64,
}

/// A verified profile "business card": the authoritative display name plus an optional
/// one-line bio and a link the user chose to show. Bio/link are empty for legacy peers.
#[derive(uniffi::Record)]
pub struct ProfileCardFfi {
    pub name: String,
    pub bio: String,
    pub link: String,
    /// Base64 of a small JPEG avatar (empty if none).
    pub avatar: String,
    /// The peer's chosen emoji (empty if none).
    pub emoji: String,
}

/// The byte fields of the persisted state, written as base64 strings.
///
/// `serde_json` renders a `Vec<u8>` / `[u8; 32]` as an array of decimal numbers — ~3.6 bytes per
/// byte — and those fields (member bundles, parked envelopes, tree commits / Welcomes, rosters, the
/// profile card) are nearly the whole state file: 98% of a real 1.0.6 state. The file is rewritten
/// whole on every export, so that was most of the app's disk writes (App Store disk-write report,
/// 2.0.0 b633: 50 MB from one persist path). Reads accept both forms, so every older state file
/// still loads and is rewritten compact on the next save.
///
/// `#[serde(with = "persist_bytes")]` on a field encodes each byte leaf inside it (through `Vec`,
/// `Option` and tuples); the other values keep their plain serde form.
mod persist_bytes {
    use data_encoding::BASE64;
    use serde::de::{self, Deserializer, SeqAccess, Visitor};
    use serde::ser::{SerializeSeq, SerializeTuple, Serializer};
    use serde::{Deserialize, Serialize};
    use std::marker::PhantomData;

    pub trait Repr: Sized {
        fn ser<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error>;
        fn de<'de, D: Deserializer<'de>>(d: D) -> Result<Self, D::Error>;
    }

    pub fn serialize<T: Repr, S: Serializer>(v: &T, s: S) -> Result<S::Ok, S::Error> {
        v.ser(s)
    }
    pub fn deserialize<'de, T: Repr, D: Deserializer<'de>>(d: D) -> Result<T, D::Error> {
        T::de(d)
    }

    /// Serialize / deserialize a `Repr` as a nested element.
    struct Out<'a, T>(&'a T);
    impl<T: Repr> Serialize for Out<'_, T> {
        fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
            self.0.ser(s)
        }
    }
    struct In<T>(T);
    impl<'de, T: Repr> Deserialize<'de> for In<T> {
        fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            T::de(d).map(In)
        }
    }

    /// A byte leaf: base64 string, or (as every earlier build wrote it) an array of numbers.
    struct BytesVisitor;
    impl<'de> Visitor<'de> for BytesVisitor {
        type Value = Vec<u8>;
        fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
            f.write_str("base64 bytes or an array of byte values")
        }
        fn visit_str<E: de::Error>(self, v: &str) -> Result<Vec<u8>, E> {
            BASE64.decode(v.as_bytes()).map_err(E::custom)
        }
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Vec<u8>, A::Error> {
            let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0));
            while let Some(b) = seq.next_element::<u8>()? {
                out.push(b);
            }
            Ok(out)
        }
    }

    impl Repr for Vec<u8> {
        fn ser<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
            s.serialize_str(&BASE64.encode(self))
        }
        fn de<'de, D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            d.deserialize_any(BytesVisitor)
        }
    }
    impl Repr for [u8; 32] {
        fn ser<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
            s.serialize_str(&BASE64.encode(self))
        }
        fn de<'de, D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            let v = d.deserialize_any(BytesVisitor)?;
            v.try_into().map_err(|v: Vec<u8>| de::Error::invalid_length(v.len(), &"32 bytes"))
        }
    }

    /// Non-byte values riding alongside byte leaves in a tuple keep their plain form.
    macro_rules! plain {
        ($($t:ty),*) => {$(
            impl Repr for $t {
                fn ser<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> { self.serialize(s) }
                fn de<'de, D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> { <$t>::deserialize(d) }
            }
        )*};
    }
    plain!(u64, String);

    impl<T: Repr> Repr for Vec<T> {
        fn ser<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
            let mut seq = s.serialize_seq(Some(self.len()))?;
            for x in self {
                seq.serialize_element(&Out(x))?;
            }
            seq.end()
        }
        fn de<'de, D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            Ok(Vec::<In<T>>::deserialize(d)?.into_iter().map(|x| x.0).collect())
        }
    }
    impl<T: Repr> Repr for Option<T> {
        fn ser<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
            match self {
                Some(x) => s.serialize_some(&Out(x)),
                None => s.serialize_none(),
            }
        }
        fn de<'de, D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            Ok(Option::<In<T>>::deserialize(d)?.map(|x| x.0))
        }
    }

    macro_rules! tuple {
        ($n:literal: $($t:ident $i:tt),+) => {
            impl<$($t: Repr),+> Repr for ($($t,)+) {
                fn ser<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
                    let mut tup = s.serialize_tuple($n)?;
                    $(tup.serialize_element(&Out(&self.$i))?;)+
                    tup.end()
                }
                fn de<'de, D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                    struct V<$($t),+>(PhantomData<($($t,)+)>);
                    impl<'de, $($t: Repr),+> Visitor<'de> for V<$($t),+> {
                        type Value = ($($t,)+);
                        fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                            write!(f, "a {}-tuple", $n)
                        }
                        fn visit_seq<Q: SeqAccess<'de>>(self, mut seq: Q) -> Result<Self::Value, Q::Error> {
                            Ok(($(
                                seq.next_element::<In<$t>>()?
                                    .ok_or_else(|| de::Error::invalid_length($i, &self))?
                                    .0,
                            )+))
                        }
                    }
                    d.deserialize_tuple($n, V(PhantomData))
                }
            }
        };
    }
    tuple!(2: T0 0, T1 1);
    tuple!(3: T0 0, T1 1, T2 2);
}

/// On-disk form, per circle, so circles/posts/contacts survive restarts and updates.
#[derive(serde::Serialize, serde::Deserialize)]
struct PersistCircle {
    id: String,
    name: String,
    /// Members as their public-bundle bytes (HavenId isn't directly Serialize).
    #[serde(with = "persist_bytes")]
    members: Vec<Vec<u8>>,
    /// Removed-member tombstones (bundle bytes). Defaulted so older state files load with none.
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    removed_members: Vec<Vec<u8>>,
    events: Vec<Event>,
    /// Sender-keys epoch ratchet (defaulted so pre-epoch state files still load → bootstrap on next post).
    #[serde(default)]
    my_epoch: u64,
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    my_epoch_keys: Vec<(u64, [u8; 32])>,
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    peer_epoch_keys: Vec<(String, u64, [u8; 32])>,
    /// Losing candidates per epoch slot (see `Circle::my_epoch_keys_alt`). Defaulted so state files
    /// from before slot convergence load with none; older builds simply ignore the field.
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    my_epoch_keys_alt: Vec<(u64, [u8; 32])>,
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    peer_epoch_keys_alt: Vec<(String, u64, [u8; 32])>,
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    my_circle_secret: [u8; 32],
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    peer_circle_secrets: Vec<(String, [u8; 32])>,
    /// Unix seconds of the last epoch advance, so the periodic rotation window survives a relaunch
    /// (otherwise every launch would restart the week and a frequently-restarted client would never
    /// rotate). Defaulted to 0 on older state files: the next full bundle stamps it and starts the
    /// window rather than rotating every existing circle at once on upgrade.
    #[serde(default)]
    rotated_at: u64,
    /// The last sealed key commit (context hash, tagged wire bytes) — persisted so a daily backfill
    /// re-uses the SAME commit bytes across launches while the context (epoch/key/secret/recipient
    /// devices) is unchanged. Without this the KEM's randomness minted a new content-addressed
    /// mailbox entry per backfill run. Defaulted so older state files load (re-seal once).
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    cached_commit: Option<([u8; 32], Vec<u8>)>,
    /// Epoch events received before their key commit / the sender's roster arrived. Persisted so
    /// the retry buffer SURVIVES a restart — without this, an event fetched from the mailbox (which
    /// marks its content-key seen the moment the bytes are in hand) but not yet openable was buffered
    /// only in memory; killing the app dropped the buffer, and the mailbox never re-served the key
    /// (deterministic re-seal ⇒ same key ⇒ filtered by the seen-set). That was THE cause of "a random
    /// circle member never gets a post". Now the buffer is durable and re-drained on every key-commit
    /// AND roster arrival, so late keys/rosters still unlock it. Defaulted so old state files load.
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    pending_epoch: Vec<Vec<u8>>,
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    pending_tree: Vec<Vec<u8>>,
    /// Key commits parked because their committer wasn't resolvable yet (see `Circle::pending_commit`).
    /// Defaulted so older state files load with none; older builds ignore the field.
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    pending_commit: Vec<Vec<u8>>,
    /// MLS M3: the pinned circle creator (Remove/Add authority root, §4.3). Defaulted so old state
    /// files load with no creator (⇒ no tree Remove is accepted until one is learned).
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    creator: Option<[u8; 32]>,
    /// AUDIT M2: whether `creator` is DEFINITION-bound (authoritative) vs weakly TOFU-learned. Defaulted
    /// false so old state files load with today's TOFU semantics (an authentic definition re-pins it).
    #[serde(default)]
    creator_pinned: bool,
    /// MLS M3: verified admin-grant wire bytes (the delegation edges). Defaulted so old state loads.
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    admin_grants: Vec<Vec<u8>>,
    /// Each account's signed position on web devices in this circle (`Circle::web_policies`).
    /// Defaulted so old state loads with none — which means "not allowed".
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    web_policies: Vec<Vec<u8>>,
    /// Verified upgrade offers, and the one I followed (`Circle::upgrade_offers` / `followed_upgrade`). Not
    /// written while empty.
    #[serde(default)]
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[serde(with = "persist_bytes")]
    upgrade_offers: Vec<Vec<u8>>,
    #[serde(default)]
    #[serde(skip_serializing_if = "Option::is_none")]
    followed_upgrade: Option<String>,
}
/// One persisted roster: `(account_bundle, device_list_bytes, credential_bytes)`.
type PersistRoster = (Vec<u8>, Vec<u8>, Vec<Vec<u8>>);

/// On-disk form of one circle's [`ShadowTree`]. Welcomes ride their own wire encoding
/// (`encode_shadow_welcome`); commits are keyed by their hash, recomputed on load.
#[derive(serde::Serialize, serde::Deserialize, Default)]
struct PersistShadow {
    circle: String,
    #[serde(with = "persist_bytes")]
    commits: Vec<Vec<u8>>,
    #[serde(with = "persist_bytes")]
    welcomes: Vec<Vec<u8>>,
    #[serde(with = "persist_bytes")]
    my_genesis: Option<[u8; 32]>,
    #[serde(with = "persist_bytes")]
    my_secret_root: Option<[u8; 32]>,
    #[serde(with = "persist_bytes")]
    genesis_devices: Vec<[u8; 32]>,
    /// Byte-stable re-emission: a Welcome wraps under a random KEM, so re-sealing it after a
    /// restart mints a NEW content-addressed mailbox key for the same Welcome.
    #[serde(with = "persist_bytes")]
    emit_cache: Vec<Vec<u8>>,
    #[serde(with = "persist_bytes")]
    joined: Vec<[u8; 32]>,
    #[serde(with = "persist_bytes")]
    joined_genesis: Vec<([u8; 32], [u8; 32])>,
    #[serde(with = "persist_bytes")]
    rewelcomed: Vec<([u8; 32], [u8; 32])>,
    /// Stage 1: the encoded [`KeyingCheckpoint`] (empty = none). Defaulted so a blob written before
    /// stage 1 loads; a build from before stage 1 ignores the field.
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    checkpoint: Vec<u8>,
    /// Stage 1: my own commits' build inputs above the checkpoint (`encode_own_build`).
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    own_builds: Vec<Vec<u8>>,
    /// Stage 1: (device id, the leaf secret I assigned it — wrapped, see `keying_wrap_assigned_leaf`).
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    assigned_leaves: Vec<([u8; 32], [u8; 32])>,
    /// What only a version-2 tree holds (`keying_v2::encode_state`): key packages, the secrets of
    /// my own, join acks, the "v1 retired" mark. Empty and NOT WRITTEN for a v1 tree, so a v1
    /// tree's blob is byte-identical to before; an older build ignores the field.
    #[serde(default)]
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[serde(with = "persist_bytes")]
    v2: Vec<u8>,
}

impl PersistShadow {
    fn from_tree(circle: &str, t: &ShadowTree) -> Self {
        Self {
            circle: circle.to_string(),
            commits: t.commits.values().cloned().collect(),
            welcomes: t.my_welcomes.iter().map(|(h, w)| encode_shadow_welcome(h, w)).collect(),
            my_genesis: t.my_genesis,
            // Never written since stage 1 (`ShadowTree::my_secret_root` is only ever set by the
            // tests' pre-change mode). The field stays so older blobs and older builds still parse.
            my_secret_root: t.my_secret_root,
            genesis_devices: t.genesis_devices.clone(),
            emit_cache: t.emit_cache.clone(),
            joined: t.joined.iter().copied().collect(),
            joined_genesis: t.joined_genesis.iter().map(|(d, g)| (*d, *g)).collect(),
            rewelcomed: t.rewelcomed.iter().copied().collect(),
            checkpoint: t.checkpoint.as_ref().map(encode_keying_checkpoint).unwrap_or_default(),
            own_builds: t.own_builds.iter().map(|(h, b)| encode_own_build(h, b)).collect(),
            assigned_leaves: t.assigned_leaves.iter().map(|(d, s)| (*d, *s)).collect(),
            v2: if t.is_v2 { keying_v2::encode_state(t) } else { Vec::new() },
        }
    }

    /// Merge into `st`: a tree this session already built wins field by field (it is newer); the
    /// restored one fills what the session lacks, and the commit / Welcome / join sets union.
    /// `v2` says which tree this record is: a v1 tree (`PersistState::shadow_trees`) or a v2 tree
    /// (`PersistState::shadow_trees_v2`). The two never mix.
    fn restore(self, st: &mut NetState, v2: bool) {
        let gid = self.circle.as_bytes().to_vec();
        let t = if v2 {
            st.v2_trees.entry(self.circle.clone()).or_insert_with(|| ShadowTree::new_v2(gid))
        } else {
            st.shadow_trees.entry(self.circle.clone()).or_insert_with(|| ShadowTree::new(gid))
        };
        if v2 {
            keying_v2::restore_state(t, &self.v2);
        }
        for c in self.commits {
            t.commits.entry(treekem::commit_hash(&c)).or_insert(c);
        }
        for w in self.welcomes {
            if let Some((h, w)) = decode_shadow_welcome(&w) {
                t.my_welcomes.entry(h).or_insert(w);
            }
        }
        if t.my_genesis.is_none() {
            t.my_genesis = self.my_genesis;
        }
        // A root persisted by a build before stage 1 is NOT restored: nothing reads it (it is
        // re-derivable from the device seed for the commits that still need it) and the next save
        // writes it as absent.
        if let Some(mut root) = self.my_secret_root {
            treekem::wipe_secret(&mut root);
        }
        // The checkpoint furthest along wins (this session's on a tie).
        if let Some(ck) = decode_keying_checkpoint(&self.checkpoint) {
            if t.checkpoint.as_ref().map(|have| ck.state.epoch > have.state.epoch).unwrap_or(true) {
                t.checkpoint = Some(ck);
            }
        }
        for b in &self.own_builds {
            if let Some((h, b)) = decode_own_build(b) {
                t.own_builds.entry(h).or_insert(b);
            }
        }
        for (d, s) in self.assigned_leaves {
            t.assigned_leaves.entry(d).or_insert(s);
        }
        if t.genesis_devices.is_empty() {
            t.genesis_devices = self.genesis_devices;
        }
        if t.emit_cache.is_empty() {
            t.emit_cache = self.emit_cache;
        }
        t.joined.extend(self.joined);
        for (d, g) in self.joined_genesis {
            t.joined_genesis.entry(d).or_insert(g);
        }
        t.rewelcomed.extend(self.rewelcomed);
        // An older blob merged into a newer session must not resurrect what the checkpoint wiped.
        keying_prune_superseded(t);
    }
}

#[derive(serde::Serialize, serde::Deserialize)]
struct PersistState {
    circles: Vec<PersistCircle>,
    /// The circles' TreeKEM state (see [`ShadowTree`]). Defaulted so old state loads (and rebuilds,
    /// as it did before this was persisted).
    #[serde(default)]
    shadow_trees: Vec<PersistShadow>,
    /// The circles' VERSION-2 trees (`NetState::v2_trees`). A separate list, so a build that only
    /// knows the v1 tree never reads a v2 tree as a v1 one — it ignores the unknown field. Not
    /// written while empty, so a state with no v2 tree serializes exactly as before.
    #[serde(default)]
    #[serde(skip_serializing_if = "Vec::is_empty")]
    shadow_trees_v2: Vec<PersistShadow>,
    /// Verified device rosters (account_bundle, device_list_bytes, credential_bytes), so multi-device
    /// state survives restarts WITHOUT re-rotating epochs (those persist alongside in PersistCircle).
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    device_rosters: Vec<(Vec<u8>, Vec<u8>, Vec<Vec<u8>>)>,
    /// Roster version ties ([`RosterTie`]): one `(account_bundle, device_list_bytes, [])` per extra
    /// signed roster of the SAME version as the one in `device_rosters` (same shape, so the same
    /// codec). Re-verified and re-applied on load. Not written while empty, so a state without a
    /// tie serializes exactly as before; an older build ignores the field.
    #[serde(default)]
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[serde(with = "persist_bytes")]
    roster_ties: Vec<PersistRoster>,
    /// A3: the primary-signed roster WIRE (incl. capability trailer) a SEEDLESS device rebroadcasts
    /// verbatim (it has no account key to re-mint one). `None` on a primary. Defaulted so old state loads.
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    seedless_roster_wire: Option<Vec<u8>>,
    /// D8: my signed profile card, cached so a seedless device serves the primary's card verbatim (and a
    /// primary re-serves the same bytes). Defaulted so old state loads.
    #[serde(default)]
    #[serde(with = "persist_bytes")]
    cached_profile: Option<Vec<u8>>,
    /// `NetState::item_keys` as `id(32) ‖ key(32)` records. Not written while empty, so a state
    /// without any serializes as before; an older build ignores the field.
    #[serde(default)]
    #[serde(skip_serializing_if = "Option::is_none")]
    #[serde(with = "persist_bytes")]
    item_keys: Option<Vec<u8>>,
    /// What this device could not read of its own saved state (see [`UnreadState`]). Not written while
    /// empty; a build from before it ignores the field.
    #[serde(default)]
    #[serde(skip_serializing_if = "Vec::is_empty")]
    unread: Vec<UnreadState>,
}

/// A part of the saved state this build could not read: an event kind a newer build added, or a damaged
/// field. `doc` is a `PersistState` document of its own holding just that part, so whichever build can read
/// it later merges it like any other saved state. Until then it is written back with every save: an older
/// build run once over a newer one's state must not cost what it doesn't know.
#[derive(Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct UnreadState {
    /// The circle it belongs to; leaving the circle drops it. Empty: the account itself.
    #[serde(default)]
    circle: String,
    doc: String,
}

/// What became of a saved state handed to [`HavenSocial::import_state_checked`].
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct StateImport {
    /// `false`: nothing in these bytes was usable and NOTHING was imported. The engine doesn't hold what
    /// the file held, so the caller must not save over that file: keep it under another name first.
    pub usable: bool,
    /// Parts this build could not read. They are kept and written back by `export_state`.
    pub unread: u32,
}

type ParsedState = (PersistState, Vec<Vec<ParkedEpoch>>);

/// Decode a saved state for import, its parked envelopes included.
fn parse_state(data: &[u8]) -> Option<ParsedState> {
    serde_json::from_slice::<PersistState>(data).ok().or_else(|| salvage_state(data)).map(take_parked)
}

fn take_parked(mut ps: PersistState) -> ParsedState {
    let parked = ps
        .circles
        .iter_mut()
        .map(|pc| std::mem::take(&mut pc.pending_epoch).into_iter().map(ParkedEpoch::from_raw).collect())
        .collect();
    (ps, parked)
}

/// Read a state whose strict decode failed, part by part. One event kind this build doesn't know used to
/// fail the whole document, and the app then started empty and saved that over everything. `None` when it is
/// no state document at all (truncated, or not ours).
fn salvage_state(data: &[u8]) -> Option<PersistState> {
    use serde_json::{json, Map, Value};
    let Ok(Value::Object(mut root)) = serde_json::from_slice::<Value>(data) else { return None };
    let Some(Value::Array(circles)) = root.remove("circles") else { return None };
    let mut unread: Vec<UnreadState> = vec![];
    let mut keep = |circle: &str, doc: Value| unread.push(UnreadState { circle: circle.to_string(), doc: doc.to_string() });
    // Fields of `whole` that don't decode on top of `base` are moved out; what is left decodes.
    fn readable<T: serde::de::DeserializeOwned>(base: Map<String, Value>, whole: Map<String, Value>) -> (Option<T>, Map<String, Value>) {
        let mut all = base.clone();
        all.extend(whole.clone());
        if let Ok(t) = serde_json::from_value(Value::Object(all)) {
            return (Some(t), Map::new());
        }
        let (mut good, mut bad) = (base.clone(), Map::new());
        for (k, v) in whole {
            let mut one = base.clone();
            one.insert(k.clone(), v.clone());
            if serde_json::from_value::<T>(Value::Object(one)).is_ok() { good.insert(k, v); } else { bad.insert(k, v); }
        }
        (serde_json::from_value(Value::Object(good)).ok(), bad)
    }
    let mut read: Vec<PersistCircle> = vec![];
    for c in circles {
        let Value::Object(mut c) = c else { keep("", json!({ "circles": [c] })); continue };
        let Some(id) = c.get("id").and_then(Value::as_str).map(str::to_string) else {
            keep("", json!({ "circles": [c] }));
            continue;
        };
        let name = c.get("name").and_then(Value::as_str).unwrap_or("Circle").to_string();
        let base = json!({ "id": id, "name": name, "members": [], "events": [] });
        let Value::Object(base) = base else { continue };
        let part = |extra: Map<String, Value>| {
            let mut m = base.clone();
            m.extend(extra);
            json!({ "circles": [m] })
        };
        let mut events: Vec<Event> = vec![];
        if let Some(Value::Array(all)) = c.remove("events") {
            for e in all {
                match <Event as serde::Deserialize>::deserialize(&e) {
                    Ok(e) => events.push(e),
                    Err(_) => keep(&id, part(Map::from_iter([("events".to_string(), Value::Array(vec![e]))]))),
                }
            }
        }
        c.remove("id");
        c.remove("name");
        let (pc, bad) = readable::<PersistCircle>(base.clone(), c);
        for (k, v) in bad {
            keep(&id, part(Map::from_iter([(k, v)])));
        }
        if let Some(mut pc) = pc {
            pc.events = events;
            read.push(pc);
        }
    }
    let Value::Object(base) = json!({ "circles": [] }) else { return None };
    let (ps, bad) = readable::<PersistState>(base.clone(), root);
    for (k, v) in bad {
        let mut m = base.clone();
        m.insert(k, v);
        keep("", Value::Object(m));
    }
    let mut ps = ps?;
    ps.circles = read;
    ps.unread.extend(unread);
    tracing::warn!(target: "haven_ffi::state", "saved state read in part: {} part(s) kept unread", ps.unread.len());
    Some(ps)
}
/// Legacy single-circle on-disk form — migrated into the default circle on load.
#[derive(serde::Deserialize)]
struct LegacyPersistState {
    events: Vec<Event>,
    contacts: Vec<Vec<u8>>,
}

/// The real networked social store: your identity + your contacts' public bundles +
/// the event log. Unlike `SocialDemo` it seals to your actual circle and ingests posts
/// received from contacts over the network. Transport-agnostic: the same sealed
/// envelope bytes ride iroh (internet) or MultipeerConnectivity (nearby Bluetooth/Wi-Fi).
/// How long the engine lock may be held before the hold is logged with its call site.
const ENGINE_HOLD_WARN: std::time::Duration = std::time::Duration::from_secs(1);

/// The engine lock, with a hold-time watchdog.
///
/// Every reader and writer of `NetState` goes through here. A hold longer than [`ENGINE_HOLD_WARN`]
/// is logged WITH ITS CALL SITE (`#[track_caller]`), because a long hold is invisible from the
/// outside: on the e2e desktop leg the QA dump parked 17–49 s in `feed()` with nothing in the log
/// naming the holder — it was one `receive()` doing a commit's post-quantum crypto under the lock in
/// an unoptimized build. Apple's main-thread stall detector finds the same class one layer up (the
/// 1.8.3 launch-freeze wave); this names the holder on every platform, at the lock itself. The
/// `Result` shape matches `std::sync::Mutex::lock`, so call sites are untouched.
struct EngineLock<T> {
    inner: Mutex<T>,
}

struct EngineGuard<'a, T> {
    guard: std::sync::MutexGuard<'a, T>,
    taken: clock::Instant,
    taken_cpu: Option<std::time::Duration>,
    site: &'static std::panic::Location<'static>,
}

/// This thread's consumed CPU time (`None` where the platform has no per-thread clock). A long hold
/// with little CPU under it is a holder that was descheduled — host contention — not work to move
/// off the lock; the watchdog prints both so a log line says which.
#[cfg(unix)]
fn thread_cpu_time() -> Option<std::time::Duration> {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: `ts` is a valid, writable timespec; the call only writes into it.
    let rc = unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut ts) };
    (rc == 0).then(|| std::time::Duration::new(ts.tv_sec as u64, ts.tv_nsec as u32))
}

#[cfg(not(unix))]
fn thread_cpu_time() -> Option<std::time::Duration> {
    None
}

impl<T> EngineLock<T> {
    fn new(value: T) -> Self {
        Self { inner: Mutex::new(value) }
    }

    #[track_caller]
    fn lock(&self) -> Result<EngineGuard<'_, T>, std::sync::PoisonError<std::sync::MutexGuard<'_, T>>> {
        let site = std::panic::Location::caller();
        let guard = self.inner.lock()?;
        Ok(EngineGuard { guard, taken: clock::Instant::now(), taken_cpu: thread_cpu_time(), site })
    }
}

impl<T> std::ops::Deref for EngineGuard<'_, T> {
    type Target = T;
    fn deref(&self) -> &T {
        &self.guard
    }
}

impl<T> std::ops::DerefMut for EngineGuard<'_, T> {
    fn deref_mut(&mut self) -> &mut T {
        &mut self.guard
    }
}

// Nanoseconds the most recently released engine guard was held for, PER THREAD.
//
// Test-only. Lets a test assert the SHAPE of a call — that a reduce runs with
// the lock released — instead of asserting a wall-clock threshold that would
// mean different things on different machines.
//
// Thread-local, not a global: `cargo test` runs the suite in one process with
// many threads, so a global is written by every other test's guard too. As a
// global this reported 26.3 ms held for an 8.6 ms call — someone else's hold,
// read as ours. A guard is always dropped on the thread that took it, so
// per-thread is both correct and immune to the neighbours.
#[cfg(test)]
thread_local! {
    static LAST_ENGINE_HOLD_NANOS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    // The LONGEST hold released on this thread since it was last reset to 0 — for calls that
    // take the lock more than once (a snapshot scope, then a short write-back scope), where the
    // last guard alone would under-report.
    static MAX_ENGINE_HOLD_NANOS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    // The SUM of every hold released on this thread since it was last reset to 0 — for a batch
    // of calls, the share of its wall time that parked every other engine caller.
    static TOTAL_ENGINE_HOLD_NANOS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

impl<T> Drop for EngineGuard<'_, T> {
    fn drop(&mut self) {
        let held = self.taken.elapsed();
        #[cfg(test)]
        LAST_ENGINE_HOLD_NANOS.with(|c| c.set(held.as_nanos() as u64));
        #[cfg(test)]
        MAX_ENGINE_HOLD_NANOS.with(|c| c.set(c.get().max(held.as_nanos() as u64)));
        #[cfg(test)]
        TOTAL_ENGINE_HOLD_NANOS.with(|c| c.set(c.get() + held.as_nanos() as u64));
        if held >= ENGINE_HOLD_WARN {
            let cpu = match (self.taken_cpu, thread_cpu_time()) {
                (Some(a), Some(b)) => format!(" (on-CPU {} ms)", b.saturating_sub(a).as_millis()),
                _ => String::new(),
            };
            tracing::warn!(
                target: "haven_ffi::engine_lock",
                "engine lock held {} ms by {}:{}{}",
                held.as_millis(),
                self.site.file(),
                self.site.line(),
                cpu
            );
        }
    }
}

#[derive(uniffi::Object)]
pub struct HavenSocial {
    state: EngineLock<NetState>,
    /// Outer-bytes hashes of envelopes `receive` has already processed, per circle. Envelopes
    /// seal deterministically, and peers re-blast full histories on a timer — so the same bytes
    /// arrive over and over, and proving "duplicate" used to cost a full unseal UNDER THE ENGINE
    /// LOCK per envelope. Session-scoped ON PURPOSE (never persisted): a restart re-ingests each
    /// envelope once, so a cleared circle or imported state can never be wedged by a stale set.
    seen_envelopes: Mutex<std::collections::HashMap<String, std::collections::HashSet<[u8; 32]>>>,
    /// [`key_state_digest`] as of the last `export_state` — what `key_state_unsaved` compares against.
    saved_key_digest: Mutex<Option<[u8; 32]>>,
}

/// A digest of every piece of engine state that AUTHORS key material other devices build on: each
/// circle's epoch + cached key commit, and its TreeKEM tree (commits, Welcomes, my genesis, the
/// cached tree re-emissions, the fork-heal record). All of it is minted with fresh randomness, so if
/// its envelopes leave before it is on disk and the process dies, the relaunch mints DIFFERENT bytes
/// for the same role — a second genesis, a competing Add, a re-sealed Welcome — and the devices that
/// already took the first ones fork away. Callers compare it via [`HavenSocial::key_state_unsaved`].
fn key_state_digest(st: &NetState) -> [u8; 32] {
    let mut h = blake3::Hasher::new();
    let mut circles: Vec<&Circle> = st.circles.iter().collect();
    circles.sort_by(|a, b| a.id.cmp(&b.id));
    for c in circles {
        h.update(c.id.as_bytes());
        h.update(&c.my_epoch.to_le_bytes());
        if let Some((ctx, bytes)) = &c.cached_commit {
            h.update(ctx);
            h.update(blake3::hash(bytes).as_bytes());
        }
    }
    let mut trees: Vec<(&String, &ShadowTree)> = st.shadow_trees.iter().collect();
    trees.sort_by(|a, b| a.0.cmp(b.0));
    for (id, t) in trees {
        h.update(id.as_bytes());
        h.update(&t.my_genesis.unwrap_or([0u8; 32]));
        for k in t.commits.keys() {
            h.update(k);
        }
        for k in t.my_welcomes.keys() {
            h.update(k);
        }
        // Stage 1: a checkpoint advance wipes secrets in memory; the copy on disk still holds them
        // until the next save, so an advance counts as unsaved state too.
        h.update(&t.checkpoint.as_ref().map(|ck| ck.state.tip_hash).unwrap_or([0u8; 32]));
        h.update(&(t.emit_cache.len() as u64).to_le_bytes());
        for w in &t.emit_cache {
            h.update(blake3::hash(w).as_bytes());
        }
        let mut rw: Vec<&([u8; 32], [u8; 32])> = t.rewelcomed.iter().collect();
        rw.sort();
        for (d, g) in rw {
            h.update(d);
            h.update(g);
        }
    }
    // The v2 trees author key material too (a key package's secrets, a genesis, Welcomes), and a
    // wipe there must reach disk as well. Hashed only when one exists: a state with no v2 tree
    // digests exactly as before.
    let mut trees: Vec<(&String, &ShadowTree)> = st.v2_trees.iter().collect();
    trees.sort_by(|a, b| a.0.cmp(b.0));
    for (id, t) in trees {
        h.update(b"haven-key-state-v2-tree");
        h.update(id.as_bytes());
        h.update(&t.my_genesis.unwrap_or([0u8; 32]));
        for k in t.commits.keys() {
            h.update(k);
        }
        for k in t.my_welcomes.keys() {
            h.update(k);
        }
        h.update(&t.checkpoint.as_ref().map(|ck| ck.state.tip_hash).unwrap_or([0u8; 32]));
        h.update(&(t.emit_cache.len() as u64).to_le_bytes());
        for w in &t.emit_cache {
            h.update(blake3::hash(w).as_bytes());
        }
        keying_v2::digest_state(t, &mut h);
    }
    *h.finalize().as_bytes()
}

#[uniffi::export]
impl HavenSocial {
    #[uniffi::constructor]
    pub fn new(account_seed: Vec<u8>) -> Result<Arc<Self>, HavenError> {
        let seed: [u8; 32] = account_seed
            .try_into()
            .map_err(|_| HavenError::Invalid { msg: "seed must be 32 bytes".into() })?;
        let me = Identity::from_seed(&seed);
        let me_pub = me.public();
        Ok(Arc::new(Self {
            state: EngineLock::new(NetState {
                me_pub: me_pub.clone(),
                me_secret: Some(Arc::new(me)),
                seedless_roster_wire: None,
                cached_profile: None,
                device: None,
                circles: vec![Circle::bare(DEFAULT_CIRCLE.to_string(), "My Circle".to_string())],
                device_lists: std::collections::HashMap::new(),
                roster_ties: std::collections::HashMap::new(),
                // I ship the S1 verifier, so I'm seed-drop-capable — seed my own account so a fully-upgraded
                // circle (including me) computes as such. Nothing consumes this in production yet.
                seed_drop_capable: {
                    let mut s = std::collections::HashSet::new();
                    s.insert(me_pub.node_id_bytes());
                    s
                },
                // Same self-seeding for the MLS marker (M0): this build advertises `ml`, so my own
                // account must count as capable or a circle containing me could never compute as
                // fully MLS-capable. Nothing consumes this in production yet.
                mls_capable: {
                    let mut s = std::collections::HashSet::new();
                    s.insert(me_pub.node_id_bytes());
                    s
                },
                mls2_capable: {
                    let mut s = std::collections::HashSet::new();
                    if mls_version_advertised() >= 2 {
                        s.insert(me_pub.node_id_bytes());
                    }
                    s
                },
                // This build reads the compact container, so my own account must count as capable or
                // a circle containing me could never compute as fully capable and would stay on JSON
                // forever.
                compact_wire_capable: {
                    let mut s = std::collections::HashSet::new();
                    s.insert(me_pub.node_id_bytes());
                    s
                },
                keep_own_posts: false,
                held_events: Default::default(),
                retire_account_key: false,
                shadow_trees: std::collections::HashMap::new(),
                v2_trees: std::collections::HashMap::new(),
                mls_keying: false,
                live_lane_circles: std::collections::HashSet::new(),
                item_keys: HashMap::new(),
                unread: vec![],
            }),
            seen_envelopes: Mutex::new(std::collections::HashMap::new()),
            saved_key_digest: Mutex::new(None),
        }))
    }

    /// A SEEDLESS engine (seed-drop S4): a NEW device that holds its own device key + an account-signed
    /// credential + a granted self-sync key, but NEVER the account master seed. It is constructed from the
    /// account's PUBLIC bundle (the authorship id / contact id / roster verification anchor) and a device
    /// seed — the device identity is therefore ALWAYS present here (enforced below), because a seedless
    /// device with no transport/open identity could neither dial nor open anything sealed to it.
    ///
    /// `me_secret` is `None`, so every account private-key site (roster signing, profile card, account-key
    /// authorship, dual-open account fallback) branches off — the `Option` refactor makes each a compile
    /// error until handled. Mirrors [`Self::new`] otherwise: self-seeds the account into `seed_drop_capable`
    /// + `mls_capable` (this build ships the S1 verifier + advertises `ml`), so a circle of fully-upgraded
    /// members that includes this account computes as fully capable — the S4 precondition for a seedless
    /// device to author readable, device-signed content.
    #[uniffi::constructor]
    pub fn new_seedless(account_public_bundle: Vec<u8>, device_seed: Vec<u8>) -> Result<Arc<Self>, HavenError> {
        let me_pub = HavenId::from_bytes(&account_public_bundle)
            .map_err(|e| HavenError::Invalid { msg: format!("bad account bundle: {e}") })?;
        let dev_seed: [u8; 32] = device_seed
            .try_into()
            .map_err(|_| HavenError::Invalid { msg: "device seed must be 32 bytes".into() })?;
        let account_id = me_pub.node_id_bytes();
        Ok(Arc::new(Self {
            state: EngineLock::new(NetState {
                me_pub,
                me_secret: None,
                seedless_roster_wire: None,
                cached_profile: None,
                device: Some(Arc::new(Identity::from_seed(&dev_seed))),
                circles: vec![Circle::bare(DEFAULT_CIRCLE.to_string(), "My Circle".to_string())],
                device_lists: std::collections::HashMap::new(),
                roster_ties: std::collections::HashMap::new(),
                seed_drop_capable: {
                    let mut s = std::collections::HashSet::new();
                    s.insert(account_id);
                    s
                },
                mls_capable: {
                    let mut s = std::collections::HashSet::new();
                    s.insert(account_id);
                    s
                },
                mls2_capable: {
                    let mut s = std::collections::HashSet::new();
                    if mls_version_advertised() >= 2 {
                        s.insert(account_id);
                    }
                    s
                },
                // This build reads the compact container; self-seed so a circle containing this
                // account can compute as fully capable (mirrors `Self::new`).
                compact_wire_capable: {
                    let mut s = std::collections::HashSet::new();
                    s.insert(account_id);
                    s
                },
                keep_own_posts: false,
                held_events: Default::default(),
                retire_account_key: false,
                shadow_trees: std::collections::HashMap::new(),
                v2_trees: std::collections::HashMap::new(),
                mls_keying: false,
                live_lane_circles: std::collections::HashSet::new(),
                item_keys: HashMap::new(),
                unread: vec![],
            }),
            seen_envelopes: Mutex::new(std::collections::HashMap::new()),
            saved_key_digest: Mutex::new(None),
        }))
    }

    /// Install the primary's signed profile "business card" so a SEEDLESS device (which cannot mint one,
    /// D8) can serve it to contacts. The card arrives via self-sync / the full-state push; the client hands
    /// it here. Stored + persisted, then returned by `my_signed_profile`. No verification here — the card is
    /// self-verifying (contacts check its signature against the account bundle via `verify_profile_card`).
    pub fn set_cached_profile(&self, blob: Vec<u8>) {
        self.state.lock().unwrap().cached_profile = if blob.is_empty() { None } else { Some(blob) };
    }

    /// True on a SEEDLESS device (no account master seed) — the app skips `register_device` + push
    /// registration and drives the enroll/self-sync-grant flow instead. False on a primary/legacy device.
    pub fn is_seedless(&self) -> bool {
        self.state.lock().unwrap().me_secret.is_none()
    }

    /// Viewer preference: keep MY OWN posts even when viewer auto-delete would drop them (personal
    /// archive). A sender-set expiry on my own post still applies. Set on launch + when the toggle flips.
    pub fn set_keep_own_posts(&self, on: bool) {
        self.state.lock().unwrap().keep_own_posts = on;
    }

    /// Flip the seed-drop RETIREMENT master switch (S5). Default OFF. When ON, a circle every member of
    /// which is affirmatively seed-drop-capable seals ONLY to authorized device bundles (the bare account
    /// key is dropped) so a revoked device is cut off cryptographically; a circle with any non-capable
    /// member keeps today's dual-seal. The app sets this on launch (staged rollout: OFF during the
    /// dual-seal soak, ON once the fleet has converged). Rotates nothing by itself — the change takes
    /// effect at the next key commit / epoch re-seal.
    pub fn set_seed_drop_retire(&self, on: bool) {
        self.state.lock().unwrap().retire_account_key = on;
    }

    /// Flip the MLS KEYING master switch (M3, docs/TREEKEM-DESIGN.md §4.5). Default OFF; NOT persisted;
    /// the app re-applies it on launch — mirrors `set_seed_drop_retire` exactly. Ships DARK. When ON, a
    /// circle that is fully-MLS-capable AND all-joined (§7.2) draws its content epoch key from the tree
    /// and STOPS emitting the legacy KeyCommit; a not-yet-all-joined circle stays dual-stack, and one a
    /// non-capable/not-yet-joined device (re)joins PARKS back to KeyCommit within one bundle (§7.3).
    /// Changes nothing by itself — the flip/park is recomputed at the next bundle / receive.
    pub fn set_mls_keying(&self, on: bool) {
        self.state.lock().unwrap().mls_keying = on;
    }

    /// Mark a circle as the DM / LIVE lane (M6, docs/TREEKEM-DESIGN.md §6.5) — the app calls this for
    /// its one-to-one and live-traffic circles. ONLY a marked, keying-LIVE circle uses the
    /// per-message sender ratchet; feed circles stay epoch-keyed (the task scope). Session state, NOT
    /// persisted; the app re-marks on launch, like `set_mls_keying`. Consulted only under the
    /// `mls_keying`-ON author path, so this is a no-op for content while the master switch is OFF.
    pub fn set_circle_live_lane(&self, circle_id: String, on: bool) {
        let mut st = self.state.lock().unwrap();
        if on {
            st.live_lane_circles.insert(circle_id);
        } else {
            st.live_lane_circles.remove(&circle_id);
        }
    }

    /// Pin the circle CREATOR — the root of Remove/Add authority (§4.3). If `account_hex` is my own
    /// account and I hold the account key, this also issues a self-admin grant so the pin propagates to
    /// (and is verifiable by) every member on the control lane. Returns false for an unknown circle.
    ///
    /// AUDIT M2: this is the AUTHENTICATED establishment of the creator (the app calls it at circle
    /// creation and when the creator is learned out-of-band). It marks the pin DEFINITION-bound, which
    /// (a) overrides any weakly-TOFU'd creator a hostile grant may have raced in, and (b) makes every
    /// subsequent disagreeing grant unable to dislodge it (`receive_admin_grant`).
    pub fn set_circle_creator(&self, circle_id: String, account_hex: String) -> bool {
        let mut st = self.state.lock().unwrap();
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return false };
        let Ok(creator) = decode_hex32(&account_hex) else { return false };
        // The creator is authoritative only when the circle id cryptographically binds to it (an
        // owned `c1…` id from `create_circle_owned`). On a legacy/ownerless circle the id binds no
        // one, so this is a no-op returning false: those circles have no cryptographic creator and
        // use the legacy removal path.
        if !circle_id_binds_creator(&circle_id, &creator) {
            return false;
        }
        st.circles[idx].creator = Some(creator);
        st.circles[idx].creator_pinned = true;
        // Announce the creator to peers via a self-grant (creator→creator), signed by my account key,
        // so a receiver learns + verifies the pin. Only possible when I AM the creator and hold the key.
        let me = st.me().node_id_bytes();
        if creator == me {
            if let Some(acct) = st.me_secret.as_ref().map(|m| Identity::from_seed(&m.secret_seed())) {
                let gid = circle_id.as_bytes().to_vec();
                let g = AdminGrant::issue(&acct, &gid, creator, creator, 1);
                let w = g.to_bytes();
                if !st.circles[idx].admin_grants.iter().any(|e| *e == w) {
                    st.circles[idx].admin_grants.push(w);
                }
            }
        }
        true
    }

    /// Offer to carry a LEGACY circle onto a creator-bound successor, so it can gain an authority root
    /// (and therefore authenticated eviction + tree keying, which a legacy id can never have).
    ///
    /// Mints an owned successor, creates it locally carrying the same name + members, pins me as its
    /// creator, and stores an account-signed offer on the legacy circle's lane so members receive it.
    /// Returns the successor id, or `None` if this circle is already owned / unknown / I hold no
    /// account key. Members do NOT follow automatically — see `pending_circle_upgrades`.
    pub fn upgrade_circle(&self, legacy_circle_id: String) -> Option<String> {
        let mut st = self.state.lock().unwrap();
        let idx = st.circles.iter().position(|c| c.id == legacy_circle_id)?;
        let me = st.me().node_id_bytes();
        // Only a circle with NO provable owner can be upgraded. An owned id already names its creator,
        // so an "offer" there isn't a migration — it's one member asking others to follow them off a
        // circle that is demonstrably someone else's. Refuse to author that.
        if !upgradable_circle(&st, idx) {
            return None;
        }
        // Idempotent: if I've already offered, hand back the successor I already minted rather than
        // stranding another orphan circle behind every tap.
        if let Some(existing) = st.circles[idx]
            .upgrade_offers
            .iter()
            .filter_map(|w| CircleUpgrade::from_bytes(w).ok())
            .find(|u| u.creator == me)
        {
            return String::from_utf8(existing.new_circle_id).ok();
        }
        let acct = st.me_secret.as_ref().map(|m| Identity::from_seed(&m.secret_seed()))?;
        let name = st.circles[idx].name.clone();
        let members = st.circles[idx].members.clone();
        // Carry my LOCAL view of the circle's history onto the successor so the upgraded circle isn't
        // empty. These are already-opened events in my log; copying them makes the successor render the
        // same feed I see today. Each member who follows carries their OWN decrypted view forward the
        // same way — no re-broadcast of anyone else's posts, no key gymnastics. New posts land under the
        // successor's (eventually tree-keyed) lane. `seen` rides along so re-sync can't double-add them.
        let events = st.circles[idx].events.clone();
        let seen = st.circles[idx].seen.clone();
        let new_id = mint_owned_circle_id(&me);
        // Highest offer I've made for this circle before, so a re-offer supersedes.
        let version = st.circles[idx]
            .upgrade_offers
            .iter()
            .filter_map(|w| CircleUpgrade::from_bytes(w).ok())
            .filter(|u| u.creator == me)
            .map(|u| u.version)
            .max()
            .unwrap_or(0)
            + 1;
        let offer = CircleUpgrade::issue(&acct, legacy_circle_id.as_bytes(), new_id.as_bytes(), &name, version);
        let wire = offer.to_bytes();
        st.circles[idx].upgrade_offers.retain(|w| {
            CircleUpgrade::from_bytes(w).map(|u| u.creator != me).unwrap_or(true)
        });
        st.circles[idx].upgrade_offers.push(wire);
        // Stand the successor up locally, carrying membership over.
        if !st.circles.iter().any(|c| c.id == new_id) {
            let mut c = Circle::bare(new_id.clone(), name);
            c.members = members;
            c.events = events;
            c.seen = seen;
            c.creator = Some(me);
            c.creator_pinned = true;
            st.circles.push(c);
        }
        drop(st);
        // Announce me as the successor's creator (issues the propagating self-grant).
        let _ = self.set_circle_creator(new_id.clone(), self.my_node_hex());
        Some(new_id)
    }

    /// Upgrade offers seen on `circle_id` that I haven't followed: "`from_hex` says this circle's
    /// creator-bound successor is `new_circle_id`". Each is signature-verified and the successor is
    /// proven to bind its offerer — but NOT that the offerer created this circle, which no signature
    /// can establish. Surface these for the user to choose; more than one is a legitimate state.
    pub fn pending_circle_upgrades(&self, circle_id: String) -> Vec<CircleUpgradeOffer> {
        let st = self.state.lock().unwrap();
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return vec![] };
        if !upgradable_circle(&st, idx) {
            return vec![]; // an owned circle has nothing to be carried onto
        }
        st.circles[idx]
            .upgrade_offers
            .iter()
            .filter_map(|w| CircleUpgrade::from_bytes(w).ok())
            // Hide an offer ONLY on my own recorded accept. Anything inferred from the successor's
            // presence or its pinned creator is arrangeable by a peer — it can hand me the id to stand
            // up (that's how joining any circle works) and a grant naming the true creator pins it — so
            // inferring would let a member bury the offer they least want me to follow, permanently.
            .filter(|u| {
                st.circles[idx].followed_upgrade.as_deref().map(str::as_bytes) != Some(&u.new_circle_id)
            })
            .map(|u| CircleUpgradeOffer {
                legacy_circle_id: circle_id.clone(),
                new_circle_id: String::from_utf8_lossy(&u.new_circle_id).to_string(),
                from_hex: hex(&u.creator),
                name: u.name.clone(),
                mine: u.creator == st.me().node_id_bytes(),
            })
            .collect()
    }

    /// Follow an upgrade offer: stand up the successor locally, carrying this circle's members, and pin
    /// the offerer as its (binding-verified) creator. This is the deliberate human step — the caller
    /// MUST have shown the user who is claiming the circle. Returns false if the offer is unknown or
    /// its successor doesn't bind the offerer.
    pub fn accept_circle_upgrade(&self, circle_id: String, new_circle_id: String) -> bool {
        let mut st = self.state.lock().unwrap();
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return false };
        // Re-check at the point of action: never follow anyone off a circle that already names its
        // creator (an offer can't legitimately exist there, and the user has no way to judge one).
        if !upgradable_circle(&st, idx) {
            return false;
        }
        let Some(up) = st.circles[idx]
            .upgrade_offers
            .iter()
            .filter_map(|w| CircleUpgrade::from_bytes(w).ok())
            .find(|u| u.new_circle_id == new_circle_id.as_bytes())
        else {
            return false;
        };
        // Re-check the binding at the point of action (never trust it was checked at ingest alone).
        if !circle_id_binds_creator(&new_circle_id, &up.creator) {
            return false;
        }
        let members = st.circles[idx].members.clone();
        // Carry my local history onto the successor so following an upgrade doesn't drop the feed to
        // empty (see `upgrade_circle`). My own view only — every follower carries their own.
        let events = st.circles[idx].events.clone();
        let seen = st.circles[idx].seen.clone();
        let creator_hex = hex(&up.creator);
        if !st.circles.iter().any(|c| c.id == new_circle_id) {
            let mut c = Circle::bare(new_circle_id.clone(), up.name.clone());
            c.members = members;
            c.events = events;
            c.seen = seen;
            st.circles.push(c);
        } else if let Some(c) = st.circles.iter_mut().find(|c| c.id == new_circle_id) {
            // It may be here already (another device of mine followed first, and self-sync made it, empty).
            // The old circle leaves the list next, so its history has to be on this one either way.
            for e in events {
                if c.seen.insert(e.id.clone()) {
                    c.events.push(e);
                }
            }
        }
        // Record MY act — this, and only this, hides the offer from now on.
        st.circles[idx].followed_upgrade = Some(new_circle_id.clone());
        drop(st);
        // Pin the offerer as the successor's creator — binding-verified, so this is authenticated.
        self.set_circle_creator(new_circle_id, creator_hex)
    }

    /// Legacy circles I've COMMITTED to a successor for — so the app can collapse the duplicate out of
    /// the circle picker and show only the upgraded (owned) circle in its place. A circle is superseded
    /// for me when either I FOLLOWED someone's offer off it (`followed_upgrade`), or I AUTHORED an
    /// upgrade for it and the successor now exists locally. Both mean "there's a newer circle carrying
    /// this one's name + members + history that I'm now using" — the legacy id lingers only to keep
    /// receiving/relaying the offer to stragglers, and should never appear as a second row to me.
    pub fn superseded_circle_ids(&self) -> Vec<String> {
        let st = self.state.lock().unwrap();
        let me = st.me().node_id_bytes();
        let mut out = vec![];
        for c in &st.circles {
            if c.followed_upgrade.is_some() {
                out.push(c.id.clone());
                continue;
            }
            let mine = c
                .upgrade_offers
                .iter()
                .filter_map(|w| CircleUpgrade::from_bytes(w).ok())
                .find(|u| u.creator == me);
            if let Some(u) = mine {
                if st.circles.iter().any(|x| x.id.as_bytes() == u.new_circle_id.as_slice()) {
                    out.push(c.id.clone());
                }
            }
        }
        out
    }

    /// The owned successor a superseded legacy circle was migrated onto (mine or one I followed), so the
    /// app can move a user sitting on a now-superseded circle straight to its replacement. `None` if the
    /// circle isn't superseded for me. Mirror of [`superseded_circle_ids`].
    pub fn circle_successor(&self, circle_id: String) -> Option<String> {
        let st = self.state.lock().unwrap();
        let me = st.me().node_id_bytes();
        let c = st.circles.iter().find(|c| c.id == circle_id)?;
        if let Some(f) = &c.followed_upgrade {
            return Some(f.clone());
        }
        c.upgrade_offers
            .iter()
            .filter_map(|w| CircleUpgrade::from_bytes(w).ok())
            .find(|u| u.creator == me)
            .and_then(|u| String::from_utf8(u.new_circle_id).ok())
            .filter(|id| st.circles.iter().any(|x| &x.id == id))
    }

    /// Delegate circle admin to `admin_hex` (§4.3). Requires that I am currently an admin (the creator
    /// or a creator-delegated admin) AND hold my account key. The grant is account-signed, versioned
    /// (higher-wins), stored, and re-broadcast on the control lane. Returns false if unauthorized.
    pub fn grant_circle_admin(&self, circle_id: String, admin_hex: String) -> bool {
        let mut st = self.state.lock().unwrap();
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return false };
        let Ok(admin) = decode_hex32(&admin_hex) else { return false };
        let Some(creator) = st.circles[idx].creator else { return false };
        let me = st.me().node_id_bytes();
        // I must currently be an admin to delegate.
        match circle_admin_set(&st, idx) {
            Some(admins) if admins.contains(&me) => {}
            _ => return false,
        }
        let Some(acct) = st.me_secret.as_ref().map(|m| Identity::from_seed(&m.secret_seed())) else { return false }; // grant must be account-signed
        let gid = circle_id.as_bytes().to_vec();
        // Next version for this (admin) key: one past the highest we hold.
        let mut version = 1u64;
        for w in &st.circles[idx].admin_grants {
            if let Ok(g) = AdminGrant::from_bytes(w) {
                if g.admin_account == admin && g.creator == creator {
                    version = version.max(g.version + 1);
                }
            }
        }
        let g = AdminGrant::issue(&acct, &gid, creator, admin, version);
        let w = g.to_bytes();
        // Replace any older stored grant for this admin, else append.
        let grants = &mut st.circles[idx].admin_grants;
        if let Some(slot) = grants.iter_mut().find(|e| {
            AdminGrant::from_bytes(e).map(|x| x.admin_account == admin && x.creator == creator).unwrap_or(false)
        }) {
            *slot = w;
        } else {
            grants.push(w);
        }
        true
    }

    /// State MY account's position on web devices in a circle: allowed (`true`) or not. Signed with
    /// the account key, so only a device that holds the account seed can — a linked (seedless)
    /// device, and so every browser, returns `false` and changes nothing. Whether my position
    /// DECIDES anything depends on the circle (`circle_web_access`): in a creator-bound circle only
    /// an admin's does; in a circle nobody provably owns, every member has to say yes. If the
    /// circle's answer changes, it re-keys at once.
    pub fn set_circle_web_access(&self, circle_id: String, allow: bool) -> bool {
        let mut st = self.state.lock().unwrap();
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return false };
        let Some(acct) = st.me_secret.as_ref().map(|m| Identity::from_seed(&m.secret_seed())) else { return false };
        let me = acct.public().node_id_bytes();
        let gid = circle_id.as_bytes().to_vec();
        let mut version = 1u64;
        for w in &st.circles[idx].web_policies {
            if let Ok(p) = CircleWebPolicy::from_bytes(w) {
                if p.signer == me {
                    if p.allow == allow {
                        return true; // already my position: nothing to sign, nothing to re-key
                    }
                    version = version.max(p.version + 1);
                }
            }
        }
        let wire = CircleWebPolicy::issue(&acct, &gid, allow, version).to_bytes();
        if store_web_policy(&mut st, idx, &wire) {
            mls_refresh_keying(&mut st, idx);
        }
        true
    }

    /// Where a circle stands on web devices, for its settings screen.
    pub fn circle_web_access(&self, circle_id: String) -> CircleWebAccessFfi {
        let st = self.state.lock().unwrap();
        let none = CircleWebAccessFfi {
            allowed: false,
            mine: false,
            can_sign: false,
            decided_by_admins: false,
            i_decide: false,
            waiting_on: vec![],
        };
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return none };
        // Every circle allows linked browsers (`circle_allows_web`). The record stays, with the
        // answer every caller should now read, so the generated bindings do not change.
        let _ = idx;
        CircleWebAccessFfi {
            allowed: true,
            mine: true,
            can_sign: st.me_secret.is_some(),
            decided_by_admins: false,
            i_decide: false,
            waiting_on: vec![],
        }
    }

    /// Is this device a web device (its own account-signed credential carries the web mark)?
    pub fn is_web_device(&self) -> bool {
        self_is_web(&self.state.lock().unwrap())
    }

    /// The current admin accounts of a circle (hex) — the creator plus every creator-delegated admin
    /// (`admin_closure`). Empty when no creator is pinned.
    pub fn circle_admins(&self, circle_id: String) -> Vec<String> {
        let st = self.state.lock().unwrap();
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return vec![] };
        match circle_admin_set(&st, idx) {
            Some(admins) => {
                let mut v: Vec<String> = admins.iter().map(|a| hex(a)).collect();
                v.sort();
                v
            }
            None => vec![],
        }
    }

    /// Remove a MEMBER's devices from the MLS tree, re-keying so they are cryptographically cut off
    /// (§4.3, the headline). Authorized only for the creator/an admin (checked inside `mls_build_remove`
    /// against the same verified chain receivers use); a non-admin call is a no-op. Builds ONE chained
    /// Remove+UpdatePath commit removing every leaf of `account_hex` at the next epoch; the removed
    /// device cannot derive the new `commit_secret` and so cannot open content sealed afterward. On a
    /// successful Remove it ALSO drops the account from circle membership (M4: keeps the roster and the
    /// tree consistent — a member cut from the tree is cut from the circle, not silently re-Added by the
    /// growth automation). Returns whether a Remove commit was authored.
    pub fn mls_remove_member(&self, circle_id: String, account_hex: String) -> bool {
        let mut st = self.state.lock().unwrap();
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return false };
        let Ok(target) = decode_hex32(&account_hex) else { return false };
        // The v2 tree, if this circle has one I can commit on (alone once it took over; beside the
        // v1 tree while the circle migrates, so the member is cut from both).
        let removed_v2 = keying_v2::remove_account(&mut st, idx, &target);
        let removed_v1 = Self::mls_remove_member_v1(&mut st, idx, &circle_id, &target);
        let removed = removed_v1 || removed_v2;
        if removed {
            // Drop the member from circle membership so the roster automation (`mls_grow_tree`) does
            // not immediately re-Add them: a tree Remove and a circle removal are one act (§4.3).
            let target_hex = hex(&target);
            purge_member_from_circle(&mut st.circles[idx], &target_hex);
        }
        removed
    }

    /// Re-Welcome a device that slept past the mailbox TTL (§5.5): hand it a FRESH self-contained
    /// Welcome at the CURRENT epoch so it re-enters without replaying the (pruned) chain and reads
    /// history from the ordinary re-seal backfill. Creator/keying-gated inside; a no-op otherwise.
    /// Returns whether a re-Welcome was emitted (it rides the next sync bundle to the sleeper).
    pub fn mls_rewelcome(&self, circle_id: String, device_hex: String) -> bool {
        let mut st = self.state.lock().unwrap();
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return false };
        let Ok(device_id) = decode_hex32(&device_hex) else { return false };
        mls_rewelcome_device(&mut st, idx, &device_id)
    }

    /// M3 keying telemetry (§4.5/§7.2/§7.3): `{state, epoch}` — see [`MlsKeyingStatusFfi`].
    pub fn mls_keying_status(&self, circle_id: String) -> MlsKeyingStatusFfi {
        let mut st = self.state.lock().unwrap();
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else {
            return MlsKeyingStatusFfi { state: "off".into(), epoch: 0 };
        };
        if !st.mls_keying || !circle_is_mls_capable(&st, idx) {
            return MlsKeyingStatusFfi { state: "off".into(), epoch: 0 };
        }
        // Recompute the flip. Some ⇒ live; None ⇒ shadow (not yet all-joined) or parked (a genesis
        // exists but the gate went false). We distinguish by whether the tree has run at all here.
        if let Some(content_epoch) = mls_refresh_keying(&mut st, idx) {
            // The tree epoch, whichever tree keys the circle (the v2 tree counts from 1 again).
            let base = if epoch_lane(content_epoch) == 2 { MLS2_EPOCH_BASE } else { MLS_EPOCH_BASE };
            return MlsKeyingStatusFfi { state: "live".into(), epoch: content_epoch - base };
        }
        if keying_v2::v1_suppressed(&st, idx) {
            // The v2 tree took over and is not keying right now: parked on the sender-keys lane.
            return MlsKeyingStatusFfi { state: "parked".into(), epoch: 0 };
        }
        let has_tree = st
            .shadow_trees
            .get(&circle_id)
            .map(|s| !s.commits.is_empty())
            .unwrap_or(false);
        let seed = st.device.as_ref().map(|d| d.secret_seed());
        let all_joined = st.shadow_trees.get(&circle_id).and_then(|s| {
            mls_replay(s, seed).map(|cur| keying_all_joined(s, &cur.tree))
        }).unwrap_or(false);
        // "parked": the tree could carry keying (genesis + all-joined) but the gate refused this bundle
        // (e.g. a non-capable device present) — though if we reached here the circle IS capable, so a
        // false gate with an all-joined tree means we couldn't derive (removed). Otherwise "shadow".
        let state = if has_tree && all_joined { "parked" } else { "shadow" };
        MlsKeyingStatusFfi { state: state.into(), epoch: 0 }
    }

    /// Adopt this DEVICE's transport/open identity (Option 1). The app passes its device-local seed
    /// (Apple: `DeviceKeyStore`); the engine then opens content sealed to this device's bundle, while the
    /// ACCOUNT identity stays the author/contact id + roster signer + fallback opener for older content.
    /// Pair with `register_device` so contacts learn to seal to this device. Idempotent.
    pub fn use_device_identity(&self, device_seed: Vec<u8>) -> bool {
        let Ok(seed): Result<[u8; 32], _> = device_seed.try_into() else { return false };
        self.state.lock().unwrap().device = Some(Arc::new(Identity::from_seed(&seed)));
        true
    }

    /// This device's transport node id hex (its device-key id when `use_device_identity` was set, else my
    /// account id). This is what to bind the iroh node to / register in my roster / dial.
    pub fn my_device_node_hex(&self) -> String {
        let st = self.state.lock().unwrap();
        match &st.device {
            Some(d) => hex(&d.public().node_id_bytes()),
            None => hex(&st.me().node_id_bytes()),
        }
    }

    /// This device's public bundle (for `register_device` — the routable bundle contacts seal to).
    pub fn my_device_bundle(&self) -> Vec<u8> {
        let st = self.state.lock().unwrap();
        match &st.device {
            Some(d) => d.public().to_bytes(),
            None => st.me().to_bytes(),
        }
    }

    /// All circles (id, name, member count) for the UI switcher.
    pub fn circles(&self) -> Vec<CircleInfoFfi> {
        self.state.lock().unwrap().circles.iter().map(|c| CircleInfoFfi {
            id: c.id.clone(),
            name: c.name.clone(),
            member_count: c.members.len() as u32,
        }).collect()
    }

    /// Create a circle (no-op if the id already exists).
    pub fn create_circle(&self, id: String, name: String) {
        let mut st = self.state.lock().unwrap();
        if !st.circles.iter().any(|c| c.id == id) {
            st.circles.push(Circle::bare(id, name));
        }
    }

    /// Create a circle you OWN — its id cryptographically binds to your account, so its creator is
    /// fixed by the id and established by every member without relying on an unauthenticated claim.
    /// Returns the new id. This is the path every user-created circle should take so its members share
    /// a verifiable creator for eviction authority; `create_circle` (caller-chosen id) stays for the
    /// default/dm/legacy circles that have no owner. Idempotent on the returned id.
    pub fn create_circle_owned(&self, name: String) -> String {
        let me = { self.state.lock().unwrap().me().node_id_bytes() };
        let id = mint_owned_circle_id(&me);
        {
            let mut st = self.state.lock().unwrap();
            if !st.circles.iter().any(|c| c.id == id) {
                st.circles.push(Circle::bare(id.clone(), name));
            }
        }
        // Pin + announce me as the (binding-verified) creator, issuing the propagating self-grant.
        let _ = self.set_circle_creator(id.clone(), self.my_node_hex());
        id
    }

    pub fn rename_circle(&self, id: String, name: String) {
        if let Some(c) = self.state.lock().unwrap().circles.iter_mut().find(|c| c.id == id) {
            c.name = name;
        }
    }

    /// Leave/delete a circle (you keep the default one).
    pub fn leave_circle(&self, id: String) {
        let mut st = self.state.lock().unwrap();
        st.circles.retain(|c| c.id != id || c.id == DEFAULT_CIRCLE);
        if !st.circles.iter().any(|c| c.id == id) {
            st.unread.retain(|u| u.circle != id);
        }
        drop(st);
        // Re-joining must be able to re-ingest the history this circle held.
        self.seen_envelopes.lock().unwrap().remove(&id);
    }

    /// Remove a member from ONE circle (their membership + their events there) without
    /// blocking them globally — they stay in your other circles and your default circle.
    pub fn remove_from_circle(&self, circle_id: String, node_hex: String) {
        let mut st = self.state.lock().unwrap();
        if let Some(c) = st.circles.iter_mut().find(|c| c.id == circle_id) {
            purge_member_from_circle(c, &node_hex);
        }
        drop(st);
        // Their events were just purged; if they're re-added, their re-sent history must be able
        // to land again rather than be skipped as already-seen.
        self.seen_envelopes.lock().unwrap().remove(&circle_id);
    }

    /// Block a node: remove them from every circle (members + their events) so their
    /// posts vanish and they can no longer be a sealed recipient. The caller also keeps
    /// a blocklist that drops their inbound frames and prevents re-add on handshake.
    pub fn block_member(&self, node_hex: String) {
        let mut st = self.state.lock().unwrap();
        for c in st.circles.iter_mut() {
            purge_member_from_circle(c, &node_hex);
        }
    }

    /// Force a fresh epoch for a circle — periodic forward-secrecy rotation (audit C2). My next key
    /// commit seals a new key to the current members; the previous key ages out of the retained
    /// window, so wire/relay ciphertext sealed under it can't be decrypted by a future compromise.
    /// Safe to call on a schedule (e.g. daily).
    pub fn rotate_circle(&self, circle_id: String) {
        let mut st = self.state.lock().unwrap();
        if let Some(c) = st.circles.iter_mut().find(|c| c.id == circle_id) {
            c.rotate_epoch();
        }
    }

    pub fn my_node_hex(&self) -> String {
        hex(&self.state.lock().unwrap().me().node_id_bytes())
    }

    /// The OPAQUE storage-key prefix for `member_hex`'s blobs of `kind` ("mailbox"/"media"/"presign")
    /// in a circle (audit transport-F4). The platform storage layer uses this instead of the cleartext
    /// circle id, so a blind relay can't tell circles apart and a non-member — lacking the member's
    /// circle secret — can't name/list/fetch the blobs. Returns nil if I don't hold that member's
    /// circle secret yet (a peer's arrives in their key commit; mine is generated on demand).
    pub fn storage_prefix(&self, circle_id: String, member_hex: String, kind: String) -> Option<String> {
        let mut st = self.state.lock().unwrap();
        let me_hex = hex(&st.me().node_id_bytes());
        let idx = st.circles.iter().position(|c| c.id == circle_id)?;
        if member_hex == me_hex {
            st.circles[idx].ensure_epoch(); // make sure my own circle secret exists
        }
        let secret = st.circles[idx].circle_secret_for(&me_hex, &member_hex)?;
        Some(mailbox_prefix(&secret, &circle_id, &kind))
    }

    /// Our public bundle to send in the handshake (Hello). Contains the keys a contact
    /// needs to seal posts *to* us — which the reach-me link/QR does not carry.
    pub fn my_bundle(&self) -> Vec<u8> {
        self.state.lock().unwrap().me().to_bytes()
    }

    pub fn verification_hex(&self) -> String {
        hex(&self.state.lock().unwrap().me().verification())
    }

    /// BLAKE3 verification hex of a received bundle — check it against the link's hash
    /// before trusting it (MITM guard).
    pub fn bundle_verification_hex(&self, bundle: Vec<u8>) -> Result<String, HavenError> {
        let id = HavenId::from_bytes(&bundle)
            .map_err(|e| HavenError::Invalid { msg: format!("bad bundle: {e}") })?;
        Ok(hex(&id.verification()))
    }

    /// A signed "business card": your chosen name + an optional one-line bio + an optional
    /// link, signed by your identity key so contacts display what **you** chose (a relay
    /// can't tamper). Layout: [u32 sig_len][hybrid signature][payload utf8], where the
    /// signed payload is JSON `{"n":name,"b":bio,"l":link}`. A name-only legacy blob (raw
    /// name after the signature, not JSON) is still accepted by the verifiers below.
    pub fn my_signed_profile(&self, name: String, bio: String, link: String, avatar: String, emoji: String) -> Vec<u8> {
        let mut st = self.state.lock().unwrap();
        // D8: a SEEDLESS device holds no account key, so it cannot MINT a card. It serves the primary's
        // card (installed via `set_cached_profile` when it arrives over self-sync / full-state push), or
        // empty until then — never a fabricated/unsigned one.
        let Some(me) = st.me_secret.as_ref() else {
            return st.cached_profile.clone().unwrap_or_default();
        };
        // `sd` is the seed-drop capability version (S0) and `ml` the MLS/TreeKEM capability version
        // (M0), both carried INSIDE the account-signed payload so neither can be forged or stripped by
        // a relay. An older client ignores the unknown JSON keys (proven in the field by `sd` shipping
        // the same way), so both are strictly additive; a missing marker always means "legacy," never
        // "downgraded."
        let out = sign_profile_card(me, name, bio, link, avatar, emoji);
        // Cache my own card too, so it rides `export_state` and a seedless sibling can adopt it verbatim.
        st.cached_profile = Some(out.clone());
        out
    }

    /// My card without the photo, for a friend request whose photo would take it past what a relay
    /// accepts. NOT cached: the cached card is the one my linked devices adopt and serve, and it must
    /// keep the photo. Empty on a device that holds no account key.
    pub fn my_photoless_profile(&self, name: String, bio: String, link: String, emoji: String) -> Vec<u8> {
        let st = self.state.lock().unwrap();
        st.me_secret.as_ref().map(|me| sign_profile_card(me, name, bio, link, String::new(), emoji)).unwrap_or_default()
    }

    /// Verify a contact's signed profile and return the authoritative **name** only (for
    /// callers that just need the display name). Accepts both the JSON card and the legacy
    /// name-only blob.
    pub fn verify_profile(&self, bundle: Vec<u8>, blob: Vec<u8>) -> Option<String> {
        self.verify_profile_card(bundle, blob).map(|c| c.name)
    }

    /// Verify a contact's signed business card against their bundle. Returns name/bio/link
    /// only if the hybrid signature checks out. A legacy name-only blob yields the name with
    /// empty bio/link.
    pub fn verify_profile_card(&self, bundle: Vec<u8>, blob: Vec<u8>) -> Option<ProfileCardFfi> {
        if blob.len() < 4 {
            return None;
        }
        let sig_len = u32::from_le_bytes([blob[0], blob[1], blob[2], blob[3]]) as usize;
        if sig_len > blob.len() - 4 {
            return None;
        }
        let sig = &blob[4..4 + sig_len];
        let payload = &blob[4 + sig_len..];
        let id = HavenId::from_bytes(&bundle).ok()?;
        // Verify the domain-separated signature; fall back to the legacy untagged form so cards signed by
        // older builds still validate during rollout; and (seed-drop S1) accept a card signed by one of the
        // account's AUTHORIZED DEVICES, chaining through the verified roster — the receive-side verifier for
        // when a later release signs profiles under the device key. The device path is additive: it's only
        // reached after the account-key verifies fail, which for today's account-signed cards never matches.
        let ok = id.verify(&profile_signing_bytes(payload), sig).is_ok()
            || id.verify(payload, sig).is_ok()
            || profile_signed_by_authorized_device(&self.state.lock().unwrap(), &id, &profile_signing_bytes(payload), sig);
        if !ok {
            return None;
        }
        // The signature is good, so the markers inside are the account's own claim. Learning here —
        // rather than only in `profile_seed_drop_version` — is what makes the compact-wire gate
        // converge on iOS and Android, which call this entry point and not that one.
        learn_capabilities(&mut self.state.lock().unwrap(), id.node_id_bytes(), payload);
        let text = String::from_utf8(payload.to_vec()).ok()?;
        // New card is JSON; anything else is a legacy name-only profile.
        match serde_json::from_str::<serde_json::Value>(&text) {
            Ok(v) if v.get("n").is_some() => Some(ProfileCardFfi {
                name: v.get("n").and_then(|x| x.as_str()).unwrap_or("").to_string(),
                bio: v.get("b").and_then(|x| x.as_str()).unwrap_or("").to_string(),
                link: v.get("l").and_then(|x| x.as_str()).unwrap_or("").to_string(),
                avatar: v.get("a").and_then(|x| x.as_str()).unwrap_or("").to_string(),
                emoji: v.get("e").and_then(|x| x.as_str()).unwrap_or("").to_string(),
            }),
            _ => Some(ProfileCardFfi { name: text, bio: String::new(), link: String::new(), avatar: String::new(), emoji: String::new() }),
        }
    }

    /// The seed-drop capability version a contact advertises in their SIGNED profile (S0), or 0 if the
    /// profile is legacy / carries no marker / fails verification. A missing marker is 0 = "legacy," NEVER
    /// treated as a downgrade (absence is never information). On an affirmatively-verified marker (>= 1) we
    /// monotonically record the account as seed-drop-capable — real negotiation, learned never inferred.
    /// The MLS/TreeKEM `ml` marker (M0) riding the same signed payload is learned here too, under the
    /// same rules; it does not affect the returned `sd` version.
    pub fn profile_seed_drop_version(&self, bundle: Vec<u8>, blob: Vec<u8>) -> u32 {
        if blob.len() < 4 {
            return 0;
        }
        let sig_len = u32::from_le_bytes([blob[0], blob[1], blob[2], blob[3]]) as usize;
        if sig_len > blob.len() - 4 {
            return 0;
        }
        let sig = &blob[4..4 + sig_len];
        let payload = &blob[4 + sig_len..];
        let Ok(id) = HavenId::from_bytes(&bundle) else { return 0 };
        // The marker is only inside the domain-separated (tagged) payload; verify against the account key or
        // an authorized device. An unsigned / forged marker is ignored → 0.
        let signed = profile_signing_bytes(payload);
        if !(id.verify(&signed, sig).is_ok()
            || profile_signed_by_authorized_device(&self.state.lock().unwrap(), &id, &signed, sig))
        {
            return 0;
        }
        let card = serde_json::from_slice::<serde_json::Value>(payload).ok();
        // The `ml` (MLS/TreeKEM, M0) marker rides the same verified payload and is learned the same
        // way: monotonic insert on an affirmatively-verified marker only. Piggybacking on this call —
        // the one place incoming signed profiles are already consumed — means the capability picture
        // converges with zero new app wiring, while the return value (the `sd` version) is untouched
        // for every existing caller.
        let ml = card
            .as_ref()
            .and_then(|v| v.get("ml").and_then(|x| x.as_u64()))
            .unwrap_or(0) as u32;
        if ml >= 1 {
            let mut st = self.state.lock().unwrap();
            st.mls_capable.insert(id.node_id_bytes());
            if ml >= 2 && st.mls2_capable.insert(id.node_id_bytes()) {
                // A v2 wire that arrived before this was known may be parked: let the poll retry it.
                st.circles.iter_mut().for_each(|c| c.pending_tree_retries = 0);
            }
        }
        // `cw` — can this account's client READ the compact envelope container? Learned the same
        // monotonic, affirmative-only way. Unlike `sd`/`ml` this one IS consumed in production: it
        // gates what we WRITE, so a missing marker must keep us on JSON.
        let cw = card
            .as_ref()
            .and_then(|v| v.get("cw").and_then(|x| x.as_u64()))
            .unwrap_or(0) as u32;
        if cw >= 1 {
            self.state.lock().unwrap().compact_wire_capable.insert(id.node_id_bytes());
        }
        let version = card
            .as_ref()
            .and_then(|v| v.get("sd").and_then(|x| x.as_u64()))
            .unwrap_or(0) as u32;
        if version >= 1 {
            self.state.lock().unwrap().seed_drop_capable.insert(id.node_id_bytes());
        }
        version
    }

    /// Add a contact's verified public bundle to a circle. Returns their node id hex.
    pub fn add_contact_bundle(&self, circle_id: String, bundle: Vec<u8>) -> Result<String, HavenError> {
        let id = HavenId::from_bytes(&bundle)
            .map_err(|e| HavenError::Invalid { msg: format!("bad bundle: {e}") })?;
        let node_hex = hex(&id.node_id_bytes());
        let mut st = self.state.lock().unwrap();
        let circle = st
            .circles
            .iter_mut()
            .find(|c| c.id == circle_id)
            .ok_or_else(|| HavenError::Invalid { msg: "unknown circle".into() })?;
        // The removal tombstone is AUTHORITATIVE: an automatic path (a handshake in `handleHello`, a
        // self-synced roster) must NEVER resurrect a member the user removed — that's exactly why
        // removal "never stuck". Refuse to re-add a tombstoned member and leave the tombstone intact.
        // Only an EXPLICIT re-add (which calls `clear_circle_removal` first) lifts it. This makes
        // removal robust even if a client-side guard misses (hex case, an unsynced client tombstone).
        if circle.removed_members.iter().any(|m| m.node_id_bytes() == id.node_id_bytes()) {
            return Ok(node_hex);
        }
        if !circle.members.iter().any(|c| c.node_id_bytes() == id.node_id_bytes()) {
            circle.members.push(id);
            // A brand-new member's key commit may already be parked (it raced the grant/hello).
            // Replay it now so their first posts open immediately instead of after a resend.
            if let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) {
                if !st.circles[idx].pending_commit.is_empty() {
                    drain_pending_commits(&mut st, idx);
                }
            }
        }
        Ok(node_hex)
    }

    /// Add an already-known contact (bundle held in some circle) to another circle —
    /// for composing a new circle out of your existing contacts.
    pub fn add_existing_to_circle(&self, circle_id: String, node_hex: String) -> Result<(), HavenError> {
        let mut st = self.state.lock().unwrap();
        let bundle = st
            .circles
            .iter()
            .flat_map(|c| c.members.iter())
            .find(|m| hex(&m.node_id_bytes()) == node_hex)
            .cloned()
            .ok_or_else(|| HavenError::Invalid { msg: "unknown contact".into() })?;
        let circle = st
            .circles
            .iter_mut()
            .find(|c| c.id == circle_id)
            .ok_or_else(|| HavenError::Invalid { msg: "unknown circle".into() })?;
        // Authoritative tombstone (see add_contact_bundle): refuse to resurrect a removed member; only
        // an explicit `clear_circle_removal` lifts it. The tombstone is left intact here.
        if circle.removed_members.iter().any(|m| m.node_id_bytes() == bundle.node_id_bytes()) {
            return Ok(());
        }
        if !circle.members.iter().any(|m| m.node_id_bytes() == bundle.node_id_bytes()) {
            circle.members.push(bundle);
            if let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) {
                if !st.circles[idx].pending_commit.is_empty() {
                    drain_pending_commits(&mut st, idx);
                }
            }
        }
        Ok(())
    }

    /// Lift a member's removal tombstone in a circle — the ENGINE side of an EXPLICIT re-add. The add
    /// paths (`add_contact_bundle` / `add_existing_to_circle`) now REFUSE to resurrect a tombstoned
    /// member, so a deliberate re-add must call this FIRST. Automatic paths (handshake, self-sync)
    /// never call it, so a removed member can only return by the user's explicit action — which is why
    /// removal now sticks across ticks. No-op if the circle or tombstone is absent.
    pub fn clear_circle_removal(&self, circle_id: String, node_hex: String) {
        let mut st = self.state.lock().unwrap();
        if let Some(c) = st.circles.iter_mut().find(|c| c.id == circle_id) {
            c.removed_members.retain(|m| hex(&m.node_id_bytes()) != node_hex);
        }
    }

    /// Node ids of the members of a circle (who to broadcast that circle's posts to).
    pub fn contact_node_ids(&self, circle_id: String) -> Vec<String> {
        self.state
            .lock()
            .unwrap()
            .circles
            .iter()
            .find(|c| c.id == circle_id)
            .map(|c| c.members.iter().map(|m| hex(&m.node_id_bytes())).collect())
            .unwrap_or_default()
    }

    /// Like `contact_node_ids`, but expanded to each member's currently-AUTHORIZED **device** ids (from
    /// their signed roster), so a post is delivered to whichever of a contact's devices is online — not a
    /// single shared account node id (which two of their devices would both answer to, breaking discovery).
    /// Members whose roster we haven't learned yet fall back to their account id (pre-multidevice peers
    /// keep working). De-duplicated; this is the transport dial set, distinct from the sealing set.
    pub fn contact_device_node_ids(&self, circle_id: String) -> Vec<String> {
        let st = self.state.lock().unwrap();
        let Some(c) = st.circles.iter().find(|c| c.id == circle_id) else { return vec![] };
        let members: Vec<HavenId> = c.members.clone();
        let idx = st.circles.iter().position(|c| c.id == circle_id).unwrap_or(0);
        // Nothing of this circle's is sent to a web device unless the circle allows web devices.
        recipients_with_devices_where(&members, &st.device_lists, circle_allows_web(&st, idx))
            .iter()
            .map(|h| hex(&h.node_id_bytes()))
            .collect()
    }

    /// The transport node ids to DIAL to reach ONE account: that account's currently-authorized device ids
    /// (from its roster), or — if we haven't learned its roster — the account id itself (pre-multidevice
    /// fallback). Lets a sender keep its social/allow logic on account ids and expand to devices only at the
    /// transport edge. Always includes the account id too, so an un-upgraded peer still on its account node
    /// stays reachable during the rollout. De-duplicated.
    pub fn device_node_ids_for(&self, account_hex: String) -> Vec<String> {
        let acct = account_hex.to_lowercase();
        let st = self.state.lock().unwrap();
        for (id, cd) in st.device_lists.iter() {
            if hex(id) == acct {
                let mut ids: Vec<String> =
                    cd.authorized_bundles().iter().map(|b| hex(&b.node_id_bytes())).collect();
                // Keep the account id in the dial set too. Dropping it (the regression) stranded any peer
                // still on its pre-multidevice account node, and — worse — a freshly-linked device that has
                // only PARTIALLY learned a contact's roster. A dead account id only costs a connect timeout;
                // omitting it can mean total unreachability.
                if !ids.iter().any(|i| *i == acct) {
                    ids.push(acct);
                }
                return ids;
            }
        }
        // No roster known → the contact is still on its account node (pre-multidevice). Dial that.
        vec![acct]
    }

    /// Resolve an authenticated transport DEVICE id back to the ACCOUNT id that authorized it, using
    /// the signed device rosters we hold. Returns the account hex, or `None` if we don't (yet) know
    /// which account owns this device. A device id that IS an account id we know (a pre-multidevice
    /// peer) resolves to itself. Used as a defense-in-depth cross-check that a directly-delivered call
    /// frame's cryptographically-proven sender matches the transport it arrived on (audit R1 rec a).
    pub fn account_for_device(&self, device_hex: String) -> Option<String> {
        let dev = device_hex.to_lowercase();
        let st = self.state.lock().unwrap();
        for (id, cd) in st.device_lists.iter() {
            let acct = hex(id);
            if acct == dev {
                return Some(acct);
            }
            if cd.authorized_bundles().iter().any(|b| hex(&b.node_id_bytes()) == dev) {
                return Some(acct);
            }
        }
        None
    }

    /// Export every CONTACT device roster I currently hold, each as tagged wire + the contact's account
    /// hex. My OTHER devices fold these into self-sync so a freshly-linked device learns which device ids
    /// to dial/seal for each friend WITHOUT first having to reach that friend itself — the bootstrap gap
    /// that left a linked Mac dialing dead account ids and timing out. Excludes my own roster.
    pub fn export_contact_rosters(&self) -> Vec<ContactRosterWire> {
        let st = self.state.lock().unwrap();
        let my_id = st.me().node_id_bytes();
        // Recover each contact's full account bundle (needed to wire-encode their roster) from circle members.
        let mut bundles: HashMap<[u8; 32], HavenId> = HashMap::new();
        for c in st.circles.iter() {
            for m in c.members.iter() {
                bundles.insert(m.node_id_bytes(), m.clone());
            }
        }
        let mut out = Vec::new();
        for (acct_id, cd) in st.device_lists.iter() {
            if *acct_id == my_id {
                continue;
            }
            if let Some(acct_pub) = bundles.get(acct_id) {
                // On a version tie `cd.list` is the widened view, which no signature covers: relay
                // the roster as it was signed.
                let wire = match st.roster_ties.get(acct_id) {
                    Some(tie) => encode_roster(
                        acct_pub,
                        &ContactDevices { list: tie.signed.clone(), credentials: cd.credentials.clone() },
                    ),
                    None => encode_roster(acct_pub, cd),
                };
                out.push(ContactRosterWire { account_hex: hex(acct_id), wire: tagged(TAG_DEVICE_ROSTER, &wire) });
            }
        }
        out
    }

    /// My OWN device roster, wire-encoded for self-sync — the fix for the own-device "bootstrap
    /// deadlock". Two of my devices that are never nearby and share no relay never learned each
    /// other's DEVICE id, because a device connects to a relay AS its device id and a relay only
    /// authorizes device ids it already holds in `device_lists[myAccount]`; the account id binds no
    /// endpoint, so there was no fallback and each device rejected the other with `ERR forbidden`
    /// forever (and relay-deletion tombstones, riding the same dead channel, never propagated → the
    /// deleted relay kept coming back). `export_contact_rosters` deliberately EXCLUDES my own roster,
    /// so self-sync never carried it. This does — self-sync publishes it under `roster:<myAccountHex>`
    /// and the peer ingests it via [`Self::ingest_roster_wire`], whose `acct_id == my_id` branch
    /// union-merges the sibling's device id into this device's own list → the relay then authorizes it.
    /// The `haven/self/…` self-sync slots are served to the account's own fleet by any relay (incl. a
    /// headless one — the owner gate needs no circle membership, only the account's devroster), so this
    /// converges over any shared relay both devices can reach — no relay change required.
    /// Returns 0 or 1 entries (empty until this device has registered itself).
    pub fn export_own_roster(&self) -> Vec<ContactRosterWire> {
        let st = self.state.lock().unwrap();
        let my_id = st.me().node_id_bytes();
        // A3: a primary re-signs its roster fresh; a seedless device rebroadcasts the primary-signed wire
        // it holds VERBATIM (trailer intact). `own_roster_wire` picks the right one.
        match st.own_roster_wire() {
            Some(wire) => vec![ContactRosterWire { account_hex: hex(&my_id), wire }],
            None => Vec::new(),
        }
    }

    /// Ingest a contact's device roster from tagged wire (what `export_contact_rosters` produces). Same
    /// verification as `receive`'s TAG_DEVICE_ROSTER path, but account-level so no circle context is
    /// needed. Verified against the account bundle carried in the wire.
    ///
    /// Answers only "does the engine now know this roster?". Callers that need to know whether it
    /// CHANGED — to keep querying other relays for a newer copy, or to re-seal history under the new
    /// epoch — must use [`Self::ingest_roster_wire_status`].
    /// Has any circle's epoch ADVANCED since the last call? Consumes the flag.
    ///
    /// Clients poll this and, when true, re-seal their own history under the new epoch (the full
    /// `export_my_envelopes` bundle). Anyone who joined or advanced past the old epoch can then read
    /// what was sealed under it; without that they hold content they can never open, and it looks
    /// exactly like a delivery failure from both ends.
    ///
    /// This replaces triggering on a roster change, which was only a PROXY for the epoch moving. The
    /// proxy passed in isolation and then missed in a longer run — the epoch also advances on
    /// periodic rotation and on tree commits carrying no roster change, and each of those stranded a
    /// peer on 27 unopenable envelopes. Ask the real question instead of a correlated one.
    /// Forensic dump of the parked TREE buffer: tag, signer (when parseable), and byte size of each
    /// entry, per circle. Diagnostic-only; exists because a forked fleet's parked commits are the
    /// only artifact that says WHO authored the branch each side is rejecting.
    pub fn debug_pending_tree_json(&self) -> String {
        let st = self.state.lock().unwrap();
        let mut out = Vec::new();
        for c in st.circles.iter() {
            if c.pending_tree.is_empty() { continue; }
            let rows: Vec<String> = c.pending_tree.iter().map(|raw| {
                let tag = raw.first().copied().unwrap_or(0);
                // Both commit and welcome carry a signer hint early; fall back to a hex sniff of the
                // first 32 bytes after the tag.
                let hint = raw.get(1..33).map(hex).unwrap_or_default();
                format!("{{\"tag\":{},\"len\":{},\"head\":\"{}\"}}", tag, raw.len(), &hint[..hint.len().min(16)])
            }).collect();
            out.push(format!("{{\"id\":\"{}\",\"tree\":[{}]}}", c.id, rows.join(",")));
        }
        format!("[{}]", out.join(","))
    }

    /// Forensic: every stored tree commit per circle — epoch, committer, proposal kinds, parent
    /// known-ness — plus this device's applied tree epoch. The artifact that names WHO authored the
    /// branch each side of a fork is the chain itself; nothing else records it.
    pub fn debug_tree_chain_json(&self) -> String {
        let st = self.state.lock().unwrap();
        let mut out = Vec::new();
        for c in st.circles.iter() {
            let Some(shadow) = st.shadow_trees.get(&c.id) else { continue };
            let rows: Vec<String> = shadow.commits.values().map(|b| {
                match treekem::Commit::from_bytes(b) {
                    Ok(cm) => {
                        let kinds: Vec<&str> = cm.proposals.iter().map(|p| match p.body {
                            treekem::ProposalBody::Add { .. } => "add",
                            treekem::ProposalBody::Remove { .. } => "remove",
                            _ => "other",
                        }).collect();
                        let parent_known = shadow.commits.contains_key(&cm.parent_commit_hash);
                        format!("{{\"epoch\":{},\"sender_leaf\":{},\"props\":\"{}\",\"parent_known\":{}}}",
                                cm.epoch, cm.sender_leaf, kinds.join("+"), parent_known)
                    }
                    Err(_) => "{\"epoch\":0}".into(),
                }
            }).collect();
            out.push(format!("{{\"id\":\"{}\",\"commits\":[{}]}}", &c.id[..c.id.len().min(20)], rows.join(",")));
        }
        format!("[{}]", out.join(","))
    }

    /// The circle ids whose epoch ADVANCED since the last call — consuming, like the bool form.
    ///
    /// The bool form made every client re-seal EVERY circle on any advance; on the Android leg that
    /// measured 96s for an own-device echo, nearly all of it hybrid-PQ re-signing of circles whose
    /// epoch had not moved at all. Scoping the re-seal to the circles actually affected is the
    /// whole difference.
    pub fn take_epoch_moved_circles(&self) -> Vec<String> {
        let mut st = self.state.lock().unwrap();
        for i in 0..st.circles.len() {
            if !st.circles[i].pending_tree.is_empty() && st.circles[i].pending_tree_retries < 8 {
                st.circles[i].pending_tree_retries += 1;
                drain_pending_tree(&mut st, i);
            }
        }
        let mut moved = Vec::new();
        for c in st.circles.iter_mut() {
            if c.epoch_moved {
                c.epoch_moved = false;
                moved.push(c.id.clone());
            }
        }
        moved
    }

    pub fn take_epoch_moved(&self) -> bool {
        let mut st = self.state.lock().unwrap();
        // Piggyback ONE bounded tree-buffer replay attempt per poll — but only while the buffer is
        // plausibly convergeable. Gate 3 measured the ungated version: on a genuinely forked fleet
        // the buffer never empties, so every poll re-verified ~20 MLS envelopes UNDER THE ENGINE
        // LOCK — the desktop dump froze for 10+ minutes and every leg slowed. Retry a few times,
        // then leave the buffer for event-driven triggers (a new tree envelope, a roster store, an
        // import); a fork needs resolution, not a hot loop.
        for i in 0..st.circles.len() {
            if !st.circles[i].pending_tree.is_empty() && st.circles[i].pending_tree_retries < 8 {
                st.circles[i].pending_tree_retries += 1;
                drain_pending_tree(&mut st, i);
            }
        }
        let mut moved = false;
        for c in st.circles.iter_mut() {
            if c.epoch_moved {
                c.epoch_moved = false;
                moved = true;
            }
        }
        moved
    }

    pub fn ingest_roster_wire(&self, wire: Vec<u8>) -> bool {
        self.ingest_roster_wire_status(wire) >= 0
    }

    /// As [`Self::ingest_roster_wire`], but says WHAT happened: `-1` refused (forged, or an attempted
    /// rollback to an older version), `0` already current, `1` stored — the roster changed.
    ///
    /// The three cases drive different client behaviour, and collapsing them is how two separate bugs
    /// got in. `0` must not read as failure (that made a healthy device log "INGEST REJECTED" on every
    /// poll and skip its post-roster recovery), and `0` must not read as success-and-stop either (that
    /// left a device pinned to a stale roster because the first relay it asked happened to hold the
    /// same version, while its siblings had moved on). Only `1` means the circle's epoch moved.
    pub fn ingest_roster_wire_status(&self, wire: Vec<u8>) -> i8 {
        if wire.first() != Some(&TAG_DEVICE_ROSTER) {
            return RosterIngest::Refused.code();
        }
        // Decode + verify with NO lock held (see `pre_verify_roster_wire`): the ML-DSA checks are
        // the whole cost of a roster, and they used to run under the engine lock — so every reader
        // (feeds, QA dumps, the UI) parked behind each contact roster a self-sync pass replayed.
        let Some(pre) = pre_verify_roster_wire(&wire[1..]) else {
            return RosterIngest::Refused.code();
        };
        let mut st = self.state.lock().unwrap();
        let outcome = match pre.verified {
            Some(verified) => store_verified_roster(&mut st, &pre.account, verified),
            None => RosterIngest::Refused,
        };
        note_roster_capability(&mut st, &pre.account, &pre.trailer); // S0: learn capability, never infer absence
        note_seedless_own_roster_wire(&mut st, &pre.account, &wire); // A3: keep MY primary-signed wire verbatim
        // PARITY with the mailbox arm (`receive` → TAG_DEVICE_ROSTER, which has always done
        // this): a roster — freshly stored OR already held — may make a parked "unknown
        // sender" envelope openable, so replay the durable buffer here too. Without it the
        // two ways of learning the same bytes had different consequences, and the PULL arm
        // is the only one a contact's roster ever takes on Android. Draining is idempotent
        // and cheap: still-locked events go straight back into the buffer.
        let drained = drain_all_pending(&mut st);
        if drained { RosterIngest::Stored.code() } else { outcome.code() }
    }

    /// The full public **bundles** of a circle's members — for multi-device sync. Another of the
    /// user's devices replays these through [`add_contact_bundle`] to reconstruct the circle and
    /// seal to every member. Bundles are public keys; replicating them (sealed to the user's own
    /// devices) leaks nothing.
    pub fn circle_member_bundles(&self, circle_id: String) -> Vec<Vec<u8>> {
        self.state
            .lock()
            .unwrap()
            .circles
            .iter()
            .find(|c| c.id == circle_id)
            .map(|c| c.members.iter().map(|m| m.to_bytes()).collect())
            .unwrap_or_default()
    }

    pub fn post(
        &self,
        circle_id: String,
        body: String,
        media: Vec<String>,
        music: Option<TrackRefFfi>,
        retention_secs: Option<u64>,
        story: bool,
        mute_video: bool,
        created_at: u64,
    ) -> Result<Vec<u8>, HavenError> {
        let music = music.map(|m| m.into_core());
        self.author(&circle_id, created_at, EventKind::Post { body, media, music, retention_secs, story, mute_video })
    }
    pub fn comment(&self, circle_id: String, target: String, body: String, media: Vec<String>, created_at: u64) -> Result<Vec<u8>, HavenError> {
        self.author(&circle_id, created_at, EventKind::Comment { target, body, media })
    }
    pub fn react(&self, circle_id: String, target: String, emoji: String, created_at: u64) -> Result<Vec<u8>, HavenError> {
        self.author(&circle_id, created_at, EventKind::Reaction { target, emoji })
    }
    pub fn unreact(&self, circle_id: String, target: String, emoji: String, created_at: u64) -> Result<Vec<u8>, HavenError> {
        self.author(&circle_id, created_at, EventKind::Unreact { target, emoji })
    }
    /// Create a poll: a question + options, optionally auto-closing at `close_at_ms` (0 = never).
    pub fn create_poll(&self, circle_id: String, question: String, options: Vec<String>, close_at_ms: u64, created_at: u64) -> Result<Vec<u8>, HavenError> {
        self.author(&circle_id, created_at, EventKind::Poll { question, options, close_at_ms })
    }
    /// Vote for option `option` of poll `target` (changeable until it closes; latest wins).
    pub fn vote(&self, circle_id: String, target: String, option: u32, created_at: u64) -> Result<Vec<u8>, HavenError> {
        self.author(&circle_id, created_at, EventKind::Vote { target, option })
    }
    /// Flag a media content-ref as sensitive for the whole circle (e.g. on-device SCA flagged it).
    /// Returns the sealed envelope to broadcast; once any member flags a ref, every client blurs it.
    pub fn flag_sensitive(&self, circle_id: String, target: String, created_at: u64) -> Result<Vec<u8>, HavenError> {
        self.author(&circle_id, created_at, EventKind::SensitiveFlag { target })
    }
    /// Media content-refs flagged sensitive in this circle's event log (by any member). The viewer
    /// blurs these regardless of whether their own platform has Sensitive Content Analysis.
    pub fn sensitive_refs(&self, circle_id: String) -> Vec<String> {
        let st = self.state.lock().unwrap();
        let Some(c) = st.circles.iter().find(|c| c.id == circle_id) else { return vec![] };
        let mut out: Vec<String> = c.events.iter().filter_map(|e| {
            if let EventKind::SensitiveFlag { target } = &e.kind { Some(target.clone()) } else { None }
        }).collect();
        out.sort();
        out.dedup();
        out
    }
    /// Add a custom emoji (`:name:`) to this circle's shared set. `content_ref` is the sealed media
    /// ref of the already-stored image. Anyone in the circle may add. Returns the sealed envelope.
    pub fn add_emoji(&self, circle_id: String, name: String, content_ref: String, animated: bool, w: u32, h: u32, bytes: u64, created_at: u64) -> Result<Vec<u8>, HavenError> {
        let probe = haven_p2p::emoji::PackEntry { name: name.clone(), content_ref: content_ref.clone(), animated, w, h, bytes };
        if !probe.within_caps() {
            return Err(HavenError::Invalid { msg: "emoji name or image is outside the allowed limits".into() });
        }
        self.author(&circle_id, created_at, EventKind::EmojiAdd { name, content_ref, animated, w, h, bytes })
    }
    /// Remove a custom emoji you added.
    pub fn remove_emoji(&self, circle_id: String, name: String, created_at: u64) -> Result<Vec<u8>, HavenError> {
        self.author(&circle_id, created_at, EventKind::EmojiRemove { name })
    }
    /// The circle's current custom emoji set, sorted by name.
    pub fn circle_emoji(&self, circle_id: String) -> Vec<CircleEmojiFfi> {
        let st = self.state.lock().unwrap();
        let Some(c) = st.circles.iter().find(|c| c.id == circle_id) else { return vec![] };
        haven_p2p::emoji::circle_emoji(&c.events).into_iter().map(|e| CircleEmojiFfi {
            name: e.name, content_ref: e.content_ref, animated: e.animated, w: e.w, h: e.h,
            bytes: e.bytes, author: e.author, token: e.token,
        }).collect()
    }
    /// Stored media that posts and comments don't name but people still see: the pictures of the circles'
    /// custom emoji, and GIFs used as a reaction. A cleanup that keeps only what posts name deletes them, and
    /// for an emoji added on this device that can be the only copy.
    pub fn emoji_media_refs(&self) -> Vec<String> {
        let st = self.state.lock().unwrap();
        let mut refs: Vec<String> = vec![];
        for c in &st.circles {
            refs.extend(haven_p2p::emoji::circle_emoji(&c.events).into_iter().map(|e| e.content_ref));
            refs.extend(c.events.iter().filter_map(|e| match &e.kind {
                EventKind::Reaction { emoji, .. } => emoji.strip_prefix("gif:").map(str::to_string),
                _ => None,
            }));
        }
        refs.retain(|r| !r.is_empty());
        refs.sort();
        refs.dedup();
        refs
    }
    /// File a report against event `target` (objectionable content / abuse). The reported author's
    /// FULL node hex is resolved from the local event log and embedded in the report, then the
    /// report is sealed + broadcast to the whole circle like any event — every member sees it and
    /// acts with the power they already hold (hide, remove-from-circle, block). Returns the
    /// envelope to broadcast.
    pub fn report(&self, circle_id: String, target: String, reason: String, comment: String, created_at: u64) -> Result<Vec<u8>, HavenError> {
        let author = {
            let st = self.state.lock().unwrap();
            let Some(c) = st.circles.iter().find(|c| c.id == circle_id) else {
                return Err(HavenError::Invalid { msg: "unknown circle".into() });
            };
            match c.events.iter().find(|e| e.id == target) {
                Some(e) => e.author.clone(),
                None => return Err(HavenError::Invalid { msg: "unknown target event".into() }),
            }
        };
        self.author(&circle_id, created_at, EventKind::Report { target, author, reason, comment })
    }

    /// Every report filed in this circle (by any member), in event-log order.
    pub fn reports(&self, circle_id: String) -> Vec<ReportFfi> {
        let st = self.state.lock().unwrap();
        let Some(c) = st.circles.iter().find(|c| c.id == circle_id) else { return vec![] };
        c.events
            .iter()
            .filter_map(|e| {
                if let EventKind::Report { target, author, reason, comment } = &e.kind {
                    Some(ReportFfi {
                        id: e.id.clone(),
                        reporter: e.author.clone(),
                        reporter_short: short(&e.author),
                        target: target.clone(),
                        author: author.clone(),
                        reason: reason.clone(),
                        comment: comment.clone(),
                        created_at: e.created_at,
                    })
                } else {
                    None
                }
            })
            .collect()
    }

    pub fn edit(&self, circle_id: String, target: String, body: String, media: Vec<String>, music: Option<TrackRefFfi>, mute_video: bool, created_at: u64) -> Result<Vec<u8>, HavenError> {
        let music = music.map(|m| m.into_core());
        self.author(&circle_id, created_at, EventKind::Edit { target, body, media, music, mute_video })
    }
    pub fn unsend(&self, circle_id: String, target: String, created_at: u64) -> Result<Vec<u8>, HavenError> {
        self.author(&circle_id, created_at, EventKind::Unsend { target })
    }

    /// The id of the event *I* authored in `circle_id` at `created_at` — how the author learns the
    /// engine-derived id of a post it just created (ids are content-addressed inside `Event::new`:
    /// BLAKE3(author ‖ created_at ‖ kind), so no caller can predict one). Exact because `author()`
    /// pushes the event into the circle's log before returning its envelope; `created_at` (pass the
    /// same timestamp you gave `post`) pins the lookup so an own-device event landing via sync in
    /// the same instant can't be mistaken for it. Newest match wins. `None` for an unknown circle
    /// or no match — callers treat this as best-effort (e.g. the sealed push banner's `p` deep-link
    /// tag simply stays absent, keeping the legacy circle route).
    pub fn last_authored_event_id(&self, circle_id: String, created_at: u64) -> Option<String> {
        let st = self.state.lock().unwrap();
        let me = hex(&st.me().node_id_bytes());
        st.circles
            .iter()
            .find(|c| c.id == circle_id)
            .and_then(|c| c.events.iter().rev().find(|e| e.author == me && e.created_at == created_at))
            .map(|e| e.id.clone())
    }

    /// Re-seal every event *I* authored in a circle into mailbox envelopes. Used to BACKFILL a
    /// mailbox set up after I'd already posted: the relay/S3 mailbox never saw those posts, so a
    /// member who wasn't online when I sent them can't fetch them. The app uploads each envelope
    /// to the new mailbox; envelopes are content-addressed, so re-uploading is idempotent.
    pub fn export_my_envelopes(&self, circle_id: String) -> Vec<Vec<u8>> {
        self.epoch_sync_bundle(&circle_id)
    }

    // ---- Multi-device (D16/Phase 4): seal circles to authorized devices, revoke by dropping one ----

    /// Record THIS account's own signed device roster (my linked devices) so my circles' key commits
    /// seal to all of them. Verified against my own account key; rotates my epochs so it takes effect.
    pub fn set_my_device_roster(&self, list: Vec<u8>, credentials: Vec<Vec<u8>>) -> bool {
        let mut st = self.state.lock().unwrap();
        let me_pub = st.me().clone();
        verify_and_store_roster(&mut st, &me_pub, &list, &credentials).known()
    }

    /// Record a CONTACT's signed device roster (verified against their pinned account bundle) so I seal
    /// to their devices and honor revocations. False on a forged / stale (rolled-back) roster.
    pub fn ingest_device_roster(&self, account_bundle: Vec<u8>, list: Vec<u8>, credentials: Vec<Vec<u8>>) -> bool {
        let Ok(account) = HavenId::from_bytes(&account_bundle) else { return false };
        // Signatures first, lock second (see `verify_roster`).
        let Some(verified) = verify_roster(&account, &list, &credentials) else { return false };
        let mut st = self.state.lock().unwrap();
        store_verified_roster(&mut st, &account, verified).known()
    }

    /// My own device roster, wire-encoded for sharing with contacts (rides the sync bundle so peers
    /// learn which of my devices to seal to). Empty if I haven't enrolled any devices yet.
    pub fn my_device_roster_wire(&self) -> Vec<u8> {
        // A3: primary re-signs; seedless rebroadcasts the granted wire verbatim (trailer intact).
        self.state.lock().unwrap().own_roster_wire().unwrap_or_default()
    }

    /// Self-register THIS device (its routable bundle) into my own signed roster so contacts learn to dial
    /// + seal to it. Each device calls this on launch with its own bundle (`my_device_bundle`). Issues an
    /// account-signed credential, UNIONS its id into my `DeviceList` (re-signing with my account key — so
    /// several iCloud-restored devices each accumulate rather than clobber), and returns my roster wire to
    /// broadcast to contacts. Idempotent: a no-op when already present, but still returns the current wire
    /// so the caller can (re)publish. Empty only if the bundle is invalid.
    pub fn register_device(&self, device_bundle: Vec<u8>, name: String, created_at: u64) -> Vec<u8> {
        let Ok(device) = HavenId::from_bytes(&device_bundle) else { return vec![] };
        let mut st = self.state.lock().unwrap();
        // A1: only the primary (seed-holder) authors its own roster. A SEEDLESS device NEVER mints or
        // re-signs a DeviceList / DeviceCredential — the primary is the sole roster authority (the enroll
        // grant delivers its credential + verbatim roster instead). Clients call this unconditionally at
        // boot; the `Option` on `me_secret` turns a missed skip into an explicit early return, not a panic.
        if st.me_secret.is_none() {
            return vec![];
        }
        let me_pub = st.me().clone();
        let acct_id = me_pub.node_id_bytes();
        let dev_id = device.node_id_bytes();
        let base = st.device_lists.get(&acct_id).map(|cd| cd.list.clone());
        let updated = match &base {
            Some(b) => b.with_self_added(dev_id, st.me_secret.as_ref().unwrap(), created_at),
            None => Some(DeviceList::signed(st.me_secret.as_ref().unwrap(), 1, created_at, vec![dev_id], vec![])),
        };
        if let Some(new_list) = updated {
            let mut creds =
                st.device_lists.get(&acct_id).map(|cd| cd.credentials.clone()).unwrap_or_default();
            if !creds.iter().any(|c| c.device_id() == dev_id) {
                creds.push(DeviceCredential::issue(st.me_secret.as_ref().unwrap(), &device, &name, created_at));
            }
            st.device_lists.insert(acct_id, ContactDevices { list: new_list, credentials: creds });
            for c in st.circles.iter_mut() {
                c.rotate_epoch();
            }
            // M4 roster→Add automation: a newly-registered device of a member drives a chained
            // Add into the LIVE tree (gated inside on the keying committer — inert with the switch
            // OFF, so this is a no-op unless I am the elected creator of a keying-live circle).
            for i in 0..st.circles.len() {
                mls_sync_roster_to_tree(&mut st, i);
            }
        }
        st.own_roster_wire().unwrap_or_default()
    }

    /// **Migration: retire the bare account-id leaf** from my own signed roster (docs/SWITCH-FLIP-1.0.7.md
    /// §1). An account that registered a legacy `{account, device}` roster before 1.0.7 cannot otherwise
    /// shed its bare account leaf — the own-roster merge is grow-only union — so the all-joined gate never
    /// completes and the circle settles permanently at `shadow` (dual-stack, legacy-keyed). Calling this
    /// mints a HIGHER-VERSION, account-signed roster with the account-leaf-retired flag set: the account
    /// id STAYS in `devices` (grow-only device set untouched) but stops being authorized, so the roster
    /// settles at the DEVICE-ONLY shape live MLS keying + seed-drop retirement require. Rebroadcast the
    /// returned-wire (`my_device_roster_wire`) to contacts so they drop my account leaf from their sealing
    /// set + tree.
    ///
    /// GATED, mirroring `self_sync_key_should_rotate` / the retirement switch — returns `false` and
    /// changes NOTHING unless the retirement path is actually being enabled AND the account is fully
    /// device-capable:
    ///   * I hold the account seed (only the account key can re-sign a roster — a seedless device never
    ///     mints one; A1, same guard as `register_device`),
    ///   * I have adopted a device identity (`use_device_identity`) — a device key to key content to, so
    ///     retiring the account leaf never strands the account with zero authorized leaves,
    ///   * the retirement switch is ON (`set_seed_drop_retire(true)`), and
    ///   * my own account is affirmatively seed-drop-capable.
    /// Idempotent: a no-op (returns `false`) once already retired — the flag is monotone/sticky, so this
    /// never churns a needless version bump / epoch rotation. With the gate unmet it is byte-identical to
    /// today (the account leaf is never dropped by absence).
    pub fn retire_account_leaf(&self) -> bool {
        let mut st = self.state.lock().unwrap();
        // Gate — all four conditions, else inert (byte-identical to today).
        if st.me_secret.is_none() || st.device.is_none() || !st.retire_account_key {
            return false;
        }
        let acct_id = st.me().node_id_bytes();
        if !st.seed_drop_capable.contains(&acct_id) {
            return false; // my own account not yet marked capable — don't retire prematurely
        }
        let Some(cd) = st.device_lists.get(&acct_id) else {
            return false; // no roster registered yet — nothing to retire (call register_device first)
        };
        let me = st.me_secret.as_ref().unwrap();
        // POSITIVE, versioned, account-signed retirement. `None` ⇒ already retired ⇒ sticky no-op.
        let Some(new_list) = cd.list.with_account_leaf_retired(me, now_secs()) else {
            return false;
        };
        let creds = cd.credentials.clone();
        st.device_lists.insert(acct_id, ContactDevices { list: new_list, credentials: creds });
        // The authorized-leaf set shrank (account leaf dropped) — rotate every epoch so the change takes
        // effect at the next key commit, exactly like register_device / a revocation.
        for c in st.circles.iter_mut() {
            c.rotate_epoch();
        }
        // Roster→tree: the retired account leaf is now unauthorized, so `mls_sync_roster_to_tree` Removes
        // it from any LIVE tree (gated inside on the keying committer — inert on an OFF/shadow circle).
        for i in 0..st.circles.len() {
            mls_sync_roster_to_tree(&mut st, i);
        }
        true
    }

    /// Whether MY OWN signed roster has retired the bare account-id leaf (the migration flag above).
    /// `false` on every legacy / not-yet-migrated account (absence is never "retired").
    pub fn account_leaf_retired(&self) -> bool {
        let st = self.state.lock().unwrap();
        let acct_id = st.me().node_id_bytes();
        st.device_lists.get(&acct_id).map(|cd| cd.list.account_leaf_retired).unwrap_or(false)
    }

    /// Everything a freshly-synced peer (or the relay mailbox) needs to read my contributions to a
    /// circle: the current epoch **key commit** (so they can open my epoch events) followed by my own
    /// events re-sealed under that epoch. Tagged for `receive`'s router. This is the *only* transport
    /// the key commits need — they ride the same sync/backfill path as events, so no platform
    /// networking change is required.
    fn epoch_sync_bundle(&self, circle_id: &str) -> Vec<Vec<u8>> {
        self.epoch_sync_bundle_impl(circle_id, true, 0)
    }

    /// `mine_only=false` re-seals EVERY member's events (not just mine) — for OWN-DEVICE sync, so a linked
    /// device gets the posts/DMs I RECEIVED from friends too, which sync_envelopes (mine-only) never sent.
    /// Re-sealing under my epoch preserves each event's own author + signature (the epoch seal is symmetric,
    /// not per-author), so a forwarded friend event still verifies + displays as theirs. `limit` caps to the
    /// most recent N events so this stays cheap when called periodically.
    fn epoch_sync_bundle_impl(&self, circle_id: &str, mine_only: bool, limit: u32) -> Vec<Vec<u8>> {
        self.epoch_sync_bundle_inner(circle_id, mine_only, limit, false, 0)
    }

    /// `before_ms` pages BACKWARDS through history: only events strictly older than it are
    /// considered, and `limit` then keeps the newest of those. 0 means "from the top". Together they
    /// are a cursor — a receiver asks for the page older than the oldest post it holds, and keeps
    /// asking until a page comes back empty.
    fn epoch_sync_bundle_inner(
        &self, circle_id: &str, mine_only: bool, limit: u32, head_only: bool, before_ms: u64,
    ) -> Vec<Vec<u8>> {
        self.epoch_sync_bundle_paged(circle_id, mine_only, limit, head_only, before_ms).0
    }

    /// Recent events from EVERY member of a circle (mine + received), re-sealed under my epoch, capped to
    /// `limit` — for own-device catch-up over nearby (a sibling gets friends' posts/DMs I received, not just
    /// my own). NOT for sending to friends (that stays mine-only via sync_envelopes).
    pub fn export_recent_envelopes(&self, circle_id: String, limit: u32) -> Vec<Vec<u8>> {
        self.epoch_sync_bundle_impl(&circle_id, false, limit)
    }

    /// Just the epoch HEAD — my device roster + the current key commit, NO event re-seals. Cheap
    /// (the commit is cached until the epoch/recipient set changes) and idempotent to receive.
    /// Upload this alongside every posted event: with the full-history backfill throttled to daily,
    /// a relay-only peer could otherwise receive an event sealed under a fresh epoch long before the
    /// commit that opens it arrives (the event would sit in `pending_epoch` until the next backfill).
    pub fn export_epoch_head(&self, circle_id: String) -> Vec<Vec<u8>> {
        self.epoch_sync_bundle_inner(&circle_id, true, 0, true, 0)
    }

    /// TreeKEM M2 SHADOW telemetry (`docs/TREEKEM-DESIGN.md` §9 row M2). Resolves this device's
    /// known genesis commits for a circle with the §5.1 fork rule (`select_chain`), checks that it
    /// holds the winner's Welcome (or a checkpoint descending from it), and reports `{epoch,
    /// tree_hash_hex, converged, fork_count}`. Read-only and inert: no secret is derived, logged or
    /// consumed for content. This is the M2 soak signal — every device in a fully-capable circle
    /// should report `converged=true` with an equal `tree_hash_hex` once sync has quiesced.
    pub fn mls_shadow_status(&self, circle_id: String) -> MlsShadowStatusFfi {
        let st = self.state.lock().unwrap();
        let none = MlsShadowStatusFfi { epoch: 0, tree_hash_hex: String::new(), converged: false, fork_count: 0 };
        let Some(shadow) = st.shadow_trees.get(&circle_id) else {
            // No v1 tree: the v2 tree took this circle over — report on that one.
            return keying_v2::shadow_status(&st, &circle_id).unwrap_or(none);
        };
        if shadow.commits.is_empty() {
            return none;
        }
        let gid = shadow.group_id.clone();
        // Resolve the fork: every device sees the same candidate set at quiescence and picks the
        // same winner (largest tip hash), the §5.1 convergence property.
        let candidates: Vec<Vec<Vec<u8>>> = shadow.commits.values().map(|b| vec![b.clone()]).collect();
        let Some(win) = treekem::select_chain(&shadow_genesis_parent(&gid), 1, &gid, &candidates) else {
            return none;
        };
        let wbytes = &candidates[win][0];
        let Ok(wc) = treekem::Commit::from_bytes(wbytes) else { return none };
        let wh = treekem::commit_hash(wbytes);
        let fork_count = (shadow.commits.len() - 1) as u32;
        // Converged iff I hold the WINNER's Welcome for its epoch (the secrets that derive its
        // epoch secret). Nothing is derived here and nothing secret is logged.
        // Stage 1: once the checkpoint has passed the genesis its Welcome is wiped; a device whose
        // checkpoint descends from the winner is converged on it all the same.
        let via_checkpoint = shadow
            .checkpoint
            .as_ref()
            .is_some_and(|ck| keying_genesis_of(shadow, ck.state.tip_hash).or(ck.genesis) == Some(wh));
        let converged = via_checkpoint || match shadow.my_welcomes.get(&wh) {
            Some(w) if w.epoch == wc.epoch => {
                // Nothing secret is logged: the epoch secret used to be printed here in hex. The
                // public tree hash is what a fleet compares.
                tracing::info!(
                    circle = %circle_id,
                    epoch = wc.epoch,
                    tree_hash = %hex(&wc.tree_hash),
                    fork_count,
                    "mls shadow: converged on winning tree"
                );
                true
            }
            _ => {
                tracing::info!(
                    circle = %circle_id,
                    epoch = wc.epoch,
                    tree_hash = %hex(&wc.tree_hash),
                    fork_count,
                    "mls shadow: winning tree known but no matching welcome yet"
                );
                false
            }
        };
        MlsShadowStatusFfi { epoch: wc.epoch, tree_hash_hex: hex(&wc.tree_hash), converged, fork_count }
    }

    /// Ingest a sealed envelope received from the network. Routes by wire tag: a key commit (stores
    /// the circle epoch key, then unlocks any buffered events), an epoch-sealed event, or a legacy
    /// per-recipient envelope (read-path compatibility during migration). Returns true if it changed
    /// state (a new event, or a newly-learned epoch key).
    pub fn receive(&self, circle_id: String, envelope: Vec<u8>) -> Result<bool, HavenError> {
        self.receive_impl(circle_id, envelope, true)
    }

    /// Re-seal everything **I** authored to a circle — to sync a peer that just
    /// connected. Only my own events (relaying others' would forge authorship).
    /// Hold these events of mine back from every bundle that can reach a friend (a sync, a page,
    /// a catch-up, a relay backfill) until they are taken off the list. The history handed to my
    /// own devices (`export_history_page`) still carries them. Replaces the previous list.
    pub fn set_held_events(&self, ids: Vec<String>) {
        self.state.lock().unwrap().held_events = ids.into_iter().collect();
    }

    pub fn sync_envelopes(&self, circle_id: String) -> Vec<Vec<u8>> {
        self.epoch_sync_bundle(&circle_id)
    }

    /// One PAGE of what I authored, for history that is fetched as it is looked at rather than
    /// blasted the moment someone is added.
    ///
    /// Adding a friend used to hand them everything: `sync_envelopes` re-seals my entire history —
    /// real cryptography per event — and sends the lot. For an account carrying an imported archive
    /// that is hundreds of envelopes on the sender, hundreds of unseals on the receiver, and the
    /// whole media backlog pulled behind it, all before the new member has looked at anything. The
    /// first screenful is what they actually need; the rest is a backlog they may never scroll to.
    ///
    /// So: `limit` newest events older than `before_ms` (0 = from the top). The receiver asks for
    /// the page older than the oldest post it holds and keeps asking as it scrolls back, exactly the
    /// way media is already fetched only when a tile appears. An empty page means it has reached the
    /// beginning.
    ///
    /// Every page still carries the roster, the key commit and the tree wires, so a page is
    /// self-sufficient: a receiver can open it without having seen any other page. `sync_envelopes`
    /// stays as it is, and stays the eventual-consistency backstop — nothing here can strand a peer,
    /// because the periodic full re-send still reconciles anything the paging missed.
    pub fn sync_envelopes_page(&self, circle_id: String, before_ms: u64, limit: u32) -> Vec<Vec<u8>> {
        self.epoch_sync_bundle_inner(&circle_id, true, limit, false, before_ms)
    }

    /// One page of a circle's WHOLE history — every member's events, not just mine — for handing a
    /// new device of MY OWN account its backlog (the history handoff). Same cursor contract as
    /// `sync_envelopes_page` (`before_ms` 0 = newest page; pass back `oldest_ms`; `events == 0` =
    /// done), but `mine_only = false`, exactly like `export_recent_envelopes`: re-sealing a friend's
    /// event under my epoch keeps its author and signature, so it still verifies as theirs.
    ///
    /// Own devices only. Friends get `sync_envelopes_page`, which never forwards others' events.
    pub fn export_history_page(&self, circle_id: String, before_ms: u64, limit: u32) -> HistoryPageFfi {
        let (envelopes, oldest_ms, events, media_refs) =
            self.epoch_sync_bundle_for(&circle_id, false, limit.max(1), false, before_ms, true);
        HistoryPageFfi { envelopes, oldest_ms, events, media_refs }
    }

    /// How many events `export_history_page` pages through for this circle — the history handoff's
    /// progress denominator. An upper bound (the export also drops sender-expired content, which is
    /// rare), so progress is clamped by the caller. No sealing.
    pub fn history_event_count(&self, circle_id: String) -> u64 {
        let st = self.state.lock().unwrap();
        st.circles.iter().find(|c| c.id == circle_id).map(|c| c.events.len() as u64).unwrap_or(0)
    }

    /// The oldest event I authored in a circle, in ms — 0 when I have authored none.
    ///
    /// A receiver cannot otherwise tell "you have reached the beginning of their history" from "the
    /// page was dropped", and would either stop early or ask forever. Cheap: one pass over the
    /// circle's events, no sealing.
    pub fn my_oldest_event_ms(&self, circle_id: String) -> u64 {
        let st = self.state.lock().unwrap();
        let me_hex = hex(&st.me().node_id_bytes());
        st.circles
            .iter()
            .find(|c| c.id == circle_id)
            .map(|c| {
                c.events
                    .iter()
                    .filter(|e| e.author == me_hex)
                    .map(|e| e.created_at)
                    .min()
                    .unwrap_or(0)
            })
            .unwrap_or(0)
    }

    /// ONE pass under the state lock clones this circle's events out; the reduce runs with the
    /// lock RELEASED — the same shape `activity` below already uses, and for the same reason.
    ///
    /// This used to hold the guard to the end of the function, so `map_feed` ran under the one
    /// global lock every other caller needs. Measured at 4,000 events in a single circle: 8.327 ms
    /// held of an 8.329 ms call — 99.98% of it. That is an app-wide stall, not a slow read, and
    /// `handleMediaRequest` on the apple side turns a peer's backlog of media asks into one of
    /// these per requested ref (see `feed_does_not_hold_the_engine_lock_across_the_reduce`).
    pub fn feed(&self, circle_id: String, now_ms: u64, viewer_retention_secs: Option<u64>) -> Vec<FeedItemFfi> {
        let (me, keep_own, events) = {
            let st = self.state.lock().unwrap();
            let me = hex(&st.me().node_id_bytes());
            let keep_own = st.keep_own_posts;
            let events = st
                .circles
                .iter()
                .find(|c| c.id == circle_id)
                .map(|c| c.events.clone())
                .unwrap_or_default();
            (me, keep_own, events)
        };
        map_feed(events, &me, now_ms, viewer_retention_secs, keep_own)
    }

    /// Activity rows across ALL circles, newest-first — who reacted to / commented on / voted on
    /// MY events, plus others' posts, stories and DMs (see `build_activity`). ONE pass under the
    /// state lock clones each circle's events out; the reduce runs with the lock released, so a
    /// large history can't stall every other caller (the mac beachball lesson).
    pub fn activity(&self, since_ms: u64, now_ms: u64) -> Vec<ActivityItemFfi> {
        let (me, circles) = {
            let st = self.state.lock().unwrap();
            let me = hex(&st.me().node_id_bytes());
            let circles: Vec<(String, Vec<Event>)> =
                st.circles.iter().map(|c| (c.id.clone(), c.events.clone())).collect();
            (me, circles)
        };
        let mut out: Vec<ActivityItemFfi> = Vec::new();
        for (circle_id, events) in circles {
            for it in build_activity(events, &me, &circle_id, since_ms, now_ms) {
                let actor_short = short(&it.actor_hex);
                out.push(ActivityItemFfi {
                    id: it.id,
                    kind: it.kind,
                    circle_id: circle_id.clone(),
                    actor_hex: it.actor_hex,
                    actor_short,
                    target_id: it.target_id,
                    snippet: it.snippet,
                    created_at: it.created_at,
                    emoji: it.emoji,
                });
            }
        }
        // Each per-circle reduce is newest-first; merge them into one global newest-first list.
        out.sort_by(|a, b| b.created_at.cmp(&a.created_at).then(a.id.cmp(&b.id)));
        out
    }

    /// Really delete expired content from a circle's event log. `feed` only hides expired items —
    /// this drops them (plus their orphaned comments/reactions/votes…) so they stop riding
    /// sync/backfill bundles and shrink from the persisted store on the next `export_state`.
    /// `viewer_retention_secs` = this circle's configured auto-delete, the SAME value the app
    /// passes to `feed`; my own posts honor the keep-my-posts toggle exactly as the feed does,
    /// while sender-set expiries purge unconditionally. Call on feed refresh. Returns the purged
    /// events' media content-refs so the app can GC the blobs (blob deletion is the app's job).
    pub fn purge_expired(&self, circle_id: String, viewer_retention_secs: Option<u64>, now_ms: u64) -> Vec<String> {
        let mut st = self.state.lock().unwrap();
        let me = hex(&st.me().node_id_bytes());
        let keep_own = st.keep_own_posts;
        let Some(c) = st.circles.iter_mut().find(|c| c.id == circle_id) else { return vec![] };
        purge_expired_from_circle(c, viewer_retention_secs, if keep_own { Some(&me) } else { None }, now_ms)
    }

    /// Seal a media blob to one contact (hybrid KEM → AES-256-GCM). The recipient
    /// opens it with `open_media`. Layout: [32 eph_x_pub][u32 pq_len][pq_ct][ciphertext].
    pub fn seal_media(&self, recipient_node_hex: String, data: Vec<u8>) -> Result<Vec<u8>, HavenError> {
        // Only the recipient lookup needs the engine; the KEM + AEAD over the blob run unlocked.
        let recipient: HavenId = {
            let st = self.state.lock().unwrap();
            // OWN account is a valid recipient — own-device media sync (a linked Mac/phone) seals media to the
            // account so any of the user's own devices (sharing the seed) can open it. The member-list lookup
            // alone failed here, since you aren't a member of your own circle, which silently broke ALL
            // own-device media transfer (the seal threw → the chunk send loop bailed before broadcasting).
            if hex(&st.me().node_id_bytes()) == recipient_node_hex {
                st.me().clone()
            } else if let Some(m) = st
                .circles
                .iter()
                .flat_map(|c| c.members.iter())
                .find(|m| hex(&m.node_id_bytes()) == recipient_node_hex)
                .cloned()
            {
                m
            } else {
                // C7: media requests arrive from DEVICE transports, so the recipient hex may be a device id,
                // not an account id. Resolve it against the known verified device bundles (mine + contacts');
                // otherwise a seedless requester — whose only id IS a device id — could never open the chunks.
                st.device_lists
                    .values()
                    .flat_map(|cd| cd.authorized_bundles())
                    .find(|b| hex(&b.node_id_bytes()) == recipient_node_hex)
                    .ok_or_else(|| HavenError::Invalid { msg: "unknown recipient".into() })?
            }
        };
        let (enc, key) =
            encapsulate_to(&recipient).map_err(|e| HavenError::Invalid { msg: format!("{e}") })?;
        let ct = seal(&key, &data);
        let mut out = Vec::with_capacity(36 + enc.pq_ct.len() + ct.len());
        out.extend_from_slice(&enc.eph_x_pub);
        out.extend_from_slice(&(enc.pq_ct.len() as u32).to_le_bytes());
        out.extend_from_slice(&enc.pq_ct);
        out.extend_from_slice(&ct);
        Ok(out)
    }

    /// Seal a push notification payload to a recipient AND sign it, so the recipient's NSE can prove
    /// who sent it (audit H2 — defeats the "anyone with my public key forges an alert" spoof). Used
    /// only for the small notification payload, NOT for media chunks (which would balloon with a
    /// per-chunk signature). Layout: `[NOTIF_V2][sender node id (32)][ed25519 sig (64)][seal_media]`.
    ///
    /// **Why this one route is Ed25519-only.** v1 carried the sender's full hybrid bundle (3,200 B)
    /// and a hybrid signature (3,373 B). Base64'd into an APNs payload that is ~10 KiB against a
    /// 4 KiB ceiling (5 KiB for VoIP), so Apple 413'd EVERY push: no DMs, no posts, and no call
    /// doorbell — which is also why calls never rang and no fallback banner appeared. The bundle
    /// alone exceeded the entire budget, so this could not be trimmed, only restructured.
    ///
    /// A node id already IS an Ed25519 public key, so the sender needs no bundle: 32 bytes both
    /// identify and verify. Authentication against forgery by a classical attacker is unchanged.
    /// What is given up is post-quantum authentication OF THE DOORBELL only — a future quantum
    /// adversary could ring a phone or fake a preview, but cannot read or forge content, which
    /// stays hybrid-sealed by `seal_media` and is re-verified through the normal path on open.
    /// Do not reuse this construction anywhere the payload is not APNs-capped: call SIGNALING
    /// (`seal_call_frame`) travels over iroh with no such limit and keeps the hybrid signature.
    pub fn seal_signed_notification(&self, recipient_node_hex: String, data: Vec<u8>) -> Result<Vec<u8>, HavenError> {
        let sealed = self.seal_media(recipient_node_hex.clone(), data.clone())?;
        let st = self.state.lock().unwrap();
        // D9: sign as the ACCOUNT when we hold the account key; a SEEDLESS device signs as itself.
        // The recipient resolves either from the 32-byte id it carries, exactly as before.
        let signer = st.account_or_device_signer();
        let node_id = signer.public().node_id_bytes();
        let sig = signer.sign_ed25519_only(&notif_signing_bytes(&recipient_node_hex, &data));
        let mut out = Vec::with_capacity(NOTIF_V2_PREFIX_LEN + sealed.len());
        out.push(NOTIF_V2);
        out.extend_from_slice(&node_id);
        out.extend_from_slice(&sig);
        out.extend_from_slice(&sealed);
        Ok(out)
    }

    /// Seal + sign a WebRTC call-signaling frame to ONE recipient (their account node hex). This is
    /// the ONLY call-signaling send path (audit R1): the SDP / ICE / control body is encrypted to the
    /// recipient — so a relay on the frame-9 forward path can neither read candidate IP addresses nor
    /// rewrite the DTLS-SRTP fingerprint inside an offer — AND signed by us, so the recipient
    /// cryptographically verifies who sent it instead of trusting a self-declared 64-hex prefix a
    /// relay could forge. Same construction as [`Self::seal_signed_notification`]; the signature is
    /// purpose-specific + domain-separated + binds the recipient and the wire frame type (NOT a raw
    /// signing oracle, audit H3). Recipient-per-frame, so a group call (one sealed frame per pairwise
    /// peer) is covered exactly like a 1:1. Layout:
    /// `[u32 bundle_len][sender bundle][u32 sig_len][sig][seal_media output]`.
    pub fn seal_call_frame(&self, recipient_node_hex: String, frame_type: u8, data: Vec<u8>) -> Result<Vec<u8>, HavenError> {
        let sealed = self.seal_media(recipient_node_hex.clone(), data.clone())?;
        let st = self.state.lock().unwrap();
        // D9: account key when held (byte-identical, pre-S4-openable); a seedless device signs + carries its
        // DEVICE bundle (openable once the S4.4/S4.5 receive-side device→account acceptance lands).
        let signer = st.account_or_device_signer();
        let bundle = signer.public().to_bytes();
        let sig = signer.sign(&call_signing_bytes(&recipient_node_hex, frame_type, &data));
        let mut out = Vec::with_capacity(8 + bundle.len() + sig.len() + sealed.len());
        out.extend_from_slice(&(bundle.len() as u32).to_le_bytes());
        out.extend_from_slice(&bundle);
        out.extend_from_slice(&(sig.len() as u32).to_le_bytes());
        out.extend_from_slice(&sig);
        out.extend_from_slice(&sealed);
        Ok(out)
    }

    /// Open + verify a call frame sealed to us with [`Self::seal_call_frame`]. Returns the PROVEN
    /// sender account hex + plaintext, or `None` if the blob can't be decrypted, or the carried
    /// signature doesn't verify against the carried sender bundle for THIS recipient + frame type.
    /// A malicious relay that (a) forged the sender, (b) rewrote the sealed body (e.g. swapped the
    /// DTLS-SRTP fingerprint), or (c) replayed a captured offer under a different frame type all fail
    /// here — the frame is dropped before any signaling logic sees it. Works identically on the direct
    /// iroh path and the frame-9 relay-forward path, because authentication rests on the signature,
    /// not on a transport-verified sender the relay path lacks.
    pub fn open_call_frame(&self, frame_type: u8, blob: Vec<u8>) -> Option<SignedCallFrame> {
        if blob.len() < 4 {
            return None;
        }
        let blen = u32::from_le_bytes(blob[0..4].try_into().ok()?) as usize;
        if blen > blob.len().saturating_sub(8) || blob.len() < 8 {
            return None;
        }
        let bundle = &blob[4..4 + blen];
        let slen = u32::from_le_bytes(blob[4 + blen..8 + blen].try_into().ok()?) as usize;
        if slen > blob.len() - 8 - blen {
            return None;
        }
        let sig = &blob[8 + blen..8 + blen + slen];
        let sealed = blob[8 + blen + slen..].to_vec();
        let plaintext = self.open_media(sealed)?;
        // The sender signs over the hex it ADDRESSED. Under device-id transport that may be one of
        // our DEVICE ids rather than our account id — a linked device dials and is dialed as itself.
        // Verifying only against the account id therefore rejected genuine frames as forgeries, which
        // is why a call could ring, be answered, and never connect: every invite (21) and hangup (12)
        // was discarded at this line.
        //
        // Accepting either identity does NOT weaken the recipient binding. Its purpose is to stop a
        // frame captured for one USER being replayed at another; both hexes here are OURS, so a frame
        // addressed to either is addressed to us. A frame addressed to anyone else still fails both.
        let (me_hex, my_device_hex) = {
            let st = self.state.lock().unwrap();
            (
                hex(&st.me().node_id_bytes()),
                st.device.as_ref().map(|d| hex(&d.public().node_id_bytes())),
            )
        };
        let sender = HavenId::from_bytes(bundle).ok()?;
        let addressed_to_us = sender
            .verify(&call_signing_bytes(&me_hex, frame_type, &plaintext), sig)
            .is_ok()
            || my_device_hex.as_deref().is_some_and(|dev| {
                sender.verify(&call_signing_bytes(dev, frame_type, &plaintext), sig).is_ok()
            });
        if !addressed_to_us {
            return None;
        }
        Some(SignedCallFrame { sender_hex: hex(&sender.node_id_bytes()), data: plaintext })
    }

    /// Why [`Self::open_call_frame`] refused a frame. Diagnostics only — it changes nothing and
    /// decides nothing; the caller logs the string when the real open returns None.
    ///
    /// The two failures mean OPPOSITE things and were previously indistinguishable, which is how
    /// "call frame DROPPED — seal/signature did not verify" could be either a fatal bug or entirely
    /// expected traffic:
    ///   * `decrypt-failed` — the blob was not sealed to a key we hold. Either the frame is simply
    ///     not for this device (a sibling device's copy), or the sender sealed to an identity we
    ///     can't open under (the account-leaf / seedless-device case).
    ///   * `sig-failed` — we DECRYPTED it, so it was addressed to us, but the signature doesn't
    ///     verify for `(me, frame_type, plaintext)`. The sender signs over the hex it ADDRESSED,
    ///     while we verify over our ACCOUNT hex — so a frame addressed to one of our DEVICE ids can
    ///     never verify here no matter how genuine it is. That asymmetry is a real bug, and this is
    ///     the string that proves it rather than inferring it.
    /// Diagnostic: why a circle's feed is emptier than its traffic, as JSON.
    ///
    /// `pending_epoch` is a DURABLE buffer. An envelope that arrives before the key that opens it —
    /// or before the roster that resolves its sender — parks there and waits to be replayed. The
    /// mailbox drain deliberately marks such a key SEEN (the bytes are already held; re-fetching
    /// identical bytes forever is the re-ingest storm this codebase has fought before), so from the
    /// outside a PARKED envelope and one that NEVER ARRIVED look exactly alike: the feed is short
    /// and nothing is logged. The two have opposite fixes — parked means "deliver the key/roster",
    /// absent means "fix the transport" — and nothing exposed which one was happening.
    ///
    /// That gap is what made a QA leg sit on a full buffer while reading as a delivery failure: the
    /// engine held 87 envelopes it could not open and reported a one-item feed, identically to a
    /// device whose relay was simply dead.
    ///
    /// Purely observational — it takes the lock, reads counters, and decides nothing.
    pub fn diag_delivery_json(&self) -> String {
        let st = self.state.lock().unwrap();
        let st_me_id = st.me().node_id_bytes();
        let mut circles = Vec::with_capacity(st.circles.len());
        for c in st.circles.iter() {
            let peers: std::collections::BTreeSet<&String> =
                c.peer_epoch_keys.keys().map(|(acct, _)| acct).collect();
            // WHICH key is missing, not merely how many are parked. A parked envelope names the
            // (author, epoch) slot that would open it; the held slots say whether we have it. Any
            // parked slot absent from the held set is the exact key that never converged — the
            // question every parked-buffer investigation actually needs answered.
            // Decode a BOUNDED prefix of the buffer. `parked` above is the exact count (a len());
            // this only names the distinct slots, and the caps below print 12 of them. The buffer
            // holds up to 512 envelopes and this runs on every QA dump, so decoding all of them
            // under the state lock would make the dump itself the slow thing being measured.
            const SLOTS_SCANNED: usize = 64;
            let mut want: std::collections::BTreeSet<String> = Default::default();
            for p in c.pending_epoch.iter().take(SLOTS_SCANNED) {
                if let Some(env) = p.parsed.as_ref().map(|p| &p.env) {
                    let a = env.sender_hex();
                    want.insert(format!("{}@{}", &a[..a.len().min(8)], env.epoch));
                }
            }
            let mut held: std::collections::BTreeSet<String> = Default::default();
            for (acct, ep) in c.peer_epoch_keys.keys() {
                held.insert(format!("{}@{}", &acct[..acct.len().min(8)], ep));
            }
            let me_short = hex(&st_me_id);
            for ep in c.my_epoch_keys.keys() {
                held.insert(format!("{}@{}", &me_short[..me_short.len().min(8)], ep));
            }
            let missing: Vec<&String> = want.difference(&held).collect();
            let q = |v: &std::collections::BTreeSet<String>| -> String {
                v.iter().take(12).map(|x| format!("\"{x}\"")).collect::<Vec<_>>().join(",")
            };
            circles.push(format!(
                "{{\"parked_slots\":[{}],\"held_slots\":[{}],\"missing_keys\":[{}],\"id\":\"{}\",\"events\":{},\"parked\":{},\"parked_tree\":{},\"my_epoch\":{},\"my_epoch_keys\":{},\"peer_epoch_keys\":{},\"peers_keyed\":{},\"members\":{}}}",
                q(&want),
                q(&held),
                missing.iter().take(12).map(|x| format!("\"{x}\"")).collect::<Vec<_>>().join(","),
                c.id.replace('"', ""),
                c.events.len(),
                c.pending_epoch.len(),
                c.pending_tree.len(),
                c.my_epoch,
                c.my_epoch_keys.len(),
                c.peer_epoch_keys.len(),
                peers.len(),
                c.members.len(),
            ));
        }
        // Known device rosters, by account — an unresolvable sender is the OTHER reason an
        // envelope parks, and it is invisible from the feed alone.
        let mut rosters = Vec::with_capacity(st.device_lists.len());
        for (acct, cd) in st.device_lists.iter() {
            rosters.push(format!(
                "{{\"account\":\"{}\",\"version\":{},\"devices\":{},\"credentials\":{}}}",
                hex(acct),
                cd.list.version,
                cd.list.devices.len(),
                cd.credentials.len(),
            ));
        }
        format!("{{\"circles\":[{}],\"rosters\":[{}]}}", circles.join(","), rosters.join(","))
    }

    pub fn diagnose_call_frame(&self, frame_type: u8, blob: Vec<u8>) -> String {
        if blob.len() < 4 {
            return "malformed:short".into();
        }
        let Some(blen) = blob[0..4].try_into().ok().map(u32::from_le_bytes).map(|v| v as usize) else {
            return "malformed:len".into();
        };
        if blen > blob.len().saturating_sub(8) || blob.len() < 8 {
            return "malformed:bundle".into();
        }
        let bundle = &blob[4..4 + blen];
        let Some(slen) = blob[4 + blen..8 + blen].try_into().ok().map(u32::from_le_bytes).map(|v| v as usize) else {
            return "malformed:siglen".into();
        };
        if slen > blob.len() - 8 - blen {
            return "malformed:sig".into();
        }
        let sig = &blob[8 + blen..8 + blen + slen];
        let sealed = blob[8 + blen + slen..].to_vec();
        let Some(plaintext) = self.open_media(sealed) else {
            return "decrypt-failed (not sealed to a key this device holds)".into();
        };
        let (me_hex, my_device) = {
            let st = self.state.lock().unwrap();
            (hex(&st.me().node_id_bytes()), st.device.as_ref().map(|d| hex(&d.public().node_id_bytes())))
        };
        let Some(sender) = HavenId::from_bytes(bundle).ok() else {
            return "bad-sender-bundle".into();
        };
        if sender.verify(&call_signing_bytes(&me_hex, frame_type, &plaintext), sig).is_ok() {
            return "ok".into();
        }
        // Decrypted fine but won't verify as addressed-to-our-account. If it verifies against our
        // DEVICE hex, the sender addressed the device and the receive side is checking the wrong id.
        if let Some(dev) = &my_device {
            if sender.verify(&call_signing_bytes(dev, frame_type, &plaintext), sig).is_ok() {
                return format!(
                    "sig-failed AS ACCOUNT but VERIFIES AS DEVICE {} — frame was addressed to our device id, receive side checks the account id",
                    &dev[..8.min(dev.len())]
                );
            }
        }
        format!("sig-failed for account {} (and device {:?}) — sender {}",
            &me_hex[..8.min(me_hex.len())],
            my_device.as_ref().map(|d| d[..8.min(d.len())].to_string()),
            &hex(&sender.node_id_bytes())[..8])
    }

    /// Open a media blob sealed to us by a contact. Returns the plaintext bytes.
    pub fn open_media(&self, sealed: Vec<u8>) -> Option<Vec<u8>> {
        if sealed.len() < 36 {
            return None;
        }
        let eph_x_pub: [u8; 32] = sealed[0..32].try_into().ok()?;
        let pq_len = u32::from_le_bytes(sealed[32..36].try_into().ok()?) as usize;
        if pq_len > sealed.len() - 36 {
            return None;
        }
        let pq_ct = sealed[36..36 + pq_len].to_vec();
        let ct = &sealed[36 + pq_len..];
        let enc = Encapsulation { eph_x_pub, pq_ct };
        let st = self.state.lock().unwrap();
        // Dual-open: device key (Option 1), then account key (legacy account-sealed media). Seedless: the
        // account arm is absent, and media addressed to a seedless device is sealed to its device bundle (C7).
        //
        // Branch on the AEAD open, NOT on `decapsulate(..).ok()`. ML-KEM decapsulation applies implicit
        // rejection: given a ciphertext it cannot decapsulate, it returns a PSEUDORANDOM shared secret
        // rather than an error (FIPS-203). So the device arm always returned `Some(garbage_key)`, the
        // `or_else` account arm was unreachable dead code, and `open` then failed — meaning a device
        // that had adopted a device identity could no longer open ANYTHING sealed to its account.
        // For calls that is every invite (21) and hangup (12): the phone rings, the callee answers,
        // and the call never connects. Only a successful AEAD open proves we used the right key.
        let try_open = |id: &Identity| decapsulate(id, &enc).ok().and_then(|k| open(&k, ct).ok());
        st.device
            .as_ref()
            .and_then(|d| try_open(d))
            .or_else(|| st.me_secret.as_ref().and_then(|m| try_open(m)))
    }

    /// Seal a media blob to the WHOLE circle (any member can open it). The shared
    /// store host stores the result opaquely — it can't read it. Returns the sealed
    /// envelope bytes to upload.
    pub fn seal_circle_media(&self, circle_id: String, data: Vec<u8>) -> Result<Vec<u8>, HavenError> {
        self.seal_circle_media_multi(vec![circle_id], data)
    }

    /// [`Self::seal_circle_media`] for a post shared to SEVERAL circles: ONE blob that every listed circle
    /// can open. The first id is the primary circle (recipient list + epoch entry, exactly the legacy
    /// layout); every further circle adds an epoch entry under that circle's key. Fails — rather than
    /// silently sealing for fewer circles — if any id is unknown, because a blob the chosen circle can't
    /// open is the bug this exists to prevent.
    pub fn seal_circle_media_multi(&self, circle_ids: Vec<String>, data: Vec<u8>) -> Result<Vec<u8>, HavenError> {
        let plan = self.media_seal_plan(&circle_ids)
            .ok_or_else(|| HavenError::Invalid { msg: "unknown circle".into() })?;
        plan.seal(&data).map_err(|e| HavenError::Invalid { msg: format!("{e}") })
    }

    /// Seal a media blob from a FILE to another FILE, entirely in NATIVE (off-heap) memory —
    /// symmetric to [`Self::open_circle_media_file`]. A large video (hundreds of MB) sealed via the
    /// in-memory [`Self::seal_circle_media`] forces the whole plaintext AND the whole sealed envelope
    /// through the caller's managed heap as one contiguous buffer; on iOS that single Swift `Data`
    /// allocation TRAPS (EXC_BREAKPOINT in `__DataStorage.init`) once it can't be satisfied, crashing
    /// the app the moment a big video is posted. Reading + sealing + writing here keeps every large
    /// buffer in native memory (bounded by physical RAM, not the small managed heap), and the caller
    /// then streams the sealed FILE to the mailbox in fixed windows — never holding it whole. Returns
    /// whether it succeeded; writes atomically via a `.part` rename.
    pub fn seal_circle_media_file(&self, circle_id: String, in_path: String, out_path: String) -> bool {
        self.seal_circle_media_file_multi(vec![circle_id], in_path, out_path)
    }

    /// [`Self::seal_circle_media_file`] for a post shared to several circles — see
    /// [`Self::seal_circle_media_multi`]. Same off-heap, atomic `.part`-rename behaviour.
    pub fn seal_circle_media_file_multi(&self, circle_ids: Vec<String>, in_path: String, out_path: String) -> bool {
        // The file is in memory ONCE: encrypted where it lies and written from there. It was there four times over
        // (the file, its ciphertext, the envelope, the envelope with its tag), 1.6 GB for a 400 MB video.
        let Some(plan) = self.media_seal_plan(&circle_ids) else { return false };
        let read = || -> std::io::Result<SealBuffer> {
            let mut file = std::fs::File::open(&in_path)?;
            let len = file.metadata()?.len() as usize;
            SealBuffer::read(&mut file, len)
        };
        let Some(env) = read().ok().and_then(|buffer| plan.seal_buffer(buffer).ok()) else { return false };
        let tmp = format!("{out_path}.part");
        let ok = std::fs::File::create(&tmp)
            .and_then(|mut f| env.write_to(&mut f))
            .and_then(|_| std::fs::rename(&tmp, &out_path))
            .is_ok();
        if !ok {
            let _ = std::fs::remove_file(&tmp);
        }
        ok
    }

    /// Open a circle-sealed media blob fetched from the shared store. Verifies the
    /// sender (read from the envelope) against the circle roster.
    /// Why did [`Self::open_circle_media`] refuse this blob? It returns a bare `None` for three very
    /// different failures — unknown circle, unresolvable sealer, or no key that opens it — and that
    /// single answer sent a whole debugging session chasing corrupt bytes, missing epoch keys and
    /// roster skew in turn. Report the stage, and whether we are even in the recipient list.
    pub fn media_open_diagnosis(&self, circle_id: String, sealed: Vec<u8>) -> String {
        let st = self.state.lock().unwrap();
        let Ok(env) = SealedEnvelope::from_bytes(&sealed) else {
            return format!("PARSE-FAIL bytes={} head={:?}", sealed.len(),
                           String::from_utf8_lossy(&sealed[..sealed.len().min(8)]));
        };
        let sender_hex = env.sender_hex();
        let me_hex = hex(&st.me().node_id_bytes());
        let dev_hex = st.device.as_ref().map(|d| hex(&d.public().node_id_bytes()));
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else {
            return format!("NO-SUCH-CIRCLE circle={circle_id} sender={}", hex_prefix(&sender_hex, 16));
        };
        let recips = env.recipient_ids_hex();
        let me_listed = recips.iter().any(|r| *r == me_hex);
        let dev_listed = dev_hex.as_ref().map_or(false, |d| recips.iter().any(|r| r == d));
        let sender_kind = if sender_hex == me_hex {
            "self"
        } else if st.circles[idx].members.iter().any(|m| hex(&m.node_id_bytes()) == sender_hex) {
            "member"
        } else if authorized_device_and_account(&st, idx, &sender_hex).is_some() {
            "authorized-device"
        } else {
            "UNRESOLVABLE"
        };
        format!(
            "sender={} kind={sender_kind} recipients={} me_listed={me_listed} dev_listed={dev_listed} \
have_seed={} have_device={} members={}",
            hex_prefix(&sender_hex, 16), recips.len(), st.me_secret.is_some(), st.device.is_some(),
            st.circles[idx].members.len())
    }

    pub fn open_circle_media(&self, circle_id: String, mut sealed: Vec<u8>) -> Option<Vec<u8>> {
        let keys = circle_media_keys(self, &circle_id, &sealed, &sealed_sender_hex(&sealed)?)?;
        let plain = keys.open_blob(&mut sealed)?;
        Some(plain.into_vec(sealed))
    }

    /// [`Self::open_circle_media`] that ALSO returns who sealed the blob — but only when that is
    /// PROVEN. Callers that make a trust decision about the announcement itself (e.g. "only the
    /// relay's OWNER may reactivate a deactivated relay") need the authenticated sender.
    ///
    /// The envelope header names a sender, but most opens go through the circle's epoch entry,
    /// which any member can produce and which checks no signature. So `sender_hex` is filled only
    /// when the envelope's hybrid signature verifies against the key of the sender it names (a
    /// member, me, or an authorized device); otherwise it is EMPTY and the data is still returned
    /// (it is circle content all the same, just not attributable). Treat empty as "not the owner".
    pub fn open_circle_media_sender(&self, circle_id: String, sealed: Vec<u8>) -> Option<OpenedCircleBlobFfi> {
        let env = SealedEnvelope::from_bytes(&sealed).ok()?;
        let keys = circle_media_keys(self, &circle_id, &sealed, &env.sender_hex())?;
        let data = keys.open(&env)?;
        let sender_hex = keys
            .senders
            .iter()
            .find(|s| env.is_signed_by(s))
            .map(|s| hex(&s.node_id_bytes()))
            .unwrap_or_default();
        Some(OpenedCircleBlobFfi { sender_hex, data })
    }

    /// Decrypt a circle-sealed media blob from a FILE and write the plaintext to another FILE, doing
    /// the whole decryption in NATIVE memory. A large video (hundreds of MB) sealed to the circle
    /// would OOM a phone's small managed heap (Android's ART heap is capped ~512 MB) if it went
    /// through `open_circle_media` as a byte array — but the sealed blob + plaintext live here in
    /// native (off-heap) memory, which is bound only by the device's physical RAM, so the video
    /// decrypts and a player can then stream it from `out_path`. Returns whether it succeeded.
    /// Tries `circle_id` first; on failure tries every known circle (media may be tagged to another).
    pub fn open_circle_media_file(&self, circle_id: String, sealed_path: String, out_path: String) -> bool {
        let Ok(mut sealed) = std::fs::read(&sealed_path) else { return false };
        // Decrypted IN PLACE (`open_blob`): the blob is held once, not as sealed bytes + a parsed copy
        // + the plaintext. Several 100 MB videos from a new friend's posts opened one after another,
        // at three and four times their size each, is what ran phones out of memory.
        let plaintext: Option<OpenedBlob> = (|| {
            let sender_hex = sealed_sender_hex(&sealed)?;
            // Snapshot the keys under the lock; the decrypt — hundreds of MB for a video — runs with
            // it released, so a large file never parks every other engine call behind it.
            let keys = {
                let st = self.state.lock().unwrap();
                // EPOCH entry first, across every circle's keys — see `open_circle_media`.
                let mut epoch_keys: Vec<[u8; 32]> = Vec::new();
                for c in st.circles.iter() {
                    epoch_keys.extend(c.media_epoch_keys());
                }
                let me_hex = hex(&st.me().node_id_bytes());
                // The circle the media is tagged to (passed) first, then any other circle we're in.
                let ordered = std::iter::once(circle_id.as_str())
                    .chain(st.circles.iter().map(|c| c.id.as_str()).filter(|id| *id != circle_id));
                let mut senders: Vec<HavenId> = Vec::new();
                for cid in ordered {
                    let Some(cidx) = st.circles.iter().position(|c| c.id == cid) else { continue };
                    // C6: account sender (member/me) or an authorized DEVICE sender (fully-capable circle).
                    let sender_pub = if sender_hex == me_hex {
                        st.me().clone()
                    } else if let Some(m) =
                        st.circles[cidx].members.iter().find(|m| hex(&m.node_id_bytes()) == sender_hex)
                    {
                        m.clone()
                    } else {
                        match authorized_device_and_account(&st, cidx, &sender_hex) {
                            Some((bundle, _)) => bundle,
                            None => continue,
                        }
                    };
                    senders.push(sender_pub);
                }
                MediaOpenKeys::snapshot(&st, &sealed, epoch_keys, senders)
            };
            keys.open_blob(&mut sealed)
        })();
        let Some(plaintext) = plaintext else { return false };
        let tmp = format!("{out_path}.part");
        let ok = std::fs::write(&tmp, plaintext.bytes(&sealed))
            .and_then(|_| std::fs::rename(&tmp, &out_path))
            .is_ok();
        if !ok {
            let _ = std::fs::remove_file(&tmp);
        }
        ok
    }

    /// Begin reading a sealed video from the front. `entry` is what the SIGNED post says about its pieces
    /// ([`media_pieces_entry`]), `head` the sealed file's first 128 bytes or more, `tail` its last 64 KB or so, where
    /// the content key is wrapped. `None` when no key of ours is there: load the file whole, as ever.
    pub fn open_media_stream(&self, entry: String, head: Vec<u8>, tail: Vec<u8>) -> Option<Arc<MediaStreamFfi>> {
        let pieces = haven_p2p::mediastream::Pieces::parse(&entry)?;
        let (item_key, epoch_keys, seeds) = {
            let st = self.state.lock().unwrap();
            let item_key = sealed_blob_id(&tail).and_then(|id| st.item_keys.get(&id).copied());
            // Every circle's keys, as for whole media (`open_circle_media_file`).
            let epoch_keys: Vec<[u8; 32]> = st.circles.iter().flat_map(|c| c.media_epoch_keys()).collect();
            let seeds: Vec<[u8; 32]> =
                [st.device.as_ref(), st.me_secret.as_ref()].into_iter().flatten().map(|i| i.secret_seed()).collect();
            (item_key, epoch_keys, seeds)
        };
        let me: Vec<Identity> = seeds.iter().map(Identity::from_seed).collect();
        let keys = haven_p2p::mediastream::StreamKeys { item_key, epoch_keys: &epoch_keys, me: &me };
        haven_p2p::mediastream::MediaStream::open(pieces, &head, &tail, &keys).map(|s| Arc::new(MediaStreamFfi(s)))
    }

    // ── Per-item content keys (DECISIONS D27) ───────────────────────────────────────────────

    /// SOURCE: this blob's own content key, from the last bytes of the sealed blob (or all of it),
    /// as `id(32) ‖ key(32)` — one entry of [`Self::seal_item_keys`]. Only a device holding the
    /// account key has an answer. `None` when the entry sealed to me is not within these bytes: ask
    /// again with a longer tail.
    pub fn item_key_from_tail(&self, tail: Vec<u8>) -> Option<Vec<u8>> {
        let seed = self.state.lock().unwrap().me_secret.as_ref().map(|m| m.secret_seed())?;
        let key = content_key_from_tail(&Identity::from_seed(&seed), &tail)?;
        let id = sealed_blob_id(&tail)?;
        Some(id.iter().chain(key.iter()).copied().collect())
    }

    /// SOURCE: entries from [`Self::item_key_from_tail`], signed by my account and sealed to ONE
    /// authorized device of mine, ready for the account lane. `None` without the account key, for a
    /// device my signed roster does not list, or for a malformed entry.
    pub fn seal_item_keys(&self, device_node_hex: String, entries: Vec<Vec<u8>>) -> Option<Vec<u8>> {
        let target = decode_hex32(&device_node_hex).ok()?;
        let keys: Vec<([u8; 32], [u8; 32])> = entries
            .iter()
            .map(|e| {
                (e.len() == 64).then(|| (e[..32].try_into().expect("32"), e[32..].try_into().expect("32")))
            })
            .collect::<Option<_>>()?;
        if keys.is_empty() {
            return None;
        }
        let (seed, device) = {
            let st = self.state.lock().unwrap();
            let seed = st.me_secret.as_ref()?.secret_seed();
            let mine = st.device_lists.get(&st.me().node_id_bytes())?;
            let device = mine
                .credentials
                .iter()
                .find(|c| c.device_id() == target && mine.list.is_authorized(&target))?
                .device
                .clone();
            (seed, device)
        };
        seal_item_key_grant(&Identity::from_seed(&seed), &device, &keys).ok()
    }

    /// TARGET: take in a key grant. Only one signed by MY account and sealed to THIS device is
    /// read. Returns how many keys were new.
    pub fn receive_item_keys(&self, grant: Vec<u8>) -> u32 {
        let (device_seed, account) = {
            let st = self.state.lock().unwrap();
            let Some(device) = st.device.as_ref() else { return 0 };
            (device.secret_seed(), st.me().clone())
        };
        let Some(keys) = open_item_key_grant(&Identity::from_seed(&device_seed), &account, &grant) else {
            return 0;
        };
        let mut st = self.state.lock().unwrap();
        let mut added = 0;
        for (id, key) in keys {
            if st.item_keys.len() >= MAX_ITEM_KEYS && !st.item_keys.contains_key(&id) {
                break;
            }
            if st.item_keys.insert(id, key) != Some(key) {
                added += 1;
            }
        }
        added
    }

    /// SOURCE: every blob the posts, comments and edits of all my circles name, newest first,
    /// each once, variant markers resolved to the blobs they pair. Leaves out what was unsent by
    /// its author and what the author's own timer has expired: neither is handed on.
    pub fn history_media_refs(&self, now_ms: u64) -> Vec<MediaRefFfi> {
        let mut named: Vec<(u64, String, String)> = Vec::new();
        {
            let st = self.state.lock().unwrap();
            for c in &st.circles {
                let unsent: HashSet<(&str, &str)> = c
                    .events
                    .iter()
                    .filter_map(|e| match &e.kind {
                        EventKind::Unsend { target } => Some((e.author.as_str(), target.as_str())),
                        _ => None,
                    })
                    .collect();
                for e in &c.events {
                    if unsent.contains(&(e.author.as_str(), e.id.as_str())) {
                        continue;
                    }
                    if let EventKind::Post { retention_secs, .. } = &e.kind {
                        if is_expired(e.created_at, *retention_secs, None, now_ms) {
                            continue;
                        }
                    }
                    for entry in event_media_refs(&e.kind) {
                        for r in blob_refs_of(entry) {
                            named.push((e.created_at, c.id.clone(), r.to_string()));
                        }
                    }
                }
            }
        }
        named.sort_by(|a, b| b.0.cmp(&a.0));
        let mut seen: HashSet<String> = HashSet::new();
        named
            .into_iter()
            .filter(|(_, _, r)| seen.insert(r.clone()))
            .map(|(_, circle_id, reference)| MediaRefFfi { circle_id, reference })
            .collect()
    }

    /// How many per-item keys this device holds.
    pub fn item_key_count(&self) -> u64 {
        self.state.lock().unwrap().item_keys.len() as u64
    }

    /// True when key / tree state was authored since the last `export_state` — an epoch rotation, a
    /// key commit, a genesis, an Add/Remove/Update commit, a (re-)Welcome. The apps call this after
    /// anything that produces envelopes to send (`sync_envelopes`, `sync_envelopes_page`,
    /// `export_my_envelopes`, a bundle) and EXPORT BEFORE SENDING when it is true: the envelopes carry
    /// material minted with fresh randomness, and a kill between the send and a debounced save
    /// relaunched on state that had never minted them — so it minted different ones, and the devices
    /// that took the first set forked away (e2e `launch` → `multirelay`).
    pub fn key_state_unsaved(&self) -> bool {
        let now = key_state_digest(&self.state.lock().unwrap());
        *self.saved_key_digest.lock().unwrap() != Some(now)
    }

    /// Serialize all circles (members + events) for on-disk persistence.
    pub fn export_state(&self) -> Vec<u8> {
        // Snapshot under the lock, serialize with it released: the JSON encode of a large store (every
        // event, and every 32-byte key as a decimal array) was most of the hold — 2.7 s for a 170 KB
        // state on the loaded e2e desktop, parking every receive and feed behind a routine save.
        let (ps, digest) = {
            let st = self.state.lock().unwrap();
            (Self::persist_snapshot(&st), key_state_digest(&st))
        };
        let out = serde_json::to_vec(&ps).unwrap_or_default();
        // Recorded when the bytes are handed over: the caller writes them next (atomically), and a
        // caller that fails to write asks again — `key_state_unsaved` is a hint to save, never a skip.
        *self.saved_key_digest.lock().unwrap() = Some(digest);
        out
    }
}

impl HavenSocial {
    /// The v1 tree's half of `mls_remove_member`: one chained Remove of every leaf of `target`.
    fn mls_remove_member_v1(st: &mut NetState, idx: usize, circle_id: &str, target: &[u8; 32]) -> bool {
        let seed = st.device.as_ref().map(|d| d.secret_seed());
        let Some(shadow) = st.shadow_trees.get(circle_id) else { return false };
        let Some(cur) = mls_replay(shadow, seed) else { return false };
        // Every current leaf of the target account (a member may run multiple devices).
        let mut leaves: Vec<u32> = Vec::new();
        for (i, slot) in cur.tree.slots.iter().enumerate() {
            if let treekem::TreeSlot::Leaf(l) = slot {
                if i % 2 == 0 {
                    if let Ok(c) = DeviceCredential::from_bytes(&l.device_credential) {
                        if c.account_id == *target {
                            leaves.push((i / 2) as u32);
                        }
                    }
                }
            }
        }
        if leaves.is_empty() {
            return false;
        }
        mls_build_remove(st, idx, &leaves)
    }

    /// Everything `export_state` persists, copied out of the engine state.
    fn persist_snapshot(st: &NetState) -> PersistState {
        PersistState {
            circles: st.circles.iter().map(|c| PersistCircle {
                id: c.id.clone(),
                name: c.name.clone(),
                members: c.members.iter().map(|m| m.to_bytes()).collect(),
                removed_members: c.removed_members.iter().map(|m| m.to_bytes()).collect(),
                events: c.events.clone(),
                my_epoch: c.my_epoch,
                my_epoch_keys: c.my_epoch_keys.iter().map(|(e, k)| (*e, *k)).collect(),
                peer_epoch_keys: c.peer_epoch_keys.iter().map(|((a, e), k)| (a.clone(), *e, *k)).collect(),
                my_epoch_keys_alt: c
                    .my_epoch_keys_alt
                    .iter()
                    .flat_map(|(e, ks)| ks.iter().map(move |k| (*e, *k)))
                    .collect(),
                peer_epoch_keys_alt: c
                    .peer_epoch_keys_alt
                    .iter()
                    .flat_map(|((a, e), ks)| ks.iter().map(move |k| (a.clone(), *e, *k)))
                    .collect(),
                my_circle_secret: c.my_circle_secret,
                peer_circle_secrets: c.peer_circle_secrets.iter().map(|(a, s)| (a.clone(), *s)).collect(),
                rotated_at: c.rotated_at,
                cached_commit: c.cached_commit.clone(),
                pending_epoch: c.pending_epoch.iter().map(|p| p.raw.clone()).collect(),
                pending_tree: c.pending_tree.clone(),
                pending_commit: c.pending_commit.clone(),
                creator: c.creator,
                creator_pinned: c.creator_pinned,
                admin_grants: c.admin_grants.clone(),
                web_policies: c.web_policies.clone(),
                upgrade_offers: c.upgrade_offers.clone(),
                followed_upgrade: c.followed_upgrade.clone(),
            }).collect(),
            seedless_roster_wire: st.seedless_roster_wire.clone(),
            cached_profile: st.cached_profile.clone(),
            unread: st.unread.clone(),
            item_keys: (!st.item_keys.is_empty()).then(|| {
                let mut v: Vec<(&[u8; 32], &[u8; 32])> = st.item_keys.iter().collect();
                v.sort();
                v.into_iter().flat_map(|(id, key)| id.iter().chain(key.iter()).copied()).collect()
            }),
            shadow_trees: {
                let mut v: Vec<PersistShadow> =
                    st.shadow_trees.iter().map(|(c, t)| PersistShadow::from_tree(c, t)).collect();
                v.sort_by(|a, b| a.circle.cmp(&b.circle));
                v
            },
            shadow_trees_v2: {
                let mut v: Vec<PersistShadow> =
                    st.v2_trees.iter().map(|(c, t)| PersistShadow::from_tree(c, t)).collect();
                v.sort_by(|a, b| a.circle.cmp(&b.circle));
                v
            },
            device_rosters: {
                let me_id = st.me().node_id_bytes();
                let me_bundle = st.me().to_bytes();
                st.device_lists.iter().filter_map(|(acct_id, cd)| {
                    // Resolve the account's FULL bundle (needed to re-verify on import) from me or a member.
                    let account_bundle = if *acct_id == me_id {
                        me_bundle.clone()
                    } else {
                        st.circles.iter().flat_map(|c| c.members.iter())
                            .find(|m| m.node_id_bytes() == *acct_id)
                            .map(|m| m.to_bytes())?
                    };
                    // On a version tie the stored list is the widened view; what is saved is the
                    // roster as it was SIGNED (it is re-verified on load), plus the tie below.
                    let signed = st.roster_ties.get(acct_id).map(|t| &t.signed).unwrap_or(&cd.list);
                    Some((account_bundle, signed.to_bytes(), cd.credentials.iter().map(|c| c.to_bytes()).collect()))
                }).collect()
            },
            roster_ties: {
                let mut v: Vec<PersistRoster> = Vec::new();
                for (acct_id, tie) in st.roster_ties.iter() {
                    let Some(account) =
                        st.circles.iter().flat_map(|c| c.members.iter()).find(|m| m.node_id_bytes() == *acct_id)
                    else {
                        continue;
                    };
                    for other in &tie.others {
                        v.push((account.to_bytes(), other.to_bytes(), Vec::new()));
                    }
                }
                v.sort();
                v
            },
        }
    }
}

#[uniffi::export]
impl HavenSocial {

    /// Merge a previously-exported store back in (dedup by event id / member node id),
    /// so circles, posts, and connections survive restarts and updates. Migrates the
    /// legacy single-circle format into the default circle.
    ///
    /// Says nothing about how that went: use [`Self::import_state_checked`] wherever the engine is
    /// saved over the same file afterwards.
    pub fn import_state(&self, data: Vec<u8>) {
        let _ = self.import_state_checked(data);
    }

    /// [`Self::import_state`], and whether it worked. What this build can't read is skipped, kept and
    /// written back by every later save (see [`UnreadState`]); the rest is imported.
    pub fn import_state_checked(&self, data: Vec<u8>) -> StateImport {
        // Decode the blob — and every parked envelope in it — BEFORE taking the engine lock, and let
        // the restore's drains open what they unlock with the lock released (`RecvCtx`).
        let mut current = parse_state(&data);
        let unread = current.as_mut().map(|(ps, _)| std::mem::take(&mut ps.unread)).unwrap_or_default();
        // A part an earlier build left unread may be readable by this one.
        let (mut again, mut still) = (vec![], vec![]);
        for u in unread {
            match serde_json::from_str::<PersistState>(&u.doc) {
                Ok(ps) => again.push(take_parked(ps)),
                Err(_) => still.push(u),
            }
        }
        let legacy = if current.is_none() { serde_json::from_slice::<LegacyPersistState>(&data).ok() } else { None };
        if current.is_none() && legacy.is_none() {
            tracing::error!(target: "haven_ffi::state", "saved state unusable: {} bytes", data.len());
            return StateImport { usable: false, unread: 0 };
        }
        let _ctx = RecvCtxScope::install();
        let count = self.import_state_locked(current, again, still, legacy);
        self.finish_deferred_opens();
        StateImport { usable: true, unread: count }
    }

    /// Merge an EARLIER copy of this account's own saved state into a running engine: one an interrupted save
    /// left behind, or one refused because this device has saved newer ones since. Posts, members and the
    /// keys to what friends wrote come back; this account's own keys, trees and device lists do not, because
    /// the running engine's are newer. Only ever adds, and never anybody removed since.
    ///
    /// `usable: false`, and nothing merged, when the bytes are no saved state or not this account's: a device
    /// may have held another one, and what that one read must not turn up here.
    pub fn import_earlier_copy(&self, data: Vec<u8>) -> StateImport {
        let refused = StateImport { usable: false, unread: 0 };
        let Some((mut ps, parked)) = parse_state(&data) else { return refused };
        let (me, me_hex) = {
            let st = self.state.lock().unwrap();
            (st.me().node_id_bytes(), hex(&st.me().node_id_bytes()))
        };
        let is_me = |bundle: &[u8]| HavenId::from_bytes(bundle).map(|m| m.node_id_bytes() == me).unwrap_or(false);
        // An account never lists itself: finding me among the members means a friend's view of me.
        let theirs = ps.circles.iter().any(|c| c.members.iter().any(|m| is_me(m)));
        let mine = ps.circles.iter().any(|c| c.events.iter().any(|e| e.author == me_hex))
            || ps.device_rosters.iter().any(|(account, _, _)| is_me(account));
        if theirs || !mine {
            return refused;
        }
        for c in &mut ps.circles {
            c.my_epoch = 0;
            c.my_epoch_keys.clear();
            c.my_epoch_keys_alt.clear();
            c.my_circle_secret = [0u8; 32];
            c.rotated_at = 0;
            c.cached_commit = None;
            c.pending_tree.clear();
        }
        ps.device_rosters.clear();
        ps.roster_ties.clear();
        ps.shadow_trees.clear();
        ps.shadow_trees_v2.clear();
        ps.seedless_roster_wire = None;
        ps.cached_profile = None;
        ps.unread.clear();
        let _ctx = RecvCtxScope::install();
        let count = self.import_state_locked(Some((ps, parked)), vec![], vec![], None);
        self.finish_deferred_opens();
        StateImport { usable: true, unread: count }
    }
}

/// Names the envelope kind behind a long `receive_locked` hold (the lock watchdog only knows the site).
struct SlowApply {
    at: clock::Instant,
    tag: u8,
    len: usize,
}

impl Drop for SlowApply {
    fn drop(&mut self) {
        let held = self.at.elapsed();
        if held >= ENGINE_HOLD_WARN {
            tracing::warn!(
                target: "haven_ffi::engine_lock",
                "slow receive apply: tag 0x{:02x}, {} bytes, {} ms under the engine lock",
                self.tag,
                self.len,
                held.as_millis()
            );
        }
    }
}

/// What [`HavenSocial::epoch_sync_bundle_paged`] takes from under the engine lock: every piece of
/// state its bundle needs, with the signing/sealing still to do.
struct BundlePlan {
    roster: Option<OwnRosterPlan>,
    /// The (cached, or freshly sealed and cached) key commit — `None` when the tree is live.
    commit: Option<Vec<u8>>,
    shadow_wires: Vec<Vec<u8>>,
    /// (winning genesis hash, my device seed) when I attest a join ack.
    join: Option<([u8; 32], [u8; 32])>,
    admin_wires: Vec<Vec<u8>>,
    upgrade_wires: Vec<Vec<u8>>,
    /// The page's events, cloned — empty for a head-only bundle.
    events: Vec<Event>,
    epoch: u64,
    key: [u8; 32],
    compact: bool,
    signer_seed: [u8; 32],
}

impl HavenSocial {
    /// `epoch_sync_bundle_inner`, also reporting the page it chose: (bundle, oldest `created_at` on
    /// it, event count, the media-list entries its events carry). Zero/empty for head-only bundles
    /// and empty pages.
    pub(crate) fn epoch_sync_bundle_paged(
        &self, circle_id: &str, mine_only: bool, limit: u32, head_only: bool, before_ms: u64,
    ) -> (Vec<Vec<u8>>, u64, u32, Vec<String>) {
        self.epoch_sync_bundle_for(circle_id, mine_only, limit, head_only, before_ms, false)
    }

    /// `include_held`: the bundle is for my own devices only (see `set_held_events`).
    fn epoch_sync_bundle_for(
        &self, circle_id: &str, mine_only: bool, limit: u32, head_only: bool, before_ms: u64, include_held: bool,
    ) -> (Vec<Vec<u8>>, u64, u32, Vec<String>) {
        // TWO PHASES. Everything that reads or mutates engine state (the sender-retention purge,
        // keying/rotation, the tree bookkeeping, the cached key commit, the page pick) runs under
        // the lock; every SIGNATURE — the per-event seals (a deterministic AEAD + a hybrid Ed25519 +
        // ML-DSA signature each, i.e. nearly all of the cost), the roster's capability trailer and
        // the join ack — runs on a snapshot with the lock RELEASED, the shape `feed` uses.
        // Measured at 2,000 events: 555 ms, 100% of it under the one lock every other engine call
        // needs (21 s on a loaded desktop — a call ring timed out waiting behind a history
        // backfill). Each of those is a pure function of its inputs, so the bytes are identical to
        // producing them under the lock (`bundle_reference` pins that).
        let plan = {
            let mut st = self.state.lock().unwrap();
            let me_hex = hex(&st.me().node_id_bytes());
            let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return (vec![], 0, 0, vec![]) };
            // SENDER-expired content must never ride another bundle: a lapsed `retention_secs` is the
            // author's promise to the whole circle, so it purges here even if the app never calls
            // `purge_expired`. Viewer/circle retention is deliberately NOT applied — this path has no
            // viewer input, and a display preference must not destroy data it never promised to
            // delete. Wall clock is how `rotate_if_stale` keys its window too; the core has no
            // injected clock on this path.
            //
            // 48h RE-SEAL GRACE: the purge is evaluated against (now − 48h), NOT now. This path runs
            // on every epoch-head export — i.e. on the author's very next post and every launch — so
            // an exact-deadline purge deleted a 24h STORY from the author's engine the moment its
            // window lapsed, before the daily full-history backfill could ever re-deliver it to a
            // receiver that stalled (commit lag, offline). Display still hides expired content at the
            // exact deadline everywhere (`build_feed` is_expired + the app-driven purge_expired), so
            // the promise the viewer sees is unchanged — the grace only keeps the bytes exportable
            // long enough for late receivers to reconcile history.
            let grace_ms: u64 = 48 * 60 * 60 * 1000;
            purge_expired_from_circle(
                &mut st.circles[idx], None, None,
                now_secs().saturating_mul(1000).saturating_sub(grace_ms),
            );
            // TreeKEM tree wires (genesis commit + Welcomes for the creator; cached Remove commits) go on
            // the bundle regardless of the keying decision — a receiver needs them to build the tree AND
            // (M3) to derive the content epoch. Built BEFORE the flip decision so the tree exists when we
            // compute it. Plus my join ack (§7.2) and a re-broadcast of the verified admin grants (§4.3).
            // A FULL bundle (mine-only, unlimited, not head-only) is the one place a rotation is safe —
            // it re-seals my whole history under the new epoch in the same batch. Both the legacy
            // `rotate_if_stale` and the M5 PCS leaf-Update cadence gate on exactly this predicate.
            let full_bundle = !head_only && mine_only && limit == 0;
            let shadow_wires = shadow_emit_bundle(&mut st, idx, full_bundle);
            let join = keying_emit_join_plan(&mut st, idx);
            let mut admin_wires: Vec<Vec<u8>> =
                st.circles[idx].admin_grants.iter().map(|g| tagged(TAG_ADMIN_GRANT, g)).collect();
            // Every position on web devices I hold for this circle rides the same lane, after the
            // grants (a receiver needs the admin set before it can weigh an admin's word). A circle
            // nobody has spoken for adds nothing here, so its bundle is byte-identical to before.
            admin_wires.extend(st.circles[idx].web_policies.iter().map(|p| tagged(TAG_WEB_POLICY, p)));
            // Upgrade offers ride the legacy circle's lane so its members see them. Only re-broadcast the
            // ones I authored: relaying someone else's would lend it my circulation, and an offer is a
            // claim to be judged, not a fact to spread.
            let my_acct = st.me().node_id_bytes();
            let upgrade_wires: Vec<Vec<u8>> = st.circles[idx]
                .upgrade_offers
                .iter()
                .filter(|w| CircleUpgrade::from_bytes(w).map(|u| u.creator == my_acct).unwrap_or(false))
                .map(|u| tagged(TAG_CIRCLE_UPGRADE, u))
                .collect();
            // THE KEYING FLIP / PARK DECISION (§4.5/§7.3), recomputed every bundle from verified state.
            // `Some(content_epoch)` ⇒ the circle is flipped: content seals under the tree-derived key and
            // the legacy KeyCommit STOPS. `None` ⇒ shadow or parked ⇒ legacy KeyCommit + sender-keys epoch.
            // (A live epoch whose key is somehow not held is treated as not live: the sender-keys
            // lane below always has a key, where an `expect` here would panic under the engine lock.)
            let mls_live = mls_refresh_keying(&mut st, idx).filter(|e| st.circles[idx].my_epoch_keys.contains_key(e));
            // PERIODIC forward-secrecy rotation (audit C2) — the trigger for `rotate_if_stale`. This is the
            // only safe place for it: a full bundle (`sync_envelopes` on the P2P path, `export_my_envelopes`
            // on the relay backfill) emits the new key commit AND re-seals my entire history under it in the
            // same batch, so no peer is ever left with an event whose key it can't obtain. Both are reached
            // by every client on a schedule, so no platform timer is needed and no client can forget to
            // rotate. head-only/limited bundles must NOT rotate — they'd publish an epoch without the
            // re-seal and strand relay-only readers until the next backfill. When the tree is LIVE, legacy
            // rotation is gated OFF (the tree drives the epoch); content keys come from `mls_live` instead.
            let (epoch, key) = match mls_live {
                Some(content_epoch) => {
                    let Some(key) = st.circles[idx].my_epoch_keys.get(&content_epoch).copied() else {
                        return (vec![], 0, 0, vec![]);
                    };
                    (content_epoch, key)
                }
                None => {
                    if full_bundle {
                        st.circles[idx].rotate_if_stale();
                    } else {
                        st.circles[idx].ensure_epoch();
                    }
                    st.circles[idx].ensure_lane_key();
                    let e = st.circles[idx].my_epoch;
                    let Some(k) = st.circles[idx].current_key() else { return (vec![], 0, 0, vec![]) };
                    (e, k)
                }
            };
            let secret = st.circles[idx].my_circle_secret;
            let mut accounts = vec![st.me().clone()];
            accounts.extend(st.circles[idx].members.iter().cloned());
            // Expand each account member to its AUTHORIZED devices (mine + each contact's), so the circle's
            // key commit seals to every trusted device and NEVER a revoked one. Members whose device roster
            // we haven't learned fall back to their account key — pre-multidevice peers keep working.
            // Seed-drop S5 GATE: when retirement is ON *and* every member is affirmatively capable, the bare
            // per-member account key is dropped (seal to device bundles only), cutting off a revoked device
            // even from a seed-holding member. Default (retire=false) is byte-identical to the ungated call.
            let members = recipients_with_devices_gated_where(
                &accounts,
                &st.device_lists,
                &st.seed_drop_capable,
                st.retire_account_key,
                // A web device gets this circle's key only where the circle allows web devices.
                circle_allows_web(&st, idx),
            );
            // Seed-drop S3: author the commit + events under this DEVICE's key (`signer_of`) — BUT only once the
            // whole circle is affirmatively seed-drop-capable. This is the backwards-compat gate: a device-signed
            // envelope's sender is the device, which a pre-S1 peer can't chain to the account, so it would be
            // unreadable there (SEED-DROP-DESIGN §8/§4.2). Until every member advertises the S1 verifier (and we
            // hold their rosters), keep signing as the ACCOUNT — a fully-capable circle has no such peer. The S5
            // retirement gate above is a further, separately-flipped step on top of this. Seedless devices (no
            // account seed) can only reach this once their circle is capable, which is exactly the S4 precondition.
            // A bundle carrying OTHERS' events (history for my own devices) is signed as the ACCOUNT
            // wherever I hold its key. A device's signature binds every event inside to its own
            // account, so the receiver dropped everything a friend wrote: a linked browser showed
            // conversations with one side. Only my account's own signature may carry another
            // author, and only a device holding the account key can make it: a linked browser
            // must stay unable to put words in a friend's mouth on my other devices.
            let forwards_others = !mine_only && st.me_secret.is_some();
            let author_under_device = !forwards_others
                && st.device.is_some()
                && circle_fully_seed_drop_capable(&accounts, &st.device_lists, &st.seed_drop_capable);
            // Share my OWN device roster so peers seal their content to all my devices (and never a revoked
            // one). Idempotent: a same-version roster is ignored on the receiver, so this can't rotation-storm.
            // A3: a primary re-signs its wire; a seedless device emits the primary-signed wire it holds VERBATIM
            // (trailer intact) — it cannot re-mint it. (Signed below, with the lock released.)
            let roster = st.own_roster_plan();
            let mut commit: Option<Vec<u8>> = None;
            // Key commit: the hybrid KEM is random, so a re-seal for the SAME context yields new bytes
            // and the content-addressed mailbox would accumulate a copy per backfill. Reuse the cached
            // sealed commit while (epoch, key, secret, recipient devices) are unchanged.
            let commit_ctx: [u8; 32] = {
                let mut h = blake3::Hasher::new();
                h.update(b"haven-commit-ctx-v1");
                h.update(&epoch.to_le_bytes());
                h.update(&key);
                h.update(&secret);
                // The signer is part of the context: adopting a device key changes who signs the commit, so a
                // cached account-signed commit must not be reused after `use_device_identity`.
                h.update(&signer_of(&st, author_under_device).public().node_id_bytes());
                let mut ids: Vec<[u8; 32]> = members.iter().map(|m| m.node_id_bytes()).collect();
                ids.sort_unstable();
                for id in &ids {
                    h.update(id);
                }
                *h.finalize().as_bytes()
            };
            // §4.5: when the tree is LIVE the KeyCommit STOPS — the commit IS the key distribution, and
            // content keys come from the tree. When shadow/parked, emit the KeyCommit exactly as today.
            if mls_live.is_none() {
                match &st.circles[idx].cached_commit {
                    Some((ctx, bytes)) if *ctx == commit_ctx => commit = Some(bytes.clone()),
                    _ => {
                        if let Ok(sealed) = seal_key_commit(signer_of(&st, author_under_device), &members, circle_id, epoch, &key, &secret) {
                            let bytes = tagged(TAG_KEY_COMMIT, &sealed.to_bytes());
                            st.circles[idx].cached_commit = Some((commit_ctx, bytes.clone()));
                            commit = Some(bytes);
                        }
                    }
                }
            }
            let compact = circle_is_compact_wire_capable(&st, idx);
            // `Identity` is not `Clone` (it holds the secret keys); its seed rebuilds it exactly —
            // `from_seed` is the only way one is ever constructed.
            let signer_seed = signer_of(&st, author_under_device).secret_seed();
            // A head-only bundle is roster + current key commit (or the tree) — no event re-seals.
            let events: Vec<Event> = if head_only {
                Vec::new()
            } else {
                let mut picked: Vec<&Event> = st.circles[idx]
                    .events
                    .iter()
                    .filter(|e| !mine_only || e.author == me_hex)
                    .filter(|e| include_held || !st.held_events.contains(&e.id))
                    // The paging cursor. Strictly older, so a receiver can pass the created_at of the
                    // oldest post it holds and never be handed that same post back forever.
                    .filter(|e| before_ms == 0 || e.created_at < before_ms)
                    .collect();
                if limit > 0 {
                    // "The most recent N" by TIME, not by position: the events vector is in arrival order
                    // (imports and catch-up append), so a positional tail could skip older-but-late events
                    // forever once the cursor moved past them. And the cut is extended over a timestamp tie:
                    // the next page is strictly older than this page's oldest, so splitting a tie would drop
                    // its other half for good.
                    picked.sort_by_key(|e| e.created_at);
                    let n = limit as usize;
                    if picked.len() > n {
                        let cut = picked[picked.len() - n].created_at;
                        let start = picked.partition_point(|e| e.created_at < cut);
                        picked = picked.split_off(start);
                    }
                }
                picked.into_iter().cloned().collect()
            };
            BundlePlan {
                roster, commit, shadow_wires, join, admin_wires, upgrade_wires, events, epoch, key, compact, signer_seed,
            }
        };
        // ── Lock released: nothing below touches engine state. ──
        Self::finish_bundle(circle_id, plan)
    }

    /// Phase two of [`Self::epoch_sync_bundle_paged`], run with the engine lock RELEASED: every
    /// signature and seal, then assembly in the wire order receivers have always seen — roster, key
    /// commit, events, then the tree wires + join ack + admin grants + upgrade offers.
    fn finish_bundle(circle_id: &str, p: BundlePlan) -> (Vec<Vec<u8>>, u64, u32, Vec<String>) {
        let BundlePlan { roster, commit, shadow_wires, join, admin_wires, upgrade_wires, events, epoch, key, compact, signer_seed } = p;
        let mut out: Vec<Vec<u8>> =
            Vec::with_capacity(2 + events.len() + shadow_wires.len() + 1 + admin_wires.len() + upgrade_wires.len());
        out.extend(roster.map(OwnRosterPlan::finish));
        out.extend(commit);
        let oldest = events.iter().map(|e| e.created_at).min().unwrap_or(0);
        let count = events.len() as u32;
        let mut media: Vec<String> = Vec::new();
        {
            for e in &events {
                let list = match &e.kind {
                    EventKind::Post { media, .. } | EventKind::Comment { media, .. } | EventKind::Edit { media, .. } => media,
                    _ => continue,
                };
                for m in list {
                    if !media.contains(m) { media.push(m.clone()); }
                }
            }
        }
        if !events.is_empty() {
            let signer = Identity::from_seed(&signer_seed);
            for e in &events {
                if let Ok(env) = seal_event_in_epoch(&signer, circle_id, epoch, &key, e) {
                    out.push(tagged(TAG_EPOCH_EVENT, &env.to_bytes_gated(compact)));
                }
            }
        }
        // Tree wires + join ack + admin grants (built up front). In M2/parked they ride ALONGSIDE the
        // KeyCommit (shadow); when LIVE they ARE the key distribution (§4.5). Additive either way.
        // The tree wires + join ack + admin grants ride EVERY bundle (incl. head-only) so relay-only
        // readers and late joiners converge on the tree and the §7.2 gate; strictly additive.
        out.extend(shadow_wires);
        out.extend(join.map(|(gh, seed)| keying_join_wire(&gh, &seed)));
        out.extend(admin_wires);
        out.extend(upgrade_wires);
        (out, oldest, count, media)
    }

    /// The ACCOUNT signing secret, for the in-process uses that must assert the account key itself.
    /// Today that is exactly one caller: signing the public device-discovery record, which is
    /// published under the account id because the account id is the only thing a contact holds.
    ///
    /// NOT exported — the seed must never cross the FFI boundary a second time. `None` on a seedless
    /// device (seed-drop S4), which therefore cannot publish; the primary publishes for the account.
    #[cfg_attr(target_arch = "wasm32", allow(dead_code))] // only the native node publishes discovery
    pub(crate) fn account_secret_bytes(&self) -> Option<[u8; 32]> {
        let st = self.state.lock().unwrap();
        st.me_secret.as_ref().map(|id| id.node_secret_bytes())
    }

    /// MY dialable device ids for the public discovery record — this device first (it is the one
    /// definitely running), then the rest of my authorized roster. Excludes the account id: an
    /// account key is an identity, never a transport address, so publishing it as a dial target
    /// would only buy contacts a connect timeout.
    #[cfg_attr(target_arch = "wasm32", allow(dead_code))] // only the native node publishes discovery
    pub(crate) fn discovery_device_ids(&self) -> Vec<String> {
        let acct = self.my_node_hex().to_lowercase();
        let mut out = vec![self.my_device_node_hex()];
        for d in self.device_node_ids_for(acct.clone()) {
            let l = d.to_lowercase();
            if l != acct && !out.iter().any(|o| o.to_lowercase() == l) {
                out.push(d);
            }
        }
        out
    }

    /// `receive`. Test builds also reach it with `off_lock = false` — the reference the lock-released
    /// path is checked against (`receive_matches_the_in_place_reference`).
    fn receive_impl(&self, circle_id: String, envelope: Vec<u8>, off_lock: bool) -> Result<bool, HavenError> {
        self.receive_impl_opts(circle_id, envelope, off_lock, false)
    }

    /// `receive_impl`, optionally WITHOUT the session outer-hash re-delivery filter. The relay
    /// history resync (`history_resync`) needs every envelope it hands in to be judged on its merits
    /// — "applied / already held / parked / unreadable" — and the filter answers a bare `false` for
    /// any bytes seen earlier this session, including an event that parked and was later EVICTED
    /// from the 512-slot pending buffer (which the filter would then hide forever).
    pub(crate) fn receive_impl_opts(
        &self, circle_id: String, envelope: Vec<u8>, off_lock: bool, bypass_dedupe: bool,
    ) -> Result<bool, HavenError> {
        if envelope.is_empty() {
            return Ok(false);
        }
        // Identical bytes can't change state (sealing is deterministic; the engine's own dedupe
        // returns false for them) — but proving that costs a full unseal under the engine lock,
        // and peers re-blast entire histories (key commit + epoch events) every few minutes.
        // Reject those re-deliveries by outer hash BEFORE the engine lock, so a history blast
        // costs N hash lookups, not N unseals. ONLY these two tags dedupe: an epoch event that
        // can't open yet parks in the DURABLE pending buffer (persisted; drains when its key
        // arrives) and a key commit re-applies as a convergent no-op — so skipping a re-delivery
        // loses nothing. Every other tag (MLS commit/welcome/join, rosters, legacy JSON) may
        // legitimately park with NO durable buffer and complete via re-delivery once its
        // prerequisites land — those keep paying the unseal, and they're rare control traffic.
        // An envelope for an UNKNOWN circle is never recorded, so the same bytes still apply
        // once the circle exists.
        let dedupe = matches!(envelope[0], TAG_KEY_COMMIT | TAG_EPOCH_EVENT);
        let outer = *blake3::hash(&envelope).as_bytes();
        if dedupe && !bypass_dedupe {
            let seen = self.seen_envelopes.lock().unwrap();
            if seen.get(&circle_id).is_some_and(|s| s.contains(&outer)) {
                return Ok(false);
            }
        }
        // A device roster's signature checks (ML-DSA over the list + every credential) run here,
        // BEFORE the engine lock, for the same reason `ingest_roster_wire_status` does it: they are
        // the cost of the envelope, and holding the lock across them parks every other reader.
        let pre_verified = if envelope[0] == TAG_DEVICE_ROSTER {
            pre_verify_roster_wire(&envelope[1..])
        } else {
            None
        };
        // Crypto off the engine lock (see `RecvCtx`): this envelope's own open runs on a snapshot of its
        // inputs BEFORE the apply, and any drain the apply triggers defers its opens to AFTER it.
        // (`off_lock = false` is the test-only reference: the same apply with every open in place.)
        let _ctx = off_lock.then(RecvCtxScope::install);
        // An epoch event is decoded here, once (a decode failure is left for the apply to report).
        let pre_parsed =
            if envelope[0] == TAG_EPOCH_EVENT { ParsedEpoch::parse_with_digest(&envelope[1..], outer).ok() } else { None };
        if off_lock {
            self.preopen_primary(&circle_id, &envelope, pre_parsed.as_ref());
        }
        let Some(mut result) = self.receive_locked(&circle_id, &envelope, pre_verified, pre_parsed) else {
            return Ok(false);
        };
        let drained_later = off_lock && self.finish_deferred_opens();
        // A roster reports "anything newly ingested" (`stored || drained`); what its drain deferred and
        // the replay then ingested counts exactly as it would have in place.
        if envelope[0] == TAG_DEVICE_ROSTER && drained_later && matches!(result, Ok(false)) {
            result = Ok(true);
        }
        // Record ONLY outcomes that are durable. `result.is_ok()` was too broad: a KEY COMMIT
        // rejected at the sender-authorization gate (:3627 — we cannot yet name the committer,
        // because their roster or circle membership has not landed) returns Ok(false) WITHOUT
        // applying and WITHOUT parking anywhere. Caching that hash meant the peer's byte-identical
        // re-emit (`cached_commit`) short-circuited here forever, so the commit could never be
        // re-attempted once the missing prerequisite DID arrive — every later retry was free and
        // useless. Measured: 126 retries doing zero authorization work, and a mid-run membership
        // repair that could not take effect until the process was relaunched (seen_envelopes is
        // in-memory). That is what made this failure look permanent and un-selfhealing.
        //
        // An EPOCH EVENT answering Ok(false) is different: it parked in the DURABLE pending buffer
        // (or was a duplicate), so it genuinely never needs the bytes again.
        let durable = match (&result, envelope[0]) {
            (Ok(true), _) => true,                    // applied
            (Ok(false), TAG_EPOCH_EVENT) => true,     // parked durably / duplicate
            _ => false,                               // rejected commit — must stay re-processable
        };
        if dedupe && durable {
            let mut seen = self.seen_envelopes.lock().unwrap();
            let set = seen.entry(circle_id).or_default();
            // Growth guard only — clearing merely re-prices those envelopes at one unseal each.
            if set.len() >= 65_536 {
                set.clear();
            }
            set.insert(outer);
        }
        result
    }

    /// Phase 1 of `receive`: snapshot the inputs of this envelope's own open under a short hold and run
    /// it with the lock released, so the apply only looks the answer up.
    fn preopen_primary(&self, circle_id: &str, envelope: &[u8], parsed: Option<&ParsedEpoch>) {
        let tag = envelope[0];
        let wire = match (tag, parsed) {
            (TAG_EPOCH_EVENT, Some(p)) => PrimaryWire::Event(p),
            (TAG_KEY_COMMIT | TAG_MLS_WELCOME, _) => match SealedEnvelope::from_bytes(&envelope[1..]) {
                Ok(env) => PrimaryWire::Sealed(env, *blake3::hash(&envelope[1..]).as_bytes()),
                Err(_) => return,
            },
            _ => return,
        };
        let plan = {
            let st = self.state.lock().unwrap();
            let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else { return };
            plan_primary_open(&st, idx, tag, wire)
        };
        if let Some(job) = plan {
            job.run();
        }
    }

    /// Phase 3 of `receive` (and `import_state`): run the opens the apply's drains deferred with the
    /// lock released, then re-drain the circles they came from — memo hits now. Loops while a re-drain
    /// defers more (a replayed commit unlocks more events); the final round opens in place so a
    /// pathological churn still terminates. Returns whether the re-drains ingested any event.
    fn finish_deferred_opens(&self) -> bool {
        const ROUNDS: usize = 8;
        let mut grew = false;
        for round in 0..ROUNDS {
            let Some((events, commits, circles, commit_circles)) = with_recv_ctx(|c| {
                c.deferred_bodies.clear();
                (
                    std::mem::take(&mut c.event_jobs),
                    std::mem::take(&mut c.commit_jobs),
                    std::mem::take(&mut c.deferred_circles),
                    std::mem::take(&mut c.deferred_commit_circles),
                )
            }) else {
                return grew;
            };
            if circles.is_empty() {
                return grew;
            }
            for job in commits {
                job.run();
            }
            for job in events {
                job.run();
            }
            if round + 1 == ROUNDS {
                with_recv_ctx(|c| c.defer = false);
            }
            let mut st = self.state.lock().unwrap();
            let before: usize = st.circles.iter().map(|c| c.events.len()).sum();
            for idx in 0..st.circles.len() {
                if !circles.contains(&st.circles[idx].id) {
                    continue;
                }
                // Same order as `drain_all_pending`: parked commits first (a replayed key unlocks
                // events), then the event buffer.
                if commit_circles.contains(&st.circles[idx].id) {
                    drain_pending_commits(&mut st, idx);
                }
                drain_pending(&mut st, idx);
            }
            let after: usize = st.circles.iter().map(|c| c.events.len()).sum();
            grew |= after > before;
        }
        grew
    }

    /// The dispatch half of `receive`, under the engine lock. `None` means the circle doesn't
    /// exist (yet) — the caller must NOT record the envelope as seen in that case.
    /// `pre_verified` is the decoded + signature-checked form of a `TAG_DEVICE_ROSTER` envelope,
    /// computed by the caller with no lock held (`None` for every other tag, or a roster that did
    /// not even decode).
    fn receive_locked(
        &self,
        circle_id: &str,
        envelope: &[u8],
        pre_verified: Option<PreVerifiedRoster>,
        pre_parsed: Option<ParsedEpoch>,
    ) -> Option<Result<bool, HavenError>> {
        let mut st = self.state.lock().unwrap();
        // Declared after the guard, so it drops first: times the hold, not the wait for the lock.
        let _slow = SlowApply { at: clock::Instant::now(), tag: envelope[0], len: envelope.len() };
        let idx = st.circles.iter().position(|c| c.id == circle_id)?;
        // A WEB device takes no keys for a circle that has not allowed web devices — even when a
        // sender offers them (an app that predates the rule seals to every device in the roster).
        // Only the envelopes that carry key material are held back; the control lane (rosters,
        // grants, the policy itself) still has to arrive, or this device could never learn that
        // the answer changed.
        //
        // HELD, not dropped. A circle's yes and the key that follows it travel in the same bundle
        // — the key first — and separately through the mailbox in no order at all. Dropping a key
        // that arrived a moment before the yes lost it for good (its mailbox entry is already
        // marked seen): the browser knew it was allowed and never read a thing. So the sealed
        // bytes wait, unopened, in the same buffers that hold a key whose sender is not known yet,
        // and are replayed when the circle's answer changes (`receive_web_policy`). A key commit
        // is held inside `receive_key_commit`, which the replay also goes through.
        if web_keys_held(&st, idx) {
            match envelope[0] {
                TAG_MLS_WELCOME | TAG_MLS2_WELCOME => {
                    park_pending_tree(&mut st.circles[idx], envelope);
                    return Some(Ok(false));
                }
                b'{' => return Some(Ok(false)), // legacy per-recipient seal: nothing re-sends it
                _ => {}
            }
        }
        Some(match envelope[0] {
            TAG_KEY_COMMIT => receive_key_commit(&mut st, idx, &envelope[1..]),
            TAG_EPOCH_EVENT => receive_epoch_event(&mut st, idx, &envelope[1..], pre_parsed),
            // TreeKEM tree tags. In M2 shadow (keying switch OFF) these never touch content. In M3
            // (switch ON, fully-joined) a commit/welcome/join can change which tree epoch keys the
            // content, so after ingesting one we recompute the flip (`mls_refresh_keying`) and drain
            // the pending buffer — a Remove that advances the epoch, or a Welcome/join that completes
            // the all-joined gate, then unlocks content immediately. Still returns the handler's value
            // (no direct content change from the wire itself); a non-capable circle ignores them.
            TAG_MLS_COMMIT => {
                TREE_RETRYABLE.with(|f| f.set(false));
                let r = receive_mls_commit(&mut st, idx, &envelope[1..]);
                match r {
                    // Applied: this may be the envelope the buffer was waiting on.
                    Ok(true) => drain_pending_tree(&mut st, idx),
                    // Park ONLY the retryable outcomes (orphan / roster lag). Terminal falses —
                    // someone else's welcome, an unauthorized commit, a store-that-reports-false —
                    // poisoned the buffer with permanent residents when parked indiscriminately.
                    _ => {
                        if TREE_RETRYABLE.with(|f| f.get()) {
                            park_pending_tree(&mut st.circles[idx], envelope);
                        }
                    }
                }
                mls_refresh_keying(&mut st, idx);
                drain_pending(&mut st, idx);
                r
            }
            TAG_MLS_WELCOME => {
                TREE_RETRYABLE.with(|f| f.set(false));
                let r = receive_mls_welcome(&mut st, idx, &envelope[1..]);
                match r {
                    // Applied: this may be the envelope the buffer was waiting on.
                    Ok(true) => drain_pending_tree(&mut st, idx),
                    // Park ONLY the retryable outcomes (orphan / roster lag). Terminal falses —
                    // someone else's welcome, an unauthorized commit, a store-that-reports-false —
                    // poisoned the buffer with permanent residents when parked indiscriminately.
                    _ => {
                        if TREE_RETRYABLE.with(|f| f.get()) {
                            park_pending_tree(&mut st.circles[idx], envelope);
                        }
                    }
                }
                mls_refresh_keying(&mut st, idx);
                drain_pending(&mut st, idx);
                r
            }
            TAG_MLS_JOIN => {
                TREE_RETRYABLE.with(|f| f.set(false));
                let r = receive_mls_join(&mut st, idx, &envelope[1..]);
                match r {
                    // Applied: this may be the envelope the buffer was waiting on.
                    Ok(true) => drain_pending_tree(&mut st, idx),
                    // Park ONLY the retryable outcomes (orphan / roster lag). Terminal falses —
                    // someone else's welcome, an unauthorized commit, a store-that-reports-false —
                    // poisoned the buffer with permanent residents when parked indiscriminately.
                    _ => {
                        if TREE_RETRYABLE.with(|f| f.get()) {
                            park_pending_tree(&mut st.circles[idx], envelope);
                        }
                    }
                }
                mls_refresh_keying(&mut st, idx);
                drain_pending(&mut st, idx);
                r
            }
            // Version 2 of the tree (`keying_v2.rs`): the same shape as the three arms above. A v2
            // wire never changes content by itself, so the answer is always `Ok(false)`.
            tag @ (TAG_MLS2_KEYPACKAGE | TAG_MLS2_COMMIT | TAG_MLS2_WELCOME | TAG_MLS2_JOIN) => {
                TREE_RETRYABLE.with(|f| f.set(false));
                if keying_v2::receive(&mut st, idx, tag, &envelope[1..]) {
                    // It stored something: a parked wire (an orphan commit, a Welcome waiting for
                    // its commit) may fit now.
                    drain_pending_tree(&mut st, idx);
                } else if TREE_RETRYABLE.with(|f| f.get()) {
                    park_pending_tree(&mut st.circles[idx], envelope);
                }
                mls_refresh_keying(&mut st, idx);
                drain_pending(&mut st, idx);
                Ok(false)
            }
            TAG_ADMIN_GRANT => receive_admin_grant(&mut st, idx, &envelope[1..]),
            TAG_WEB_POLICY => receive_web_policy(&mut st, idx, &envelope[1..]),
            TAG_CIRCLE_UPGRADE => receive_circle_upgrade(&mut st, idx, &envelope[1..]),
            // Unbundled proposals (§4.2 roster path) are reserved for M4; a stray one is inert.
            TAG_MLS_PROPOSAL => Ok(false),
            TAG_DEVICE_ROSTER => {
                // Account-level (not circle-specific) — verified against the carried account bundle
                // by the caller (`pre_verified`, no lock held); store and rotate affected epochs
                // here. Forged/stale rosters are refused: a failed signature arrives as
                // `verified: None`, a rollback is caught by the version check in the store.
                match pre_verified {
                    Some(pre) => {
                        let stored = match pre.verified {
                            Some(verified) => store_verified_roster(&mut st, &pre.account, verified).known(),
                            None => false,
                        };
                        note_roster_capability(&mut st, &pre.account, &pre.trailer); // S0: learn capability (absence-safe)
                        note_seedless_own_roster_wire(&mut st, &pre.account, envelope); // A3: verbatim primary wire
                        // A newly-learned roster may make a previously "unknown sender" event openable —
                        // drain the durable buffer so multi-device roster lag no longer loses posts.
                        let drained = drain_all_pending(&mut st);
                        for i in 0..st.circles.len() {
                            drain_pending_tree(&mut st, i);
                        }
                        Ok(stored || drained)
                    }
                    None => Ok(false),
                }
            }
            _ => receive_legacy(&mut st, idx, envelope), // untagged JSON `{…}` = legacy envelope
        })
    }

    /// The locked half of `import_state` (the blob already decoded). `again`: parts an earlier build could
    /// not read and this one can. Returns how many parts are still unread.
    fn import_state_locked(
        &self,
        current: Option<ParsedState>,
        again: Vec<ParsedState>,
        still: Vec<UnreadState>,
        legacy: Option<LegacyPersistState>,
    ) -> u32 {
        let mut st = self.state.lock().unwrap();
        if let Some(state) = current {
            Self::apply_state(&mut st, state);
        }
        for (mut ps, parked) in again {
            for pc in &mut ps.circles {
                // Whoever was removed since stays removed, with what they wrote.
                if let Some(c) = st.circles.iter().find(|c| c.id == pc.id) {
                    let gone: HashSet<String> = c.removed_members.iter().map(|m| hex(&m.node_id_bytes())).collect();
                    pc.events.retain(|e| !gone.contains(&e.author));
                }
            }
            Self::apply_state(&mut st, (ps, parked));
        }
        for u in still {
            if !st.unread.contains(&u) {
                st.unread.push(u);
            }
        }
        if let Some(old) = legacy {
            Self::merge_circle(&mut st, PersistCircle {
                id: DEFAULT_CIRCLE.to_string(),
                name: "My Circle".to_string(),
                members: old.contacts,
                removed_members: vec![],
                events: old.events,
                my_epoch: 0,
                my_epoch_keys: vec![],
                peer_epoch_keys: vec![],
                my_epoch_keys_alt: vec![],
                peer_epoch_keys_alt: vec![],
                my_circle_secret: [0u8; 32],
                peer_circle_secrets: vec![],
                rotated_at: 0,
                cached_commit: None,
                pending_epoch: vec![],
                pending_tree: vec![],
                pending_commit: vec![],
                creator: None,
                creator_pinned: false,
                admin_grants: vec![],
                web_policies: vec![],
                upgrade_offers: vec![],
                followed_upgrade: None,
            }, vec![]);
        }
        st.unread.len() as u32
    }

    fn apply_state(st: &mut NetState, (ps, parked): ParsedState) {
        for (pc, parked) in ps.circles.into_iter().zip(parked) {
            Self::merge_circle(st, pc, parked);
        }
        // Restore device rosters AFTER circles (no epoch rotation — the restored epochs already
        // reflect them; re-verified against the carried account bundle, higher-version-wins).
        for (acct, list, creds) in ps.device_rosters {
            restore_roster(st, &acct, &list, &creds);
        }
        for (acct, list, _) in ps.roster_ties {
            restore_roster_tie(st, &acct, &list);
        }
        // The circles' TreeKEM state — BEFORE anything can build a genesis on an empty tree.
        for sh in ps.shadow_trees {
            if st.circles.iter().any(|c| c.id == sh.circle) {
                sh.restore(st, false);
            }
        }
        for sh in ps.shadow_trees_v2 {
            if st.circles.iter().any(|c| c.id == sh.circle) {
                sh.restore(st, true);
            }
        }
        // A3/D8: restore the seedless verbatim roster wire + cached profile card (additive — never
        // clobber one we already hold this session with a `None` from an older-format state file).
        if let Some(wire) = ps.seedless_roster_wire {
            st.seedless_roster_wire = Some(wire);
        }
        if let Some(card) = ps.cached_profile {
            st.cached_profile = Some(card);
        }
        for rec in ps.item_keys.unwrap_or_default().chunks_exact(64) {
            if st.item_keys.len() >= MAX_ITEM_KEYS {
                break;
            }
            let (id, key) = rec.split_at(32);
            st.item_keys.insert(id.try_into().expect("32"), key.try_into().expect("32"));
        }
        // A restored buffer may already be openable with the keys/rosters we just loaded.
        drain_all_pending(st);
    }

    /// `parked` is `pc.pending_epoch`, already decoded (the caller took it out of `pc`).
    fn merge_circle(st: &mut NetState, pc: PersistCircle, parked: Vec<ParkedEpoch>) {
        let idx = match st.circles.iter().position(|c| c.id == pc.id) {
            Some(i) => i,
            None => {
                st.circles.push(Circle::bare(pc.id.clone(), pc.name.clone()));
                st.circles.len() - 1
            }
        };
        // Union the removal tombstones FIRST (grow-only across devices), so the member union below
        // can never re-admit someone a peer device removed.
        for mb in &pc.removed_members {
            if let Ok(id) = HavenId::from_bytes(mb) {
                if !st.circles[idx].removed_members.iter().any(|m| m.node_id_bytes() == id.node_id_bytes()) {
                    st.circles[idx].removed_members.push(id);
                }
            }
        }
        for mb in pc.members {
            if let Ok(id) = HavenId::from_bytes(&mb) {
                let removed = st.circles[idx].removed_members.iter().any(|m| m.node_id_bytes() == id.node_id_bytes());
                let present = st.circles[idx].members.iter().any(|m| m.node_id_bytes() == id.node_id_bytes());
                if !removed && !present {
                    st.circles[idx].members.push(id);
                }
            }
        }
        // Belt-and-suspenders: drop any current member that the merged tombstone set now covers (a
        // removal that arrived after they were already present locally).
        let removed_ids: HashSet<[u8; 32]> =
            st.circles[idx].removed_members.iter().map(|m| m.node_id_bytes()).collect();
        st.circles[idx].members.retain(|m| !removed_ids.contains(&m.node_id_bytes()));
        // Stored state is the account's own (and every ref in it already passed ingest, or was
        // authored here): it is restored verbatim, never pruned. The media stores validate refs
        // before building a path, which is where a malformed one could matter.
        for e in pc.events {
            if !st.circles[idx].seen.contains(&e.id) {
                st.circles[idx].seen.insert(e.id.clone());
                st.circles[idx].events.push(e);
            }
        }
        // Union epoch keys + keep the highest epoch (multi-device sync / reload must not lose any key
        // or we'd be unable to open content sealed under an epoch another device advanced to).
        // Slots CONVERGE (larger key wins, loser kept as alt) exactly like live commit ingest — the
        // old first-wins `or_insert` let whichever state imported first pin a loser forever, one of
        // the ways linked devices ended up holding different keys for the same slot.
        for (e, k) in pc.my_epoch_keys {
            let c = &mut st.circles[idx];
            let mut primary = c.my_epoch_keys.get(&e).copied();
            let alts = c.my_epoch_keys_alt.entry(e).or_default();
            converge_epoch_key(&mut primary, alts, k);
            if let Some(w) = primary {
                c.my_epoch_keys.insert(e, w);
            }
        }
        if pc.my_epoch > st.circles[idx].my_epoch {
            st.circles[idx].my_epoch = pc.my_epoch;
        }
        for (a, e, k) in pc.peer_epoch_keys {
            let c = &mut st.circles[idx];
            let slot = (a, e);
            let mut primary = c.peer_epoch_keys.get(&slot).copied();
            let alts = c.peer_epoch_keys_alt.entry(slot.clone()).or_default();
            converge_epoch_key(&mut primary, alts, k);
            if let Some(w) = primary {
                c.peer_epoch_keys.insert(slot, w);
            }
        }
        // Alt (loser) keys ride the state blob too — union them as alts (never displacing a primary).
        for (e, k) in pc.my_epoch_keys_alt {
            let c = &mut st.circles[idx];
            if c.my_epoch_keys.get(&e) == Some(&k) {
                continue; // already the winner here
            }
            let alts = c.my_epoch_keys_alt.entry(e).or_default();
            if !alts.contains(&k) {
                if alts.len() >= ALT_KEYS_PER_SLOT {
                    alts.remove(0);
                }
                alts.push(k);
            }
        }
        for (a, e, k) in pc.peer_epoch_keys_alt {
            let c = &mut st.circles[idx];
            let slot = (a, e);
            if c.peer_epoch_keys.get(&slot) == Some(&k) {
                continue;
            }
            let alts = c.peer_epoch_keys_alt.entry(slot).or_default();
            if !alts.contains(&k) {
                if alts.len() >= ALT_KEYS_PER_SLOT {
                    alts.remove(0);
                }
                alts.push(k);
            }
        }
        if pc.my_circle_secret != [0u8; 32] && st.circles[idx].my_circle_secret == [0u8; 32] {
            st.circles[idx].my_circle_secret = pc.my_circle_secret;
        }
        for (a, s) in pc.peer_circle_secrets {
            st.circles[idx].peer_circle_secrets.entry(a).or_insert(s);
        }
        // Keep the LATEST rotation stamp (multi-device: my other device may have rotated more
        // recently). Taking the max can only delay the next rotation, never skip one.
        if pc.rotated_at > st.circles[idx].rotated_at {
            st.circles[idx].rotated_at = pc.rotated_at;
        }
        // Restore the sealed-commit cache so a daily backfill reuses the same commit bytes across
        // launches (context-hash-gated: a stale one is simply ignored and re-sealed on next export).
        if st.circles[idx].cached_commit.is_none() {
            st.circles[idx].cached_commit = pc.cached_commit;
        }
        // Restore the durable retry buffer (capped + deduped). A drain runs after this whole import
        // (import_state → drain_all_pending) so any key/roster we already hold unlocks it immediately.
        for p in parked {
            // Evict-oldest on overflow (same policy as park_pending) — an import must not
            // silently discard restored entries past the cap and re-wedge a healed buffer.
            park_pending(&mut st.circles[idx], &p.raw, p.parsed);
        }
        for raw in pc.pending_tree {
            park_pending_tree(&mut st.circles[idx], &raw);
        }
        for raw in pc.pending_commit {
            park_pending_commit(&mut st.circles[idx], &raw);
        }
        // A restart is a natural convergence point: the keys/rosters we already hold may open what
        // was parked, and a restored tree buffer may contain the very commit whose loss forked us.
        drain_pending_tree(st, idx);
        // MLS M3 / AUDIT M2 authority: adopt the creator, giving a DEFINITION-pinned creator priority.
        // A signed circle-sync record (or another of my devices) carrying a definition-pinned creator is
        // authoritative — it re-pins even over a creator we only weakly TOFU-learned from a grant, which
        // un-wedges a victim a hostile grant may have raced. Absent a definition, we still learn-once
        // (TOFU carry) so nothing regresses. Admin grants are unioned (re-verified where they are used).
        if pc.creator_pinned && pc.creator.is_some() && !st.circles[idx].creator_pinned {
            st.circles[idx].creator = pc.creator;
            st.circles[idx].creator_pinned = true;
        } else if st.circles[idx].creator.is_none() {
            st.circles[idx].creator = pc.creator;
        }
        for g in pc.admin_grants {
            if !st.circles[idx].admin_grants.iter().any(|e| *e == g) {
                st.circles[idx].admin_grants.push(g);
            }
        }
        // Web-device positions from my other devices / my own saved state: re-verified and merged
        // per signer exactly as one arriving on the lane is (a stale "yes" cannot ride back in over
        // a newer "no").
        for w in pc.web_policies {
            let _ = store_web_policy(st, idx, &w);
        }
        for w in pc.upgrade_offers {
            if !st.circles[idx].upgrade_offers.contains(&w) {
                st.circles[idx].upgrade_offers.push(w);
            }
        }
        if st.circles[idx].followed_upgrade.is_none() {
            st.circles[idx].followed_upgrade = pc.followed_upgrade;
        }
        // §6.3-5: import UNIONS epoch keys, so an OLD exported blob could re-inject keys the pruner
        // already deleted — benign redundancy today, but a regression under the one-way-schedule
        // claim (a resurrected old key widens the exposure window past KEEP_EPOCHS). Re-prune after
        // the union so the retained window stays bounded at 4 regardless of what a stale blob carried.
        st.circles[idx].prune_epoch_keys();
    }

    fn author(&self, circle_id: &str, created_at: u64, kind: EventKind) -> Result<Vec<u8>, HavenError> {
        let mut st = self.state.lock().unwrap();
        let me_pub = st.me().clone();
        let event = Event::new(&me_pub.node_id_bytes(), created_at, kind);
        let Some(idx) = st.circles.iter().position(|c| c.id == circle_id) else {
            return Err(HavenError::Invalid { msg: "unknown circle".into() });
        };
        // B4: the live post/DM path now routes through `signer_of` with the SAME capable-circle gate the
        // sync/backfill bundle already uses (`epoch_sync_bundle_inner`), so author + backfill agree on the
        // signer. `under_device` = a device is adopted AND every member is affirmatively seed-drop-capable;
        // only then is a device-signed envelope chainable back to the account by every peer.
        let mut accounts = vec![me_pub.clone()];
        accounts.extend(st.circles[idx].members.iter().cloned());
        let under_device = st.device.is_some()
            && circle_fully_seed_drop_capable(&accounts, &st.device_lists, &st.seed_drop_capable);
        // A SEEDLESS device holds NO account key — its only signer is the device. In a circle that is not
        // yet fully capable, a device-signed post can't be chained to the account by peers, and there is no
        // account fallback: REFUSE rather than emit content no one can attribute (the gate is an enrollment
        // precondition, §7). A seeded device is unaffected — it always has the account key to fall back to.
        if st.me_secret.is_none() && !under_device {
            return Err(HavenError::Invalid {
                msg: "seedless device cannot author until its circle is fully seed-drop-capable".into(),
            });
        }
        // Seal under the circle's CURRENT epoch key (bootstrapping epoch 0 the first time). The key
        // commit that lets members open it rides `sync_envelopes`/`export_my_envelopes` (no separate
        // transport needed). Removed members lack the current epoch key → can't open this.
        //
        // M3: when the keying flip is LIVE (switch ON + fully-joined), seal under the TREE-derived
        // content key instead — the rest of this path (seal/store/feed) is byte-identical, only the
        // KEY SOURCE moves (§4.5). `mls_refresh_keying` (re)derives it and sets `mls_live_epoch`; when
        // shadow/parked it returns `None` and we fall back to the legacy sender-keys epoch.
        st.circles[idx].ensure_epoch();
        // No `expect` on this path: it runs with the engine lock held. A live epoch whose key is
        // not held falls back to the sender-keys lane, and that lane always ends up with a key.
        let content_epoch_live =
            mls_refresh_keying(&mut st, idx).filter(|e| st.circles[idx].my_epoch_keys.contains_key(e));
        let live_key = content_epoch_live.and_then(|e| st.circles[idx].my_epoch_keys.get(&e).map(|k| (e, *k)));
        let (epoch, key) = match live_key {
            Some(pair) => pair,
            None => {
                st.circles[idx].ensure_lane_key();
                let epoch = st.circles[idx].my_epoch;
                let Some(key) = st.circles[idx].current_key() else {
                    return Err(HavenError::Invalid { msg: "no epoch key to seal under".into() });
                };
                (epoch, key)
            }
        };
        // M6 (§6.5): the DM / LIVE lane gets a per-message ratchet — but ONLY when the tree is
        // live-keying (`content_epoch_live.is_some()`, which already implies `mls_keying` ON) AND
        // the app marked this circle a live lane. Feed circles + every OFF/shadow/parked circle fall
        // through to the unchanged epoch-key seal, so switch-OFF content is byte-identical.
        let ratchet_lane =
            content_epoch_live.is_some() && st.live_lane_circles.contains(circle_id);
        let env = if ratchet_lane {
            // Chain FROM the epoch sender key (§6.5). The per-epoch `SenderChain` is created lazily
            // and advanced once per DM; `MK_i` seals this message and its index `i` rides the
            // (authenticated) envelope. FS: the sender wipes its `MK_i` copy after sealing, and the
            // chain wiped `CK_i` on advance.
            let (i, mut mk) = {
                let gid = circle_id.as_bytes().to_vec();
                let chain = st.circles[idx]
                    .mls_ratchet
                    .send
                    .entry(epoch)
                    .or_insert_with(|| treekem::SenderChain::new(&key, &gid, epoch));
                chain.next_key()
            };
            let sealed =
                seal_event_ratcheted(signer_of(&st, under_device), circle_id, epoch, &mk, i, &event);
            treekem::wipe_secret(&mut mk);
            sealed
        } else {
            seal_event_in_epoch(signer_of(&st, under_device), circle_id, epoch, &key, &event)
        }
        .map_err(|e| HavenError::Invalid { msg: format!("seal failed: {e}") })?;
        st.circles[idx].seen.insert(event.id.clone());
        st.circles[idx].events.push(event);
        let compact = circle_is_compact_wire_capable(&st, idx);
        Ok(tagged(TAG_EPOCH_EVENT, &env.to_bytes_gated(compact)))
    }
}

/// Learn the capability markers from an ALREADY-SIGNATURE-VERIFIED profile payload.
///
/// Monotonic and affirmative-only: a marker present and >= 1 inserts, anything else does nothing, so
/// absence is never read as a downgrade. Called from BOTH profile entry points —
/// `verify_profile_card` (what the Apple and Android clients actually call) and
/// `profile_seed_drop_version` (what desktop calls) — because a capability learned on only one of
/// them is a capability that never converges on the platforms using the other. That split is exactly
/// how the compact-wire gate would have shipped as a silent no-op on iOS and Android.
///
/// The caller MUST have verified the signature first; this trusts its input.
fn learn_capabilities(st: &mut NetState, account: [u8; 32], payload: &[u8]) {
    let Ok(card) = serde_json::from_slice::<serde_json::Value>(payload) else { return };
    let marker = |k: &str| card.get(k).and_then(|x| x.as_u64()).unwrap_or(0);
    if marker("sd") >= 1 {
        st.seed_drop_capable.insert(account);
    }
    if marker("ml") >= 1 {
        st.mls_capable.insert(account);
    }
    if marker("ml") >= 2 && st.mls2_capable.insert(account) {
        // A v2 wire that arrived before this was known may be parked: let the poll retry it.
        st.circles.iter_mut().for_each(|c| c.pending_tree_retries = 0);
    }
    if marker("cw") >= 1 {
        st.compact_wire_capable.insert(account);
    }
}

/// Prepend a 1-byte wire tag so `receive` can route an envelope. Legacy envelopes are untagged JSON.
fn tagged(tag: u8, body: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(1 + body.len());
    v.push(tag);
    v.extend_from_slice(body);
    v
}

// ---- Multi-device device-roster storage + wire codec (D16/Phase 4) ------------------------------

/// Verify a signed device roster against `account` (the list AND every credential must chain to it),
/// store it (higher-version-wins, rollback-defended), and rotate every circle epoch this account is in
/// so the new device set takes effect — a revoked device can't open content sealed afterward, a new one
/// can. Returns false on a forged or stale roster.
/// What ingesting a device roster actually DID. A bool could not say, and the difference matters
/// in three separate places:
///
///   * `Refused` — forged, unverifiable, or an attempted ROLLBACK to an older version. Keep looking
///     on other relays; this copy is worthless.
///   * `AlreadyCurrent` — we hold exactly this version. The overwhelmingly common steady-state
///     answer, and a SUCCESS: the roster is known, so post-roster recovery may run. But it is NOT a
///     reason to stop querying other relays, which may hold a NEWER one, and it must NOT trigger the
///     expensive re-seal below.
///   * `Stored` — the roster CHANGED. This is the only outcome that means the circle's epoch moved,
///     and therefore the only one that must re-seal history under the new epoch.
///
/// Collapsing the first two into `false` made a healthy device log "INGEST REJECTED" on every poll.
/// Collapsing the last two into `true` made it stop at the first relay holding a stale-but-equal
/// copy, so a device could sit a version behind forever while its siblings moved on.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum RosterIngest {
    Refused,
    AlreadyCurrent,
    Stored,
}

impl RosterIngest {
    /// Legacy bool: "does the engine now know this roster?"
    fn known(self) -> bool {
        !matches!(self, RosterIngest::Refused)
    }
    fn code(self) -> i8 {
        match self {
            RosterIngest::Refused => -1,
            RosterIngest::AlreadyCurrent => 0,
            RosterIngest::Stored => 1,
        }
    }
}

/// A device roster whose list and every credential have been signature-checked against the account
/// it claims — the ML-DSA work, already paid. Only [`verify_roster`] mints one.
struct VerifiedRoster {
    list: DeviceList,
    credentials: Vec<DeviceCredential>,
}

/// A `TAG_DEVICE_ROSTER` wire body decoded and signature-checked with no lock held: the account it
/// names, its verified roster (`None` = forged, a bad list or a bad credential), and the trailer.
struct PreVerifiedRoster {
    account: HavenId,
    verified: Option<VerifiedRoster>,
    trailer: Vec<u8>,
}

/// Decode a roster wire body and check its signatures. Pure — reads no engine state — so callers run
/// it BEFORE taking the state lock. `None` only when the body does not decode; a roster that decodes
/// but fails verification comes back with `verified: None`, because the capability trailer and the
/// verbatim-wire bookkeeping still apply to it exactly as they always did.
fn pre_verify_roster_wire(body: &[u8]) -> Option<PreVerifiedRoster> {
    let (acct, list, creds, trailer) = decode_roster(body)?;
    let account = HavenId::from_bytes(&acct).ok()?;
    let verified = verify_roster(&account, &list, &creds);
    Some(PreVerifiedRoster { account, verified, trailer })
}

/// Parse + verify a roster's list and credentials against `account`. Pure and lock-free on purpose:
/// this is where a roster's cost lives (an ML-DSA verify per credential, i.e. per device of the
/// contact), and it used to run inside the engine lock in every ingest path. A self-sync pass that
/// replays every contact's roster then held the lock for seconds — on the e2e desktop leg (a debug
/// build) long enough that the QA dump, which only wants to READ the feed, parked for 5–53 s and the
/// leg read as "received after the budget". Verification needs nothing from the engine; only the
/// version check and the store do, and those are cheap.
fn verify_roster(account: &HavenId, list_bytes: &[u8], cred_bytes: &[Vec<u8>]) -> Option<VerifiedRoster> {
    let list = DeviceList::from_bytes(list_bytes).ok()?;
    list.verify(account).ok()?;
    let mut credentials = Vec::with_capacity(cred_bytes.len());
    for cb in cred_bytes {
        let cred = DeviceCredential::from_bytes(cb).ok()?;
        // Every credential must be signed by THIS account — no smuggling a rogue device.
        cred.verify(account).ok()?;
        credentials.push(cred);
    }
    Some(VerifiedRoster { list, credentials })
}

/// Verify and store in one go — for the callers that already hold the lock (own-roster paths). The
/// hot ingest paths verify first with [`verify_roster`] and store with [`store_verified_roster`].
fn verify_and_store_roster(st: &mut NetState, account: &HavenId, list_bytes: &[u8], cred_bytes: &[Vec<u8>]) -> RosterIngest {
    match verify_roster(account, list_bytes, cred_bytes) {
        Some(verified) => store_verified_roster(st, account, verified),
        None => RosterIngest::Refused,
    }
}

/// Store an already-verified roster: version-gate it, record it, rotate the epochs it affects.
fn store_verified_roster(st: &mut NetState, account: &HavenId, verified: VerifiedRoster) -> RosterIngest {
    let VerifiedRoster { list, credentials } = verified;
    let acct_id = account.node_id_bytes();
    let my_id = st.me().node_id_bytes();

    if acct_id == my_id {
        if let Some(me) = st.me_secret.as_ref() {
            // MY OWN account's roster, possibly arriving from ANOTHER of my devices (multi-master: several
            // devices each restored the account from iCloud and self-register their own device id). A plain
            // higher-version-wins replace would let one device clobber another's registration, so UNION-merge
            // (grow-only devices + grow-only revoked) and re-sign with my account key. Union the credentials
            // too, so every device's routable bundle is kept. Revocations stay sticky (revoked only grows),
            // so this is rollback-safe without version-gating.
            let base = st.device_lists.get(&acct_id).map(|cd| cd.list.clone());
            let mut creds: Vec<DeviceCredential> =
                st.device_lists.get(&acct_id).map(|cd| cd.credentials.clone()).unwrap_or_default();
            let mut creds_grew = false;
            for c in &credentials {
                if !creds.iter().any(|e| e.device_id() == c.device_id()) {
                    creds.push(c.clone());
                    creds_grew = true;
                }
            }
            let merged = match &base {
                Some(b) => b.merge(&list, me, list.updated_at),
                None => Some(list.clone()),
            };
            return match merged {
                Some(new_list) => {
                    st.device_lists.insert(acct_id, ContactDevices { list: new_list, credentials: creds });
                    for c in st.circles.iter_mut() {
                        c.rotate_epoch();
                    }
                    RosterIngest::Stored
                }
                None => {
                    if creds_grew {
                        if let Some(cd) = st.device_lists.get_mut(&acct_id) {
                            cd.credentials = creds;
                        }
                    }
                    if creds_grew { RosterIngest::Stored } else { RosterIngest::AlreadyCurrent }
                }
            };
        }
        // A2 SEEDLESS: my own roster, but I hold NO account key — so I can NEVER re-sign / union-merge it.
        // The PRIMARY is the sole multi-master resolver. Move forward ONLY via verified `adopt_if_newer`
        // (higher-version-wins; the list was already `verify()`-ed above) and union the credentials. There
        // is no self-re-sign path here at all — the `Option` on `me_secret` makes that a compile guarantee.
        let mut creds: Vec<DeviceCredential> =
            st.device_lists.get(&acct_id).map(|cd| cd.credentials.clone()).unwrap_or_default();
        let mut creds_grew = false;
        for c in &credentials {
            if !creds.iter().any(|e| e.device_id() == c.device_id()) {
                creds.push(c.clone());
                creds_grew = true;
            }
        }
        let adopted = match st.device_lists.get_mut(&acct_id) {
            Some(cd) => {
                let moved = cd.list.adopt_if_newer(&list);
                cd.credentials = creds;
                moved
            }
            None => {
                st.device_lists.insert(acct_id, ContactDevices { list, credentials: creds });
                true
            }
        };
        if adopted {
            for c in st.circles.iter_mut() {
                c.rotate_epoch();
            }
        }
        return if adopted || creds_grew { RosterIngest::Stored } else { RosterIngest::AlreadyCurrent };
    }

    // A CONTACT's roster: they re-sign their own union, so higher-version-wins with rollback defense.
    if let Some(existing) = st.device_lists.get(&acct_id) {
        if existing.list.version > list.version {
            return RosterIngest::Refused; // rollback / replay of an OLDER roster — ignore.
        }
        if existing.list.version == list.version {
            // ALREADY CURRENT — the overwhelmingly common case in steady state, and a SUCCESS, not a
            // refusal. Callers read this bool as "is this account's roster known to the engine?" and
            // gate their post-roster recovery on it (re-opening quarantined media, replaying the
            // durable `pending_epoch` buffer). Answering `false` here meant a perfectly healthy
            // device logged "devroster INGEST REJECTED … the engine refused them" on EVERY poll and
            // skipped that recovery forever, which is how an Android leg sat on 8 parked envelopes
            // it already had the roster for.
            //
            // ...unless it is the same VERSION with different CONTENTS (two seed holders of the
            // account each bumped from the same base): then every revocation in either counts.
            if !apply_roster_tie(st, &acct_id, list) {
                return RosterIngest::AlreadyCurrent;
            }
            roster_changed(st, &acct_id);
            return RosterIngest::Stored;
        }
    }
    st.device_lists.insert(acct_id, ContactDevices { list, credentials });
    st.roster_ties.remove(&acct_id); // a strictly newer roster settles any tie
    roster_changed(st, &acct_id);
    RosterIngest::Stored
}

/// A contact's roster changed what it authorizes: rotate every circle epoch the account is in and
/// reconcile the tree — a newly learned revocation, however it was learned.
fn roster_changed(st: &mut NetState, acct_id: &[u8; 32]) {
    for c in st.circles.iter_mut() {
        if c.members.iter().any(|m| m.node_id_bytes() == *acct_id) {
            c.rotate_epoch();
        }
    }
    // M4 roster→Add/Remove automation: a contact's roster change — a newly-authorized device, or a
    // revocation — drives the LIVE tree to Add or authority-checked-Remove. Gated inside on the
    // keying committer, so an OFF/shadow circle is untouched (a non-admin's roster change can never
    // produce an accepted Remove: it is only ever authored by the circle's elected creator).
    for i in 0..st.circles.len() {
        mls_sync_roster_to_tree(st, i);
    }
}

/// A VERSION TIE on a contact's roster (docs/formal/PROTOCOL-SPEC.md §17, finding F5). Two seed
/// holders of one account can each sign a roster with the same version and different contents.
/// A verifier that kept whichever arrived first would ignore a revocation carried only by the
/// other one — and go on sealing to the revoked device — until a merged, higher version arrives.
///
/// Fail closed instead: while the tie lasts, `device_lists[account].list` is WIDENED — every
/// device revoked in ANY of the tied rosters is revoked, and the account leaf is retired if any
/// says so. Nothing is ever authorized by a tie (a device listed only in a later-arrived roster
/// stays unknown, as before). Every reader of the roster goes through that one stored list, so
/// none can miss it. The widened list no longer matches its signature; the rosters as SIGNED are
/// kept here, for the state blob (re-verified on load) and for relaying to my other devices.
/// A strictly newer roster replaces the lot.
struct RosterTie {
    /// The roster first stored for this version, exactly as signed.
    signed: DeviceList,
    /// Every other verified roster of that version whose contents differ, as signed.
    others: Vec<DeviceList>,
}

/// Tied rosters remembered per account. Beyond it a further roster still widens the stored list,
/// it just is not kept (it would re-apply on re-delivery; it could not survive a restart).
const KEEP_ROSTER_TIES: usize = 8;

/// Do two rosters authorize and revoke exactly the same things?
fn roster_same_contents(a: &DeviceList, b: &DeviceList) -> bool {
    let set = |v: &[[u8; 32]]| v.iter().copied().collect::<std::collections::BTreeSet<[u8; 32]>>();
    a.account_id == b.account_id
        && a.account_leaf_retired == b.account_leaf_retired
        && set(&a.devices) == set(&b.devices)
        && set(&a.revoked) == set(&b.revoked)
}

/// Take a VERIFIED roster of the same version as the one stored for `acct_id`. Returns whether it
/// changed what the stored roster authorizes (a device newly revoked, the account leaf newly
/// retired). Idempotent: the same roster again — or the first-stored one again — changes nothing.
fn apply_roster_tie(st: &mut NetState, acct_id: &[u8; 32], incoming: DeviceList) -> bool {
    let Some(cd) = st.device_lists.get_mut(acct_id) else { return false };
    if cd.list.version != incoming.version || cd.list.account_id != incoming.account_id {
        return false;
    }
    // Until the first tie the stored list IS the roster as signed.
    let tie = st.roster_ties.entry(*acct_id).or_insert_with(|| RosterTie { signed: cd.list.clone(), others: Vec::new() });
    if roster_same_contents(&tie.signed, &incoming) || tie.others.iter().any(|o| roster_same_contents(o, &incoming)) {
        if tie.others.is_empty() {
            st.roster_ties.remove(acct_id); // the very same roster again: no tie
        }
        return false;
    }
    let mut changed = false;
    for device in &incoming.revoked {
        if !cd.list.revoked.contains(device) {
            cd.list.revoked.push(*device);
            // Only a device the stored roster authorized changes anything for sealing or the tree.
            changed |= cd.list.devices.contains(device);
        }
    }
    if incoming.account_leaf_retired && !cd.list.account_leaf_retired {
        cd.list.account_leaf_retired = true;
        changed = true;
    }
    if tie.others.len() < KEEP_ROSTER_TIES {
        tie.others.push(incoming);
    }
    changed
}

/// Re-apply a persisted roster tie on load: the list is re-verified against the carried account
/// bundle, and widens the roster just restored for that account — if that one has the same
/// version. No epoch rotates (the saved epochs already reflect it).
fn restore_roster_tie(st: &mut NetState, account_bundle: &[u8], list_bytes: &[u8]) {
    let Ok(account) = HavenId::from_bytes(account_bundle) else { return };
    let Ok(list) = DeviceList::from_bytes(list_bytes) else { return };
    if list.verify(&account).is_err() {
        return;
    }
    let acct_id = account.node_id_bytes();
    if acct_id == st.me().node_id_bytes() {
        return; // ties are tracked for contacts only
    }
    apply_roster_tie(st, &acct_id, list);
}

/// Restore a persisted device roster on load: re-verify it against the carried account bundle and store
/// it WITHOUT rotating epochs (the saved epochs already reflect it). Higher-version-wins.
fn restore_roster(st: &mut NetState, account_bundle: &[u8], list_bytes: &[u8], cred_bytes: &[Vec<u8>]) {
    let Ok(account) = HavenId::from_bytes(account_bundle) else { return };
    let Ok(list) = DeviceList::from_bytes(list_bytes) else { return };
    if list.verify(&account).is_err() {
        return;
    }
    let mut credentials = Vec::new();
    for cb in cred_bytes {
        if let Ok(cred) = DeviceCredential::from_bytes(cb) {
            if cred.verify(&account).is_ok() {
                credentials.push(cred);
            }
        }
    }
    let acct_id = account.node_id_bytes();
    if let Some(existing) = st.device_lists.get(&acct_id) {
        if existing.list.version >= list.version {
            return;
        }
    }
    st.device_lists.insert(acct_id, ContactDevices { list, credentials });
    st.roster_ties.remove(&acct_id); // a tie belongs to the version it was seen at
}

/// Everything sealing a media blob needs, copied out from under the engine lock so the seal itself
/// (the whole blob) runs with it released.
///
/// Media is ALWAYS dual-sealed (account bundles + authorized devices) and, when a seed is held,
/// account-SIGNED — never device-only. The media ref lives inside the post event, which is itself
/// epoch/tree-keyed and retirement-gated, so anyone who can't open the post never learns the ref to
/// fetch the media: device-only-sealing the blob adds no confidentiality over the post's own gating,
/// while it introduced a fragile per-blob dependency on holding the author's current device roster —
/// and since a sealed blob is cached once and never re-sealed, any roster skew froze a friend's media
/// as permanently unopenable. Account-signing keeps it openable by any authorized reader. Only a
/// SEEDLESS device (no account key) signs under its device, as it must.
///
/// The wrap is to the recipient list AND the circle EPOCH: the list keeps a friend whose epoch keys have
/// not converged working; the epoch entry lets a member who joined AFTER the blob was sealed open it.
/// For a multi-circle post the first circle is exactly that, and each further circle adds an epoch entry.
struct MediaSealPlan {
    signer_seed: [u8; 32],
    group: Group,
    epoch_key: Option<[u8; 32]>,
    extra_epoch_keys: Vec<[u8; 32]>,
}

impl MediaSealPlan {
    fn seal(&self, data: &[u8]) -> haven_p2p::Result<Vec<u8>> {
        // `Identity` is not `Clone`; its seed rebuilds it exactly (`from_seed` is its only constructor).
        let signer = Identity::from_seed(&self.signer_seed);
        match self.epoch_key {
            Some(key) => seal_bytes_with_epochs(&signer, &self.group, &key, &self.extra_epoch_keys, data),
            None => seal_bytes(&signer, &self.group, data),
        }
        .map(|env| env.to_bytes())
    }

    fn seal_buffer(&self, data: SealBuffer) -> haven_p2p::Result<SealedEnvelope> {
        let signer = Identity::from_seed(&self.signer_seed);
        match self.epoch_key {
            Some(key) => seal_buffer_with_epochs(&signer, &self.group, &key, &self.extra_epoch_keys, data),
            None => seal_buffer(&signer, &self.group, data),
        }
    }
}

impl HavenSocial {
    /// The plan for sealing one blob for `circle_ids` (first = primary). `None` for an empty list or any
    /// unknown circle, or a further circle that holds no epoch key yet (it could not open the blob).
    fn media_seal_plan(&self, circle_ids: &[String]) -> Option<MediaSealPlan> {
        let primary = circle_ids.first()?;
        let st = self.state.lock().unwrap();
        let idx = st.circles.iter().position(|c| &c.id == primary)?;
        let under_device = st.me_secret.is_none();
        let mut accounts = vec![st.me().clone()];
        accounts.extend(st.circles[idx].members.iter().cloned());
        let mut extra_epoch_keys = Vec::new();
        for id in &circle_ids[1..] {
            if id == primary { continue; }
            let c = st.circles.iter().find(|c| &c.id == id)?;
            match c.current_key() {
                Some(k) => extra_epoch_keys.push(k),
                // A circle that has not keyed yet has no epoch to wrap to: fall back to the legacy
                // per-member wrap for ITS members, so the blob still opens for them.
                None => accounts.extend(c.members.iter().cloned()),
            }
        }
        // `accounts` may now repeat a member who is in several circles; wrap once per node id.
        let mut seen = std::collections::HashSet::new();
        accounts.retain(|a| seen.insert(a.node_id_bytes()));
        // Media going to several circles at once is wrapped to a web device only if EVERY one of
        // those circles allows web devices.
        let allow_web = circle_ids.iter().all(|id| {
            st.circles.iter().position(|c| &c.id == id).is_some_and(|i| circle_allows_web(&st, i))
        });
        let recipients = recipients_with_devices_where(&accounts, &st.device_lists, allow_web);
        Some(MediaSealPlan {
            signer_seed: signer_of(&st, under_device).secret_seed(),
            group: Group::new(primary.clone(), recipients),
            epoch_key: st.circles[idx].current_key(),
            extra_epoch_keys,
        })
    }
}

/// The blobs one media-list entry names: both halves of a variant marker, else the entry itself
/// (Apple `HistoryHandoffWire.blobRefs`).
fn blob_refs_of(entry: &str) -> Vec<&str> {
    for marker in ["poster:", "thumb:", "preview:", "orig:"] {
        if let Some(rest) = entry.strip_prefix(marker) {
            return match rest.rsplit_once(':') {
                Some((a, b)) if a.contains(',') => vec![b],   // about a video's pieces: names the poster, no new blob
                Some((a, b)) if !a.is_empty() && !b.is_empty() => vec![a, b],
                _ => Vec::new(),
            };
        }
    }
    if entry.is_empty() { Vec::new() } else { vec![entry] }
}

/// [`blob_refs_of`] over a whole list, each blob once, in order. For the desktop engine's own
/// lists (kept stories); not part of the app bindings.
pub fn blob_refs(entries: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    entries.iter().flat_map(|e| blob_refs_of(e)).filter(|r| seen.insert(*r)).map(str::to_string).collect()
}

/// What opening `env` (a blob sealed to `circle_id`) needs, snapshotted under the engine lock.
fn circle_media_keys(social: &HavenSocial, circle_id: &str, sealed: &[u8], sender_hex: &str) -> Option<MediaOpenKeys> {
    // Snapshot the keys under the lock; decrypt the (possibly large) blob with it released.
    let keys = {
        let st = social.state.lock().unwrap();
        let me_hex = hex(&st.me().node_id_bytes());
        let idx = st.circles.iter().position(|c| c.id == circle_id)?;
        // EPOCH entry first. It needs no sender resolution and no place on the recipient list, so it
        // is the path that works for a member who joined after this blob was sealed — and for one
        // whose device roster cannot resolve the sealer, which otherwise fails below at the `?`.
        let epoch_keys: Vec<[u8; 32]> = st.circles[idx].media_epoch_keys().collect();
        // C6: the sender may be a member's ACCOUNT, mine, or an authorized DEVICE (seed-drop signs media
        // under the device in a fully-capable circle). Resolve a device sender via the verified roster.
        // Unresolvable ⇒ only the epoch entry can open it (an empty sender list).
        let sender_pub = if sender_hex == me_hex {
            Some(st.me().clone())
        } else if let Some(m) =
            st.circles[idx].members.iter().find(|m| hex(&m.node_id_bytes()) == sender_hex)
        {
            Some(m.clone())
        } else {
            authorized_device_and_account(&st, idx, sender_hex).map(|(bundle, _)| bundle)
        };
        MediaOpenKeys::snapshot(&st, sealed, epoch_keys, sender_pub.into_iter().collect())
    };
    Some(keys)
}

/// Who a circle-sealed blob says sealed it (not authenticated), without copying its ciphertext.
fn sealed_sender_hex(sealed: &[u8]) -> Option<String> {
    match SealedParts::split(sealed) {
        Some(p) => Some(p.sender_hex()),
        None => Some(SealedEnvelope::from_bytes(sealed).ok()?.sender_hex()),
    }
}

/// The plaintext of an opened blob: a range of the buffer it came in, or its own bytes when it was
/// a legacy JSON envelope (which spells its ciphertext as text and has to be copied out).
enum OpenedBlob {
    InPlace(std::ops::Range<usize>),
    Copied(Vec<u8>),
}

impl OpenedBlob {
    /// `blob` is the buffer [`MediaOpenKeys::open_blob`] was given.
    fn bytes<'a>(&'a self, blob: &'a [u8]) -> &'a [u8] {
        match self {
            Self::InPlace(r) => &blob[r.clone()],
            Self::Copied(v) => v,
        }
    }
    fn into_vec(self, mut blob: Vec<u8>) -> Vec<u8> {
        match self {
            Self::InPlace(r) => {
                blob.truncate(r.end);
                blob.drain(..r.start);
                blob
            }
            Self::Copied(v) => v,
        }
    }
}

/// The most per-item keys a device keeps (64 bytes each): far above a large library, and a bound.
const MAX_ITEM_KEYS: usize = 200_000;

/// What opening a circle-sealed blob needs, copied out from under the engine lock so the decrypt
/// itself — the whole blob, up to hundreds of MB for a video — runs with the lock released.
/// `Identity` is not `Clone`; its seed rebuilds it exactly (`from_seed` is its only constructor),
/// and only when the epoch entry fails — the same order the locked version tried them in.
struct MediaOpenKeys {
    /// This blob's own content key, when my account handed it to this device.
    item_key: Option<[u8; 32]>,
    /// Epoch keys to try on the envelope's epoch entry, in order.
    epoch_keys: Vec<[u8; 32]>,
    /// Resolved sender bundles to try on the per-recipient (legacy) entry, in order.
    senders: Vec<HavenId>,
    device_seed: Option<[u8; 32]>,
    account_seed: Option<[u8; 32]>,
}

impl MediaOpenKeys {
    fn snapshot(st: &NetState, sealed: &[u8], epoch_keys: Vec<[u8; 32]>, senders: Vec<HavenId>) -> Self {
        Self {
            item_key: sealed_blob_id(sealed).and_then(|id| st.item_keys.get(&id).copied()),
            epoch_keys,
            device_seed: st.device.as_ref().map(|d| d.secret_seed()),
            account_seed: st.me_secret.as_ref().map(|m| m.secret_seed()),
            senders,
        }
    }

    /// [`Self::open`] on the blob itself, decrypting it where it lies: same keys, same order.
    /// `blob` is only changed when it opens.
    fn open_blob(&self, blob: &mut [u8]) -> Option<OpenedBlob> {
        let Some(parts) = SealedParts::split(blob) else {
            return self.open(&SealedEnvelope::from_bytes(blob).ok()?).map(OpenedBlob::Copied);
        };
        if let Some(r) = self.item_key.and_then(|k| parts.open_with_content_key(&k, blob)) {
            return Some(OpenedBlob::InPlace(r));
        }
        for k in &self.epoch_keys {
            if let Some(r) = parts.open_with_epoch(k, blob) {
                return Some(OpenedBlob::InPlace(r));
            }
        }
        if self.senders.is_empty() {
            return None;
        }
        let device = self.device_seed.map(|s| Identity::from_seed(&s));
        let account = self.account_seed.map(|s| Identity::from_seed(&s));
        for sender_pub in &self.senders {
            for me in device.iter().chain(account.iter()) {
                if let Some(r) = parts.open_as_recipient(me, sender_pub, blob) {
                    return Some(OpenedBlob::InPlace(r));
                }
            }
        }
        None
    }

    fn open(&self, env: &SealedEnvelope) -> Option<Vec<u8>> {
        if let Some(p) = self.item_key.and_then(|k| open_bytes_with_content_key(&k, env)) {
            return Some(p);
        }
        for k in &self.epoch_keys {
            if let Some(p) = open_bytes_with_epoch(k, env) {
                return Some(p);
            }
        }
        if self.senders.is_empty() {
            return None;
        }
        let device = self.device_seed.map(|s| Identity::from_seed(&s));
        let account = self.account_seed.map(|s| Identity::from_seed(&s));
        // Dual-open: device key (Option 1), then account key (legacy). Seedless: account arm absent.
        self.senders.iter().find_map(|sender_pub| {
            device.as_ref().and_then(|d| open_bytes(d, sender_pub, env).ok())
                .or_else(|| account.as_ref().and_then(|m| open_bytes(m, sender_pub, env).ok()))
        })
    }
}

/// The identity that signs outgoing commits + events (seed-drop S3). When `under_device` (an adopted device
/// key AND a fully seed-drop-capable circle — computed by the caller), sign under the DEVICE key; a device
/// signer is resolved back to its account by recipients via the verified roster, so authorship still binds
/// to the account. Otherwise sign under the ACCOUNT key (pre-adoption, or a circle with any peer that can't
/// yet verify a device→account chain). Borrowed as a temporary at each seal site — never held across a
/// mutable circle write.
fn signer_of(st: &NetState, under_device: bool) -> &Identity {
    if under_device {
        // Device-signed (fully-capable circle). Fall back to the account only on a seeded device that
        // somehow hasn't adopted a device key; a seedless device always has the device.
        st.device.as_ref().or(st.me_secret.as_ref()).expect("a signing identity exists")
    } else {
        // Account-signed (pre-adoption, or a circle with a peer that can't verify a device→account chain).
        // B5: on a SEEDLESS device there is NO account key, so the DEVICE signs — never a dummy identity.
        // (Callers gate the seedless not-fully-capable case in `author`; the backfill path has no account
        // fallback either, so the device is the only correct signer.)
        st.me_secret.as_ref().or(st.device.as_ref()).expect("a signing identity exists")
    }
}

/// If `sender_hex` is an AUTHORIZED device of a member of circle `idx` (or of me), return that device's
/// verifying bundle AND the ACCOUNT id that authorizes it — the account whose credential chain (verified at
/// roster ingest) vouches for `sender_hex`. Seed-drop needs the account to (a) bind a device-signed event's
/// `author` to that account (S1) and (b) key the epoch commit/lookup by the account, not the signing device
/// (S3). The device's account being a circle member (or mine) is the only remaining check.
fn authorized_device_and_account(st: &NetState, idx: usize, sender_hex: &str) -> Option<(HavenId, [u8; 32])> {
    authorized_device_and_account_ref(st, idx, sender_hex).map(|(bundle, acct)| (bundle.clone(), acct))
}

/// [`authorized_device_and_account`] without the copies: the same walk, in the same order, as
/// `ContactDevices::authorized_bundles` — which cloned EVERY authorized bundle of every account (an
/// expanded ML-DSA/ML-KEM key set each) just to compare node ids, under the engine lock, per envelope.
fn authorized_device_and_account_ref<'a>(st: &'a NetState, idx: usize, sender_hex: &str) -> Option<(&'a HavenId, [u8; 32])> {
    let sender = decode_hex32(sender_hex).ok()?;
    let my_id = st.me().node_id_bytes();
    for (acct_id, cd) in &st.device_lists {
        let acct_in_circle =
            *acct_id == my_id || st.circles[idx].members.iter().any(|m| m.node_id_bytes() == *acct_id);
        if !acct_in_circle {
            continue;
        }
        for c in cd.credentials.iter().filter(|c| cd.list.is_authorized(&c.device_id())) {
            if c.device.node_id_bytes() == sender {
                return Some((&c.device, *acct_id));
            }
        }
    }
    None
}

/// My own roster wire (tagged) with the signed seed-drop capability TRAILER appended (S0). The trailer is
/// account-signed (forge/strip-proof) and IGNORED by older clients — [`decode_roster`] stops after the
/// credentials — so carrying it is strictly additive: a 1.0.4 peer reads the roster and skips the trailer.
/// Only emitted for MY OWN roster (I can only sign my own capability); a contact's re-broadcast roster
/// carries no trailer, and their capability travels in their own roster + signed profile instead.
fn my_roster_wire(me: &Identity, me_pub: &HavenId, cd: &ContactDevices) -> Vec<u8> {
    let mut body = encode_roster(me_pub, cd);
    body.extend_from_slice(&SeedDropCapability::issue(me, SEED_DROP_VERSION).to_bytes());
    tagged(TAG_DEVICE_ROSTER, &body)
}

/// [`NetState::own_roster_wire`] split at the signature, so a bundle can take the state it needs
/// under the engine lock and sign the capability trailer with the lock released.
enum OwnRosterPlan {
    /// A primary: the encoded roster, plus the account seed that signs the trailer.
    Sign { encoded: Vec<u8>, account_seed: [u8; 32] },
    /// A seedless device: the primary-signed wire it holds, emitted verbatim (A3).
    Verbatim(Vec<u8>),
}

impl OwnRosterPlan {
    fn finish(self) -> Vec<u8> {
        match self {
            Self::Sign { mut encoded, account_seed } => {
                let me = Identity::from_seed(&account_seed);
                encoded.extend_from_slice(&SeedDropCapability::issue(&me, SEED_DROP_VERSION).to_bytes());
                tagged(TAG_DEVICE_ROSTER, &encoded)
            }
            Self::Verbatim(wire) => wire,
        }
    }
}

/// Record a seed-drop capability TRAILER carried alongside a received roster (S0). Verifies the
/// account-signed marker and, if valid and >= v1, MONOTONICALLY records the account as capable. A
/// missing / short / forged trailer is simply ignored — never treated as "downgraded" (absence is never
/// information). This is real negotiation input; the dual-seal gate that would consume it is OFF this
/// release, so nothing acts on it to change what a circle seals to yet.
fn note_roster_capability(st: &mut NetState, account: &HavenId, trailer: &[u8]) {
    if let Some(cap) = SeedDropCapability::from_bytes(trailer) {
        if cap.version >= 1 && cap.verify(account).is_ok() {
            st.seed_drop_capable.insert(account.node_id_bytes());
        }
    }
}

/// A3: when MY OWN account's roster arrives on a SEEDLESS device (from the enroll grant or a self-sync
/// rebroadcast), stash the exact tagged wire bytes — trailer and all. A seedless device has no account key
/// to re-mint this, so `own_roster_wire` hands these VERBATIM bytes back out at every emit site; re-encoding
/// would strip the primary-signed `SeedDropCapability` trailer and stall the circle's capability convergence
/// (§7 capability fidelity). No-op on a primary (it signs its own wire fresh) or for a contact's roster.
fn note_seedless_own_roster_wire(st: &mut NetState, account: &HavenId, wire: &[u8]) {
    if st.me_secret.is_none() && account.node_id_bytes() == st.me_pub.node_id_bytes() {
        st.seedless_roster_wire = Some(wire.to_vec());
    }
}

/// Wire layout: `lp(account_bundle) ‖ lp(device_list) ‖ u32 n ‖ lp(credential)*n` (all u32-LE lengths),
/// optionally followed by a seed-drop capability TRAILER (S0, see [`my_roster_wire`]).
fn encode_roster(account: &HavenId, cd: &ContactDevices) -> Vec<u8> {
    fn lp(out: &mut Vec<u8>, b: &[u8]) {
        out.extend_from_slice(&(b.len() as u32).to_le_bytes());
        out.extend_from_slice(b);
    }
    let mut out = Vec::new();
    lp(&mut out, &account.to_bytes());
    lp(&mut out, &cd.list.to_bytes());
    out.extend_from_slice(&(cd.credentials.len() as u32).to_le_bytes());
    for c in &cd.credentials {
        lp(&mut out, &c.to_bytes());
    }
    out
}

/// Inverse of [`encode_roster`]: returns `(account_bundle, device_list_bytes, credential_bytes, trailer)`
/// where `trailer` is any bytes AFTER the credentials — a seed-drop capability marker (S0) on a newer
/// peer, empty on an older one. Kept optional/trailing so an old client (which never reads past the
/// credentials) still decodes a new roster and a new client still decodes an old one.
fn decode_roster(b: &[u8]) -> Option<(Vec<u8>, Vec<u8>, Vec<Vec<u8>>, Vec<u8>)> {
    let mut i = 0usize;
    fn u32_at(b: &[u8], i: &mut usize) -> Option<usize> {
        if *i + 4 > b.len() { return None; }
        let n = u32::from_le_bytes(b[*i..*i + 4].try_into().ok()?) as usize;
        *i += 4;
        Some(n)
    }
    fn lp(b: &[u8], i: &mut usize) -> Option<Vec<u8>> {
        let n = u32_at(b, i)?;
        if *i + n > b.len() { return None; }
        let v = b[*i..*i + n].to_vec();
        *i += n;
        Some(v)
    }
    let account = lp(b, &mut i)?;
    let list = lp(b, &mut i)?;
    let n = u32_at(b, &mut i)?;
    let mut creds = Vec::with_capacity(n);
    for _ in 0..n {
        creds.push(lp(b, &mut i)?);
    }
    let trailer = b[i..].to_vec();
    Some((account, list, creds, trailer))
}

/// Seed-drop S1: does one of `account`'s AUTHORIZED devices sign `signed_bytes`? Chains through the
/// roster verified at ingest (every credential was checked against the pinned account key), so a device
/// acting for the account is trusted. False when we hold no roster for the account. Additive — callers try
/// it only after the account-key verify fails, which for today's account-signed content never matches.
fn profile_signed_by_authorized_device(st: &NetState, account: &HavenId, signed_bytes: &[u8], sig: &[u8]) -> bool {
    match st.device_lists.get(&account.node_id_bytes()) {
        Some(cd) => cd.authorized_bundles().iter().any(|dev| dev.verify(signed_bytes, sig).is_ok()),
        None => false,
    }
}

/// The signed business card: `[sig_len u32 LE][signature][JSON payload]`.
///
/// `sd` is the seed-drop capability version (S0) and `ml` the MLS/TreeKEM capability version (M0), both
/// INSIDE the account-signed payload — see `my_signed_profile`.
fn sign_profile_card(me: &Identity, name: String, bio: String, link: String, avatar: String, emoji: String) -> Vec<u8> {
    let payload = serde_json::json!({ "n": name, "b": bio, "l": link, "a": avatar, "e": emoji, "sd": SEED_DROP_VERSION, "ml": mls_version_advertised(), "cw": COMPACT_WIRE_VERSION }).to_string();
    // Domain-separate so a profile signature can never be confused with another signed object
    // (audit H3). The tag is part of the SIGNED bytes; the wire blob still carries only `payload`.
    let sig = me.sign(&profile_signing_bytes(payload.as_bytes()));
    let mut out = (sig.len() as u32).to_le_bytes().to_vec();
    out.extend_from_slice(&sig);
    out.extend_from_slice(payload.as_bytes());
    out
}

/// Domain-separated bytes for a profile-card signature (audit H3): a purpose tag prefixed to the JSON
/// payload, so the signature can never be reused as any other signed object.
fn profile_signing_bytes(payload: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(16 + payload.len());
    v.extend_from_slice(b"haven-profile-v1");
    v.extend_from_slice(payload);
    v
}

#[cfg(test)]
mod bundle_reference;

#[cfg(test)]
mod web_consent_tests;

#[cfg(test)]
mod net_tests {
    use super::*;

    /// Version 2 of the tree: key packages, the v1→v2 migration, secret hygiene.
    mod keying_v2_tests; // src/net_tests/keying_v2_tests.rs

    /// Deliver everything `from` authored in a circle (its key commit + epoch events) to `to`, the
    /// way the platform's sync/hello does — the commit teaches `to` the sender's epoch key.
    fn sync(from: &HavenSocial, to: &HavenSocial, cid: &str) {
        for env in from.sync_envelopes(cid.to_string()) {
            let _ = to.receive(cid.to_string(), env);
        }
    }

    // ── History / epoch-sync bundles vs. the engine lock ─────────────────────────────────────────

    /// A circle with a realistic history: `n` posts (every third carrying media refs, some
    /// comments), authored across several epochs, with two contacts so the key commit seals to
    /// more than one recipient.
    fn engine_with_history(n: u64) -> (Arc<HavenSocial>, String) {
        let alice = HavenSocial::new([91u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([92u8; 32].to_vec()).unwrap();
        let carol = HavenSocial::new([93u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        alice.add_contact_bundle(cid.clone(), carol.my_bundle()).unwrap();
        let epochs = 4;
        for i in 0..n {
            if i > 0 && i % (n / epochs).max(1) == 0 {
                alice.rotate_circle(cid.clone());
            }
            let media = if i % 3 == 0 { vec![format!("blob-{i:05}"), format!("thumb-{i:05}")] } else { vec![] };
            alice
                .post(cid.clone(), format!("post {i} {}", "x".repeat(120)), media, None, None, false, false, 1_000 + i)
                .unwrap();
        }
        (alice, cid)
    }

    /// Wall time and the longest single engine-lock hold of one bundle build on this thread.
    fn time_bundle(
        s: &HavenSocial, cid: &str, mine_only: bool, limit: u32, head_only: bool, before_ms: u64,
    ) -> (std::time::Duration, std::time::Duration, (Vec<Vec<u8>>, u64, u32, Vec<String>)) {
        MAX_ENGINE_HOLD_NANOS.with(|c| c.set(0));
        let t = std::time::Instant::now();
        let r = s.epoch_sync_bundle_paged(cid, mine_only, limit, head_only, before_ms);
        let total = t.elapsed();
        let held = std::time::Duration::from_nanos(MAX_ENGINE_HOLD_NANOS.with(|c| c.get()));
        (total, held, r)
    }

    /// Measurement, not an assertion: how long each bundle shape takes and how much of it holds the
    /// engine lock. `cargo test -p haven_ffi --release bundle_lock_hold_benchmark -- --ignored --nocapture`
    #[test]
    #[ignore = "benchmark; run explicitly with --ignored --nocapture"]
    fn bundle_lock_hold_benchmark() {
        let (alice, cid) = engine_with_history(2_000);
        let _ = alice.epoch_sync_bundle_paged(&cid, true, 0, false, 0); // warm the commit cache
        for (name, mine_only, limit, head_only) in [
            ("full mine-only (sync_envelopes)", true, 0u32, false),
            ("history page 200 (all members)", false, 200, false),
            ("recent 500 (export_recent)", false, 500, false),
            ("all members unlimited", false, 0, false),
            ("head only", true, 0, true),
        ] {
            let (total, held, r) = time_bundle(&alice, &cid, mine_only, limit, head_only, 0);
            eprintln!(
                "BENCH {name:34} envelopes={:5} total={:>10.3?} max_lock_hold={:>10.3?} ({:.1}%)",
                r.0.len(), total, held, 100.0 * held.as_secs_f64() / total.as_secs_f64().max(1e-9)
            );
        }
    }

    // ── The RECEIVE path vs. the engine lock ─────────────────────────────────────────────────────

    /// Mailbox order: blobs are content-addressed, so a drain lists them by hash — events routinely
    /// arrive BEFORE the key commit that opens them (they park, then the commit drains them).
    fn mailbox_order(mut envs: Vec<Vec<u8>>) -> Vec<Vec<u8>> {
        envs.sort_by_key(|e| *blake3::hash(e).as_bytes());
        envs
    }

    /// A receive fixture: `alice`'s whole history (key commits for several epochs, events with and
    /// without media refs) in mailbox order, and a factory for fresh receivers that know alice.
    fn receive_fixture(n: u64) -> (Arc<HavenSocial>, String, Vec<Vec<u8>>) {
        let (alice, cid) = engine_with_history(n);
        let envs = mailbox_order(alice.sync_envelopes(cid.clone()));
        (alice, cid, envs)
    }

    fn fresh_receiver(alice: &HavenSocial, cid: &str) -> Arc<HavenSocial> {
        let bob = HavenSocial::new([92u8; 32].to_vec()).unwrap();
        bob.add_contact_bundle(cid.to_string(), alice.my_bundle()).unwrap();
        bob
    }

    /// Ingest a batch on this thread: (wall, max single hold, total hold, per-envelope results).
    fn time_ingest(
        s: &HavenSocial, cid: &str, envs: &[Vec<u8>],
    ) -> (std::time::Duration, std::time::Duration, std::time::Duration, Vec<Result<bool, String>>) {
        MAX_ENGINE_HOLD_NANOS.with(|c| c.set(0));
        TOTAL_ENGINE_HOLD_NANOS.with(|c| c.set(0));
        let t = std::time::Instant::now();
        let rs: Vec<Result<bool, String>> =
            envs.iter().map(|e| s.receive(cid.to_string(), e.clone()).map_err(|e| format!("{e:?}"))).collect();
        let total = t.elapsed();
        let max = std::time::Duration::from_nanos(MAX_ENGINE_HOLD_NANOS.with(|c| c.get()));
        let sum = std::time::Duration::from_nanos(TOTAL_ENGINE_HOLD_NANOS.with(|c| c.get()));
        (total, max, sum, rs)
    }

    /// Measurement, not an assertion: ingest time and engine-lock holds for a mailbox-sized batch.
    /// `cargo test -p haven_ffi --release receive_lock_hold_benchmark -- --ignored --nocapture`
    #[test]
    #[ignore = "benchmark; run explicitly with --ignored --nocapture"]
    fn receive_lock_hold_benchmark() {
        let _clk = clock_guard();
        let (alice, cid, envs) = receive_fixture(500);
        let bob = fresh_receiver(&alice, &cid);
        let (total, max, sum, rs) = time_ingest(&bob, &cid, &envs);
        eprintln!(
            "BENCH receive mailbox-order  envelopes={:4} applied={:4} total={:>10.3?} max_hold={:>10.3?} sum_hold={:>10.3?} ({:.1}%)",
            envs.len(), rs.iter().filter(|r| matches!(r, Ok(true))).count(), total, max, sum,
            100.0 * sum.as_secs_f64() / total.as_secs_f64().max(1e-9)
        );
        // In-order (commits first): no parking, each event opens on arrival.
        let mut in_order = envs.clone();
        in_order.sort_by_key(|e| e[0] != TAG_KEY_COMMIT);
        let bob2 = fresh_receiver(&alice, &cid);
        let (total, max, sum, _) = time_ingest(&bob2, &cid, &in_order);
        eprintln!(
            "BENCH receive commits-first  envelopes={:4} total={:>10.3?} max_hold={:>10.3?} sum_hold={:>10.3?} ({:.1}%)",
            envs.len(), total, max, sum, 100.0 * sum.as_secs_f64() / total.as_secs_f64().max(1e-9)
        );
        // Re-delivery of the same batch: outer-hash dedupe.
        let (total, max, _, _) = time_ingest(&bob2, &cid, &in_order);
        eprintln!("BENCH receive re-delivery    total={total:>10.3?} max_hold={max:>10.3?}");
        // export_state of the populated receiver.
        LAST_ENGINE_HOLD_NANOS.with(|c| c.set(0));
        let t = std::time::Instant::now();
        let bytes = bob2.export_state();
        eprintln!(
            "BENCH export_state bytes={} total={:>10.3?} hold={:>10.3?}",
            bytes.len(), t.elapsed(), std::time::Duration::from_nanos(LAST_ENGINE_HOLD_NANOS.with(|c| c.get()))
        );
        // Tree-live circle.
        let (insts, tcid) = mls_capable_fleet(&[[95u8; 32], [96u8; 32]], &[[97u8; 32], [98u8; 32]], 0);
        flip_and_join(&insts, &tcid);
        for i in 0..100u64 {
            insts[0].post(tcid.clone(), format!("tree {i}"), vec![format!("m{i}")], None, None, false, false, 3_000 + i).unwrap();
        }
        let tenvs = mailbox_order(insts[0].sync_envelopes(tcid.clone()));
        let (total, max, sum, _) = time_ingest(&insts[1], &tcid, &tenvs);
        eprintln!(
            "BENCH receive tree-live      envelopes={:4} total={:>10.3?} max_hold={:>10.3?} sum_hold={:>10.3?} ({:.1}%)",
            tenvs.len(), total, max, sum, 100.0 * sum.as_secs_f64() / total.as_secs_f64().max(1e-9)
        );
    }

    /// Everything a receiver's state holds that it LEARNED from the envelopes it was fed — the
    /// exported state minus what each engine mints for itself at random (its own epoch keys, circle
    /// secret, cached commit, rotation stamp). Two receivers of the same seed fed the same bytes must
    /// agree on all of it, order included.
    fn received_view(s: &HavenSocial) -> serde_json::Value {
        let mut v: serde_json::Value = serde_json::from_slice(&s.export_state()).unwrap();
        for c in v["circles"].as_array_mut().unwrap() {
            let o = c.as_object_mut().unwrap();
            for k in ["my_epoch_keys", "my_epoch_keys_alt", "my_circle_secret", "cached_commit", "rotated_at"] {
                o.remove(k);
            }
        }
        v
    }

    /// Feed a batch through the lock-released path and the in-place reference, one envelope at a time.
    fn ingest_both(new: &HavenSocial, reference: &HavenSocial, cid: &str, envs: &[Vec<u8>]) -> (Vec<String>, Vec<String>) {
        let mut a = Vec::new();
        let mut b = Vec::new();
        for e in envs {
            a.push(format!("{:?}", new.receive(cid.to_string(), e.clone())));
            b.push(format!("{:?}", reference.receive_impl(cid.to_string(), e.clone(), false)));
        }
        (a, b)
    }

    /// EQUIVALENCE: opening off the lock (pre-open, drain deferral, replay) leaves a receiver in
    /// exactly the state — and answers every `receive` exactly as — the in-place path does, where
    /// every open runs inside the apply. Covers mailbox (hash) order, which parks events ahead of
    /// their key commits and drains them when the commit lands; the reverse; commits first; a
    /// device-signed sender whose roster arrives LAST (parked commits + events, drained by the
    /// roster); a re-delivery pass; and a circle live on the TreeKEM tree.
    #[test]
    fn receive_matches_the_in_place_reference() {
        let _clk = clock_guard();
        let (alice, cid, envs) = receive_fixture(180);
        let mut orders = vec![envs.clone()];
        orders.push(envs.iter().rev().cloned().collect());
        let mut commits_first = envs.clone();
        commits_first.sort_by_key(|e| e[0] != TAG_KEY_COMMIT);
        orders.push(commits_first);
        let before = DEFERRED_OPENS.with(|d| d.get());
        for (n, order) in orders.iter().enumerate() {
            let (new, reference) = (fresh_receiver(&alice, &cid), fresh_receiver(&alice, &cid));
            let (a, b) = ingest_both(&new, &reference, &cid, order);
            assert_eq!(a, b, "order {n}: receive() answers diverged from the in-place reference");
            // Re-delivery of the whole batch (outer-hash dedupe + the convergent no-op paths).
            let (a2, b2) = ingest_both(&new, &reference, &cid, order);
            assert_eq!(a2, b2, "order {n}: re-delivery answers diverged");
            assert_eq!(received_view(&new), received_view(&reference), "order {n}: state diverged");
            assert!(new.feed(cid.clone(), 10_000_000, None).len() >= 180, "order {n}: the history must land");
        }
        let after = DEFERRED_OPENS.with(|d| d.get());
        assert!(after.0 > before.0, "fixture must exercise a deferred event open (a commit draining parked events)");

        // A device-signed sender: a SEEDLESS device (it holds no account key, so its events AND its key
        // commits are device-signed). Its roster is delivered LAST, so until it lands the receiver cannot
        // name the sender: the commits park in `pending_commit`, the events in `pending_epoch`, and the
        // roster's drain replays both — the commit opens deferred to after the apply.
        let (primary, seedless, _bob, dcid, _key) = enroll_seedless();
        for i in 0..40u64 {
            seedless.post(dcid.clone(), format!("dev {i}"), vec![format!("d{i}")], None, None, false, false, 5_000 + i).unwrap();
        }
        let mut denvs = mailbox_order(seedless.sync_envelopes(dcid.clone()));
        denvs.sort_by_key(|e| e[0] == TAG_DEVICE_ROSTER);
        assert!(denvs.last().is_some_and(|e| e[0] == TAG_DEVICE_ROSTER), "fixture must carry the device roster");
        let fresh_bob = || {
            let b = HavenSocial::new([2u8; 32].to_vec()).unwrap();
            b.add_contact_bundle(dcid.clone(), primary.my_bundle()).unwrap();
            assert!(b.use_device_identity([99u8; 32].to_vec()));
            b
        };
        let d0 = DEFERRED_OPENS.with(|d| d.get());
        let (new, reference) = (fresh_bob(), fresh_bob());
        let (a, b) = ingest_both(&new, &reference, &dcid, &denvs);
        assert_eq!(a, b, "device-signed: receive() answers diverged");
        assert_eq!(received_view(&new), received_view(&reference), "device-signed: state diverged");
        let d1 = DEFERRED_OPENS.with(|d| d.get());
        assert!(d1.1 > d0.1, "fixture must exercise a deferred KEY COMMIT open (roster drain)");
        assert!(
            new.feed(dcid.clone(), 10_000_000, None).iter().any(|m| m.body == "dev 39"),
            "device-signed content must land once the roster drains it"
        );

        // A tree-live circle. The fleet's secrets are random per build, so two builds cannot be
        // compared byte-for-byte; the receive answers, the events and the buffers can (same seeds,
        // same content, same structural order: everything reversed, so content parks ahead of keys).
        let tree_run = |off_lock: bool| {
            let (insts, tcid) = mls_capable_fleet(&[[95u8; 32], [96u8; 32]], &[[97u8; 32], [98u8; 32]], 0);
            flip_and_join(&insts, &tcid);
            for i in 0..40u64 {
                insts[0].post(tcid.clone(), format!("tree {i}"), vec![format!("m{i}")], None, None, false, false, 3_000 + i).unwrap();
            }
            let envs: Vec<Vec<u8>> = insts[0].sync_envelopes(tcid.clone()).into_iter().rev().collect();
            let answers: Vec<String> =
                envs.iter().map(|e| format!("{:?}", insts[1].receive_impl(tcid.clone(), e.clone(), off_lock))).collect();
            let st = insts[1].state.lock().unwrap();
            let c = st.circles.iter().find(|c| c.id == tcid).unwrap();
            let events: Vec<(String, String, u64)> =
                c.events.iter().map(|e| (e.id.clone(), e.author.clone(), e.created_at)).collect();
            (answers, events, c.pending_epoch.len(), c.pending_tree.len(), c.pending_commit.len(), c.mls_live_epoch)
        };
        let (new, reference) = (tree_run(true), tree_run(false));
        assert!(new.1.len() >= 40, "tree-live content must land");
        assert_eq!(new, reference, "tree-live: answers / events / buffers diverged from the in-place reference");
    }

    /// The receive path must verify + decrypt with the engine lock RELEASED. In place, a 500-envelope
    /// mailbox drain spent 92% of its time under the one lock every other engine call needs, and a
    /// single key commit held it for the whole drain of what it unlocked (633 ms unoptimized; the e2e
    /// desktop logged 58 s). Ratios, not wall clock: they mean the same on every machine.
    #[test]
    fn receive_opens_outside_the_engine_lock() {
        let _clk = clock_guard();
        let (alice, cid, envs) = receive_fixture(300);
        let mut best: Option<(std::time::Duration, std::time::Duration, std::time::Duration)> = None;
        for _ in 0..3 {
            let bob = fresh_receiver(&alice, &cid);
            let (total, max, sum, rs) = time_ingest(&bob, &cid, &envs);
            assert!(rs.iter().all(|r| r.is_ok()));
            if best.map_or(true, |(_, bs, bt)| sum.as_nanos() * bt.as_nanos() < bs.as_nanos() * total.as_nanos()) {
                best = Some((max, sum, total));
            }
        }
        let (max, sum, total) = best.unwrap();
        assert!(
            sum * 2 < total,
            "a mailbox drain held the engine lock {sum:?} of its {total:?} — signature checks and \
             decryption must run with the lock released"
        );
        assert!(
            max * 8 < total,
            "one receive held the engine lock {max:?} of a {total:?} drain — a key commit must not \
             open everything it unlocks inside one hold"
        );
    }

    /// The user-visible property: while one thread drains a large mailbox batch, the UI's calls
    /// (`feed`, a dump-style read) are not parked behind it.
    #[test]
    fn other_engine_calls_proceed_while_a_large_batch_ingests() {
        let _clk = clock_guard();
        let (alice, cid, envs) = receive_fixture(400);
        let mut best_ratio = f64::MAX;
        for _ in 0..3 {
            let bob = fresh_receiver(&alice, &cid);
            let ingest = {
                let (bob, cid, envs) = (bob.clone(), cid.clone(), envs.clone());
                std::thread::spawn(move || {
                    let t = std::time::Instant::now();
                    for e in envs {
                        let _ = bob.receive(cid.clone(), e);
                    }
                    t.elapsed()
                })
            };
            let mut worst = std::time::Duration::ZERO;
            while !ingest.is_finished() {
                let t = std::time::Instant::now();
                let _ = bob.feed(cid.clone(), 10_000_000, None);
                let _ = bob.history_event_count(cid.clone());
                worst = worst.max(t.elapsed());
            }
            let wall = ingest.join().unwrap();
            best_ratio = best_ratio.min(worst.as_secs_f64() / wall.as_secs_f64());
            assert!(bob.feed(cid.clone(), 10_000_000, None).len() >= 400, "the batch must land");
        }
        assert!(
            best_ratio < 0.25,
            "a concurrent feed waited {:.0}% of a batch ingest — receive must not hold the engine lock \
             across its crypto",
            best_ratio * 100.0
        );
    }

    /// `export_state` serializes with the lock released (the encode dominated the hold).
    #[test]
    fn export_state_serializes_outside_the_engine_lock() {
        let _clk = clock_guard();
        let (alice, cid, envs) = receive_fixture(300);
        let bob = fresh_receiver(&alice, &cid);
        for e in &envs {
            let _ = bob.receive(cid.clone(), e.clone());
        }
        let mut best: Option<(std::time::Duration, std::time::Duration)> = None;
        for _ in 0..3 {
            LAST_ENGINE_HOLD_NANOS.with(|c| c.set(0));
            let t = std::time::Instant::now();
            let bytes = bob.export_state();
            let total = t.elapsed();
            let held = std::time::Duration::from_nanos(LAST_ENGINE_HOLD_NANOS.with(|c| c.get()));
            assert!(bytes.len() > 100_000);
            if best.map_or(true, |(bh, bt)| held.as_nanos() * bt.as_nanos() < bh.as_nanos() * total.as_nanos()) {
                best = Some((held, total));
            }
        }
        let (held, total) = best.unwrap();
        assert!(held * 2 < total, "export_state held the engine lock {held:?} of its {total:?}");
        // And the snapshot round-trips: a fresh engine importing it reads the same history.
        let back = HavenSocial::new([92u8; 32].to_vec()).unwrap();
        back.import_state(bob.export_state());
        assert_eq!(received_view(&back), received_view(&bob));
    }

    /// A sealed media file opens to its plaintext through every kind of key the file path takes, the
    /// legacy JSON container still opens, and a file that is not mine opens to nothing.
    #[test]
    fn a_media_file_opens_in_place_and_from_the_legacy_container() {
        let _clk = clock_guard();
        let (alice, cid) = engine_with_history(4);
        let bob = fresh_receiver(&alice, &cid);
        for e in mailbox_order(alice.sync_envelopes(cid.clone())) {
            let _ = bob.receive(cid.clone(), e);
        }
        let dir = std::env::temp_dir().join(format!("haven-open-in-place-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let (src, out) = (dir.join("sealed"), dir.join("plain"));
        let open = |s: &HavenSocial, blob: &[u8]| -> Option<Vec<u8>> {
            std::fs::write(&src, blob).unwrap();
            let _ = std::fs::remove_file(&out);
            s.open_circle_media_file(cid.clone(), src.display().to_string(), out.display().to_string())
                .then(|| std::fs::read(&out).unwrap())
        };
        let data: Vec<u8> = (0..3_000_000u32).map(|i| (i % 253) as u8).collect();
        let sealed = alice.seal_circle_media(cid.clone(), data.clone()).unwrap();
        for engine in [&alice, &bob] {
            assert!(open(engine, &sealed).as_deref() == Some(&data[..]));
            assert!(engine.open_circle_media(cid.clone(), sealed.clone()).as_deref() == Some(&data[..]));
        }
        let small = alice.seal_circle_media(cid.clone(), vec![7; 2_000]).unwrap();
        let legacy = serde_json::to_vec(&SealedEnvelope::from_bytes(&small).unwrap()).unwrap();
        assert_eq!(open(&bob, &legacy), Some(vec![7; 2_000]));
        assert_eq!(bob.open_circle_media(cid.clone(), legacy), Some(vec![7; 2_000]));
        let stranger = HavenSocial::new([97u8; 32].to_vec()).unwrap();
        assert!(open(&stranger, &sealed).is_none());
        let mut bad = sealed.clone();
        bad[1_000] ^= 1;
        assert!(open(&bob, &bad).is_none());
        assert!(open(&bob, &sealed[..1_000]).is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A friend plays a video from the front with only the sealed file's beginning, end and the pieces so far;
    /// what the post says about the pieces reaches the friend, and a stranger gets nothing.
    #[test]
    fn a_friend_reads_a_posted_video_piece_by_piece() {
        let _clk = clock_guard();
        let (alice, cid) = engine_with_history(2);
        let bob = fresh_receiver(&alice, &cid);
        let dir = std::env::temp_dir().join(format!("haven-pieces-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("video").display().to_string();
        let data: Vec<u8> = (0..2_500_000u32).map(|i| (i % 251) as u8).collect();
        std::fs::write(&file, &data).unwrap();
        let video = haven_p2p::mediaref::mint(haven_p2p::mediaref::MediaKind::Video, &data);
        let poster = haven_p2p::mediaref::mint(haven_p2p::mediaref::MediaKind::Image, b"still");
        let entry = media_pieces_entry(video.clone(), poster.clone(), file).expect("lists the pieces");
        assert!(media_pieces_entry(video.clone(), poster.clone(), dir.join("none").display().to_string()).is_none());
        assert_eq!(media_pieces_video(entry.clone()).as_deref(), Some(video.as_str()));
        assert_eq!(media_pieces_video(format!("poster:{video}:{poster}")), None);
        let media = vec![video.clone(), format!("poster:{video}:{poster}"), entry.clone()];
        alice.post(cid.clone(), "the zoo".into(), media.clone(), None, None, false, false, 5_000).unwrap();
        for e in mailbox_order(alice.sync_envelopes(cid.clone())) {
            let _ = bob.receive(cid.clone(), e);
        }
        let got = bob.feed(cid.clone(), 6_000, None).into_iter().find(|i| i.body == "the zoo").expect("the post arrives");
        assert_eq!(got.media, media);

        let sealed = alice.seal_circle_media(cid, data.clone()).unwrap();
        let (head, tail) = (sealed[..128].to_vec(), sealed[sealed.len() - 64 * 1024..].to_vec());
        for who in [&alice, &bob] {
            let s = who.open_media_stream(entry.clone(), head.clone(), tail.clone()).expect("a circle member");
            assert_eq!((s.total(), s.count()), (data.len() as u64, 5));
            let mut played = Vec::new();
            for i in 0..s.count() {
                let from = s.sealed_start(i).unwrap() as usize;
                let to = from + (s.piece_bytes() as usize).min(data.len() - played.len());
                played.extend(s.open_piece(i, sealed[from..to].to_vec()).expect("as signed"));
            }
            assert!(played == data);
        }
        let stranger = HavenSocial::new([97u8; 32].to_vec()).unwrap();
        assert!(stranger.open_media_stream(entry, head, tail).is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Measurement, not an assertion: how far memory rises while one 100 MB video is opened, the way
    /// it was done before (parse a copy, decrypt into another) and in place.
    /// `cargo test -p haven_ffi --release media_open_memory -- --ignored --nocapture`
    #[test]
    #[ignore = "measurement; run explicitly with --ignored --nocapture"]
    #[cfg(target_os = "linux")]
    fn media_open_memory() {
        fn kb(field: &str) -> u64 {
            let s = std::fs::read_to_string("/proc/self/status").unwrap();
            s.lines().find(|l| l.starts_with(field)).unwrap().split_whitespace().nth(1).unwrap().parse().unwrap()
        }
        // Peak RSS above the starting RSS while `f` runs, in MB.
        fn rise(f: impl FnOnce()) -> u64 {
            std::fs::write("/proc/self/clear_refs", "5").unwrap();
            let before = kb("VmRSS");
            f();
            (kb("VmHWM") - before) / 1024
        }
        let _clk = clock_guard();
        let (alice, cid) = engine_with_history(4);
        let dir = std::env::temp_dir().join(format!("haven-open-memory-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let (src, out) = (dir.join("sealed"), dir.join("plain"));
        std::fs::write(&src, alice.seal_circle_media(cid.clone(), vec![3u8; 100 << 20]).unwrap()).unwrap();
        let copying = rise(|| {
            let sealed = std::fs::read(&src).unwrap();
            let env = SealedEnvelope::from_bytes(&sealed).unwrap();
            let keys = circle_media_keys(&alice, &cid, &sealed, &env.sender_hex()).unwrap();
            assert_eq!(keys.open(&env).unwrap().len(), 100 << 20);
        });
        let in_place = rise(|| {
            assert!(alice.open_circle_media_file(cid.clone(), src.display().to_string(), out.display().to_string()));
        });
        println!("opening a 100 MB video: {copying} MB before, {in_place} MB in place");
        let copying = rise(|| {
            let data = std::fs::read(&out).unwrap();
            std::fs::write(&src, alice.media_seal_plan(&[cid.clone()]).unwrap().seal(&data).unwrap()).unwrap();
        });
        let in_place = rise(|| {
            assert!(alice.seal_circle_media_file(cid.clone(), out.display().to_string(), src.display().to_string()));
        });
        println!("sealing a 100 MB video: {copying} MB before, {in_place} MB in place");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Measurement: the size of a saved state and how far memory rises while it is exported.
    /// `cargo test -p haven_ffi --release state_export_memory -- --ignored --nocapture`
    #[test]
    #[ignore = "measurement; run explicitly with --ignored --nocapture"]
    #[cfg(target_os = "linux")]
    fn state_export_memory() {
        fn kb(field: &str) -> u64 {
            let s = std::fs::read_to_string("/proc/self/status").unwrap();
            s.lines().find(|l| l.starts_with(field)).unwrap().split_whitespace().nth(1).unwrap().parse().unwrap()
        }
        let _clk = clock_guard();
        let (alice, cid) = engine_with_history(4);
        {
            // A history of the size seen in the field (55 MB), put straight into the engine.
            let mut st = alice.state.lock().unwrap();
            let me = st.me().node_id_bytes();
            let c = st.circles.iter_mut().find(|c| c.id == cid).unwrap();
            for i in 0..75_000u64 {
                let media = vec![format!("img:{:064x}", i), format!("thumb:{:064x}|{:064x}", i, i + 1)];
                let kind = EventKind::Post { body: "x".repeat(200), media, music: None, retention_secs: None, story: false, mute_video: false };
                let e = Event::new(&me, 1_000 + i, kind);
                c.seen.insert(e.id.clone());
                c.events.push(e);
            }
        }
        std::fs::write("/proc/self/clear_refs", "5").unwrap();
        let before = kb("VmRSS");
        let t = std::time::Instant::now();
        let bytes = alice.export_state();
        println!("state {} MB: export took {:?} and raised memory by {} MB", bytes.len() >> 20, t.elapsed(), (kb("VmHWM") - before) / 1024);
    }

    /// GOLDEN: the lock-released bundle builder emits exactly the bytes (and page metadata) of the
    /// pre-refactor build that sealed under the lock (`bundle_reference`, kept verbatim). Mailbox
    /// dedupe is content-addressed, so a single differing byte would re-upload whole histories.
    #[test]
    fn epoch_sync_bundles_are_byte_identical_to_the_locked_reference() {
        let _clk = clock_guard(); // a leaked week of skew would rotate mid-comparison
        let (alice, cid) = engine_with_history(240);
        // A received event from a contact, so the all-members shapes forward a foreign author too.
        let bob = HavenSocial::new([92u8; 32].to_vec()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        bob.post(cid.clone(), "from bob".into(), vec!["bob-blob".into()], None, None, false, false, 1_100).unwrap();
        sync(&bob, &alice, &cid);
        // A device-adopted engine exercises the other signer arm of `signer_of`.
        let (dev, dcid) = engine_with_history(40);
        assert!(dev.use_device_identity([94u8; 32].to_vec()));

        for (s, c) in [(&alice, &cid), (&dev, &dcid)] {
            // Warm: the first full bundle may rotate a stale epoch and seal (randomized) a fresh key
            // commit; after that both builders hit the same cached commit.
            let _ = s.epoch_sync_bundle_paged(c, true, 0, false, 0);
            for (mine_only, limit, head_only, before_ms) in [
                (true, 0u32, false, 0u64),
                (false, 0, false, 0),
                (true, 50, false, 0),
                (false, 60, false, 1_150),
                (false, 1, false, 1_001),
                (false, 10, false, 1), // empty page
                (true, 0, true, 0),
                (false, 25, true, 0),
            ] {
                let want = s.epoch_sync_bundle_paged_reference(c, mine_only, limit, head_only, before_ms);
                let got = s.epoch_sync_bundle_paged(c, mine_only, limit, head_only, before_ms);
                assert_eq!(
                    got, want,
                    "bundle drifted from the locked reference (mine_only={mine_only} limit={limit} \
                     head_only={head_only} before_ms={before_ms})"
                );
            }
        }

        // A circle LIVE on the TreeKEM tree: the bundle then carries tree wires and a signed join ack
        // (signed outside the lock now) instead of a key commit, plus the roster's signed trailer.
        let (insts, tcid) = mls_capable_fleet(&[[95u8; 32], [96u8; 32]], &[[97u8; 32], [98u8; 32]], 0);
        flip_and_join(&insts, &tcid);
        let t = &insts[0];
        for i in 0..12u64 {
            t.post(tcid.clone(), format!("tree {i}"), vec![format!("m{i}")], None, None, false, false, 3_000 + i).unwrap();
        }
        let _ = t.epoch_sync_bundle_paged(&tcid, true, 0, false, 0);
        for (mine_only, limit, head_only) in [(true, 0u32, false), (false, 5, false), (true, 0, true)] {
            let want = t.epoch_sync_bundle_paged_reference(&tcid, mine_only, limit, head_only, 0);
            let got = t.epoch_sync_bundle_paged(&tcid, mine_only, limit, head_only, 0);
            assert!(want.0.iter().any(|w| w[0] == TAG_MLS_JOIN), "fixture must exercise the join ack");
            assert_eq!(got, want, "tree-live bundle drifted (mine_only={mine_only} limit={limit} head_only={head_only})");
        }
    }

    /// The bundle builders must seal (the expensive part: a hybrid Ed25519 + ML-DSA signature per
    /// event) with the engine lock RELEASED. Held, a 2k-event history froze every other engine
    /// call for the whole build — measured 21 s on a loaded desktop during a call ring, long
    /// enough that the ring timed out before accept could take the lock. Ratio, not wall clock.
    #[test]
    fn epoch_sync_bundles_seal_outside_the_engine_lock() {
        let _clk = clock_guard(); // a leaked week of skew would rotate mid-comparison
        let (alice, cid) = engine_with_history(600);
        let _ = alice.epoch_sync_bundle_paged(&cid, true, 0, false, 0);
        for (mine_only, limit) in [(true, 0u32), (false, 300)] {
            let mut best: Option<(std::time::Duration, std::time::Duration)> = None;
            for _ in 0..3 {
                let (total, held, r) = time_bundle(&alice, &cid, mine_only, limit, false, 0);
                assert!(r.2 > 0, "test needs events to seal");
                if best.map_or(true, |(bh, bt)| held.as_nanos() * bt.as_nanos() < bh.as_nanos() * total.as_nanos()) {
                    best = Some((held, total));
                }
            }
            let (held, total) = best.unwrap();
            assert!(
                held * 4 < total,
                "bundle (mine_only={mine_only}, limit={limit}) held the engine lock {held:?} of its \
                 {total:?} — event sealing must run with the lock released"
            );
        }
    }

    /// The user-visible property: while one thread builds a large bundle, another engine call
    /// (here a dump-style read + `feed`) is not parked behind it for the whole build.
    #[test]
    fn other_engine_calls_proceed_while_a_large_bundle_builds() {
        let _clk = clock_guard(); // a leaked week of skew would rotate mid-comparison
        let (alice, cid) = engine_with_history(800);
        let _ = alice.epoch_sync_bundle_paged(&cid, true, 0, false, 0);
        let mut best_ratio = f64::MAX;
        for _ in 0..3 {
            let builder = {
                let alice = alice.clone();
                let cid = cid.clone();
                std::thread::spawn(move || {
                    let t = std::time::Instant::now();
                    let r = alice.epoch_sync_bundle_paged(&cid, false, 0, false, 0);
                    (t.elapsed(), r.2)
                })
            };
            let mut worst = std::time::Duration::ZERO;
            while !builder.is_finished() {
                let t = std::time::Instant::now();
                let _ = alice.my_node_hex();
                let _ = alice.history_event_count(cid.clone());
                worst = worst.max(t.elapsed());
            }
            let (build, events) = builder.join().unwrap();
            assert!(events > 0);
            best_ratio = best_ratio.min(worst.as_secs_f64() / build.as_secs_f64());
        }
        assert!(
            best_ratio < 0.25,
            "a concurrent engine call waited {:.0}% of a bundle build — the build must not hold the \
             engine lock while it seals",
            best_ratio * 100.0
        );
        // And the feed still renders promptly afterwards (sanity: state untouched by the build).
        assert!(!alice.feed(cid, 10_000_000, None).is_empty());
    }

    /// `feed` must not hold the engine lock while it reduces.
    ///
    /// `activity` already does this correctly, and says why: "the reduce runs with the lock
    /// released, so a large history can't stall every other caller (the mac beachball lesson)."
    /// `feed` was never given the same treatment — it took the lock, cloned the circle's events,
    /// and then ran `map_feed` with the guard still alive to the end of the function.
    ///
    /// That is not merely slow, it is an app-wide freeze, because of who calls it. A peer that
    /// cannot fetch a blob from a relay asks its origin device directly; the origin treats that as
    /// evidence its own backup went bad and re-probes — resolving which circle holds the ref by
    /// walking EVERY circle's feed. The throttle on that is per-ref, so a brand-new peer draining a
    /// backlog of distinct refs defeats it completely, and every one of those walks takes the one
    /// global engine lock that the entire UI also needs.
    ///
    /// Asserted as a RATIO, not a duration: the reduce must dominate the part done under the lock.
    /// A wall-clock threshold would mean something different on every machine and in CI.
    #[test]
    fn feed_does_not_hold_the_engine_lock_across_the_reduce() {
        let alice = HavenSocial::new([77u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        for i in 0..2_000u64 {
            alice
                .post(cid.clone(), format!("post {i}"), vec![], None, None, false, false, 1_000 + i)
                .unwrap();
        }

        // Warm any lazy work so the measured call is just lock + clone + reduce.
        let _ = alice.feed(cid.clone(), 10_000_000, None);

        // Best of three. The machine is shared with the rest of the suite, and a single sample can
        // be descheduled anywhere — including inside the locked section. The PROPERTY is not
        // statistical (the guard either spans the reduce or it does not), so one clean observation
        // is enough to prove it; repeating only defends against a stolen timeslice.
        let mut best: Option<(std::time::Duration, std::time::Duration)> = None;
        for _ in 0..3 {
            LAST_ENGINE_HOLD_NANOS.with(|c| c.set(0));
            let started = std::time::Instant::now();
            let items = alice.feed(cid.clone(), 10_000_000, None);
            let total = started.elapsed();
            let held = std::time::Duration::from_nanos(LAST_ENGINE_HOLD_NANOS.with(|c| c.get()));
            assert!(!items.is_empty(), "test needs a feed to reduce");
            if best.map_or(true, |(b_held, b_total)| held.as_nanos() * b_total.as_nanos()
                < b_held.as_nanos() * total.as_nanos())
            {
                best = Some((held, total));
            }
        }
        let (held, total) = best.expect("at least one sample");

        assert!(
            held * 2 < total,
            "feed held the engine lock {held:?} of its {total:?} — the reduce must run with the \
             lock released (see activity(), and the direct-ask path in FeedStore that calls this \
             once per requested media ref)"
        );
    }

    // ── Compact wire, write-side (docs/SATELLITE-DESIGN.md §6, S0) ───────────────────────────────

    /// The safety property, and the reason the flip is gated at all: until every member has
    /// affirmatively advertised `cw`, we keep emitting the container everyone can read. A client that
    /// cannot parse what we send loses the message outright — there is no renegotiation once the
    /// bytes are in the mailbox — so silence must mean JSON.
    #[test]
    fn a_circle_with_an_unadvertised_member_stays_on_json() {
        let alice = HavenSocial::new([11u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([12u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // Alice has never seen Bob's profile card, so she knows nothing about what he can read.
        let env = alice
            .post(cid.clone(), "still json".into(), vec![], None, None, false, false, 1_000)
            .unwrap();
        assert_eq!(env[0], TAG_EPOCH_EVENT, "wire tag");
        assert_eq!(env[1], b'{', "an unknown member must keep the circle on the JSON container");
    }

    /// Once every member has advertised, the circle flips and the savings are real — and the message
    /// still arrives, decrypts and reads correctly on the far side.
    #[test]
    fn a_fully_advertised_circle_emits_the_compact_container_and_still_delivers() {
        let alice = HavenSocial::new([13u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([14u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // Baseline: JSON before Alice learns anything about Bob.
        let before = alice
            .post(cid.clone(), "before".into(), vec![], None, None, false, false, 900)
            .unwrap();
        assert_eq!(before[1], b'{');

        // Bob's SIGNED card carries `cw`; consuming it is what teaches Alice he can read the
        // container. This is the same call the app already makes for `sd` and `ml`.
        let card = bob.my_signed_profile("Bob".into(), String::new(), String::new(), String::new(), String::new());
        alice.profile_seed_drop_version(bob.my_bundle(), card);

        let after = alice
            .post(cid.clone(), "after — compact".into(), vec![], None, None, false, false, 1_000)
            .unwrap();
        assert_eq!(after[0], TAG_EPOCH_EVENT, "wire tag is unchanged");
        assert_eq!(&after[1..6], b"HVEP1", "a fully-capable circle emits the compact container");

        // The whole point: materially fewer bytes for the same message.
        assert!(
            after.len() * 3 < before.len(),
            "compact {} B should be >3x smaller than json {} B",
            after.len(),
            before.len()
        );

        // And it must actually arrive. Bob buffers until the key commit, then reads it.
        assert!(!bob.receive(cid.clone(), after.clone()).unwrap());
        sync(&alice, &bob, &cid);
        let feed = bob.feed(cid.clone(), 2_000, None);
        assert!(
            feed.iter().any(|e| e.body == "after — compact"),
            "the compact-container post must decrypt and land in the feed: {:?}",
            feed.iter().map(|e| &e.body).collect::<Vec<_>>()
        );
    }

    /// A LEGACY circle — no MLS, no device rosters, no seed-drop capability, and no way to ever get
    /// them — still gets the smaller wire.
    ///
    /// This is deliberate and load-bearing. `circle_fully_compact_wire_capable` is intentionally NOT
    /// composed with `circle_fully_seed_drop_capable` or `circle_fully_mls_capable`, because being
    /// able to parse a container is a property of the app BUILD, not of key management. Composing
    /// them would have stranded every legacy circle on the 3.5x-larger encoding permanently, for no
    /// safety gain — the circles least likely to ever upgrade their keying would have been the ones
    /// paying the most bytes.
    #[test]
    fn a_legacy_non_mls_circle_still_gets_the_compact_container() {
        let alice = HavenSocial::new([31u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([32u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // Establish that this really is a legacy circle: nobody has exchanged a device roster, so
        // the MLS gate cannot hold and never will until rosters appear.
        {
            let st = alice.state.lock().unwrap();
            let idx = st.circles.iter().position(|c| c.id == cid).unwrap();
            assert!(st.device_lists.is_empty(), "no device rosters — this is a legacy circle");
            assert!(!circle_is_mls_capable(&st, idx), "a roster-less circle is not MLS-capable");
        }

        // Only the compact-wire marker is exchanged. No roster, no seed-drop, no MLS.
        let card = bob.my_signed_profile("Bob".into(), String::new(), String::new(), String::new(), String::new());
        assert!(alice.verify_profile_card(bob.my_bundle(), card).is_some());

        // Still not MLS-capable...
        {
            let st = alice.state.lock().unwrap();
            let idx = st.circles.iter().position(|c| c.id == cid).unwrap();
            assert!(!circle_is_mls_capable(&st, idx), "still not MLS-capable");
            assert!(circle_is_compact_wire_capable(&st, idx), "...but compact-wire capable");
        }

        // ...and the wire is compact anyway, and the message still arrives.
        let env = alice
            .post(cid.clone(), "legacy circle, small wire".into(), vec![], None, None, false, false, 1_000)
            .unwrap();
        assert_eq!(&env[1..6], b"HVEP1", "a legacy circle must still get the compact container");

        assert!(!bob.receive(cid.clone(), env).unwrap());
        sync(&alice, &bob, &cid);
        assert!(
            bob.feed(cid.clone(), 2_000, None).iter().any(|e| e.body == "legacy circle, small wire"),
            "and it must still decrypt on the far side"
        );
    }

    /// The gate has to open through the call the CLIENTS actually make.
    ///
    /// iOS and Android consume profiles via `verify_profile_card`; only desktop calls
    /// `profile_seed_drop_version`. Learning the markers in just one of them means the compact
    /// container never gets emitted on the two platforms that matter most, and it would fail
    /// silently — the app works, it is merely 3.5x more expensive forever. Both paths must teach.
    #[test]
    fn both_profile_entry_points_open_the_gate() {
        for use_card_path in [true, false] {
            let seed = if use_card_path { 21u8 } else { 23u8 };
            let alice = HavenSocial::new([seed; 32].to_vec()).unwrap();
            let bob = HavenSocial::new([seed + 1; 32].to_vec()).unwrap();
            let cid = DEFAULT_CIRCLE.to_string();
            alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();

            let card = bob.my_signed_profile("Bob".into(), String::new(), String::new(), String::new(), String::new());
            if use_card_path {
                // What iOS and Android call.
                assert!(alice.verify_profile_card(bob.my_bundle(), card).is_some());
            } else {
                // What desktop calls.
                alice.profile_seed_drop_version(bob.my_bundle(), card);
            }

            let env = alice
                .post(cid.clone(), "compact?".into(), vec![], None, None, false, false, 1_000)
                .unwrap();
            assert_eq!(
                &env[1..6],
                b"HVEP1",
                "the gate must open via {}",
                if use_card_path { "verify_profile_card (iOS/Android)" } else { "profile_seed_drop_version (desktop)" }
            );
        }
    }

    /// The capability must ride the ACCOUNT-SIGNED payload, so a relay can neither forge it (which
    /// would push a circle onto a container a member cannot read) nor strip it (which would only ever
    /// cost bytes, never correctness).
    #[test]
    fn the_compact_marker_is_signed_and_a_forged_card_teaches_nothing() {
        let alice = HavenSocial::new([15u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([16u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();

        let card = bob.my_signed_profile("Bob".into(), String::new(), String::new(), String::new(), String::new());
        let sig_len = u32::from_le_bytes([card[0], card[1], card[2], card[3]]) as usize;
        let payload: serde_json::Value =
            serde_json::from_slice(&card[4 + sig_len..]).expect("card payload is JSON");
        assert_eq!(payload.get("cw").and_then(|x| x.as_u64()), Some(1), "`cw` rides the signed payload");

        // A tampered card is rejected outright, so it cannot flip the circle.
        let mut forged = card.clone();
        let n = forged.len();
        forged[n - 2] ^= 0xff;
        alice.profile_seed_drop_version(bob.my_bundle(), forged);
        let env = alice
            .post(cid.clone(), "unchanged".into(), vec![], None, None, false, false, 1_100)
            .unwrap();
        assert_eq!(env[1], b'{', "a forged card must not flip the container");
    }

    #[test]
    fn two_socials_exchange_a_post() {
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap();

        let cid = DEFAULT_CIRCLE.to_string();

        // Handshake: each adds the other's verified bundle to their default circle.
        let bob_id = alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        let alice_id = bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        assert_eq!(bob_id, bob.my_node_hex());
        assert_eq!(alice_id, alice.my_node_hex());

        // Alice posts. The live epoch envelope can't open until Bob has Alice's epoch key → it buffers.
        let env = alice.post(cid.clone(), "hi mom 💜".into(), vec![], None, None, false, false, 1_000).unwrap();
        assert!(!bob.receive(cid.clone(), env.clone()).unwrap(), "epoch event buffers until its key commit");
        // Alice's sync delivers the key commit (+ her events) → Bob learns the key, drains the buffer.
        sync(&alice, &bob, &cid);
        assert!(!bob.receive(cid.clone(), env).unwrap(), "deduped after the key arrives");

        let feed = bob.feed(cid.clone(), 2_000, None);
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].body, "hi mom 💜");
        assert!(!feed[0].is_me, "the post is from Alice, not Bob");

        // A stranger Bob hasn't added cannot be opened (ignored, not an error).
        let eve = HavenSocial::new([9u8; 32].to_vec()).unwrap();
        eve.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        let eve_env = eve.post(cid.clone(), "spam".into(), vec![], None, None, false, false, 1_500).unwrap();
        assert!(!bob.receive(cid.clone(), eve_env).unwrap(), "unknown sender is ignored");
        assert_eq!(bob.feed(cid.clone(), 2_000, None).len(), 1, "stranger's post not in feed");

        // Signed business card: Bob reads Alice's authoritative name + bio + link; a tampered
        // payload is rejected.
        let prof = alice.my_signed_profile("Alice".into(), "Mom of two".into(), "alice.example".into(), String::new(), String::new());
        assert_eq!(bob.verify_profile(alice.my_bundle(), prof.clone()).as_deref(), Some("Alice"));
        let card = bob.verify_profile_card(alice.my_bundle(), prof.clone()).unwrap();
        assert_eq!(card.name, "Alice");
        assert_eq!(card.bio, "Mom of two");
        assert_eq!(card.link, "alice.example");
        let mut forged = prof;
        let last = forged.len() - 1;
        forged[last] ^= 0xff;
        assert!(bob.verify_profile(alice.my_bundle(), forged).is_none(), "tampered card rejected");

        // Media blob: Alice seals a photo to Bob; Bob opens it; a stranger can't.
        let photo = vec![7u8; 5000];
        let sealed = alice.seal_media(bob.my_node_hex(), photo.clone()).unwrap();
        assert_eq!(bob.open_media(sealed.clone()), Some(photo.clone()));
        assert!(eve.open_media(sealed).is_none(), "non-recipient can't open media");

        // NSE path: Bob's seed alone (no engine/circle state) opens the same blob; a
        // wrong seed can't. This is exactly what the Notification Service Extension does.
        let notif = alice.seal_media(bob.my_node_hex(), b"Alice|Sent you a message".to_vec()).unwrap();
        assert_eq!(
            open_sealed_with_seed([2u8; 32].to_vec(), notif.clone()),
            Some(b"Alice|Sent you a message".to_vec()),
            "NSE opens with Bob's seed only"
        );
        assert!(open_sealed_with_seed([9u8; 32].to_vec(), notif.clone()).is_none(), "wrong seed can't open");
        assert!(open_sealed_with_seed([2u8; 32].to_vec(), vec![0u8; 4]).is_none(), "malformed blob is rejected");
        assert!(open_sealed_with_seed([2u8; 31].to_vec(), notif).is_none(), "wrong-length seed is rejected");

        // Persistence: export Bob's store, reload into a fresh instance → posts survive.
        let saved = bob.export_state();
        let bob2 = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        bob2.import_state(saved);
        assert_eq!(bob2.feed(cid.clone(), 2_000, None).len(), 1, "posts survive a restart");
        assert_eq!(bob2.contact_node_ids(cid.clone()), bob.contact_node_ids(cid.clone()), "contacts survive too");

        // Multi-circle isolation: a post in a new circle stays out of the default circle.
        alice.create_circle("fam".into(), "Family".into());
        alice.add_contact_bundle("fam".into(), bob.my_bundle()).unwrap();
        bob.create_circle("fam".into(), "Family".into());
        bob.add_contact_bundle("fam".into(), alice.my_bundle()).unwrap();
        alice.post("fam".into(), "just family".into(), vec![], None, None, false, false, 3_000).unwrap();
        sync(&alice, &bob, "fam");
        assert_eq!(bob.feed("fam".into(), 4_000, None).len(), 1, "fam post lands in fam circle");
        assert_eq!(bob.feed(cid, 4_000, None).len(), 1, "default circle is unchanged");
        assert_eq!(alice.circles().len(), 2, "alice now has two circles");
    }

    #[test]
    fn envelope_outer_dedupe_skips_re_deliveries_but_never_wedges() {
        let alice = HavenSocial::new([3u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([4u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid, alice.my_bundle()).unwrap();

        // An envelope for a circle Bob doesn't have yet is ignored AND not recorded as seen —
        // the identical bytes must still land once the circle exists.
        alice.create_circle("fam".into(), "Family".into());
        alice.add_contact_bundle("fam".into(), bob.my_bundle()).unwrap();
        let fam_env = alice.post("fam".into(), "family only".into(), vec![], None, None, false, false, 1_000).unwrap();
        assert!(!bob.receive("fam".into(), fam_env.clone()).unwrap(), "unknown circle is ignored");
        bob.create_circle("fam".into(), "Family".into());
        bob.add_contact_bundle("fam".into(), alice.my_bundle()).unwrap();
        let _ = bob.receive("fam".into(), fam_env.clone()); // buffers until the key commit arrives
        sync(&alice, &bob, "fam");
        assert_eq!(bob.feed("fam".into(), 2_000, None).len(), 1, "post lands once the circle exists");

        // Re-blasting the full history (what peers do on a timer) is rejected by outer hash
        // before the engine lock — and stays exactly as much of a no-op as engine dedupe was.
        sync(&alice, &bob, "fam");
        assert!(!bob.receive("fam".into(), fam_env.clone()).unwrap(), "identical bytes skip early");
        assert_eq!(bob.feed("fam".into(), 2_000, None).len(), 1, "re-blast stays deduped");

        // Leaving a circle clears its seen-set: a re-join re-ingests the same bytes.
        bob.leave_circle("fam".into());
        bob.create_circle("fam".into(), "Family".into());
        bob.add_contact_bundle("fam".into(), alice.my_bundle()).unwrap();
        sync(&alice, &bob, "fam");
        assert_eq!(bob.feed("fam".into(), 2_000, None).len(), 1, "history re-lands after leave + re-join");
    }

    #[test]
    fn last_authored_event_id_matches_the_feed() {
        let alice = HavenSocial::new([50u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([51u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // Author a post → the FFI hands back the engine-derived id (BLAKE3 over
        // author ‖ created_at ‖ kind, computed inside Event::new — the caller can't
        // predict it), and it is exactly the id feed() shows for that post.
        alice.post(cid.clone(), "hello".into(), vec![], None, None, false, false, 1_000).unwrap();
        let id = alice.last_authored_event_id(cid.clone(), 1_000).expect("id of the post just created");
        let feed = alice.feed(cid.clone(), 2_000, None);
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].id, id, "the returned id is what feed() shows for the post");

        // Content-addressed → the RECIPIENT computes the same id, so a sealed banner's
        // `p` deep-link tag resolves on their device too.
        sync(&alice, &bob, &cid);
        assert_eq!(bob.feed(cid.clone(), 2_000, None)[0].id, id, "recipient sees the same id");

        // Each timestamp resolves to its own event; earlier posts stay addressable.
        alice.post(cid.clone(), "again".into(), vec![], None, None, false, false, 1_500).unwrap();
        let id2 = alice.last_authored_event_id(cid.clone(), 1_500).expect("second post's id");
        assert_ne!(id2, id);
        assert_eq!(alice.last_authored_event_id(cid.clone(), 1_000), Some(id));

        // Only MY authored events answer: Bob holds Alice's post at ts 1000, but he
        // authored nothing — a received event must never masquerade as his.
        assert_eq!(bob.last_authored_event_id(cid.clone(), 1_000), None);
        // Unknown circle / no event at that timestamp → None (best-effort contract).
        assert_eq!(alice.last_authored_event_id("nope".into(), 1_000), None);
        assert_eq!(alice.last_authored_event_id(cid, 999), None);
    }

    #[test]
    fn reports_traverse_the_circle_and_carry_the_full_author_hex() {
        let alice = HavenSocial::new([21u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([22u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // Bob posts; Alice receives it, then reports it.
        bob.post(cid.clone(), "rude thing".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync(&bob, &alice, &cid);
        let post_id = alice.feed(cid.clone(), 2_000, None)[0].id.clone();

        // Reporting an event we never received is an error, not a silent no-op.
        assert!(alice.report(cid.clone(), "nonexistent".into(), "spam".into(), String::new(), 2_000).is_err());

        alice.report(cid.clone(), post_id.clone(), "harassment".into(), "uncalled for".into(), 2_000).unwrap();

        // Alice sees her own report; the embedded author is Bob's FULL hex (directly blockable).
        let mine = alice.reports(cid.clone());
        assert_eq!(mine.len(), 1);
        assert_eq!(mine[0].target, post_id);
        assert_eq!(mine[0].author, bob.my_node_hex());
        assert_eq!(mine[0].reporter, alice.my_node_hex());
        assert_eq!(mine[0].reason, "harassment");

        // The report traverses to every member like any sealed event — Bob sees it too.
        sync(&alice, &bob, &cid);
        let theirs = bob.reports(cid.clone());
        assert_eq!(theirs.len(), 1);
        assert_eq!(theirs[0].author, bob.my_node_hex());
        assert_eq!(theirs[0].comment, "uncalled for");

        // Reports are moderation signals, not feed content — the feed still has only the post.
        assert_eq!(bob.feed(cid, 3_000, None).len(), 1);
    }

    #[test]
    fn removing_a_member_purges_their_posts_and_the_orphaned_replies() {
        let alice = HavenSocial::new([10u8; 32].to_vec()).unwrap(); // does the removing
        let bob = HavenSocial::new([11u8; 32].to_vec()).unwrap(); // gets removed
        let carol = HavenSocial::new([12u8; 32].to_vec()).unwrap(); // stays
        let cid = DEFAULT_CIRCLE.to_string();

        let bob_hex = alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        alice.add_contact_bundle(cid.clone(), carol.my_bundle()).unwrap();
        // Bob + Carol must seal to Alice for her to open their events.
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        carol.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // Bob posts; Alice receives it (via Bob's sync = key commit + his events).
        bob.post(cid.clone(), "bob's photo".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync(&bob, &alice, &cid);
        let post_id = alice.feed(cid.clone(), 5_000, None)[0].id.clone();

        // Carol (a different, still-present member) comments on + reacts to Bob's post.
        carol.comment(cid.clone(), post_id.clone(), "nice!".into(), vec![], 1_100).unwrap();
        carol.react(cid.clone(), post_id.clone(), "❤️".into(), 1_200).unwrap();
        sync(&carol, &alice, &cid);

        let feed = alice.feed(cid.clone(), 5_000, None);
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].comments.len(), 1, "carol's comment is attached to bob's post");
        assert_eq!(feed[0].reactions.len(), 1, "carol's reaction is attached to bob's post");

        // Remove Bob → his post AND Carol's comment/reaction *on that post* must all vanish; the
        // circle is left with no fragments.
        alice.remove_from_circle(cid.clone(), bob_hex.clone());
        assert!(alice.feed(cid.clone(), 5_000, None).is_empty(), "no fragments left after removal");

        // Carol herself stays a member; only Bob is gone.
        let members = alice.contact_node_ids(cid.clone());
        assert!(members.contains(&carol.my_node_hex()), "carol remains a member");
        assert!(!members.contains(&bob_hex), "bob is removed");
    }

    #[test]
    fn event_before_key_commit_survives_a_restart_and_is_recovered() {
        // THE random-non-delivery bug: an event fetched before its key commit is buffered, but the
        // buffer used to be in-memory only. A restart lost it and the mailbox never re-served the key
        // (seen-set), so that member permanently missed the post. Now the buffer is durable.
        let alice = HavenSocial::new([40u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([41u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        alice.post(cid.clone(), "hi everyone".into(), vec![], None, None, false, false, 1_000).unwrap();

        // Split Alice's sync bundle into the key commit (tag 0x03) and the event (tag 0x02).
        let bundle = alice.sync_envelopes(cid.clone());
        let commits: Vec<Vec<u8>> = bundle.iter().filter(|e| e.first() == Some(&0x03)).cloned().collect();
        let events: Vec<Vec<u8>> = bundle.iter().filter(|e| e.first() == Some(&0x02)).cloned().collect();
        assert!(!commits.is_empty() && !events.is_empty(), "bundle has both a commit and an event");

        // Bob receives ONLY the event first → buffered, can't open yet.
        for e in &events { let _ = bob.receive(cid.clone(), e.clone()); }
        assert!(bob.feed(cid.clone(), 2_000, None).is_empty(), "event buffered, not yet openable");

        // Bob "restarts": persist → fresh instance from the SAME seed → import.
        let saved = bob.export_state();
        drop(bob);
        let bob2 = HavenSocial::new([41u8; 32].to_vec()).unwrap();
        bob2.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        bob2.import_state(saved);
        assert!(bob2.feed(cid.clone(), 2_000, None).is_empty(), "still buffered after restart");

        // NOW the key commit arrives → the persisted buffer drains → the post appears.
        for c in &commits { let _ = bob2.receive(cid.clone(), c.clone()); }
        let feed = bob2.feed(cid.clone(), 2_000, None);
        assert_eq!(feed.len(), 1, "the post is recovered after the late key commit");
        assert_eq!(feed[0].body, "hi everyone");
    }

    #[test]
    fn removed_member_cannot_read_posts_after_removal() {
        let alice = HavenSocial::new([20u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([21u8; 32].to_vec()).unwrap(); // gets removed
        let carol = HavenSocial::new([22u8; 32].to_vec()).unwrap(); // stays
        let cid = DEFAULT_CIRCLE.to_string();

        // Everyone in the circle, mutual membership so each can open the others' commits + events.
        let bob_hex = alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        alice.add_contact_bundle(cid.clone(), carol.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        carol.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // Epoch 0: Alice posts; Bob and Carol both read it.
        alice.post(cid.clone(), "before".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync(&alice, &bob, &cid);
        sync(&alice, &carol, &cid);
        assert_eq!(bob.feed(cid.clone(), 2_000, None).len(), 1, "bob reads the pre-removal post");
        assert_eq!(carol.feed(cid.clone(), 2_000, None).len(), 1, "carol reads it too");

        // Alice removes Bob → her epoch rotates; the next key commit is sealed only to Carol (+ Alice).
        alice.remove_from_circle(cid.clone(), bob_hex.clone());
        alice.post(cid.clone(), "after".into(), vec![], None, None, false, false, 3_000).unwrap();
        sync(&alice, &carol, &cid); // Carol is still a member → gets epoch 1 + the post
        sync(&alice, &bob, &cid); // Bob: Alice's commit isn't sealed to him → he can't learn the key

        // Carol reads the post-removal post; Bob CANNOT (he never learns epoch 1's key).
        assert_eq!(
            carol.feed(cid.clone(), 4_000, None).iter().filter(|i| i.body == "after").count(),
            1,
            "carol reads the post-removal post"
        );
        assert_eq!(
            bob.feed(cid.clone(), 4_000, None).iter().filter(|i| i.body == "after").count(),
            0,
            "removed bob cannot read content posted after his removal (cryptographic revocation)"
        );
    }

    #[test]
    fn signed_notification_authenticates_the_sender() {
        let alice = HavenSocial::new([30u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([31u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        let bob_hex = alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // Alice → signed notification to Bob; Bob's seed alone opens it AND proves it was really Alice.
        let blob = alice.seal_signed_notification(bob_hex, b"Alice|hey".to_vec()).unwrap();
        let opened = open_signed_notification_with_seed([31u8; 32].to_vec(), blob.clone()).unwrap();
        assert_eq!(opened.data, b"Alice|hey");
        assert_eq!(opened.sender_hex, alice.my_node_hex());

        // Tampering anywhere → rejected.
        let mut bad = blob.clone();
        let n = bad.len() - 1;
        bad[n] ^= 0xff;
        assert!(open_signed_notification_with_seed([31u8; 32].to_vec(), bad).is_none());

        // A plain (unsigned) seal_media blob — the old spoofable form — can't pass as signed.
        let plain = alice.seal_media(bob.my_node_hex(), b"spoof".to_vec()).unwrap();
        assert!(open_signed_notification_with_seed([31u8; 32].to_vec(), plain).is_none());
    }

    #[test]
    fn a_captured_notification_shows_once_and_a_stale_ring_not_at_all() {
        let alice = HavenSocial::new([32u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([33u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        let bob_hex = alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid, alice.my_bundle()).unwrap();
        let seed = [33u8; 32].to_vec();
        let now = 1_800_000_000_000u64;
        let guard = NotificationReplayGuard::new();

        let banner = alice.seal_signed_notification(bob_hex.clone(), format!("{{\"t\":\"Alice\",\"ts\":{now}}}").into_bytes()).unwrap();
        assert!(open_signed_notification_guarded(seed.clone(), banner.clone(), guard.clone(), now).is_some(), "first sight shows");
        assert!(open_signed_notification_guarded(seed.clone(), banner.clone(), guard.clone(), now + 5).is_none(), "the captured copy does not show again");
        // The extension is a new process each time: the kept state still remembers it.
        let reloaded = NotificationReplayGuard::from_state(guard.to_state());
        assert!(open_signed_notification_guarded(seed.clone(), banner.clone(), reloaded, now + 9).is_none());
        // A second, distinct push of the same words is a different notification.
        let again = alice.seal_signed_notification(bob_hex.clone(), format!("{{\"t\":\"Alice\",\"ts\":{now}}}").into_bytes()).unwrap();
        assert!(open_signed_notification_guarded(seed.clone(), again, guard.clone(), now + 10).is_some());
        // A doorbell delivered an hour late is stale; a forged blob never reaches the guard.
        let ring = alice.seal_signed_notification(bob_hex, format!("{{\"h\":\"Alice\",\"ts\":{now}}}").into_bytes()).unwrap();
        assert!(open_signed_notification_guarded(seed.clone(), ring.clone(), guard.clone(), now + 3_600_000).is_none());
        let mut bad = ring;
        let n = bad.len() - 1;
        bad[n] ^= 1;
        assert!(open_signed_notification_guarded(seed, bad, guard, now).is_none());
        assert!(NotificationReplayGuard::from_state(vec![1, 2, 3]).to_state().len() < 16, "bad state is an empty guard");
    }

    /// APNs rejects any payload over 4 KiB (5 KiB for VoIP) with 413 PayloadTooLarge, and the push
    /// worker discarded that status — so an oversized envelope silently killed EVERY notification:
    /// DMs, posts, and the call doorbell alike. That is what "calls never ring and no banner ever
    /// appears" actually was. v1 carried a 3,200-byte hybrid bundle plus a 3,373-byte hybrid
    /// signature and base64'd to ~10 KiB — the bundle alone exceeded the whole budget.
    ///
    /// Assert the budget here, where a failure is one red test, instead of in a 413 that nothing
    /// logs and no user can report. If this trips, do NOT raise the limit: APNs sets it.
    #[test]
    fn signed_notification_fits_in_an_apns_payload() {
        const APNS_ALERT_LIMIT: usize = 4096;
        let alice = HavenSocial::new([30u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([31u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        let bob_hex = alice.add_contact_bundle(cid, bob.my_bundle()).unwrap();

        // A generous worst case: a long display name plus a full-length DM preview.
        let body = format!(
            r#"{{"t":"{}","b":"{}"}}"#,
            "A Fairly Long Display Name Indeed",
            "x".repeat(400)
        );
        let blob = alice.seal_signed_notification(bob_hex, body.into_bytes()).unwrap();
        // The client base64s the envelope into the APNs JSON, so that is the length Apple measures.
        let b64_len = blob.len().div_ceil(3) * 4;
        assert!(
            b64_len < APNS_ALERT_LIMIT,
            "notification envelope is {b64_len} B base64; APNs caps at {APNS_ALERT_LIMIT} B"
        );
    }

    // A minimal SDP offer body in the on-wire call-frame shape `[hex64][…][json]`; only the DTLS
    // fingerprint matters for the MITM test.
    fn offer_body(from_hex: &str, fingerprint: &str) -> Vec<u8> {
        let mut v = from_hex.as_bytes().to_vec();
        let json = format!(r#"{{"t":"offer","sdp":"a=fingerprint:sha-256 {fingerprint}"}}"#);
        v.extend_from_slice(json.as_bytes());
        v
    }

    /// A call frame addressed to one of our DEVICE ids must open. Under device-id transport a linked
    /// device dials and is dialed AS ITSELF, so the sender signs over the device hex it addressed —
    /// while `open_call_frame` verified only against the ACCOUNT hex and threw the frame away as a
    /// forgery. Field symptom: the callee's phone rings, they answer, and the call never connects,
    /// because every invite (21) and hangup (12) was discarded at that check.
    ///
    /// This is the cross-peer case `141bb57` called out as untested when the same class of bug hit
    /// media ("this path had NO cross-peer test, which is why it shipped"). It asserts BOTH halves:
    /// a device-addressed frame is accepted, and widening to device ids does not accept a frame
    /// addressed to somebody else.
    #[test]
    fn a_call_frame_addressed_to_our_device_id_opens() {
        const INVITE: u8 = 21;
        let alice = HavenSocial::new([60u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([61u8; 32].to_vec()).unwrap();
        let carol = HavenSocial::new([62u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        let bob_account = alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        let carol_account = alice.add_contact_bundle(cid.clone(), carol.my_bundle()).unwrap();

        // Bob is a linked device: he transports as his DEVICE id, not his account id.
        assert!(bob.use_device_identity([63u8; 32].to_vec()));
        let bob_device = bob.my_device_node_hex();
        assert_ne!(bob_device, bob_account, "device identity must differ from the account id");

        // Alice can only ADDRESS a device she knows about, so Bob publishes a roster authorizing his
        // account + his linked device, and Alice ingests it. This ordering is the whole point: before
        // the roster lands Alice seals to Bob's ACCOUNT and everything works, which is why this bug
        // hides until rosters actually propagate — and `52c3e01` made them propagate.
        let bob_dev_bundle = bob.my_device_bundle();
        let bob_acct_id = Identity::from_seed(&[61u8; 32]).public().node_id_bytes().to_vec();
        let bob_dev_id = HavenId::from_bytes(&bob_dev_bundle).unwrap().node_id_bytes().to_vec();
        let acct_cred =
            crate::multidevice::issue_device_credential([61u8; 32].to_vec(), bob.my_bundle(), "bob-primary".into(), 0).unwrap();
        let dev_cred =
            crate::multidevice::issue_device_credential([61u8; 32].to_vec(), bob_dev_bundle, "bob-linked".into(), 1).unwrap();
        let roster = crate::multidevice::sign_device_list(
            [61u8; 32].to_vec(),
            1,
            0,
            vec![bob_acct_id, bob_dev_id],
            vec![],
        )
        .unwrap();
        assert!(bob.set_my_device_roster(roster.clone(), vec![acct_cred.clone(), dev_cred.clone()]));
        assert!(alice.ingest_device_roster(bob.my_bundle(), roster, vec![acct_cred, dev_cred]));

        // Alice invites the DEVICE (what device-id transport actually addresses).
        let to_device = alice.seal_call_frame(bob_device.clone(), INVITE, b"invite-body".to_vec()).unwrap();
        let opened = bob
            .open_call_frame(INVITE, to_device)
            .expect("a frame addressed to our own device id must open — this is the call-connect bug");
        assert_eq!(opened.sender_hex, alice.my_node_hex(), "sender still cryptographically proven");
        assert_eq!(opened.data, b"invite-body");

        // The account-addressed form keeps working — a seeded peer still addresses the account.
        let to_account = alice.seal_call_frame(bob_account, INVITE, b"invite-body".to_vec()).unwrap();
        assert!(
            bob.open_call_frame(INVITE, to_account.clone()).is_some(),
            "account-addressed frames still open — diagnosis: {}",
            bob.diagnose_call_frame(INVITE, to_account)
        );

        // And the recipient binding still binds: a frame for CAROL must not open for Bob, or
        // accepting device ids would have widened this into a cross-user replay.
        let for_carol = alice.seal_call_frame(carol_account, INVITE, b"invite-body".to_vec()).unwrap();
        assert!(
            bob.open_call_frame(INVITE, for_carol).is_none(),
            "a frame addressed to another user must still be refused"
        );
    }

    /// R1: a WebRTC call frame is now sealed + signed, so the relay-MITM (rewrite the DTLS-SRTP
    /// fingerprint in a plaintext offer to intercept the media) and the caller-ID spoof are both dead.
    /// This exercises the frame-9 relay-forward path specifically: the relay (Mallory) sees only the
    /// opaque sealed blob it must forward, and every tamper/forge she can attempt is REJECTED, while
    /// the genuine signed frame is ACCEPTED.
    #[test]
    fn call_frame_seal_defeats_relay_mitm() {
        const OFFER: u8 = 16;
        let alice = HavenSocial::new([40u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([41u8; 32].to_vec()).unwrap();
        let mallory = HavenSocial::new([42u8; 32].to_vec()).unwrap(); // a circle-member relay (e.g. a Pi)
        let cid = DEFAULT_CIRCLE.to_string();
        // Everyone is in the same circle (Mallory is an ordinary member who also runs the relay).
        let bob_hex = alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        alice.add_contact_bundle(cid.clone(), mallory.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), mallory.my_bundle()).unwrap();
        mallory.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        mallory.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();

        let good_fpr = "AA:BB:CC"; // Alice's real DTLS-SRTP fingerprint
        let evil_fpr = "EE:VV:IL"; // the attacker's — accepting it terminates DTLS at the attacker

        // Alice → Bob: the genuine sealed+signed offer. This is the exact blob a relay must forward.
        let blob = alice
            .seal_call_frame(bob_hex.clone(), OFFER, offer_body(&alice.my_node_hex(), good_fpr))
            .unwrap();

        // (0) ACCEPT: Bob opens the genuine frame, the sender is PROVEN to be Alice, and the
        //     fingerprint he'll pin is Alice's real one.
        let opened = bob.open_call_frame(OFFER, blob.clone()).expect("genuine frame accepted");
        assert_eq!(opened.sender_hex, alice.my_node_hex(), "sender cryptographically proven to be Alice");
        assert!(
            String::from_utf8_lossy(&opened.data).contains(good_fpr),
            "Bob pins Alice's real fingerprint"
        );

        // (1) The relay can't even READ the offer: the fingerprint is not present anywhere in the
        //     forwarded bytes (it's inside the seal), so candidate IPs + the fingerprint stay private.
        assert!(
            !String::from_utf8_lossy(&blob).contains(good_fpr),
            "sealed frame does not expose the fingerprint to the relay"
        );

        // (2) MITM REJECTED — the relay flips bytes in the sealed body to try to rewrite the
        //     fingerprint. The AEAD seal fails to open → dropped, so Bob never sees the evil fingerprint.
        let mut rewritten = blob.clone();
        let n = rewritten.len() - 1;
        rewritten[n] ^= 0xff;
        assert!(bob.open_call_frame(OFFER, rewritten).is_none(), "relay-rewritten offer rejected");

        // (3) SPOOF REJECTED — Mallory forges her OWN sealed+signed offer to Bob carrying the evil
        //     fingerprint but claims (in the plaintext `from` prefix) to be Alice. open_call_frame
        //     returns MALLORY as the proven sender, never Alice: she cannot sign as Alice. Bob's
        //     roster gate then sees the sender is not the claimed contact and drops it.
        let forged = mallory
            .seal_call_frame(bob_hex.clone(), OFFER, offer_body(&alice.my_node_hex(), evil_fpr))
            .unwrap();
        let opened = bob.open_call_frame(OFFER, forged).expect("Mallory's own frame opens");
        assert_eq!(
            opened.sender_hex,
            mallory.my_node_hex(),
            "the proven sender is Mallory, NOT the Alice she impersonated in the plaintext"
        );
        assert_ne!(opened.sender_hex, alice.my_node_hex());
        let claimed = String::from_utf8_lossy(&opened.data[..64]);
        assert_eq!(claimed, alice.my_node_hex(), "she DID claim to be Alice in the body…");
        assert_ne!(opened.sender_hex, claimed, "…but the crypto exposes the lie");

        // (4) REPLAY-AS-OTHER-TYPE REJECTED — the captured genuine offer replayed under a different
        //     frame type (e.g. 17 answer) fails, because the frame type is bound into the signature.
        assert!(bob.open_call_frame(17, blob.clone()).is_none(), "offer replayed as answer rejected");

        // (5) WRONG-RECIPIENT REJECTED — the frame sealed to Bob can't be opened by anyone else, and
        //     an OLD unsealed frame (the pre-R1 spoofable form) is refused outright.
        assert!(mallory.open_call_frame(OFFER, blob.clone()).is_none(), "frame sealed to Bob unreadable by the relay");
        let raw_unsealed = offer_body(&alice.my_node_hex(), good_fpr);
        assert!(bob.open_call_frame(OFFER, raw_unsealed).is_none(), "legacy unsealed frame refused (no downgrade)");
    }

    /// The shared skew-serialization lock. EVERY clock-sensitive test participates through it:
    /// `with_clock_advanced` takes it EXCLUSIVE (write) while it perturbs the global skew, and
    /// `clock_guard` takes it SHARED (read) for a test that must not observe a parallel test's skew.
    /// A RwLock (not a Mutex) so the many clock-sensitive readers — the M5 PCS cadence made every
    /// LIVE-MLS full bundle read the global clock, enrolling all the live-MLS epoch tests — still run
    /// concurrently with each other, blocking only for the brief window an advancer holds the write.
    static CLOCK_LOCK: std::sync::RwLock<()> = std::sync::RwLock::new(());

    /// Advance the test clock by `secs` for the duration of the closure, then restore it. Takes the
    /// EXCLUSIVE lock so no clock-sensitive reader observes the transient skew.
    fn with_clock_advanced<T>(secs: u64, f: impl FnOnce() -> T) -> T {
        use std::sync::atomic::Ordering;
        let _g = CLOCK_LOCK.write().unwrap_or_else(|e| e.into_inner());
        TEST_CLOCK_SKEW.fetch_add(secs, Ordering::Relaxed);
        let out = f();
        TEST_CLOCK_SKEW.fetch_sub(secs, Ordering::Relaxed);
        out
    }

    /// RAII form: hold the skew lock SHARED (read) for the caller's scope. Add
    /// `let _clk = clock_guard();` at the top of a rotation-/PCS-sensitive test so a parallel
    /// clock-advancing test can't leak a week of skew into it and spuriously fire a rotation or a PCS
    /// leaf Update. Readers share, so guarded tests still run in parallel; one line, no re-indentation.
    pub(super) fn clock_guard() -> std::sync::RwLockReadGuard<'static, ()> {
        CLOCK_LOCK.read().unwrap_or_else(|e| e.into_inner())
    }

    /// The PERIODIC rotation (audit C2): a circle with NO membership churn must still advance its
    /// epoch once `ROTATE_INTERVAL_SECS` passes, driven by the ordinary sync bundle rather than by any
    /// platform timer — and a peer must keep reading straight through the rotation.
    #[test]
    fn quiet_circle_rotates_on_schedule_and_peer_still_reads() {
        let alice = HavenSocial::new([44u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([45u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        alice.post(cid.clone(), "before".into(), vec![], None, None, false, false, 1).unwrap();
        let sync = |from: &HavenSocial, to: &HavenSocial| {
            for env in from.sync_envelopes(cid.clone()) {
                to.receive(cid.clone(), env).unwrap();
            }
        };
        // rotate_if_stale reads the GLOBAL test clock skew, so serialize this no-rotation window against
        // any parallel clock-advancing test by holding the same lock `with_clock_advanced` uses (adding
        // zero skew) — otherwise another test's transient skew could spuriously rotate this quiet circle.
        let epoch_before = with_clock_advanced(0, || {
            sync(&alice, &bob);
            let e = alice.state.lock().unwrap().circles[0].my_epoch;
            // A sync BEFORE the interval elapses must not rotate — otherwise every sync would re-seal
            // history and the epoch would run away.
            sync(&alice, &bob);
            assert_eq!(
                alice.state.lock().unwrap().circles[0].my_epoch,
                e,
                "a quiet circle must not rotate before the interval elapses"
            );
            e
        });

        // Cross the interval with NO membership change at all: the next sync bundle must rotate.
        with_clock_advanced(ROTATE_INTERVAL_SECS + 1, || {
            alice.post(cid.clone(), "after".into(), vec![], None, None, false, false, 2).unwrap();
            sync(&alice, &bob);
        });
        let epoch_after = alice.state.lock().unwrap().circles[0].my_epoch;
        assert!(
            epoch_after > epoch_before,
            "quiet circle rotated on schedule ({epoch_before} -> {epoch_after})"
        );

        // The whole point: Bob reads ACROSS the rotation. The post from the old epoch is still
        // readable (re-sealed forward under the new one), and so is the new post.
        let texts: Vec<String> = bob.feed(cid.clone(), 9_000, None).into_iter().map(|e| e.body).collect();
        assert!(texts.iter().any(|t| t == "before"), "pre-rotation post survived: {texts:?}");
        assert!(texts.iter().any(|t| t == "after"), "post-rotation post readable: {texts:?}");

        // And a peer that slept through the ENTIRE rotation still catches up from cold: rotation
        // frequency can't strand an offline member, because history re-seals under the current epoch.
        let carol = HavenSocial::new([46u8; 32].to_vec()).unwrap();
        alice.add_contact_bundle(cid.clone(), carol.my_bundle()).unwrap();
        carol.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        with_clock_advanced(ROTATE_INTERVAL_SECS + 1, || sync(&alice, &carol));
        let seen: Vec<String> = carol.feed(cid.clone(), 9_000, None).into_iter().map(|e| e.body).collect();
        assert!(seen.iter().any(|t| t == "before"), "late peer got pre-rotation history: {seen:?}");
        assert!(seen.iter().any(|t| t == "after"), "late peer got post-rotation content: {seen:?}");
    }

    /// A head-only bundle must NEVER rotate: it carries no re-seal, so bumping the epoch there would
    /// strand relay-only readers on `pending_epoch` until the next full backfill.
    #[test]
    fn head_only_bundle_does_not_rotate() {
        let alice = HavenSocial::new([47u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.post(cid.clone(), "x".into(), vec![], None, None, false, false, 1).unwrap();
        let _ = alice.sync_envelopes(cid.clone()); // stamps the rotation window
        let epoch = alice.state.lock().unwrap().circles[0].my_epoch;
        with_clock_advanced(ROTATE_INTERVAL_SECS * 3, || {
            let _ = alice.export_epoch_head(cid.clone());
            let _ = alice.export_recent_envelopes(cid.clone(), 5);
        });
        assert_eq!(
            alice.state.lock().unwrap().circles[0].my_epoch,
            epoch,
            "head-only / limited bundles carry no re-seal, so they must not rotate"
        );
    }

    #[test]
    fn old_epoch_keys_are_pruned_for_forward_secrecy() {
        let alice = HavenSocial::new([40u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.post(cid.clone(), "bootstrap".into(), vec![], None, None, false, false, 1).unwrap();
        for _ in 0..10 {
            alice.rotate_circle(cid.clone());
        }
        let ps: PersistState = serde_json::from_slice(&alice.export_state()).unwrap();
        let circle = ps.circles.iter().find(|c| c.id == cid).unwrap();
        assert!(circle.my_epoch >= 10, "epoch advanced through the rotations");
        assert!(
            circle.my_epoch_keys.len() <= 4,
            "old epoch keys are pruned (bounded FS); retained {}",
            circle.my_epoch_keys.len()
        );
        // Posting still works after pruning (current epoch key is always retained).
        assert!(!alice.post(cid, "after rotations".into(), vec![], None, None, false, false, 2).unwrap().is_empty());
    }

    #[test]
    fn device_roster_wire_verification_and_rollback() {
        use haven_p2p::device::{DeviceCredential, DeviceList};
        let account = Identity::from_seed(&[1u8; 32]);
        let phone = Identity::from_seed(&[2u8; 32]);
        let imposter = Identity::from_seed(&[9u8; 32]);

        let list = DeviceList::signed(&account, 1, 0, vec![phone.public().node_id_bytes()], vec![]);
        let cred = DeviceCredential::issue(&account, &phone.public(), "phone", 1);
        let cd = ContactDevices { list: list.clone(), credentials: vec![cred.clone()] };

        // Wire round-trip.
        let (acct_b, list_b, creds_b, trailer) = decode_roster(&encode_roster(&account.public(), &cd)).expect("decode");
        assert_eq!(acct_b, account.public().to_bytes());
        assert_eq!(list_b, list.to_bytes());
        assert_eq!(creds_b, vec![cred.to_bytes()]);
        assert!(trailer.is_empty(), "a bare (no-capability) roster has an empty trailer");

        let alice = HavenSocial::new([5u8; 32].to_vec()).unwrap();
        // A valid roster (list + creds both signed by the account) is accepted.
        assert!(alice.ingest_device_roster(account.public().to_bytes(), list.to_bytes(), vec![cred.to_bytes()]));
        // A roster NOT signed by the claimed account is rejected (anti-rogue-device).
        let forged = DeviceList::signed(&imposter, 2, 0, vec![phone.public().node_id_bytes()], vec![]);
        assert!(!alice.ingest_device_roster(account.public().to_bytes(), forged.to_bytes(), vec![]));
        // A credential signed by someone else can't be smuggled into a valid list.
        let rogue_cred = DeviceCredential::issue(&imposter, &phone.public(), "rogue", 1);
        let list2 = DeviceList::signed(&account, 2, 0, vec![phone.public().node_id_bytes()], vec![]);
        assert!(!alice.ingest_device_roster(account.public().to_bytes(), list2.to_bytes(), vec![rogue_cred.to_bytes()]));
        // Rollback defense: after storing v3, a v2 replay is rejected.
        let v3 = DeviceList::signed(&account, 3, 0, vec![phone.public().node_id_bytes()], vec![]);
        assert!(alice.ingest_device_roster(account.public().to_bytes(), v3.to_bytes(), vec![cred.to_bytes()]));
        let stale = DeviceList::signed(&account, 2, 0, vec![], vec![]);
        assert!(!alice.ingest_device_roster(account.public().to_bytes(), stale.to_bytes(), vec![]));

        // Roster survives an export/import round-trip (so restarts keep it, without re-rotating epochs).
        let v5 = DeviceList::signed(&account, 5, 0, vec![phone.public().node_id_bytes()], vec![]);
        let s = HavenSocial::new([6u8; 32].to_vec()).unwrap();
        s.add_contact_bundle(DEFAULT_CIRCLE.to_string(), account.public().to_bytes()).unwrap(); // member → export resolves the account bundle
        assert!(s.ingest_device_roster(account.public().to_bytes(), v5.to_bytes(), vec![cred.to_bytes()]));
        let reloaded = HavenSocial::new([6u8; 32].to_vec()).unwrap();
        reloaded.import_state(s.export_state());
        let v4 = DeviceList::signed(&account, 4, 0, vec![], vec![]);
        assert!(!reloaded.ingest_device_roster(account.public().to_bytes(), v4.to_bytes(), vec![]),
                "the restored v5 roster makes a v4 replay stale → it round-tripped");
    }

    /// End-to-end: a member's AUTHORIZED linked device receives the circle's content, and REVOKING it
    /// cuts it off from everything posted afterward. This is "revocable device linking" working.
    #[test]
    fn linked_device_receives_then_revocation_cuts_it_off() {
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let bob_phone = HavenSocial::new([22u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();

        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        bob_phone.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap(); // phone verifies Alice's commits

        let bob_acct_id = Identity::from_seed(&[2u8; 32]).public().node_id_bytes().to_vec();
        let phone_id = Identity::from_seed(&[22u8; 32]).public().node_id_bytes().to_vec();
        let acct_cred = crate::multidevice::issue_device_credential([2u8; 32].to_vec(), bob.my_bundle(), "bob-primary".into(), 0).unwrap();
        let phone_cred = crate::multidevice::issue_device_credential([2u8; 32].to_vec(), bob_phone.my_bundle(), "bob-phone".into(), 1).unwrap();

        // Bob's roster v1 authorizes his account + his phone. Alice learns it.
        let v1 = crate::multidevice::sign_device_list([2u8; 32].to_vec(), 1, 0, vec![bob_acct_id.clone(), phone_id.clone()], vec![]).unwrap();
        assert!(bob.set_my_device_roster(v1.clone(), vec![acct_cred.clone(), phone_cred.clone()]));
        assert!(alice.ingest_device_roster(bob.my_bundle(), v1, vec![acct_cred.clone(), phone_cred.clone()]));

        // Alice posts → her key commit seals to Bob's phone too → the phone receives it.
        let _ = alice.post(cid.clone(), "before revoke".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync(&alice, &bob_phone, &cid);
        let feed = bob_phone.feed(cid.clone(), 2_000, None);
        assert_eq!(feed.len(), 1, "linked device received the post");
        assert_eq!(feed[0].body, "before revoke");

        // Bob REVOKES the phone (roster v2: phone moved to revoked). Alice learns it (rotating her epoch).
        let v2 = crate::multidevice::sign_device_list([2u8; 32].to_vec(), 2, 1, vec![bob_acct_id], vec![phone_id]).unwrap();
        assert!(alice.ingest_device_roster(bob.my_bundle(), v2, vec![acct_cred]));

        // Alice posts again → her NEW key commit is sealed only to the remaining devices; the revoked
        // phone is not a recipient, so it can't learn the new epoch key and never sees this post.
        let _ = alice.post(cid.clone(), "after revoke".into(), vec![], None, None, false, false, 3_000).unwrap();
        sync(&alice, &bob_phone, &cid);
        let feed2 = bob_phone.feed(cid.clone(), 4_000, None);
        assert!(feed2.iter().all(|m| m.body != "after revoke"),
                "REVOKED device must not receive anything posted after revocation");
    }

    #[test]
    fn device_identity_dual_opens_old_account_and_new_device_sealed() {
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // (1) No device key yet → Alice's post is account-sealed; Bob opens it via the account key.
        alice.post(cid.clone(), "old account-sealed".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync(&alice, &bob, &cid);
        assert!(bob.feed(cid.clone(), 2_000, None).iter().any(|m| m.body == "old account-sealed"),
                "account-sealed content opens via the account key");

        // (2) Bob adopts his DEVICE key + self-registers; his roster reaches Alice (rides the sync bundle).
        assert!(bob.use_device_identity([99u8; 32].to_vec()));
        assert_ne!(bob.my_device_node_hex(), hex(&Identity::from_seed(&[2u8; 32]).public().node_id_bytes()),
                   "device transport id must differ from the account id");
        assert!(!bob.register_device(bob.my_device_bundle(), "bob-mac".into(), 1).is_empty());
        sync(&bob, &alice, &cid);

        // (3) Alice's new post now seals to Bob's DEVICE bundle; Bob opens it with his device key —
        //     while the older account-sealed post is STILL readable (dual-open).
        alice.post(cid.clone(), "new device-sealed".into(), vec![], None, None, false, false, 3_000).unwrap();
        sync(&alice, &bob, &cid);
        let feed = bob.feed(cid.clone(), 4_000, None);
        assert!(feed.iter().any(|m| m.body == "new device-sealed"),
                "device-sealed content opens via the device key (Option 1)");
        assert!(feed.iter().any(|m| m.body == "old account-sealed"),
                "dual-open keeps older account-sealed content readable");
    }

    /// Seed-drop S1 receive verifier, end-to-end over the FFI: a contact's AUTHORIZED device signs an
    /// event on the account's behalf (sender = device, author = account) and the peer ACCEPTS it by
    /// chaining the device→account credential through the verified roster; an event signed by a device
    /// with no valid credential is NOT accepted. (No device *authors* under its device key in this
    /// release — the test crafts device-signed content to prove the verifier that must ship first.)
    #[test]
    fn receive_verifier_accepts_device_signed_event_rejects_uncredentialed() {
        use haven_p2p::device::{DeviceCredential, DeviceList};
        let cid = DEFAULT_CIRCLE.to_string();
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = Identity::from_seed(&[2u8; 32]); // a contact account
        let bob_dev = Identity::from_seed(&[77u8; 32]); // an authorized device of Bob
        let rogue = Identity::from_seed(&[88u8; 32]); // a device with NO credential in Bob's roster

        // Alice knows Bob, and learns Bob's roster: his account + his authorized device.
        alice.add_contact_bundle(cid.clone(), bob.public().to_bytes()).unwrap();
        let list = DeviceList::signed(
            &bob, 1, 0,
            vec![bob.public().node_id_bytes(), bob_dev.public().node_id_bytes()],
            vec![],
        );
        let creds = vec![
            DeviceCredential::issue(&bob, &bob.public(), "bob-primary", 0).to_bytes(),
            DeviceCredential::issue(&bob, &bob_dev.public(), "bob-mac", 1).to_bytes(),
        ];
        assert!(alice.ingest_device_roster(bob.public().to_bytes(), list.to_bytes(), creds));

        // Bob's key commit teaches Alice the epoch key (commits stay account-signed this release). Sealed to
        // Alice's account; committer is Bob (a circle member), so Alice opens it and stores it under Bob's account.
        let epoch = 0u64;
        let key = new_epoch_key();
        let secret = new_circle_secret();
        let alice_pub = Identity::from_seed(&[1u8; 32]).public();
        let commit = seal_key_commit(&bob, &[alice_pub], &cid, epoch, &key, &secret).unwrap();
        assert!(alice.receive(cid.clone(), tagged(TAG_KEY_COMMIT, &commit.to_bytes())).unwrap());

        // ACCEPT: a device-signed event whose author is Bob's account and whose signer is Bob's credentialed device.
        let ev = Event::new(&bob.public().node_id_bytes(), 100, EventKind::Message { body: "from bob's mac".into() });
        let env = seal_event_in_epoch(&bob_dev, &cid, epoch, &key, &ev).unwrap();
        assert!(alice.receive(cid.clone(), tagged(TAG_EPOCH_EVENT, &env.to_bytes())).unwrap(),
                "device-signed event, credentialed to a member, is accepted");
        assert!(alice.feed(cid.clone(), 200, None).iter().any(|m| m.body == "from bob's mac"));

        // REJECT: same author claim, but signed by a device with no valid account credential.
        let ev2 = Event::new(&bob.public().node_id_bytes(), 101, EventKind::Message { body: "forged".into() });
        let env2 = seal_event_in_epoch(&rogue, &cid, epoch, &key, &ev2).unwrap();
        assert!(!alice.receive(cid.clone(), tagged(TAG_EPOCH_EVENT, &env2.to_bytes())).unwrap(),
                "an uncredentialed signer is not accepted");
        assert!(alice.feed(cid.clone(), 200, None).iter().all(|m| m.body != "forged"));
    }

    /// Formal-model finding P4 (docs/formal): a key commit and an event are bound to the circle they
    /// were SEALED for. A member of two circles must not be able to copy a genuine commit + post from
    /// circle A into circle B's mailbox and have a shared member file the key — and then the post —
    /// under circle B. Before the check, both were accepted: the post surfaced in the wrong circle.
    #[test]
    fn commit_and_event_replayed_into_another_circle_are_rejected() {
        let circle_a = DEFAULT_CIRCLE.to_string();
        let circle_b = "circle-b".to_string();
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = Identity::from_seed(&[2u8; 32]);
        alice.create_circle(circle_b.clone(), "B".into());
        alice.add_contact_bundle(circle_a.clone(), bob.public().to_bytes()).unwrap();
        alice.add_contact_bundle(circle_b.clone(), bob.public().to_bytes()).unwrap();

        // Bob's genuine commit + post, sealed for circle A.
        let epoch = 0u64;
        let key = new_epoch_key();
        let secret = new_circle_secret();
        let alice_pub = Identity::from_seed(&[1u8; 32]).public();
        let commit = seal_key_commit(&bob, &[alice_pub], &circle_a, epoch, &key, &secret).unwrap();
        let ev = Event::new(&bob.public().node_id_bytes(), 100, EventKind::Message { body: "for circle A only".into() });
        let env = seal_event_in_epoch(&bob, &circle_a, epoch, &key, &ev).unwrap();
        let commit_wire = tagged(TAG_KEY_COMMIT, &commit.to_bytes());
        let event_wire = tagged(TAG_EPOCH_EVENT, &env.to_bytes());

        // Replayed into circle B first (the attack): neither may be applied there.
        assert!(!alice.receive(circle_b.clone(), commit_wire.clone()).unwrap_or(false),
                "a commit sealed for circle A must not install a key in circle B");
        assert!(!alice.receive(circle_b.clone(), event_wire.clone()).unwrap_or(false),
                "an event sealed for circle A must not be accepted into circle B");
        assert!(alice.feed(circle_b.clone(), 200, None).iter().all(|m| m.body != "for circle A only"),
                "circle A's post must not surface in circle B");

        // Delivered where they belong, both still work — the check costs honest traffic nothing.
        assert!(alice.receive(circle_a.clone(), commit_wire).unwrap());
        assert!(alice.receive(circle_a.clone(), event_wire).unwrap());
        assert!(alice.feed(circle_a.clone(), 200, None).iter().any(|m| m.body == "for circle A only"));
        assert!(alice.feed(circle_b.clone(), 200, None).iter().all(|m| m.body != "for circle A only"));
    }

    /// Envelope sender hexes of the epoch EVENTS in an outgoing sync bundle (tag 0x02).
    fn epoch_event_senders(bundle: &[Vec<u8>]) -> Vec<String> {
        bundle
            .iter()
            .filter(|e| e.first() == Some(&TAG_EPOCH_EVENT))
            .filter_map(|e| EpochEnvelope::from_bytes(&e[1..]).ok())
            .map(|env| env.sender_hex())
            .collect()
    }
    /// Envelope sender hexes of the KEY COMMITS in an outgoing sync bundle (tag 0x03).
    fn key_commit_senders(bundle: &[Vec<u8>]) -> Vec<String> {
        bundle
            .iter()
            .filter(|e| e.first() == Some(&TAG_KEY_COMMIT))
            .filter_map(|e| SealedEnvelope::from_bytes(&e[1..]).ok())
            .map(|env| env.sender_hex())
            .collect()
    }
    /// Sign a v1 roster {account, device} for `seed`'s account and install it locally; returns the wire +
    /// creds so a peer can ingest the same. `dev_seed` is the adopted device key's seed.
    fn install_two_device_roster(
        s: &HavenSocial,
        seed: [u8; 32],
        dev_seed: [u8; 32],
    ) -> (Vec<u8>, Vec<Vec<u8>>) {
        let acct_id = Identity::from_seed(&seed).public().node_id_bytes().to_vec();
        let dev_id = Identity::from_seed(&dev_seed).public().node_id_bytes().to_vec();
        let acct_cred =
            crate::multidevice::issue_device_credential(seed.to_vec(), s.my_bundle(), "primary".into(), 0).unwrap();
        let dev_cred =
            crate::multidevice::issue_device_credential(seed.to_vec(), s.my_device_bundle(), "device".into(), 1).unwrap();
        let list = crate::multidevice::sign_device_list(seed.to_vec(), 1, 0, vec![acct_id, dev_id], vec![]).unwrap();
        let creds = vec![acct_cred, dev_cred];
        assert!(s.set_my_device_roster(list.clone(), creds.clone()));
        (list, creds)
    }

    /// Seed-drop S3 (SEND side), end-to-end over the FFI: once a device key is adopted, this client SIGNS
    /// its own posts AND key commits under the DEVICE key (envelope sender = device), while the event's
    /// author still binds to the ACCOUNT. A contact resolves device→account via the verified roster (S1) and
    /// attributes the opened post to the account. This is the authoring switch S1 was shipped ahead of.
    #[test]
    fn seed_drop_s3_signs_under_device_key_contact_attributes_to_account() {
        let cid = DEFAULT_CIRCLE.to_string();
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        let bob_acct_hex = hex(&Identity::from_seed(&[2u8; 32]).public().node_id_bytes());

        // BOTH adopt device keys + exchange rosters and capability markers, so Bob's circle computes as fully
        // seed-drop-capable — the precondition for device-key authoring (a partly-legacy circle stays on
        // account signing so no peer is stranded). Capability rides the roster wire, so it's delivered by a
        // sync, not by direct ingest.
        assert!(alice.use_device_identity([98u8; 32].to_vec()));
        assert!(bob.use_device_identity([99u8; 32].to_vec()));
        let bob_dev_hex = bob.my_device_node_hex();
        assert_ne!(bob_dev_hex, bob_acct_hex, "device transport id differs from the account id");
        let (al_list, al_creds) = install_two_device_roster(&alice, [1u8; 32], [98u8; 32]);
        let (bo_list, bo_creds) = install_two_device_roster(&bob, [2u8; 32], [99u8; 32]);
        assert!(alice.ingest_device_roster(bob.my_bundle(), bo_list, bo_creds));
        assert!(bob.ingest_device_roster(alice.my_bundle(), al_list, al_creds));
        sync(&alice, &bob, &cid); // Alice's capability marker → Bob (his circle is now fully capable)

        // Bob posts. His OUTGOING bundle is signed under the DEVICE key: both the epoch event and the key
        // commit carry sender = Bob's device id, never his account id. (Pre-S3 these were account-signed.)
        bob.post(cid.clone(), "hello from bob's mac".into(), vec![], None, None, false, false, 1_000).unwrap();
        let bundle = bob.sync_envelopes(cid.clone());
        let ev_senders = epoch_event_senders(&bundle);
        let commit_senders = key_commit_senders(&bundle);
        assert!(!ev_senders.is_empty(), "bundle carries the posted event");
        assert!(ev_senders.iter().all(|s| *s == bob_dev_hex),
                "S3: events are signed under the DEVICE key, not the account key");
        assert!(!commit_senders.is_empty() && commit_senders.iter().all(|s| *s == bob_dev_hex),
                "S3: the key commit is also signed under the DEVICE key");

        // Alice opens the device-signed post and attributes it to Bob's ACCOUNT (author binds to account).
        sync(&bob, &alice, &cid);
        let feed = alice.feed(cid.clone(), 2_000, None);
        let post = feed.iter().find(|m| m.body == "hello from bob's mac").expect("alice opens the device-signed post");
        assert_eq!(post.author_short, short(&bob_acct_hex), "authorship binds to the ACCOUNT…");
        assert_ne!(post.author_short, short(&bob_dev_hex), "…not to the signing device");
    }

    /// Seed-drop S5 GATE, end-to-end: with retirement OFF (the shipping default) a circle keeps today's
    /// dual-seal, so an opener holding ONLY the account key still reads. Flip retirement ON in a
    /// fully-capable circle and the bare account key is dropped — the same account-only opener is cut off,
    /// while the device opens fine. This is the switch that makes a revoked device's account seed useless.
    #[test]
    fn seed_drop_s5_gate_drops_account_key_only_when_retire_on_and_fully_capable() {
        let cid = DEFAULT_CIRCLE.to_string();
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap(); // Bob's DEVICE (adopts a device key)
        // Two FRESH account-only witnesses (same account as Bob, NO device key), one per era. Fresh matters:
        // the gate governs who can OBTAIN an epoch key, so a witness that already learned the key under
        // dual-seal would keep opening the same epoch — the cut-off only bites a witness that never held it.
        let acct_off = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let acct_on = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        acct_off.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        acct_on.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // Both real participants adopt device keys + rosters so the circle can compute as fully capable.
        assert!(alice.use_device_identity([98u8; 32].to_vec()));
        assert!(bob.use_device_identity([99u8; 32].to_vec()));
        let (al_list, al_creds) = install_two_device_roster(&alice, [1u8; 32], [98u8; 32]);
        // Bob's FULLY-UPGRADED roster authorizes ONLY his device bundle, NOT his bare account id: in a
        // retired circle the account is the pinned contact id + roster signer, never a content recipient.
        // That is what lets the gate's drop path (which seals to authorized bundles) exclude a seed-only
        // holder — while a roster still listing the account would keep sealing to it.
        let bob_dev_id = Identity::from_seed(&[99u8; 32]).public().node_id_bytes().to_vec();
        let bob_dev_cred = crate::multidevice::issue_device_credential([2u8; 32].to_vec(), bob.my_device_bundle(), "device".into(), 1).unwrap();
        let bo_list = crate::multidevice::sign_device_list([2u8; 32].to_vec(), 1, 0, vec![bob_dev_id], vec![]).unwrap();
        let bo_creds = vec![bob_dev_cred];
        assert!(bob.set_my_device_roster(bo_list.clone(), bo_creds.clone()));
        assert!(bob.ingest_device_roster(alice.my_bundle(), al_list, al_creds));
        assert!(alice.ingest_device_roster(bob.my_bundle(), bo_list, bo_creds));
        // Deliver Bob's roster to Alice via SYNC so the capability trailer rides along and Alice marks Bob
        // seed-drop-capable (the gate's all-present-positive input); direct ingest carries no trailer.
        sync(&bob, &alice, &cid); // carries Bob's roster-wire trailer → alice.seed_drop_capable += bob

        // (1) Retirement OFF (default): dual-seal. A fresh account-only witness obtains the key and reads.
        alice.set_seed_drop_retire(false);
        alice.post(cid.clone(), "dual-seal era".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync(&alice, &acct_off, &cid);
        assert!(acct_off.feed(cid.clone(), 2_000, None).iter().any(|m| m.body == "dual-seal era"),
                "with the gate OFF, the account key still opens content (backwards compatible)");

        // (2) Retirement ON + fully capable: the bare account key is dropped, so the fresh account-only
        //     witness never obtains the epoch key and is cut off; the authorized DEVICE still reads. This is
        //     the cryptographic retirement of the account seal — a revoked device's seed becomes useless.
        alice.set_seed_drop_retire(true);
        alice.post(cid.clone(), "device-only era".into(), vec![], None, None, false, false, 3_000).unwrap();
        sync(&alice, &acct_on, &cid); // fresh witness only ever sees the device-only commit
        sync(&alice, &bob, &cid);
        assert!(acct_on.feed(cid.clone(), 4_000, None).iter().all(|m| m.body != "device-only era"),
                "gate ON in a fully-capable circle: an account-only key can no longer obtain the epoch key");
        assert!(bob.feed(cid.clone(), 4_000, None).iter().any(|m| m.body == "device-only era"),
                "the authorized DEVICE still opens it");
    }

    /// Trap-B guard (own-device convergence under device-key commits): two of Bob's devices each author AND
    /// commit under their OWN device key. Each must resolve the other's device→Bob's account and converge
    /// the epoch key into its own-device slot — otherwise a sibling's device-committed key lands in a peer
    /// slot the read path never consults, and sibling content buffers forever.
    #[test]
    fn seed_drop_own_device_content_converges_under_device_key_commits() {
        let cid = DEFAULT_CIRCLE.to_string();
        let mac = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let phone = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        assert!(mac.use_device_identity([99u8; 32].to_vec()));
        assert!(phone.use_device_identity([88u8; 32].to_vec()));

        // Both install the SAME roster listing Bob's account + BOTH devices, so each resolves the sibling
        // device to Bob's account locally (no exchange needed — identical own roster).
        let acct_id = Identity::from_seed(&[2u8; 32]).public().node_id_bytes().to_vec();
        let mac_id = Identity::from_seed(&[99u8; 32]).public().node_id_bytes().to_vec();
        let phone_id = Identity::from_seed(&[88u8; 32]).public().node_id_bytes().to_vec();
        let mac_cred = crate::multidevice::issue_device_credential([2u8; 32].to_vec(), mac.my_device_bundle(), "mac".into(), 1).unwrap();
        let phone_cred = crate::multidevice::issue_device_credential([2u8; 32].to_vec(), phone.my_device_bundle(), "phone".into(), 2).unwrap();
        let acct_cred = crate::multidevice::issue_device_credential([2u8; 32].to_vec(), mac.my_bundle(), "primary".into(), 0).unwrap();
        let list = crate::multidevice::sign_device_list([2u8; 32].to_vec(), 1, 0, vec![acct_id, mac_id, phone_id], vec![]).unwrap();
        let creds = vec![acct_cred, mac_cred, phone_cred];
        assert!(mac.set_my_device_roster(list.clone(), creds.clone()));
        assert!(phone.set_my_device_roster(list, creds));

        // Each posts under its OWN device key. Storing a roster rotates the epoch (verify_and_store_roster),
        // so both minted independent epoch keys and must converge on the numerically-larger one; convergence
        // takes a few bidirectional rounds (each device re-seals its events under the agreed key on its next
        // bundle) — exactly the own-device sync production runs continuously. Trap-B is what makes this
        // converge AT ALL: a sibling's device-signed commit must land in the own-device key slot, not a peer
        // slot the read path never consults — if it didn't, no number of rounds would ever open the content.
        mac.post(cid.clone(), "from the mac".into(), vec![], None, None, false, false, 1_000).unwrap();
        phone.post(cid.clone(), "from the phone".into(), vec![], None, None, false, false, 3_000).unwrap();
        for _ in 0..4 {
            sync(&mac, &phone, &cid);
            sync(&phone, &mac, &cid);
        }

        let pf = phone.feed(cid.clone(), 5_000, None);
        let mf = mac.feed(cid.clone(), 5_000, None);
        let seen = pf.iter().find(|m| m.body == "from the mac").expect("phone opens the mac's device-signed post");
        assert!(seen.is_me, "own-account content reads as mine on the sibling device");
        assert!(pf.iter().any(|m| m.body == "from the phone"), "phone sees its own post");
        assert!(mf.iter().any(|m| m.body == "from the mac"), "mac opens the phone→converged content");
        assert!(mf.iter().any(|m| m.body == "from the phone"), "mac sees its own post — siblings converge");
    }

    /// A pre-seed-drop (legacy) peer is unaffected by the new capability marker: the profile/roster still
    /// carry the same fields, posts still flow (the dual-seal account-key path is untouched — the gate is
    /// OFF), and a forged/absent marker reads as legacy (0), never as a downgrade.
    #[test]
    fn legacy_peer_unaffected_by_seed_drop_marker() {
        let cid = DEFAULT_CIRCLE.to_string();
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        // Profile: same name reads back (additive), the signed marker is observed as v1, a forged marker is 0.
        let prof = alice.my_signed_profile("Alice".into(), "bio".into(), "".into(), "".into(), "".into());
        assert_eq!(bob.verify_profile(alice.my_bundle(), prof.clone()).as_deref(), Some("Alice"));
        assert_eq!(bob.profile_seed_drop_version(alice.my_bundle(), prof.clone()), 1, "signed marker is observed");
        let mut forged = prof.clone();
        let l = forged.len() - 1;
        forged[l] ^= 0xff;
        assert_eq!(bob.profile_seed_drop_version(alice.my_bundle(), forged), 0,
                   "a forged marker is ignored (absence-safe, never a downgrade)");

        // Zero behavior change: posts still flow (the account-key seal is intact, gate OFF).
        alice.post(cid.clone(), "hello".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync(&alice, &bob, &cid);
        assert!(bob.feed(cid.clone(), 2_000, None).iter().any(|m| m.body == "hello"),
                "a peer that never acts on the marker still receives everything");

        // Roster wire is additive: it carries the signed capability trailer, yet the roster fields decode
        // unchanged and the peer still ingests it.
        assert!(!alice.register_device(alice.my_bundle(), "alice-primary".into(), 0).is_empty());
        let wire = alice.my_device_roster_wire();
        assert_eq!(wire.first(), Some(&TAG_DEVICE_ROSTER));
        let (_a, _list, _creds, trailer) = decode_roster(&wire[1..]).expect("new roster decodes");
        assert!(!trailer.is_empty(), "a seed-drop build's roster carries the signed capability trailer");
        assert!(bob.ingest_roster_wire(wire), "peer ingests the roster despite the trailer (additive)");
    }

    /// TreeKEM M0: the `ml` capability marker rides the SAME signed profile as `sd` and is just as
    /// additive — a profile carrying BOTH markers verifies and the feed still flows, a forged profile
    /// marks nothing, and a legacy (marker-less) card still parses with nothing learned (absence is
    /// never a downgrade). Mirrors `legacy_peer_unaffected_by_seed_drop_marker`.
    #[test]
    fn legacy_peer_unaffected_by_mls_marker() {
        let cid = DEFAULT_CIRCLE.to_string();
        let alice = HavenSocial::new([81u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([82u8; 32].to_vec()).unwrap();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        let alice_id = HavenId::from_bytes(&alice.my_bundle()).unwrap().node_id_bytes();

        // Self-seeding: this build advertises `ml`, so my own account counts as capable from birth
        // (a circle containing me could otherwise never compute as fully MLS-capable).
        assert!(alice.state.lock().unwrap().mls_capable.contains(&alice_id));
        assert!(!bob.state.lock().unwrap().mls_capable.contains(&alice_id), "peers start unknown");

        // The signed card carries BOTH markers inside the one account-signed payload (round-trip:
        // what `my_signed_profile` embeds is what a verifier reads back).
        let prof = alice.my_signed_profile("Alice".into(), "bio".into(), "".into(), "".into(), "".into());
        let sig_len = u32::from_le_bytes(prof[..4].try_into().unwrap()) as usize;
        let card: serde_json::Value = serde_json::from_slice(&prof[4 + sig_len..]).unwrap();
        assert_eq!(card.get("ml").and_then(|x| x.as_u64()), Some(MLS_VERSION as u64), "`ml` rides the signed payload");
        assert_eq!(card.get("sd").and_then(|x| x.as_u64()), Some(1), "`sd` still rides beside it");

        // FORGED/tampered first: a flipped byte fails signature verification, so NOTHING is learned —
        // the marker only counts when the profile signature verifies.
        let mut forged = prof.clone();
        let l = forged.len() - 1;
        forged[l] ^= 0xff;
        assert_eq!(bob.profile_seed_drop_version(alice.my_bundle(), forged), 0);
        assert!(!bob.state.lock().unwrap().mls_capable.contains(&alice_id),
                "a forged profile must not mark the account mls-capable");

        // The genuine both-marker profile: existing callers see the same card and the same `sd`
        // version as before (zero behavior change), and the account is now learned mls-capable.
        assert_eq!(bob.verify_profile(alice.my_bundle(), prof.clone()).as_deref(), Some("Alice"),
                   "a profile carrying `ml` still parses on the current parser");
        assert_eq!(bob.profile_seed_drop_version(alice.my_bundle(), prof.clone()), 1,
                   "the returned `sd` version is untouched by the new marker");
        assert!(bob.state.lock().unwrap().mls_capable.contains(&alice_id));
        assert!(bob.state.lock().unwrap().seed_drop_capable.contains(&alice_id));

        // LEGACY-shaped card (an older build: no `sd`, no `ml`) — signed by the real account key. It
        // still parses, and a fresh observer learns NO capability from it: absence is never information.
        let legacy_payload = serde_json::json!({ "n": "OldAlice", "b": "", "l": "" }).to_string();
        let legacy_sig = alice.state.lock().unwrap().me_secret.as_ref().unwrap().sign(&profile_signing_bytes(legacy_payload.as_bytes()));
        let mut legacy = (legacy_sig.len() as u32).to_le_bytes().to_vec();
        legacy.extend_from_slice(&legacy_sig);
        legacy.extend_from_slice(legacy_payload.as_bytes());
        let carol = HavenSocial::new([83u8; 32].to_vec()).unwrap();
        assert_eq!(carol.verify_profile(alice.my_bundle(), legacy.clone()).as_deref(), Some("OldAlice"),
                   "a legacy-shaped profile still parses");
        assert_eq!(carol.profile_seed_drop_version(alice.my_bundle(), legacy), 0);
        assert!(!carol.state.lock().unwrap().mls_capable.contains(&alice_id),
                "an absent marker is legacy, never a downgrade — and never an upgrade either");

        // Zero behavior change end-to-end: after the both-marker profile was ingested, posts still flow.
        alice.post(cid.clone(), "hello-ml".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync(&alice, &bob, &cid);
        assert!(bob.feed(cid.clone(), 2_000, None).iter().any(|m| m.body == "hello-ml"),
                "a peer that ingested a profile carrying both markers still receives everything");
    }

    /// Wall clock in unix millis. The purge tests must use REAL timestamps: the automatic
    /// sender-expiry sweep in `epoch_sync_bundle_inner` runs against the wall clock, so a post
    /// stamped 1970 with a retention would be swept before the test ever exercised the interesting
    /// path.
    fn wall_ms() -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as u64
    }

    /// Sealed EVENTS in a bundle (excludes the roster + key-commit envelopes that ride along).
    fn epoch_event_count(envs: &[Vec<u8>]) -> usize {
        envs.iter().filter(|e| e.first() == Some(&TAG_EPOCH_EVENT)).count()
    }

    /// A video post waiting to be playable was handed to friends anyway by the next sync, and
    /// notified them of something they could not watch.
    #[test]
    fn a_held_post_stays_out_of_everything_a_friend_is_sent() {
        with_clock_advanced(0, || {
        let alice = HavenSocial::new([72u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([73u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        let now = wall_ms();
        alice.post(cid.clone(), "ready".into(), vec![], None, None, false, false, now).unwrap();
        alice.post(cid.clone(), "still uploading".into(), vec![], None, None, false, false, now + 1).unwrap();
        let held = alice.feed(cid.clone(), now + 10, None).iter().find(|m| m.body == "still uploading").unwrap().id.clone();
        alice.set_held_events(vec![held]);

        for bundle in [
            alice.sync_envelopes(cid.clone()),
            alice.sync_envelopes_page(cid.clone(), 0, 50),
            alice.export_recent_envelopes(cid.clone(), 40),
        ] {
            assert_eq!(epoch_event_count(&bundle), 1, "only the finished post travels");
            for env in bundle { let _ = bob.receive(cid.clone(), env); }
        }
        let said: Vec<String> = bob.feed(cid.clone(), now + 10, None).into_iter().map(|m| m.body).collect();
        assert_eq!(said, vec!["ready".to_string()]);
        assert_eq!(alice.export_history_page(cid.clone(), 0, 50).events, 2, "my own devices have it");

        alice.set_held_events(vec![]);
        for env in alice.sync_envelopes(cid.clone()) { let _ = bob.receive(cid.clone(), env); }
        assert_eq!(bob.feed(cid.clone(), now + 10, None).len(), 2, "released, it arrives like any other");
        });
    }

    #[test]
    fn a_circle_blob_reports_its_sender_only_when_the_signature_proves_it() {
        let alice = HavenSocial::new([75u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([76u8; 32].to_vec()).unwrap();
        let mallory = HavenSocial::new([77u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        for (x, y) in [(&alice, &bob), (&alice, &mallory), (&bob, &mallory)] {
            x.add_contact_bundle(cid.clone(), y.my_bundle()).unwrap();
            y.add_contact_bundle(cid.clone(), x.my_bundle()).unwrap();
        }
        let now = wall_ms();
        for (i, s) in [&alice, &bob, &mallory].into_iter().enumerate() {
            s.post(cid.clone(), "hi".into(), vec![], None, None, false, false, now + i as u64).unwrap();
        }
        for (x, y) in [(&alice, &bob), (&mallory, &bob), (&bob, &alice), (&bob, &mallory)] {
            sync(x, y, &cid);
        }
        let alice_hex = alice.my_node_hex();
        let genuine = alice.seal_circle_media(cid.clone(), b"relay-announce".to_vec()).unwrap();
        assert_eq!(bob.open_circle_media_sender(cid.clone(), genuine).unwrap().sender_hex, alice_hex);

        // Mallory seals under the circle key and writes Alice into the (unsigned) header field.
        let mut forged = mallory.seal_circle_media(cid.clone(), b"relay-announce".to_vec()).unwrap();
        assert_eq!((&forged[..4], forged[4]), (&b"HVE1"[..], 32u8), "binary envelope layout");
        forged[5..37].copy_from_slice(&decode_hex32(&alice_hex).unwrap());
        let opened = bob.open_circle_media_sender(cid.clone(), forged).expect("circle content still opens via the epoch entry");
        assert_eq!(opened.data, b"relay-announce");
        assert_eq!(opened.sender_hex, "", "the forged sender is not reported");
    }

    #[test]
    fn sealed_state_round_trips_an_exported_engine() {
        let a = HavenSocial::new([74u8; 32].to_vec()).unwrap();
        a.post(DEFAULT_CIRCLE.into(), "kept".into(), vec![], None, None, false, false, wall_ms()).unwrap();
        let plain = a.export_state();
        assert!(!state_is_sealed(plain.clone()), "legacy plaintext is recognised");
        let key = vec![9u8; 32];
        let sealed = seal_state(key.clone(), plain.clone()).unwrap();
        assert!(state_is_sealed(sealed.clone()));
        assert_eq!(open_state(key.clone(), sealed.clone()).as_deref(), Some(plain.as_slice()));
        assert!(open_state(vec![8u8; 32], sealed.clone()).is_none(), "wrong key");
        let mut t = sealed.clone();
        let last = t.len() - 1;
        t[last] ^= 1;
        assert!(open_state(key.clone(), t).is_none(), "tampered");
        assert!(open_state(key.clone(), plain).is_none(), "plaintext is not sealed state");
        assert!(seal_state(vec![1u8; 16], vec![]).is_err(), "short key refused");
        assert!(open_state(vec![1u8; 16], sealed).is_none());
    }

    #[test]
    fn received_posts_lose_malformed_media_refs_but_keep_everything_else() {
        let alice = HavenSocial::new([72u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([73u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        let now = wall_ms();
        let good = format!("img_{}", "ab".repeat(32));
        let media: Vec<String> = vec![
            good.clone(), "../x".into(), "/etc/passwd".into(), "a/../../b".into(), "..\\x".into(),
            "".into(), format!("img_{}", "a".repeat(300)), format!("thumb:{good}:../t"), "geo:1,2,x".into(),
        ];
        alice.post(cid.clone(), "still here".into(), media, None, None, false, false, now).unwrap();
        sync(&alice, &bob, &cid);
        let feed = bob.feed(cid.clone(), now + 10, None);
        assert_eq!(feed.len(), 1, "the event itself is kept");
        assert_eq!(feed[0].body, "still here");
        assert_eq!(feed[0].media, vec![good, "geo:1,2,x".to_string()]);
    }

    #[test]
    fn history_handoff_pages_the_whole_circle_by_time_and_a_sibling_opens_every_page() {
        with_clock_advanced(0, || {
        let alice = HavenSocial::new([70u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([71u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        let now = wall_ms();
        // Alice's posts first (newer), then Bob's OLDER posts arrive after them: the events vector
        // is in arrival order, not time order — a positional "newest N" would page wrongly.
        for i in 0..5u64 {
            alice.post(cid.clone(), format!("alice-{i}"), vec![], None, None, false, false, now + 10_000 + i).unwrap();
        }
        // A timestamp tie that a page boundary would otherwise split.
        alice.post(cid.clone(), "alice-tie-a".into(), vec![], None, None, false, false, now + 20_000).unwrap();
        alice.post(cid.clone(), "alice-tie-b".into(),
                   vec!["i:photo-b".into(), "thumb:i:photo-b:i:thumb-b".into()], None, None, false, false, now + 20_000).unwrap();
        for i in 0..4u64 {
            bob.post(cid.clone(), format!("bob-{i}"), vec![], None, None, false, false, now + i).unwrap();
        }
        sync(&bob, &alice, &cid);
        let total = epoch_event_count(&alice.export_recent_envelopes(cid.clone(), 0));
        assert_eq!(total, 11);

        // Page it three at a time, newest first, the way the handoff does.
        let alice_phone2 = HavenSocial::new([70u8; 32].to_vec()).unwrap();   // same account, new device
        let mut before = 0u64;
        let mut seen = 0usize;
        let mut last_oldest = u64::MAX;
        let mut media_seen: Vec<String> = Vec::new();
        loop {
            let page = alice.export_history_page(cid.clone(), before, 3);
            if page.events == 0 { break; }
            assert_eq!(epoch_event_count(&page.envelopes), page.events as usize);
            assert!(page.oldest_ms < last_oldest, "pages walk strictly backwards in time");
            last_oldest = page.oldest_ms;
            seen += page.events as usize;
            media_seen.extend(page.media_refs.clone());
            for env in page.envelopes { let _ = alice_phone2.receive(cid.clone(), env); }
            before = page.oldest_ms;
        }
        assert_eq!(seen, total, "every event lands on exactly one page — the tie is not split");
        assert_eq!(media_seen, vec!["i:photo-b".to_string(), "thumb:i:photo-b:i:thumb-b".to_string()],
                   "a page names the media its events carry, markers included, exactly once");

        // The new device holds everything, friends' posts included, each still authored as its author.
        let feed = alice_phone2.feed(cid.clone(), now + 60_000, None);
        for body in ["alice-0", "alice-4", "alice-tie-a", "alice-tie-b", "bob-0", "bob-3"] {
            assert!(feed.iter().any(|m| m.body == body), "missing {body}");
        }
        assert_eq!(feed.len(), 11);
        });
    }

    #[test]
    fn sender_retention_purges_the_post_its_orphans_and_the_bundles() {
        // Bundle building auto-purges against the GLOBAL test clock, and this test keeps a live
        // 10s retention across several bundle builds — hold the skew lock (zero skew) so a
        // parallel clock-advancing test can't expire the post mid-setup.
        with_clock_advanced(0, || {
        let alice = HavenSocial::new([60u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([61u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        let now = wall_ms();
        // "vanishes" carries a 10s sender expiry + a media ref; "stays" has no retention (control).
        alice.post(cid.clone(), "vanishes".into(), vec!["img_ref-a".into()], None, Some(10), false, false, now).unwrap();
        alice.post(cid.clone(), "stays".into(), vec![], None, None, false, false, now + 1).unwrap();
        sync(&alice, &bob, &cid);

        // A different member replies on the expiring post — these must go transitively with it.
        let post_id = bob.feed(cid.clone(), now + 100, None).iter().find(|m| m.body == "vanishes").unwrap().id.clone();
        bob.comment(cid.clone(), post_id.clone(), "cute!".into(), vec!["img_ref-c".into()], now + 100).unwrap();
        bob.react(cid.clone(), post_id.clone(), "❤️".into(), now + 200).unwrap();
        sync(&bob, &alice, &cid);

        let feed = alice.feed(cid.clone(), now + 500, None);
        assert_eq!(feed.len(), 2);
        let item = feed.iter().find(|m| m.body == "vanishes").unwrap();
        assert_eq!(item.comments.len(), 1);
        assert_eq!(item.reactions.len(), 1);

        // The raw log ships 4 events (2 posts + comment + reaction) before the purge, and the
        // mine-only sync bundle ships alice's 2.
        assert_eq!(epoch_event_count(&alice.export_recent_envelopes(cid.clone(), 0)), 4);
        assert_eq!(epoch_event_count(&alice.sync_envelopes(cid.clone())), 2);

        // Past the sender expiry: the post, its comment, AND its reaction leave the log; the media
        // refs of everything purged (the post's and the comment's) come back for blob GC.
        let refs = alice.purge_expired(cid.clone(), None, now + 11_000);
        assert_eq!(refs, vec!["img_ref-a".to_string(), "img_ref-c".to_string()]);
        assert_eq!(epoch_event_count(&alice.export_recent_envelopes(cid.clone(), 0)), 1, "only 'stays' still ships");
        assert_eq!(epoch_event_count(&alice.sync_envelopes(cid.clone())), 1, "expired content no longer rides sync bundles");
        let after = alice.feed(cid.clone(), now + 11_000, None);
        assert_eq!(after.len(), 1);
        assert_eq!(after[0].body, "stays");
        });
    }

    #[test]
    fn bundles_auto_drop_sender_expired_content_after_the_reseal_grace() {
        // Bundle exports purge on the ENGINE clock, which a parallel rotation test skews by days:
        // hold the shared clock guard or a "just lapsed" post can vanish mid-test (flaked 2026-09-02).
        let _clk = clock_guard();
        let alice = HavenSocial::new([62u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        let now = wall_ms();
        let grace_ms: u64 = 48 * 60 * 60 * 1000;
        // Three posts: one lapsed but INSIDE the 48h re-seal grace, one lapsed well OUTSIDE it, and a
        // fresh control.
        alice.post(cid.clone(), "just lapsed".into(), vec![], None, Some(10), false, false, now - 60_000).unwrap();
        alice.post(cid.clone(), "long gone".into(), vec![], None, Some(10), false, false, now - grace_ms - 60_000).unwrap();
        alice.post(cid.clone(), "fresh".into(), vec![], None, None, false, false, now).unwrap();

        // The app never calls purge_expired — building a bundle alone must do the purging. Only the
        // post past the GRACE leaves: the 48h window is what lets a receiver that stalled (commit lag,
        // offline) still reconcile a story from history instead of losing it the instant it lapsed.
        assert_eq!(
            epoch_event_count(&alice.sync_envelopes(cid.clone())), 2,
            "a just-lapsed post stays exportable through the 48h re-seal grace"
        );
        assert_eq!(
            epoch_event_count(&alice.export_recent_envelopes(cid.clone(), 0)), 2,
            "the post past the grace was removed from the log, not just filtered"
        );

        // The promise the VIEWER sees is unchanged: display hides expired content at the exact
        // deadline, grace or no grace. That separation is the whole point — the bytes linger only so
        // late receivers can reconcile; nobody is shown them.
        let feed = alice.feed(cid.clone(), now, None);
        assert_eq!(feed.len(), 1, "only the un-expired post is displayed");
        assert_eq!(feed[0].body, "fresh");
    }

    #[test]
    fn circle_retention_purge_honors_keep_own_posts_and_returns_media_refs() {
        let alice = HavenSocial::new([63u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([64u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        let now = wall_ms();
        // Both posts are 100s old with no sender retention; the circle's auto-delete is 50s.
        bob.post(cid.clone(), "friend's old".into(), vec!["img_ref-b".into()], None, None, false, false, now - 100_000).unwrap();
        sync(&bob, &alice, &cid);
        alice.post(cid.clone(), "my archive".into(), vec![], None, None, false, false, now - 100_000).unwrap();

        // keep-my-posts ON: the friend's stale post purges (media ref returned), mine survives.
        alice.set_keep_own_posts(true);
        let refs = alice.purge_expired(cid.clone(), Some(50), now);
        assert_eq!(refs, vec!["img_ref-b".to_string()]);
        // Read back with NO viewer filter — proves the friend's post is gone from the log while
        // mine is genuinely retained, not merely displayed.
        let feed = alice.feed(cid.clone(), now, None);
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].body, "my archive");

        // keep-my-posts OFF: the circle retention now takes my own post too.
        alice.set_keep_own_posts(false);
        let refs = alice.purge_expired(cid.clone(), Some(50), now);
        assert!(refs.is_empty(), "my post carried no media");
        assert!(alice.feed(cid.clone(), now, None).is_empty());
    }

    #[test]
    fn dm_messages_purge_under_circle_retention() {
        let alice = HavenSocial::new([65u8; 32].to_vec()).unwrap();
        let cid = "dm-test".to_string();
        alice.create_circle(cid.clone(), "DM".into());
        let now = wall_ms();
        alice.author(&cid, now - 100_000, EventKind::Message { body: "stale dm".into() }).unwrap();
        alice.author(&cid, now, EventKind::Message { body: "fresh dm".into() }).unwrap();
        assert_eq!(alice.feed(cid.clone(), now, None).len(), 2);

        // keep-my-posts must NOT shield a Message — same as the feed, the exemption is Posts-only.
        alice.set_keep_own_posts(true);
        alice.purge_expired(cid.clone(), Some(50), now);
        let feed = alice.feed(cid.clone(), now, None);
        assert_eq!(feed.len(), 1, "the stale DM is really deleted, not display-hidden");
        assert_eq!(feed[0].body, "fresh dm");
    }

    #[test]
    fn purged_event_redelivery_does_not_resurrect_it() {
        // Same live-retention-across-bundles shape as the sender-retention test: hold the skew
        // lock so a parallel clock jump can't purge the post before it's delivered.
        with_clock_advanced(0, || {
        let alice = HavenSocial::new([66u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([67u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();

        let now = wall_ms();
        let env = alice.post(cid.clone(), "ephemeral".into(), vec![], None, Some(10), false, false, now).unwrap();
        sync(&alice, &bob, &cid);
        assert_eq!(epoch_event_count(&bob.export_recent_envelopes(cid.clone(), 0)), 1);

        bob.purge_expired(cid.clone(), None, now + 11_000);
        assert_eq!(epoch_event_count(&bob.export_recent_envelopes(cid.clone(), 0)), 0, "receiver purged it too");

        // A relay/mailbox re-delivering the identical sealed event must hit the intact seen-set.
        assert!(!bob.receive(cid.clone(), env).unwrap(), "re-delivery is deduped, not resurrected");
        assert_eq!(epoch_event_count(&bob.export_recent_envelopes(cid.clone(), 0)), 0);
        });
    }

    // ── Seed-drop S4.3: seedless enrollment integration (FFI) ──────────────────────────────────
    //
    // The FFI sibling of the core proof `device.rs::s4_seedless_new_device_is_credentialed_but_cannot_
    // forge_a_roster`: drive the whole enroll handshake through the exposed wires, stand up a real seedless
    // `HavenSocial`, and prove it authors readable, ACCOUNT-attributed content in a fully-capable circle
    // while holding no account key.

    /// The GRANT half of enrollment, entirely over the enroll FFI: mint ticket → build/verify request →
    /// primary unions the device into Alice's roster + assembles the grant → seedless opens + installs it.
    /// Returns `(primary, seedless, primary_signed_roster_wire, granted_self_sync_key)`.
    fn grant_seedless(dev_seed: [u8; 32]) -> (Arc<HavenSocial>, Arc<HavenSocial>, Vec<u8>, Vec<u8>) {
        let primary = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let account_bundle = primary.my_bundle();
        let seedless = HavenSocial::new_seedless(account_bundle.clone(), dev_seed.to_vec()).unwrap();
        assert!(seedless.is_seedless() && !primary.is_seedless());
        // (1) Ticket minted by the primary.
        let primary_dev = Identity::from_seed(&[1u8; 32]).public().node_id_bytes().to_vec();
        let ticket = crate::enroll::enroll_issue_ticket(
            account_bundle, primary_dev, 1_000, vec!["https://relay.example".into()],
        ).unwrap();
        // (2) Request built by the seedless device, verified by the primary (MAC + freshness).
        let req_wire = crate::enroll::enroll_build_request(
            ticket.secret.clone(), seedless.my_device_bundle(), "Blaine's iPad".into(), 1_000,
        ).unwrap();
        let req = crate::enroll::enroll_verify_request(ticket.secret.clone(), req_wire, 1_000, 600).unwrap();
        assert_eq!(req.device_bundle, seedless.my_device_bundle());
        // (3) Primary unions the device into Alice's roster (issuing its credential + rotating epochs) and
        //     assembles the grant — credential + verbatim roster wire + sealed self-sync grant, all MAC'd.
        let alice_roster_wire = primary.register_device(req.device_bundle.clone(), req.name.clone(), 1);
        assert!(!alice_roster_wire.is_empty(), "primary emits its signed roster wire");
        let grant_wire = crate::enroll::enroll_assemble_grant(
            [1u8; 32].to_vec(), ticket.secret.clone(), req.device_bundle, "Blaine's iPad".into(), 1,
            alice_roster_wire, vec!["https://relay.example".into()],
        ).unwrap();
        // The seedless device accepts ONLY after all four checks pass; installs its verbatim roster wire.
        let grant = crate::enroll::enroll_open_grant(dev_seed.to_vec(), ticket, grant_wire).unwrap();
        assert_eq!(grant.self_sync_key.len(), 32, "a 32-byte self-sync key is granted");
        assert_eq!(grant.roster_wire.first(), Some(&TAG_DEVICE_ROSTER), "roster wire is the tagged form");
        assert!(seedless.ingest_roster_wire(grant.roster_wire.clone()), "seedless installs its own roster");
        (primary, seedless, grant.roster_wire, grant.self_sync_key)
    }

    /// Full enrollment: the grant, plus a contact (Bob) with a capable roster, returning
    /// `(primary, seedless, bob, cid, granted_self_sync_key)` with the seedless device's default circle
    /// FULLY seed-drop-capable (its S4 authoring precondition).
    fn enroll_seedless() -> (Arc<HavenSocial>, Arc<HavenSocial>, Arc<HavenSocial>, String, Vec<u8>) {
        let cid = DEFAULT_CIRCLE.to_string();
        let (primary, seedless, roster_wire, key) = grant_seedless([98u8; 32]);
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap();

        // ── Wire the circle so the seedless device's circle computes as FULLY capable ──
        // Bob adopts a device + registers, and both sides learn each other's rosters (carrying the signed
        // capability trailer). Alice's account is self-seeded capable in `new_seedless`.
        seedless.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), primary.my_bundle()).unwrap(); // Bob knows Alice's ACCOUNT
        assert!(bob.use_device_identity([99u8; 32].to_vec()));
        let bob_roster_wire = bob.register_device(bob.my_device_bundle(), "Bob's phone".into(), 0);
        // Seedless learns Bob's roster + capability (trailer); Bob learns Alice's roster (to attribute the
        // seedless device's device-signed content back to Alice's account).
        assert!(seedless.ingest_roster_wire(bob_roster_wire), "seedless learns Bob's roster + capability");
        assert!(bob.ingest_roster_wire(roster_wire), "Bob learns Alice's roster");
        (primary, seedless, bob, cid, key)
    }

    /// S4 headline (FFI): a seedless device authors in a fully-capable circle; a contact reads it and
    /// attributes it to the ACCOUNT; the seedless device's `register_device` returns empty (A1); and a
    /// forged roster for the account is rejected by the contact.
    #[test]
    fn s4_ffi_seedless_enrollment_end_to_end() {
        let (primary, seedless, bob, cid, _key) = enroll_seedless();

        // A1: a seedless device NEVER mints/re-signs a roster — the primary is the sole authority.
        assert!(seedless.register_device(seedless.my_device_bundle(), "iPad".into(), 5).is_empty(),
                "register_device returns empty on a seedless device");

        // The seedless device authors (device-signed, since its circle is fully capable) and Bob reads it,
        // ATTRIBUTED to Alice's account — the seedless device holds no account key, yet its post is the
        // account's post.
        let env = seedless.post(cid.clone(), "hi from the seedless iPad".into(), vec![], None, None, false, false, 2_000)
            .expect("seedless authors in a fully-capable circle");
        assert!(env.first() == Some(&TAG_EPOCH_EVENT));
        sync(&seedless, &bob, &cid);
        let feed = bob.feed(cid.clone(), 3_000, None);
        let item = feed.iter().find(|m| m.body == "hi from the seedless iPad")
            .expect("contact reads the seedless device's post");
        assert!(!item.is_me, "the post is Alice's, read by Bob");
        assert_eq!(item.author_short, short(&primary.my_node_hex()),
                   "attributed to the ACCOUNT, not the seedless device's transport id");

        // A forged roster — signed by an IMPOSTER, presented as Alice's — cannot move Alice's roster
        // forward on the contact (verification is anchored to Alice's pinned account bundle).
        let imposter = Identity::from_seed(&[66u8; 32]);
        let forged = DeviceList::signed(&imposter, 99, 9, vec![Identity::from_seed(&[77u8; 32]).public().node_id_bytes()], vec![]);
        assert!(!bob.ingest_device_roster(primary.my_bundle(), forged.to_bytes(), vec![]),
                "a roster not signed by the account key is rejected");
    }

    /// Own-device delivery is ORDER-INDEPENDENT. Every frame is its own stream, so the envelopes of a
    /// sync bundle arrive in any order — including an event BEFORE the key commit that opens it, at
    /// a device that already minted its own key for that epoch. Whatever order the primary's bundle
    /// reaches a freshly linked seedless device in, and whatever order that device's bundle comes
    /// back in, each ends up reading the other's post from that ONE delivery (identical bytes are
    /// never processed twice, so there is no second chance).
    #[test]
    fn s4_ffi_own_device_events_open_in_any_delivery_order() {
        let cid = DEFAULT_CIRCLE.to_string();
        // Forward, reverse, and each rotation — every envelope gets to be first and to be last.
        let orders = |n: usize| -> Vec<Vec<usize>> {
            let mut out = vec![(0..n).collect::<Vec<_>>(), (0..n).rev().collect()];
            for r in 1..n {
                out.push((0..n).map(|i| (i + r) % n).collect());
            }
            out
        };
        let has = |e: &HavenSocial, body: &str| e.feed(cid.clone(), 9_000, None).iter().any(|m| m.body == body);
        // One fresh pair per (down, up) order: the first delivery is the only one that counts.
        let exchange = |down: Option<&[usize]>, up: Option<&[usize]>| -> (usize, usize, bool, bool) {
            let (primary, seedless, _wire, _key) = grant_seedless([98u8; 32]);
            primary.post(cid.clone(), "from the primary".into(), vec![], None, None, false, false, 2_000).unwrap();
            let bundle = primary.sync_envelopes(cid.clone());
            let forward: Vec<usize> = (0..bundle.len()).collect();
            for &i in down.unwrap_or(&forward) {
                let _ = seedless.receive(cid.clone(), bundle[i].clone());
            }
            seedless.post(cid.clone(), "from the seedless device".into(), vec![], None, None, false, false, 2_500).unwrap();
            let back = seedless.sync_envelopes(cid.clone());
            let forward: Vec<usize> = (0..back.len()).collect();
            for &i in up.unwrap_or(&forward) {
                let _ = primary.receive(cid.clone(), back[i].clone());
            }
            (bundle.len(), back.len(), has(&seedless, "from the primary"), has(&primary, "from the seedless device"))
        };
        let (n_down, n_up, down_ok, up_ok) = exchange(None, None);
        assert!(down_ok && up_ok, "in-order delivery works");
        assert!(n_down >= 3 && n_up >= 3, "each bundle carries a roster, a commit and an event");
        let mut failures = vec![];
        for down in orders(n_down) {
            for up in orders(n_up) {
                let (_, _, down_ok, up_ok) = exchange(Some(&down), Some(&up));
                if !down_ok {
                    failures.push(format!("seedless never read the primary's post: down {down:?}"));
                }
                if !up_ok {
                    failures.push(format!("primary never read the seedless post: down {down:?} up {up:?}"));
                }
            }
        }
        failures.sort();
        failures.dedup();
        assert!(failures.is_empty(), "{}", failures.join("\n"));
    }

    /// F11 (FFI): the GRANTED self-sync key is exactly the account's seed-derived key, so a seedless
    /// device seals/opens the same account-state slots as the primary — self-sync converges without a seed.
    #[test]
    fn s4_ffi_seedless_self_sync_via_granted_key() {
        let (_primary, _seedless, _bob, _cid, granted_key) = enroll_seedless();

        // Primary seals account state from the SEED; the seedless device opens it with the GRANTED key.
        let on_primary = crate::multidevice::AccountStateHandle::new();
        on_primary.set("contact:xyz".into(), b"bob".to_vec(), 10, [98u8; 32].to_vec()).unwrap();
        let sealed_by_seed = crate::multidevice::seal_account_state([1u8; 32].to_vec(), on_primary).unwrap();
        let opened = crate::multidevice::open_account_state_with_key(granted_key.clone(), sealed_by_seed).unwrap();
        assert_eq!(opened.get("contact:xyz".into()), Some(b"bob".to_vec()),
                   "the granted key opens what the seed sealed — same key, so devices converge");

        // And the reverse: the seedless device seals with the granted key; the primary opens with the seed.
        let on_seedless = crate::multidevice::AccountStateHandle::new();
        on_seedless.set("pin:1".into(), b"post".to_vec(), 20, [98u8; 32].to_vec()).unwrap();
        let sealed_by_key = crate::multidevice::seal_account_state_with_key(granted_key, on_seedless).unwrap();
        let back = crate::multidevice::open_account_state([1u8; 32].to_vec(), sealed_by_key).unwrap();
        assert_eq!(back.get("pin:1".into()), Some(b"post".to_vec()),
                   "the primary opens what the seedless device sealed");
    }

    /// AUDIT M1 (FFI): ROTATING the self-sync key on revocation cuts a revoked device off the
    /// account-state channel — it can neither open the post-rotation state NOR have its stale-epoch write
    /// accepted — while a still-authorized device converges; and with the switch OFF the self-sync path
    /// is byte-identical to today (legacy v0, no epoch tag, opens with the seed).
    #[test]
    fn m1_ffi_rotation_cuts_revoked_device_from_self_sync() {
        use crate::multidevice::{
            mint_self_sync_key, open_account_state_dual, open_self_sync_key_epoch_grant,
            seal_account_state, seal_account_state_with_key_epoch, self_sync_key_should_rotate,
            seal_self_sync_key_epoch_grant, self_sync_key_epoch_of, AccountStateHandle,
        };
        // The gate mirrors retire_account_key EXACTLY: rotate only when the switch is ON and every own
        // device is seed-drop-capable; OFF or mixed ⇒ stay on v0 (byte-identical to today).
        assert!(!self_sync_key_should_rotate(false, true), "switch OFF ⇒ no rotation (byte-identical)");
        assert!(!self_sync_key_should_rotate(true, false), "a non-capable own device keeps v0");
        assert!(self_sync_key_should_rotate(true, true), "fully capable + switch ON ⇒ rotate");
        let acct_seed = [1u8; 32];
        let account_bundle = Identity::from_seed(&acct_seed).public().to_bytes();
        let stays_seed = [98u8; 32]; // a device that stays authorized
        let revoked_seed = [97u8; 32]; // a device that will be revoked
        let stays_bundle = Identity::from_seed(&stays_seed).public().to_bytes();
        let revoked_bundle = Identity::from_seed(&revoked_seed).public().to_bytes();
        let dev_id = |s: [u8; 32]| Identity::from_seed(&s).public().node_id_bytes().to_vec();

        // ── Epoch 1: the primary grants the current self-sync key to BOTH devices. ──
        let k1 = mint_self_sync_key();
        let g1_stays = seal_self_sync_key_epoch_grant(acct_seed.to_vec(), stays_bundle.clone(), 1, k1.clone()).unwrap();
        let g1_revoked = seal_self_sync_key_epoch_grant(acct_seed.to_vec(), revoked_bundle.clone(), 1, k1.clone()).unwrap();
        let held_stays = open_self_sync_key_epoch_grant(stays_seed.to_vec(), account_bundle.clone(), g1_stays).unwrap();
        let held_revoked = open_self_sync_key_epoch_grant(revoked_seed.to_vec(), account_bundle.clone(), g1_revoked).unwrap();
        assert_eq!((held_stays.epoch, &held_stays.key), (1, &k1));
        assert_eq!((held_revoked.epoch, &held_revoked.key), (1, &k1), "both devices hold the epoch-1 key");

        // ── Revocation: mint a fresh key at epoch 2, re-grant it ONLY to the still-authorized device. ──
        let k2 = mint_self_sync_key();
        let g2_stays = seal_self_sync_key_epoch_grant(acct_seed.to_vec(), stays_bundle.clone(), 2, k2.clone()).unwrap();
        let held_stays2 = open_self_sync_key_epoch_grant(stays_seed.to_vec(), account_bundle.clone(), g2_stays).unwrap();
        assert_eq!((held_stays2.epoch, &held_stays2.key), (2, &k2));
        // The revoked device is NOT a grant recipient — it keeps only k1.

        // The primary seals the CURRENT account state under the epoch-2 key (retirement ON ⇒ no v0 seal).
        let st = AccountStateHandle::new();
        st.set("circle:home".into(), b"home".to_vec(), 10, dev_id(stays_seed)).unwrap();
        let post_rotation = seal_account_state_with_key_epoch(k2.clone(), 2, st).unwrap();
        assert_eq!(self_sync_key_epoch_of(post_rotation.clone()), Some(2), "the blob is stamped epoch 2");

        // (a) The revoked device (k1 only, v0 retired ⇒ empty seed_key) CANNOT open the post-rotation state.
        assert!(
            open_account_state_dual(post_rotation.clone(), 1, k1.clone(), vec![]).is_err(),
            "a revoked device cannot open account state sealed under the post-rotation key"
        );
        // A still-authorized device (k2) opens it and converges.
        let opened = open_account_state_dual(post_rotation, 2, k2.clone(), vec![]).unwrap();
        assert_eq!(opened.get("circle:home".into()), Some(b"home".to_vec()));

        // (b) The revoked device seals a NEWER-stamped write under its STALE key k1…
        let hijack = AccountStateHandle::new();
        hijack.set("circle:home".into(), b"HIJACK".to_vec(), 9_999, dev_id(revoked_seed)).unwrap();
        let revoked_write = seal_account_state_with_key_epoch(k1.clone(), 1, hijack).unwrap();
        // …and an authorized device (accepts only epoch 2, v0 retired) REJECTS it.
        assert!(
            open_account_state_dual(revoked_write, 2, k2.clone(), vec![]).is_err(),
            "an authorized device rejects the revoked device's stale-epoch write — the channel is cut"
        );

        // ── Switch OFF ⇒ byte-identical to today: legacy v0 seal (no epoch tag), opens with the seed. ──
        let off = AccountStateHandle::new();
        off.set("profile".into(), b"me".to_vec(), 5, dev_id(stays_seed)).unwrap();
        let off_blob = seal_account_state(acct_seed.to_vec(), off).unwrap();
        assert_eq!(self_sync_key_epoch_of(off_blob.clone()), None, "OFF path is the untagged legacy v0 blob");
        let back = crate::multidevice::open_account_state(acct_seed.to_vec(), off_blob).unwrap();
        assert_eq!(back.get("profile".into()), Some(b"me".to_vec()), "OFF path round-trips unchanged");
    }

    /// C6 (FFI): a seedless device OPENS circle media sealed by a contact (Bob) — the media is sealed to
    /// the seedless device's bundle (the contact holds the account roster), and its device-signed sender
    /// resolves back to the account.
    #[test]
    fn s4_ffi_seedless_opens_circle_media_from_contact() {
        let (_primary, seedless, bob, cid, _key) = enroll_seedless();

        let sealed = bob.seal_circle_media(cid.clone(), b"a photo for the circle".to_vec())
            .expect("contact seals circle media");
        let opened = seedless.open_circle_media(cid.clone(), sealed)
            .expect("seedless device opens circle media sealed by a contact");
        assert_eq!(opened, b"a photo for the circle");
    }

    /// B4 gate (FFI): a seedless device has NO account key, so in a circle that is NOT fully
    /// seed-drop-capable it must REFUSE to author — a device-signed post there is unattributable by peers
    /// and there is no account fallback. We assert the REFUSE (over emitting into the void), because
    /// signing account-less content nobody can read is strictly worse than a surfaced precondition error.
    #[test]
    fn s4_ffi_seedless_refuses_to_author_when_circle_not_fully_capable() {
        let cid = DEFAULT_CIRCLE.to_string();
        let account_bundle = HavenSocial::new([1u8; 32].to_vec()).unwrap().my_bundle();
        let seedless = HavenSocial::new_seedless(account_bundle, [98u8; 32].to_vec()).unwrap();
        // A contact with NO known roster + no learned capability keeps the circle NOT fully capable.
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        seedless.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();

        let err = seedless.post(cid.clone(), "into the void".into(), vec![], None, None, false, false, 2_000);
        assert!(err.is_err(), "seedless must refuse to author in a not-fully-capable circle");
        assert!(seedless.feed(cid.clone(), 3_000, None).is_empty(), "and nothing is recorded locally");
    }

    /// §7 capability-trailer fidelity (A3): a seedless device rebroadcasts the primary-signed roster wire
    /// BYTE-FOR-BYTE — trailer intact — and it survives an `export_state`/`import_state` round-trip. If it
    /// re-encoded instead, the `SeedDropCapability` trailer would be stripped and the circle's capability
    /// convergence (and therefore S5 retirement) would stall.
    #[test]
    fn s4_ffi_seedless_rebroadcasts_roster_wire_verbatim() {
        let (_primary, seedless, primary_wire, _key) = grant_seedless([98u8; 32]);
        // The wire a seedless device emits everywhere (broadcast, sync bundle, self-sync) is the EXACT
        // primary-signed grant wire — never a re-mint.
        assert_eq!(seedless.my_device_roster_wire(), primary_wire, "rebroadcast is byte-identical");
        assert_eq!(seedless.export_own_roster()[0].wire, primary_wire, "own-roster export is byte-identical");

        // And it persists: a restarted seedless engine (new_seedless + import_state) still holds the exact
        // bytes — the verbatim wire rides `PersistState`, not a re-encode on load.
        let state = seedless.export_state();
        let account_bundle = HavenSocial::new([1u8; 32].to_vec()).unwrap().my_bundle();
        let restarted = HavenSocial::new_seedless(account_bundle, [98u8; 32].to_vec()).unwrap();
        restarted.import_state(state);
        assert_eq!(restarted.my_device_roster_wire(), primary_wire, "verbatim wire survives a restart");
    }

    /// §7 / risk: a seedless device's roster only ever moves FORWARD, and only via verified
    /// `adopt_if_newer` — there is NO self-re-sign path (the `Option<Identity>` on `me_secret` makes one a
    /// compile impossibility). Re-ingesting the same roster is a no-op; a stale (older-version) roster is
    /// rejected; a genuinely newer primary-signed roster is adopted.
    #[test]
    fn s4_ffi_seedless_roster_only_moves_forward() {
        let (primary, seedless, primary_wire, _key) = grant_seedless([98u8; 32]);
        // Re-ingesting the very same wire changes nothing (adopt_if_newer sees no higher version).
        // Assert on the STATUS: `ingest_roster_wire` is "not refused" (`>= 0`), so it is true here
        // by design — `0` (already current) must not read as failure (see
        // `ingest_roster_wire_status`). "Did not move forward" is exactly status 0.
        assert_eq!(seedless.ingest_roster_wire_status(primary_wire.clone()), 0,
                   "re-ingesting the same roster does not move forward");
        assert_eq!(seedless.my_device_roster_wire(), primary_wire, "and the held wire is unchanged");

        // A genuinely NEWER primary-signed roster (the primary registers a second device, bumping the
        // version) IS adopted — forward motion, driven only by the primary.
        let second_device = Identity::from_seed(&[97u8; 32]).public().to_bytes();
        let newer_wire = primary.register_device(second_device, "Alice's Mac".into(), 2);
        assert!(seedless.ingest_roster_wire(newer_wire.clone()), "a newer primary-signed roster is adopted");
        assert_eq!(seedless.my_device_roster_wire(), newer_wire, "and becomes the new verbatim wire");
        assert_ne!(newer_wire, primary_wire, "the newer roster really is different bytes");
    }

    // ── TreeKEM M2 SHADOW wiring (docs/TREEKEM-DESIGN.md §9 row M2) ───────────────────────────

    /// Empty five-field profile card for `s`, signed — carries `sd` + `ml`, so an observer that
    /// runs it through `profile_seed_drop_version` learns `s` is BOTH seed-drop- and MLS-capable.
    fn card(s: &HavenSocial, name: &str) -> Vec<u8> {
        s.my_signed_profile(name.into(), String::new(), String::new(), String::new(), String::new())
    }

    /// §9 M2 proof (a): a 3-account × 2-device fleet, every member MLS-capable. After arbitrary
    /// all-to-all sync/redelivery, `mls_shadow_status` reports converged=true with an EQUAL tree
    /// hash across every instance — the shadow tree agreed on the fleet, single-creator (no fork).
    #[test]
    fn mls_shadow_converges_across_fully_capable_three_account_fleet() {
        let cid = DEFAULT_CIRCLE.to_string();
        let a = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let b = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let c = HavenSocial::new([3u8; 32].to_vec()).unwrap();
        assert!(a.use_device_identity([11u8; 32].to_vec()));
        assert!(b.use_device_identity([12u8; 32].to_vec()));
        assert!(c.use_device_identity([13u8; 32].to_vec()));
        let insts = [&a, &b, &c];
        let seeds = [[1u8; 32], [2u8; 32], [3u8; 32]];
        let devs = [[11u8; 32], [12u8; 32], [13u8; 32]];
        let bundles: Vec<Vec<u8>> = insts.iter().map(|s| s.my_bundle()).collect();

        // Everyone adds everyone; installs its own 2-device roster (account + device leaves).
        let mut rosters = Vec::new();
        for i in 0..3 {
            for j in 0..3 {
                if i != j {
                    insts[i].add_contact_bundle(cid.clone(), bundles[j].clone()).unwrap();
                }
            }
            rosters.push(install_two_device_roster(insts[i], seeds[i], devs[i]));
        }
        // Cross-ingest rosters (device_lists) and cross-learn capability via signed profiles.
        let cards: Vec<Vec<u8>> = insts.iter().enumerate().map(|(i, s)| card(s, &format!("m{i}"))).collect();
        for i in 0..3 {
            for j in 0..3 {
                if i != j {
                    assert!(insts[i].ingest_device_roster(bundles[j].clone(), rosters[j].0.clone(), rosters[j].1.clone()));
                    insts[i].profile_seed_drop_version(bundles[j].clone(), cards[j].clone());
                }
            }
        }

        // Before any MLS sync, the shadow tree hasn't run anywhere.
        assert!(!a.mls_shadow_status(cid.clone()).converged, "no genesis before sync");

        // Arbitrary redelivery: several all-to-all rounds (the creator's genesis + welcomes ride
        // its bundle; everyone else stores them). Order-independent by construction.
        for _ in 0..4 {
            for i in 0..3 {
                for j in 0..3 {
                    if i != j {
                        sync(insts[i], insts[j], &cid);
                    }
                }
            }
        }

        let reference = a.mls_shadow_status(cid.clone());
        assert!(reference.converged, "the creator converged");
        assert_eq!(reference.epoch, 1);
        assert_eq!(reference.fork_count, 0, "one elected creator ⇒ no fork");
        assert!(!reference.tree_hash_hex.is_empty());
        for (i, s) in insts.iter().enumerate() {
            let st = s.mls_shadow_status(cid.clone());
            assert!(st.converged, "instance {i} converged");
            assert_eq!(st.tree_hash_hex, reference.tree_hash_hex, "instance {i} tree hash agrees");
            assert_eq!(st.epoch, reference.epoch);
            assert_eq!(st.fork_count, 0);
        }

        // SHADOW invariant: content still flows under sender-keys, untouched by any of the above.
        a.post(cid.clone(), "hi fleet".into(), vec![], None, None, false, false, 1_000).unwrap();
        for _ in 0..2 {
            sync(&a, &b, &cid);
            sync(&a, &c, &cid);
        }
        assert!(b.feed(cid.clone(), 2_000, None).iter().any(|m| m.body == "hi fleet"));
        assert!(c.feed(cid.clone(), 2_000, None).iter().any(|m| m.body == "hi fleet"));
    }

    /// §9 M2 proof (a + concurrency): two SIBLING devices of one account are both the elected
    /// (lowest-account) creator, so each issues its own genesis — a §5.1 same-parent FORK. After
    /// sync both resolve it to the identical winner (larger tip hash): converged=true, equal tree
    /// hash, fork_count=1 on both. This is the wiring-level fork-and-converge signal.
    #[test]
    fn mls_shadow_two_siblings_fork_and_converge() {
        let cid = DEFAULT_CIRCLE.to_string();
        let mac = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let phone = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        assert!(mac.use_device_identity([99u8; 32].to_vec()));
        assert!(phone.use_device_identity([88u8; 32].to_vec()));

        // Both install the SAME roster (account + both devices), so each computes the circle as
        // fully MLS-capable and resolves the sibling device locally.
        let acct_id = Identity::from_seed(&[2u8; 32]).public().node_id_bytes().to_vec();
        let mac_id = Identity::from_seed(&[99u8; 32]).public().node_id_bytes().to_vec();
        let phone_id = Identity::from_seed(&[88u8; 32]).public().node_id_bytes().to_vec();
        let mac_cred = crate::multidevice::issue_device_credential([2u8; 32].to_vec(), mac.my_device_bundle(), "mac".into(), 1).unwrap();
        let phone_cred = crate::multidevice::issue_device_credential([2u8; 32].to_vec(), phone.my_device_bundle(), "phone".into(), 2).unwrap();
        let acct_cred = crate::multidevice::issue_device_credential([2u8; 32].to_vec(), mac.my_bundle(), "primary".into(), 0).unwrap();
        let list = crate::multidevice::sign_device_list([2u8; 32].to_vec(), 1, 0, vec![acct_id, mac_id, phone_id], vec![]).unwrap();
        let creds = vec![acct_cred, mac_cred, phone_cred];
        assert!(mac.set_my_device_roster(list.clone(), creds.clone()));
        assert!(phone.set_my_device_roster(list, creds));

        for _ in 0..4 {
            sync(&mac, &phone, &cid);
            sync(&phone, &mac, &cid);
        }

        let sm = mac.mls_shadow_status(cid.clone());
        let sp = phone.mls_shadow_status(cid.clone());
        assert!(sm.converged, "mac resolved the fork and holds the winner's welcome");
        assert!(sp.converged, "phone resolved the fork and holds the winner's welcome");
        assert_eq!(sm.tree_hash_hex, sp.tree_hash_hex, "both siblings pick the same winning tree");
        assert_eq!(sm.fork_count, 1, "two creators ⇒ exactly one fork");
        assert_eq!(sp.fork_count, 1);
        assert!(!sm.tree_hash_hex.is_empty());
    }

    /// §9 M2 proof (b + c): a NON-capable member means the shadow tree simply doesn't run (no
    /// tree, converged=false), content flows normally; and a legacy/non-participating peer fed a
    /// `TAG_MLS_*` blob handles it harmlessly (no panic, no state change) with its feed intact.
    #[test]
    fn mls_shadow_absent_for_noncapable_and_legacy_blob_is_harmless() {
        let cid = DEFAULT_CIRCLE.to_string();
        // Alice is fully upgraded; Bob is a legacy account (no device key, no `ml` marker).
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        assert!(alice.use_device_identity([11u8; 32].to_vec()));
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(cid.clone(), alice.my_bundle()).unwrap();
        install_two_device_roster(&alice, [1u8; 32], [11u8; 32]);

        // Bob never advertised capability, so Alice's circle is NOT fully MLS-capable → no shadow.
        alice.post(cid.clone(), "normal post".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync(&alice, &bob, &cid);
        assert!(bob.feed(cid.clone(), 2_000, None).iter().any(|m| m.body == "normal post"), "content flows normally");
        let sa = alice.mls_shadow_status(cid.clone());
        assert!(!sa.converged, "shadow doesn't run in a non-capable circle");
        assert!(sa.tree_hash_hex.is_empty());
        assert_eq!(sa.fork_count, 0);
        // No shadow wire was ever emitted (Alice's bundle carried only legacy tags).
        assert!(
            alice.sync_envelopes(cid.clone()).iter().all(|e| e.first() != Some(&TAG_MLS_COMMIT) && e.first() != Some(&TAG_MLS_WELCOME)),
            "a non-capable circle emits no MLS wire"
        );

        // Feed Bob (a legacy/non-participating peer) each TAG_MLS_* blob: harmless, no state change.
        let before = bob.feed(cid.clone(), 2_000, None).len();
        for tag in [TAG_MLS_COMMIT, TAG_MLS_WELCOME, TAG_MLS_PROPOSAL] {
            let blob = tagged(tag, &[0xEE; 40]);
            let r = bob.receive(cid.clone(), blob);
            assert!(matches!(r, Ok(false)), "a TAG_MLS_* blob is a harmless no-op for a non-participant");
        }
        // A genuinely UNKNOWN tag still hits the legacy arm and errors harmlessly (no panic).
        assert!(bob.receive(cid.clone(), tagged(0x7F, &[1, 2, 3])).is_err(), "unknown tag → harmless per-envelope error");
        assert_eq!(bob.feed(cid.clone(), 2_000, None).len(), before, "the legacy peer's feed is unchanged");
    }

    // ── TreeKEM M3: keying flip + removal re-key + admin authority (§4.3/§4.5/§7.2/§7.3) ──────

    /// The wire for a ONE-device roster (the running device is the only tree leaf) — every tree leaf
    /// maps to a live, joining device, the topology the §7.2 all-joined gate needs. Does NOT install.
    fn device_only_roster_wire(s: &HavenSocial, seed: [u8; 32]) -> (Vec<u8>, Vec<Vec<u8>>) {
        let dev_bundle = s.my_device_bundle();
        let dev_id = HavenId::from_bytes(&dev_bundle).unwrap().node_id_bytes().to_vec();
        let dev_cred =
            crate::multidevice::issue_device_credential(seed.to_vec(), dev_bundle, "device".into(), 1).unwrap();
        let list = crate::multidevice::sign_device_list(seed.to_vec(), 1, 0, vec![dev_id], vec![]).unwrap();
        (list, vec![dev_cred])
    }

    /// [`device_only_roster_wire`] + install it on `s`.
    fn install_device_only_roster(s: &HavenSocial, seed: [u8; 32]) -> (Vec<u8>, Vec<Vec<u8>>) {
        let (list, creds) = device_only_roster_wire(s, seed);
        assert!(s.set_my_device_roster(list.clone(), creds.clone()));
        (list, creds)
    }

    /// Build a fully-MLS-capable fleet (device-only rosters, cross-learned capability + rosters, a
    /// pinned creator). Does NOT flip the keying switch — the caller decides. Returns the instances.
    fn mls_capable_fleet(seeds: &[[u8; 32]], devs: &[[u8; 32]], creator_idx: usize) -> (Vec<Arc<HavenSocial>>, String) {
        // These fleets exercise the V1 tree: every engine this test creates advertises `ml: 1`, so
        // the circle never starts the v2 migration (the v2 fleets live in `keying_v2_tests.rs`).
        TEST_MLS_VERSION.with(|v| v.set(1));
        // AUDIT F1 — creator authority now requires an OWNED circle id that binds to the creator, so
        // the shared fleet uses an id minted from the creator's account (not the ownerless "default").
        let creator_acct = Identity::from_seed(&seeds[creator_idx]).public().node_id_bytes();
        let cid = mint_owned_circle_id(&creator_acct);
        let insts: Vec<Arc<HavenSocial>> =
            seeds.iter().map(|s| HavenSocial::new(s.to_vec()).unwrap()).collect();
        let n = insts.len();
        for (i, d) in devs.iter().enumerate() {
            assert!(insts[i].use_device_identity(d.to_vec()));
        }
        // AUDIT F1 — the owned `c1…` id names no auto-created circle (unlike the legacy "default"),
        // so register it on every instance before the contact/roster wiring binds members to it.
        for s in &insts {
            s.create_circle(cid.clone(), "fleet".into());
        }
        let bundles: Vec<Vec<u8>> = insts.iter().map(|s| s.my_bundle()).collect();
        let mut rosters = Vec::new();
        for i in 0..n {
            for j in 0..n {
                if i != j {
                    insts[i].add_contact_bundle(cid.clone(), bundles[j].clone()).unwrap();
                }
            }
            rosters.push(install_device_only_roster(&insts[i], seeds[i]));
        }
        let cards: Vec<Vec<u8>> = insts.iter().enumerate().map(|(i, s)| card(s, &format!("m{i}"))).collect();
        for i in 0..n {
            for j in 0..n {
                if i != j {
                    assert!(insts[i].ingest_device_roster(bundles[j].clone(), rosters[j].0.clone(), rosters[j].1.clone()));
                    insts[i].profile_seed_drop_version(bundles[j].clone(), cards[j].clone());
                }
            }
        }
        // Pin the creator on every instance (agreed out of band); the creator also broadcasts a
        // self-grant so the pin is verifiable on the lane.
        let creator_hex = hex(&Identity::from_seed(&seeds[creator_idx]).public().node_id_bytes());
        for s in &insts {
            assert!(s.set_circle_creator(cid.clone(), creator_hex.clone()));
        }
        (insts, cid)
    }

    /// Flip the keying switch on the whole fleet and sync all-to-all until it goes live everywhere.
    fn flip_and_join(insts: &[Arc<HavenSocial>], cid: &str) {
        for s in insts {
            s.set_mls_keying(true);
        }
        for _ in 0..6 {
            for i in 0..insts.len() {
                for j in 0..insts.len() {
                    if i != j {
                        sync(&insts[i], &insts[j], cid);
                    }
                }
            }
        }
    }

    /// §9 M3 — the KEYING FLIP: switch OFF is byte-identical (KeyCommit keys content); switch ON, once
    /// all-joined, flips to tree-derived keys, STOPS the KeyCommit, and content round-trips for all.
    #[test]
    fn mls_keying_flips_when_all_joined_and_content_round_trips() {
        let _clk = clock_guard(); // §6.4 PCS cadence reads the global clock; hold it steady (see clock_guard)
        let (insts, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32], [3u8; 32]], &[[11u8; 32], [12u8; 32], [13u8; 32]], 0);
        let (a, b, c) = (&insts[0], &insts[1], &insts[2]);

        // SWITCH OFF: shadow only. A KeyCommit is emitted and content flows (the legacy path).
        for _ in 0..4 {
            for i in 0..3 {
                for j in 0..3 {
                    if i != j {
                        sync(&insts[i], &insts[j], &cid);
                    }
                }
            }
        }
        assert_ne!(a.mls_keying_status(cid.clone()).state, "live", "off ⇒ not live");
        assert!(a.sync_envelopes(cid.clone()).iter().any(|e| e.first() == Some(&TAG_KEY_COMMIT)), "off ⇒ KeyCommit still keys content");
        a.post(cid.clone(), "legacy-keyed".into(), vec![], None, None, false, false, 900).unwrap();
        for _ in 0..2 { sync(a, b, &cid); sync(a, c, &cid); }
        assert!(b.feed(cid.clone(), 1_000, None).iter().any(|m| m.body == "legacy-keyed"), "off content flows");

        // SWITCH ON + all-joined ⇒ LIVE everywhere, KeyCommit stops, tree keys content.
        flip_and_join(&insts, &cid);
        for s in &insts {
            let ks = s.mls_keying_status(cid.clone());
            assert_eq!(ks.state, "live", "every all-joined member flips live");
            assert_eq!(ks.epoch, 1, "at the genesis epoch");
        }
        assert!(a.sync_envelopes(cid.clone()).iter().all(|e| e.first() != Some(&TAG_KEY_COMMIT)), "a live circle STOPS the KeyCommit (§4.5)");

        a.post(cid.clone(), "tree-keyed".into(), vec![], None, None, false, false, 2_000).unwrap();
        b.post(cid.clone(), "tree-keyed-from-b".into(), vec![], None, None, false, false, 2_100).unwrap();
        for _ in 0..3 {
            for i in 0..3 {
                for j in 0..3 {
                    if i != j {
                        sync(&insts[i], &insts[j], &cid);
                    }
                }
            }
        }
        for (name, s) in [("b", b), ("c", c)] {
            assert!(s.feed(cid.clone(), 3_000, None).iter().any(|m| m.body == "tree-keyed"), "{name} reads A's tree-keyed post");
        }
        assert!(a.feed(cid.clone(), 3_000, None).iter().any(|m| m.body == "tree-keyed-from-b"), "A reads B's tree-keyed post");
        assert!(c.feed(cid.clone(), 3_000, None).iter().any(|m| m.body == "tree-keyed-from-b"), "C reads B's tree-keyed post");
    }

    /// Parse the ratchet index carried by a `post()` wire (tagged epoch envelope). `None` ⇒ the DM
    /// was NOT ratcheted (feed / OFF / legacy).
    fn wire_ratchet_index(wire: &[u8]) -> Option<u32> {
        assert_eq!(wire.first(), Some(&TAG_EPOCH_EVENT), "a post is a tagged epoch envelope");
        EpochEnvelope::from_bytes(&wire[1..]).unwrap().ratchet_index()
    }

    /// §9 M6 (§6.5) — the DM/live-lane per-message ratchet, wired behind the switch. Proves: (a) with
    /// the master switch ON but the circle NOT marked a live lane, a post is epoch-keyed (index
    /// absent) — feed traffic is untouched; (b) once marked a live lane, each DM carries a
    /// MONOTONIC ratchet index and round-trips; (c) DMs delivered OUT OF ORDER (the ratcheted wires
    /// fed directly, no epoch-keyed backstop) all open via the receiver's skipped-key cache — the
    /// mailbox days-late/out-of-order contract holds end-to-end.
    #[test]
    fn mls_m6_dm_ratchet_rides_the_lane_and_opens_out_of_order() {
        let _clk = clock_guard();
        // A 2-party circle = a DM. Flip it live (tree-keyed content).
        let (insts, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32]], &[[11u8; 32], [12u8; 32]], 0);
        let (a, b) = (&insts[0], &insts[1]);
        flip_and_join(&insts, &cid);
        assert_eq!(a.mls_keying_status(cid.clone()).state, "live", "the pair is keying-live");

        // (a) SWITCH ON, but the circle is NOT yet a live lane → a post stays epoch-keyed (feed
        // scope: the ratchet does not engage on unmarked circles).
        let feedish = a.post(cid.clone(), "not-a-dm".into(), vec![], None, None, false, false, 2_000).unwrap();
        assert_eq!(wire_ratchet_index(&feedish), None, "an unmarked circle is NOT ratcheted");

        // Mark the DM lane on both ends.
        a.set_circle_live_lane(cid.clone(), true);
        b.set_circle_live_lane(cid.clone(), true);

        // (b) Each DM now carries a monotonically increasing ratchet index, and round-trips.
        let w0 = a.post(cid.clone(), "dm-0".into(), vec![], None, None, false, false, 3_000).unwrap();
        let w1 = a.post(cid.clone(), "dm-1".into(), vec![], None, None, false, false, 3_100).unwrap();
        let w2 = a.post(cid.clone(), "dm-2".into(), vec![], None, None, false, false, 3_200).unwrap();
        assert_eq!(wire_ratchet_index(&w0), Some(0), "first DM is ratchet index 0");
        assert_eq!(wire_ratchet_index(&w1), Some(1), "second DM is ratchet index 1");
        assert_eq!(wire_ratchet_index(&w2), Some(2), "third DM is ratchet index 2");

        // (c) OUT OF ORDER: deliver the ratcheted wires directly (NO sync — so the epoch-keyed
        // re-seal backstop cannot mask the ratchet path) in the shuffled order [w2, w0, w1]. The
        // receiver's skipped-key cache derives + caches the jumped-over keys so every one opens.
        assert!(b.receive(cid.clone(), w2).unwrap(), "the out-of-order tip (index 2) opens, caching 0..2");
        assert!(b.receive(cid.clone(), w0).unwrap(), "the late index 0 opens from the skipped cache");
        assert!(b.receive(cid.clone(), w1).unwrap(), "the late index 1 opens from the skipped cache");
        let feed = b.feed(cid.clone(), 4_000, None);
        for body in ["dm-0", "dm-1", "dm-2"] {
            assert!(feed.iter().any(|m| m.body == body), "B reads {body} despite out-of-order delivery");
        }
    }

    /// A ratcheted DM that fails verification must not consume its index: the receiver only peeks
    /// `MK_i` until the signature has verified and the AEAD has opened. A forged envelope naming the
    /// next index (or a far jump) leaves the chain where it was, and the genuine messages still open.
    #[test]
    fn a_forged_ratcheted_dm_does_not_consume_the_real_key() {
        let _clk = clock_guard();
        let (insts, cid) = mls_capable_fleet(&[[3u8; 32], [4u8; 32]], &[[13u8; 32], [14u8; 32]], 0);
        let (a, b) = (&insts[0], &insts[1]);
        flip_and_join(&insts, &cid);
        a.set_circle_live_lane(cid.clone(), true);
        b.set_circle_live_lane(cid.clone(), true);
        let w0 = a.post(cid.clone(), "dm-0".into(), vec![], None, None, false, false, 3_000).unwrap();
        let w1 = a.post(cid.clone(), "dm-1".into(), vec![], None, None, false, false, 3_100).unwrap();
        assert_eq!((wire_ratchet_index(&w0), wire_ratchet_index(&w1)), (Some(0), Some(1)));

        // Same envelope, one byte changed in the middle (ciphertext or signature): still decodes,
        // still names index 0, but can never verify.
        let forge = |w: &[u8]| {
            let mut f = w.to_vec();
            let mid = f.len() / 2;
            f[mid] ^= 0x01;
            assert_eq!(wire_ratchet_index(&f), wire_ratchet_index(w), "the forgery keeps its index");
            f
        };
        assert!(!b.receive(cid.clone(), forge(&w0)).unwrap(), "a forged DM never opens");
        assert!(!b.receive(cid.clone(), forge(&w1)).unwrap(), "a forged jump never opens");
        assert!(b.receive(cid.clone(), w0).unwrap(), "the genuine index 0 still opens");
        assert!(b.receive(cid.clone(), w1).unwrap(), "and so does index 1");
        let feed = b.feed(cid.clone(), 4_000, None);
        for body in ["dm-0", "dm-1"] {
            assert!(feed.iter().any(|m| m.body == body), "B reads {body}");
        }
    }

    /// §9 M6 — SWITCH-OFF byte-identity at the DM lane: even with a circle marked a live lane, a
    /// circle whose keying is NOT live (master switch OFF ⇒ shadow) posts a plain epoch-keyed
    /// envelope with NO ratchet field. The ratchet engages ONLY when the tree actually keys content.
    #[test]
    fn mls_m6_off_switch_dm_is_not_ratcheted() {
        let _clk = clock_guard();
        let (insts, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32]], &[[11u8; 32], [12u8; 32]], 0);
        let a = &insts[0];
        // Mark the lane, but never flip the keying switch → not live.
        a.set_circle_live_lane(cid.clone(), true);
        assert_ne!(a.mls_keying_status(cid.clone()).state, "live", "switch OFF ⇒ not live");
        let wire = a.post(cid.clone(), "off-dm".into(), vec![], None, None, false, false, 1_000).unwrap();
        assert_eq!(wire_ratchet_index(&wire), None, "no live keying ⇒ no ratchet (byte-identical to today)");
    }

    /// §9 M3 — THE HEADLINE (evolves `s5_revoked_seedless_device_cannot_reenter_or_decrypt`). In a
    /// fully-joined, keying-LIVE circle a creator/admin removes a device: (a) the removed device
    /// cannot derive the new epoch and cannot open any content posted after the Remove, while
    /// remaining members can; (b) the removed device cannot re-enter (it is not an admin, so it cannot
    /// author an authorized Add/Remove).
    #[test]
    fn s5_mls_removed_device_cannot_derive_or_reenter() {
        let _clk = clock_guard(); // §6.4 PCS cadence reads the global clock; hold it steady (see clock_guard)
        // A is the creator/admin; B stays; C is removed.
        let (insts, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32], [3u8; 32]], &[[11u8; 32], [12u8; 32], [13u8; 32]], 0);
        let (a, b, c) = (&insts[0], &insts[1], &insts[2]);
        flip_and_join(&insts, &cid);
        assert_eq!(a.mls_keying_status(cid.clone()).state, "live");

        // CONTROL: pre-Remove content is readable by C.
        a.post(cid.clone(), "before-removal".into(), vec![], None, None, false, false, 2_000).unwrap();
        for _ in 0..3 { for i in 0..3 { for j in 0..3 { if i != j { sync(&insts[i], &insts[j], &cid); } } } }
        assert!(c.feed(cid.clone(), 3_000, None).iter().any(|m| m.body == "before-removal"), "C reads pre-removal content");

        // A (creator/admin) removes C — a re-key (§4.3): builds a chained Remove+UpdatePath commit.
        let c_acct = hex(&Identity::from_seed(&[3u8; 32]).public().node_id_bytes());
        assert!(a.mls_remove_member(cid.clone(), c_acct.clone()), "the creator's Remove is authored");
        for _ in 0..4 { for i in 0..3 { for j in 0..3 { if i != j { sync(&insts[i], &insts[j], &cid); } } } }

        // A and B advanced to the new epoch; C is cut off (cannot derive it).
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 2, "A re-keyed to epoch 2");
        assert_eq!(b.mls_keying_status(cid.clone()).epoch, 2, "B re-keyed to epoch 2");
        assert_ne!(c.mls_keying_status(cid.clone()).state, "live", "the removed device cannot derive the new epoch");

        // (a) Post-Remove content: readable by B, NOT by C.
        a.post(cid.clone(), "after-removal".into(), vec![], None, None, false, false, 4_000).unwrap();
        for _ in 0..4 { for i in 0..3 { for j in 0..3 { if i != j { sync(&insts[i], &insts[j], &cid); } } } }
        assert!(b.feed(cid.clone(), 5_000, None).iter().any(|m| m.body == "after-removal"), "a remaining member reads post-Remove content");
        assert!(!c.feed(cid.clone(), 5_000, None).iter().any(|m| m.body == "after-removal"), "the removed device CANNOT open content posted after the Remove");

        // (b) C cannot re-enter: it is not an admin, so it cannot author an authorized Remove/Add.
        assert!(!c.mls_remove_member(cid.clone(), c_acct), "a removed non-admin cannot author a tree Remove to force its way back");
        assert!(!c.circle_admins(cid.clone()).contains(&hex(&Identity::from_seed(&[3u8; 32]).public().node_id_bytes())), "the removed device is not an admin");
    }

    /// §9 M3 — AUTHORITY: a Remove authored by a NON-admin is rejected by every receiver; a
    /// creator/admin Remove is accepted; and a delegated admin (creator-granted) can then remove.
    #[test]
    fn mls_remove_authority_is_enforced_by_receivers() {
        let _clk = clock_guard(); // §6.4 PCS cadence reads the global clock; hold it steady (see clock_guard)
        // A creator; B a plain member; C a plain member; D the removal target.
        let (insts, cid) = mls_capable_fleet(
            &[[1u8; 32], [2u8; 32], [3u8; 32], [4u8; 32]],
            &[[11u8; 32], [12u8; 32], [13u8; 32], [14u8; 32]],
            0,
        );
        let (a, b, d) = (&insts[0], &insts[1], &insts[3]);
        flip_and_join(&insts, &cid);
        let d_acct = hex(&Identity::from_seed(&[4u8; 32]).public().node_id_bytes());
        let b_acct = hex(&Identity::from_seed(&[2u8; 32]).public().node_id_bytes());

        // NON-ADMIN: B tries to remove D. B is not the creator and holds no grant → its own client
        // refuses to author the commit (the committer-side check), so no unauthorized commit exists.
        assert!(!b.mls_remove_member(cid.clone(), d_acct.clone()), "a non-admin cannot author a Remove");

        // Forge one anyway (bypassing the committer check) and feed it to A: A REJECTS it (receiver
        // authority gate). A's epoch is unchanged and D still reads.
        let forged = forge_remove_commit(b, &cid, &d_acct);
        assert!(matches!(a.receive(cid.clone(), forged.clone()), Ok(false)), "a receiver returns no-content for an unauthorized Remove");
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 1, "A did not apply the non-admin Remove");
        a.post(cid.clone(), "still-here".into(), vec![], None, None, false, false, 2_000).unwrap();
        for _ in 0..4 { for i in 0..4 { for j in 0..4 { if i != j { sync(&insts[i], &insts[j], &cid); } } } }
        assert!(d.feed(cid.clone(), 3_000, None).iter().any(|m| m.body == "still-here"), "D is NOT cut off by a non-admin Remove");

        // CREATOR grants B admin → B is now a current admin on every instance that ingests the grant.
        assert!(a.grant_circle_admin(cid.clone(), b_acct.clone()), "the creator delegates admin to B");
        for _ in 0..4 { for i in 0..4 { for j in 0..4 { if i != j { sync(&insts[i], &insts[j], &cid); } } } }
        assert!(a.circle_admins(cid.clone()).contains(&b_acct), "B is an admin after the grant");
        assert!(b.circle_admins(cid.clone()).contains(&b_acct), "B learns it is an admin");

        // DELEGATED ADMIN: B now removes D — accepted by receivers, and D is cut off.
        assert!(b.mls_remove_member(cid.clone(), d_acct.clone()), "a delegated admin authors a Remove");
        for _ in 0..5 { for i in 0..4 { for j in 0..4 { if i != j { sync(&insts[i], &insts[j], &cid); } } } }
        a.post(cid.clone(), "post-remove".into(), vec![], None, None, false, false, 6_000).unwrap();
        for _ in 0..4 { for i in 0..4 { for j in 0..4 { if i != j { sync(&insts[i], &insts[j], &cid); } } } }
        assert!(insts[2].feed(cid.clone(), 7_000, None).iter().any(|m| m.body == "post-remove"), "a remaining member reads content after the admin Remove");
        assert!(!d.feed(cid.clone(), 7_000, None).iter().any(|m| m.body == "post-remove"), "D is cut off by the admin Remove");
    }

    /// AUDIT M2 — the circle creator (authority root) is bound to the AUTHENTICATED definition, not
    /// first-grant-wins TOFU. A self-signed grant naming a false creator that disagrees with the pinned
    /// definition creator is rejected; the legitimate creator's authority holds; delegation still works.
    #[test]
    fn m2_forged_creator_grant_rejected_when_creator_is_definition_pinned() {
        let real = Identity::from_seed(&[2u8; 32]);
        let cid = mint_owned_circle_id(&real.public().node_id_bytes()); // creator-bound id
        let victim = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        victim.create_circle(cid.clone(), "grp".into());
        let mallory = Identity::from_seed(&[9u8; 32]);
        let alice = Identity::from_seed(&[3u8; 32]);
        let real_hex = hex(&real.public().node_id_bytes());
        let alice_hex = hex(&alice.public().node_id_bytes());
        let mallory_hex = hex(&mallory.public().node_id_bytes());
        // Mallory, Real, and Alice are members so `receive_admin_grant` can resolve them as grantors.
        victim.add_contact_bundle(cid.clone(), real.public().to_bytes()).unwrap();
        victim.add_contact_bundle(cid.clone(), mallory.public().to_bytes()).unwrap();
        victim.add_contact_bundle(cid.clone(), alice.public().to_bytes()).unwrap();
        let gid = cid.as_bytes();
        let feed_grant = |g: &AdminGrant| victim.receive(cid.clone(), tagged(TAG_ADMIN_GRANT, &g.to_bytes()));

        // The victim pins the REAL creator via the authenticated definition (out-of-band agreement).
        assert!(victim.set_circle_creator(cid.clone(), real_hex.clone()));
        assert!(victim.circle_admins(cid.clone()).contains(&real_hex), "the real creator is an admin");

        // WEDGE ATTEMPT: Mallory self-signs a grant naming HERSELF as the creator/root. It verifies as a
        // signature, but it disagrees with the definition-pinned creator → dropped, and Mallory never
        // becomes the victim's authority root.
        let forged = AdminGrant::issue(&mallory, gid, mallory.public().node_id_bytes(), mallory.public().node_id_bytes(), 1);
        assert!(matches!(feed_grant(&forged), Ok(false)), "a grant naming a false creator is dropped");
        assert!(!victim.circle_admins(cid.clone()).contains(&mallory_hex), "Mallory cannot wedge herself as the root");
        assert!(victim.circle_admins(cid.clone()).contains(&real_hex), "the real creator's authority still holds");

        // DELEGATION still works: the real creator delegates admin to Alice (grantor=creator, creator matches).
        let g_alice_v1 = AdminGrant::issue(&real, gid, real.public().node_id_bytes(), alice.public().node_id_bytes(), 1);
        assert!(matches!(feed_grant(&g_alice_v1), Ok(false))); // control-lane ⇒ no content change
        assert!(victim.circle_admins(cid.clone()).contains(&alice_hex), "the creator's delegation is honored");

        // HIGHER-VERSION-WINS still holds: a v2 re-grant for Alice supersedes v1 (a stale v1 replay loses).
        let g_alice_v2 = AdminGrant::issue(&real, gid, real.public().node_id_bytes(), alice.public().node_id_bytes(), 2);
        feed_grant(&g_alice_v2).unwrap();
        feed_grant(&g_alice_v1).unwrap(); // stale replay
        assert!(victim.circle_admins(cid.clone()).contains(&alice_hex), "Alice remains admin (rollback refused)");
        // And a delegation grant naming a DIFFERENT creator (Mallory's root) is still ignored.
        let g_wrong_root = AdminGrant::issue(&mallory, gid, mallory.public().node_id_bytes(), alice.public().node_id_bytes(), 5);
        assert!(matches!(feed_grant(&g_wrong_root), Ok(false)));
        assert!(!victim.circle_admins(cid.clone()).contains(&mallory_hex), "a foreign-root grant grants no authority");
    }

    /// A post shared to several circles seals ONE blob that opens from each selected circle, and the
    /// whole seal is refused (not silently narrowed) if any selected circle is unknown.
    #[test]
    fn multi_circle_media_opens_from_every_selected_circle_and_refuses_unknown_ones() {
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        alice.create_circle("fam".into(), "Family".into());
        alice.create_circle("work".into(), "Work".into());
        let sealed = alice
            .seal_circle_media_multi(vec!["fam".into(), "work".into()], b"one photo".to_vec())
            .expect("seals for both");
        for cid in ["fam", "work"] {
            assert_eq!(alice.open_circle_media(cid.into(), sealed.clone()).as_deref(), Some(&b"one photo"[..]),
                       "{cid} opens the shared blob");
        }
        assert!(alice.seal_circle_media_multi(vec!["fam".into(), "nope".into()], b"x".to_vec()).is_err(),
                "an unknown extra circle must fail the seal, not narrow it");
        assert!(alice.seal_circle_media_multi(vec![], b"x".to_vec()).is_err());
        // One circle, listed twice, is still one circle.
        assert!(alice.seal_circle_media_multi(vec!["fam".into(), "fam".into()], b"x".to_vec()).is_ok());
    }

    /// A friend's posted media opens even when you don't hold that friend's device roster. 1.0.7
    /// device-signed media in a fully-capable circle, so opening it required the author's up-to-date
    /// roster — and because a sealed blob is cached once and never re-sealed, any roster skew froze a
    /// friend's media as permanently unopenable. Media is account-signed + dual-sealed again, so any
    /// authorized reader opens it regardless of roster state.
    #[test]
    fn a_friends_media_opens_without_holding_the_authors_device_roster() {
        let cid = "fam".to_string();
        let alice = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        assert!(alice.use_device_identity([11u8; 32].to_vec()));
        assert!(bob.use_device_identity([12u8; 32].to_vec()));
        let (_al, _ac) = install_device_only_roster(&alice, [1u8; 32]);
        let (b_list, b_creds) = install_device_only_roster(&bob, [2u8; 32]);
        let a_bundle = alice.my_bundle();
        let b_bundle = bob.my_bundle();
        let b_card = card(&bob, "bob");

        for s in [&alice, &bob] {
            s.create_circle(cid.clone(), "Family".into());
        }
        alice.add_contact_bundle(cid.clone(), b_bundle.clone()).unwrap();
        bob.add_contact_bundle(cid.clone(), a_bundle.clone()).unwrap();

        // ALICE becomes fully seed-drop-capable in her view (own device + Bob's roster & capability).
        // Under 1.0.7 this made her DEVICE-SIGN her media — the exact condition that broke it.
        assert!(alice.ingest_device_roster(b_bundle.clone(), b_list, b_creds));
        alice.profile_seed_drop_version(b_bundle, b_card);

        // BOB deliberately never ingests Alice's device roster — the skew that froze media forever.
        let sealed = alice.seal_circle_media(cid.clone(), b"a sunset photo".to_vec()).expect("seal");
        let opened = bob.open_circle_media(cid.clone(), sealed);
        assert_eq!(opened.as_deref(), Some(&b"a sunset photo"[..]),
                   "a friend's media opens by account-sender resolution — no device roster required");

        // 1.0.8 RECOVERY: the client re-seals the SAME plaintext and overwrites the frozen blob at its
        // content-addressed key. The re-seal must still open for Bob (who still lacks Alice's roster) —
        // proving the force-overwrite the recovery does replaces a bad blob with a good, openable one.
        let resealed = alice.seal_circle_media(cid.clone(), b"a sunset photo".to_vec()).expect("re-seal");
        let reopened = bob.open_circle_media(cid.clone(), resealed);
        assert_eq!(reopened.as_deref(), Some(&b"a sunset photo"[..]),
                   "the recovery re-seal of the same media opens for a friend lacking the device roster");
    }

    /// COMPETING key commits for the same (account, epoch) — the norm since device-signed commits:
    /// a friend's iPhone and Mac each mint a random key for the same slot, and BOTH commits sit in
    /// the content-addressed mailbox forever. The old last-writer-wins adoption flipped the stored
    /// key on every re-offer and reported "state changed" each time; the relay-hosting Mac's
    /// control-envelope re-offer amplified that into an endless re-ingest storm (16.8 GB in 5 min,
    /// main thread pinned on the engine lock, a push notification per re-ingested envelope). Slots
    /// must converge: re-applying a known commit is a reported no-op, and content sealed under the
    /// losing key still opens via the retained alt.
    #[test]
    fn competing_key_commits_converge_instead_of_flip_flopping() {
        let cid = "fam".to_string();
        // The same account restored on two devices (multi-master): each instance mints its OWN
        // random epoch-0 key for the circle, producing two competing commits for one slot.
        let alice1 = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let alice2 = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let a_bundle = alice1.my_bundle();
        let b_bundle = bob.my_bundle();
        for s in [&alice1, &alice2, &bob] {
            s.create_circle(cid.clone(), "Family".into());
        }
        alice1.add_contact_bundle(cid.clone(), b_bundle.clone()).unwrap();
        alice2.add_contact_bundle(cid.clone(), b_bundle).unwrap();
        bob.add_contact_bundle(cid.clone(), a_bundle).unwrap();

        // One post per device, then each device's bundle (its key commit + its re-sealed events).
        alice1.post(cid.clone(), "from device one".into(), vec![], None, None, false, false, 1_000).unwrap();
        alice2.post(cid.clone(), "from device two".into(), vec![], None, None, false, false, 2_000).unwrap();
        let env1 = alice1.sync_envelopes(cid.clone());
        let env2 = alice2.sync_envelopes(cid.clone());
        let commit1 = env1.iter().find(|e| e.first() == Some(&TAG_KEY_COMMIT)).expect("d1 commit").clone();
        let commit2 = env2.iter().find(|e| e.first() == Some(&TAG_KEY_COMMIT)).expect("d2 commit").clone();
        assert_ne!(commit1, commit2, "two devices must have minted competing commits");

        // First sight of each distinct key may legitimately report a change…
        let _ = bob.receive(cid.clone(), commit1.clone()).unwrap();
        let _ = bob.receive(cid.clone(), commit2.clone()).unwrap();
        // …but from here on, RE-OFFERING either commit must be a reported no-op, in any order.
        // This is the storm regression: any `true` below re-triggered a full circle re-ingest.
        for round in 0..3 {
            for (name, c) in [("commit1", &commit1), ("commit2", &commit2)] {
                assert!(
                    !bob.receive(cid.clone(), c.clone()).unwrap(),
                    "re-offered {name} reported a state change on round {round} — flip-flop is back"
                );
            }
        }

        // Content sealed by BOTH devices opens: one sealed under the slot winner, one under the
        // retained alt (loser) key. Losing either would resurrect \"my friend's post never shows\".
        for env in env1.iter().chain(env2.iter()).filter(|e| e.first() != Some(&TAG_KEY_COMMIT)) {
            let _ = bob.receive(cid.clone(), env.clone());
        }
        let feed = bob.feed(cid.clone(), 10_000, None);
        let texts: Vec<&str> = feed.iter().map(|i| i.body.as_str()).collect();
        assert!(texts.contains(&"from device one"), "post sealed under one competing key must open");
        assert!(texts.contains(&"from device two"), "post sealed under the other competing key must open");
    }

    /// A member you remove stays removed after a state merge that still lists them — the multi-device
    /// bug where removing someone on your phone was undone by your Mac's still-has-them state syncing
    /// back. The removal tombstone lives in the engine, so `merge_circle` can't silently re-grow it.
    #[test]
    fn a_removed_member_is_not_resurrected_by_a_state_merge() {
        let me = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        let bob = Identity::from_seed(&[2u8; 32]);
        let carol = Identity::from_seed(&[3u8; 32]);
        let bob_hex = hex(&bob.public().node_id_bytes());
        me.create_circle("fam".into(), "Family".into());
        me.add_contact_bundle("fam".into(), bob.public().to_bytes()).unwrap();
        me.add_contact_bundle("fam".into(), carol.public().to_bytes()).unwrap();

        // Capture the pre-removal state — this is exactly what another of my devices still holds.
        let stale = me.export_state();

        // Remove Bob on THIS device.
        me.remove_from_circle("fam".into(), bob_hex.clone());
        assert!(!me.contact_node_ids("fam".into()).contains(&bob_hex), "Bob is gone locally");

        // My other device's state (still listing Bob) merges back in — a normal multi-device sync.
        me.import_state(stale);
        assert!(!me.contact_node_ids("fam".into()).contains(&bob_hex),
                "Bob must STAY removed — the merge cannot resurrect a tombstoned member");
        // Carol, who was never removed, is unaffected.
        assert!(me.contact_node_ids("fam".into()).contains(&hex(&carol.public().node_id_bytes())));

        // THE TICK BUG: an AUTOMATIC re-add (a handshake in `handleHello`, or a peer's roster applied by
        // self-sync — both land on `add_contact_bundle`) must NOT bring Bob back. The tombstone is
        // authoritative in the engine, so the add is refused and Bob stays gone even without any
        // client-side guard. This is the exact path that made "remove someone" not stick on each tick.
        me.add_contact_bundle("fam".into(), bob.public().to_bytes()).unwrap();
        assert!(!me.contact_node_ids("fam".into()).contains(&bob_hex),
                "an automatic re-add must NOT resurrect a removed member");
        // Same for the compose-from-existing-contacts path.
        me.add_existing_to_circle("fam".into(), bob_hex.clone()).ok();
        assert!(!me.contact_node_ids("fam".into()).contains(&bob_hex),
                "add_existing_to_circle must also refuse a tombstoned member");

        // Only an EXPLICIT re-add — which lifts the tombstone first — brings Bob back, and then a merge
        // does NOT re-strip him.
        me.clear_circle_removal("fam".into(), bob_hex.clone());
        me.add_contact_bundle("fam".into(), bob.public().to_bytes()).unwrap();
        assert!(me.contact_node_ids("fam".into()).contains(&bob_hex),
                "explicit re-add (tombstone cleared) brings Bob back");
        let with_bob = me.export_state();
        me.import_state(with_bob);
        assert!(me.contact_node_ids("fam".into()).contains(&bob_hex), "re-added Bob survives a merge");
    }

    /// A legacy circle gains an authority root only by being carried onto a creator-bound successor,
    /// and only when the member deliberately follows the offer. The offer is never self-executing: a
    /// second member can sign an equally-valid competing offer, and both are surfaced for the user —
    /// so following one is a human decision, not a race the first claimer wins.
    #[test]
    fn a_legacy_circle_upgrades_only_by_a_followed_offer() {
        let legacy = "fam".to_string();
        let alice = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([3u8; 32].to_vec()).unwrap();
        let mallory = Identity::from_seed(&[9u8; 32]);
        let alice_hex = alice.my_node_hex();

        for s in [&alice, &bob] {
            s.create_circle(legacy.clone(), "Family".into());
        }
        alice.add_contact_bundle(legacy.clone(), bob.my_bundle()).unwrap();
        bob.add_contact_bundle(legacy.clone(), alice.my_bundle()).unwrap();
        bob.add_contact_bundle(legacy.clone(), mallory.public().to_bytes()).unwrap();

        // A legacy circle has no authority root — that's exactly why it needs upgrading.
        assert!(alice.circle_admins(legacy.clone()).is_empty());
        assert!(!alice.set_circle_creator(legacy.clone(), alice_hex.clone()), "can't pin a creator in place");

        // Alice (who made the circle) offers a creator-bound successor.
        let new_id = alice.upgrade_circle(legacy.clone()).expect("owner mints a successor");
        assert!(new_id.starts_with("c1"), "the successor is creator-bound");
        assert!(alice.circle_admins(new_id.clone()).contains(&alice_hex), "Alice roots the successor");
        assert!(alice.upgrade_circle(new_id.clone()).is_none(), "an owned circle has nothing to upgrade");

        // Bob receives it — and it does NOT take effect on its own.
        let offer = alice.circles().iter().find(|c| c.id == legacy).map(|_| ()).map(|_| {
            let st = alice.state.lock().unwrap();
            let i = st.circles.iter().position(|c| c.id == legacy).unwrap();
            st.circles[i].upgrade_offers[0].clone()
        }).unwrap();
        assert!(matches!(bob.receive(legacy.clone(), tagged(TAG_CIRCLE_UPGRADE, &offer)), Ok(false)));
        assert!(!bob.circles().iter().any(|c| c.id == new_id), "an offer never joins me to anything");

        // Mallory signs a competing, equally-valid offer for the same circle. Neither wins by arriving.
        let mallory_id = mint_owned_circle_id(&mallory.public().node_id_bytes());
        let hostile = CircleUpgrade::issue(&mallory, legacy.as_bytes(), mallory_id.as_bytes(), "Family", 1);
        assert!(matches!(bob.receive(legacy.clone(), tagged(TAG_CIRCLE_UPGRADE, &hostile.to_bytes())), Ok(false)));
        let pending = bob.pending_circle_upgrades(legacy.clone());
        assert_eq!(pending.len(), 2, "BOTH claims are surfaced — the user decides, nothing auto-resolves");
        assert!(pending.iter().any(|o| o.from_hex == alice_hex && o.new_circle_id == new_id));

        // Bob follows Alice's — the successor stands up with Alice as its verified creator.
        assert!(bob.accept_circle_upgrade(legacy.clone(), new_id.clone()));
        assert!(bob.circles().iter().any(|c| c.id == new_id), "Bob joins the successor");
        assert!(bob.circle_admins(new_id.clone()).contains(&alice_hex), "Alice is the successor's root for Bob");
        // Mallory's successor grants her nothing over the circle Bob followed.
        assert!(!bob.circle_admins(new_id.clone()).contains(&hex(&mallory.public().node_id_bytes())));
        // The legacy circle is untouched — it keeps working on its existing path.
        assert!(bob.circles().iter().any(|c| c.id == legacy));
        assert!(bob.circle_admins(legacy.clone()).is_empty(), "the legacy circle still has no root");
    }

    /// An upgrade offer is only meaningful where a circle has NO provable owner. On a circle whose id
    /// already names its creator, another member's "upgrade" is just an invitation to follow them off
    /// someone else's circle — and unlike the legacy case the app CAN tell, so it must refuse rather
    /// than ask the user to judge a claim that is already disproven.
    #[test]
    fn an_owned_circle_cannot_be_upgraded_away_by_a_member() {
        let alice = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let dave = HavenSocial::new([4u8; 32].to_vec()).unwrap();
        let mallory = Identity::from_seed(&[9u8; 32]);
        let alice_hex = alice.my_node_hex();
        let mallory_hex = hex(&mallory.public().node_id_bytes());

        // Alice's circle names her as its creator, and Dave can verify that.
        let owned = alice.create_circle_owned("Owned".into());
        dave.create_circle(owned.clone(), "Owned".into());
        dave.add_contact_bundle(owned.clone(), alice.my_bundle()).unwrap();
        dave.add_contact_bundle(owned.clone(), mallory.public().to_bytes()).unwrap();
        assert!(dave.set_circle_creator(owned.clone(), alice_hex.clone()));
        assert!(dave.circle_admins(owned.clone()).contains(&alice_hex));

        // Mallory, an ordinary member, tries to draw people onto a successor of her own.
        let m_succ = mint_owned_circle_id(&mallory.public().node_id_bytes());
        let hostile = CircleUpgrade::issue(&mallory, owned.as_bytes(), m_succ.as_bytes(), "Owned", 1);
        assert!(matches!(dave.receive(owned.clone(), tagged(TAG_CIRCLE_UPGRADE, &hostile.to_bytes())), Ok(false)));
        assert!(dave.pending_circle_upgrades(owned.clone()).is_empty(),
                "an owned circle never surfaces an upgrade offer — the claim is already disproven");
        assert!(!dave.accept_circle_upgrade(owned.clone(), m_succ.clone()),
                "and following one is refused outright");
        assert!(!dave.circles().iter().any(|c| c.id == m_succ), "Dave is not drawn onto her circle");
        assert!(dave.circle_admins(owned.clone()).contains(&alice_hex), "Alice remains the root");
        assert!(!dave.circle_admins(owned.clone()).contains(&mallory_hex));

        // Nor can a member author one for someone else's owned circle in the first place.
        let bob = HavenSocial::new([9u8; 32].to_vec()).unwrap();
        bob.create_circle(owned.clone(), "Owned".into());
        bob.add_contact_bundle(owned.clone(), alice.my_bundle()).unwrap();
        assert!(bob.set_circle_creator(owned.clone(), alice_hex.clone()));
        assert!(bob.upgrade_circle(owned.clone()).is_none(), "an owned circle can't be offered away");
        // Alice can't "upgrade" her own owned circle either — it already has what an upgrade grants.
        assert!(alice.upgrade_circle(owned.clone()).is_none());
    }

    /// The guard must hold in the window where the creator ISN'T known locally yet — a fresh member
    /// hasn't learned the owner's bundle, so the admin-set check can't refuse on its own. What saves
    /// it is that the circle id itself is owned, which is a local, immutable fact needing no bundle,
    /// grant, or roster. (The sibling test pins the creator first, so it passes even with this guard
    /// removed — it exercises the redundant half. This one fails without it.)
    #[test]
    fn an_owned_circle_is_unupgradable_even_before_its_creator_is_known() {
        let alice = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let dave = HavenSocial::new([4u8; 32].to_vec()).unwrap();
        let mallory = Identity::from_seed(&[9u8; 32]);
        let owned = alice.create_circle_owned("Owned".into());

        // Dave holds the circle but has NOT learned Alice as its creator.
        dave.create_circle(owned.clone(), "Owned".into());
        dave.add_contact_bundle(owned.clone(), mallory.public().to_bytes()).unwrap();
        assert!(dave.circle_admins(owned.clone()).is_empty(), "no creator known yet — the redundant half can't refuse");

        let m_succ = mint_owned_circle_id(&mallory.public().node_id_bytes());
        let hostile = CircleUpgrade::issue(&mallory, owned.as_bytes(), m_succ.as_bytes(), "Owned", 1);
        assert!(matches!(dave.receive(owned.clone(), tagged(TAG_CIRCLE_UPGRADE, &hostile.to_bytes())), Ok(false)));
        assert!(dave.pending_circle_upgrades(owned.clone()).is_empty(), "the owned id alone refuses it");
        assert!(!dave.accept_circle_upgrade(owned.clone(), m_succ.clone()));
        assert!(!dave.circles().iter().any(|c| c.id == m_succ), "Dave is never drawn onto her circle");
    }

    /// A member must not be able to bury the offer they least want followed. Hiding an offer keys on
    /// MY recorded accept — never on the successor merely existing with a pinned creator, both of
    /// which a peer can arrange (it hands me the id to stand up, then a grant naming the true creator
    /// pins it), which would let the member facing eviction block the upgrade that enables it.
    #[test]
    fn a_member_cannot_bury_an_offer_by_pre_creating_its_successor() {
        let legacy = "fam".to_string();
        let alice = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        let dave = HavenSocial::new([4u8; 32].to_vec()).unwrap();
        let mallory = Identity::from_seed(&[9u8; 32]);
        let alice_hex = alice.my_node_hex();

        for s in [&alice, &dave] { s.create_circle(legacy.clone(), "Family".into()); }
        alice.add_contact_bundle(legacy.clone(), dave.my_bundle()).unwrap();
        dave.add_contact_bundle(legacy.clone(), alice.my_bundle()).unwrap();
        dave.add_contact_bundle(legacy.clone(), mallory.public().to_bytes()).unwrap();

        let new_id = alice.upgrade_circle(legacy.clone()).expect("Alice offers");
        let offer = {
            let st = alice.state.lock().unwrap();
            let i = st.circles.iter().position(|c| c.id == legacy).unwrap();
            st.circles[i].upgrade_offers[0].clone()
        };
        assert!(matches!(dave.receive(legacy.clone(), tagged(TAG_CIRCLE_UPGRADE, &offer)), Ok(false)));
        assert_eq!(dave.pending_circle_upgrades(legacy.clone()).len(), 1, "Alice's offer is shown");

        // Mallory learns the successor id off the shared lane, gets Dave to stand it up (the ordinary
        // way any circle is shared), then pins its true creator with a grant naming Alice.
        dave.create_circle(new_id.clone(), "Family".into());
        dave.add_contact_bundle(new_id.clone(), alice.my_bundle()).unwrap();
        let alice_acct = Identity::from_seed(&[2u8; 32]).public().node_id_bytes();
        let g = AdminGrant::issue(&mallory, new_id.as_bytes(), alice_acct, alice_acct, 1);
        let _ = dave.receive(new_id.clone(), tagged(TAG_ADMIN_GRANT, &g.to_bytes()));

        // Alice's offer must STILL be shown — Dave never followed it.
        assert_eq!(dave.pending_circle_upgrades(legacy.clone()).len(), 1,
                   "a peer arranging the successor's existence must not bury a real offer");
        // And following it still works, after which it's hidden — because Dave acted.
        assert!(dave.accept_circle_upgrade(legacy.clone(), new_id.clone()));
        assert!(dave.circle_admins(new_id.clone()).contains(&alice_hex), "Alice roots the successor for Dave");
        assert!(dave.pending_circle_upgrades(legacy.clone()).is_empty(), "hidden only once I followed it");
    }

    /// Offering twice hands back the SAME successor instead of stranding another orphan circle.
    #[test]
    fn offering_an_upgrade_twice_is_idempotent() {
        let alice = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        alice.create_circle("fam".into(), "Family".into());
        let first = alice.upgrade_circle("fam".into()).expect("offer");
        let again = alice.upgrade_circle("fam".into()).expect("offering again returns the same successor");
        assert_eq!(first, again, "a second tap must not mint a second successor");
        assert_eq!(alice.circles().iter().filter(|c| c.id.starts_with("c1")).count(), 1,
                   "exactly one successor exists");
    }

    /// Circle authority is bound to the circle id. On an OWNED circle a grant that names a false
    /// creator installs nothing (no first-grant-wins learning), and on a legacy/ownerless circle no
    /// grant confers creator authority at all. Both foreclose an insider racing a self-signed grant to
    /// become the authority root — for owned and legacy circles alike.
    #[test]
    fn creator_binding_forecloses_a_false_authority_root() {
        let real = Identity::from_seed(&[2u8; 32]);
        let mallory = Identity::from_seed(&[9u8; 32]);
        let real_hex = hex(&real.public().node_id_bytes());
        let mallory_hex = hex(&mallory.public().node_id_bytes());

        // ── OWNED circle (id binds `real`): a raced hostile grant installs NO creator. ──
        let owned = mint_owned_circle_id(&real.public().node_id_bytes());
        let victim = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        victim.create_circle(owned.clone(), "grp".into());
        victim.add_contact_bundle(owned.clone(), real.public().to_bytes()).unwrap();
        victim.add_contact_bundle(owned.clone(), mallory.public().to_bytes()).unwrap();
        // Mallory races a self-signed grant naming herself the root, before the victim learns anyone.
        let forged = AdminGrant::issue(&mallory, owned.as_bytes(), mallory.public().node_id_bytes(), mallory.public().node_id_bytes(), 1);
        assert!(matches!(victim.receive(owned.clone(), tagged(TAG_ADMIN_GRANT, &forged.to_bytes())), Ok(false)));
        assert!(victim.circle_admins(owned.clone()).is_empty(), "a raced grant installs no creator on an owned circle");
        // The real creator is established from the binding-verified definition, and is the only root.
        assert!(victim.set_circle_creator(owned.clone(), real_hex.clone()));
        assert!(victim.circle_admins(owned.clone()).contains(&real_hex));
        assert!(!victim.circle_admins(owned.clone()).contains(&mallory_hex));
        assert!(matches!(victim.receive(owned.clone(), tagged(TAG_ADMIN_GRANT, &forged.to_bytes())), Ok(false)));
        assert!(!victim.circle_admins(owned.clone()).contains(&mallory_hex), "the bound creator cannot be dislodged");

        // ── LEGACY/ownerless circle (arbitrary id): no creator authority can be established at all. ──
        let legacy = "team".to_string();
        let v2 = HavenSocial::new([5u8; 32].to_vec()).unwrap();
        v2.create_circle(legacy.clone(), "team".into());
        v2.add_contact_bundle(legacy.clone(), mallory.public().to_bytes()).unwrap();
        assert!(!v2.set_circle_creator(legacy.clone(), mallory_hex.clone()), "no creator can be pinned on an ownerless circle");
        let g = AdminGrant::issue(&mallory, legacy.as_bytes(), mallory.public().node_id_bytes(), mallory.public().node_id_bytes(), 1);
        let _ = v2.receive(legacy.clone(), tagged(TAG_ADMIN_GRANT, &g.to_bytes()));
        assert!(v2.circle_admins(legacy.clone()).is_empty(), "an ownerless circle grants no creator authority");
    }

    /// AUDIT L1 — a genesis commit NOT signed by the elected creator (or an admin) is rejected at ingest
    /// and never enters the shadow store, so it cannot become the winning genesis. Legitimate geneses
    /// (which the fleet converged on through this same gate) are admitted.
    #[test]
    fn m1_low_unauthenticated_genesis_is_rejected() {
        let (insts, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32], [3u8; 32]], &[[11u8; 32], [12u8; 32], [13u8; 32]], 0);
        // Converge the shadow tree — every instance accepts the elected creator's genesis (the gate admits it).
        for _ in 0..4 { for i in 0..3 { for j in 0..3 { if i != j { sync(&insts[i], &insts[j], &cid); } } } }
        let b = &insts[1];
        let before = b.mls_shadow_status(cid.clone());
        assert!(before.converged && before.fork_count == 0, "the legitimate genesis converged with no fork");

        // Capture the winning genesis and FORGE a competitor: identical content, but re-signed by a
        // FOREIGN key (an account/device that is neither the elected creator nor any admin).
        let real_genesis = {
            let st = b.state.lock().unwrap();
            let shadow = st.shadow_trees.get(&cid).expect("shadow present");
            shadow
                .commits
                .values()
                .find(|bytes| treekem::Commit::from_bytes(bytes).map(|c| c.epoch == 1).unwrap_or(false))
                .expect("a genesis commit is stored")
                .clone()
        };
        let mut forged = treekem::Commit::from_bytes(&real_genesis).unwrap();
        let foreign = Identity::from_seed(&[222u8; 32]);
        forged.sig = foreign.sign(&treekem::commit_signing_bytes(&forged));
        let forged_bytes = forged.to_bytes();
        assert_ne!(forged_bytes, real_genesis, "the forgery is a distinct (different-signer) genesis");

        // Feed the forged genesis to B: REJECTED at ingest (unauthenticated signer). No new fork appears,
        // and B's converged tree hash is unchanged.
        assert!(matches!(b.receive(cid.clone(), tagged(TAG_MLS_COMMIT, &forged_bytes)), Ok(false)));
        let after = b.mls_shadow_status(cid.clone());
        assert_eq!(after.fork_count, 0, "the unauthenticated genesis did not enter the store as a fork");
        assert_eq!(after.tree_hash_hex, before.tree_hash_hex, "B's genesis is unchanged");
    }

    /// Craft a Remove commit signed by a NON-admin (bypassing the committer-side authority check) to
    /// exercise the RECEIVER-side gate. Mirrors `mls_build_remove` minus the authority check.
    fn forge_remove_commit(inst: &HavenSocial, cid: &str, target_acct_hex: &str) -> Vec<u8> {
        let st = inst.state.lock().unwrap();
        let gid = cid.as_bytes().to_vec();
        let seed = st.device.as_ref().map(|d| d.secret_seed()).unwrap();
        let signer = Identity::from_seed(&seed);
        let my_secret_root = keying_secret_root(&seed, &gid);
        let shadow = st.shadow_trees.get(&cid.to_string()).unwrap();
        let cur = mls_replay(shadow, Some(seed)).unwrap();
        let mp = cur.my_private.as_ref().unwrap();
        let my_leaf = mp.leaf_index;
        let target = decode_hex32(target_acct_hex).unwrap();
        let mut leaves = Vec::new();
        for (i, slot) in cur.tree.slots.iter().enumerate() {
            if let treekem::TreeSlot::Leaf(l) = slot {
                if i % 2 == 0 {
                    if let Ok(dc) = DeviceCredential::from_bytes(&l.device_credential) {
                        if dc.account_id == target {
                            leaves.push((i / 2) as u32);
                        }
                    }
                }
            }
        }
        let next = cur.epoch + 1;
        let (new_leaf, entropy) = keying_update_material(&my_secret_root, next);
        let cred = cur.tree.leaf(my_leaf).map(|l| l.device_credential.clone()).unwrap();
        let props: Vec<treekem::Proposal> = leaves
            .iter()
            .map(|li| treekem::build_remove_proposal(&gid, next, my_leaf, *li, |m| signer.sign(m)))
            .collect();
        let build = treekem::build_commit(
            &cur.tree, &gid, next, cur.tip_hash, &cur.cth, &cur.init_secret.unwrap(), my_leaf, props,
            Some((&new_leaf, &cred, &entropy)), |m| signer.sign(m), |m| signer.sign(m),
        )
        .unwrap();
        tagged(TAG_MLS_COMMIT, &build.commit.to_bytes())
    }

    /// §9 M3 — PARK/RESUME (§7.3): a legacy (non-capable) device joining a flipped circle reverts it
    /// to the KeyCommit path within one bundle, and everyone (incl. the newcomer) still reads; when
    /// the newcomer upgrades + joins, the circle re-flips.
    #[test]
    fn mls_legacy_join_parks_then_reflips() {
        let _clk = clock_guard(); // §6.4 PCS cadence reads the global clock; hold it steady (see clock_guard)
        let (insts, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32]], &[[11u8; 32], [12u8; 32]], 0);
        let (a, b) = (&insts[0], &insts[1]);
        flip_and_join(&insts, &cid);
        assert_eq!(a.mls_keying_status(cid.clone()).state, "live", "the pair flips live");

        // A LEGACY newcomer joins: an account with no device key / no `ml` marker.
        let legacy = HavenSocial::new([9u8; 32].to_vec()).unwrap();
        legacy.create_circle(cid.clone(), "fleet".into()); // the owned id names no auto-created circle
        a.add_contact_bundle(cid.clone(), legacy.my_bundle()).unwrap();
        b.add_contact_bundle(cid.clone(), legacy.my_bundle()).unwrap();
        legacy.add_contact_bundle(cid.clone(), a.my_bundle()).unwrap();
        legacy.add_contact_bundle(cid.clone(), b.my_bundle()).unwrap();

        // The circle is no longer fully-MLS-capable ⇒ it PARKS back to KeyCommit within one bundle.
        assert_ne!(a.mls_keying_status(cid.clone()).state, "live", "a non-capable newcomer parks the flip (§7.3)");
        assert!(a.sync_envelopes(cid.clone()).iter().any(|e| e.first() == Some(&TAG_KEY_COMMIT)), "KeyCommit resumes on park");

        // Everyone — including the legacy newcomer — still reads content (legacy sender-keys path).
        a.post(cid.clone(), "parked-post".into(), vec![], None, None, false, false, 3_000).unwrap();
        for _ in 0..3 { sync(a, b, &cid); sync(a, &legacy, &cid); sync(b, &legacy, &cid); }
        assert!(b.feed(cid.clone(), 4_000, None).iter().any(|m| m.body == "parked-post"), "a member reads parked content");
        assert!(legacy.feed(cid.clone(), 4_000, None).iter().any(|m| m.body == "parked-post"), "the legacy newcomer reads parked content");

        // The newcomer UPGRADES: adopts a device, installs its roster, advertises capability, and both
        // directions cross-learn rosters + capability. Once it is capable AND joined, the circle
        // RE-FLIPS (§7.3 resume — the parked tree grows to add it via a superseding genesis).
        assert!(legacy.use_device_identity([19u8; 32].to_vec()));
        install_device_only_roster(&legacy, [9u8; 32]); // the newcomer installs its (fresh) roster
        let up = [a, b, &legacy];
        let up_seeds = [[1u8; 32], [2u8; 32], [9u8; 32]];
        // Roster WIRES for cross-ingest (a/b already have theirs installed — don't re-install).
        let rosters: Vec<(Vec<u8>, Vec<Vec<u8>>)> =
            up.iter().enumerate().map(|(i, s)| device_only_roster_wire(s, up_seeds[i])).collect();
        let bundles: Vec<Vec<u8>> = up.iter().map(|s| s.my_bundle()).collect();
        for i in 0..3 {
            for j in 0..3 {
                if i != j {
                    // Idempotent: a same-version roster a/b already hold returns false harmlessly; the
                    // NEW pairs (involving the newcomer) are the ones that matter.
                    let _ = up[i].ingest_device_roster(bundles[j].clone(), rosters[j].0.clone(), rosters[j].1.clone());
                    up[i].profile_seed_drop_version(
                        bundles[j].clone(),
                        up[j].my_signed_profile("m".into(), String::new(), String::new(), String::new(), String::new()),
                    );
                }
            }
        }
        legacy.set_circle_creator(cid.clone(), hex(&Identity::from_seed(&[1u8; 32]).public().node_id_bytes()));
        legacy.set_mls_keying(true);
        for _ in 0..8 {
            for i in 0..3 {
                for j in 0..3 {
                    if i != j {
                        sync(up[i], up[j], &cid);
                    }
                }
            }
        }
        // The circle re-flips: A is live again on the superseding (3-leaf) genesis.
        assert_eq!(a.mls_keying_status(cid.clone()).state, "live", "re-flips once the straggler is capable + joined");
        a.post(cid.clone(), "reflipped".into(), vec![], None, None, false, false, 6_000).unwrap();
        for _ in 0..4 {
            for i in 0..3 {
                for j in 0..3 {
                    if i != j {
                        sync(up[i], up[j], &cid);
                    }
                }
            }
        }
        assert!(legacy.feed(cid.clone(), 7_000, None).iter().any(|m| m.body == "reflipped"), "the re-added device reads tree-keyed content");
    }

    // ── TreeKEM M4: offline / mid-chain Welcomes + roster→Add/Remove automation (§4.2/§4.3/§5.5) ──

    /// Wire a brand-new capable member `newcomer` into an already-live `fleet` mid-life: contact
    /// bundles both ways, its own device roster, cross-ingest of every roster + capability card, the
    /// creator pin, and the keying switch. Returns the full instance list (fleet + newcomer). After
    /// this the creator's roster automation will chain an Add+Welcome for the newcomer on its bundle.
    fn wire_new_member(
        fleet: &[Arc<HavenSocial>],
        fleet_seeds: &[[u8; 32]],
        newcomer: &Arc<HavenSocial>,
        newcomer_seed: [u8; 32],
        creator_seed: [u8; 32],
        cid: &str,
    ) {
        newcomer.create_circle(cid.to_string(), "fleet".into()); // the owned id names no auto-created circle
        install_device_only_roster(newcomer, newcomer_seed);
        let mut all: Vec<&Arc<HavenSocial>> = fleet.iter().collect();
        all.push(newcomer);
        let mut seeds: Vec<[u8; 32]> = fleet_seeds.to_vec();
        seeds.push(newcomer_seed);
        let bundles: Vec<Vec<u8>> = all.iter().map(|s| s.my_bundle()).collect();
        for i in 0..all.len() {
            for j in 0..all.len() {
                if i != j {
                    let _ = all[i].add_contact_bundle(cid.to_string(), bundles[j].clone());
                }
            }
        }
        let rosters: Vec<(Vec<u8>, Vec<Vec<u8>>)> =
            all.iter().enumerate().map(|(i, s)| device_only_roster_wire(s, seeds[i])).collect();
        let cards: Vec<Vec<u8>> = all.iter().enumerate().map(|(i, s)| card(s, &format!("n{i}"))).collect();
        for i in 0..all.len() {
            for j in 0..all.len() {
                if i != j {
                    let _ =
                        all[i].ingest_device_roster(bundles[j].clone(), rosters[j].0.clone(), rosters[j].1.clone());
                    all[i].profile_seed_drop_version(bundles[j].clone(), cards[j].clone());
                }
            }
        }
        let creator_hex = hex(&Identity::from_seed(&creator_seed).public().node_id_bytes());
        assert!(newcomer.set_circle_creator(cid.to_string(), creator_hex));
        newcomer.set_mls_keying(true);
    }

    fn sync_all(insts: &[&Arc<HavenSocial>], cid: &str, rounds: usize) {
        for _ in 0..rounds {
            for i in 0..insts.len() {
                for j in 0..insts.len() {
                    if i != j {
                        sync(insts[i], insts[j], cid);
                    }
                }
            }
        }
    }

    /// §9 M4 proof — a device that becomes authorized MID-LIFE gets a chained Add+Welcome, enters at
    /// the CURRENT epoch (epoch CONTINUITY — NOT a genesis rebuild), and reads full history via the
    /// re-seal backfill. This is also the `register_device`→Add roster automation: the creator issues
    /// the Add off the newcomer's roster arriving, with no explicit tree call anywhere.
    #[test]
    fn mls_mid_life_add_enters_at_live_epoch_and_reads_history() {
        let _clk = clock_guard(); // §6.4 PCS cadence reads the global clock; hold it steady (see clock_guard)
        // A (creator) + B go live at the genesis epoch; A posts history BEFORE C exists.
        let (base, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32]], &[[11u8; 32], [12u8; 32]], 0);
        let (a, b) = (base[0].clone(), base[1].clone());
        flip_and_join(&base, &cid);
        assert_eq!(a.mls_keying_status(cid.clone()).state, "live");
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 1, "the pair is at the genesis epoch");
        a.post(cid.clone(), "history-1".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync_all(&[&a, &b], &cid, 3);
        assert!(b.feed(cid.clone(), 2_000, None).iter().any(|m| m.body == "history-1"));

        // C becomes authorized mid-life. Its register_device roster propagates to the creator, whose
        // automation chains an Add+Welcome at epoch 2 (no explicit mls_* call).
        let c = HavenSocial::new([3u8; 32].to_vec()).unwrap();
        assert!(c.use_device_identity([13u8; 32].to_vec()));
        wire_new_member(&base, &[[1u8; 32], [2u8; 32]], &c, [3u8; 32], [1u8; 32], &cid);
        let trio = [&a, &b, &c];
        sync_all(&trio, &cid, 12);

        // EPOCH CONTINUITY: the fleet chained to epoch 2 — it did NOT reset to a fresh genesis (which
        // would have put everyone back at epoch 1). C entered at the LIVE epoch.
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 2, "a chained Add advanced to epoch 2, not a rebuild");
        assert_eq!(b.mls_keying_status(cid.clone()).epoch, 2, "B stayed on the same chain, now epoch 2");
        assert_eq!(c.mls_keying_status(cid.clone()).state, "live", "C joined the live tree");
        assert_eq!(c.mls_keying_status(cid.clone()).epoch, 2, "C entered at the LIVE epoch (not a genesis)");

        // C reads FULL HISTORY (a post from before it joined) via the ordinary re-seal backfill.
        assert!(
            c.feed(cid.clone(), 3_000, None).iter().any(|m| m.body == "history-1"),
            "the mid-life joiner reads pre-join history via backfill"
        );

        // New epoch-2 content round-trips for all three, and A still reads B's.
        a.post(cid.clone(), "after-add".into(), vec![], None, None, false, false, 4_000).unwrap();
        b.post(cid.clone(), "b-after-add".into(), vec![], None, None, false, false, 4_100).unwrap();
        sync_all(&trio, &cid, 4);
        assert!(c.feed(cid.clone(), 5_000, None).iter().any(|m| m.body == "after-add"), "C reads new content");
        assert!(a.feed(cid.clone(), 5_000, None).iter().any(|m| m.body == "b-after-add"), "A reads B's new content");
        assert!(c.feed(cid.clone(), 5_000, None).iter().any(|m| m.body == "b-after-add"), "C reads B's new content");
    }

    /// e2e `launch` → `multirelay`: the creator's device is KILLED and relaunched from its saved
    /// state. The tree state (commits, Welcomes, my genesis, the cached re-emissions) used to be
    /// in-memory only, so the relaunched creator built a SECOND genesis with fresh randomness, re-sealed
    /// every Welcome under a new mailbox key, and — its old commits already marked seen — never
    /// re-learned the chain its friends were on. Restored now: same live epoch, no new tree wire, and
    /// both directions still read each other.
    #[test]
    fn mls_creator_restart_restores_the_tree_and_mints_nothing() {
        let _clk = clock_guard();
        let (base, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32]], &[[11u8; 32], [12u8; 32]], 0);
        let (a, b) = (base[0].clone(), base[1].clone());
        flip_and_join(&base, &cid);
        // A mid-life Add takes the tree to epoch 2 — the commit a restarted creator must not lose.
        let c = HavenSocial::new([3u8; 32].to_vec()).unwrap();
        assert!(c.use_device_identity([13u8; 32].to_vec()));
        wire_new_member(&base, &[[1u8; 32], [2u8; 32]], &c, [3u8; 32], [1u8; 32], &cid);
        sync_all(&[&a, &b, &c], &cid, 12);
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 2);
        let tree_wires = |s: &Arc<HavenSocial>| -> std::collections::BTreeSet<Vec<u8>> {
            s.sync_envelopes(cid.clone())
                .into_iter()
                .filter(|e| matches!(e.first(), Some(&TAG_MLS_COMMIT) | Some(&TAG_MLS_WELCOME)))
                .collect()
        };
        let before = tree_wires(&a);
        assert!(!before.is_empty());

        // Kill + relaunch: a fresh engine on the same seeds, loaded from A's saved state.
        let saved = a.export_state();
        let a2 = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        assert!(a2.use_device_identity([11u8; 32].to_vec()));
        a2.set_mls_keying(true);
        a2.import_state(saved);
        let after = tree_wires(&a2);
        assert!(after.is_subset(&before), "the relaunched creator minted {} new tree wire(s)", after.difference(&before).count());
        // Capability is re-learned from the peers' profile cards on reconnect (it is not persisted).
        for (i, p) in [&b, &c].into_iter().enumerate() {
            a2.profile_seed_drop_version(p.my_bundle(), card(p, &format!("r{i}")));
        }
        assert_eq!(a2.mls_keying_status(cid.clone()).state, "live");
        assert_eq!(a2.mls_keying_status(cid.clone()).epoch, 2, "still on the chain its friends are on");

        a2.post(cid.clone(), "after-restart".into(), vec![], None, None, false, false, 6_000).unwrap();
        b.post(cid.clone(), "b-after-restart".into(), vec![], None, None, false, false, 6_100).unwrap();
        sync_all(&[&a2, &b, &c], &cid, 4);
        assert!(b.feed(cid.clone(), 7_000, None).iter().any(|m| m.body == "after-restart"), "B reads the restarted creator");
        assert!(c.feed(cid.clone(), 7_000, None).iter().any(|m| m.body == "after-restart"), "C reads the restarted creator");
        assert!(a2.feed(cid.clone(), 7_000, None).iter().any(|m| m.body == "b-after-restart"), "the restarted creator reads B");
        assert!(tree_wires(&a2).is_subset(&before), "a full sync after the restart still minted nothing new");
    }

    /// The save-before-send contract for AUTHORED key material: the creator authors a mid-life Add
    /// while building a bundle. `key_state_unsaved` must say so, so the app exports BEFORE the Add
    /// leaves; a kill right after the send then relaunches on state that already holds that Add and
    /// re-emits the SAME bytes. Relaunching on the save from before the Add (the old debounce race)
    /// mints a DIFFERENT Add — the fork this contract exists to prevent.
    #[test]
    fn an_authored_add_survives_a_kill_between_authoring_and_the_debounce() {
        let _clk = clock_guard();
        let (base, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32]], &[[11u8; 32], [12u8; 32]], 0);
        let a = base[0].clone();
        flip_and_join(&base, &cid);
        let before_add = a.export_state();
        assert!(!a.key_state_unsaved(), "nothing authored since the export");
        let c = HavenSocial::new([3u8; 32].to_vec()).unwrap();
        assert!(c.use_device_identity([13u8; 32].to_vec()));
        wire_new_member(&base, &[[1u8; 32], [2u8; 32]], &c, [3u8; 32], [1u8; 32], &cid);
        let is_tree = |e: &Vec<u8>| matches!(e.first(), Some(&TAG_MLS_COMMIT) | Some(&TAG_MLS_WELCOME));
        // Building the bundle authors the Add + C's Welcome …
        let sent: std::collections::BTreeSet<Vec<u8>> = a.sync_envelopes(cid.clone()).into_iter().filter(is_tree).collect();
        assert!(a.key_state_unsaved(), "an authored Add must be reported unsaved before it is sent");
        // … so the app saves before sending.
        let saved = a.export_state();
        assert!(!a.key_state_unsaved());
        let relaunch = |state: Vec<u8>| {
            let r = HavenSocial::new([1u8; 32].to_vec()).unwrap();
            assert!(r.use_device_identity([11u8; 32].to_vec()));
            r.set_mls_keying(true);
            r.import_state(state);
            for (i, p) in [&base[1], &c].into_iter().enumerate() {
                r.profile_seed_drop_version(p.my_bundle(), card(p, &format!("k{i}")));
            }
            let wires: std::collections::BTreeSet<Vec<u8>> = r.sync_envelopes(cid.clone()).into_iter().filter(is_tree).collect();
            wires
        };
        let after = relaunch(saved);
        assert!(sent.is_subset(&after), "the relaunch re-emits exactly the Add it had already sent");
        assert!(after.is_subset(&sent), "and mints nothing new");
        let stale = relaunch(before_add);
        assert!(!sent.is_subset(&stale), "relaunching on the pre-Add save re-mints a different Add (why the save must come first)");
    }

    /// e2e `circle,post,…` topology: the creator ACCOUNT runs THREE devices (each validly builds its own
    /// genesis — a real fork), and a friend joins after the circle is up (a chained Add). Every device
    /// must end on ONE epoch and read every other device, whatever order the bundles arrive in.
    #[test]
    fn multi_device_creator_and_late_friend_converge_on_one_epoch() {
        let _clk = clock_guard();
        let a_seed = [1u8; 32];
        let a_devs = [[11u8; 32], [21u8; 32], [31u8; 32]];
        let (b_seed, b_dev) = ([2u8; 32], [12u8; 32]);
        let a_acct = Identity::from_seed(&a_seed).public().node_id_bytes();
        let cid = mint_owned_circle_id(&a_acct);
        let a: Vec<Arc<HavenSocial>> = a_devs
            .iter()
            .map(|d| {
                let s = HavenSocial::new(a_seed.to_vec()).unwrap();
                assert!(s.use_device_identity(d.to_vec()));
                s.create_circle(cid.clone(), "fleet".into());
                s
            })
            .collect();
        let dev_ids: Vec<Vec<u8>> =
            a_devs.iter().map(|d| Identity::from_seed(d).public().node_id_bytes().to_vec()).collect();
        let creds: Vec<Vec<u8>> = a
            .iter()
            .map(|s| crate::multidevice::issue_device_credential(a_seed.to_vec(), s.my_device_bundle(), "d".into(), 1).unwrap())
            .collect();
        let a_list = crate::multidevice::sign_device_list(a_seed.to_vec(), 1, 0, dev_ids.clone(), vec![]).unwrap();
        let a_creator = hex(&a_acct);
        for s in &a {
            assert!(s.set_my_device_roster(a_list.clone(), creds.clone()));
            assert!(s.set_circle_creator(cid.clone(), a_creator.clone()));
            s.set_mls_keying(true);
        }
        let all_sync = |insts: &[&Arc<HavenSocial>], rounds: usize| {
            for _ in 0..rounds {
                for i in 0..insts.len() {
                    for j in 0..insts.len() {
                        if i != j {
                            sync(insts[i], insts[j], &cid);
                        }
                    }
                }
            }
        };
        // e2e order: only the first device (the phone that created the circle) is up at first — it
        // builds the 3-device genesis alone; its siblings have not built or heard anything yet.
        let _ = a[0].sync_envelopes(cid.clone());

        // The friend joins.
        let b = HavenSocial::new(b_seed.to_vec()).unwrap();
        assert!(b.use_device_identity(b_dev.to_vec()));
        b.create_circle(cid.clone(), "fleet".into());
        let b_roster = install_device_only_roster(&b, b_seed);
        b.add_contact_bundle(cid.clone(), a[0].my_bundle()).unwrap();
        assert!(b.ingest_device_roster(a[0].my_bundle(), a_list.clone(), creds.clone()));
        b.profile_seed_drop_version(a[0].my_bundle(), card(&a[0], "a"));
        assert!(b.set_circle_creator(cid.clone(), a_creator.clone()));
        b.set_mls_keying(true);
        for s in &a {
            s.add_contact_bundle(cid.clone(), b.my_bundle()).unwrap();
            assert!(s.ingest_device_roster(b.my_bundle(), b_roster.0.clone(), b_roster.1.clone()));
            s.profile_seed_drop_version(b.my_bundle(), card(&b, "b"));
        }
        let mut every: Vec<&Arc<HavenSocial>> = a.iter().collect();
        every.push(&b);
        // The phone adds the friend (epoch-2 Add) and the friend enters; only THEN do the siblings
        // (each now building a 4-device genesis of its own) and everyone else start exchanging.
        for _ in 0..3 {
            sync(&a[0], &b, &cid);
            sync(&b, &a[0], &cid);
        }
        let _ = a[1].sync_envelopes(cid.clone());
        let _ = a[2].sync_envelopes(cid.clone());
        all_sync(&every, 10);

        let epochs: Vec<(String, u64)> = every
            .iter()
            .map(|s| { let st = s.mls_keying_status(cid.clone()); (st.state, st.epoch) })
            .collect();
        assert!(epochs.iter().all(|e| e == &epochs[0]) && epochs[0].0 == "live", "one live epoch everywhere: {epochs:?}");
        for (i, s) in every.iter().enumerate() {
            s.post(cid.clone(), format!("from-{i}"), vec![], None, None, false, false, 10_000 + i as u64).unwrap();
        }
        all_sync(&every, 3);
        for (i, s) in every.iter().enumerate() {
            let feed = s.feed(cid.clone(), 20_000, None);
            for j in 0..every.len() {
                assert!(feed.iter().any(|m| m.body == format!("from-{j}")), "instance {i} cannot read instance {j}: {epochs:?}");
            }
        }
    }

    /// e2e run 4: the phone builds the circle's genesis alone and chains the friend's Add (epoch 2)
    /// on it; the desktop — another creator device — builds its own later genesis, sees the phone's
    /// JOIN ack before the phone's Add, elects its own (4-leaf) genesis, and re-Welcomes the phone
    /// onto it. That self-contained Welcome must not pin the phone to the dead branch once the chain
    /// grew elsewhere: everyone ends on one epoch and reads everyone.
    #[test]
    fn a_stale_rewelcome_onto_a_losing_genesis_does_not_pin_a_device() {
        let _clk = clock_guard();
        // Which creator device wins each early election, and whether the re-Welcome lands before the
        // genesis Welcome it shares a slot with, hinge on hashes of fresh randomness — retry the setup
        // until the phone holds the stale Welcome (the e2e state), then prove it is not pinned by it.
        let mut attempt = 0;
        let (a, b, cid) = loop {
            attempt += 1;
            let a_seed = [1u8; 32];
            let a_devs = [[11u8; 32], [21u8; 32], [31u8; 32]];
            let (b_seed, b_dev) = ([2u8; 32], [12u8; 32]);
            let a_acct = Identity::from_seed(&a_seed).public().node_id_bytes();
            let cid = mint_owned_circle_id(&a_acct);
            let a: Vec<Arc<HavenSocial>> = a_devs
                .iter()
                .map(|d| {
                    let s = HavenSocial::new(a_seed.to_vec()).unwrap();
                    assert!(s.use_device_identity(d.to_vec()));
                    s.create_circle(cid.clone(), "fleet".into());
                    s
                })
                .collect();
            let dev_ids: Vec<Vec<u8>> =
                a_devs.iter().map(|d| Identity::from_seed(d).public().node_id_bytes().to_vec()).collect();
            let creds: Vec<Vec<u8>> = a
                .iter()
                .map(|s| crate::multidevice::issue_device_credential(a_seed.to_vec(), s.my_device_bundle(), "d".into(), 1).unwrap())
                .collect();
            let a_list = crate::multidevice::sign_device_list(a_seed.to_vec(), 1, 0, dev_ids, vec![]).unwrap();
            let a_creator = hex(&a_acct);
            for s in &a {
                assert!(s.set_my_device_roster(a_list.clone(), creds.clone()));
                assert!(s.set_circle_creator(cid.clone(), a_creator.clone()));
                s.set_mls_keying(true);
            }
            // The phone alone builds the 3-device genesis.
            let _ = a[0].sync_envelopes(cid.clone());
            // The friend joins; the phone chains its Add and the friend enters at epoch 2.
            let b = HavenSocial::new(b_seed.to_vec()).unwrap();
            assert!(b.use_device_identity(b_dev.to_vec()));
            b.create_circle(cid.clone(), "fleet".into());
            let b_roster = install_device_only_roster(&b, b_seed);
            b.add_contact_bundle(cid.clone(), a[0].my_bundle()).unwrap();
            assert!(b.ingest_device_roster(a[0].my_bundle(), a_list.clone(), creds.clone()));
            b.profile_seed_drop_version(a[0].my_bundle(), card(&a[0], "a"));
            assert!(b.set_circle_creator(cid.clone(), a_creator.clone()));
            b.set_mls_keying(true);
            for s in &a {
                s.add_contact_bundle(cid.clone(), b.my_bundle()).unwrap();
                assert!(s.ingest_device_roster(b.my_bundle(), b_roster.0.clone(), b_roster.1.clone()));
                s.profile_seed_drop_version(b.my_bundle(), card(&b, "b"));
            }
            for _ in 0..3 {
                sync(&a[0], &b, &cid);
                sync(&b, &a[0], &cid);
            }
            let chained = |e: &Vec<u8>| {
                e.first() == Some(&TAG_MLS_COMMIT)
                    && treekem::Commit::from_bytes(&e[1..]).map(|c| c.epoch >= 2).unwrap_or(false)
            };
            assert!(a[0].sync_envelopes(cid.clone()).iter().any(chained), "the phone chained the friend's Add");
            // The siblings build their own (4-device) geneses; the desktop hears the phone's JOIN ack and
            // genesis — but not yet its Add — so it elects its own genesis and re-Welcomes the phone.
            let _ = a[1].sync_envelopes(cid.clone());
            sync(&a[1], &a[2], &cid);
            let phone = a[0].sync_envelopes(cid.clone());
            for e in phone.iter().chain(b.sync_envelopes(cid.clone()).iter()).filter(|e| !chained(e)) {
                let _ = a[2].receive(cid.clone(), e.clone());
            }
            let _ = a[2].sync_envelopes(cid.clone()); // joins its own tree first
            let _ = a[2].mls_keying_status(cid.clone()); // …and refreshes keying (the heal runs there)
            let _ = a[2].sync_envelopes(cid.clone()); // the heal queues its re-Welcome for the NEXT bundle
            let desktop = a[2].sync_envelopes(cid.clone());
            // The heal's signature: the phone holds a SELF-CONTAINED epoch-1 Welcome onto a genesis that
            // is not the one its chain grew on.
            let stale = |s: &HavenSocial| -> bool {
                let st = s.state.lock().unwrap();
                st.shadow_trees.get(&cid).is_some_and(|t| t.my_welcomes.values().any(|w| !w.tree_bytes.is_empty() && w.epoch == 1))
            };
            // Mailbox order is a directory walk: the re-Welcome may land before the genesis Welcome it
            // shares a key (the genesis hash) with — and the first one held wins that slot.
            for e in desktop.into_iter().rev() {
                let _ = a[0].receive(cid.clone(), e);
            }
            if stale(&a[0]) {
                break (a, b, cid);
            }
            assert!(attempt < 24, "never reproduced the stale re-Welcome");
        };
        // Then everything flows.
        let mut every: Vec<&Arc<HavenSocial>> = a.iter().collect();
        every.push(&b);
        for _ in 0..10 {
            for i in 0..every.len() {
                for j in 0..every.len() {
                    if i != j {
                        sync(every[i], every[j], &cid);
                    }
                }
            }
        }
        let epochs: Vec<(String, u64)> = every
            .iter()
            .map(|s| { let st = s.mls_keying_status(cid.clone()); (st.state, st.epoch) })
            .collect();
        assert!(epochs.iter().all(|e| e == &epochs[0]) && epochs[0].0 == "live", "one live epoch everywhere: {epochs:?}");
        for (i, s) in every.iter().enumerate() {
            s.post(cid.clone(), format!("p{i}"), vec![], None, None, false, false, 10_000 + i as u64).unwrap();
        }
        for _ in 0..3 {
            for i in 0..every.len() {
                for j in 0..every.len() {
                    if i != j {
                        sync(every[i], every[j], &cid);
                    }
                }
            }
        }
        for (i, s) in every.iter().enumerate() {
            let feed = s.feed(cid.clone(), 20_000, None);
            for j in 0..every.len() {
                assert!(feed.iter().any(|m| m.body == format!("p{j}")), "instance {i} cannot read instance {j}: {epochs:?}");
            }
        }
    }

    /// §9 M4 proof — SLEEPER (§5.5): a device offline past the mailbox TTL, whose private tree state
    /// has lapsed so it can no longer replay the chain, re-enters via a FRESH self-contained Welcome
    /// at the current epoch, converges to the live epoch secret, and reads history via the backfill.
    #[test]
    fn mls_sleeper_reenters_via_welcome_after_ttl() {
        let _clk = clock_guard(); // §6.4 PCS cadence reads the global clock; hold it steady (see clock_guard)
        // A(creator), B, C, D live at the genesis epoch. C is the sleeper; D is a throwaway removed
        // to advance the epoch while C is offline.
        let (insts, cid) = mls_capable_fleet(
            &[[1u8; 32], [2u8; 32], [3u8; 32], [4u8; 32]],
            &[[11u8; 32], [12u8; 32], [13u8; 32], [14u8; 32]],
            0,
        );
        let (a, b, c, d) = (&insts[0], &insts[1], &insts[2], &insts[3]);
        flip_and_join(&insts, &cid);
        a.post(cid.clone(), "history-1".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync_all(&[a, b, c, d], &cid, 3);
        assert!(c.feed(cid.clone(), 2_000, None).iter().any(|m| m.body == "history-1"), "C reads history while awake");

        // The epoch advances while C sleeps: A removes D. Sync only among A and B (C stays offline).
        let d_acct = hex(&Identity::from_seed(&[4u8; 32]).public().node_id_bytes());
        assert!(a.mls_remove_member(cid.clone(), d_acct), "A removes the throwaway D");
        sync_all(&[a, b], &cid, 4);
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 2, "A advanced to epoch 2 while C slept");

        // Simulate 45+ days past the mailbox TTL: C's private entry (its Welcome) lapsed — it can no
        // longer replay to derive ANY epoch. (Its public commit knowledge is irrelevant without it.)
        c.state.lock().unwrap().shadow_trees.get_mut(&cid).unwrap().my_welcomes.clear();
        assert_ne!(c.mls_keying_status(cid.clone()).state, "live", "the sleeper can't derive after its state lapses");

        // The creator re-Welcomes C at the CURRENT epoch — a fresh, self-contained Welcome.
        let c_dev = hex(&Identity::from_seed(&[13u8; 32]).public().node_id_bytes());
        assert!(a.mls_rewelcome(cid.clone(), c_dev), "A issues a fresh Welcome to the sleeper");
        sync_all(&[a, b, c], &cid, 8);

        // C re-entered at the LIVE epoch and converges to the live epoch secret; it reads history via
        // the re-seal backfill — never having replayed the (pruned) chain.
        assert_eq!(c.mls_keying_status(cid.clone()).state, "live", "the sleeper re-enters live");
        assert_eq!(c.mls_keying_status(cid.clone()).epoch, 2, "at the current epoch");
        assert!(c.feed(cid.clone(), 3_000, None).iter().any(|m| m.body == "history-1"), "the sleeper reads history via backfill");
        a.post(cid.clone(), "post-reentry".into(), vec![], None, None, false, false, 4_000).unwrap();
        sync_all(&[a, b, c], &cid, 4);
        assert!(c.feed(cid.clone(), 5_000, None).iter().any(|m| m.body == "post-reentry"), "the sleeper reads live content");
    }

    /// §9 M4 proof — a Welcome addressed to a device REVOKED in the meantime FAILS CLOSED. A joiner is
    /// added mid-life (Welcome issued at epoch n), then removed at epoch n+1; it cannot enter the live
    /// tree — the forward walk applies the Remove and cuts it off — and the creator refuses to re-Welcome
    /// a device the tree no longer admits.
    #[test]
    fn mls_revoked_device_welcome_fails_closed() {
        let _clk = clock_guard(); // §6.4 PCS cadence reads the global clock; hold it steady (see clock_guard)
        let (base, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32]], &[[11u8; 32], [12u8; 32]], 0);
        let (a, b) = (base[0].clone(), base[1].clone());
        flip_and_join(&base, &cid);

        // N joins mid-life (Add+Welcome at epoch 2) and goes live.
        let n = HavenSocial::new([5u8; 32].to_vec()).unwrap();
        assert!(n.use_device_identity([15u8; 32].to_vec()));
        wire_new_member(&base, &[[1u8; 32], [2u8; 32]], &n, [5u8; 32], [1u8; 32], &cid);
        let trio = [&a, &b, &n];
        sync_all(&trio, &cid, 12);
        assert_eq!(n.mls_keying_status(cid.clone()).state, "live", "N joined at epoch 2");
        assert_eq!(n.mls_keying_status(cid.clone()).epoch, 2);

        // N is REVOKED: the creator removes it → epoch 3, N's leaf blanked, N dropped from membership.
        let n_acct = hex(&Identity::from_seed(&[5u8; 32]).public().node_id_bytes());
        assert!(a.mls_remove_member(cid.clone(), n_acct), "the creator revokes N");
        sync_all(&trio, &cid, 6);

        // FAILS CLOSED: N cannot enter the live tree — the Remove it just received cuts it off, so it
        // can't derive the new epoch, even though it once held a valid Welcome for the (now stale) epoch.
        assert_ne!(n.mls_keying_status(cid.clone()).state, "live", "the revoked device can't derive the live epoch");
        a.post(cid.clone(), "after-revoke".into(), vec![], None, None, false, false, 6_000).unwrap();
        sync_all(&trio, &cid, 6);
        assert!(b.feed(cid.clone(), 7_000, None).iter().any(|m| m.body == "after-revoke"), "a remaining member reads post-revoke content");
        assert!(!n.feed(cid.clone(), 7_000, None).iter().any(|m| m.body == "after-revoke"), "the revoked device is cut off from post-revoke content");

        // The creator will NOT re-Welcome a device the tree no longer admits (its leaf is blanked).
        let n_dev = hex(&Identity::from_seed(&[15u8; 32]).public().node_id_bytes());
        assert!(!a.mls_rewelcome(cid.clone(), n_dev), "the tree does not admit a revoked device — no Welcome is issued");
    }

    /// §9 M4 proof — ROSTER automation drives an authority-checked Remove: a member whose device is
    /// revoked in the DEVICE roster is auto-Removed by the CREATOR (a re-key the removed device can't
    /// derive), while a NON-admin ingesting the same revocation authors NO accepted Remove.
    #[test]
    fn mls_roster_revocation_drives_authority_checked_remove() {
        let _clk = clock_guard(); // §6.4 PCS cadence reads the global clock; hold it steady (see clock_guard)
        // A(creator), B, C all live. C will be revoked via its own roster (a lost-device scenario).
        let (insts, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32], [3u8; 32]], &[[11u8; 32], [12u8; 32], [13u8; 32]], 0);
        let (a, b, c) = (&insts[0], &insts[1], &insts[2]);
        flip_and_join(&insts, &cid);
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 1, "genesis epoch");

        // C's device is revoked in a NEWER signed roster (version 2, C's device in the revoked set).
        let c_dev_id = Identity::from_seed(&[13u8; 32]).public().node_id_bytes().to_vec();
        let revoked_list =
            crate::multidevice::sign_device_list([3u8; 32].to_vec(), 2, 10, vec![], vec![c_dev_id]).unwrap();

        // NON-ADMIN FIRST: B (not the creator) ingests the revocation. B rotates its sender-keys epoch
        // but authors NO tree Remove — the automation is creator-gated, so no accepted Remove exists.
        assert!(b.ingest_device_roster(c.my_bundle(), revoked_list.clone(), vec![]));
        for _ in 0..3 { sync(b, a, &cid); }
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 1, "a non-admin's roster ingest produces no accepted Remove");

        // CREATOR: A ingests the same revocation → its automation authors the authority-checked Remove,
        // re-keying to epoch 2. C (the revoked device) is cut off; B (a remaining member) is not.
        assert!(a.ingest_device_roster(c.my_bundle(), revoked_list, vec![]));
        sync_all(&[a, b, c], &cid, 6);
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 2, "the creator's roster-driven Remove re-keyed to epoch 2");
        assert_ne!(c.mls_keying_status(cid.clone()).state, "live", "the revoked device cannot derive the new epoch");

        a.post(cid.clone(), "post-revoke".into(), vec![], None, None, false, false, 3_000).unwrap();
        sync_all(&[a, b, c], &cid, 6);
        assert!(b.feed(cid.clone(), 4_000, None).iter().any(|m| m.body == "post-revoke"), "a remaining member reads post-revoke content");
        assert!(!c.feed(cid.clone(), 4_000, None).iter().any(|m| m.body == "post-revoke"), "the revoked device is cut off");
    }

    /// A member's browser on a TREE-keyed circle: a leaf like any other device, with nobody having
    /// stated anything (D22 withdrawn), and a stored "no" does not take it out again.
    #[test]
    fn mls_a_web_device_is_a_leaf_like_any_other_device() {
        let _clk = clock_guard();
        let (base, cid) = mls_capable_fleet(&[[1u8; 32], [2u8; 32]], &[[11u8; 32], [12u8; 32]], 0);
        let (a, b) = (base[0].clone(), base[1].clone());
        let a_hex = hex(&Identity::from_seed(&[1u8; 32]).public().node_id_bytes());

        // B's browser: a second device of B's account whose credential carries the web mark.
        let w = HavenSocial::new([2u8; 32].to_vec()).unwrap();
        assert!(w.use_device_identity([14u8; 32].to_vec()));
        w.create_circle(cid.clone(), "fleet".into());
        w.add_contact_bundle(cid.clone(), a.my_bundle()).unwrap();
        assert!(w.set_circle_creator(cid.clone(), a_hex));
        let dev_id = |s: &HavenSocial| HavenId::from_bytes(&s.my_device_bundle()).unwrap().node_id_bytes().to_vec();
        let list = crate::multidevice::sign_device_list([2u8; 32].to_vec(), 2, 5, vec![dev_id(&b), dev_id(&w)], vec![]).unwrap();
        let creds = vec![
            crate::multidevice::issue_device_credential([2u8; 32].to_vec(), b.my_device_bundle(), "device".into(), 1).unwrap(),
            crate::multidevice::issue_device_credential(
                [2u8; 32].to_vec(),
                w.my_device_bundle(),
                haven_p2p::webpolicy::mark_web_device_name("Chrome"),
                2,
            )
            .unwrap(),
        ];
        for s in [&b, &w] {
            assert!(s.set_my_device_roster(list.clone(), creds.clone()));
        }
        assert!(a.ingest_device_roster(b.my_bundle(), list, creds));
        let (a_list, a_creds) = device_only_roster_wire(&a, [1u8; 32]);
        assert!(w.ingest_device_roster(a.my_bundle(), a_list, a_creds));
        w.profile_seed_drop_version(a.my_bundle(), card(&a, "m0"));
        assert!(w.is_web_device() && !b.is_web_device());

        let all = [&a, &b, &w];
        let reads = |s: &HavenSocial, body: &str| s.feed(cid.clone(), 9_000_000, None).iter().any(|m| m.body == body);
        for s in all {
            s.set_mls_keying(true);
        }
        sync_all(&all, &cid, 8);

        assert_eq!(a.mls_keying_status(cid.clone()).state, "live");
        assert_eq!(b.mls_keying_status(cid.clone()).state, "live");
        assert_eq!(w.mls_keying_status(cid.clone()).state, "live", "the browser is in the tree with nobody asked");
        a.post(cid.clone(), "tree-post".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync_all(&all, &cid, 6);
        assert!(reads(&b, "tree-post") && reads(&w, "tree-post"));

        // A position left over from the old rule changes nothing.
        assert!(a.set_circle_web_access(cid.clone(), false));
        sync_all(&all, &cid, 12);
        assert_eq!(w.mls_keying_status(cid.clone()).state, "live", "a stored no does not remove the browser");
        a.post(cid.clone(), "tree-after-no".into(), vec![], None, None, false, false, 2_000).unwrap();
        sync_all(&all, &cid, 6);
        assert!(reads(&w, "tree-after-no") && reads(&b, "tree-after-no"));
    }

    // ═══════════════════════════════════════════════════════════════════════════════════════
    // MLS M5 — PCS cadence + the §6.3 forward-secrecy proof obligations at the engine level.
    // (The pure schedule-level PCS + FS-bug tests live in `treekem.rs`; these drive the wired
    // cadence and the FFI-only obligations — reseal lane, merge import, welcome retention.)
    // ═══════════════════════════════════════════════════════════════════════════════════════

    /// A device's live tree-deriving state (what an attacker exfiltrates), captured by replaying the
    /// committer's own chain — `(tree epoch, sender_root, init_secret, joiner_secret)`.
    fn mls_capture_state(s: &HavenSocial, cid: &str) -> (u64, [u8; 32], [u8; 32], [u8; 32]) {
        let st = s.state.lock().unwrap();
        let seed = st.device.as_ref().unwrap().secret_seed();
        let shadow = st.shadow_trees.get(cid).expect("live circle has a shadow tree");
        let ks = mls_replay(shadow, Some(seed)).expect("committer replays its chain");
        (
            ks.epoch,
            ks.sender_root.expect("active member has a sender_root"),
            ks.init_secret.expect("active member has an init_secret"),
            ks.joiner_secret.expect("active member has a joiner_secret"),
        )
    }

    /// §9 M5 — THE PCS TEST, wired end to end (§6.4). Exfiltrate the committer's full epoch-1
    /// deriving state, let the weekly `rotate_if_stale` chokepoint fire (no manual Remove/Add — the
    /// PCS leaf-Update PIGGYBACKS it), and assert the stolen epoch-1 `sender_root` opens nothing at
    /// the healed epoch 2, while the circle keeps working. The razor-sharp converse (init_1 WOULD
    /// open n+1 absent a fresh Update) is proven at the schedule level in `treekem.rs`.
    #[test]
    fn mls_pcs_cadence_heals_committer_leaf_on_the_rotate_chokepoint() {
        let (insts, cid) = mls_capable_fleet(&[[71u8; 32], [72u8; 32]], &[[81u8; 32], [82u8; 32]], 0);
        let (a, b) = (&insts[0], &insts[1]);
        flip_and_join(&insts, &cid);
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 1, "the pair is live at the genesis epoch");

        // Exfiltrate A's (the committer's) FULL epoch-1 state, and the epoch-1 content key it derives.
        let gidbytes = cid.as_bytes().to_vec();
        let acct_a = Identity::from_seed(&[71u8; 32]).public().node_id_bytes();
        let (e1, root1, _init1, _js1) = mls_capture_state(a, &cid);
        assert_eq!(e1, 1);
        let content_key_1 = treekem::sender_key(&root1, &acct_a, &gidbytes, 1);
        let live_key_1 = a.state.lock().unwrap().circles.iter().find(|c| c.id == cid).unwrap()
            .my_epoch_keys.get(&(MLS_EPOCH_BASE + 1)).copied().unwrap();
        assert_eq!(content_key_1, live_key_1, "the captured sender_root reproduces the live epoch-1 content key");

        // Let a week pass and run ordinary full bundles — the PCS leaf Update fires on the SAME
        // chokepoint as the legacy rotation, with NO membership change.
        with_clock_advanced(ROTATE_INTERVAL_SECS + 1, || {
            sync_all(&[a, b], &cid, 4);
        });
        assert_eq!(a.mls_keying_status(cid.clone()).epoch, 2, "the PCS leaf Update advanced the epoch on the stale window");
        assert_eq!(b.mls_keying_status(cid.clone()).epoch, 2, "B converged on the healed epoch");

        // HEALED: the stolen epoch-1 sender_root cannot derive the epoch-2 content key, but A holds it.
        let real_key_2 = a.state.lock().unwrap().circles.iter().find(|c| c.id == cid).unwrap()
            .my_epoch_keys.get(&(MLS_EPOCH_BASE + 2)).copied().unwrap();
        assert_ne!(
            treekem::sender_key(&root1, &acct_a, &gidbytes, 2), real_key_2,
            "the exfiltrated epoch-1 sender_root opens NOTHING at epoch 2 (the compromise window closed)",
        );

        // The circle keeps working across the heal: content posted at epoch 2 round-trips.
        a.post(cid.clone(), "healed".into(), vec![], None, None, false, false, 5_000).unwrap();
        sync_all(&[a, b], &cid, 3);
        assert!(b.feed(cid.clone(), 6_000, None).iter().any(|m| m.body == "healed"), "post-heal content round-trips");
    }

    /// The `mls_replay` memo is keyed by every input the replay reads, so it must agree with an
    /// uncached replay before AND after the chain advances (a PCS Update adds a commit) — a stale
    /// hit here would pin a device to an old epoch's keys.
    #[test]
    fn mls_replay_memo_tracks_the_chain() {
        let agree = |s: &HavenSocial, cid: &str| -> u64 {
            let st = s.state.lock().unwrap();
            let shadow = st.shadow_trees.get(cid).expect("live circle has a shadow tree");
            let seed = st.device.as_ref().map(|d| d.secret_seed());
            for sd in [seed, None] {
                let a = mls_replay(shadow, sd);
                let a2 = mls_replay(shadow, sd); // a memo hit
                let b = mls_replay_uncached(shadow, sd);
                let key = |k: &Option<KeyingState>| {
                    k.as_ref().map(|k| (k.epoch, k.sender_root, k.init_secret, k.joiner_secret, k.cth, k.tip_hash, k.tree.clone()))
                };
                assert!(key(&a) == key(&b) && key(&a2) == key(&b), "memoized replay diverged from a fresh replay");
            }
            mls_replay_uncached(shadow, seed).map(|k| k.epoch).unwrap_or(0)
        };
        let (insts, cid, e1) = with_clock_advanced(0, || {
            let (insts, cid) = mls_capable_fleet(&[[73u8; 32], [74u8; 32]], &[[83u8; 32], [84u8; 32]], 0); // fs_bug_3's fleet
            flip_and_join(&insts, &cid);
            let e1 = agree(&insts[0], &cid);
            (insts, cid, e1)
        });
        assert_eq!(e1, 1);
        let (a, b) = (&insts[0], &insts[1]);
        with_clock_advanced(ROTATE_INTERVAL_SECS + 1, || sync_all(&[a, b], &cid, 4));
        let _clk = clock_guard();
        assert_eq!(agree(a, &cid), 2, "the memo followed the chain to the new epoch");
        assert_eq!(agree(b, &cid), 2);
    }

    // ═══════════════════════════════════════════════════════════════════════════════════════
    // STAGE 1 of the keying fix (docs/formal/STAGE1-STORED-STATE.md): random secrets, a stored
    // checkpoint, superseded secrets wiped, pre-change state still loads.
    // ═══════════════════════════════════════════════════════════════════════════════════════

    /// Author and persist keying state the way builds before stage 1 did, for this test thread,
    /// until dropped.
    struct LegacyKeying;
    impl LegacyKeying {
        fn on() -> Self {
            KEYING_LEGACY_MODE.with(|f| f.set(true));
            LegacyKeying
        }
    }
    impl Drop for LegacyKeying {
        fn drop(&mut self) {
            KEYING_LEGACY_MODE.with(|f| f.set(false));
        }
    }

    /// This device's live keying state (a clone of what replay yields).
    fn s1_state(s: &HavenSocial, cid: &str) -> KeyingState {
        let st = s.state.lock().unwrap();
        let seed = st.device.as_ref().map(|d| d.secret_seed());
        mls_replay(st.shadow_trees.get(cid).expect("shadow tree"), seed).expect("device derives its chain")
    }

    fn s1_commits(s: &HavenSocial, cid: &str) -> std::collections::BTreeMap<[u8; 32], Vec<u8>> {
        s.state.lock().unwrap().shadow_trees.get(cid).expect("shadow tree").commits.clone()
    }

    /// Make the committer's weekly leaf Update due and run it: one new epoch, no membership change.
    /// (Sets the window stamp back rather than moving the clock, so a test can do several.)
    fn s1_update(committer: &Arc<HavenSocial>, fleet: &[&Arc<HavenSocial>], cid: &str) {
        let before = committer.mls_keying_status(cid.to_string()).epoch;
        committer.state.lock().unwrap().circles.iter_mut().find(|c| c.id == cid).unwrap().rotated_at = 1;
        sync_all(fleet, cid, 4);
        for s in fleet {
            assert_eq!(s.mls_keying_status(cid.to_string()).epoch, before + 1, "the leaf Update advanced every device one epoch");
        }
    }

    /// A fresh engine on the same seeds, loaded from a saved blob — a kill + relaunch.
    fn s1_relaunch(account_seed: [u8; 32], device_seed: [u8; 32], blob: Vec<u8>) -> Arc<HavenSocial> {
        let r = HavenSocial::new(account_seed.to_vec()).unwrap();
        assert!(r.use_device_identity(device_seed.to_vec()));
        r.set_mls_keying(true);
        r.import_state(blob);
        r
    }

    /// Capability is not persisted: relaunched engines re-learn it from each other's profile cards.
    fn s1_reintroduce(fleet: &[&Arc<HavenSocial>]) {
        for (i, a) in fleet.iter().enumerate() {
            for (j, b) in fleet.iter().enumerate() {
                if i != j {
                    a.profile_seed_drop_version(b.my_bundle(), card(b, &format!("s1-{j}")));
                }
            }
        }
    }

    /// Every byte string in a state blob: base64 leaves, and (as older builds wrote them) arrays of
    /// byte values.
    fn s1_blob_bytes(blob: &[u8]) -> Vec<Vec<u8>> {
        fn walk(v: &serde_json::Value, out: &mut Vec<Vec<u8>>) {
            match v {
                serde_json::Value::String(s) => {
                    if let Ok(b) = data_encoding::BASE64.decode(s.as_bytes()) {
                        out.push(b);
                    }
                    out.push(s.as_bytes().to_vec());
                }
                serde_json::Value::Array(a) => {
                    let bytes: Option<Vec<u8>> =
                        a.iter().map(|x| x.as_u64().and_then(|n| u8::try_from(n).ok())).collect();
                    match bytes {
                        Some(b) if !b.is_empty() => out.push(b),
                        _ => a.iter().for_each(|x| walk(x, out)),
                    }
                }
                serde_json::Value::Object(o) => o.values().for_each(|x| walk(x, out)),
                _ => {}
            }
        }
        let v: serde_json::Value = serde_json::from_slice(blob).expect("state blob is JSON");
        let mut out = Vec::new();
        walk(&v, &mut out);
        out
    }

    fn s1_blob_has(leaves: &[Vec<u8>], secret: &[u8; 32]) -> bool {
        leaves.iter().any(|b| b.windows(32).any(|w| w == secret))
    }

    /// The blob's `shadow_trees[0]` object.
    fn s1_blob_shadow(blob: &[u8]) -> serde_json::Value {
        let v: serde_json::Value = serde_json::from_slice(blob).unwrap();
        v["shadow_trees"][0].clone()
    }

    /// Everything an attacker holding ONLY a device's long-term seed and the public commit chain
    /// can compute by running the pre-stage-1 derivation, playing `as_device`: rebuild the genesis
    /// from `H(root)`, take the leaf `H(root, as_device)`, then walk the chain — rebuilding the
    /// seed-holder's commits from `H(root, epoch)` and applying the rest. `None` if it cannot even
    /// start. Before stage 1 this reproduced the committer's real state at every epoch.
    fn s1_seed_only_replay(
        seed: [u8; 32],
        gid: &[u8],
        commits: &std::collections::BTreeMap<[u8; 32], Vec<u8>>,
        as_device: [u8; 32],
    ) -> Option<KeyingState> {
        let root = keying_secret_root(&seed, gid);
        let mut shadow = ShadowTree::new(gid.to_vec());
        shadow.commits = commits.clone();
        let (gh, gbytes) = keying_winning_genesis(&shadow)?;
        let gc = treekem::Commit::from_bytes(&gbytes).ok()?;
        let rebuilt = treekem::build_commit(
            &treekem::RatchetTree { slots: vec![] }, gid, 1, shadow_genesis_parent(gid), &shadow_genesis_cth(gid),
            &keying_base_init(&root), gc.sender_leaf, gc.proposals.clone(), None, |_| Vec::new(), |_| Vec::new(),
        )
        .ok()?;
        let leaf_index = gc.proposals.iter().position(|p| match &p.body {
            treekem::ProposalBody::Add { leaf_node } => {
                leaf_credential_ids(&leaf_node.device_credential).map(|(d, _)| d) == Some(as_device)
            }
            _ => false,
        })? as u32;
        shadow.my_welcomes.insert(gh, ShadowWelcome {
            epoch: 1,
            leaf_index,
            joiner_secret: rebuilt.schedule.joiner_secret,
            leaf_secret: keying_leaf_secret(&root, &as_device),
            cth: [0u8; 32],
            tree_bytes: Vec::new(),
        });
        mls_replay_outcome_uncached(&shadow, Some(seed)).0
    }

    /// PROOF (STAGE1-STORED-STATE.md (e)): in a circle created under stage 1, the committer's
    /// long-term device seed plus the public commit chain yields NO epoch secret — neither the
    /// genesis epoch nor the epoch after its leaf Update. The same attack run against a circle
    /// built the pre-change way recovers both, so the procedure is a real attack and not a check
    /// that passes for a trivial reason.
    #[test]
    fn stage1_new_epoch_secrets_are_not_derivable_from_the_seed_and_the_public_chain() {
        let _clk = clock_guard();
        let (seed_a, dev_a, dev_b) = ([71u8; 32], [81u8; 32], [82u8; 32]);
        let id = |d: [u8; 32]| Identity::from_seed(&d).public().node_id_bytes();
        let run = |legacy: bool| {
            let _mode = legacy.then(LegacyKeying::on);
            let (insts, cid) = mls_capable_fleet(&[seed_a, [72u8; 32]], &[dev_a, dev_b], 0);
            let (a, b) = (&insts[0], &insts[1]);
            flip_and_join(&insts, &cid);
            let real1 = s1_state(a, &cid);
            let genesis_only = s1_commits(b, &cid);
            s1_update(a, &[a, b], &cid);
            let real2 = s1_state(a, &cid);
            assert_eq!((real1.epoch, real2.epoch), (1, 2));
            let gid = cid.as_bytes().to_vec();
            // What the wire carried: B's commit store is exactly the public chain.
            let chain = s1_commits(b, &cid);
            let mut got: Vec<(u64, [u8; 32])> = Vec::new();
            for commits in [&genesis_only, &chain] {
                for as_device in [id(dev_a), id(dev_b)] {
                    if let Some(k) = s1_seed_only_replay(dev_a, &gid, commits, as_device) {
                        if let Some(root) = k.sender_root {
                            got.push((k.epoch, root));
                        }
                    }
                }
            }
            (got, real1.sender_root.unwrap(), real2.sender_root.unwrap())
        };

        let (got, real1, real2) = run(true);
        assert!(got.contains(&(1, real1)), "pre-change: the seed alone reproduces the genesis epoch secret");
        assert!(got.contains(&(2, real2)), "pre-change: the seed alone reproduces the post-Update epoch secret");

        let (got, real1, real2) = run(false);
        assert!(!got.is_empty(), "the attacker still computes SOMETHING — just not the circle's secrets");
        for (epoch, root) in &got {
            assert_ne!(*root, real1, "stage 1: the seed does not yield the genesis epoch secret (attacker epoch {epoch})");
            assert_ne!(*root, real2, "stage 1: the seed does not yield the post-Update epoch secret (attacker epoch {epoch})");
            assert_eq!(*epoch, 1, "the attacker's walk cannot get past the genesis: the Update's inputs are not seed-derived");
        }
    }

    /// The limit of stage 1, pinned so a later stage has to flip it deliberately: in a circle whose
    /// genesis was built BEFORE the change, every member's leaf secret is still `H(root, device)`.
    /// A post-upgrade Update uses a random leaf — but wraps its path secret to those leaf keys, so
    /// the committer's seed still opens it. Only a re-genesis (a later stage) closes this.
    #[test]
    fn stage1_does_not_heal_a_pre_change_circle_against_the_committer_seed() {
        let _clk = clock_guard();
        let (dev_a, dev_b) = ([81u8; 32], [82u8; 32]);
        let id = |d: [u8; 32]| Identity::from_seed(&d).public().node_id_bytes();
        let legacy = LegacyKeying::on();
        let (insts, cid) = mls_capable_fleet(&[[71u8; 32], [72u8; 32]], &[dev_a, dev_b], 0);
        let (a, b) = (&insts[0], &insts[1]);
        flip_and_join(&insts, &cid);
        drop(legacy);
        // The first Update authored under stage 1, on the pre-change genesis.
        s1_update(a, &[a, b], &cid);
        let real2 = s1_state(a, &cid);
        let gid = cid.as_bytes().to_vec();
        let chain = s1_commits(b, &cid);
        // Playing the committer, the seed no longer rebuilds the Update …
        let as_committer = s1_seed_only_replay(dev_a, &gid, &chain, id(dev_a)).unwrap();
        assert_eq!(as_committer.epoch, 1, "the Update's own inputs are random now");
        // … but playing a member whose leaf the seed determines, it simply applies it.
        let as_member = s1_seed_only_replay(dev_a, &gid, &chain, id(dev_b)).unwrap();
        assert_eq!(as_member.epoch, 2);
        assert_eq!(as_member.sender_root, real2.sender_root, "KNOWN GAP: pre-change leaves keep the circle seed-derivable until a re-genesis");
    }

    /// PROOF (STAGE1-STORED-STATE.md (b), (e)): once a device has checkpointed, its persisted blob
    /// holds no secret of an epoch older than the retention window — not the entry Welcome, not an
    /// old epoch's init / joiner / sender secret, not an old leaf or content key — for the committer
    /// and for a member. The checkpoint epoch's own init secret IS in the blob, so the scan is real.
    #[test]
    fn stage1_checkpointed_blob_holds_no_secret_older_than_the_window() {
        let _clk = clock_guard();
        let (insts, cid) = mls_capable_fleet(&[[71u8; 32], [72u8; 32]], &[[81u8; 32], [82u8; 32]], 0);
        let (a, b) = (&insts[0], &insts[1]);
        flip_and_join(&insts, &cid);
        let gid = cid.as_bytes().to_vec();
        let accts = [Identity::from_seed(&[71u8; 32]).public().node_id_bytes(), Identity::from_seed(&[72u8; 32]).public().node_id_bytes()];
        // Per epoch: every secret either device derives or holds.
        let mut history: Vec<(u64, Vec<[u8; 32]>, [u8; 32])> = Vec::new(); // (epoch, secrets, init)
        let record = |history: &mut Vec<(u64, Vec<[u8; 32]>, [u8; 32])>| {
            let (ka, kb) = (s1_state(a, &cid), s1_state(b, &cid));
            assert_eq!(ka.sender_root, kb.sender_root, "committer and member agree on the epoch");
            let root = ka.sender_root.unwrap();
            let mut secrets = vec![root, ka.init_secret.unwrap(), ka.joiner_secret.unwrap()];
            let mine = ka.my_private.as_ref().unwrap();
            secrets.push(mine.leaf_secret); // the committer's leaf is replaced by every Update
            secrets.extend(mine.path_secrets.values().copied());
            secrets.extend(accts.iter().map(|acct| treekem::sender_key(&root, acct, &gid, ka.epoch)));
            history.push((ka.epoch, secrets, ka.init_secret.unwrap()));
        };
        record(&mut history);
        let member_leaf = s1_state(b, &cid).my_private.as_ref().unwrap().leaf_secret;
        for _ in 0..6 {
            s1_update(a, &[a, b], &cid);
            record(&mut history);
        }
        let tip = history.last().unwrap().0;
        assert_eq!(tip, 7);
        let floor = tip - (KEYING_FINAL_DEPTH as u64 - 1); // the checkpoint epoch

        for (name, s) in [("committer", a), ("member", b)] {
            {
                let st = s.state.lock().unwrap();
                let shadow = st.shadow_trees.get(&cid).unwrap();
                assert_eq!(shadow.checkpoint.as_ref().map(|ck| ck.state.epoch), Some(floor), "{name}: checkpoint sits F-1 epochs behind the tip");
                assert!(shadow.my_welcomes.is_empty(), "{name}: the entry Welcome was wiped (and its re-delivery refused)");
                assert!(shadow.own_builds.values().all(|b| b.epoch > floor), "{name}: build records at or below the checkpoint were wiped");
                assert!(shadow.my_secret_root.is_none(), "{name}: no keying root is held");
            }
            let blob = s.export_state();
            let leaves = s1_blob_bytes(&blob);
            let (_, _, ck_init) = history.iter().find(|(e, _, _)| *e == floor).unwrap();
            assert!(s1_blob_has(&leaves, ck_init), "{name}: the checkpoint epoch's init secret is in the blob (the scan can see secrets)");
            for (epoch, secrets, _) in history.iter().filter(|(e, _, _)| *e < floor) {
                for (i, secret) in secrets.iter().enumerate() {
                    assert!(!s1_blob_has(&leaves, secret), "{name}: blob still holds secret #{i} of epoch {epoch} (window starts at {floor})");
                }
            }
            assert!(s1_blob_shadow(&blob)["my_secret_root"].is_null(), "{name}: no root is written");
        }
        // What stage 1 leaves in place, stated as assertions. A member never refreshes its leaf. And
        // the committer that assigned it can still recover it — but only with its seed AND its state:
        // the stored copy is wrapped, so the blob alone does not hold it.
        assert!(s1_blob_has(&s1_blob_bytes(&b.export_state()), &member_leaf), "KNOWN GAP: the member's leaf secret is unchanged since genesis");
        assert!(!s1_blob_has(&s1_blob_bytes(&a.export_state()), &member_leaf), "the committer's blob does not hold the member's leaf secret in the clear");
        {
            let st = a.state.lock().unwrap();
            let shadow = st.shadow_trees.get(&cid).unwrap();
            let b_dev = Identity::from_seed(&[82u8; 32]).public().node_id_bytes();
            assert_eq!(
                keying_known_leaf_secrets(shadow, &[81u8; 32], &gid, &b_dev).first(), Some(&member_leaf),
                "KNOWN GAP: seed + stored state together still give the committer the member's leaf secret",
            );
            assert_ne!(
                keying_known_leaf_secrets(shadow, &[99u8; 32], &gid, &b_dev).first(), Some(&member_leaf),
                "the stored assignment is useless without the committer's seed",
            );
        }

        // And the circle is none the worse for what was wiped.
        a.post(cid.clone(), "still-flowing".into(), vec![], None, None, false, false, 9_000).unwrap();
        sync_all(&[a, b], &cid, 3);
        assert!(b.feed(cid.clone(), 10_000, None).iter().any(|m| m.body == "still-flowing"));
    }

    /// A checkpointed device restarts from its blob and carries on; and an OLD blob (saved while it
    /// still held its Welcome) merged into the running engine does not put the Welcome back.
    #[test]
    fn stage1_checkpoint_survives_restart_and_an_old_blob_resurrects_nothing() {
        let _clk = clock_guard();
        let (insts, cid) = mls_capable_fleet(&[[71u8; 32], [72u8; 32]], &[[81u8; 32], [82u8; 32]], 0);
        let (a, b) = (&insts[0], &insts[1]);
        flip_and_join(&insts, &cid);
        let old_blob = b.export_state();
        assert!(!b.state.lock().unwrap().shadow_trees.get(&cid).unwrap().my_welcomes.is_empty(), "epoch 1: the Welcome is still the entry point");
        for _ in 0..5 {
            s1_update(a, &[a, b], &cid);
        }
        b.import_state(old_blob);
        {
            let st = b.state.lock().unwrap();
            let shadow = st.shadow_trees.get(&cid).unwrap();
            assert!(shadow.my_welcomes.is_empty(), "the old blob's Welcome was refused");
            assert_eq!(shadow.checkpoint.as_ref().map(|ck| ck.state.epoch), Some(3));
        }
        // Both relaunch from their checkpointed blobs: same epoch, nothing re-minted, content flows.
        let tree_wires = |s: &Arc<HavenSocial>| -> std::collections::BTreeSet<Vec<u8>> {
            s.sync_envelopes(cid.clone())
                .into_iter()
                .filter(|e| matches!(e.first(), Some(&TAG_MLS_COMMIT) | Some(&TAG_MLS_WELCOME)))
                .collect()
        };
        let before = tree_wires(a);
        let a2 = s1_relaunch([71u8; 32], [81u8; 32], a.export_state());
        let b2 = s1_relaunch([72u8; 32], [82u8; 32], b.export_state());
        s1_reintroduce(&[&a2, &b2]);
        assert!(tree_wires(&a2).is_subset(&before), "the relaunched committer minted no new tree wire");
        for s in [&a2, &b2] {
            assert_eq!(s.mls_keying_status(cid.clone()).state, "live");
            assert_eq!(s.mls_keying_status(cid.clone()).epoch, 6);
        }
        s1_update(&a2, &[&a2, &b2], &cid);
        a2.post(cid.clone(), "from-a2".into(), vec![], None, None, false, false, 9_000).unwrap();
        b2.post(cid.clone(), "from-b2".into(), vec![], None, None, false, false, 9_100).unwrap();
        sync_all(&[&a2, &b2], &cid, 4);
        assert!(b2.feed(cid.clone(), 10_000, None).iter().any(|m| m.body == "from-a2"));
        assert!(a2.feed(cid.clone(), 10_000, None).iter().any(|m| m.body == "from-b2"));
    }

    /// Strip the stage-1 fields from a blob written in the tests' pre-change mode, after checking
    /// they are empty — leaving byte-for-byte the shape a build before stage 1 wrote.
    fn s1_pre_change_blob(blob: Vec<u8>, expect_root: bool) -> Vec<u8> {
        let mut v: serde_json::Value = serde_json::from_slice(&blob).unwrap();
        let sh = v["shadow_trees"][0].as_object_mut().expect("one shadow tree");
        assert_eq!(!sh["my_secret_root"].is_null(), expect_root, "a pre-change committer persisted its keying root");
        assert!(!sh["welcomes"].as_array().unwrap().is_empty(), "a pre-change device kept its Welcome");
        for k in ["checkpoint", "own_builds", "assigned_leaves"] {
            let empty = match sh.remove(k).expect("field present") {
                serde_json::Value::String(s) => s.is_empty(),
                serde_json::Value::Array(a) => a.is_empty(),
                _ => false,
            };
            assert!(empty, "pre-change mode wrote nothing into `{k}`");
        }
        serde_json::to_vec(&v).unwrap()
    }

    /// UPGRADE — committer and member. A circle built, keyed and advanced by pre-change builds is
    /// saved; both devices relaunch on stage 1 from those blobs. Nothing is re-minted, both stay on
    /// the epoch they were on, every earlier post is still there, and the chain carries on with
    /// random Updates until both have checkpointed — at which point the committer's blob holds no
    /// root and neither blob holds the pre-change Welcome.
    #[test]
    fn stage1_upgrade_loads_pre_change_committer_and_member_state() {
        let _clk = clock_guard();
        let (acct_a, acct_b, dev_a, dev_b) = ([71u8; 32], [72u8; 32], [81u8; 32], [82u8; 32]);
        let legacy = LegacyKeying::on();
        let (insts, cid) = mls_capable_fleet(&[acct_a, acct_b], &[dev_a, dev_b], 0);
        let (a, b) = (&insts[0], &insts[1]);
        flip_and_join(&insts, &cid);
        a.post(cid.clone(), "a-before".into(), vec![], None, None, false, false, 1_000).unwrap();
        b.post(cid.clone(), "b-before".into(), vec![], None, None, false, false, 1_100).unwrap();
        sync_all(&[a, b], &cid, 3);
        s1_update(a, &[a, b], &cid); // a seed-derived Update: epoch 2
        a.post(cid.clone(), "a-epoch2".into(), vec![], None, None, false, false, 1_200).unwrap();
        sync_all(&[a, b], &cid, 3);
        let gid = cid.as_bytes().to_vec();
        let old_root = keying_secret_root(&dev_a, &gid);
        let old_joiner_1 = {
            let st = b.state.lock().unwrap();
            st.shadow_trees.get(&cid).unwrap().my_welcomes.values().next().unwrap().joiner_secret
        };
        let wires = |s: &Arc<HavenSocial>| -> std::collections::BTreeSet<Vec<u8>> {
            s.sync_envelopes(cid.clone())
                .into_iter()
                .filter(|e| matches!(e.first(), Some(&TAG_MLS_COMMIT) | Some(&TAG_MLS_WELCOME)))
                .collect()
        };
        let before = wires(a);
        let blob_a = s1_pre_change_blob(a.export_state(), true);
        let blob_b = s1_pre_change_blob(b.export_state(), false);
        assert!(s1_blob_has(&s1_blob_bytes(&blob_a), &old_root));
        drop(legacy);

        // ── the upgrade ──
        let a2 = s1_relaunch(acct_a, dev_a, blob_a);
        let b2 = s1_relaunch(acct_b, dev_b, blob_b);
        s1_reintroduce(&[&a2, &b2]);
        assert!(wires(&a2).is_subset(&before), "the upgraded committer minted no new tree wire");
        for (name, s) in [("committer", &a2), ("member", &b2)] {
            assert_eq!(s.mls_keying_status(cid.clone()).state, "live", "{name} is live after the upgrade");
            assert_eq!(s.mls_keying_status(cid.clone()).epoch, 2, "{name} is on the epoch it was on");
            let feed = s.feed(cid.clone(), 5_000, None);
            for body in ["a-before", "b-before", "a-epoch2"] {
                assert!(feed.iter().any(|m| m.body == body), "{name} still has `{body}`");
            }
        }
        assert!(a2.state.lock().unwrap().shadow_trees.get(&cid).unwrap().my_secret_root.is_none(), "the persisted root was not loaded");
        assert!(!s1_blob_has(&s1_blob_bytes(&a2.export_state()), &old_root), "and is not written back");

        // The chain carries on across the boundary: seed-derived commit 2, then random ones.
        for _ in 0..4 {
            s1_update(&a2, &[&a2, &b2], &cid);
        }
        a2.post(cid.clone(), "a-after".into(), vec![], None, None, false, false, 6_000).unwrap();
        b2.post(cid.clone(), "b-after".into(), vec![], None, None, false, false, 6_100).unwrap();
        sync_all(&[&a2, &b2], &cid, 4);
        for (name, s) in [("committer", &a2), ("member", &b2)] {
            let feed = s.feed(cid.clone(), 7_000, None);
            for body in ["a-before", "b-before", "a-epoch2", "a-after", "b-after"] {
                assert!(feed.iter().any(|m| m.body == body), "{name} reads `{body}` after the upgrade");
            }
            let st = s.state.lock().unwrap();
            let shadow = st.shadow_trees.get(&cid).unwrap();
            assert_eq!(shadow.checkpoint.as_ref().map(|ck| ck.state.epoch), Some(3), "{name} checkpointed past the pre-change epochs");
            assert!(shadow.my_welcomes.is_empty(), "{name}: the pre-change Welcome was wiped");
        }
        for (name, s) in [("committer", &a2), ("member", &b2)] {
            let leaves = s1_blob_bytes(&s.export_state());
            assert!(!s1_blob_has(&leaves, &old_joiner_1), "{name}: the genesis joiner secret is gone from the blob");
            assert!(!s1_blob_has(&leaves, &old_root), "{name}: no keying root in the blob");
        }
        // And a second relaunch, now from stage-1 blobs that still contain a pre-change commit.
        let a3 = s1_relaunch(acct_a, dev_a, a2.export_state());
        s1_reintroduce(&[&a3, &b2]);
        assert_eq!(a3.mls_keying_status(cid.clone()).epoch, 6);
        s1_update(&a3, &[&a3, &b2], &cid);
    }

    /// UPGRADE — the sleeper. A device whose leaf was assigned by a pre-change committer loses its
    /// keying state after the upgrade; the upgraded committer can still re-Welcome it (the leaf
    /// secret it has to deliver is the seed-derived one), and the sleeper re-enters at the live epoch.
    #[test]
    fn stage1_upgraded_committer_rewelcomes_a_pre_change_sleeper() {
        let _clk = clock_guard();
        let accts = [[1u8; 32], [2u8; 32], [3u8; 32]];
        let devs = [[11u8; 32], [12u8; 32], [13u8; 32]];
        let legacy = LegacyKeying::on();
        let (insts, cid) = mls_capable_fleet(&accts, &devs, 0);
        flip_and_join(&insts, &cid);
        insts[0].post(cid.clone(), "history".into(), vec![], None, None, false, false, 1_000).unwrap();
        sync_all(&[&insts[0], &insts[1], &insts[2]], &cid, 3);
        let blobs: Vec<Vec<u8>> = insts.iter().enumerate().map(|(i, s)| s1_pre_change_blob(s.export_state(), i == 0)).collect();
        drop(legacy);
        let up: Vec<Arc<HavenSocial>> =
            blobs.into_iter().enumerate().map(|(i, blob)| s1_relaunch(accts[i], devs[i], blob)).collect();
        let (a, b, c) = (&up[0], &up[1], &up[2]);
        s1_reintroduce(&[a, b, c]);
        sync_all(&[a, b, c], &cid, 2);
        // The epoch moves while C is away, and C's keying state lapses entirely.
        s1_update(a, &[a, b], &cid);
        {
            let mut st = c.state.lock().unwrap();
            let shadow = st.shadow_trees.get_mut(&cid).unwrap();
            shadow.my_welcomes.clear();
            shadow.checkpoint = None;
        }
        assert_ne!(c.mls_keying_status(cid.clone()).state, "live");
        let c_dev = hex(&Identity::from_seed(&devs[2]).public().node_id_bytes());
        assert!(a.mls_rewelcome(cid.clone(), c_dev), "the upgraded committer re-Welcomes a leaf it assigned before the change");
        sync_all(&[a, b, c], &cid, 8);
        assert_eq!(c.mls_keying_status(cid.clone()).state, "live");
        assert_eq!(c.mls_keying_status(cid.clone()).epoch, 2);
        assert!(c.feed(cid.clone(), 3_000, None).iter().any(|m| m.body == "history"), "the sleeper still has its history");
        a.post(cid.clone(), "post-reentry".into(), vec![], None, None, false, false, 4_000).unwrap();
        sync_all(&[a, b, c], &cid, 4);
        assert!(c.feed(cid.clone(), 5_000, None).iter().any(|m| m.body == "post-reentry"));
    }

    /// THE FORK RULE (STAGE1-STORED-STATE.md (b)). A stale copy of the committer authors an Update
    /// on an old tip, and its commit out-hashes the one the fleet took there.
    ///  * While the fleet's branch is shorter than `KEYING_FINAL_DEPTH`, the hash rule decides, as
    ///    it always has: a device that can still reach the fork point switches to the late commit.
    ///  * Once the fleet's branch is that deep it is final: a device still holding the old state
    ///    stays on it, and so do the checkpointed devices (which could not have followed anyway) —
    ///    the two kinds of device agree, which is the property deletion needs.
    #[test]
    fn stage1_a_deep_branch_is_final_and_a_shallow_fork_still_resolves_by_hash() {
        let _clk = clock_guard();
        let (acct_a, acct_b, dev_a, dev_b) = ([71u8; 32], [72u8; 32], [81u8; 32], [82u8; 32]);
        fn commit_at(s: &Arc<HavenSocial>, cid: &str, epoch: u64) -> Vec<([u8; 32], Vec<u8>)> {
            s1_commits(s, cid)
                .into_iter()
                .filter(|(_, b)| treekem::Commit::from_bytes(b).map(|c| c.epoch == epoch).unwrap_or(false))
                .collect()
        }
        // A fleet at epoch 3, B's state as saved at the fork point (epoch 2), and a late epoch-3
        // commit — authored by a stale relaunch of the committer on the epoch-2 tip — that
        // out-hashes the one the fleet took. Each stale try is a coin weighted by where the real
        // commit's hash fell: a real hash near the top loses to almost nothing, so 64 tries on ONE
        // fleet fail about once in 65 runs (it did, in a release gate). A fleet whose real commit
        // cannot be beaten in 64 tries is thrown away and another is built; eight such fleets in a
        // row is (1/65)^8.
        let (insts, cid, early_b, real3, rival) = (0..8)
            .find_map(|_| {
                let (insts, cid) = mls_capable_fleet(&[acct_a, acct_b], &[dev_a, dev_b], 0);
                flip_and_join(&insts, &cid);
                let (a, b) = (&insts[0], &insts[1]);
                s1_update(a, &[a, b], &cid); // epoch 2 — the fork point
                let (stale_a, early_b) = (a.export_state(), b.export_state());
                s1_update(a, &[a, b], &cid); // epoch 3 — the commit the fleet took
                let real3 = commit_at(a, &cid, 3)[0].0;
                let rival = (0..64).find_map(|_| {
                    let stale = s1_relaunch(acct_a, dev_a, stale_a.clone());
                    stale.profile_seed_drop_version(b.my_bundle(), card(b, "stale"));
                    stale.state.lock().unwrap().circles.iter_mut().find(|c| c.id == cid).unwrap().rotated_at = 1;
                    let _ = stale.sync_envelopes(cid.clone());
                    let authored = commit_at(&stale, &cid, 3);
                    assert_eq!(authored.len(), 1, "the stale committer authors exactly one epoch-3 commit on the epoch-2 tip");
                    authored.into_iter().find(|(h, _)| *h > real3)
                })?;
                Some((insts, cid, early_b, real3, rival))
            })
            .expect("a late epoch-3 commit with the larger hash");
        let (a, b) = (&insts[0], &insts[1]);
        assert_ne!(rival.0, real3);

        // A device that still holds its epoch-2 state (B, as saved before epoch 3) and now sees both.
        let holder = s1_relaunch(acct_b, dev_b, early_b);
        let replay_with = |chain: &std::collections::BTreeMap<[u8; 32], Vec<u8>>| -> KeyingState {
            let mut st = holder.state.lock().unwrap();
            let seed = st.device.as_ref().map(|d| d.secret_seed());
            let shadow = st.shadow_trees.get_mut(&cid).unwrap();
            assert!(shadow.checkpoint.is_none(), "the holder can still reach the fork point");
            shadow.commits = chain.clone();
            shadow.commits.insert(rival.0, rival.1.clone());
            mls_replay_outcome_uncached(shadow, seed).0.unwrap()
        };

        // Shallow: the fleet's branch is 3 → 4 → 5 (depth 3 < 4). Hash decides, exactly as before.
        s1_update(a, &[a, b], &cid);
        s1_update(a, &[a, b], &cid);
        let shallow = replay_with(&s1_commits(a, &cid));
        assert_eq!((shallow.epoch, shallow.tip_hash), (3, rival.0), "a fork shallower than the window still resolves by hash");

        // Deep: one more commit makes the fleet's branch 3 → 6 (depth 4). It is final.
        s1_update(a, &[a, b], &cid);
        let tip6 = s1_state(a, &cid).tip_hash;
        let deep = replay_with(&s1_commits(a, &cid));
        assert_eq!((deep.epoch, deep.tip_hash), (6, tip6), "a device that could follow the late commit stays on the final branch");

        // The checkpointed fleet is handed the late commit: nothing moves, and content still flows.
        for s in [a, b] {
            let _ = s.receive(cid.clone(), tagged(TAG_MLS_COMMIT, &rival.1));
            assert_eq!(s.mls_keying_status(cid.clone()).state, "live");
            assert_eq!(s.mls_keying_status(cid.clone()).epoch, 6);
            assert_eq!(s1_state(s, &cid).tip_hash, tip6);
        }
        a.post(cid.clone(), "after-late-fork".into(), vec![], None, None, false, false, 9_000).unwrap();
        sync_all(&[a, b], &cid, 3);
        assert!(b.feed(cid.clone(), 10_000, None).iter().any(|m| m.body == "after-late-fork"));
        // And the committer authors exactly one commit per tip, however often it is asked.
        let n = s1_commits(a, &cid).len();
        sync_all(&[a, b], &cid, 3);
        assert_eq!(s1_commits(a, &cid).len(), n, "no further commit was minted on an unchanged tip");
    }

    /// Measurement, not an assertion: the engine-lock hold of a bundle in a LIVE TreeKEM circle.
    /// The tree bookkeeping (chain replay, join ack, keying refresh) runs under the lock on every
    /// bundle — including the head-only one each post uploads.
    /// `cargo test -p haven_ffi --lib mls_bundle_lock_hold_benchmark -- --ignored --nocapture`
    #[test]
    #[ignore = "benchmark; run explicitly with --ignored --nocapture"]
    fn mls_bundle_lock_hold_benchmark() {
        let _clk = clock_guard();
        let (insts, cid) = mls_capable_fleet(
            &[[101u8; 32], [102u8; 32], [103u8; 32]], &[[111u8; 32], [112u8; 32], [113u8; 32]], 0);
        flip_and_join(&insts, &cid);
        let a = &insts[0];
        assert!(a.mls_keying_status(cid.clone()).epoch >= 1, "the circle is live on the tree");
        for i in 0..40u64 {
            a.post(cid.clone(), format!("tree post {i}"), vec![], None, None, false, false, 2_000 + i).unwrap();
        }
        let _ = a.epoch_sync_bundle_paged(&cid, true, 0, false, 0);
        for _ in 0..3 {
            let (t_head, h_head, _) = time_bundle(a, &cid, true, 0, true, 0);
            let (t_page, h_page, _) = time_bundle(a, &cid, false, 40, false, 0);
            eprintln!(
                "MLSBENCH head_only total={t_head:>10.3?} hold={h_head:>10.3?} | page40 total={t_page:>10.3?} hold={h_page:>10.3?}"
            );
        }
    }

    /// §9 M5 / §6.3-3 — Welcome retention is BOUNDED, not pinned forever. The committer issues a fresh
    /// `joiner_secret` per epoch and does not keep serving the old one: once the weekly cadence
    /// advances the epoch, the prior epoch's joiner material no longer keys the live epoch, so an
    /// un-consumed Welcome goes stale within the rotation window (tighter than the 30-day mailbox TTL)
    /// and re-entry needs a fresh, current-epoch Welcome.
    #[test]
    fn fs_bug_3_welcome_joiner_secret_retention_is_bounded() {
        // Setup runs with the clock held EXCLUSIVELY (a zero advance): a parallel clock-advancing
        // test otherwise leaks a week of skew into flip_and_join's bundles, which fires the PCS
        // Update early and reads back epoch 2 at the "epoch 1" assert (seen under a loaded suite).
        let (insts, cid, e1, root1, js1) = with_clock_advanced(0, || {
            let (insts, cid) = mls_capable_fleet(&[[73u8; 32], [74u8; 32]], &[[83u8; 32], [84u8; 32]], 0);
            flip_and_join(&insts, &cid);
            let (e1, root1, _i1, js1) = mls_capture_state(&insts[0], &cid);
            (insts, cid, e1, root1, js1)
        });
        let (a, b) = (&insts[0], &insts[1]);
        assert_eq!(e1, 1);

        with_clock_advanced(ROTATE_INTERVAL_SECS + 1, || {
            sync_all(&[a, b], &cid, 4);
        });
        let (e2, root2, _i2, js2) = mls_capture_state(a, &cid);
        assert_eq!(e2, 2, "the epoch advanced via the PCS cadence");
        // The committer does NOT pin/reuse the old joiner_secret — it derives a fresh one per epoch.
        assert_ne!(js1, js2, "a fresh joiner_secret per epoch — the old one is not pinned");
        // A Welcome carrying the epoch-1 joiner_secret keys only epoch-1 material, which is superseded
        // at the live epoch: retaining it past the epoch admits no one at epoch 2.
        assert_ne!(root1, root2, "the epoch-1 Welcome material does not key the live epoch (retention bounded)");
    }

    /// §9 M5 / §6.3-4 — the re-seal lane is not a hidden long-lived archive key. History authored at
    /// epoch 0 is re-sealed under the CURRENT epoch on every full bundle; after enough weekly
    /// rotations the epoch-0 key is PRUNED (deleted) from the author, yet a peer still reads the old
    /// post — because it rides the current epoch key, exactly as §6.1 claims, with no archive key
    /// preserving old-epoch readability.
    #[test]
    fn fs_bug_4_reseal_reads_history_under_the_current_epoch_only() {
        let a = HavenSocial::new([92u8; 32].to_vec()).unwrap();
        let b = HavenSocial::new([93u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        a.add_contact_bundle(cid.clone(), b.my_bundle()).unwrap();
        b.add_contact_bundle(cid.clone(), a.my_bundle()).unwrap();
        with_clock_advanced(0, || {
            a.post(cid.clone(), "authored-at-epoch-0".into(), vec![], None, None, false, false, 1).unwrap();
            sync(&a, &b, &cid);
            sync(&a, &b, &cid);
            assert!(
                b.feed(cid.clone(), 10_000, None).iter().any(|m| m.body == "authored-at-epoch-0"),
                "control: the post is readable at epoch 0",
            );
        });
        // Roll the clock forward one week at a time so a full bundle rotates once per step (each stamps
        // `rotated_at`), past the KEEP_EPOCHS window — this DELETES the epoch-0 key from the author.
        for wk in 1..=6u64 {
            with_clock_advanced(ROTATE_INTERVAL_SECS * wk + 1, || {
                sync(&a, &b, &cid);
                sync(&a, &b, &cid);
            });
        }
        let epoch_now = a.state.lock().unwrap().circles[0].my_epoch;
        assert!(epoch_now >= 5, "the author rotated well past the 4-epoch window (was {epoch_now})");
        assert!(
            !a.state.lock().unwrap().circles[0].my_epoch_keys.contains_key(&0),
            "the epoch-0 key is genuinely DELETED — no long-lived archive key survives",
        );
        // Yet the epoch-0 post is still readable: it was re-sealed under the CURRENT epoch each bundle.
        assert!(
            b.feed(cid.clone(), 10_000, None).iter().any(|m| m.body == "authored-at-epoch-0"),
            "history re-sealed under the current epoch stays readable after the old key is deleted",
        );
    }

    /// §9 M5 / §6.3-5 — `merge_circle` (import) UNIONS epoch keys, then RE-PRUNES, so a stale exported
    /// blob carrying keys the pruner already deleted cannot resurrect the window past KEEP_EPOCHS = 4.
    #[test]
    fn fs_bug_5_merge_does_not_resurrect_pruned_epoch_keys() {
        let _clk = clock_guard();
        let a = HavenSocial::new([94u8; 32].to_vec()).unwrap();
        let b = HavenSocial::new([95u8; 32].to_vec()).unwrap();
        let cid = DEFAULT_CIRCLE.to_string();
        a.add_contact_bundle(cid.clone(), b.my_bundle()).unwrap();
        b.add_contact_bundle(cid.clone(), a.my_bundle()).unwrap();
        a.post(cid.clone(), "seed".into(), vec![], None, None, false, false, 1).unwrap();

        // Craft an OLD exported blob whose circle carries SIX epoch keys — as if it predates a prune
        // or was unioned across devices — well past the 4-epoch window.
        let mut ps: PersistState = serde_json::from_slice(&a.export_state()).unwrap();
        let ci = ps.circles.iter().position(|c| c.id == cid).unwrap();
        ps.circles[ci].my_epoch_keys = (10u64..16).map(|e| (e, [e as u8; 32])).collect();
        let blob = serde_json::to_vec(&ps).unwrap();

        // A fresh instance (same identity) imports the stale blob; the union is immediately re-pruned.
        let c = HavenSocial::new([94u8; 32].to_vec()).unwrap();
        c.import_state(blob);
        let keys: Vec<u64> = {
            let st = c.state.lock().unwrap();
            let cc = st.circles.iter().find(|cc| cc.id == cid).unwrap();
            cc.my_epoch_keys.keys().copied().collect()
        };
        assert_eq!(keys.len(), 4, "import unions then RE-PRUNES: the retained window stays 4, no resurrection");
        assert!(!keys.contains(&10) && !keys.contains(&11), "the oldest injected epochs are NOT resurrected");
        assert!(keys.contains(&14) && keys.contains(&15), "the newest epochs within the window are retained");
    }
}

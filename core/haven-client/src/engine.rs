//! The desktop counterpart of the iOS `FeedStore` / Android `HavenNet` networking core:
//! owns the [`HavenSocial`] engine and the [`HavenNode`] iroh transport, speaks the
//! byte-exact [`crate::wire`] protocol, drives the Hello/Event handshake, persists state,
//! and runs the circle relay/mailbox so a Windows PC forms circles and exchanges posts
//! with an iPhone or Android phone.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Weak};
/// NON-POISONING mutex, aliased over the whole engine.
///
/// `std::sync::Mutex` poisons: if any thread panics while holding one, every later `.lock()`
/// returns Err and the usual `.unwrap()` turns that into a second panic. With ~400 lock sites in
/// this file that means ONE panic anywhere takes the entire app down, reported at whatever
/// unrelated line happens to touch that lock next.
///
/// That is not theoretical. A `now - stamp` underflow in a stale-timer check poisoned `dyn_state`,
/// and the process aborted inside `relay_status` — code with nothing to do with the fault — after
/// silently killing the QA driver thread on the way. Chasing it started at the innocent line.
///
/// parking_lot does not poison. A panic still fails whatever it was doing, but the mutex stays
/// usable and the blast radius is the one operation instead of the process.
///
/// Note the guards are `!Send`, so holding one across an `.await` is now a COMPILE error rather
/// than a latent deadlock — worth keeping in mind when this shape appears.
#[cfg(not(target_arch = "wasm32"))]
use parking_lot::Mutex as StdMutex;
#[cfg(target_arch = "wasm32")]
use browser_lock::Mutex as StdMutex;

/// In a browser there is exactly one thread, so a lock that is already held when it is asked for
/// is held by a caller further up THIS stack, and waiting for it can never end. parking_lot's
/// single-threaded wait is a spin, which freezes the whole page (WebKit froze this way, minutes,
/// with nothing in any log). Here the same situation is a panic that names the call site, which
/// the page reports and which is fixable.
#[cfg(target_arch = "wasm32")]
mod browser_lock {
    pub struct Mutex<T>(parking_lot::Mutex<T>);

    impl<T> Mutex<T> {
        pub fn new(v: T) -> Self {
            Self(parking_lot::Mutex::new(v))
        }
        #[track_caller]
        pub fn lock(&self) -> parking_lot::MutexGuard<'_, T> {
            match self.0.try_lock() {
                Some(g) => g,
                None => panic!("[haven panic] a lock was asked for again while this call already holds it, at {}", std::panic::Location::caller()),
            }
        }
    }

    impl<T: Default> Default for Mutex<T> {
        fn default() -> Self {
            Self::new(T::default())
        }
    }
}
use web_time::{SystemTime, UNIX_EPOCH};

use anyhow::Result;
use base64::Engine as _; // for `.encode` on the base64 engine (this module's `Engine` is unrelated)
use haven_ffi::{parse_link, Account, CircleUpgradeOffer, FeedItemFfi, HavenSocial, TrackRefFfi};
use crate::transport::{HavenNode, InboundListener, RelayClient, RelayServerHandle};
use haven_s3::{S3Config, S3Mailbox};
use sha2::{Digest, Sha256};
use crate::host::AppHandle;
use tokio::sync::Mutex as TokioMutex;

use crate::callwire;
use crate::localmedia::LocalMedia;
use crate::store::{self, Contact, Paths, Prefs, Profile};
use crate::wire;

/// "Load history from your relays" — the deep relay-mailbox pass (a child module so it can use the
/// engine's relay plumbing directly).
#[path = "relayhistory.rs"]
pub mod relayhistory;

/// The history hand-off between devices of one account (a child module for the same reason).
#[path = "historyhandoff.rs"]
pub mod historyhandoff;

/// Per-item media keys between devices of one account (DECISIONS D27).
#[path = "mediakeys.rs"]
pub mod mediakeys;
#[path = "heldposts.rs"]
pub mod heldposts;
/// An alert waits for its content.
#[path = "alerthold.rs"]
mod alerthold;

pub const DEFAULT_CIRCLE: &str = "default";

/// The image a GIF reaction (`gif:<ref>`) shows.
fn reaction_gif(emoji: &str) -> Option<String> {
    emoji.strip_prefix("gif:").filter(|r| !r.is_empty()).map(str::to_string)
}

/// The push Worker — also hosts the content-free moderation ledger (`/flag`).
pub const PUSH_RELAY: &str = "https://haven-push.wemiller.workers.dev";
/// Largest base64 event the push Worker will inline (it budgets 3900 chars for payload + event).
const PUSH_INLINE_MAX_B64: usize = 3_000;

/// One configured relay's full state for the Relays hub UI (active + inactive).
#[derive(Clone)]
pub struct RelayDetail {
    pub node_hex: String,
    pub name: String,
    pub active: bool,
    pub is_s3: bool,
    pub is_default: bool,
    pub hosted: bool,
    pub reachable: bool,
}

/// Someone who said hello but we haven't approved yet.
#[derive(Clone)]
pub struct PendingRequest {
    pub id_hex: String,
    pub name: String,
    pub verify_hex: String,
    pub bundle: Vec<u8>,
}

#[derive(Default)]
struct DynState {
    /// What the page asked for and has not been fetched yet ([`Engine::media_want`]).
    web_queue: crate::wantqueue::WantQueue,
    /// Which circles had no relay list of their own and what they could use, as last looked at — see
    /// [`crate::relayscope::KeylessScopeWatch`] and [`Engine::rescope_keyless_circles`].
    keyless_watch: crate::relayscope::KeylessScopeWatch,
    keyless_rescope_pending: bool,
    /// Relay announces (frame 19) that beat this device's copy of the circle's key — see
    /// [`crate::relayparking`]. Re-processed on the next hello / event / heartbeat.
    parked_relay_announces: crate::relayparking::RelayAnnounceParking,
    /// "author|circle" -> last time we nudged them to re-announce their circle relay (we know none).
    intro_nudged_at: HashMap<String, u64>,
    /// ref -> (re-asks so far, last at ms) after a relay hint this relay-less device could not use.
    hint_reasks: HashMap<String, (usize, u64)>,
    pending: Vec<PendingRequest>,
    /// Blobs under my invite prefix that answer none of the links THIS device made (another of my
    /// devices made them, or they are junk): not fetched again while the app runs.
    invite_foreign: HashSet<String>,
    /// Relay key → when it was last looked at again although its request is already approved.
    invite_rechecked: HashMap<String, u64>,
    /// node ids we initiated a connect to (scanned their QR) → expected verify hash.
    initiated: HashMap<String, String>,
    /// Mailbox keys already ingested or confirmed uploaded — PERSISTED to `mailbox-seen.txt`
    /// (loaded at engine start, flushed after each poll/backfill that added keys). In-memory
    /// only, every cold start re-pulled + re-verified the ENTIRE mailbox — thousands of
    /// duplicate envelopes on a mature circle, all burned on crypto the engine then dropped.
    seen_mailbox: HashSet<String>,
    /// What the next flush owes the on-disk journal (append-only; a rewrite only after removals).
    seen_journal: crate::seenjournal::SeenJournal,
    /// Half-finished chunked media transfers — which chunks of which ref are already on disk.
    /// PERSISTED to `media-reassembly.txt` (see `mediaresume`), so a 99%-complete transfer resumes
    /// where it stopped instead of restarting at chunk 0. This replaced an in-memory
    /// `HashMap<u32, Vec<u8>>` of chunk plaintexts that died with the process — the reason large
    /// media "never loaded": it wasn't failing once, it was restarting forever.
    reassembly: crate::mediaresume::ReassemblyIndex,
    /// Refs with a frame-33 resume ask outstanding, so a burst of re-requests can't spawn a fallback
    /// task each. Bounded by the reassembly index's own 512-record cap.
    resume_fallback: HashSet<String>,
    requested_refs: HashSet<String>,
    /// ref -> last direct (peer) media-request ms. THROTTLE: a missing ref must not be re-blasted to
    /// every contact on every sweep (that floods the network with hundreds of thousands of frames and
    /// buries real delivery — the iOS "nothing communicates" flood). The relay/mailbox restore is the
    /// real, idempotent path; direct peer re-requests are capped + cooled-down to fill gaps only.
    media_req_at: HashMap<String, u64>,
    /// last time we mirrored our OWN media to the circle relays (idempotent backfill, ~every 2 min).
    last_media_backfill_ms: u64,
    /// Which relays joined which circle since the last heartbeat (see `relayintro`).
    relay_intro: crate::relayintro::RelayIntroduction,
    /// Per circle: when/where/with whom the last member enroll ran and whether it LANDED (see
    /// `relayintro::enroll_due`) — a member who joined without an approval re-opens the gate, and a lost
    /// attempt retries in a minute, never marked done before a relay answered.
    enroll: HashMap<String, crate::relayintro::EnrollState>,
    /// last own-device catch-up sweep, and whether one is still running. Throttled HARD (5 min) and
    /// single-flight: the sweep RE-SEALS every envelope it hands over, so it is real CPU per item
    /// and must never ride the sync tick or be allowed to overlap itself. See `sync_with_contacts`.
    last_own_device_catchup_ms: u64,
    own_device_catchup_in_flight: bool,
    /// last time we TOUCH-refreshed our event envelopes on the circle relays (mailbox-GC liveness,
    /// daily). In-memory: 0 at start → first loop tick refreshes, then every 24h of uptime.
    last_event_refresh_ms: u64,
    /// "<circle>:<item id>" keys already notified about — PERSISTED to `notified.txt` so a
    /// relaunch can't re-notify the same message (see notify_circle).
    notified: HashSet<String>,
    notified_dirty: bool,
    /// "<dest>|<ref>" pairs whose media blob is CONFIRMED on that destination (relay node hex, or
    /// "s3") — PERSISTED to `media-backed-up.txt`. Media keys are content-addressed so a confirmed
    /// upload is permanent (no staleness). Without this, every 2-min backfill re-read each of MY
    /// media files from disk into RAM (a 600 MB video per pass) and re-uploaded blobs the relays
    /// already held. iOS `MediaBackupLedger` / Android `backedUp` parity.
    media_backed_up: HashSet<String>,
    /// Chunked blobs being uploaded → how many windows each takes, for the progress a waiting post shows.
    upload_totals: HashMap<String, usize>,
    /// "dest|ref" → when that copy was last found whole ([`Engine::audit_stored_media`]).
    media_audited: HashMap<String, u64>,
    media_backed_up_dirty: bool,
    /// Refs whose relay backup a DIRECT peer ask has already prompted us to re-check, and when.
    /// In-session only and throttled to once an hour per ref — see
    /// [`Engine::reverify_backup_after_direct_ask`].
    backup_reverified_at: HashMap<String, u64>,
    /// Refs whose stored copy on every relay was FOUND but could not be opened — the bytes are bad,
    /// not missing (see `accept_fetched_blob`). Deliberately in-session only: a restart, or an author
    /// who re-seals and overwrites the blob, both deserve another attempt. Its whole job is to stop
    /// the 20-second sweep re-downloading the same unopenable bytes forever.
    media_unopenable: HashSet<String>,
    /// How far a chunked upload of a ref got on ONE destination, and from WHICH sealed bytes:
    /// `"<dest>|<ref>"` -> `"<sha256 of the seal>:<windows written>"`. PERSISTED to
    /// `media-upload-progress.txt`.
    ///
    /// Per DESTINATION, not per ref, because progress is per destination — and the fingerprint travels
    /// with it because windows written from a DIFFERENT seal must never be counted. This is what makes
    /// a resumed chunked upload safe: see `mediaresume::trusted` for the silent corruption a
    /// bare "does the relay hold window i?" probe would cause. Persisted because the interruption
    /// resume exists for is the process being KILLED — an in-memory record would be empty exactly when
    /// the decision gets made.
    media_upload_progress: HashMap<String, String>,
    /// How large a part each destination takes in time, as the last ones went.
    part_speeds: HashMap<String, crate::mediaresume::UploadParts>,
    /// `"<dest>|<ref>|<fp>"` -> leading parts put there, and when.
    parts_seen: HashMap<String, (usize, web_time::Instant)>,
    /// `"<dest>|<ref>"` -> whose turn it is to upload that file there, and the seal the last one put there whole.
    upload_turns: HashMap<String, Arc<TokioMutex<String>>>,
    /// ref -> when we last re-uploaded it for a frame-31 ask, and the refs an upload is in flight
    /// for. Serving one full-blob upload per inbound frame with no bound is a bandwidth amplifier a
    /// circle member could aim at us; these bound it. In-memory on purpose — the cooldown is about
    /// the current session's bandwidth, and a restart re-serving once is fine.
    media_served_at: HashMap<String, u64>,
    /// Refs genuinely RE-SEALED since launch. The serve cache may only answer for these — a ref we
    /// never re-sealed has nothing to answer WITH, and claiming "it's back" about bytes we did not
    /// touch is what let a broken photo stay broken while both sides reported success.
    media_resealed_session: std::collections::HashSet<String>,
    /// Refs probed for readability at least once since launch — a second probe answers the same
    /// question at the same cost, so each ref is tested once and the library converges in minutes.
    media_probed_session: std::collections::HashSet<String>,
    media_serving: HashSet<String>,
    /// Last-seen LIST digest per `"<relay>|<circle>"` (delta-LIST, `X-Haven-List-Digest`):
    /// echoing it turns an unchanged mailbox LIST into a bodiless 204 — the idle radio saver.
    /// In-memory on purpose: a fresh process re-lists once and re-caches. Only committed once a
    /// listing's GET batch finished WITHOUT deferrals, or a 204 on the next poll would skip keys
    /// we listed but never fetched (iOS `mailboxListDigests` parity).
    mailbox_list_digests: HashMap<String, String>,
    /// mailbox key -> last time a control blob (0x03/0x04) there was fetched and found NOT yet
    /// applicable (ms). It stays UNSEEN so it can still apply later, but the loop head skips the
    /// GET until this ages out: a commit can be unauthorizable for a long time (126 attempts in
    /// one observed run) and re-fetching + re-verifying it every poll is pure tax.
    control_retry_at: HashMap<String, u64>,
    /// circle id -> last time we re-queued its mailbox after a key commit unlocked it (ms).
    /// DAMPER for the repair below: competing (account, epoch) commits are NORMAL, so an
    /// undamped re-queue would re-fetch and re-decrypt a circle's whole mailbox on every poll
    /// forever — the shape that once ran a relay-hosting Mac to 16.8 GB (iOS parity).
    seen_requeued_at: HashMap<String, u64>,
    /// FRESH-lane retry state for missing media of events < 5 min old: ref -> (round, next-due ms).
    /// 5s/10s/20s/45s/90s then parked — a just-posted photo must not wait out the 5-min direct
    /// throttle while its author is right there uploading it (iOS `fastReq` parity).
    fast_req: HashMap<String, (u8, u64)>,
    /// True while a fresh-lane re-sweep timer is armed (single-flight — the 5s re-arm must not stack).
    fast_sweep_armed: bool,
    /// Per-ref throttle for `thumb:` companion prefetches (plain 90s — tiny by contract, no lanes).
    thumb_req_at: HashMap<String, u64>,
    /// Per-ref throttle for acting on unsolicited frame-32 announces (the author push-ahead).
    announced_media_at: HashMap<String, u64>,
    /// Chunk serves currently streaming, keyed `ref|requester`.
    ///
    /// A serve is slow by construction, so the requester re-asks while it waits — and that second
    /// request happily started ANOTHER full serve of the same file. Three or four pile up, compete for
    /// the same link, and none finishes, so the media never arrives and the requester asks again,
    /// indefinitely. (iOS hit exactly this — one video re-requested 16 times in 20 minutes — and fixed
    /// it in c67226c.) During a transfer, doing NOTHING is the correct response: the bytes are already
    /// on their way, and if they stop, the resume request asks for the holes.
    chunk_serving: HashSet<String>,
    internet_active: bool,
    relay_active: bool,
    started: bool,
    hosting: bool,
    foreground: bool,
    /// Coalesces overlapping self-sync passes (the loop must never run two at once).
    self_syncing: bool,
    /// Debounced "self-sync now" nudge (0 = none armed). A LOCAL mutation of self-sync-carried
    /// state (profile edit, circle create/membership, DM pin, read watermark, synced setting) arms
    /// a short deadline via `nudge_self_sync`; the heartbeat honors it with ONE forced pass, so
    /// the edit reaches the user's other devices in seconds instead of waiting out the adaptive
    /// poll cadence (30s base, stretched to minutes when idle). Each further mutation slides the
    /// deadline (a burst coalesces into a single pass); no mutation, no extra pass — the periodic
    /// cadence itself is untouched (the heat fixes stand).
    selfsync_nudge_at_ms: u64,
    /// Adaptive sync cadence (device-heat control) — see start_mailbox_loop. `last_activity_ms` is
    /// stamped by bump_activity on any real activity (foreground, an authored post, an arriving
    /// message, a peer connecting); the two due timestamps gate the expensive poll/fan-out work so an
    /// idle app backs off (sync 20s->60s->120s, poll 30s->90s->180s). iOS FeedStore parity (build 178).
    last_activity_ms: u64,
    next_sync_due_ms: u64,
    next_poll_due_ms: u64,
    /// Self-sync has its OWN due time and loop (see `start_self_sync_loop`), same adaptive cadence.
    next_self_sync_due_ms: u64,
    /// #4 local-limit sweep throttle: last run (ms) + in-flight guard, so the age/size cap enforcement
    /// runs at most ~every 10 min off the sync tick (a `force` from a settings change bypasses the
    /// throttle). iOS `FeedStore.lastLimitSweepAt` / `limitSweepInFlight`.
    last_limit_sweep_ms: u64,
    limit_sweep_in_flight: bool,
    /// When each of my own devices was last told how to reach our relays (on contact).
    relay_taught_ms: HashMap<String, u64>,
    /// Browser only: when the in-memory media budget was last enforced.
    #[cfg_attr(not(target_arch = "wasm32"), allow(dead_code))]
    last_web_budget_sweep_ms: u64,
    /// Large media the person ASKED for in a browser (`media_download`): the one-time pass that lets
    /// [`Engine::web_defers_large`] fetch it. Cleared when the blob is released again.
    web_large_asked: std::collections::HashSet<String>,
    /// Media a browser's page has put on screen ([`Engine::media_want`]): in a browser, the only
    /// media that is ever fetched without being asked for by name.
    web_media_wanted: std::collections::HashSet<String>,
    /// Browser only: per ref, how many downloads the page's own asking has started and when the
    /// next may.
    web_media_asked: HashMap<String, (u32, u64)>,
    /// Camera-state ordering (frame 22): the stamp of the last one sent, and the newest applied
    /// from each peer — see [`Engine::camera_state_is_current`].
    camera_stamp_sent: u64,
    camera_stamp_seen: std::collections::HashMap<String, u64>,
    /// Offers/answers already applied — see [`crate::callwire::SdpReplay`].
    sdp_replay: crate::callwire::SdpReplay,
}

/// Where a self-sync slot can be read/written: a Haven relay (by node hex) or the user's S3.
enum SelfSyncTransport {
    Relay(String),
    S3(Arc<S3Mailbox>),
}

impl SelfSyncTransport {
    /// Short PII-free label for pass logging ("relay:fe263256" / "s3").
    fn label(&self) -> String {
        match self {
            SelfSyncTransport::Relay(hex) => {
                format!("relay:{}", hex.chars().take(8).collect::<String>())
            }
            SelfSyncTransport::S3(_) => "s3".into(),
        }
    }
}

/// One row of the in-app activity list (the bell). Core rows come from `social.activity()` — who
/// reacted to / commented on / voted on MY events, plus others' posts and DMs; APP rows are the
/// deep-linked notifications this device raised ("media is back"), appended by `notify_with_link`.
#[derive(Clone, serde::Serialize, serde::Deserialize)]
pub struct ActivityRow {
    pub id: String,
    /// `"react" | "comment" | "vote" | "post" | "story" | "dm" | "app"`.
    pub kind: String,
    pub circle_id: String,
    /// Display name for the row's actor (resolved here — the UI holds no contact table).
    pub actor_name: String,
    /// Body/preview line.
    pub snippet: String,
    pub created_at: u64,
    /// The reaction emoji (kind == "react").
    pub emoji: Option<String>,
    /// `haven://…` link the row jumps to (same route table as a pasted link).
    pub link: Option<String>,
}

/// Load the persisted app-layer activity rows (bounded — see `append_app_activity`).
fn load_app_activity(paths: &Paths) -> Vec<ActivityRow> {
    crate::fs::read(paths.root.join("activity-app.json"))
        .ok()
        .and_then(|d| serde_json::from_slice(&d).ok())
        .unwrap_or_default()
}

/// Load the persisted seen-mailbox set, with a ONE-SHOT repair (latched by a marker file): builds
/// before the control-plane routing fix marked `/__hello__/` keys seen while DROPPING their blobs,
/// and builds before the claim-filter fix marked hellos addressed to our DEVICE id (or to anyone
/// else) seen without ever routing them — either way a connection request stored-and-forwarded to
/// this account never surfaced. Forget hello keys once so the next poll re-routes what's ours;
/// foreign hellos are no longer marked seen at all (they're skipped pre-GET, unfetched).
/// (`/__relay__/` keys need no repair — the pre-fix build fed them to `receive()`, which refused
/// them, so they were never marked seen.) Latch v2: installs that latched v1 under the
/// account-only claim filter must forget once more.
/// Load the saved history before anything else reads this identity's files. True when this device's history is
/// missing: then what it remembers having fetched is forgotten too (the posts those marks speak of are gone,
/// and no poll would ask for them again), and nothing unasked deletes media until the person cleans up.
fn open_history(paths: &Paths, social: &HavenSocial) -> Result<bool> {
    store::remove_unfinished_writes(&paths.root);
    store::week_copy::expire(paths);
    let marks = [paths.root.join("mailbox-seen.txt"), paths.root.join("relay-history.journal")];
    let missing = match store::restore_state(paths, social)? {
        store::Restored::Loaded => false,
        store::Restored::Missing => true,
        // No state, and yet a record of what was fetched into it.
        store::Restored::Fresh => crate::fs::metadata(&marks[0]).map(|m| m.len() > 0).unwrap_or(false),
    };
    if missing {
        log::error!("this device's history is missing: reading the relays again, unasked media cleanup is on hold");
        for f in &marks {
            store::remove_if_exists(f);
        }
        let _ = store::write_atomic(&paths.root.join(HISTORY_MISSING), now_ms().to_string().as_bytes());
    }
    Ok(missing)
}

/// Marker file: posts may be missing on this device, so "no post names it" says nothing about a media file.
const HISTORY_MISSING: &str = "history-missing";

fn load_seen_mailbox(paths: &Paths) -> HashSet<String> {
    let (mut set, compact) = crate::seenjournal::load(&paths.root.join("mailbox-seen.txt"));
    if compact {
        // Duplicate-heavy journal (appends survived a crash before their bookkeeping): one rewrite.
        let _ = crate::seenjournal::perform(
            &crate::seenjournal::SeenWrite::Rewrite(set.iter().cloned().collect()),
            &paths.root.join("mailbox-seen.txt"),
        );
    }
    let latch = paths.root.join("seen-hello-repair-2.done");
    if !crate::fs::exists(&latch) {
        let before = set.len();
        set.retain(|k| !k.contains("/__hello__/"));
        if set.len() != before {
            log::info!(
                "mailbox seen: one-shot repair forgot {} hello key(s) a pre-fix build marked-and-dropped",
                before - set.len()
            );
            let _ = crate::fs::write(
                paths.root.join("mailbox-seen.txt"),
                set.iter().cloned().collect::<Vec<_>>().join("\n"),
            );
        }
        let _ = crate::fs::write(&latch, b"1");
    }
    set
}

/// One row of the #1 "Manage media" cleanup screen: a stored blob, its size, and the post/DM it
/// belongs to (best-effort). `is_orphan` = no live event references it (free to delete). `is_pinned`
/// = kept on this device (shown ineligible for cleanup). The command layer serializes this for the UI.
pub struct MediaRow {
    /// The on-disk storage name (bare hash) — also the handle passed back to pin/delete/download.
    pub reference: String,
    pub bytes: u64,
    pub mtime_ms: u64,
    /// "image" | "video" | "audio".
    pub kind: &'static str,
    pub circle_name: String,
    pub snippet: Option<String>,
    pub is_orphan: bool,
    pub is_pinned: bool,
}

/// One post or comment OF MINE that carries media — everything an Edit needs to be written back
/// unchanged except for the media array. Mirrors Apple's `ReoptimizeTarget`.
#[derive(Clone)]
pub struct ReoptimizeTarget {
    pub circle_id: String,
    pub event_id: String,
    pub body: String,
    pub media: Vec<String>,
    pub music: Option<TrackRefFfi>,
    pub mute_video: bool,
    pub created_at: u64,
}

/// One still of mine whose stored bytes are above target.
pub struct ReoptimizeCandidate {
    pub reference: String,
    /// The circle this blob is sealed to — the re-encode is re-sealed to the same one.
    pub circle_id: String,
    /// PLAINTEXT length, which is what the new encode is compared against.
    pub bytes: u64,
    pub width: u32,
    pub height: u32,
    pub format: String,
    /// Why this is being offered ("4032px, target 1600px"), for the detail line.
    pub reason: String,
    /// Timestamp of the oldest post/comment of mine that names it.
    pub first_shared_ms: u64,
    /// Shared before the encoder rewrite landed — REPORTED, not used as a gate (see reoptimize.rs).
    pub legacy_by_age: bool,
}

/// The result of a scan: what this device can shrink, and what it deliberately won't touch.
pub struct ReoptimizeScan {
    pub candidates: Vec<ReoptimizeCandidate>,
    /// My own videos/voice notes that are above target but which THIS platform must not re-encode
    /// (WebM/VP8 out of a WebView would be unplayable on Apple). Surfaced so the user is told the
    /// truth rather than shown a clean bill of health.
    pub videos_above_target: usize,
    pub video_bytes: u64,
}

/// PRIMARY side: a minted enrollment ticket kept in memory until it's consumed or expires. The
/// `secret` keys both handshake MACs; `consumed` guards single-use once a grant is sent.
struct PendingEnrollTicket {
    secret: [u8; 32],
    issued_at: u64,
    consumed: bool,
    /// Scan-to-link: the `haven-pair:` code this ticket was minted for. A request under this ticket
    /// is honoured only from the device that code names — reading the code off a screen must not
    /// be enough to get a device of one's own onto the account. `None` for a ticket the primary
    /// showed (whoever holds that ticket may ask, as before).
    bound_to: Option<String>,
    /// Once the owner approved a device under this ticket: that device, and the grant it was
    /// sent. The grant goes out once, over whatever connection exists at that instant, and a
    /// grant that is lost (the device reloading, either side re-binding its node, a dropped
    /// network) used to leave the new device asking for ever, since a used ticket answered
    /// nothing. The device it was approved for may be sent the SAME grant again; nobody else can
    /// be, and nothing new is signed.
    granted: Option<(String, Vec<u8>)>,
}

/// What the primary does with one frame-28 request.
#[derive(Debug, PartialEq)]
enum EnrollAnswer {
    /// Not for us, not valid, a repeat of one already waiting, or under a ticket used by another device.
    Nothing,
    /// New and valid: waiting for the owner's confirmation.
    Queued { device_hex: String, name: String },
    /// From the device already approved under this ticket: send it the grant it was issued.
    GrantAgain { device_hex: String, grant: Vec<u8> },
}

/// How long a legacy link session (and a request made for it) stays valid.
const LEGACY_LINK_TTL_SECS: u64 = 600;
/// A relay announce carries a handful of endpoints; anything beyond these bounds is ignored.
const MAX_ANNOUNCED_ENDPOINTS: usize = 4;
const MAX_ANNOUNCED_FIELD: usize = 512;

#[derive(Default)]
struct LegacyLink {
    /// Primary: the link session accepts requests until this unix second (0 = closed).
    open_until: u64,
    /// Primary: queued (bundle, device hex, name) awaiting the person's confirmation.
    pending: Vec<(Vec<u8>, String, String)>,
    /// Requesting device: when it last asked (0 = never), so only a grant it asked for is stored.
    asked_at: u64,
}

/// MAC a legacy link request under a key derived from the account seed (HMAC-SHA256).
fn legacy_link_mac(seed: &[u8], ts: u64, bundle: &[u8], name: &[u8], hex: &[u8]) -> Vec<u8> {
    use hkdf::Hkdf;
    use sha2::Sha256;
    let (key, _) = Hkdf::<Sha256>::extract(Some(b"haven-legacy-link-v1"), seed);
    let mut data = Vec::new();
    data.extend_from_slice(&ts.to_be_bytes());
    for part in [bundle, name, hex] {
        data.extend_from_slice(&(part.len() as u32).to_be_bytes());
        data.extend_from_slice(part);
    }
    let (mac, _) = Hkdf::<Sha256>::extract(Some(&key), &data);
    mac.to_vec()
}

#[cfg(test)]
pub(crate) fn legacy_link_mac_for_test(seed: &[u8], ts: u64, bundle: &[u8], name: &[u8], hex: &[u8]) -> Vec<u8> {
    legacy_link_mac(seed, ts, bundle, name, hex)
}

/// PRIMARY side: a frame-28 request that passed MAC + freshness, waiting on the user's confirm sheet.
#[derive(Clone)]
struct PendingEnrollRequest {
    /// The requesting device's full public bundle.
    device_bundle: Vec<u8>,
    /// The requesting device's transport node id hex (the frame-29 dial target).
    device_hex: String,
    /// The device name it advertised (shown in the confirm sheet).
    name: String,
    /// The ticket secret this request authenticated against (MACs the grant).
    secret: [u8; 32],
    /// The request came under a ticket minted for a scanned `haven-pair:` code — the device showed
    /// a code, which is what a browser does. Its credential is issued as a WEB device whatever name
    /// it gave.
    scanned: bool,
}

/// Result of applying front-door prefs when the relay HTTP interface starts.
enum DeskFrontDoor {
    Spawned(crate::net::cfquicktunnel::QuickTunnel),
    AnnounceOnly(String),
    LanOnly,
}

/// How a relay hosted by this engine binds its listeners, and the web client it may serve. The
/// defaults are what the desktop app has always done; a host changes them before
/// [`Engine::start_hosting`] (a second instance on one machine, a harness, an app that ships the
/// web client).
#[derive(Clone, Debug)]
pub struct HostingOptions {
    /// Sealed-media mailbox HTTP interface.
    pub http_bind: String,
    /// Embedded iroh-relay (DERP).
    pub derp_bind: String,
    /// The path proxy — the one origin a front door (tunnel / reverse proxy) points at.
    pub proxy_bind: String,
    /// Start the embedded TURN server (a UDP listener on every interface).
    pub turn: bool,
    /// The web client's files. Served under `/app/` only while the `relay_web_access` setting is
    /// on; `None` = this build ships no web client.
    pub web_app: Option<Arc<crate::net::WebBundle>>,
}

impl Default for HostingOptions {
    fn default() -> Self {
        Self {
            http_bind: "0.0.0.0:8674".into(),
            derp_bind: crate::net::DEFAULT_DERP_BIND.into(),
            proxy_bind: crate::net::DEFAULT_PATH_ROUTER_BIND.into(),
            turn: true,
            web_app: None,
        }
    }
}

pub struct Engine {
    /// A coalesced state write is already scheduled — see `persist_coalesced`.
    persist_pending: std::sync::atomic::AtomicBool,
    /// Held from the export to the end of the write, so that saves reach the disk in the order of what they
    /// hold: two at once could end with the older one on disk.
    persist_order: parking_lot::Mutex<()>,
    /// The last save did not reach the disk.
    persist_failed: std::sync::atomic::AtomicBool,
    /// This start found the history missing: its circles are what the start made, not what the account has.
    started_empty: bool,
    /// The host has been told this device was removed from its account (once is enough).
    revoked_told: std::sync::atomic::AtomicBool,
    /// The last mailbox pass stopped at its per-pass cap with more waiting: poll again at once.
    mailbox_backlog: std::sync::atomic::AtomicBool,
    /// When this device last asked its account's other devices for keys (ms; 0 = never).
    key_handoff_asked: StdMutex<u64>,
    /// One history hand-off pull / serve pass at a time (`historyhandoff`).
    history_pulling: std::sync::atomic::AtomicBool,
    /// When a paused history target last looked for a new run.
    history_looked_at: std::sync::atomic::AtomicU64,
    history_serving: std::sync::atomic::AtomicBool,
    media_keys_pulling: std::sync::atomic::AtomicBool,
    media_keys_serving: std::sync::atomic::AtomicBool,
    /// Relay URLs that could not list newest first (an older relay, or a host whose filesystem
    /// keeps no creation times): not asked again this session.
    no_newest_listing: StdMutex<std::collections::HashSet<String>>,
    /// When each of my devices was last answered (device hex → ms).
    key_handoff_answered: StdMutex<HashMap<String, u64>>,
    /// When every relay began refusing this device its OWN account's slots, with no relay
    /// accepting since (ms; 0 = not refused), and how many refusals: see `note_self_refused`.
    self_refused: StdMutex<(u64, u32)>,
    /// QA-visible call state pushed from the webview: bit0 = ringing, bit1 = in_call. See
    /// `set_qa_call_state` for why this exists.
    qa_call: std::sync::atomic::AtomicU8,
    /// When the epoch-change re-seal last ran, so a burst of roster changes coalesces into one pass.
    last_epoch_reseal: StdMutex<u64>,
    /// QA visibility ONLY: the last call frame this engine handled (e.g. "recv:35"), and the session
    /// the webview says it is in. `in_call` alone cannot distinguish a leg that ignored a teardown
    /// from one that is in a DIFFERENT session — every handler is gated on the session id matching.
    qa_last_call_event: StdMutex<String>,
    /// The outgoing call whose invite is still being retransmitted (see `call_group_invite`).
    dialing: StdMutex<callwire::Dialing>,
    qa_call_session: StdMutex<String>,
    qa_call_trail: StdMutex<String>,
    /// The account master seed — `Some` on a primary/legacy device, `None` on a SEEDLESS device
    /// (seed-drop S4). Making it an `Option` turns every account-key use into a compile-checked
    /// decision, so a missed seedless guard is a build error, not a runtime forge/panic.
    seed: Option<[u8; 32]>,
    social: Arc<HavenSocial>,
    paths: Paths,
    media: LocalMedia,
    app: StdMutex<Option<AppHandle>>,
    node: StdMutex<Option<Arc<HavenNode>>>,
    /// Accounts we have asked the public directory about, and when (`resolve_missing_device_ids`).
    discovery_asked: StdMutex<HashMap<String, u64>>,
    /// Cursor last asked for per circle (lazy history) — scrolling past the end must not re-ask the
    /// same page. Session-scoped, like the rest of the sync bookkeeping.
    history_asked_before: StdMutex<HashMap<String, u64>>,
    relay_host: StdMutex<Option<Arc<RelayServerHandle>>>,
    /// Live cloudflared process (quick or named) for the **public front door** (media, or
    /// path-router when fabric is unified). Dropped when hosting stops. Manual never sets this.
    quick_tunnel: StdMutex<Option<crate::net::cfquicktunnel::QuickTunnel>>,
    /// Second free trycloudflare only when dual-origin DERP (sibling hostname / path-router off).
    derp_tunnel: StdMutex<Option<crate::net::cfquicktunnel::QuickTunnel>>,
    /// Embedded iroh-relay (DERP) — separate listen socket; drop stops the fabric role.
    derp_server: StdMutex<Option<crate::net::DerpServer>>,
    /// Local path router: one origin → media + DERP by path (`/relay` → fabric).
    path_router: StdMutex<Option<crate::net::PathRouter>>,
    /// True while hosting with path proxy active (one public origin / one free cloudflared).
    path_routed: StdMutex<bool>,
    /// Embedded circle TURN for WebRTC ICE — own UDP socket (not a second Endpoint).
    turn_server: StdMutex<Option<crate::net::TurnServer>>,
    /// How the hosted relay binds, and the web client it may serve. See [`HostingOptions`].
    hosting: StdMutex<HostingOptions>,
    prefs: StdMutex<Prefs>,
    dyn_state: StdMutex<DynState>,
    scheduled: StdMutex<crate::scheduled::ScheduledStore>,
    /// Local-only index of multi-circle posts (edits fan out to every copy).
    post_groups: StdMutex<crate::postgroups::PostGroups>,
    /// Last created_at handed to a multi-circle copy, so no two copies share a millisecond.
    last_post_ts: StdMutex<u64>,
    roster: StdMutex<crate::roster::DeviceRoster>,
    /// Device-local seedless state (account public bundle + granted self-sync key + verbatim roster).
    /// `enabled=false` on a primary/legacy device.
    seedless: StdMutex<crate::roster::Seedless>,
    /// PRIMARY side: live `haven-enroll:` tickets awaiting a frame-28 request (in-memory, short-lived).
    enroll_tickets: StdMutex<Vec<PendingEnrollTicket>>,
    /// PRIMARY side: verified frame-28 requests awaiting the user's confirm (surfaced to the UI).
    enroll_requests: StdMutex<Vec<PendingEnrollRequest>>,
    /// Legacy (frames 24/25) link-a-device session state.
    legacy_link: StdMutex<LegacyLink>,
    sched_counter: std::sync::atomic::AtomicU64,
    /// True while a contact-roster pull pass is running, and when each contact was last ASKED.
    /// Both bound the pull: a contact whose roster is on NO relay never becomes resolvable, so
    /// without them the sync tick re-dials them forever, passes overlap, and iroh answers the
    /// resulting dial storm with unbounded path-discovery churn. It took a Mac to 28 GB.
    roster_pull_in_flight: std::sync::atomic::AtomicBool,
    /// One-shot per app run: hello contacts whose record has NO appearance (empty emoji+avatar),
    /// so their hello-back delivers the profile card this engine dropped for its whole life
    /// before apply_profile_card existed. Established contacts otherwise re-hello ~never, which
    /// left them as initials forever (reported: "it should never show the initial").
    card_backfill_done: std::sync::atomic::AtomicBool,
    roster_pull_at: StdMutex<HashMap<String, web_time::Instant>>,
    relay_clients: TokioMutex<HashMap<String, Arc<RelayClient>>>,
    /// Per-relay backoff health, keyed by node hex — drives graceful fallback.
    relay_health: StdMutex<HashMap<String, crate::relayhealth::RelayHealth>>,
    s3: TokioMutex<Option<Arc<S3Mailbox>>>,
    /// Client for relays' plain-HTTP media interfaces — the DEFAULT cross-NAT media transport.
    http: reqwest::Client,
    /// HTTP relay URLs that recently failed to answer → escalating back-off (5s, 10s, 20s … 2m), so
    /// a dead LAN address doesn't cost a connect-timeout per chunk WITHOUT one transient at startup
    /// taking an HTTP-only relay dark for two minutes. See `relayhealth::HttpUrlHealth`.
    http_url_bad: StdMutex<HashMap<String, crate::relayhealth::HttpUrlHealth>>,
    /// Last `haven/relay/__interface__` fetch attempt per relay (epoch ms), so a media-miss storm
    /// can't hammer the same relay — one attempt per relay per 5 min (iOS relayInterfaceRefreshMs).
    relay_interface_refresh_ms: StdMutex<HashMap<String, u64>>,
    /// App-layer activity rows (deep-linked notifications raised on this device) — the bell's
    /// non-core half, persisted to `activity-app.json` and bounded on append.
    app_activity: StdMutex<Vec<ActivityRow>>,
    /// Tests: every wake asked for, as (node, sealed banner, silent), before any network switch.
    #[cfg(test)]
    wake_log: StdMutex<Vec<(String, Option<String>, bool)>>,
    /// Frame-9 mesh-relay msgIds already seen (dedup / loop protection, parity with iOS seenRelay).
    seen_relay: StdMutex<std::collections::HashSet<String>>,
    /// Circles whose expired events were already really-purged this app session (purging is
    /// idempotent; once per session is plenty — see `maybe_purge_expired_media`).
    media_purged: StdMutex<std::collections::HashSet<String>>,
    /// Relays that refused us since our roster last reached them (see `note_refused`).
    roster_needed: StdMutex<std::collections::HashSet<String>>,
    /// `"<relay>|<key>"` hello offers that LANDED (see `offer_hello_mailbox`). Per (relay, key) —
    /// never per key alone — so a relay learned AFTER the first offer still gets the hello on the
    /// next greet cycle. In-memory: a relaunch re-PUTs one idempotent content-addressed blob per
    /// relay, which is cheaper than another persisted set.
    hello_offered: StdMutex<std::collections::HashSet<String>>,
    /// Last `heal_forbidden_relays` publish, epoch ms — rate-limits the self-heal to one per 30s.
    last_heal_ms: StdMutex<u64>,
    /// Relays that already hold this exact roster: node → (wire content hash, confirmed at epoch ms).
    /// A roster is ~30 KB and this ran against every relay on every sync tick regardless of change —
    /// which is what produced `relay put timed out` / ConnectionLost. See `publish_device_roster`.
    roster_published: StdMutex<HashMap<String, (u64, u64)>>,
    /// Live iroh soft-rebind when Haven fabric DERP URLs are learned mid-session (RelayMap is bind-time).
    fabric_rebind: StdMutex<FabricRebindState>,
}

/// Tracks messaging-node fabric rebind so we never dual-bind the same key or flap forever.
#[derive(Default)]
struct FabricRebindState {
    /// True while stop+start is running (blocks concurrent rebind).
    in_flight: bool,
    /// Debounce generation — each schedule bumps; only the latest gen runs after 2s.
    debounce_gen: u64,
    /// DERP URLs the live messaging `HavenNode` was last bound with (empty = n0-only bind).
    bound_derp_urls: Vec<String>,
}

/// Why a relay HTTP request failed. The two demand OPPOSITE remedies — a dead endpoint should be
/// backed off, a refusal should trigger a device-roster publish and a retry — and folding them
/// together is what made a permissions problem present as MISSING media: the 403 became a plain
/// failure, the relay was marked bad and skipped, and the blob was reported absent while it sat on
/// that relay's disk the whole time. Mirrors iOS `SharedStore.RelayForbidden`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RelayErr {
    Unreachable,
    Forbidden,
}

/// Does `bytes` prove the answering host is relay `hex`: the relay's own interface document, which
/// names its node id. A 404, an empty body, a CDN default page or another app's JSON proves nothing.
fn relay_interface_proves(bytes: &[u8], hex: &str) -> bool {
    serde_json::from_slice::<serde_json::Value>(bytes)
        .ok()
        .and_then(|v| v["node"].as_str().map(|n| n.trim().eq_ignore_ascii_case(hex)))
        .unwrap_or(false)
}

/// The https upgrade of a stored cleartext URL is trusted only on a POSITIVE answer from the relay:
/// a present interface document that names this relay. `Ok(None)` (HTTP 404: some other service
/// answers on that host) and any error are not verification.
fn https_upgrade_verified(answer: &Result<Option<Vec<u8>>, RelayErr>, hex: &str) -> bool {
    matches!(answer, Ok(Some(doc)) if relay_interface_proves(doc, hex))
}

/// May a relay's self-published interface be fetched again? `last` = the previous fetch for that
/// relay. The speculative path (no usable URL held) waits 5 minutes between fetches; a caller that
/// watched the front door refuse to VERIFY us (`force`, a 401 on a rotated token) may ask once a
/// minute — at 5 minutes for both, a token rotated right after an unrelated refresh stayed refused
/// for up to five minutes (e2e `multirelay`: 305 s). iOS/Android parity.
fn interface_refresh_due(last: Option<u64>, now: u64, force: bool) -> bool {
    let min_gap: u64 = if force { 60_000 } else { 300_000 };
    last.map_or(true, |t| now.saturating_sub(t) >= min_gap)
}

/// The member set a circle's creator states to a relay after a removal (`!replace` ENROLL): the
/// remaining members' ACCOUNT ids (the relay re-expands each account's verified devices), their
/// known device ids, and OURSELVES — account and device, or the relay declines by rule (2).
/// Lower-cased, de-duplicated, sorted; blanks dropped.
fn replace_member_set(my_account: &str, my_device: &str, accounts: &[String], devices: &[String]) -> Vec<String> {
    let mut set: std::collections::BTreeSet<String> = std::collections::BTreeSet::new();
    for id in std::iter::once(my_account)
        .chain(std::iter::once(my_device))
        .chain(accounts.iter().map(String::as_str))
        .chain(devices.iter().map(String::as_str))
    {
        let id = id.trim().to_lowercase();
        if !id.is_empty() {
            set.insert(id);
        }
    }
    set.into_iter().collect()
}

/// Claim the one scheduled state write of a burst: true for the first caller, false while a write
/// is already pending (the writer clears the flag just before it snapshots, so a later mutation
/// schedules the next one).
fn claim_coalesced_write(pending: &std::sync::atomic::AtomicBool) -> bool {
    !pending.swap(true, std::sync::atomic::Ordering::SeqCst)
}

/// Does a live relay announce say anything new — the relay joined this circle's list, came back
/// from inactive, or its HTTP interface changed? Only then is a backfill of my history worth it.
fn relay_announce_is_news(new_for_circle: bool, reactivated: bool, iface_changed: bool) -> bool {
    new_for_circle || reactivated || iface_changed
}

/// Is a self-sync pass due, and when is the next periodic one? A pass runs when the periodic
/// deadline passed OR an armed nudge (`nudge_at` ≠ 0, a local edit of synced state) expired; either
/// way the pass snapshots everything, so both are consumed and the periodic clock restarts.
fn self_sync_schedule(now: u64, nudge_at: u64, next_due: u64, interval: u64) -> (bool, u64) {
    let due = now >= next_due || (nudge_at != 0 && now >= nudge_at);
    (due, if due { now + interval } else { next_due })
}

/// Peer-to-peer iroh frame chunk — 32 KB, matching iOS/Android (`HavenNet.kt:2173`). Theirs is the
/// deliberate number: larger frames overflowed the reliable-send buffer on a BLE-only nearby link
/// and were silently dropped. Desktop has no BLE, so 512 KB was never wrong here — but it was
/// unintentional, and one number means one tested reassembly path instead of a desktop-only size
/// mobile receivers never see from each other. The cost is the per-chunk hybrid-KEM seal (~1.1 KB of
/// ML-KEM ct + ephemeral pubkey): ~3.5% overhead at 32 KB vs ~0.2% at 512 KB. Mobile already pays it
/// on far weaker hardware, and a few % on a LAN/QUIC transfer is worth cross-platform uniformity.
const MEDIA_CHUNK_SIZE: usize = 32 * 1024;
/// Relay/S3 media chunk size — 8 MB, well under blobstore's MAX_BLOB (256 MB) and memory-safe.
/// (Distinct from MEDIA_CHUNK_SIZE above, which is the peer-to-peer iroh frame chunk.)
const MEDIA_CHUNK_BYTES: usize = crate::mediaresume::UPLOAD_CHUNK_BYTES;
/// 9-byte ASCII magic marking a chunk manifest blob. A sealed envelope is JSON starting with '{',
/// so it can never collide. Must be byte-identical across iOS/macOS + Android.
const MEDIA_MANIFEST_MAGIC: &[u8] = b"HVCHUNK1\n";
/// Ceilings for ONE request to a relay's plain-HTTP interface (mailbox LIST, blob GET, blob PUT).
///
/// The client only ever had a 4 s CONNECT timeout, so a relay that accepted the connection and then
/// never answered held the request — and whatever awaited it — forever. That is exactly how the e2e
/// desktop leg went dark for ~3 h (gate-4): one mailbox LIST and one self-sync LIST to the matrix
/// stub never came back, the 10 s heartbeat awaits `poll_mailbox` inline and `poll_self_sync` is
/// single-flight, so neither loop ran again; every post to and from the desktop missed its budget.
/// The request finally completed with a 401 — its signature timestamp was by then hours old. iOS
/// (URLSession, 60 s) and Android (OkHttp read timeouts) were never exposed to this. A timeout is
/// mapped to `RelayErr::Unreachable` like any other transport failure, so the URL's bad-window and
/// the iroh rung take over exactly as they do for a refused connection.
const HTTP_LIST_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(20);
/// Refused its own account's slots since `since_ms`, `count` times, with nothing accepted in
/// between: is that long and often enough to mean "removed" rather than "not authorized yet"?
/// Three minutes and six refusals: the roster heal that authorizes a new device runs every 30 s.
pub(crate) fn self_refusals_mean_removed(since_ms: u64, count: u32, now_ms: u64) -> bool {
    since_ms != 0 && count >= 6 && now_ms.saturating_sub(since_ms) >= 180_000
}

/// How many mailbox envelopes are fetched from a relay at the same time.
const MAILBOX_FETCH_AT_ONCE: usize = 8;
/// How many passes in a row the mailbox loop makes while a backlog remains, before it lets the
/// rest of its heartbeat run. With the per-pass cap that is a few thousand envelopes a burst.
const MAILBOX_BACKLOG_PASSES: u32 = 40;

/// How long to wait after the `tries`-th failed upload of something authored here; None = leave it to the daily
/// catch-up (a day has passed). Never long in the first ten minutes: someone may be looking at it.
fn authored_retry_secs(tries: u32) -> Option<u64> {
    match tries {
        0..=21 => Some(crate::quicksend::retry_secs(tries)),
        22..=308 => Some(300),
        _ => None,
    }
}

/// Will the mailbox pass fetch this key? The same cheap tests its loop applies before a GET:
/// not already seen, not a control blob still in its retry backoff, not a live-call frame (those
/// belong to the in-call poll), and, for a hello, addressed to one of my ids.
pub(crate) fn mailbox_key_wants_fetch(key: &str, seen: bool, control_retry_at: Option<u64>, now_ms: u64, my_hello_ids: &[String]) -> bool {
    const CONTROL_RETRY_MS: u64 = 120_000;
    if seen || key.contains("/__live__/") {
        return false;
    }
    if control_retry_at.is_some_and(|t| now_ms.saturating_sub(t) < CONTROL_RETRY_MS) {
        return false;
    }
    if key.contains("/__hello__/") {
        let parts: Vec<&str> = key.split('/').collect();
        let to = parts.iter().position(|p| *p == "__hello__").and_then(|i| parts.get(i + 1)).map(|s| s.to_lowercase());
        return to.is_some_and(|t| my_hello_ids.iter().any(|m| *m == t));
    }
    true
}

/// Emitted once when a linked, seedless device finds its own account's roster no longer lists it.
pub const EVENT_DEVICE_REVOKED: &str = "haven:device-revoked";

/// Does the account's roster say this device is gone? `devices` is what the roster resolves to
/// for the account (its authorized device ids, plus the account id itself, which is always
/// there and proves nothing). An account with no device listed at all has no roster yet.
pub(crate) fn this_device_was_revoked(devices: &[String], account_hex: &str, device_hex: &str) -> bool {
    let listed: Vec<&String> = devices.iter().filter(|d| !d.eq_ignore_ascii_case(account_hex)).collect();
    !listed.is_empty() && !listed.iter().any(|d| d.eq_ignore_ascii_case(device_hex))
}

/// A GET returns at most one relay chunk (`MEDIA_CHUNK_BYTES`, 8 MB) or a mailbox envelope.
const HTTP_GET_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(120);

/// What came of sending something small to one relay.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Small {
    /// By this address; None = over the direct connection.
    Took(Option<String>),
    Refused,
    Unreachable,
}

/// PUT ceiling scaled to the body: 30 s plus one second per 128 KiB (a ~1 Mbit/s floor), so an
/// 8 MB media chunk on a slow uplink is not cut off while a silent relay still frees the caller.
/// What is small is there in seconds or not at all.
fn http_put_timeout(len: usize) -> std::time::Duration {
    if len < 64 * 1024 {
        return std::time::Duration::from_secs(10 + (len as u64) / 8_192);
    }
    std::time::Duration::from_secs(30 + (len as u64) / (128 * 1024))
}

/// Most media addresses one relay entry of an interface document may teach.
const MAX_INTERFACE_URLS: usize = crate::store::Prefs::MAX_RELAY_HTTP_URLS;

/// Is `url` exactly the front door that served this browser's page?
///
/// The shared predicate refuses a loopback address from any document, because a relay (or anyone who
/// can write one) must not be able to point a device at a service on the device's own machine. The
/// page's own origin is the one address a browser has by construction: it fetched this code from
/// there, so naming it back to the browser teaches it nothing it does not already trust. Without
/// this a browser served by a relay on a loopback or LAN front door could link (that rides DERP) but
/// never learn that relay's HTTP mailbox address, and so never read a post (the browser smoke, which
/// serves its relay on 127.0.0.1, has timed out waiting for one since the 12-09 hardening).
/// Exact scheme, host and port only: no other address is let through by this.
pub(crate) fn url_is_origin(url: &str, origins: &[String]) -> bool {
    let key = |u: &str| u.trim().trim_end_matches('/').to_ascii_lowercase();
    let u = key(url);
    !u.is_empty() && origins.iter().any(|o| key(o) == u)
}

#[cfg(target_arch = "wasm32")]
fn page_origin_url(url: &str) -> bool {
    url_is_origin(url, &crate::net::origin_relay_urls())
}

/// Only a browser has a page origin; every native engine keeps the plain predicate.
#[cfg(not(target_arch = "wasm32"))]
fn page_origin_url(_url: &str) -> bool {
    false
}

/// The addresses a relay's interface document may teach, each judged by the shared predicate
/// (`haven_p2p::relayurl`): media `urls`, the `derp` endpoint and the `turn` URLs.
/// `owner_added` decides how much of a private network is trusted.
pub(crate) fn vet_interface_document(v: &serde_json::Value, owner_added: bool) -> (Vec<String>, Option<String>, Vec<String>) {
    let urls: Vec<String> = v["urls"]
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|u| u.as_str())
                .map(str::trim)
                .filter(|u| haven_p2p::relayurl::interface_url_ok(u, owner_added) || page_origin_url(u))
                .map(str::to_string)
                .take(MAX_INTERFACE_URLS)
                .collect()
        })
        .unwrap_or_default();
    let derp = v["derp"]
        .as_str()
        .map(|d| d.trim().trim_end_matches('/'))
        .filter(|d| haven_p2p::relayurl::interface_derp_ok(d, owner_added))
        .map(str::to_string);
    let turn: Vec<String> = crate::net::parse_turn_urls(&v["turn"])
        .into_iter()
        .filter(|u| haven_p2p::relayurl::interface_turn_ok(u, owner_added))
        .collect();
    (urls, derp, turn)
}

/// The engine's shared HTTP client. Per-request ceilings live on each relay request (above); the
/// client adds TCP keepalive so a half-open socket to a vanished relay is noticed by the kernel,
/// and a short idle-pool lifetime so a pooled keep-alive connection to a relay whose front door
/// restarted is not handed to the next request.
fn engine_http_client() -> reqwest::Client {
    // In a browser requests go through `fetch`: the browser owns the sockets and their pooling,
    // so there is nothing to tune here (each request still carries its own ceiling).
    #[cfg(target_arch = "wasm32")]
    let builder = reqwest::Client::builder();
    #[cfg(not(target_arch = "wasm32"))]
    let builder = reqwest::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(4))
        // Names are resolved by us and answers pointing at loopback / the LAN / metadata addresses
        // are dropped (owner-added relays excepted); redirects may not leave for such a host.
        .dns_resolver(crate::relaydns::resolver())
        .redirect(crate::relaydns::redirect_policy())
        .tcp_keepalive(std::time::Duration::from_secs(30))
        .pool_idle_timeout(std::time::Duration::from_secs(30));
    builder.build().unwrap_or_default()
}

/// The marker an owned circle's id carries. The core mints and verifies these ids — nothing here
/// should ever try to construct one; this only tells "already owned" from "still legacy".
const OWNED_CIRCLE_PREFIX: &str = "c1";

fn hex_to_bytes32(hex: &str) -> Option<Vec<u8>> {
    if hex.len() != 64 {
        return None;
    }
    (0..32).map(|i| u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).ok()).collect()
}

fn bytes_to_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// The payload of a `data:` URL, or the string unchanged if it isn't one. The frontend stores
/// avatars as `data:image/jpeg;base64,…` (that's what `img src` wants), but the profile card on the
/// wire is bare base64 — iOS feeds it straight to `Data(base64Encoded:)`, which rejects the prefix.
pub(crate) fn raw_base64(s: &str) -> String {
    match s.split_once(";base64,") {
        Some((head, payload)) if head.starts_with("data:") => payload.to_string(),
        _ => s.to_string(),
    }
}

/// First 10 chars of an id/ref, for logs — long enough to correlate, short enough not to dump a
/// full identifier into a log file.
fn short(s: &str) -> String {
    s.chars().take(10).collect()
}

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// The exact `/flag` body desktop POSTs for a report — pure, so a test can sign one and put it on
/// the wire without a live engine. `None` = we can't sign, so we don't send (an unsigned flag is
/// just a 401).
///
/// Signed with the identity key (audit F1): TERMS.md attaches real consequences to a ledger row, so
/// an unsigned POST must not be able to plant one. The signed material binds subject + action +
/// category, so a captured flag can't be re-aimed at someone else. It reuses the one
/// purpose-specific signer core exposes rather than growing a second (no raw signing oracle, audit
/// H3), and `flag-v1:…` is deliberately non-hex — that's what keeps it disjoint from the
/// `/register` token space, which the worker's `hexToken` enforces. Parity with ReportUI.swift and
/// Moderation.kt.
/// The body of `/unregister-web`: the ACCOUNT's signature over `webpush-revoke-v1:<device>`, made
/// with the one purpose-tagged signer the core exposes (the prefix keeps it apart from every
/// registration and from a report).
pub(crate) fn web_push_revoke_body(seed: &[u8; 32], device_hex: &str, ts: u64) -> Option<serde_json::Value> {
    let device = device_hex.to_lowercase();
    if device.len() != 64 || !device.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let acct = Account::from_seed(seed.to_vec()).ok()?;
    let sig = acct.sign_push_registration(format!("webpush-revoke-v1:{device}"), ts);
    Some(serde_json::json!({
        "nodeId": acct.node_id_hex(),
        "deviceId": device,
        "ts": ts,
        "sig": base64::engine::general_purpose::STANDARD.encode(sig),
    }))
}

fn flag_body(seed: &[u8; 32], subject: &str, reason: &str, ts: u64) -> Option<serde_json::Value> {
    if subject.is_empty() {
        return None;
    }
    let acct = Account::from_seed(seed.to_vec()).ok()?;
    let category: String = reason.chars().take(64).collect(); // category only, as the worker slices it
    let sig = acct.sign_push_registration(format!("flag-v1:{subject}:report:{category}"), ts);
    Some(serde_json::json!({
        // The worker verifies against `actor` (a node id IS the Ed25519 public key it checks) but
        // stores no actor — the "A reported B" edge never lands in KV. Sent, never recorded.
        "actor": acct.node_id_hex(),
        "subject": subject,
        "action": "report",   // report-only server-side: a block is unrepresentable here
        "reason": category,
        "ts": ts,
        "sig": base64::engine::general_purpose::STANDARD.encode(sig),
    }))
}

/// NEW DEVICE onboarding for a seedless link (seed-drop S4): parse a scanned/pasted `haven-enroll:`
/// ticket, register a seedless identity (keyed by the account node id, NO account seed), mint this
/// device's stable transport key, and persist the linking state. The caller then relaunches — the
/// GUI boot resolver picks `Engine::new_seedless`, which brings up the handshake. Runs with no engine
/// (parity with `onboard_link` for the legacy seed path).
pub fn onboard_seedless(ticket_text: &str) -> std::result::Result<(), String> {
    onboard_seedless_as(ticket_text, None)
}

/// How long a `haven-pair:` code is honoured (and a ticket minted for it lives) — the enrollment
/// ticket's own ten minutes.
pub const PAIR_CODE_TTL_SECS: u64 = 600;

/// [`onboard_seedless`] for a device that ALREADY has its transport key — scan-to-link: the key
/// was made before any account was known, because the code the device showed names it, and the
/// ticket it was then sent is bound to exactly that key.
pub fn onboard_seedless_as(ticket_text: &str, device_seed: Option<&[u8]>) -> std::result::Result<(), String> {
    let base = Paths::resolve().map_err(|e| e.to_string())?;
    onboard_seedless_in(&base, |dir| Paths::resolve_for(dir).map_err(|e| e.to_string()), ticket_text, device_seed)
}

/// The body of [`onboard_seedless_as`], with the data tree named by the caller (`base`, and
/// `identity_paths` to resolve an identity's own directory) so it can run against a scratch tree.
pub(crate) fn onboard_seedless_in(
    base: &Paths,
    identity_paths: impl Fn(&str) -> std::result::Result<Paths, String>,
    ticket_text: &str,
    device_seed: Option<&[u8]>,
) -> std::result::Result<(), String> {
    let ticket = haven_ffi::enroll::enroll_ticket_parse(ticket_text.trim().to_string())
        .map_err(|e| format!("not a valid device-link code: {e}"))?;
    if ticket.account_id.len() != 32 || ticket.secret.len() != 32 || ticket.primary_device.len() != 32 {
        return Err("device-link code is malformed".into());
    }
    // Reject an expired ticket up front (10-min TTL; clock skew earlier than issue is NOT expired).
    let now = now_ms() / 1000;
    if now > ticket.issued_at && now.saturating_sub(ticket.issued_at) > 600 {
        return Err("this link has expired — generate a fresh one on your other device".into());
    }
    let account_hex = bytes_to_hex(&ticket.account_id);
    let mut ids = store::Identities::load(base);
    ids.add(&account_hex, "Linked device (seedless)");
    ids.save(base).map_err(|e| e.to_string())?;
    let entry_dir = ids.find(&account_hex).map(|e| e.dir.clone()).unwrap_or_default();
    let paths = identity_paths(&entry_dir)?;
    // Mint (or load) this device's stable transport key in the identity's data dir — or install
    // the one this device already showed in its code.
    let mut roster = crate::roster::DeviceRoster::load(&paths);
    if let Some(seed) = device_seed {
        if seed.len() != 32 {
            return Err("device key is malformed".into());
        }
        if roster.device_seed != seed {
            roster.device_seed = seed.to_vec();
            roster.save(&paths).map_err(|e| e.to_string())?;
        }
    }
    // Persist the seedless LINKING state (0600). The grant acceptance is the only writer that flips
    // `linked` and installs the account bundle / self-sync key.
    let mut s = crate::roster::Seedless::load(&paths);
    s.enabled = true;
    s.linked = false;
    s.relays = ticket.relays.clone();
    s.pending_ticket = Some(crate::roster::PendingTicketRec {
        account_id: ticket.account_id.clone(),
        verification: ticket.verification.clone(),
        secret: ticket.secret.clone(),
        primary_device: ticket.primary_device.clone(),
        issued_at: ticket.issued_at,
        relays: ticket.relays.clone(),
    });
    s.save(&paths).map_err(|e| e.to_string())?;
    Ok(())
}

impl Engine {
    /// Build the engine for an existing or freshly-created seed. Loads prefs + restores state.
    pub fn new(paths: Paths, seed: [u8; 32]) -> Result<Arc<Self>> {
        let social = HavenSocial::new(seed.to_vec())
            .map_err(|e| anyhow::anyhow!("HavenSocial::new: {e}"))?;
        let history_missing = open_history(&paths, &social)?;
        let prefs = Prefs::load(&paths);
        let media = LocalMedia::new(paths.media_dir());
        let scheduled = crate::scheduled::ScheduledStore::load(&paths.scheduled_file());
        let post_groups = crate::postgroups::PostGroups::load(&paths.post_groups_file());
        let roster = crate::roster::DeviceRoster::load(&paths);
        // Engine acts under this device's UNIQUE transport identity (parity with iOS configure() /
        // Android init): the account id stays the sealing/trust anchor + the contact handle friends
        // pin; friends resolve it to this device's node id via the signed roster (frame 27), so any
        // number of devices can run under one account without colliding on iroh discovery.
        let _ = social.use_device_identity(roster.device_seed.clone());
        let _ = social.register_device(
            roster.device_bundle(),
            crate::roster::DeviceRoster::device_name(),
            now_ms() / 1000,
        );
        // Matrix QA: dump account + device hex so the linked-device harness can authorize THIS
        // desktop on HavenStub (HTTP signs as the device id; without it Tauri gets REFUSED forever).
        {
            let acct = social.my_node_hex();
            let dev = social.my_device_node_hex();
            let _ = crate::fs::write(paths.root.join("qa-account-hex.txt"), &acct);
            let _ = crate::fs::write(paths.root.join("qa-device-hex.txt"), &dev);
            eprintln!(
                "qa-identity account={} device={}",
                &acct[..acct.len().min(12)],
                &dev[..dev.len().min(12)]
            );
        }
        // Matrix QA: optional peer public bundle at `qa-peer-bundle.bin` (parity with Android
        // `ingestQaPeerBundleIfPresent`). Lets circle crypto form when HELLO cannot dial and the
        // Mac is a second device of the iOS account that needs the Android friend in members.
        if let Ok(bundle) = crate::fs::read(paths.root.join("qa-peer-bundle.bin")) {
            if bundle.len() >= 32 {
                if let Ok(hex) = social.add_contact_bundle("default".into(), bundle) {
                    let name = crate::fs::read_to_string(paths.root.join("qa-peer-name.txt"))
                        .ok()
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| "QA Peer".into());
                    eprintln!("qa-peer-bundle ingested contact={} name={name}", &hex[..hex.len().min(8)]);
                }
            }
        }
        // Switch-Flip 1.0.7: turn the new crypto ON (seed-drop retirement + MLS keying). Both are
        // GATED in-core — inert (byte-identical to 1.0.6) until a circle is fully capable — and NOT
        // persisted, so they're set here after `register_device` and re-applied every launch in
        // `reapply_crypto_switches` (start()). Docs: `docs/SWITCH-FLIP-1.0.7.md` §3/§4.
        social.set_mls_keying(true);
        social.set_seed_drop_retire(true);
        // See `reapply_crypto_switches`: my own posts are exempt from the auto-delete window. Set
        // here too so no feed refresh can run against a false default before `start()`.
        social.set_keep_own_posts(true);
        let app_activity = load_app_activity(&paths);
        let dyn_state = DynState {
            seen_mailbox: load_seen_mailbox(&paths),
            notified: crate::fs::read_to_string(paths.root.join("notified.txt"))
                .map(|t| t.lines().filter(|l| !l.is_empty()).map(str::to_string).collect())
                .unwrap_or_default(),
            upload_totals: HashMap::new(),
            part_speeds: HashMap::new(),
            parts_seen: HashMap::new(),
            upload_turns: HashMap::new(),
            media_backed_up: crate::fs::read_to_string(paths.root.join("media-backed-up.txt"))
                .map(|t| t.lines().filter(|l| !l.is_empty()).map(str::to_string).collect())
                .unwrap_or_default(),
            media_audited: crate::fs::read_to_string(paths.root.join("media-audited.txt"))
                .map(|t| t.lines().filter_map(|l| l.split_once('\t').and_then(|(k, at)| Some((k.to_string(), at.parse().ok()?)))).collect())
                .unwrap_or_default(),
            media_unopenable: HashSet::new(),
            pending: load_friend_requests(&prefs),
            media_upload_progress: crate::fs::read_to_string(paths.root.join("media-upload-progress.txt"))
                .map(|t| {
                    t.lines()
                        .filter_map(|l| l.split_once('\t'))
                        .map(|(k, v)| (k.to_string(), v.to_string()))
                        .collect()
                })
                .unwrap_or_default(),
            // Pick half-finished media transfers back up rather than restarting them. `load` prunes
            // as it reads (expired, or part file gone), so nothing here can resume into bytes that
            // aren't there.
            reassembly: crate::mediaresume::ReassemblyIndex::load(
                paths.root.join("media-reassembly.txt"),
                paths.media_dir(),
            ),
            ..DynState::default()
        };
        Ok(Arc::new(Self {
            persist_pending: std::sync::atomic::AtomicBool::new(false),
            persist_order: Default::default(),
            persist_failed: std::sync::atomic::AtomicBool::new(false),
            started_empty: history_missing,
            revoked_told: std::sync::atomic::AtomicBool::new(false),
            mailbox_backlog: std::sync::atomic::AtomicBool::new(false),
            key_handoff_asked: StdMutex::new(0),
            history_pulling: std::sync::atomic::AtomicBool::new(false),
            history_looked_at: std::sync::atomic::AtomicU64::new(0),
            history_serving: std::sync::atomic::AtomicBool::new(false),
            media_keys_pulling: std::sync::atomic::AtomicBool::new(false),
            media_keys_serving: std::sync::atomic::AtomicBool::new(false),
            no_newest_listing: StdMutex::new(Default::default()),
            key_handoff_answered: StdMutex::new(HashMap::new()),
            self_refused: StdMutex::new((0, 0)),
            qa_call: std::sync::atomic::AtomicU8::new(0),
            last_epoch_reseal: StdMutex::new(0),
            qa_last_call_event: StdMutex::new("none".into()),
            dialing: StdMutex::new(callwire::Dialing::default()),
            qa_call_session: StdMutex::new(String::new()),
            qa_call_trail: StdMutex::new(String::new()),
            seed: Some(seed),
            social,
            paths,
            media,
            app: StdMutex::new(None),
            node: StdMutex::new(None),
            discovery_asked: StdMutex::new(HashMap::new()),
            history_asked_before: StdMutex::new(HashMap::new()),
            relay_host: StdMutex::new(None),
            quick_tunnel: StdMutex::new(None),
            derp_tunnel: StdMutex::new(None),
            derp_server: StdMutex::new(None),
            path_router: StdMutex::new(None),
            path_routed: StdMutex::new(false),
            turn_server: StdMutex::new(None),
            hosting: StdMutex::new(HostingOptions::default()),
            prefs: {
                #[cfg(not(target_arch = "wasm32"))]
                crate::relaydns::set_owner_hosts(prefs.owner_relay_hosts());
                StdMutex::new(prefs)
            },
            dyn_state: StdMutex::new(dyn_state),
            scheduled: StdMutex::new(scheduled),
            post_groups: StdMutex::new(post_groups),
            last_post_ts: StdMutex::new(0),
            roster: StdMutex::new(roster),
            seedless: StdMutex::new(crate::roster::Seedless::default()),
            enroll_tickets: StdMutex::new(Vec::new()),
            enroll_requests: StdMutex::new(Vec::new()),
            legacy_link: StdMutex::new(LegacyLink::default()),
            sched_counter: std::sync::atomic::AtomicU64::new(0),
            roster_pull_in_flight: std::sync::atomic::AtomicBool::new(false),
            card_backfill_done: std::sync::atomic::AtomicBool::new(false),
            roster_pull_at: StdMutex::new(HashMap::new()),
            relay_clients: TokioMutex::new(HashMap::new()),
            relay_health: StdMutex::new(HashMap::new()),
            s3: TokioMutex::new(None),
            http: engine_http_client(),
            http_url_bad: StdMutex::new(HashMap::new()),
            relay_interface_refresh_ms: StdMutex::new(HashMap::new()),
            app_activity: StdMutex::new(app_activity),
            #[cfg(test)]
            wake_log: StdMutex::new(Vec::new()),
            seen_relay: StdMutex::new(std::collections::HashSet::new()),
            media_purged: StdMutex::new(std::collections::HashSet::new()),
            roster_needed: StdMutex::new(std::collections::HashSet::new()),
            hello_offered: StdMutex::new(std::collections::HashSet::new()),
            last_heal_ms: StdMutex::new(0),
            roster_published: StdMutex::new(HashMap::new()),
            fabric_rebind: StdMutex::new(FabricRebindState::default()),
        }))
    }

    /// Build the engine for a **SEEDLESS** identity (seed-drop S4): no account master seed. The account
    /// identity is the granted PUBLIC bundle; this device authors + opens under its own device key plus
    /// the account-signed credential. Two sub-states, both handled here:
    ///   - **linked** (`seedless.account_bundle` present): `new_seedless(account_bundle, device_seed)`,
    ///     ingest the primary-signed roster wire verbatim (A3), run with the granted self-sync key.
    ///   - **linking** (bundle not yet granted): a provisional engine under the device's own bundle so
    ///     the transport comes up and the frame-28 request can be sent; it flips to linked on frame-29.
    /// `register_device` + push registration are always SKIPPED (A1: only the primary authors a roster).
    pub fn new_seedless(paths: Paths) -> Result<Arc<Self>> {
        let roster = crate::roster::DeviceRoster::load(&paths);
        let seedless = crate::roster::Seedless::load(&paths);
        // Linked: the real account bundle; linking: a placeholder (the device's own bundle) so the
        // constructor's invariants hold — it's never used to seal real content before the relaunch.
        let account_bundle = if seedless.account_bundle.len() >= 32 {
            seedless.account_bundle.clone()
        } else {
            roster.device_bundle()
        };
        let social = HavenSocial::new_seedless(account_bundle, roster.device_seed.clone())
            .map_err(|e| anyhow::anyhow!("HavenSocial::new_seedless: {e}"))?;
        let history_missing = open_history(&paths, &social)?;
        // Rebroadcast the primary's roster wire VERBATIM (A3) — installs our credential + capability
        // trailer without re-signing (a seedless device cannot mint a roster).
        if seedless.linked && !seedless.roster_wire.is_empty() {
            let _ = social.ingest_roster_wire(seedless.roster_wire.clone());
        }
        // Switch-Flip 1.0.7 (seedless): the keying + retirement gates are computed fleet-wide, so a
        // seedless device flips the same master switches (both gated in-core). It never performs a
        // primary-only op — no `register_device`, `retire_account_leaf`, or roster re-sign.
        social.set_mls_keying(true);
        social.set_seed_drop_retire(true);
        // See `reapply_crypto_switches`: my own posts are exempt from the auto-delete window. Set
        // here too so no feed refresh can run against a false default before `start()`.
        social.set_keep_own_posts(true);
        let prefs = Prefs::load(&paths);
        let media = LocalMedia::new(paths.media_dir());
        let scheduled = crate::scheduled::ScheduledStore::load(&paths.scheduled_file());
        let post_groups = crate::postgroups::PostGroups::load(&paths.post_groups_file());
        // NB: NO register_device — the primary is the sole roster authority (guarded in-core too, but
        // we never even call it here). The transport still binds to the device seed in `start()`.
        let app_activity = load_app_activity(&paths);
        let dyn_state = DynState {
            seen_mailbox: load_seen_mailbox(&paths),
            notified: crate::fs::read_to_string(paths.root.join("notified.txt"))
                .map(|t| t.lines().filter(|l| !l.is_empty()).map(str::to_string).collect())
                .unwrap_or_default(),
            upload_totals: HashMap::new(),
            part_speeds: HashMap::new(),
            parts_seen: HashMap::new(),
            upload_turns: HashMap::new(),
            media_backed_up: crate::fs::read_to_string(paths.root.join("media-backed-up.txt"))
                .map(|t| t.lines().filter(|l| !l.is_empty()).map(str::to_string).collect())
                .unwrap_or_default(),
            media_audited: crate::fs::read_to_string(paths.root.join("media-audited.txt"))
                .map(|t| t.lines().filter_map(|l| l.split_once('\t').and_then(|(k, at)| Some((k.to_string(), at.parse().ok()?)))).collect())
                .unwrap_or_default(),
            media_unopenable: HashSet::new(),
            pending: load_friend_requests(&prefs),
            media_upload_progress: crate::fs::read_to_string(paths.root.join("media-upload-progress.txt"))
                .map(|t| {
                    t.lines()
                        .filter_map(|l| l.split_once('\t'))
                        .map(|(k, v)| (k.to_string(), v.to_string()))
                        .collect()
                })
                .unwrap_or_default(),
            // Pick half-finished media transfers back up rather than restarting them. `load` prunes
            // as it reads (expired, or part file gone), so nothing here can resume into bytes that
            // aren't there.
            reassembly: crate::mediaresume::ReassemblyIndex::load(
                paths.root.join("media-reassembly.txt"),
                paths.media_dir(),
            ),
            ..DynState::default()
        };
        Ok(Arc::new(Self {
            persist_pending: std::sync::atomic::AtomicBool::new(false),
            persist_order: Default::default(),
            persist_failed: std::sync::atomic::AtomicBool::new(false),
            started_empty: history_missing,
            revoked_told: std::sync::atomic::AtomicBool::new(false),
            mailbox_backlog: std::sync::atomic::AtomicBool::new(false),
            key_handoff_asked: StdMutex::new(0),
            history_pulling: std::sync::atomic::AtomicBool::new(false),
            history_looked_at: std::sync::atomic::AtomicU64::new(0),
            history_serving: std::sync::atomic::AtomicBool::new(false),
            media_keys_pulling: std::sync::atomic::AtomicBool::new(false),
            media_keys_serving: std::sync::atomic::AtomicBool::new(false),
            no_newest_listing: StdMutex::new(Default::default()),
            key_handoff_answered: StdMutex::new(HashMap::new()),
            self_refused: StdMutex::new((0, 0)),
            qa_call: std::sync::atomic::AtomicU8::new(0),
            last_epoch_reseal: StdMutex::new(0),
            qa_last_call_event: StdMutex::new("none".into()),
            dialing: StdMutex::new(callwire::Dialing::default()),
            qa_call_session: StdMutex::new(String::new()),
            qa_call_trail: StdMutex::new(String::new()),
            seed: None,
            social,
            paths,
            media,
            app: StdMutex::new(None),
            node: StdMutex::new(None),
            discovery_asked: StdMutex::new(HashMap::new()),
            history_asked_before: StdMutex::new(HashMap::new()),
            relay_host: StdMutex::new(None),
            quick_tunnel: StdMutex::new(None),
            derp_tunnel: StdMutex::new(None),
            derp_server: StdMutex::new(None),
            path_router: StdMutex::new(None),
            path_routed: StdMutex::new(false),
            turn_server: StdMutex::new(None),
            hosting: StdMutex::new(HostingOptions::default()),
            prefs: {
                #[cfg(not(target_arch = "wasm32"))]
                crate::relaydns::set_owner_hosts(prefs.owner_relay_hosts());
                StdMutex::new(prefs)
            },
            dyn_state: StdMutex::new(dyn_state),
            scheduled: StdMutex::new(scheduled),
            post_groups: StdMutex::new(post_groups),
            last_post_ts: StdMutex::new(0),
            roster: StdMutex::new(roster),
            seedless: StdMutex::new(seedless),
            enroll_tickets: StdMutex::new(Vec::new()),
            enroll_requests: StdMutex::new(Vec::new()),
            legacy_link: StdMutex::new(LegacyLink::default()),
            sched_counter: std::sync::atomic::AtomicU64::new(0),
            roster_pull_in_flight: std::sync::atomic::AtomicBool::new(false),
            card_backfill_done: std::sync::atomic::AtomicBool::new(false),
            roster_pull_at: StdMutex::new(HashMap::new()),
            relay_clients: TokioMutex::new(HashMap::new()),
            relay_health: StdMutex::new(HashMap::new()),
            s3: TokioMutex::new(None),
            http: engine_http_client(),
            http_url_bad: StdMutex::new(HashMap::new()),
            relay_interface_refresh_ms: StdMutex::new(HashMap::new()),
            app_activity: StdMutex::new(app_activity),
            #[cfg(test)]
            wake_log: StdMutex::new(Vec::new()),
            seen_relay: StdMutex::new(std::collections::HashSet::new()),
            media_purged: StdMutex::new(std::collections::HashSet::new()),
            roster_needed: StdMutex::new(std::collections::HashSet::new()),
            hello_offered: StdMutex::new(std::collections::HashSet::new()),
            last_heal_ms: StdMutex::new(0),
            roster_published: StdMutex::new(HashMap::new()),
            fabric_rebind: StdMutex::new(FabricRebindState::default()),
        }))
    }

    /// True on a seedless device (no account master seed). Drives the enroll / self-sync-grant flow.
    pub fn is_seedless(&self) -> bool {
        self.seed.is_none()
    }

    /// Is this device a web device (its account-signed credential carries the web mark)?
    pub fn is_web_device(&self) -> bool {
        self.social.is_web_device()
    }

    // ---- Web Push (a browser with its tab closed) -----------------------------------------

    /// Tell the push worker about every browser this account revoked that it has not yet
    /// acknowledged (`/unregister-web`): it drops that browser's endpoint and refuses its
    /// credential from then on. Account-key holder only. Each one stays queued until the worker
    /// answers, so a revocation made offline is delivered the next time this runs.
    pub(crate) fn flush_web_push_revokes(self: &Arc<Self>) {
        let Some(seed) = self.seed else { return };
        let pending = self.prefs.lock().web_push_revokes.clone();
        if pending.is_empty() || crate::netgate::push_off() {
            return;
        }
        let me = self.clone();
        crate::rt::spawn(async move {
            for device in pending {
                let Some(body) = web_push_revoke_body(&seed, &device, now_ms() / 1000) else { continue };
                let sent = me
                    .http
                    .post(format!("{PUSH_RELAY}/unregister-web"))
                    .header("content-type", "application/json")
                    .timeout(std::time::Duration::from_secs(15))
                    .body(body.to_string())
                    .send()
                    .await;
                if sent.is_ok_and(|r| r.status().is_success()) {
                    let mut p = me.prefs.lock();
                    p.web_push_revokes.retain(|d| d != &device);
                    let _ = p.save(&me.paths);
                }
            }
        });
    }

    /// The body of this browser's registration with the push worker for `endpoint`, or `None` when
    /// this is not a linked web device. A browser has no account key: it files the endpoint under
    /// its account by presenting the account-signed credential that names its device key, and
    /// signing with that key (`haven_ffi::multidevice::web_push_registration`).
    fn web_push_registration_body(&self, endpoint: &str, ts_secs: u64) -> Option<serde_json::Value> {
        let b64 = |b: &[u8]| base64::engine::general_purpose::STANDARD.encode(b);
        let roster = self.roster.lock();
        let reg = haven_ffi::multidevice::web_push_registration(&roster.device_seed, roster.credential.as_deref()?, endpoint, ts_secs)?;
        Some(serde_json::json!({
            "nodeId": reg.account_hex,
            "deviceId": reg.device_hex,
            "platform": "web",
            "token": endpoint,
            "ts": ts_secs,
            "sig": b64(&reg.sig),
            "cred": b64(&reg.cred),
            "credSig": b64(&reg.cred_sig),
        }))
    }

    /// The body of this browser's request to end its registration for `endpoint` (notifications
    /// turned off): the device key's signature over `webpush-off-v1:<endpoint>`, plus the credential.
    fn web_push_unregistration_body(&self, endpoint: &str, ts_secs: u64) -> Option<serde_json::Value> {
        let b64 = |b: &[u8]| base64::engine::general_purpose::STANDARD.encode(b);
        let roster = self.roster.lock();
        let reg = haven_ffi::multidevice::web_push_unregistration(&roster.device_seed, roster.credential.as_deref()?, endpoint, ts_secs)?;
        Some(serde_json::json!({
            "nodeId": reg.account_hex,
            "deviceId": reg.device_hex,
            "token": endpoint,
            "ts": ts_secs,
            "sig": b64(&reg.sig),
            "cred": b64(&reg.cred),
            "credSig": b64(&reg.cred_sig),
        }))
    }

    /// The key a browser subscribes to push with (the worker's VAPID public key). `None` when the
    /// worker has no Web Push configured, cannot be reached, or this process must not call it.
    pub async fn web_push_key(&self) -> Option<String> {
        if crate::netgate::push_off() || !self.is_web_device() {
            return None;
        }
        let res = self.http.get(format!("{PUSH_RELAY}/webpush")).timeout(std::time::Duration::from_secs(15)).send().await.ok()?;
        if !res.status().is_success() {
            return None;
        }
        let v: serde_json::Value = serde_json::from_str(&res.text().await.ok()?).ok()?;
        v.get("key").and_then(|k| k.as_str()).filter(|k| !k.is_empty()).map(str::to_string)
    }

    /// File this browser's push endpoint under its account, so the people who would wake its
    /// phones wake it too. What it is then sent is a doorbell with no content (push/worker.js).
    /// Called again on every visit: a registration lapses after about thirty days.
    pub async fn web_push_register(&self, endpoint: String) -> Result<(), String> {
        if crate::netgate::push_off() {
            return Err("push is turned off for this session".into());
        }
        let body = self
            .web_push_registration_body(&endpoint, now_ms() / 1000)
            .ok_or("only a linked browser registers for web push")?;
        let res = self
            .http
            .post(format!("{PUSH_RELAY}/register"))
            .header("content-type", "application/json")
            .timeout(std::time::Duration::from_secs(15))
            .body(body.to_string())
            .send()
            .await
            .map_err(|e| e.to_string())?;
        if res.status().is_success() {
            Ok(())
        } else {
            Err(format!("the push service refused the registration ({})", res.status().as_u16()))
        }
    }

    /// Notifications turned off in this browser: tell the push worker to forget this browser's
    /// endpoint now (the browser also unsubscribes locally). Not a revocation; it may register again.
    pub async fn web_push_unregister(&self, endpoint: String) -> Result<(), String> {
        if crate::netgate::push_off() {
            return Err("push is turned off for this session".into());
        }
        let body = self
            .web_push_unregistration_body(&endpoint, now_ms() / 1000)
            .ok_or("only a linked browser registers for web push")?;
        let res = self
            .http
            .post(format!("{PUSH_RELAY}/unregister-web"))
            .header("content-type", "application/json")
            .timeout(std::time::Duration::from_secs(15))
            .body(body.to_string())
            .send()
            .await
            .map_err(|e| e.to_string())?;
        if res.status().is_success() {
            Ok(())
        } else {
            Err(format!("the push service refused the request ({})", res.status().as_u16()))
        }
    }

    /// (seedless, linked, linking) for the UI — `linking` = seedless but the grant hasn't landed yet.
    pub fn seedless_status(&self) -> (bool, bool, bool) {
        let seedless = self.is_seedless();
        let linked = self.seedless.lock().linked;
        (seedless, linked, seedless && !linked)
    }

    /// The self-sync key: derived from the account seed on a primary/legacy device, or the granted
    /// 32-byte key on a seedless device. `None` on a seedless device whose grant hasn't landed yet.
    fn self_sync_key(&self) -> Option<[u8; 32]> {
        match &self.seed {
            Some(seed) => Some(haven_p2p::identity::Identity::from_seed(seed).self_sync_key()),
            None => self.seedless.lock().self_sync_key32(),
        }
    }

    pub fn set_app(&self, app: AppHandle) {
        *self.app.lock() = Some(app);
    }

    pub fn set_foreground(&self, fg: bool) {
        self.dyn_state.lock().foreground = fg;
        if fg {
            self.bump_activity(); // back to foreground → snap sync cadence tight
        }
    }

    pub fn emit_changed(&self) {
        if let Some(app) = self.app.lock().clone() {
            let _ = app.emit("haven:changed", ());
        }
    }

    /// Emit an arbitrary frontend event. The archive importer runs on its own thread for minutes at
    /// a time and pushes progress with this rather than making the UI poll — and it is a no-op in
    /// headless mode, where there is no window to tell.
    pub fn emit_event(&self, name: &str, payload: serde_json::Value) {
        if let Some(app) = self.app.lock().clone() {
            let _ = app.emit(name, payload);
        }
    }

    /// This identity's data directory (the archive importer's resume checkpoint lives beside
    /// `prefs.json` / `scheduled.json`).
    pub fn paths(&self) -> &Paths {
        &self.paths
    }

    /// [`Self::notify`] with an optional `haven://…` deep link describing what the notification is
    /// ABOUT, so acting on it can open that rather than just raising the window.
    ///
    /// The link rides the in-app `haven:notify` event, which the frontend routes through the same
    /// `DeepLink` parser as a pasted or shared link — one route table, one set of rules about what a
    /// link may open. It is NOT attached to the OS toast: tauri-plugin-notification has no
    /// cross-platform click payload here, so a click on the native toast still only raises the app.
    /// That's an honest limitation rather than a silently-broken affordance — the in-app toast is
    /// clickable, and the fetch happens either way.
    fn notify_with_link(&self, title: &str, body: &str, deep_link: Option<&str>) {
        // Every deep-linked notification is also an ACTIVITY row, so the bell holds what a missed
        // toast said (the toast is ephemeral; the bell is where you catch up).
        if deep_link.is_some() {
            self.append_app_activity(title, body, deep_link);
        }
        // A deep-linked notification is worth showing while FOREGROUND too — "your media is back"
        // silently doing nothing for someone already looking at the app is the case this exists for.
        if deep_link.is_none() && self.dyn_state.lock().foreground {
            return;
        }
        if let Some(app) = self.app.lock().clone() {
            // Native OS notification (Action Center / toast) — skipped while frontmost, where the
            // in-app toast below is the better surface.
            if !self.dyn_state.lock().foreground {
                app.notify(title, body);
            }
            // …and an in-app event for a toast if a window is open.
            let _ = app.emit(
                "haven:notify",
                serde_json::json!({ "title": title, "body": body, "deepLink": deep_link }),
            );
        }
    }

    /// Append one app-layer row to the activity list (bounded, persisted). Called from
    /// `notify_with_link` — the bell mirrors every deep-linked notification this device raises.
    fn append_app_activity(&self, title: &str, body: &str, deep_link: Option<&str>) {
        let snapshot = {
            let mut rows = self.app_activity.lock();
            // Strictly after the newest row already here. Two rows written in one millisecond
            // used to share an id (`app-<ms>`) and a timestamp, so the list had two rows a UI
            // could not tell apart and their order was whichever the id tie-break gave.
            let at = now_ms().max(rows.first().map_or(0, |r| r.created_at.saturating_add(1)));
            rows.insert(0, ActivityRow {
                id: format!("app-{at}"),
                kind: "app".into(),
                circle_id: String::new(),
                actor_name: title.to_string(),
                snippet: body.to_string(),
                created_at: at,
                emoji: None,
                link: deep_link.map(str::to_string),
            });
            rows.truncate(200);
            rows.clone()
        };
        if let Ok(d) = serde_json::to_vec(&snapshot) {
            let _ = crate::fs::write(self.paths.root.join("activity-app.json"), d);
        }
    }

    /// The activity feed for the bell: core rows (reactions / comments / votes on MY events plus
    /// others' posts, stories and DMs, across every circle — `social.activity()`) merged with the
    /// app-layer rows, newest-first, capped. Names are resolved here; each row carries the
    /// interaction deep link the UI jumps to.
    pub fn activity(&self) -> Vec<ActivityRow> {
        let now = now_ms();
        let mut out: Vec<ActivityRow> = self
            .social
            .activity(0, now)
            .into_iter()
            .map(|it| {
                let link = if it.kind == "dm" {
                    Some(wire::interaction_link(&it.circle_id, Some(&it.id)))
                } else {
                    // Reactions/comments/votes link to the PARENT post; posts/stories to themselves.
                    let pid = it.target_id.clone().unwrap_or_else(|| it.id.clone());
                    Some(wire::interaction_link(&it.circle_id, Some(&pid)))
                };
                ActivityRow {
                    id: it.id,
                    kind: it.kind,
                    circle_id: it.circle_id,
                    actor_name: self.display_name(&it.actor_short),
                    snippet: it.snippet,
                    created_at: it.created_at,
                    emoji: it.emoji,
                    link,
                }
            })
            .collect();
        out.extend(self.app_activity.lock().iter().cloned());
        out.sort_by(|a, b| b.created_at.cmp(&a.created_at).then(a.id.cmp(&b.id)));
        out.truncate(200);
        out
    }

    /// The bell's "seen up to" watermark (unix ms) — rows newer than this badge.
    pub fn activity_seen_at(&self) -> u64 {
        self.prefs.lock().activity_seen_at
    }

    /// Opening the bell marks everything current as seen. MONOTONIC — merged per-key MAX across my
    /// devices via `setting:activitySeenAt`, so this clears the badge fleet-wide.
    pub fn mark_activity_seen(&self) {
        {
            let mut p = self.prefs.lock();
            let now = now_ms();
            if now <= p.activity_seen_at {
                return;
            }
            p.activity_seen_at = now;
            let _ = p.save(&self.paths);
        }
        self.nudge_self_sync(); // clear the bell badge on my other devices promptly
        self.emit_changed();
    }

    /// Pinned DM ids in pin order (synced via `setting:pinnedDMs`).
    pub fn pinned_dms(&self) -> Vec<String> {
        self.prefs.lock().pinned_dms.clone()
    }

    /// Replace the pinned-DM list (the UI enforces the 6-cap; clamped here too).
    pub fn set_pinned_dms(&self, ids: Vec<String>) {
        let changed = {
            let mut p = self.prefs.lock();
            let ids: Vec<String> = ids.into_iter().take(6).collect();
            let changed = ids != p.pinned_dms;
            p.pinned_dms = ids;
            let _ = p.save(&self.paths);
            changed
        };
        if changed {
            self.nudge_self_sync(); // pin/unpin reaches my other devices promptly
        }
    }

    /// One blind wake through the push Worker (`/notify`): `ciphertext` = a sealed+SIGNED banner
    /// only the recipient's device can open (the Worker forwards it blind); `event` inlines the
    /// sealed circle envelope for push-inline sync; `silent` delivers with no banner (syncSelf /
    /// republish traffic). Fire-and-forget — polling still carries everything if push is down.
    /// Parity with iOS `PushManager.wake` / `syncSelf`.
    fn push_wake(&self, node_hex: &str, ciphertext: Option<String>, event: Option<String>, silent: bool) {
        #[cfg(test)]
        self.wake_log.lock().push((node_hex.to_string(), ciphertext.clone(), silent));
        if node_hex.is_empty() || crate::netgate::push_off() {
            return;
        }
        let mut body = serde_json::json!({
            "nodeId": node_hex,
            "ciphertext": ciphertext.unwrap_or_else(|| "_".into()),
        });
        // The Worker inlines an event only while payload + event stays under ~3900 chars and drops anything
        // bigger ("ev dropped"); a re-sealed / hybrid-signed envelope is 9-88 KB, so uploading it was pure waste
        // (and a catch-up fired one such request per envelope). The woken device pulls the rest from its mailbox.
        if let Some(e) = event {
            if e.len() <= PUSH_INLINE_MAX_B64 {
                body["event"] = e.into();
            }
        }
        if silent {
            body["silent"] = true.into();
        }
        if crate::netgate::offline() {
            return;   // HAVEN_NO_NET: no peer is woken from the harness
        }
        qa_media::bump(&qa_media::PUSH_NOTIFY, 1);
        let http = self.http.clone();
        crate::rt::spawn(async move {
            // Manual JSON body — this crate's reqwest is built without the `json` feature.
            let _ = http
                .post(format!("{PUSH_RELAY}/notify"))
                .header("content-type", "application/json")
                .timeout(std::time::Duration::from_secs(15))
                .body(body.to_string())
                .send()
                .await;
        });
    }

    // ---- identity / profile -----------------------------------------------------------

    pub fn node_id_hex(&self) -> String {
        self.social.my_node_hex()
    }

    /// The account's reach-me `HavenLink`, derived from its PUBLIC bundle. Works without the account
    /// seed (a seedless device shares the same account id), so it's built from the bundle either way.
    fn reach_link(&self) -> Option<haven_p2p::link::HavenLink> {
        let bundle = self.account_bundle();
        if bundle.len() < 32 {
            return None;
        }
        let id = haven_p2p::identity::HavenId::from_bytes(&bundle).ok()?;
        Some(haven_p2p::link::HavenLink::from_identity(&id))
    }

    pub fn invite_uri(&self) -> String {
        let base = self.reach_link().map(|l| l.to_uri()).unwrap_or_default();
        self.friend_invite_embed(self.embed_invite_hints(base))
    }

    pub fn invite_link(&self, domain: &str) -> String {
        let base = self.reach_link().map(|l| l.to_web(domain)).unwrap_or_default();
        self.friend_invite_embed(self.embed_invite_hints(base))
    }

    // ---- invite device-id hints (roster-bootstrap bridge) --------------------------------
    //
    // Under the device-seed transport a friend's ACCOUNT id resolves to no node, and their signed
    // roster (frame 27) can only arrive over a path that itself needs a device id — the bootstrap
    // deadlock. The invite link therefore carries my device node id(s) as a `?d=` query BEFORE the
    // `#` fragment (an old parser reads only the fragment, so the link stays compatible); the
    // scanner dials the hints until the real roster supersedes them. Mirrors iOS/Android.

    /// Insert `?d=<my device ids>` before the link's `#` fragment.
    fn embed_invite_hints(&self, link: String) -> String {
        let acct = self.social.my_node_hex().to_lowercase();
        let mut ids: Vec<String> = vec![self.social.my_device_node_hex()];
        for d in self.social.device_node_ids_for(acct.clone()) {
            let l = d.to_lowercase();
            if l != acct && !ids.iter().any(|i| i.to_lowercase() == l) {
                ids.push(d);
            }
        }
        ids.retain(|i| i.len() == 64);
        ids.truncate(4);
        let Some(hash) = link.find('#') else { return link };
        if ids.is_empty() || link.contains('?') {
            return link;
        }
        format!("{}?d={}{}", &link[..hash], ids.join(","), &link[hash..])
    }

    /// The `d=` device ids from a pasted/scanned link (empty when absent). Only 64-hex ids pass.
    fn extract_invite_hints(link: &str) -> Vec<String> {
        let Some(q_start) = link.find('?') else { return vec![] };
        let end = link.find('#').unwrap_or(link.len());
        if q_start >= end {
            return vec![];
        }
        for pair in link[q_start + 1..end].split('&') {
            let Some((k, v)) = pair.split_once('=') else { continue };
            if k != "d" {
                continue;
            }
            return v
                .split(',')
                .map(|s| s.to_lowercase())
                .filter(|s| s.len() == 64 && s.chars().all(|c| c.is_ascii_hexdigit()))
                .take(4)
                .collect();
        }
        vec![]
    }

    /// Remember a contact's invite-hint device ids (dialed until their signed roster lands).
    fn record_device_hints(&self, account_hex: &str, ids: Vec<String>) {
        if ids.is_empty() {
            return;
        }
        let key = account_hex.to_lowercase();
        let mut p = self.prefs.lock();
        let cur = p.device_hints.entry(key).or_default();
        for d in ids {
            if !cur.contains(&d) {
                cur.push(d);
            }
        }
        let excess = cur.len().saturating_sub(8);
        if excess > 0 {
            cur.drain(..excess);
        }
        let _ = p.save(&self.paths);
    }

    /// Fresh evidence a peer is reachable NOW (approved, a hello from them): clear the iroh dial
    /// backoff on every id we'd dial them on, so the next send tries at once instead of sitting out a
    /// gate armed while they were offline (iOS/Android `forgiveDials` parity).
    fn forgive_dials(&self, account_hex: &str, extra: Option<&str>) {
        let Some(node) = self.node.lock().clone() else { return };
        let acct = account_hex.to_lowercase();
        let mut ids: Vec<String> = vec![acct.clone()];
        ids.extend(self.social.device_node_ids_for(acct.clone()).into_iter().map(|d| d.to_lowercase()));
        ids.extend(self.device_hints_for(&acct));
        if let Some(e) = extra {
            ids.push(e.to_lowercase());
        }
        ids.sort();
        ids.dedup();
        for id in ids.into_iter().filter(|i| i.len() == 64) {
            let _ = node.forgive_dial(id);
        }
    }

    fn device_hints_for(&self, account_hex: &str) -> Vec<String> {
        self.prefs.lock().device_hints.get(&account_hex.to_lowercase()).cloned().unwrap_or_default()
    }

    // ---- account device discovery (relay-optional reachability) --------------------------

    /// Publish my account -> device-id mapping to the public directory, so a contact who holds only
    /// my account id can dial one of my devices with NO relay in common. Fire-and-forget; the
    /// publisher re-publishes on its own TTL for as long as the node lives. iOS/Android parity.
    fn publish_account_devices(self: &Arc<Self>) {
        let node = self.node.lock().clone();
        let Some(node) = node else { return };
        let social = self.social.clone();
        crate::rt::spawn(async move {
            match node.publish_account_devices(social).await {
                Ok(ids) if !ids.is_empty() => log::info!("discovery published devices={}", ids.len()),
                Ok(_) => {}
                Err(e) => log::debug!("discovery publish failed: {e}"),   // additive - never fatal
            }
        });
    }

    /// Look up device ids for a contact we have NO way to dial — no signed roster, no invite hint,
    /// just an account id that is not a transport address. Results are recorded as dial HINTS, never
    /// as authorization: content stays sealed to the circle epoch key and inbound frames stay gated
    /// on the signed roster. Throttled per account (most contacts have simply never published, and
    /// an unthrottled lookup would fire a DNS round-trip per peer per sync tick to learn nothing).
    fn resolve_missing_device_ids(self: &Arc<Self>, account_hex: &str) {
        const RETRY_MS: u64 = 600_000; // 10 min
        let node = self.node.lock().clone();
        let Some(node) = node else { return };
        let key = account_hex.to_lowercase();
        {
            let mut asked = self.discovery_asked.lock();
            let now = now_ms();
            if let Some(at) = asked.get(&key) {
                if now.saturating_sub(*at) < RETRY_MS {
                    return;
                }
            }
            asked.insert(key.clone(), now);
        }
        let me = self.clone();
        crate::rt::spawn(async move {
            let Ok(ids) = node.resolve_account_devices(key.clone()).await else { return };
            if ids.is_empty() {
                return;
            }
            log::info!("discovery resolved {} devices={}", &key[..8.min(key.len())], ids.len());
            me.record_device_hints(&key, ids);
            // A peer we could not reach a moment ago is reachable NOW. Don't make them wait for the
            // next sync tick and the announce cadence to find that out: re-announce our relays and
            // sync immediately — what a peer with no relay in common is missing is exactly that
            // announce.
            me.reannounce_own_relay();
            me.sync_with_contacts();
        });
    }

    pub fn get_profile(&self) -> Profile {
        self.prefs.lock().profile.clone()
    }

    pub fn set_profile(self: &Arc<Self>, profile: Profile) {
        let edited = {
            let mut p = self.prefs.lock();
            // Stamp each field the user actually CHANGED (LWW), so a remote sibling edit only overrides
            // ours when it's newer. Mirrors iOS ProfileStore.stamp on each edited field.
            if p.profile.name != profile.name {
                p.stamp_profile_field("name");
            }
            if p.profile.emoji != profile.emoji {
                p.stamp_profile_field("emoji");
            }
            if p.profile.bio != profile.bio {
                p.stamp_profile_field("bio");
            }
            if p.profile.link != profile.link {
                p.stamp_profile_field("link");
            }
            let edited = p.profile.name != profile.name
                || p.profile.emoji != profile.emoji
                || p.profile.bio != profile.bio
                || p.profile.link != profile.link
                || p.profile.avatar != profile.avatar;
            p.profile = profile;
            let _ = p.save(&self.paths);
            edited
        };
        if edited {
            self.nudge_self_sync(); // reach my other devices in seconds, not next scheduled pass
        }
        // Re-greet contacts so the new name/card propagates.
        self.sync_with_contacts();
        self.emit_changed();
    }

    // ---- multi-identity -----------------------------------------------------------------

    /// (node_hex, label, is_active) for every identity on this device.
    pub fn identities(&self) -> Vec<(String, String, bool)> {
        let ids = store::Identities::load(&self.paths);
        ids.items
            .iter()
            .map(|e| (e.node_hex.clone(), e.label.clone(), e.node_hex == ids.active))
            .collect()
    }

    /// Mint a brand-new identity (its seed goes to the secure store). Does not switch to it.
    pub fn add_identity(&self, label: &str) -> Result<String> {
        let acct = Account::generate();
        let seed: [u8; 32] = acct
            .secret_seed()
            .try_into()
            .map_err(|_| anyhow::anyhow!("generated seed not 32 bytes"))?;
        let hex = acct.node_id_hex();
        store::save_identity_seed(&hex, &seed)?;
        let mut ids = store::Identities::load(&self.paths);
        ids.add(&hex, label);
        ids.save(&self.paths)?;
        self.emit_changed();
        Ok(hex)
    }

    /// Adopt an existing identity from a 32-byte seed (e.g. a transfer from another device).
    pub fn import_identity(&self, label: &str, seed: [u8; 32]) -> Result<String> {
        let acct = Account::from_seed(seed.to_vec()).map_err(|e| anyhow::anyhow!("bad seed: {e}"))?;
        let hex = acct.node_id_hex();
        store::save_identity_seed(&hex, &seed)?;
        let mut ids = store::Identities::load(&self.paths);
        ids.add(&hex, label);
        ids.save(&self.paths)?;
        self.emit_changed();
        Ok(hex)
    }

    pub fn rename_identity(&self, node_hex: &str, label: &str) -> Result<()> {
        let mut ids = store::Identities::load(&self.paths);
        if !ids.rename(node_hex, label) {
            return Err(anyhow::anyhow!("unknown identity"));
        }
        ids.save(&self.paths)?;
        self.emit_changed();
        Ok(())
    }

    /// Make `node_hex` the active identity. Mirrors its seed to the legacy `master-seed` so the
    /// headless relay follows it too. The caller must relaunch the app to rebuild the engine.
    pub fn set_active_identity(&self, node_hex: &str) -> Result<()> {
        let mut ids = store::Identities::load(&self.paths);
        if !ids.set_active(node_hex) {
            return Err(anyhow::anyhow!("unknown identity"));
        }
        if let Some(seed) = store::load_identity_seed(node_hex)? {
            store::save_seed(&seed)?;
            // Switching to a DIFFERENT identity: clear the self-sync base so the rebuilt engine doesn't
            // diff the new (empty-until-synced) account against the old identity's base and tombstone it.
            store::remove_if_exists(&self.paths.selfsync_state_file());
        }
        ids.save(&self.paths)?;
        Ok(())
    }

    pub fn remove_identity(&self, node_hex: &str) -> Result<()> {
        let mut ids = store::Identities::load(&self.paths);
        match ids.remove(node_hex) {
            Some(dir) => {
                ids.save(&self.paths)?;
                store::delete_identity_seed(node_hex);
                if !dir.is_empty() {
                    let _ = crate::fs::remove_dir_all(self.paths.base.join(dir));
                }
                self.emit_changed();
                Ok(())
            }
            None => Err(anyhow::anyhow!("cannot remove the active or an unknown identity")),
        }
    }

    // ---- start --------------------------------------------------------------------------

    /// Start the iroh node and begin syncing. Safe to call repeatedly.
    pub async fn start(self: &Arc<Self>) {
        // HAVEN_NO_NET: `lib.rs` already declines to call this, but saying it here is what makes the
        // adaptive mailbox/sync loop offline too — `start_mailbox_loop` is spawned from this fn.
        if crate::netgate::offline() {
            return;
        }
        {
            if self.node.lock().is_some() {
                return;
            }
        }
        // Switch-Flip 1.0.7 §§2-5: re-apply the non-persisted crypto switches every launch (master
        // keying/retire + per-circle creator pin + DM live-lane). Cheap, gated in-core.
        self.reapply_crypto_switches();
        // Haven fabric BEFORE bind: iroh takes RelayMap at Endpoint construct time. Applying after
        // HavenNode::start left the main node on n0 for the whole session even when prefs already
        // knew circle DERP URLs. Late learns still call refresh_haven_fabric for the next bind.
        self.refresh_haven_fabric();
        let listener: Arc<dyn InboundListener> = Arc::new(NodeListener {
            engine: Arc::downgrade(self),
        });
        // Bind the transport to the per-DEVICE seed (unique node/relay id per install, parity with
        // iOS/Android device-seed transport) — never the account id, which is identity-only.
        let device_seed = self.roster.lock().device_seed.clone();
        match HavenNode::start(device_seed, listener).await {
            Ok(node) => {
                *self.node.lock() = Some(node);
                // Account id -> my device ids in the public directory, so a contact who holds only
                // my account id can dial me with NO relay in common (parity with iOS/Android).
                self.publish_account_devices();
                // Record which fabric map this bind used so mid-session learns can soft-rebind only
                // when the set actually changes (not on every refresh).
                self.fabric_rebind.lock().bound_derp_urls = crate::net::active_derp_urls();
                self.dyn_state.lock().started = true;
                self.emit_changed();
                self.sync_with_contacts();
                // Seedless LINKING device: fire the frame-28 request now that the transport is up (the
                // mailbox loop keeps re-sending until the grant lands).
                self.send_seedless_enroll_request();
                self.poll_mailbox().await;
                self.request_missing_media();
                // Launch-time media drain: finish uploading any of MY media a relay never received —
                // e.g. a story posted the instant before the app last closed, whose blob upload was cut
                // off mid-flight. The set of what still needs uploading is re-derived from the feed and
                // the confirmed-on-relay ledger is persisted (media-backed-up.txt, reloaded in
                // Engine::new), so this just re-attempts every not-yet-confirmed ref NOW instead of
                // waiting for the first ~10s sync tick — an unfinished upload can't sit stranded. Fully
                // idempotent (confirmed refs are skipped before any read). Mirrors iOS
                // MediaBackupQueue.drainPersisted / Android drainPersistedBackups.
                self.backfill_media_to_relays().await;
                self.dyn_state.lock().last_media_backfill_ms = now_ms();
            }
            Err(e) => {
                log::error!("node start failed: {e}");
            }
        }
        // Switch-Flip 1.0.7 §1 migration: an existing multi-device upgrader sheds its legacy bare
        // account leaf ONCE (gated + idempotent) so the roster reaches the device-only shape live
        // keying + retirement require. No-op for a fresh device-only install or until fully capable.
        self.maybe_migrate_retire_account_leaf().await;
        self.maybe_reseal_own_media().await; // 1.0.8: overwrite my media a 1.0.7 build froze (once)
        self.reconcile_superseded_circles(); // collapse any upgraded/duplicated circle at launch (LWW tombstone)
        self.fire_due_scheduled(); // flush anything overdue from while the app was closed
        self.purge_stale_relays().await; // erase relays inactive AND unseen > 7 days (config else survives)
        self.migrate_media_names(); // files stored before names carried the kind (once, off-thread)
        self.maybe_weekly_media_sweep(); // orphaned media blobs (at most once a week; runs off-thread)
        self.enforce_local_limits(false); // #4 device-local age/size caps (throttled; no-op if both off)
        self.enforce_web_media_budget();
        self.bump_activity(); // seed activity NOW so launch starts at tight cadence (idle=huge would else max-back-off)
        self.start_mailbox_loop();
    }

    // ---- Switch-Flip 1.0.7 crypto enablers (docs/SWITCH-FLIP-1.0.7.md) -------------------------

    /// Re-apply the NON-PERSISTED 1.0.7 crypto switches — the master keying/retirement switches
    /// (§3/§4), the per-circle creator pin (§2, for circles this device created), and the DM
    /// live-lane mark (§5). All are gated in-core, so this is a cheap no-op for content until a
    /// circle is fully capable. Called on every launch (start()) and after create/DM-open.
    fn reapply_crypto_switches(self: &Arc<Self>) {
        self.social.set_mls_keying(true);
        // MY OWN posts are never aged out by the auto-delete window. The window exists so a member's
        // disk is not filled by OTHER people's history; my own feed is my archive, and deleting it
        // is not a storage policy, it is data loss. The core has always supported this
        // (`keep_own_posts`, honoured by `purge_expired`) and documents the app as owning the
        // toggle — but no client ever called it, so it sat false everywhere.
        //
        // That is what ate the Instagram import: every imported post is backdated years, so the
        // first feed refresh after publishing purged the lot and freed their blobs. Kept stories
        // survived only because pinning exempts them, which is exactly why stories were the one
        // thing that appeared.
        self.social.set_keep_own_posts(true);
        // Retirement is a fleet-wide gate; a seedless device flips it too (it never runs a
        // primary-only op). Both switches are inert until every member is affirmatively capable.
        self.social.set_seed_drop_retire(true);
        let my_hex = self.node_id_hex();
        let created: Vec<String> = self.prefs.lock().created_circles.clone();
        for c in self.social.circles() {
            if c.id.starts_with("dm:") {
                self.pin_dm_authority(&c.id);
            } else if created.iter().any(|x| x == &c.id) {
                // §2: I am the authority root of the circles I created. The pin issues an
                // account-signed self-grant that propagates to members on the control lane.
                self.social.set_circle_creator(c.id.clone(), my_hex.clone());
            }
        }
    }

    /// §2 + §5 for a `dm:` circle: pin the creator DETERMINISTICALLY (both endpoints agree on the
    /// lexicographically-smallest member node hex encoded in the id) so admin authority is consistent,
    /// and mark it a LIVE LANE so — once keying-live — each message carries the per-message forward-
    /// secrecy ratchet. A no-op on content while the master switch / capability gate is unmet.
    fn pin_dm_authority(&self, circle_id: &str) {
        self.social.set_circle_live_lane(circle_id.to_string(), true);
        // "dm:<a>-<b>" (ids sorted at construction) → the first member is the deterministic creator.
        if let Some(first) = circle_id.trim_start_matches("dm:").split('-').next() {
            if first.len() == 64 {
                self.social.set_circle_creator(circle_id.to_string(), first.to_string());
            }
        }
    }

    /// §1 migration — shed the legacy bare `{account}` roster leaf exactly ONCE for an existing
    /// multi-device account, so the roster settles at the device-only shape live keying + retirement
    /// require (without it a migrated `{account, device}` roster is stranded permanently at `shadow`).
    /// Primary-only, gated + idempotent in-core: a no-op (returns false) until the fleet is fully
    /// device-capable and the retire switch is on. New device-only installs skip it (roster not
    /// enabled). Latched via a sticky prefs flag so it never churns once done.
    async fn maybe_migrate_retire_account_leaf(self: &Arc<Self>) {
        if self.seed.is_none() {
            return; // seedless never mints/re-signs a roster (A1)
        }
        // Only an EXISTING multi-device account carries the legacy bare-account leaf. A fresh
        // device-only install (roster never enabled) has nothing to retire.
        if !self.roster.lock().is_enabled() {
            return;
        }
        if self.prefs.lock().account_leaf_retired {
            return; // already migrated (sticky)
        }
        // Gated in-core: false until retire switch ON + own account seed-drop-capable + device
        // identity adopted. Safe to retry each launch; latch only once it actually succeeds.
        if self.social.retire_account_leaf() {
            {
                let mut p = self.prefs.lock();
                p.account_leaf_retired = true;
                let _ = p.save(&self.paths);
            }
            // Rebroadcast the higher-version, device-only roster wire so contacts drop my account
            // leaf from their sealing set + tree (frame 27 to contacts + relays + the headless relay).
            self.sync_with_contacts();
            self.publish_device_roster().await;
            self.emit_changed();
            log::info!("account-leaf migration complete — roster is now device-only (1.0.7 §1)");
        }
    }

    /// 1.0.8 media recovery — run ONCE. A 1.0.7 build device-signed my posted media and, because a
    /// blob is content-addressed + write-once, froze it so friends could never open it. The core fix
    /// re-seals account-signed; this force-re-uploads my OWN media (only what I still hold the
    /// plaintext for) to overwrite the stale frozen blob on every reachable destination. Sticky latch,
    /// off the launch path. Mirrors iOS `MediaRecovery` / Android `runMediaRecoveryOnceIfNeeded`.
    async fn maybe_reseal_own_media(self: &Arc<Self>) {
        const MAX_ATTEMPTS: u32 = 10;
        if self.prefs.lock().media_resealed_v108 {
            return;
        }
        // Enumerate my OWN posted media I STILL hold the plaintext for (the re-seal reads the original
        // file); anything the storage sweep cleared is gone and must not block the latch.
        let mut held: Vec<(String, String)> = vec![]; // (circle_id, ref)
        let mut seen: HashSet<String> = HashSet::new();
        for c in self.social.circles() {
            for item in self.social.feed(c.id.clone(), now_ms(), None) {
                if !item.is_me { continue; }
                for r in item.media {
                    if !LocalMedia::is_synthetic(&r) && self.media.has(&r) && seen.insert(r.clone()) {
                        held.push((c.id.clone(), r));
                    }
                }
                for cm in item.comments {
                    if !cm.is_me { continue; }
                    for r in cm.media {
                        if !LocalMedia::is_synthetic(&r) && self.media.has(&r) && seen.insert(r.clone()) {
                            held.push((c.id.clone(), r));
                        }
                    }
                }
            }
        }
        let mut done: HashSet<String> =
            self.prefs.lock().media_reseal_refs.iter().cloned().collect();
        // Collect the not-yet-confirmed refs first so the loop can mutate `done` without holding an
        // immutable borrow of it through the filter iterator.
        let todo: Vec<(String, String)> =
            held.iter().filter(|(_, r)| !done.contains(r)).cloned().collect();
        for (circle_id, r) in &todo {
            // A destination accepted the fresh blob → this ref is repaired. Heal + retry on a refusal
            // exactly as `upload_media` does: this migration latches after MAX_ATTEMPTS, so a ref that
            // is merely awaiting authorization would otherwise burn its attempts and be written off as
            // un-repairable while every relay was healthy the whole time.
            if self.upload_media_inner(circle_id, r, true).await
                || (self.heal_forbidden_relays().await
                    && self.upload_media_inner(circle_id, r, true).await)
            {
                done.insert(r.clone());
            }
        }
        let attempts = self.prefs.lock().media_reseal_attempts + 1;
        // Latch when every repairable ref is confirmed, or after enough tries that a still-failing ref
        // is almost certainly un-repairable (its destination is gone / was never reachable).
        let latched = held.iter().all(|(_, r)| done.contains(r)) || attempts >= MAX_ATTEMPTS;
        {
            let mut p = self.prefs.lock();
            p.media_reseal_refs = done.iter().cloned().collect();
            p.media_reseal_attempts = attempts;
            p.media_resealed_v108 = latched;
            let _ = p.save(&self.paths);
        }
        if !held.is_empty() {
            log::info!("media recovery: {}/{} authored blobs re-sealed + overwritten (attempt {attempts})", done.len(), held.len());
        }
    }

    /// Self-sync on its OWN clock, never queued behind the mailbox poll and the sync fan-out.
    ///
    /// It used to run in the heartbeat right after `poll_mailbox`, in series — and a poll over a fat
    /// mailbox (or one stuck behind the engine lock) took minutes, so self-sync passes on the e2e
    /// desktop leg landed 5 and 11 minutes apart. Self-sync is how this device learns what my OTHER
    /// devices changed — above all a relay adopted on the phone (my own devices get no frame-19
    /// announce: that goes to circle MEMBERS), so the desktop sat on its old relays and missed
    /// everything posted to a private circle on the new one for ~10 minutes (e2e `multirelay`: A's
    /// private post never / 584 s on desktop; Android, whose self-sync has its own clock, 2.6 s).
    /// Same adaptive cadence as the poll (30 s base) and the same debounced nudge; `poll_self_sync`
    /// is single-flight, so a slow pass is skipped over, never stacked.
    fn start_self_sync_loop(self: &Arc<Self>) {
        let me = self.clone();
        me.flush_web_push_revokes();   // a revocation made offline last run is delivered now
        crate::rt::spawn(async move {
            loop {
                crate::rt::sleep(std::time::Duration::from_secs(2)).await;
                let now = now_ms();
                let due = {
                    let mut st = me.dyn_state.lock();
                    let (due, next) = self_sync_schedule(
                        now,
                        st.selfsync_nudge_at_ms,
                        st.next_self_sync_due_ms,
                        Self::adaptive_interval(now, st.last_activity_ms, 30_000),
                    );
                    if due {
                        st.selfsync_nudge_at_ms = 0;
                        st.next_self_sync_due_ms = next;
                    }
                    due
                };
                if due {
                    me.poll_self_sync().await;
                }
            }
        });
    }

    /// Base cadence stretched by how long the app has sat idle. Idle <3min = base; <15min = ×3; else ×6.
    fn adaptive_interval(now: u64, last_activity_ms: u64, base: u64) -> u64 {
        let idle = now.saturating_sub(last_activity_ms);
        if idle < 180_000 {
            base
        } else if idle < 900_000 {
            base * 3
        } else {
            base * 6
        }
    }

    /// Mark "something is happening" → snap both timers back to their tight base cadence immediately.
    fn bump_activity(&self) {
        let mut st = self.dyn_state.lock();
        st.last_activity_ms = now_ms();
        st.next_sync_due_ms = 0;
        st.next_poll_due_ms = 0;
        st.next_self_sync_due_ms = 0;
    }

    /// qa-cmd v2 cadence contract (DEBUG driver only — see `qa.rs`): a qa op represents a user
    /// ACTIVELY using the app. A MUTATING op is the real user-activity hook verbatim
    /// (`bump_activity`) plus ONE immediate off-schedule mailbox pass, so freshly authored
    /// content uploads NOW instead of on the next 10s heartbeat (off-schedule polls already
    /// overlap the loop elsewhere — relay add, s3_configure — so this is the same tolerance).
    /// The non-mutating `dump` op resets the adaptive idle multiplier but must NOT force a
    /// poll — receivers converge at their real active-cadence poll, keeping measured
    /// convergence latency honest — so armed (possibly idle-stretched) due times are clamped
    /// down to the tight base, never to "now".
    #[cfg(debug_assertions)]
    pub fn qa_mark_user_active(self: &Arc<Self>, mutating: bool) {
        if mutating {
            self.bump_activity();
            let me = self.clone();
            crate::rt::spawn(async move {
                me.poll_mailbox().await;
                me.poll_self_sync().await;
            });
        } else {
            let now = now_ms();
            let mut st = self.dyn_state.lock();
            st.last_activity_ms = now;
            // Base cadences from start_mailbox_loop: poll 30s, sync 20s.
            st.next_poll_due_ms = st.next_poll_due_ms.min(now + 30_000);
            st.next_sync_due_ms = st.next_sync_due_ms.min(now + 20_000);
            st.next_self_sync_due_ms = st.next_self_sync_due_ms.min(now + 30_000);
        }
    }

    /// A LOCAL mutation of self-sync-carried state just happened (profile edit, circle
    /// create/membership, DM pin, read watermark, synced setting…) → arm a short debounced
    /// deadline; the heartbeat runs ONE self-sync pass when it expires (see `start_mailbox_loop`).
    /// Without this, an edit only propagated on the next scheduled pass — 30s base, stretched to
    /// minutes when idle — so a profile change took "never within 30s" to reach the user's other
    /// devices. Each call slides the deadline, coalescing an edit burst (renaming twice, pinning
    /// three DMs) into a single pass. Deliberately does NOT touch the periodic cadence.
    fn nudge_self_sync(&self) {
        self.dyn_state.lock().selfsync_nudge_at_ms = now_ms() + 4_000;
    }

    // Adaptive sync cadence (device-heat control). The loop keeps a cheap 10s heartbeat, but the
    // EXPENSIVE work (mailbox poll, mesh dials, relay re-announce, media retry/backfill) only runs
    // when it's DUE. When the app is idle — foregrounded but nothing arriving/authored — the due
    // interval STRETCHES, so an idle machine isn't blasting the network every 15s (the main heat
    // source). Any real activity resets it to the tight base cadence (see bump_activity), and pushes
    // still wake the app for immediacy either way. iOS FeedStore parity: sync base 20s, poll base 30s.
    fn start_mailbox_loop(self: &Arc<Self>) {
        self.sync_held_events(); // before anything can export
        self.start_self_sync_loop();
        let me = self.clone();
        crate::rt::spawn(async move {
            let mut beats: u64 = 0;
            loop {
                crate::rt::sleep(std::time::Duration::from_secs(10)).await;
                let now = now_ms();
                // Ask my account's other devices for the keys they hold: on the first heartbeat
                // and every five minutes (the call itself allows one a minute). A device linked
                // today reads other people's posts through this, not by waiting for each of them.
                beats += 1;
                if beats % 30 == 1 {
                    me.request_key_handoff();
                }
                // The history hand-off between my devices: a linked browser reads the pages it
                // is allowed (no request at all once it has them); a device that holds the
                // account key answers what my other devices asked for.
                if me.wants_history_handoff() {
                    me.history_pull().await;
                    me.media_keys_pull().await;
                } else if beats % 3 == 1 {
                    me.history_serve().await;
                    me.media_keys_serve().await;
                }
                // A video that finished uploading (by the backfill, or before a restart) releases its post.
                me.release_watchable_posts();
                // Scheduled posts are time-sensitive — check every heartbeat so they fire punctually
                // regardless of the adaptive back-off below (cheap: just compares due timestamps).
                me.fire_due_scheduled();
                // A relay that joined a circle since the last heartbeat serves nobody until we
                // introduce ourselves — now, not on the ~2-min backfill tick (`relayintro`).
                me.introduce_to_joined_relays().await;
                // Unforced: only a changed member set / a joined relay / a lost attempt's retry acts.
                me.enroll_circle_members_gated(None, false).await;
                // Relay announces that beat the circle's key: a key may have landed since (cheap no-op
                // when nothing is parked; drains are rate-limited — `relayparking`).
                me.retry_parked_relay_announces();

                // Poll bucket (base 30s): pull the circle mailbox so posts arrive even when peers
                // aren't both online, then converge this user's OWN devices over the same relays.
                let poll_due = {
                    let mut st = me.dyn_state.lock();
                    if now >= st.next_poll_due_ms {
                        st.next_poll_due_ms = now + Self::adaptive_interval(now, st.last_activity_ms, 30_000);
                        true
                    } else {
                        false
                    }
                };
                // Self-sync is NOT run from here any more — see `start_self_sync_loop`.
                if poll_due {
                    me.poll_mailbox().await;
                    // A pass opens a bounded number of envelopes. While more are waiting, come
                    // straight back (a short breath between passes keeps the app responsive)
                    // instead of every 30 s: catching up used to take the better part of an hour.
                    let mut passes = 0;
                    while me.mailbox_backlog.swap(false, std::sync::atomic::Ordering::SeqCst) && passes < MAILBOX_BACKLOG_PASSES {
                        passes += 1;
                        crate::rt::sleep(std::time::Duration::from_millis(150)).await;
                        me.poll_mailbox().await;
                    }
                    if passes == MAILBOX_BACKLOG_PASSES {
                        me.dyn_state.lock().next_poll_due_ms = now_ms(); // still more: next heartbeat
                    }
                }

                // Sync bucket (base 20s): the network fan-out that runs the radio hot, so it backs off
                // hardest when idle. Retry incomplete media (relay first, then peers), mesh-dial sibling
                // relays, re-emit our own relay id (frame 19 was a one-shot at relay start; no-op unless
                // we host), the ~2-min media backfill + daily mailbox refresh (own inner gates), and GC
                // relays inactive + unseen > 7 days.
                let sync_due = {
                    let mut st = me.dyn_state.lock();
                    if now >= st.next_sync_due_ms {
                        st.next_sync_due_ms = now + Self::adaptive_interval(now, st.last_activity_ms, 20_000);
                        true
                    } else {
                        false
                    }
                };
                if sync_due {
                    // Seedless LINKING device: keep re-sending frame-28 until the primary grants (the
                    // handshake is idempotent; the primary de-dups a pending request by device hex).
                    me.send_seedless_enroll_request();
                    me.request_missing_media();
                    me.mesh_sync().await;
                    me.reannounce_own_relay();
                    // Mirror our own media to the relays we know periodically (~every 2 min). The
                    // cross-device chunk path is unreliable; the relay is the durable convergence path.
                    // saturating_sub, not `-`. These are wall-clock millisecond stamps, and a
                    // u64 subtraction where the stored stamp is AHEAD of `now` underflows and
                    // panics in a debug build. It happens: the clock steps backwards (NTP
                    // correction, sleep/wake, a VM host resyncing), and the stamp written before
                    // the step is then in the future.
                    //
                    // That is not a hypothetical. This exact line aborted the desktop app:
                    //
                    //   thread 'tokio-rt-worker' panicked at engine.rs:1693: attempt to subtract with overflow
                    //   thread 'qa-driver'       panicked: PoisonError { .. }
                    //   thread 'main'            panicked: PoisonError { .. }
                    //   fatal runtime error: failed to initiate panic, aborting
                    //
                    // One arithmetic underflow poisoned `dyn_state`, and every later thread that
                    // touched it died on the poison — including the QA driver, whose death is what
                    // silently froze the dump file for the rest of a run. A stale timer is worth
                    // nothing; crashing over one is worth less.
                    let backfill_due = {
                        let mut st = me.dyn_state.lock();
                        if now.saturating_sub(st.last_media_backfill_ms) > 120_000 {
                            st.last_media_backfill_ms = now;
                            true
                        } else {
                            false
                        }
                    };
                    if backfill_due {
                        me.backfill_media_to_relays().await;
                        // Re-publish our signed device roster to every relay so a headless relay
                        // (which only knows account ids) keeps authorizing this account's device ids.
                        me.publish_device_roster().await;
                        // Same cadence: a relay that does not know a circle's members refuses them
                        // for everything, and only a member it already serves can teach it.
                        me.enroll_circle_members().await;
                    }
                    // Daily (first sync tick after launch, then every 24h of uptime): re-assert my event
                    // envelopes in every circle mailbox — upload what a relay never saw, TOUCH what it
                    // already holds so relay-side mailbox GC (30-day TTL) keeps live entries while legacy
                    // duplicates and stale-epoch copies age out.
                    let refresh_due = {
                        let mut st = me.dyn_state.lock();
                        if now.saturating_sub(st.last_event_refresh_ms) > 86_400_000 {
                            st.last_event_refresh_ms = now;
                            true
                        } else {
                            false
                        }
                    };
                    if refresh_due {
                        for c in me.social.circles() {
                            me.backfill_mailbox(&c.id).await;
                        }
                    }
                    me.purge_stale_relays().await; // GC relays inactive + unseen > 7 days (config else survives)
                    me.friend_invite_tick().await; // offline friend invites: drops/grants (no-op when idle)
                }
            }
        });
    }

    /// Hand each relay of a circle THAT circle's other relays, so replication is symmetric. Per
    /// circle, never the whole pool: a relay taught as a sibling may replicate that circle's
    /// mailbox, so the flat pool made a friend's relay adopted for ONE shared circle a mirror of
    /// every other circle we are in (and kept it mirroring one we were removed from). Best-effort
    /// and silent: an older relay has no such verb. Apple/Android parity (`SiblingTeachPlan`).
    async fn teach_sibling_relays(self: &Arc<Self>, pool: &[String], my_hex: &str) {
        let live: std::collections::BTreeSet<String> =
            pool.iter().filter(|h| h.len() == 64).map(|h| h.to_lowercase()).collect();
        if live.len() < 2 {
            return; // nothing to teach when we're the only relay
        }
        let circle_ids: Vec<String> = self.social.circles().into_iter().map(|c| c.id).collect();
        let plan = sibling_teach_plan(&circle_ids, |c| self.relays_for(c), &live, my_hex);
        for (target, lessons) in plan {
            let Some(client) = self.relay_client_for(&target).await else { continue };
            for (cid, siblings) in lessons {
                let _ = client.teach_relays(cid, siblings).await;
            }
        }
    }

    async fn mesh_sync(self: &Arc<Self>) {
        let Some(host) = self.relay_host.lock().clone() else { return };
        let my_hex = host.node_id_hex();
        let peers: std::collections::BTreeSet<String> = {
            let p = self.prefs.lock();
            p.relays.values().flatten().filter(|h| p.relay_is_active(h)).cloned().collect()
        };
        // Teach every relay in the pool about the others. We already pull from all of them; a
        // HEADLESS relay knew only the `--peer` hexes its operator typed, so it never pulled back
        // and anything uploaded while it was offline stayed missing there. Apple/Android parity.
        {
            let mut pool: Vec<String> = peers.iter().filter(|h| h.len() == 64).cloned().collect();
            if my_hex.len() == 64 && !pool.contains(&my_hex) {
                pool.push(my_hex.clone());
            }
            self.teach_sibling_relays(&pool, &my_hex).await;
        }
        for peer in peers {
            if peer == my_hex || !self.relay_available(&peer) {
                continue;
            }
            if host.sync_from(peer.clone()).await > 0 {
                self.mark_relay_ok(&peer);
                self.dyn_state.lock().relay_active = true;
                self.emit_changed();
            }
        }
    }

    // ---- scheduled messages -------------------------------------------------------------

    fn persist_scheduled(&self) {
        let snap = self.scheduled.lock().clone();
        let _ = snap.save(&self.paths.scheduled_file());
    }

    /// Queue a post or DM to be sent at `send_at_ms`. Returns the generated item id.
    pub fn schedule(
        self: &Arc<Self>,
        kind: crate::scheduled::SchedKind,
        circle_id: String,
        body: String,
        media: Vec<String>,
        music: Option<crate::scheduled::SchedTrack>,
        mute_video: bool,
        send_at_ms: u64,
    ) -> String {
        let n = self.sched_counter.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let id = format!("sch-{}-{n}", now_ms());
        let item = crate::scheduled::ScheduledItem {
            id: id.clone(),
            kind,
            circle_id,
            body,
            media,
            music,
            mute_video,
            send_at_ms,
            created_at_ms: now_ms(),
        };
        self.scheduled.lock().add(item);
        self.persist_scheduled();
        self.emit_changed();
        id
    }

    pub fn list_scheduled(&self) -> Vec<crate::scheduled::ScheduledItem> {
        self.scheduled.lock().items.clone()
    }

    pub fn cancel_scheduled(self: &Arc<Self>, id: &str) {
        let removed = self.scheduled.lock().remove(id);
        if removed {
            self.persist_scheduled();
            self.emit_changed();
        }
    }

    /// Send everything whose time has arrived, then persist the remaining queue.
    pub fn fire_due_scheduled(self: &Arc<Self>) {
        let mut due = self.scheduled.lock().take_due(now_ms());
        if due.is_empty() {
            return;
        }
        // A circle this device doesn't hold (its history is still coming back) can't take a post: the item
        // waits, unless the person deleted that circle.
        let here: HashSet<String> = self.social.circles().into_iter().map(|c| c.id).collect();
        let waiting: Vec<_> = {
            let prefs = self.prefs.lock();
            due.iter().filter(|it| !here.contains(&it.circle_id) && !prefs.is_circle_deleted(&it.circle_id)).cloned().collect()
        };
        due.retain(|it| here.contains(&it.circle_id));
        for it in waiting {
            self.scheduled.lock().add(it);
        }
        for it in due {
            let music = it.music.map(|m| TrackRefFfi {
                catalog_id: m.catalog_id,
                title: m.title,
                artist: m.artist,
                artwork_url: m.artwork_url,
                duration_ms: m.duration_ms,
            });
            match it.kind {
                // `None` retention: a scheduled item does not carry one — same as Apple, whose
                // ScheduledStore has no retention field either. Send-later and disappear-after are
                // independent features; combining them would need the schedule to store it.
                crate::scheduled::SchedKind::Post => {
                    self.post(it.circle_id, it.body, it.media, music, it.mute_video, None);
                }
                crate::scheduled::SchedKind::Dm => {
                    self.send_dm(it.circle_id, it.body, it.media, music, None);
                }
            }
        }
        self.persist_scheduled();
        self.emit_changed();
    }

    pub fn started(&self) -> bool {
        self.dyn_state.lock().started
    }

    pub fn host_on_launch(&self) -> bool {
        self.prefs.lock().host_on_launch
    }

    /// Composer reachability light for a circle: "synced" = a relay/bucket holds posts for offline
    /// members (this circle has a relay, or a global relay/bucket/self-host is configured); "local" =
    /// device-only, nothing will leave this machine until a transport is configured. (Desktop has no
    /// local proximity mesh, so there's no mesh-based "syncing" state.)
    pub fn sync_status(&self, circle_id: &str) -> String {
        let any_transport = {
            let prefs = self.prefs.lock();
            !prefs.active_relays_for(circle_id).is_empty()
                || prefs.s3.is_some()
                || prefs.host_on_launch
                || prefs.relays.values().flatten().any(|h| prefs.relay_is_active(h))
        };
        if any_transport {
            return "synced".into();
        }
        // No relay/bucket configured: online = best-effort direct iroh delivery done (green, no nag);
        // only genuinely offline is the device-only warning. (Previously pinned a relay-less node to a
        // permanent "device only" red.)
        if self.dyn_state.lock().internet_active { "synced".into() } else { "local".into() }
    }

    pub fn set_host_on_launch(self: &Arc<Self>, on: bool) {
        let changed = {
            let mut p = self.prefs.lock();
            let changed = p.host_on_launch != on;
            if changed {
                p.stamp_setting("host_on_launch"); // LWW so two desktops don't ping-pong this toggle
            }
            p.host_on_launch = on;
            let _ = p.save(&self.paths);
            changed
        };
        if changed {
            self.nudge_self_sync(); // synced setting — reach my other devices promptly
        }
    }

    pub fn video_sound_on(&self) -> bool {
        self.prefs.lock().video_sound_on
    }

    /// Device-local privacy prefs (notification lock-screen detail, super data saver, send original).
    pub fn privacy_prefs(&self) -> (String, bool, bool) {
        let p = self.prefs.lock();
        (
            p.notification_detail
                .clone()
                .unwrap_or_else(|| "full".into()),
            p.super_data_saver,
            p.send_original,
        )
    }

    /// The low-data level in force (`"normal"` / `"low"` / `"ultra"`).
    ///
    /// Desktop has no path monitor (see `commands::low_data_state`), so this is the user's choice,
    /// held in the same device-local prefs as the manual data saver. `super_data_saver` still forces
    /// at least the `low` profile, so the existing switch keeps working and the two cannot disagree.
    pub fn low_data_level(self: &Arc<Self>) -> String {
        let p = self.prefs.lock();
        let chosen = p.low_data_level.clone().unwrap_or_else(|| "normal".into());
        if chosen == "normal" && p.super_data_saver {
            "low".into()
        } else {
            chosen
        }
    }

    pub fn set_low_data_level(self: &Arc<Self>, level: &str) {
        let normalized = match level {
            "ultra" => "ultra",
            "low" => "low",
            _ => "normal",
        };
        let improved = {
            let mut p = self.prefs.lock();
            let sev = |l: &str| match l { "ultra" => 2, "low" => 1, _ => 0 };
            let was = sev(p.low_data_level.as_deref().unwrap_or("normal"));
            p.low_data_level = Some(normalized.into());
            let _ = p.save(&self.paths);
            sev(normalized) < was
        };
        // The link just got better — complete the media that was held back, now. Mirrors
        // `LowDataMonitor.recompute` on iOS and Android (docs/PREVIEW-TIER-DESIGN.md §4.3).
        // Taken AFTER the prefs lock is dropped: `request_missing_media` reads them.
        if improved {
            self.request_missing_media();
        }
    }

    pub fn set_privacy_prefs(
        self: &Arc<Self>,
        notification_detail: Option<String>,
        super_data_saver: Option<bool>,
        send_original: Option<bool>,
    ) {
        let mut p = self.prefs.lock();
        if let Some(d) = notification_detail {
            p.notification_detail = Some(match d.as_str() {
                "private" | "minimal" => d,
                _ => "full".into(),
            });
        }
        if let Some(v) = super_data_saver {
            p.super_data_saver = v;
        }
        if let Some(v) = send_original {
            p.send_original = v;
        }
        let _ = p.save(&self.paths);
    }

    pub fn set_video_sound(self: &Arc<Self>, on: bool) {
        let mut p = self.prefs.lock();
        p.video_sound_on = on;
        let _ = p.save(&self.paths);
    }

    // ---- Multi-device roster (iOS/Android parity; the signed-credential crypto is in the shared core) ----

    fn account_bundle(&self) -> Vec<u8> {
        match &self.seed {
            Some(seed) => haven_ffi::Account::from_seed(seed.to_vec()).map(|a| a.public_bundle()).unwrap_or_default(),
            // Seedless: the account PUBLIC bundle was granted + persisted; `my_bundle()` also returns it
            // (me_pub) once the engine booted linked, but the persisted copy is the source of truth.
            None => {
                let b = self.seedless.lock().account_bundle.clone();
                if b.len() >= 32 { b } else { self.social.my_bundle() }
            }
        }
    }

    /// Sign + push the current roster to the engine, then persist. A1: only a seed-holding primary
    /// signs a roster — a seedless device is never the authority and never reaches here.
    fn push_roster(self: &Arc<Self>) {
        let Some(seed) = self.seed else { return };
        let now = now_ms() / 1000;
        let signed = self.roster.lock().resign(&seed, now);
        if let Some((list, creds)) = signed {
            self.social.set_my_device_roster(list, creds);
        }
        // §1: a fresh resign rebuilds the roster from the device entries WITH the bare account leaf
        // authorized. If this account already migrated to device-only, re-apply the retirement on top
        // (higher-version, sticky) so a revoke/enroll re-sign can't flip us back to the shadow shape.
        if self.prefs.lock().account_leaf_retired {
            let _ = self.social.retire_account_leaf();
        }
        let _ = self.roster.lock().save(&self.paths);
    }

    /// Turn THIS device into the primary (master-key holder) that authorizes/revokes the others.
    pub fn enable_device_roster(self: &Arc<Self>) {
        let bundle = self.account_bundle();
        let hex = self.node_id_hex();
        self.roster.lock().enable(&bundle, &hex);
        self.push_roster();
        self.emit_changed();
    }

    /// Revoke a linked device — it can decrypt nothing posted afterward.
    pub fn revoke_device(self: &Arc<Self>, node_hex: String) {
        // A browser may be registered for Web Push under this account: the worker has to be told,
        // or the browser goes on being rung with the credential it kept.
        let was_web = self
            .roster
            .lock()
            .entries
            .get(&node_hex)
            .is_some_and(|e| haven_ffi::is_web_device_name(e.name.clone()));
        if !self.roster.lock().revoke(&node_hex) {
            return;
        }
        if was_web {
            let mut p = self.prefs.lock();
            if !p.web_push_revokes.iter().any(|d| d == &node_hex) {
                p.web_push_revokes.push(node_hex.clone());
                let _ = p.save(&self.paths);
            }
            drop(p);
            self.flush_web_push_revokes();
        }
        self.push_roster();
        // Tell the removed device, once, with the roster that no longer lists it. It is refused
        // by every relay from here on, so this direct send is the only way it finds out; without
        // it a removed browser sat on what it had for ever. Best effort: an offline device
        // learns nothing, and can read nothing either way.
        let roster_wire = self.social.my_device_roster_wire();
        if !roster_wire.is_empty() {
            self.send_frame(wire::DEVICE_ROSTER, &roster_wire, &node_hex);
        }
        // §6: rotate the account-state self-sync key so the revoked device can no longer read/LWW-write
        // our account state (gated exactly like retirement — a no-op while on the v0 seed-derived path).
        self.rotate_self_sync_on_revocation();
        self.emit_changed();
    }

    /// §6 — on a device revocation, rotate the self-sync channel key IF the fleet is fully device-
    /// capable (`self_sync_key_should_rotate`). Mints a fresh epoch key, persists it (0600), and
    /// distributes an account-signed epoch-grant to every STILL-authorized device over the self-sync
    /// mailbox. While the gate is unmet (mixed capability / retire OFF) this is a no-op and the channel
    /// stays byte-identical to 1.0.6 (v0 seed-derived seal/open). Primary-only (holds the seed).
    fn rotate_self_sync_on_revocation(self: &Arc<Self>) {
        let Some(seed) = self.seed else { return };
        // The gate mirrors the circle dual-seal retirement: retire switch ON (we set it every launch)
        // AND every own device seed-drop-capable — proxied by `account_leaf_retired()`, which latches
        // exactly when the fleet reaches the device-only shape.
        let fully_capable = self.social.account_leaf_retired();
        if !haven_ffi::multidevice::self_sync_key_should_rotate(true, fully_capable) {
            return;
        }
        let mut rot = crate::selfsyncrot::SelfSyncRotation::load(&self.paths);
        rot.rotate_to(haven_p2p::selfsync::mint_self_sync_key());
        let _ = rot.save(&self.paths);
        let epoch = rot.epoch;
        let Some(key) = rot.key32() else { return };
        // Seal the rotated key to every still-authorized device bundle and publish it over the self-
        // sync mailbox (the revoked device is simply not a grant recipient → keeps only the stale key).
        let survivors: Vec<Vec<u8>> = {
            let r = self.roster.lock();
            let me = r.device_node_hex();
            r.entries
                .iter()
                .filter(|(hex, e)| {
                    !e.is_primary // the bare account leaf isn't a self-sync recipient
                        && *hex != &me // this device already holds the key locally
                        && !r.revoked.iter().any(|x| x == *hex)
                })
                .map(|(_, e)| e.bundle.clone())
                .collect()
        };
        if survivors.is_empty() {
            return;
        }
        let account_hex = self.node_id_hex();
        let me = self.clone();
        crate::rt::spawn(async move {
            me.distribute_self_sync_grants(&seed, &account_hex, epoch, &key, survivors).await;
            // Re-publish our own slot under the rotated key straight away so authorized devices pick
            // up the new epoch without waiting a full poll cycle.
            me.poll_self_sync().await;
        });
    }

    /// §6 — seal the rotated `(epoch, key)` to each still-authorized device bundle and put each grant
    /// in the self-sync mailbox at `self/<account>/keygrant/<device>` (all configured relays / S3), so
    /// a seedless survivor opens it on its next pass and adopts the rotated key. Account-signed, so a
    /// device verifies provenance; sealed to its bundle, so only it can open its grant.
    async fn distribute_self_sync_grants(
        self: &Arc<Self>,
        seed: &[u8; 32],
        account_hex: &str,
        epoch: u64,
        key: &[u8; 32],
        survivors: Vec<Vec<u8>>,
    ) {
        use haven_p2p::selfsync::grant_slot_key;
        let transports = self.gather_self_sync_transports().await;
        if transports.is_empty() {
            return;
        }
        for bundle in survivors {
            let dev_hex = wire::node_hex(&bundle);
            if dev_hex.len() != 64 {
                continue;
            }
            let Ok(env) = haven_ffi::multidevice::seal_self_sync_key_epoch_grant(
                seed.to_vec(),
                bundle,
                epoch,
                key.to_vec(),
            ) else {
                continue;
            };
            // Canonical grant slot via core so it can never drift across platforms.
            let mailbox_key = format!("haven/{}", grant_slot_key(account_hex, &dev_hex));
            for t in &transports {
                let _ = self.self_sync_put(t, &mailbox_key, &env).await;
            }
        }
    }

    /// Step this device down from being the primary (e.g. the wrong device claimed the role).
    pub fn step_down_as_primary(self: &Arc<Self>) {
        {
            let mut r = self.roster.lock();
            r.step_down();
            let _ = r.save(&self.paths);
        }
        self.emit_changed();
    }

    /// Ask the primary (over iroh, to my own node id) to authorize this device with its own key.
    ///
    /// Legacy rail (frames 24/25), same-seed devices only. The request is bound to the account seed
    /// (a MAC under a key derived from it, with a timestamp), so only a device that already holds
    /// the account's seed can make one. The primary still acts on it only inside a link session the
    /// person opened ([`legacy_link_open`](Self::legacy_link_open)) and only after they confirm
    /// ([`legacy_link_approve`](Self::legacy_link_approve)).
    pub fn request_device_enrollment(self: &Arc<Self>) {
        let Some(seed) = self.seed else { return }; // a seedless device links through a ticket (28/29)
        let (bundle, name, hex) = {
            let r = self.roster.lock();
            (r.device_bundle(), crate::roster::DeviceRoster::device_name(), r.device_node_hex())
        };
        let now = now_ms() / 1000;
        self.legacy_link.lock().asked_at = now;
        let mac = legacy_link_mac(&seed, now, &bundle, name.as_bytes(), hex.as_bytes());
        let mut payload = Vec::new();
        wire::lp_append(&mut payload, &bundle);
        wire::lp_append(&mut payload, name.as_bytes());
        wire::lp_append(&mut payload, hex.as_bytes());
        wire::lp_append(&mut payload, &now.to_be_bytes());
        wire::lp_append(&mut payload, &mac);
        let me = self.node_id_hex();
        self.send_frame(wire::DEVICE_ENROLL, &payload, &me);
    }

    /// PRIMARY: the person opened "link a device" on this device. For [`LEGACY_LINK_TTL_SECS`] a
    /// seed-bound frame-24 request is queued (never acted on) for their confirmation.
    pub fn legacy_link_open(&self) -> bool {
        if self.seed.is_none() {
            return false;
        }
        let mut l = self.legacy_link.lock();
        l.open_until = now_ms() / 1000 + LEGACY_LINK_TTL_SECS;
        l.pending.clear();
        true
    }

    /// PRIMARY: the person closed the link session (or it is done).
    /// The person restored an older copy of this device's saved state on purpose (a backup): take the
    /// files on disk as the new baseline. The files a load refused as older than what this device last
    /// wrote are otherwise left alone for good. Takes effect on the next launch; returns true when at
    /// least one file was accepted.
    pub fn accept_restored_state(&self) -> bool {
        let mut any = false;
        for f in [self.paths.state_file(), self.paths.prefs_file()] {
            any |= crate::store::at_rest::accept_restored_state(&self.paths, &f);
        }
        any
    }

    pub fn legacy_link_close(&self) {
        let mut l = self.legacy_link.lock();
        l.open_until = 0;
        l.pending.clear();
    }

    /// PRIMARY: requests waiting for the person's confirmation, as (device hex, name).
    pub fn legacy_link_pending(&self) -> Vec<(String, String)> {
        let l = self.legacy_link.lock();
        if now_ms() / 1000 >= l.open_until {
            return Vec::new();
        }
        l.pending.iter().map(|p| (p.1.clone(), p.2.clone())).collect()
    }

    /// PRIMARY: the person confirmed this device. Issues its credential, adds it to the signed
    /// roster and sends the grant. Only works inside an open session, for a queued request.
    pub fn legacy_link_approve(self: &Arc<Self>, device_hex: String) -> bool {
        let Some(seed) = self.seed else { return false };
        let now = now_ms() / 1000;
        let (bundle, hex, name) = {
            let mut l = self.legacy_link.lock();
            if now >= l.open_until {
                return false;
            }
            let Some(i) = l.pending.iter().position(|p| p.1.eq_ignore_ascii_case(&device_hex)) else { return false };
            l.pending.remove(i)
        };
        let account_bundle = self.account_bundle();
        let account_hex = self.node_id_hex();
        let cred = {
            let mut rr = self.roster.lock();
            rr.enable(&account_bundle, &account_hex);
            rr.add_linked_device(&bundle, &hex, &name, &seed, now)
        };
        let Some(cred) = cred else { return false };
        self.push_roster();
        let mut grant = Vec::new();
        wire::lp_append(&mut grant, hex.as_bytes());
        wire::lp_append(&mut grant, &cred);
        let me = self.node_id_hex();
        self.send_frame(wire::DEVICE_GRANT, &grant, &me);
        self.emit_changed();
        true
    }

    /// I hold the master seed → a legacy (type 24) request arrived. NEVER authorizes by itself: the
    /// request must carry a fresh MAC under my own seed (a stranger cannot make one), and a link
    /// session must be open; it is then only queued for the person's confirmation.
    fn handle_enrollment_request(self: &Arc<Self>, payload: &[u8]) {
        let Some(seed) = self.seed else { return }; // A1: only a seed-holder authorizes
        let now = now_ms() / 1000;
        if now >= self.legacy_link.lock().open_until {
            return; // no link session open
        }
        let mut r = wire::Reader::new(payload);
        let Some(bundle) = r.lp() else { return };
        let Some(name_b) = r.lp() else { return };
        let Some(hex_b) = r.lp() else { return };
        let Some(ts_b) = r.lp() else { return };
        let Some(mac) = r.lp() else { return };
        let Ok(ts_arr) = <[u8; 8]>::try_from(ts_b.as_slice()) else { return };
        let ts = u64::from_be_bytes(ts_arr);
        if now.saturating_sub(ts) > LEGACY_LINK_TTL_SECS || ts > now + 60 {
            return; // stale or from the future
        }
        let want = legacy_link_mac(&seed, ts, &bundle, &name_b, &hex_b);
        if !haven_p2p::treekem::ct_eq(&want, &mac) {
            return; // not made by a holder of this account's seed
        }
        if name_b.len() > 128 {
            return;
        }
        let name = String::from_utf8_lossy(&name_b).into_owned();
        let hex = String::from_utf8_lossy(&hex_b).into_owned();
        let my_dev = self.roster.lock().device_node_hex();
        // The id must be the one the bundle names, so a request cannot name someone else's device.
        if hex.is_empty() || hex == my_dev || !wire::node_hex(&bundle).eq_ignore_ascii_case(&hex) {
            return;
        }
        {
            let mut l = self.legacy_link.lock();
            if !l.pending.iter().any(|p| p.1 == hex) && l.pending.len() < 8 {
                l.pending.push((bundle, hex, name));
            }
        }
        self.emit_changed();
    }

    /// I'm the requesting device → store the credential the primary issued for my key. Only while a
    /// request of mine is outstanding, and only a credential my account really signed for my key.
    fn handle_device_grant(self: &Arc<Self>, payload: &[u8]) {
        let mut r = wire::Reader::new(payload);
        let Some(hex_b) = r.lp() else { return };
        let hex = String::from_utf8_lossy(&hex_b).into_owned();
        let Some(cred) = r.lp() else { return };
        let now = now_ms() / 1000;
        {
            let l = self.legacy_link.lock();
            if l.asked_at == 0 || now.saturating_sub(l.asked_at) > LEGACY_LINK_TTL_SECS {
                return; // I did not ask
            }
        }
        let mut rr = self.roster.lock();
        if hex != rr.device_node_hex() {
            return; // not for me
        }
        match haven_ffi::multidevice::verify_device_credential(self.account_bundle(), cred.clone()) {
            Ok(dev) if dev.eq_ignore_ascii_case(&hex) => {}
            _ => return, // not signed by my account for my key
        }
        rr.credential = Some(cred);
        let _ = rr.save(&self.paths);
        drop(rr);
        self.legacy_link.lock().asked_at = 0;
    }

    /// (isEnabled, thisDeviceAuthorized, devices) for the Authorized-Devices UI.
    pub fn device_roster_dto(&self) -> (bool, bool, Vec<crate::roster::RosterDeviceDto>) {
        let r = self.roster.lock();
        (r.is_enabled(), r.is_authorized(), r.devices(&self.node_id_hex()))
    }

    // ---- seedless enrollment (seed-drop S4, plan §3/§4) --------------------------------------
    //
    // Frames 28 (SEEDLESS_ENROLL_REQ) / 29 (SEEDLESS_ENROLL_GRANT) mirror the legacy 24/25 rails but
    // carry self-authenticating bytes: the request is MAC'd under the one-time ticket secret (no seed
    // to already "be" the account), and the grant carries everything a seedless device needs
    // (credential + verbatim roster + sealed self-sync key). The whole request/grant body IS the core
    // `enroll_*_wire` — no extra desktop framing.

    /// PRIMARY: mint a `haven-enroll:` ticket for a new seedless device. Requires the account seed +
    /// an enabled roster (this device must actually be the primary authority). Returns the QR/copy text.
    pub fn mint_enroll_ticket(self: &Arc<Self>) -> Result<String> {
        self.mint_enroll_ticket_for(None)
    }

    /// [`mint_enroll_ticket`](Self::mint_enroll_ticket), optionally bound to the device a scanned
    /// `haven-pair:` code names.
    fn mint_enroll_ticket_for(self: &Arc<Self>, bound_to: Option<String>) -> Result<String> {
        let Some(_seed) = self.seed else {
            return Err(anyhow::anyhow!("this device holds no account seed — a seedless device can't authorize links"));
        };
        // Ensure this device is registered as the primary (idempotent) so its roster exists to grant.
        {
            let bundle = self.account_bundle();
            let hex = self.node_id_hex();
            self.roster.lock().enable(&bundle, &hex);
        }
        self.push_roster();
        let account_bundle = self.account_bundle();
        // The primary's DEVICE transport id — the directed dial target the new device sends frame-28 to.
        let primary_device = hex_to_bytes32(&self.social.my_device_node_hex())
            .ok_or_else(|| anyhow::anyhow!("no device transport id"))?;
        let relays = self.active_relay_hexes();
        let now = now_ms() / 1000;
        let ticket = haven_ffi::enroll::enroll_issue_ticket(account_bundle, primary_device, now, relays)
            .map_err(|e| anyhow::anyhow!("issue ticket: {e}"))?;
        // Remember the secret so a frame-28 request can be verified against it (single-use, 10-min TTL).
        let secret: [u8; 32] = ticket.secret.clone().try_into().map_err(|_| anyhow::anyhow!("bad secret"))?;
        {
            let mut t = self.enroll_tickets.lock();
            // Prune stale tickets. A used one is kept for its remaining life so its grant can be
            // repeated to the device it was approved for (`handle_seedless_enroll_request`).
            t.retain(|p| now.saturating_sub(p.issued_at) < 600);
            t.push(PendingEnrollTicket { secret, issued_at: now, consumed: false, bound_to, granted: None });
        }
        haven_ffi::enroll::enroll_ticket_encode(ticket).map_err(|e| anyhow::anyhow!("encode ticket: {e}"))
    }

    /// PRIMARY: the person scanned (or pasted) the `haven-pair:` code a NEW device is showing. Mint a
    /// ticket bound to that device and send it there, sealed under the code's secret, through the
    /// relay the code names. The new device then asks to join in the ordinary way, and the request
    /// still waits for the person's confirmation ([`approve_enroll`](Self::approve_enroll)).
    pub async fn link_scanned_device(self: &Arc<Self>, code_text: String) -> Result<()> {
        let code_text = code_text.trim().to_string();
        let code = haven_ffi::enroll::pair_code_parse(code_text.clone())
            .map_err(|_| anyhow::anyhow!("that is not a Haven device code"))?;
        let now = now_ms() / 1000;
        if haven_ffi::enroll::pair_code_is_expired(code_text.clone(), now, PAIR_CODE_TTL_SECS).unwrap_or(true) {
            return Err(anyhow::anyhow!("that code has expired — show a fresh one on the other device"));
        }
        let relay = code.relay.trim().to_string();
        if !(relay.starts_with("https://") || relay.starts_with("http://")) {
            return Err(anyhow::anyhow!("that code names no relay this device can use"));
        }
        let device_hex = bytes_to_hex(&code.device_id);
        if device_hex.eq_ignore_ascii_case(&self.social.my_device_node_hex()) {
            return Err(anyhow::anyhow!("that code is this device's own"));
        }
        let Some(node) = self.node.lock().clone() else {
            return Err(anyhow::anyhow!("this device is offline"));
        };
        let ticket = self.mint_enroll_ticket_for(Some(code_text.clone()))?;
        let offer = haven_ffi::enroll::pair_offer_build(code_text, ticket, now)
            .map_err(|e| anyhow::anyhow!("seal offer: {e}"))?;
        let frame = wire::frame(wire::PAIR_OFFER, &offer);
        // The other device is waiting on that relay right now; a dial can still lose a race with its
        // relay registration, so try a few times before telling the person it did not work.
        let mut last = String::new();
        for attempt in 0..4u32 {
            match node.send_to_node_via(device_hex.clone(), relay.clone(), frame.clone()).await {
                Ok(()) => return Ok(()),
                Err(e) => last = e.to_string(),
            }
            crate::rt::sleep(std::time::Duration::from_millis(700 * (attempt as u64 + 1))).await;
        }
        Err(anyhow::anyhow!("could not reach the other device — keep its page open and try again ({last})"))
    }

    /// Active relay node hexes (bootstrap relays carried in the ticket + grant, so the new device can
    /// reach the primary's self-sync slot). Excludes S3 pseudo-relays (not iroh-dialable by hex).
    fn active_relay_hexes(&self) -> Vec<String> {
        let prefs = self.prefs.lock();
        let mut out: Vec<String> = prefs
            .relays
            .values()
            .flatten()
            .filter(|h| prefs.relay_is_active(h) && !h.starts_with("s3:"))
            .cloned()
            .collect();
        out.sort();
        out.dedup();
        out
    }

    /// PRIMARY: a frame-28 request arrived. Verify its MAC + freshness against every live ticket; on
    /// success stash it as a pending request and surface a confirm sheet to the UI (only the user's
    /// explicit approval issues the grant). `sender_device` is the authenticated transport id.
    fn handle_seedless_enroll_request(self: &Arc<Self>, sender_device: Option<&str>, wire: &[u8]) {
        match self.answer_enroll_request(sender_device, wire) {
            EnrollAnswer::Nothing => {}
            EnrollAnswer::Queued { device_hex, name } => {
                if let Some(app) = self.app.lock().clone() {
                    let _ = app.emit("haven:enroll-request", serde_json::json!({ "deviceHex": device_hex, "name": name }));
                }
                self.emit_changed();
            }
            EnrollAnswer::GrantAgain { device_hex, grant } => {
                log::info!("enroll: the approved device asked again — its grant is sent again");
                self.send_frame(wire::SEEDLESS_ENROLL_GRANT, &grant, &device_hex);
                self.teach_my_devices_relay_interfaces();
            }
        }
    }

    /// Decide what a frame-28 request gets, and queue it if it is a new, valid one. Sends nothing.
    fn answer_enroll_request(self: &Arc<Self>, sender_device: Option<&str>, wire: &[u8]) -> EnrollAnswer {
        if self.seed.is_none() {
            return EnrollAnswer::Nothing; // only a seed-holding primary answers (a seedless device ignores 28)
        }
        let now = now_ms() / 1000;
        let tickets: Vec<([u8; 32], Option<String>, Option<(String, Vec<u8>)>)> = {
            let mut t = self.enroll_tickets.lock();
            t.retain(|p| now.saturating_sub(p.issued_at) < 600);
            t.iter().filter(|p| !p.consumed || p.granted.is_some()).map(|p| (p.secret, p.bound_to.clone(), p.granted.clone())).collect()
        };
        for (secret, bound_to, granted) in tickets {
            let Ok(req) = haven_ffi::enroll::enroll_verify_request(secret.to_vec(), wire.to_vec(), now, 600) else {
                continue;
            };
            // Already approved under this ticket: the device is asking again because the grant
            // never reached it. Send the same grant to the same device; anyone else asking under
            // a used ticket gets nothing, exactly as before.
            if let Some((approved, grant)) = granted {
                let asking = wire::node_hex(&req.device_bundle);
                if asking.len() == 64 && asking.eq_ignore_ascii_case(&approved) {
                    return EnrollAnswer::GrantAgain { device_hex: approved, grant };
                }
                return EnrollAnswer::Nothing;
            }
            let scanned = bound_to.is_some();
            // A ticket minted for a scanned code enrolls the device that code names and no other.
            if let Some(code) = bound_to {
                if !haven_ffi::enroll::pair_code_matches(code, req.device_bundle.clone()).unwrap_or(false) {
                    log::warn!("enroll: a request under a scan-bound ticket came from a different device — refused");
                    continue;
                }
            }
            // Derive the requester's transport hex from its bundle (fallback: the authenticated sender).
            let device_hex = wire::node_hex(&req.device_bundle);
            let device_hex = if device_hex.len() == 64 {
                device_hex
            } else {
                sender_device.unwrap_or_default().to_lowercase()
            };
            {
                let mut reqs = self.enroll_requests.lock();
                if reqs.iter().any(|r| r.device_hex == device_hex) {
                    return EnrollAnswer::Nothing; // already pending confirm — ignore the resend
                }
                reqs.push(PendingEnrollRequest {
                    device_bundle: req.device_bundle.clone(),
                    device_hex: device_hex.clone(),
                    name: req.name.clone(),
                    secret,
                    scanned,
                });
            }
            return EnrollAnswer::Queued { device_hex, name: req.name }; // matched one ticket; done
        }
        EnrollAnswer::Nothing
    }

    /// PRIMARY-side UI query: the seedless-enroll requests awaiting the user's confirm.
    pub fn enroll_pending(&self) -> Vec<(String, String)> {
        self.enroll_requests.lock().iter().map(|r| (r.device_hex.clone(), r.name.clone())).collect()
    }

    /// PRIMARY: the user CONFIRMED a pending seedless-enroll request → issue the credential, union the
    /// device into the roster, seal the self-sync-key grant, send frame-29 to the requester, and push
    /// full state (self-sync slot) so the new device can prime its base.
    pub fn approve_enroll(self: &Arc<Self>, device_hex: String) -> Result<()> {
        let Some(seed) = self.seed else {
            return Err(anyhow::anyhow!("no account seed"));
        };
        let req = {
            let mut reqs = self.enroll_requests.lock();
            let idx = reqs.iter().position(|r| r.device_hex.eq_ignore_ascii_case(&device_hex));
            match idx {
                Some(i) => reqs.remove(i),
                None => return Err(anyhow::anyhow!("no such pending enrollment")),
            }
        };
        let now = now_ms() / 1000;
        // The name is what the ACCOUNT signs into the device's credential, and a web device's
        // carries the web mark there (per-circle consent, `haven_p2p::webpolicy`). A browser marks
        // its own name; a device that linked by SHOWING a code is marked here regardless of what it
        // called itself, so a page cannot talk its way out of being one on that path.
        let mut req = req;
        if req.scanned {
            req.name = haven_ffi::web_device_name(req.name.clone());
        }
        // 1. Union the device into my signed roster (the existing register/resign path).
        {
            let bundle = self.account_bundle();
            let hex = self.node_id_hex();
            let mut rr = self.roster.lock();
            rr.enable(&bundle, &hex);
            let _ = rr.add_linked_device(&req.device_bundle, &req.device_hex, &req.name, &seed, now);
        }
        self.push_roster();
        // 2. The primary-signed roster WIRE, verbatim (incl. capability trailer) — rides the grant (A3).
        let roster_wire = self.social.my_device_roster_wire();
        let relays = self.active_relay_hexes();
        // 3. Assemble frame-29: credential + verbatim roster + sealed self-sync grant, all MAC'd.
        let grant = haven_ffi::enroll::enroll_assemble_grant(
            seed.to_vec(),
            req.secret.to_vec(),
            req.device_bundle.clone(),
            req.name.clone(),
            now,
            roster_wire,
            relays,
        )
        .map_err(|e| anyhow::anyhow!("assemble grant: {e}"))?;
        // 4. Send the grant directed to the requesting device (both rails: directed + roster-expanded).
        self.send_frame(wire::SEEDLESS_ENROLL_GRANT, &grant, &req.device_hex);
        // 5. Consume the ticket (single-use).
        {
            let mut t = self.enroll_tickets.lock();
            for p in t.iter_mut() {
                if haven_p2p::treekem::ct_eq(&p.secret, &req.secret) {
                    p.consumed = true;
                    p.granted = Some((req.device_hex.clone(), grant.clone()));
                }
            }
        }
        // 5b. Tell the new device how to reach our relays (URLs + token). A browser device cannot
        //     learn that any other way before it holds circle keys — see `wire::RELAY_INTERFACE`.
        self.teach_my_devices_relay_interfaces();
        // …and the content keys this device holds, so the new device reads what other people
        // posted without waiting for each of them to come online and re-seal for it. It also
        // asks for them itself once it is up (`request_key_handoff`), in case this is too early.
        self.send_key_handoff_to(&req.device_hex);
        // 6. Push full state so the new device can prime its self-sync base from my pushed slot.
        let me = self.clone();
        crate::rt::spawn(async move {
            me.poll_self_sync().await;
        });
        self.emit_changed();
        Ok(())
    }

    /// PRIMARY: the user DISMISSED a pending seedless-enroll request.
    pub fn reject_enroll(self: &Arc<Self>, device_hex: String) {
        self.enroll_requests.lock().retain(|r| !r.device_hex.eq_ignore_ascii_case(&device_hex));
        self.emit_changed();
    }

    /// NEW DEVICE: (re)send the frame-28 request to the primary, using the pending ticket. Broadcast on
    /// both rails — directed iroh to the primary's device id AND the account id (roster-expanded) — so
    /// whichever path resolves reaches the primary. No-op once linked or without a pending ticket.
    fn send_seedless_enroll_request(self: &Arc<Self>) {
        let ticket = {
            let s = self.seedless.lock();
            if s.linked {
                return;
            }
            s.pending_ticket.clone()
        };
        let Some(ticket) = ticket else { return };
        let device_bundle = self.roster.lock().device_bundle();
        let name = crate::roster::DeviceRoster::device_name();
        let now = now_ms() / 1000;
        let Ok(req) = haven_ffi::enroll::enroll_build_request(ticket.secret.clone(), device_bundle, name, now) else {
            return;
        };
        let primary_device = bytes_to_hex(&ticket.primary_device);
        if primary_device.len() == 64 {
            self.send_frame(wire::SEEDLESS_ENROLL_REQ, &req, &primary_device);
        }
        // Also address the account id (the send-frame layer expands it to authorized device ids).
        let account_hex = bytes_to_hex(&ticket.account_id);
        if account_hex.len() == 64 && account_hex != primary_device {
            self.send_frame(wire::SEEDLESS_ENROLL_REQ, &req, &account_hex);
        }
    }

    /// NEW DEVICE: a frame-29 grant arrived. Open it against the pending ticket (all-positive: MAC,
    /// account tamper, credential-names-me, roster authorizes me, self-sync grant opens). On success:
    /// persist EVERYTHING, initialize the self-sync base from the primary's pushed slot BEFORE any
    /// local diff (the absence-as-deletion guard), then signal the frontend to relaunch into seedless
    /// mode. A partial/failed grant is a no-op — the device stays linking (idempotent, re-scannable).
    async fn handle_seedless_enroll_grant(self: &Arc<Self>, wire: &[u8]) {
        // Only a linking device accepts a grant, and only once.
        let (ticket, device_seed) = {
            let s = self.seedless.lock();
            if s.linked {
                return;
            }
            let Some(t) = s.pending_ticket.clone() else { return };
            (t, self.roster.lock().device_seed.clone())
        };
        let ticket_ffi = haven_ffi::enroll::EnrollTicketFfi {
            account_id: ticket.account_id.clone(),
            verification: ticket.verification.clone(),
            secret: ticket.secret.clone(),
            primary_device: ticket.primary_device.clone(),
            issued_at: ticket.issued_at,
            relays: ticket.relays.clone(),
        };
        let grant = match haven_ffi::enroll::enroll_open_grant(device_seed, ticket_ffi, wire.to_vec()) {
            Ok(g) => g,
            Err(e) => {
                log::warn!("seedless enroll grant rejected: {e}");
                return; // stay in linking mode — re-scannable
            }
        };
        // Persist the granted credential (roster credential store).
        {
            let mut rr = self.roster.lock();
            rr.credential = Some(grant.credential.clone());
            let _ = rr.save(&self.paths);
        }
        // Persist the seedless identity state (0600). This is the ONLY writer of these secrets.
        {
            let mut s = self.seedless.lock();
            s.enabled = true;
            s.linked = true;
            s.account_bundle = grant.account_bundle.clone();
            s.self_sync_key = grant.self_sync_key.clone();
            s.roster_wire = grant.roster_wire.clone();
            // Union the ticket's relays with the grant's so we can reach the primary's slot.
            let mut relays = ticket.relays.clone();
            for r in &grant.relays {
                if !relays.contains(r) {
                    relays.push(r.clone());
                }
            }
            s.relays = relays.clone();
            s.pending_ticket = None;
            let _ = s.save(&self.paths);
        }
        // Adopt the grant's relays into prefs so the self-sync transport can reach the primary's slot.
        self.adopt_bootstrap_relays(&grant.relays).await;
        // Install the verbatim roster so we rebroadcast it (A3) — even before the relaunch.
        if !grant.roster_wire.is_empty() {
            let _ = self.social.ingest_roster_wire(grant.roster_wire.clone());
        }
        // *** Absence-as-deletion guard *** — initialize the self-sync base from the primary's pushed
        // slot BEFORE any local diff/push runs, so a freshly-empty engine never tombstones the account's
        // circles/contacts (plan §7). Uses the granted key (equals the account self-sync key).
        if let Some(key) = grant.self_sync_key.clone().try_into().ok() {
            self.prime_self_sync_base(key).await;
        }
        log::info!("seedless enrollment complete — device credentialed under account {}", &wire::node_hex(&grant.account_bundle));
        if let Some(app) = self.app.lock().clone() {
            let _ = app.emit("haven:enrolled", ());
        }
        self.emit_changed();
    }

    /// Adopt bootstrap relay node hexes into prefs (best-effort) so a freshly-enrolled seedless device
    /// has a self-sync transport before its first pass. Idempotent.
    async fn adopt_bootstrap_relays(self: &Arc<Self>, relays: &[String]) {
        for hex in relays {
            if hex.len() != 64 || hex.starts_with("s3:") {
                continue;
            }
            let _ = self.adopt_relay(hex.clone()).await;
        }
    }

    /// The inviter's relays from a friend-invite ticket: they belong to the circle the friendship lives
    /// in (the default circle), NOT to every circle I have. `adopt_relay` associates a relay with ALL
    /// circles, enrolls them on it and backfills their history — a friend invite put every PRIVATE circle
    /// on the inviter's relay. Same scope as iOS `adoptFriendInviteRelays` / Android's grant path.
    async fn adopt_friend_invite_relays(self: &Arc<Self>, relays: &[String]) {
        let mut added = false;
        {
            let mut p = self.prefs.lock();
            for hex in relays {
                let hex = hex.trim().to_lowercase();
                if hex.len() != 64 || hex.starts_with("s3:") || p.relay_forgotten_at_ms(&hex) > 0 {
                    continue;
                }
                p.ensure_relay_entry(&hex, None, false, true);
                let list = p.relays.entry(DEFAULT_CIRCLE.to_string()).or_default();
                if !list.contains(&hex) {
                    list.push(hex);
                    added = true;
                }
            }
            if added {
                let _ = p.save(&self.paths);
            }
        }
        if added {
            self.refresh_haven_fabric();
            self.nudge_self_sync();
            self.backfill_mailbox(DEFAULT_CIRCLE).await;
            self.poll_mailbox().await;
        }
    }

    /// Pull the account's self-sync slots (opened with `self_key`), merge them, apply locally, and
    /// WRITE the converged state as the self-sync base — all BEFORE any local diff. This is the ordered
    /// grant-acceptance step that stops a just-enrolled empty device from tombstoning the account.
    async fn prime_self_sync_base(self: &Arc<Self>, self_key: [u8; 32]) {
        use haven_p2p::selfsync::{slot_prefix, AccountState};
        let account_hex = wire::node_hex(&self.account_bundle());
        if account_hex.len() != 64 {
            return;
        }
        let transports = self.gather_self_sync_transports().await;
        if transports.is_empty() {
            return; // no relay/bucket yet — the loop will prime on the first pass with the base guard
        }
        let mut base = AccountState::default();
        let prefix = format!("haven/{}", slot_prefix(&account_hex));
        let mut got_any = false;
        for t in &transports {
            for key in self.self_sync_list(t, &prefix).await {
                let Some(blob) = self.self_sync_fetch(t, &key).await else { continue };
                if let Ok(peer) = AccountState::open(&self_key, &blob) {
                    base.merge(&peer);
                    got_any = true;
                }
            }
        }
        if !got_any {
            return; // nothing pushed yet; the loop's empty-base guard keeps the first pass additive
        }
        // Apply the primary's converged state locally (circles/contacts/settings) + persist as the base.
        let entries: Vec<(String, Vec<u8>)> =
            base.entries().map(|(k, v)| (k.to_string(), v.to_vec())).collect();
        // Rosters outside the prefs lock (see poll_self_sync for why).
        crate::selfsync::ingest_synced_rosters(&entries, &self.social);
        {
            let mut prefs = self.prefs.lock();
            if crate::selfsync::apply_local(&entries, &mut prefs, &self.social) {
                let _ = prefs.save(&self.paths);
            }
        }
        self.persist();
        let _ = crate::fs::write(self.paths.selfsync_state_file(), base.to_bytes());
        log::info!("seedless self-sync base primed from primary slot ({} keys)", entries.len());
    }

    // ---- circles ------------------------------------------------------------------------

    pub fn feed_circles(&self) -> Vec<haven_ffi::CircleInfoFfi> {
        let p = self.prefs.lock();
        self.social
            .circles()
            .into_iter()
            // Belt-and-suspenders: never surface a tombstone-deleted circle (a sync race can
            // re-materialize one before its `circle-deleted:` record applies).
            .filter(|c| !c.id.starts_with("dm:") && !p.is_circle_deleted(&c.id))
            .collect()
    }

    /// Collapse any SUPERSEDED legacy circle (one carried onto a creator-bound successor via
    /// upgrade/follow) into a single row, and heal duplicates that already exist. Converts the engine's
    /// per-device `superseded_circle_ids()` signal into the SAME synced, LWW deletion tombstone used for
    /// deleting a circle — so self-sync honors it on every device and can never resurrect the legacy row.
    /// Mirrors iOS FeedStore.refreshCircles. Runs on every self-sync pass (and once at startup).
    pub fn reconcile_superseded_circles(self: &Arc<Self>) {
        let superseded = self.social.superseded_circle_ids();
        if superseded.is_empty() {
            return;
        }
        let mut changed = false;
        for legacy in superseded {
            let already = self.prefs.lock().is_circle_deleted(&legacy);
            if already {
                continue;
            }
            {
                let mut p = self.prefs.lock();
                p.mark_circle_deleted(&legacy); // LWW tombstone → syncs to all my devices
                let _ = p.save(&self.paths);
            }
            self.social.leave_circle(legacy.clone()); // drop the duplicate row from the engine
            changed = true;
        }
        if changed {
            self.persist();
            self.emit_changed();
        }
    }

    pub fn create_circle(self: &Arc<Self>, name: String) -> String {
        // Mint a creator-BOUND id: it commits to this account, so every member establishes the circle's
        // creator from the id itself rather than from a claim on the wire. This also pins + announces
        // the creator (the propagating self-grant), so no separate set_circle_creator is needed here.
        let id = self.social.create_circle_owned(name);
        // §2: remember it (device-local) so the pin is re-applied every launch.
        {
            let mut p = self.prefs.lock();
            if !p.created_circles.iter().any(|c| c == &id) {
                p.created_circles.push(id.clone());
            }
            // A freshly-created circle is NOT deleted (LWW) — lift any stale deletion for a reused id.
            p.mark_circle_recreated(&id);
            let _ = p.save(&self.paths);
        }
        self.persist();
        self.nudge_self_sync(); // the new circle rides a prompt pass to my other devices
        self.emit_changed();
        id
    }

    /// Upgrade offers on `circle_id` I haven't followed — "so-and-so says this circle's replacement is
    /// theirs". Each is verified as genuinely from its signer, but NOT as proof they made the circle:
    /// legacy circles never recorded an owner, so nothing can establish that. The user decides, and
    /// every competing offer is returned — the pick is never made here.
    pub fn pending_circle_upgrades(&self, circle_id: String) -> Vec<CircleUpgradeOffer> {
        self.social.pending_circle_upgrades(circle_id)
    }

    /// Can I offer to carry this circle onto an owned one? Only a shared circle I made — the
    /// created-here set is device-local (prefs), so the UI can't answer this on its own. `default` is
    /// your own personal circle and `dm:` threads are two-party (both sides derive the same id, and
    /// there's nobody to remove), so neither has anything to gain here.
    pub fn can_offer_circle_upgrade(&self, circle_id: String) -> bool {
        if circle_id.starts_with(OWNED_CIRCLE_PREFIX) || circle_id == "default" || circle_id.starts_with("dm:") {
            return false;
        }
        // Empty admins = the core's authoritative "no verified owner yet" signal. No device records
        // who made a pre-1.0.7 circle, so the offer is shown to ANY member (the follow side names each
        // claimant); the core still refuses to author one on a circle that already names its creator.
        // (Previously this required a per-device created-circles record that legacy circles never had,
        // so the offer never appeared at all.)
        if !self.circle_admins(&circle_id).is_empty() {
            return false;
        }
        !self.social.pending_circle_upgrades(circle_id).iter().any(|o| o.mine)
    }

    /// Offer to carry a circle I made onto its replacement: mints the replacement, carries the members
    /// over, and puts the signed offer on the old circle's lane. Returns the replacement's id.
    pub fn upgrade_circle(self: &Arc<Self>, circle_id: String) -> Option<String> {
        let id = self.social.upgrade_circle(circle_id)?;
        // §2: remember it (device-local) so the pin is re-applied every launch, like any circle I made.
        {
            let mut p = self.prefs.lock();
            if !p.created_circles.iter().any(|c| c == &id) {
                p.created_circles.push(id.clone());
                let _ = p.save(&self.paths);
            }
        }
        self.persist();
        self.nudge_self_sync(); // replacement circle + legacy tombstone ride a prompt pass
        self.emit_changed();
        Some(id)
    }

    /// Follow someone's offer: stand up the replacement and pin them as its verified owner. Only ever
    /// reached from an explicit click — the banner has already named who is claiming the circle,
    /// because nothing can prove the claim and whoever is followed can remove people.
    pub fn accept_circle_upgrade(self: &Arc<Self>, circle_id: String, new_circle_id: String) -> bool {
        let ok = self.social.accept_circle_upgrade(circle_id, new_circle_id);
        if ok {
            self.persist();
            self.nudge_self_sync();
            self.emit_changed();
        }
        ok
    }

    pub fn rename_circle(self: &Arc<Self>, id: String, name: String) {
        self.social.rename_circle(id, name);
        self.persist();
        self.nudge_self_sync();
        self.emit_changed();
    }

    /// §2 — delegate circle admin to a member (creator/admin only, requires my account key). The grant
    /// is account-signed + versioned and propagates on the control lane; it's what lets that member
    /// author an MLS Remove. Returns false if I'm not authorized to delegate. Re-pins the creator first
    /// so the authority root is established even if this is the first authority action this launch.
    pub fn grant_circle_admin(self: &Arc<Self>, circle_id: String, admin_hex: String) -> bool {
        let created = self.prefs.lock().created_circles.iter().any(|c| c == &circle_id);
        if created {
            self.social.set_circle_creator(circle_id.clone(), self.node_id_hex());
        }
        let ok = self.social.grant_circle_admin(circle_id, admin_hex);
        if ok {
            self.persist();
            self.emit_changed();
        }
        ok
    }

    /// State this account's position on web devices (browsers) in a circle. Only a device holding
    /// the account seed can; the engine re-keys the circle if its answer changes, and the position
    /// rides the circle's lane to the other members. Re-pins the creator first, like the admin
    /// grant, so an owner's word counts the first time it is given this launch.
    pub fn set_circle_web_access(self: &Arc<Self>, circle_id: String, allow: bool) -> bool {
        let created = self.prefs.lock().created_circles.iter().any(|c| c == &circle_id);
        if created {
            self.social.set_circle_creator(circle_id.clone(), self.node_id_hex());
        }
        let ok = self.social.set_circle_web_access(circle_id.clone(), allow);
        if ok {
            self.persist();
            self.emit_changed();
            // Publish it NOW rather than with the next scheduled sync: the position, and the key
            // commit that follows a change of answer, go to the circle's mailbox so every member
            // (and a browser waiting to be let in) picks them up on their next poll. Left to the
            // schedule, "allowed" could take minutes to mean anything.
            let me = self.clone();
            crate::rt::spawn(async move {
                me.backfill_mailbox(&circle_id).await;
            });
        }
        ok
    }

    /// Where a circle stands on web devices.
    pub fn circle_web_access(&self, circle_id: &str) -> haven_ffi::CircleWebAccessFfi {
        self.social.circle_web_access(circle_id.to_string())
    }

    /// The current admin accounts (hex) of a circle — the creator + creator-delegated admins.
    pub fn circle_admins(&self, circle_id: &str) -> Vec<String> {
        self.social.circle_admins(circle_id.to_string())
    }

    pub fn leave_circle(self: &Arc<Self>, id: String) {
        if id == DEFAULT_CIRCLE {
            return;
        }
        {
            // LWW deletion tombstone so a sibling's `circle:` record can't re-create it every sync.
            // Mirrors iOS CircleDeletionStore.markDeleted on delete.
            let mut p = self.prefs.lock();
            p.mark_circle_deleted(&id);
            let _ = p.save(&self.paths);
        }
        self.social.leave_circle(id);
        self.persist();
        self.nudge_self_sync(); // the deletion tombstone rides a prompt pass (delete here = delete everywhere)
        self.emit_changed();
    }

    /// Add an existing contact to a circle + greet them there so it forms on their side.
    pub fn add_to_circle(self: &Arc<Self>, circle_id: String, contact_id_hex: String) {
        self.clear_circle_removal(&circle_id, &contact_id_hex); // deliberate re-add un-bans them
        let _ = self.social.add_existing_to_circle(circle_id.clone(), contact_id_hex.clone());
        self.persist();
        self.nudge_self_sync();
        self.emit_changed();
        self.send_hello(&circle_id, &contact_id_hex);
    }

    /// Remove a member from a circle (without blocking). Records the severance so it propagates to our
    /// own devices as an INTENTIONAL removal and survives the additive re-sync (apply_local won't re-add
    /// anyone in `circle_removals`), then re-keys the relay mailbox to the remaining members so the
    /// removed person can't pull future media.
    pub fn remove_from_circle(self: &Arc<Self>, circle_id: String, contact_id_hex: String) {
        {
            let mut p = self.prefs.lock();
            // LWW severance: stamp the removal NOW so it beats any stale sibling re-add (and a later
            // deliberate re-add beats this). Mirrors iOS ConnectionsStore.removeFromCircle.
            let entry = format!("{circle_id}|{}", contact_id_hex.to_lowercase());
            p.mark_circle_member_removed(&entry);
            let _ = p.save(&self.paths);
        }
        self.social.remove_from_circle(circle_id.clone(), contact_id_hex);
        self.persist();
        self.nudge_self_sync(); // the severance rides a prompt pass so no sibling re-adds them meanwhile
        self.authorize_membership();
        // …and every OTHER relay serving the circle loses them too. A relay only ever ADDED members,
        // so a removed friend kept listing and fetching this circle's mailbox on every relay they
        // had been enrolled on (e2e `multirelay`). Only the creator may shrink the set (the relay
        // checks), so this is for owned circles only. iOS/Android parity.
        if circle_id.starts_with(OWNED_CIRCLE_PREFIX) {
            self.replace_circle_members_on_relays(circle_id);
        }
        self.emit_changed();
    }

    /// Tell each relay serving `circle_id` its WHOLE member set (`!replace` ENROLL), so members that
    /// dropped out are revoked there. iOS `enrollMembers(replace: true)` / Android
    /// `replaceCircleMembersOnRelays` parity.
    fn replace_circle_members_on_relays(self: &Arc<Self>, circle_id: String) {
        let relays: Vec<String> = self
            .relays_for(&circle_id)
            .into_iter()
            .filter(|h| !h.starts_with("s3:") && h.len() == 64)
            .collect();
        if relays.is_empty() {
            return;
        }
        let accounts = self.social.contact_node_ids(circle_id.clone());
        let devices: Vec<String> =
            accounts.iter().flat_map(|a| self.social.device_node_ids_for(a.clone())).collect();
        let list = replace_member_set(&self.social.my_node_hex(), &self.node_id_hex(), &accounts, &devices);
        let me = self.clone();
        crate::rt::spawn(async move {
            for hex in relays {
                let Some(client) = me.relay_client_for(&hex).await else { continue };
                if client.enroll_members_replace(circle_id.clone(), list.clone()).await {
                    log::info!(
                        "replaced {} members of {} at {}",
                        list.len(),
                        circle_id,
                        &hex[..8.min(hex.len())]
                    );
                }
            }
        });
    }

    /// Was this member explicitly removed from this circle? (Blocks their unsolicited handshake rejoin.)
    /// LWW: removed iff the removal is newer than any re-add.
    fn is_removed_from_circle(&self, circle_id: &str, id_hex: &str) -> bool {
        let entry = format!("{circle_id}|{}", id_hex.to_lowercase());
        self.prefs.lock().is_circle_member_removed(&entry)
    }

    /// Re-allow a member into a circle — ONLY on a deliberate re-add (approve / add / invite connect).
    /// Stamps the re-add NOW (LWW), so the clear propagates via self-sync as an explicit newer write
    /// instead of silently losing to a stale removal record.
    fn clear_circle_removal(&self, circle_id: &str, id_hex: &str) {
        let entry = format!("{circle_id}|{}", id_hex.to_lowercase());
        {
            let mut p = self.prefs.lock();
            p.mark_circle_member_readded(&entry);
            let _ = p.save(&self.paths);
        }
        // Lift the ENGINE tombstone too — the add paths now REFUSE a tombstoned member, so a deliberate
        // re-add must clear it in the engine or the member could never be added back.
        self.social.clear_circle_removal(circle_id.to_string(), id_hex.to_lowercase());
    }

    // ---- feed / authoring ---------------------------------------------------------------

    pub fn feed(&self, circle_id: &str) -> Vec<FeedItemFfi> {
        let retention = self.prefs.lock().retention_secs;
        self.social.feed(circle_id.to_string(), now_ms(), retention)
    }

    // ---- media GC (purge-linked deletion + orphan sweep) ---------------------------------
    // `feed()` only HIDES expired posts; `purge_expired` really drops the events and returns their
    // media refs so the blobs finally leave disk too. Deletion is gated on an in-use check — the
    // same photo may ride another live post (any circle, DMs included), a comment, or a scheduled
    // send, and those keep their bytes.

    /// Really delete expired content for a circle and GC the blobs the purge orphaned. Called from
    /// the feed/messages commands — throttled to once per circle per app session so a refreshing
    /// frontend never re-runs engine purges. Runs off the command thread.
    pub fn maybe_purge_expired_media(self: &Arc<Self>, circle_id: &str) {
        if !self.media_purged.lock().insert(circle_id.to_string()) {
            return;
        }
        let me = self.clone();
        let cid = circle_id.to_string();
        crate::rt::spawn_blocking(move || {
            // Same retention the display paths pass to `feed`: the global pref for circles, none
            // for DM threads (`messages` renders without a viewer window).
            let retention = if cid.starts_with("dm:") {
                None
            } else {
                me.prefs.lock().retention_secs
            };
            let purged = me.social.purge_expired(cid.clone(), retention, now_ms());
            if purged.is_empty() {
                return;
            }
            // Persist FIRST: once the blobs are gone, the purged events must not resurrect from a
            // stale state file and re-request their (now deleted) media forever.
            me.persist();
            // Built AFTER the purge, so this circle's dropped events no longer count as users.
            // Device-pinned blobs (#2) are already unioned into `media_in_use_names`, so "keep on this
            // device" survives a purge that orphaned them.
            let in_use = me.media_in_use_names();
            let mut freed = 0u64;
            for r in &purged {
                if LocalMedia::is_synthetic(r) {
                    continue;
                }
                if !in_use.contains(&LocalMedia::storage_name(r)) {
                    freed += me.media.delete(r);
                }
            }
            if freed > 0 {
                log::info!("media GC purge {cid}: freed {freed}B");
            }
        });
    }

    /// The on-disk name of every media ref a live event still references — every circle's feed
    /// (retention None: expired-but-unpurged events keep their bytes until purged), every comment,
    /// and every scheduled send. Blocking (`feed` re-opens every envelope) — never call on the UI
    /// path directly.
    fn media_in_use_names(&self) -> std::collections::HashSet<String> {
        let mut names = std::collections::HashSet::new();
        fn add(names: &mut std::collections::HashSet<String>, r: &str) {
            if !LocalMedia::is_synthetic(r) {
                names.insert(LocalMedia::storage_name(r));
            }
        }
        for c in self.social.circles() {
            for item in self.social.feed(c.id, now_ms(), None) {
                for r in &item.media {
                    add(&mut names, r);
                }
                for cm in &item.comments {
                    for r in &cm.media {
                        add(&mut names, r);
                    }
                }
            }
        }
        for s in &self.scheduled.lock().items {
            for r in &s.media {
                add(&mut names, r);
            }
        }
        for r in self.social.emoji_media_refs() {
            add(&mut names, &r);
        }
        // Device-pinned blobs (#2) are cleanup-exempt everywhere: fold their storage names into the
        // keep-set so neither the orphan sweep nor the purge-linked GC can ever delete a pinned blob,
        // whatever its age or referencedness. CRITICAL: this union is what makes "Keep on this device"
        // safe against the automatic sweeps (parity with the limit-sweep skip-set below).
        names.extend(self.pinned_names());
        names
    }

    /// The on-disk names a LIVE feed/comment event still references — NOT counting scheduled sends or
    /// device pins. This narrower set decides which deliberately-deleted blobs become re-downloadable
    /// "evicted" placeholders (a still-referenced deletion) vs a plain orphan removal. iOS
    /// `FeedStore.mediaInUseStems`. Blocking (`feed` re-opens every envelope).
    fn media_referenced_names(&self) -> std::collections::HashSet<String> {
        let mut names = std::collections::HashSet::new();
        for c in self.social.circles() {
            for item in self.social.feed(c.id, now_ms(), None) {
                for r in &item.media {
                    if !LocalMedia::is_synthetic(r) {
                        names.insert(LocalMedia::storage_name(r));
                    }
                }
                for cm in &item.comments {
                    for r in &cm.media {
                        if !LocalMedia::is_synthetic(r) {
                            names.insert(LocalMedia::storage_name(r));
                        }
                    }
                }
            }
        }
        names
    }

    /// Delete every stored blob no event anywhere references (Settings' "Clean up unused media"
    /// and the weekly sweep). Blocking. Returns (bytes_freed, files_removed).
    pub fn cleanup_unused_media(&self) -> (u64, usize) {
        let r = self.sweep_unused_media(false);
        store::remove_if_exists(&self.paths.root.join(HISTORY_MISSING)); // asked for: housekeeping is theirs again
        r
    }

    /// When this device's history last got suddenly smaller, if what it was before is still kept (unix ms).
    pub fn history_copy_kept_at(&self) -> Option<u64> {
        store::week_copy::list(&self.paths).iter().map(|c| c.kept_at * 1000).max()
    }

    /// Bring back what the 7-day copies hold and this device doesn't. Only adds. Blocking. `Ok(false)`: none of
    /// them could be used. The copies go once the result is saved.
    pub fn restore_history_copy(self: &Arc<Self>) -> Result<bool> {
        let had: HashSet<String> = self.social.circles().into_iter().map(|c| c.id).collect();
        if !store::week_copy::merge(&self.paths, &self.social) {
            return Ok(false);
        }
        {
            let mut p = self.prefs.lock();
            // Asked for by the person, so newer than whatever removed them: without this the account's other
            // devices (or this one's own records) would take the circles away again.
            for c in self.social.circles().iter().filter(|c| !had.contains(&c.id)) {
                // A conversation deleted by hand stays deleted (its watermark says so).
                if p.dm_cleared_before.contains_key(&c.id) && p.is_circle_deleted(&c.id) {
                    self.social.leave_circle(c.id.clone());
                } else {
                    p.mark_circle_recreated(&c.id);
                }
            }
            // People who were blocked or removed stay out.
            for b in &p.blocked {
                self.social.block_member(b.clone());
            }
            for entry in p.circle_removed_at.keys().filter(|e| p.is_circle_member_removed(e)) {
                if let Some((circle, hex)) = entry.split_once('|') {
                    self.social.remove_from_circle(circle.to_string(), hex.to_string());
                }
            }
            p.save(&self.paths)?;
        }
        anyhow::ensure!(self.persist(), "the history came back but could not be saved; the copy is kept");
        store::week_copy::erase(&self.paths);
        self.nudge_self_sync();
        self.emit_changed();
        Ok(true)
    }

    pub fn erase_history_copy(&self) {
        store::week_copy::erase(&self.paths);
    }

    /// `unasked` (the weekly sweep): "no post names it" is only believed while the history itself is
    /// believable. Nothing goes while posts may be missing, nor when it would take a large share of the library
    /// at once (Apple's `MediaSweepGuard`, same numbers).
    fn sweep_unused_media(&self, unasked: bool) -> (u64, usize) {
        let keep = self.media_in_use_names();
        if unasked {
            let (orphans, stored) = self.media.orphan_count(&keep, 48 * 3600);
            // While an earlier history can still be brought back, its photos count as wanted too.
            let missing = crate::fs::exists(self.paths.root.join(HISTORY_MISSING)) || !store::week_copy::list(&self.paths).is_empty();
            if orphans > 0 && (missing || (orphans >= 10 && orphans * 4 > stored)) {
                log::warn!("media GC: kept {orphans} of {stored} files that no post names (history missing: {missing})");
                return (0, 0);
            }
        }
        // Expire first, THEN sweep with what's left alive. Order matters both ways: expiring first
        // means `live_parts` can't name a partial the sweep should have reclaimed, and sweeping
        // against that map means the sweep can't delete a 99%-complete download a record still
        // points at — which is exactly how resume died on Apple before this landed there.
        let live_parts = {
            let mut st = self.dyn_state.lock();
            let dropped = st.reassembly.expire();
            if dropped > 0 {
                log::info!("media reassembly: dropped {dropped} abandoned or orphaned partial(s)");
            }
            st.reassembly.flush(); // land whatever the save debounce is still holding
            st.reassembly.live_parts()
        };
        let res = self.media.sweep_orphans(&keep, 48 * 3600, &live_parts);
        if res.1 > 0 {
            log::info!("media GC sweep: freed {}B across {} files", res.0, res.1);
        }
        res
    }

    /// Every non-synthetic media ref a live event, scheduled send or device pin names. Blocking
    /// (`feed` re-opens every envelope).
    fn all_media_refs(&self) -> Vec<String> {
        let mut refs: Vec<String> = Vec::new();
        for c in self.social.circles() {
            for item in self.social.feed(c.id, now_ms(), None) {
                refs.extend(item.media.iter().cloned());
                for cm in &item.comments {
                    refs.extend(cm.media.iter().cloned());
                }
            }
        }
        for s in &self.scheduled.lock().items {
            refs.extend(s.media.iter().cloned());
        }
        refs.extend(self.prefs.lock().pinned_media.iter().cloned());
        refs.retain(|r| !LocalMedia::is_synthetic(r));
        refs
    }

    /// Automatic, lossless migration of stored media to kind-qualified file names: every file a live
    /// ref points at that still carries its old bare-id name is moved (renamed, never rewritten) to
    /// the qualified name. Runs once per install (a marker records it); anything it misses is moved
    /// the first time it is read or swept.
    fn migrate_media_names(self: &Arc<Self>) {
        if self.media.names_migrated() {
            return;
        }
        let me = self.clone();
        crate::rt::spawn_blocking(move || {
            let refs = me.all_media_refs();
            me.media.adopt_legacy_names(refs.iter());
            me.media.mark_names_migrated();
        });
    }

    /// Run the orphan sweep at most once a week (persisted stamp), kicked from startup.
    fn maybe_weekly_media_sweep(self: &Arc<Self>) {
        if !self.media.gc_due(7 * 24 * 3600) {
            return;
        }
        let me = self.clone();
        crate::rt::spawn_blocking(move || {
            let _ = me.sweep_unused_media(true);
            me.media.touch_gc_stamp();
        });
    }

    // ---- #2 device pin ("keep on this device") -------------------------------------------
    // A DEVICE-LOCAL retention exemption (never synced): pinned media is skipped by EVERY cleanup
    // path. `pinned_names()` (the storage names of every pinned ref) is unioned into both the orphan/
    // purge keep-set (media_in_use_names) and the limit-sweep skip-set — the one guarantee that
    // "Keep on this device" is honored against the automatic sweeps.

    /// The storage names (on-disk basenames) of every device-pinned ref.
    fn pinned_names(&self) -> std::collections::HashSet<String> {
        self.prefs
            .lock()
            .pinned_media
            .iter()
            .filter(|r| !LocalMedia::is_synthetic(r))
            .map(|r| LocalMedia::storage_name(r))
            .collect()
    }

    /// What a storage limit must not take because no download would bring it back: media of a post still
    /// waiting to be sent, and my own that no relay has confirmed.
    fn only_copy_names(&self) -> std::collections::HashSet<String> {
        let mut refs: Vec<String> = self.scheduled.lock().items.iter().flat_map(|s| s.media.iter().cloned()).collect();
        let stored: HashSet<String> = {
            let st = self.dyn_state.lock();
            st.media_backed_up.iter().filter_map(|k| k.split_once('|').map(|(_, r)| r.to_string())).collect()
        };
        for c in self.social.circles() {
            for item in self.social.feed(c.id, now_ms(), None) {
                if item.is_me && !item.unsent {
                    refs.extend(item.media.iter().filter(|r| !stored.contains(*r)).cloned());
                }
                for cm in item.comments.iter().filter(|c| c.is_me && !c.unsent) {
                    refs.extend(cm.media.iter().filter(|r| !stored.contains(*r)).cloned());
                }
            }
        }
        refs.iter().filter(|r| !LocalMedia::is_synthetic(r)).map(|r| LocalMedia::storage_name(r)).collect()
    }

    /// True if the ref (or its bare-hash storage name) is device-pinned.
    pub fn is_pinned(&self, reference: &str) -> bool {
        self.pinned_names().contains(&LocalMedia::storage_name(reference))
    }

    pub fn pinned_count(&self) -> usize {
        self.prefs.lock().pinned_media.len()
    }

    /// Pin refs so no cleanup ever removes them (skips synthetic geo refs; deduped).
    pub fn pin_media(self: &Arc<Self>, refs: Vec<String>) {
        let mut p = self.prefs.lock();
        for r in refs {
            if !LocalMedia::is_synthetic(&r) && !p.pinned_media.contains(&r) {
                p.pinned_media.push(r);
            }
        }
        let _ = p.save(&self.paths);
    }

    // ---- Kept stories (held on my profile past the 24h window) ---------------------------

    /// Every kept story, newest first.
    pub fn kept_stories(&self) -> Vec<crate::store::KeptStory> {
        let mut v = self.prefs.lock().kept_stories.clone();
        v.sort_by(|a, b| b.created_at.cmp(&a.created_at));
        v
    }

    pub fn is_story_kept(&self, id: &str) -> bool {
        self.prefs.lock().kept_stories.iter().any(|k| k.id == id)
    }

    /// Keep a story: snapshot it and PIN its media, so the blobs survive the cleanup sweeps that
    /// would otherwise reclaim them once the event is gone. Without the pin a kept story becomes a
    /// row of "no longer available" placeholders — kept in name only.
    pub fn keep_story(self: &Arc<Self>, entry: crate::store::KeptStory) {
        let media = {
            let mut p = self.prefs.lock();
            if p.kept_stories.iter().any(|k| k.id == entry.id) {
                return;
            }
            let media = entry.media.clone();
            let mut e = entry;
            e.kept_at = Some(now_ms());
            p.kept_stories_removed.remove(&e.id); // re-keeping clears the tombstone
            p.kept_stories.push(e);
            let _ = p.save(&self.paths);
            media
        };
        self.pin_media(media);
        self.nudge_self_sync(); // the kept entry rides a prompt pass to my other devices
    }

    /// Stop keeping it — and release the pin, so the blobs are eligible for cleanup again.
    pub fn unkeep_story(self: &Arc<Self>, id: &str) {
        let release = {
            let mut p = self.prefs.lock();
            let Some(i) = p.kept_stories.iter().position(|k| k.id == id) else { return };
            let media = p.kept_stories.remove(i).media;
            p.kept_stories_removed.insert(id.to_string(), now_ms());
            p.trim_kept_tombstones();
            // Only release blobs no OTHER kept story still needs (a story shared twice shares refs).
            let still_needed: std::collections::HashSet<&String> =
                p.kept_stories.iter().flat_map(|k| k.media.iter()).collect();
            let release: Vec<String> =
                media.into_iter().filter(|r| !still_needed.contains(r)).collect();
            let _ = p.save(&self.paths);
            release
        };
        self.unpin_media(release);
        self.nudge_self_sync(); // the un-keep tombstone rides a prompt pass
    }

    /// The `setting:keptStories` payload, or None when there is nothing at all to say — never
    /// published empty, so a fresh device can't blank a sibling's collection.
    pub fn kept_stories_payload(&self) -> Option<Vec<u8>> {
        let p = self.prefs.lock();
        if p.kept_stories.is_empty() && p.kept_stories_removed.is_empty() {
            return None;
        }
        serde_json::to_vec(&crate::store::KeptStoriesWire {
            kept: p.kept_stories.clone(),
            removed: p.kept_stories_removed.clone(),
        })
        .ok()
    }

    /// Un-pin refs (matches on the exact ref stored).
    pub fn unpin_media(self: &Arc<Self>, refs: Vec<String>) {
        let mut p = self.prefs.lock();
        let drop: std::collections::HashSet<&String> = refs.iter().collect();
        p.pinned_media.retain(|r| !drop.contains(r));
        let _ = p.save(&self.paths);
    }

    // ---- #3/#4 evicted set (deliberately removed, do-not-auto-refetch) --------------------

    /// True if this ref's blob was deliberately evicted (matches the ref AND its bare-hash storage
    /// name, so an event ref `img_<hash>`/`v:<hash>` resolves an eviction recorded under either key).
    /// CRITICAL: `request_missing_media` gates on this, or a deliberate cleanup is silently undone.
    pub fn evicted_contains(&self, reference: &str) -> bool {
        let p = self.prefs.lock();
        p.evicted_media.contains_key(reference)
            || p.evicted_media.contains_key(&LocalMedia::storage_name(reference))
            || p.evicted_media.contains_key(&LocalMedia::legacy_storage_name(reference))
    }

    /// Last-known bytes of an evicted ref (for the "Download N" placeholder), by ref or storage name.
    pub fn evicted_size(&self, reference: &str) -> Option<u64> {
        let p = self.prefs.lock();
        p.evicted_media
            .get(reference)
            .or_else(|| p.evicted_media.get(&LocalMedia::storage_name(reference)))
            .or_else(|| p.evicted_media.get(&LocalMedia::legacy_storage_name(reference)))
            .copied()
    }

    /// Record a ref as deliberately evicted (bounded map — prune to 4000 newest-ish when it grows past
    /// 8000, matching iOS). Persists prefs.
    fn mark_evicted(&self, reference: &str, bytes: u64) {
        let mut p = self.prefs.lock();
        p.evicted_media.insert(reference.to_string(), bytes);
        if p.evicted_media.len() > 8000 {
            let keep: std::collections::HashMap<String, u64> =
                p.evicted_media.iter().take(4000).map(|(k, v)| (k.clone(), *v)).collect();
            p.evicted_media = keep;
        }
        let _ = p.save(&self.paths);
    }

    /// Clear an eviction (both the ref and its bare-hash key). Persists prefs if anything changed.
    fn clear_evicted(&self, reference: &str) {
        let mut p = self.prefs.lock();
        let mut changed = p.evicted_media.remove(reference).is_some();
        if p.evicted_media.remove(&LocalMedia::storage_name(reference)).is_some() {
            changed = true;
        }
        if p.evicted_media.remove(&LocalMedia::legacy_storage_name(reference)).is_some() {
            changed = true;
        }
        if changed {
            let _ = p.save(&self.paths);
        }
    }

    // ---- Re-optimize media I already shared -----------------------------------------------
    //
    // The DESIGN lives in `reoptimize.rs` (and, upstream of it, in the header of
    // `apple/HavenApp/MediaReoptimize.swift`). What lives HERE is only the part that needs the
    // engine: which of my events carry media, what their blobs actually are, and writing the Edit.
    //
    // The orchestration — batching, cancel, the encode itself — is in the WebView (`app.js`),
    // because the encoder IS the WebView. Desktop covers STILLS ONLY; see the module header for why
    // re-encoding video here would replace playable media with media Apple cannot decode.

    /// Every post and comment I AUTHORED that carries media, across every circle including DMs.
    ///
    /// AUTHORED, because re-optimizing means re-publishing and an Edit is signed by the author: I
    /// cannot re-point someone else's post at new bytes and must not be able to. Media others sent me
    /// is left exactly as it arrived — the local caps and the cleanup sweep are the answer for that.
    ///
    /// Live stories are excluded (they expire on their own, so a rewrite spends an encode and a
    /// re-upload on bytes that are about to be dropped anyway), and so are unsent/retracted items. A
    /// story KEPT to my profile does not expire: once its live event is gone my snapshot of it is a
    /// target too ([`Self::reoptimize_kept_apply`]). Retention is
    /// passed as `None` deliberately: retention hides old posts from MY feed, but they are still live
    /// on everyone else's devices and still costing them the old bytes.
    pub fn reoptimize_targets(&self) -> Vec<ReoptimizeTarget> {
        let mut out = Vec::new();
        let mut live_stories = std::collections::HashSet::new();
        let now = now_ms();
        for c in self.social.circles() {
            for item in self.social.feed(c.id.clone(), now, None) {
                if item.story {
                    live_stories.insert(item.id.clone());
                }
                if item.is_me && !item.unsent && !item.story && !item.media.is_empty() {
                    out.push(ReoptimizeTarget {
                        circle_id: c.id.clone(),
                        event_id: item.id.clone(),
                        body: item.body.clone(),
                        media: item.media.clone(),
                        music: item.music.clone(),
                        mute_video: item.mute_video,
                        created_at: item.created_at,
                    });
                }
                for cm in &item.comments {
                    if cm.is_me && !cm.unsent && !cm.media.is_empty() {
                        out.push(ReoptimizeTarget {
                            circle_id: c.id.clone(),
                            event_id: cm.id.clone(),
                            body: cm.body.clone(),
                            media: cm.media.clone(),
                            // A comment carries neither a music attachment nor a mute flag.
                            music: None,
                            mute_video: false,
                            created_at: cm.created_at,
                        });
                    }
                }
            }
        }
        for k in self.kept_stories() {
            if !live_stories.contains(&k.id) && !k.media.is_empty() {
                out.push(ReoptimizeTarget {
                    circle_id: DEFAULT_CIRCLE.to_string(),
                    event_id: k.id,
                    body: k.body,
                    media: k.media,
                    music: None,
                    mute_video: false,
                    created_at: k.created_at,
                });
            }
        }
        out
    }

    /// Point a kept story's snapshot at newly-encoded refs. There is no event left to edit: the
    /// snapshot itself changes, with a new `kept_at` so my other devices take it over their copy.
    /// `false` when `id` is not a kept story.
    fn reoptimize_kept_apply(self: &Arc<Self>, id: &str, media: Vec<String>) -> bool {
        let released = {
            let mut p = self.prefs.lock();
            let Some(i) = p.kept_stories.iter().position(|k| k.id == id) else { return false };
            let before = std::mem::replace(&mut p.kept_stories[i].media, media.clone());
            let newer = p.kept_stories[i].kept_at.map_or(0, |at| at + 1);
            p.kept_stories[i].kept_at = Some(now_ms().max(newer));
            let _ = p.save(&self.paths);
            let still: std::collections::HashSet<&String> = p.kept_stories.iter().flat_map(|k| k.media.iter()).collect();
            before.into_iter().filter(|r| !still.contains(r)).collect::<Vec<_>>()
        };
        self.pin_media(media.clone());
        self.unpin_media(released);
        self.nudge_self_sync();
        let me = self.clone();
        crate::rt::spawn(async move {
            for r in media {
                me.upload_media(DEFAULT_CIRCLE, &r).await;
            }
        });
        true
    }

    /// Find my shared STILLS that are above target, biggest first, plus a count of the video/audio
    /// this device deliberately cannot handle.
    ///
    /// Blocking and honest about it: judging a blob means DECRYPTING it (everything at rest is sealed
    /// to its circle), so this is O(my media). It is button-driven and never runs on its own, which is
    /// what makes that acceptable — see the bounding rules in the Apple header.
    pub fn reoptimize_scan(&self) -> ReoptimizeScan {
        let skipped: std::collections::HashSet<String> =
            self.prefs.lock().reoptimize_skipped.iter().cloned().collect();

        // Earliest time each ref was shared by me, and which circle it lives in. A ref used by
        // several posts is ONE encode.
        let mut first_shared: std::collections::HashMap<String, (u64, String)> = Default::default();
        // Refs that turn up under MORE THAN ONE circle. A blob is sealed to exactly one circle's key,
        // so a re-encode could only be re-sealed to one of them — the other circle's members would
        // receive an envelope they cannot open. Rather than half-fix that, such refs are left alone.
        let mut cross_circle: std::collections::HashSet<String> = Default::default();
        let mut videos_above_target = 0usize;
        let mut video_bytes = 0u64;

        for t in self.reoptimize_targets() {
            for r in &t.media {
                if LocalMedia::is_synthetic(r) {
                    continue; // `geo:` pins ride in the media array and carry no bytes
                }
                match first_shared.get_mut(r) {
                    Some((ms, circle)) => {
                        *ms = (*ms).min(t.created_at);
                        if *circle != t.circle_id {
                            cross_circle.insert(r.clone());
                        }
                    }
                    None => {
                        first_shared.insert(r.clone(), (t.created_at, t.circle_id.clone()));
                    }
                }
            }
        }

        let mut candidates: Vec<ReoptimizeCandidate> = Vec::new();
        for (reference, (since, circle_id)) in first_shared {
            // Video and audio are COUNTED so the user isn't told a 1.2 GB library is already optimal,
            // but never offered: this device's only encoder emits VP8/Opus in WebM, which would turn
            // a clip every member can play into one Apple cannot decode. Module header has the full
            // reasoning.
            if LocalMedia::is_video(&reference) || LocalMedia::is_audio(&reference) {
                if let Some(bytes) = self.media.raw_sealed(&reference) {
                    // No decrypt: the sealed size is within AEAD overhead of the plaintext size, and
                    // this figure is only ever shown as "N videos, X MB".
                    if bytes.len() as u64 >= crate::reoptimize::MINIMUM_INTERESTING_BYTES {
                        videos_above_target += 1;
                        video_bytes += bytes.len() as u64;
                    }
                }
                continue;
            }
            if skipped.contains(&reference) || cross_circle.contains(&reference) {
                continue;
            }
            // Only refs whose bytes are actually HERE. One that was evicted or never arrived cannot be
            // re-encoded from nothing, and re-downloading a blob in order to shrink it is a decision
            // for the user, not for a settings button.
            let Some(plain) = self.media_bytes(&circle_id, &reference) else { continue };
            let Some(shape) = crate::reoptimize::probe_image(&plain) else { continue };
            if !shape.above_target() {
                continue;
            }
            candidates.push(ReoptimizeCandidate {
                reference,
                circle_id,
                bytes: shape.bytes,
                width: shape.width,
                height: shape.height,
                format: shape.format.to_string(),
                reason: shape.above_target_reason.clone().unwrap_or_default(),
                first_shared_ms: since,
                legacy_by_age: crate::reoptimize::is_legacy_by_age(since),
            });
        }
        // Biggest first: the win is dominated by a handful of files, so a user who runs one batch and
        // stops should still have captured most of the saving.
        candidates.sort_by(|a, b| b.bytes.cmp(&a.bytes));
        ReoptimizeScan { candidates, videos_above_target, video_bytes }
    }

    /// Judge a freshly re-encoded still and, only if it is a real win, store it and return its ref.
    ///
    /// THIS is where "never keep a re-encode that isn't smaller" is enforced, rather than in the
    /// WebView that produced the bytes: a rewrite that does not clearly win is WORSE than none,
    /// because every member of the circle pays a re-download for nothing. Keeping the rule next to
    /// `is_worth_adopting` (and its tests) means there is one definition of "clear win", not a
    /// constant copied into JS that can drift.
    ///
    /// Returns `Ok(None)` when the encode is rejected — the caller keeps the original, and the ref
    /// is added to the skip set so no future scan offers it again. Note the new blob is only written
    /// AFTER it has been accepted, so a rejected encode never mints a ref at all.
    pub fn reoptimize_accept(
        &self,
        circle_id: String,
        reference: String,
        bytes: Vec<u8>,
    ) -> Option<String> {
        // The ORIGINAL's authoritative plaintext length, read back from the store rather than taken
        // from the caller: the number the comparison turns on must not be one the WebView supplies.
        let Some(original) = self.media_bytes(&circle_id, &reference) else {
            self.reoptimize_skip(reference);
            return None;
        };
        let old_len = original.len() as u64;
        let new_len = bytes.len() as u64;

        // Whatever came back must still be a still we can parse. An encoder that emitted something
        // unreadable must never have its output published in place of a working photo.
        let Some(shape) = crate::reoptimize::probe_image(&bytes) else {
            log::warn!("reoptimize: re-encode of {} was unreadable — keeping the original", &reference[..reference.len().min(12)]);
            self.reoptimize_skip(reference);
            return None;
        };
        let moves = |b: &[u8]| haven_p2p::emoji::sniff_image(b).is_some_and(|i| i.animated);
        if moves(&original) && !moves(&bytes) {
            log::warn!("reoptimize: {} would stop moving — keeping the original", &reference[..reference.len().min(12)]);
            self.reoptimize_skip(reference);
            return None;
        }
        if !crate::reoptimize::is_worth_adopting(old_len, new_len) {
            log::info!(
                "reoptimize: {} came back no smaller ({new_len} vs {old_len}) — keeping the original",
                &reference[..reference.len().min(12)]
            );
            self.reoptimize_skip(reference);
            return None;
        }
        let new_ref = self.media.store(&self.social, &circle_id, &bytes, false);
        if new_ref == reference {
            // Identical bytes hash to an identical address, so there is nothing to swap.
            self.reoptimize_skip(reference);
            return None;
        }
        // The win is real, so it is adopted — but if the OUTPUT is itself still above target (a huge
        // dense source whose q0.62 copy is smaller yet still over the ceiling), record the NEW ref as
        // skipped. The user keeps the saving, and the next scan doesn't offer the same photo forever.
        // This is stricter than Apple, which relies on the encoder's targets alone for idempotence.
        if shape.above_target() {
            log::info!(
                "reoptimize: adopted {} -> {} ({old_len} -> {new_len}) but output is still {} at {}px; not offering it again",
                &reference[..reference.len().min(12)],
                &new_ref[..new_ref.len().min(12)],
                shape.format,
                shape.max_dimension()
            );
            self.reoptimize_skip(new_ref.clone());
        }
        Some(new_ref)
    }

    /// Record a ref as not-worth-retrying (encode failed, or came back no smaller). Bounded.
    pub fn reoptimize_skip(&self, reference: String) {
        let mut p = self.prefs.lock();
        if crate::reoptimize::push_skip(&mut p.reoptimize_skipped, reference) {
            let _ = p.save(&self.paths);
        }
    }

    /// Would an encode of this size fit? Refuses on a nearly-full disk (Apple parity).
    pub fn reoptimize_has_headroom(&self, bytes: u64) -> bool {
        crate::reoptimize::has_disk_headroom(&self.paths.media_dir(), bytes)
    }

    /// Re-point one of my posts/comments at newly-encoded refs and re-share it.
    ///
    /// An ordinary EDIT — the same event the caption editor writes. It keeps the item's id, author,
    /// thread position and original timestamp, so nobody's feed reorders and no notification fires;
    /// only the media array changes. The new blob is then uploaded exactly as a fresh post's would
    /// be, so members who are offline right now still find it waiting for them.
    ///
    /// SILENT: `after_author` is passed `banner: None`, so the push leg sends content-available
    /// wakes only — the property Apple's `silent:` flag guarantees (25 re-shares must not fire 25
    /// alerts on every member's phone for content nobody wrote) holds here the same way.
    ///
    /// THE OLD BLOB IS DELIBERATELY NOT DELETED. A member who is offline right now still holds the
    /// PRE-edit post naming the old ref; if they ask for it while our copy is gone they get a
    /// permanently broken post. It is retired the ordinary way, by the orphan sweep, which already
    /// skips anything a live event references and gives everything a grace window.
    pub fn reoptimize_apply(
        self: &Arc<Self>,
        circle_id: String,
        event_id: String,
        media: Vec<String>,
    ) -> bool {
        // Re-read the target NOW rather than trusting what the caller scanned minutes ago: a post
        // edited or retracted in the meantime must be edited against its CURRENT state, or this
        // silently reverts the user's own change.
        let Some(current) = self
            .reoptimize_targets()
            .into_iter()
            .find(|t| t.circle_id == circle_id && t.event_id == event_id)
        else {
            return false;
        };
        // The array handed back must be the CURRENT one with only real media refs substituted:
        // same length, same order, and every synthetic entry (a `geo:` location pin, which rides in
        // the media array and carries no bytes) byte-identical. Anything else means either the feed
        // moved under us or the caller built an array the user never composed — and this writes a
        // SIGNED event, so it verifies rather than trusts.
        if media.len() != current.media.len() {
            return false;
        }
        for (was, now) in current.media.iter().zip(media.iter()) {
            if LocalMedia::is_synthetic(was) && was != now {
                log::error!("reoptimize: refusing to rewrite a synthetic ref ({was} -> {now})");
                return false;
            }
        }
        if self.is_story_kept(&event_id) && !self.social.feed(circle_id.clone(), now_ms(), None).iter().any(|i| i.id == event_id) {
            return self.reoptimize_kept_apply(&event_id, media);
        }
        match self.social.edit(
            circle_id.clone(),
            event_id,
            current.body.clone(),
            media.clone(),
            current.music.clone(),
            current.mute_video,
            now_ms(),
        ) {
            Ok(env) => {
                self.after_author(&circle_id, &env, None, None);
                let me = self.clone();
                crate::rt::spawn(async move {
                    for r in media {
                        me.upload_media(&circle_id, &r).await;
                    }
                });
                true
            }
            Err(e) => {
                log::error!("reoptimize edit failed: {e}");
                false
            }
        }
    }

    // ---- #1 cleanup screen (size-sorted inventory + multi-select delete) ------------------

    /// Every stored media blob joined to the post/DM/comment that references it (best-effort), sorted
    /// by size DESCENDING for the "Manage media" screen. A blob no live event names is an ORPHAN
    /// (labelled "Unused", or "Scheduled to send" if a pending scheduled send holds it). Deleting a
    /// row frees only the LOCAL bytes; the event stays and re-renders as a downloadable placeholder.
    /// Blocking (walks every circle's feed). iOS `FeedStore.mediaInventory`.
    pub fn media_inventory(&self) -> Vec<MediaRow> {
        let circle_names: std::collections::HashMap<String, String> =
            self.social.circles().into_iter().map(|c| (c.id, c.name)).collect();
        fn kind_of(r: &str) -> &'static str {
            if LocalMedia::is_video(r) {
                "video"
            } else if LocalMedia::is_audio(r) {
                "audio"
            } else if LocalMedia::is_file_ref(r) {
                "file"
            } else {
                "image"
            }
        }
        // storage_name -> kind (a bare on-disk name carries no prefix, so kind must come from the
        // referencing ref); and the set of names a pending scheduled send holds.
        let mut ref_kind: std::collections::HashMap<String, &'static str> = std::collections::HashMap::new();
        let mut scheduled_names: std::collections::HashSet<String> = std::collections::HashSet::new();
        for s in &self.scheduled.lock().items {
            for r in &s.media {
                if LocalMedia::is_synthetic(r) {
                    continue;
                }
                let n = LocalMedia::storage_name(r);
                scheduled_names.insert(n.clone());
                ref_kind.entry(n).or_insert_with(|| kind_of(r));
            }
        }
        // storage_name -> the event that references it (first/newest wins).
        struct Own {
            circle_id: String,
            snippet: String,
        }
        let mut owner: std::collections::HashMap<String, Own> = std::collections::HashMap::new();
        for c in self.social.circles() {
            for item in self.social.feed(c.id.clone(), now_ms(), None) {
                let snip: String = item.body.chars().take(80).collect();
                for r in &item.media {
                    if LocalMedia::is_synthetic(r) {
                        continue;
                    }
                    let n = LocalMedia::storage_name(r);
                    ref_kind.entry(n.clone()).or_insert_with(|| kind_of(r));
                    owner.entry(n).or_insert_with(|| Own { circle_id: c.id.clone(), snippet: snip.clone() });
                }
                for cm in &item.comments {
                    let csnip: String = cm.body.chars().take(80).collect();
                    for r in &cm.media {
                        if LocalMedia::is_synthetic(r) {
                            continue;
                        }
                        let n = LocalMedia::storage_name(r);
                        ref_kind.entry(n.clone()).or_insert_with(|| kind_of(r));
                        owner.entry(n).or_insert_with(|| Own { circle_id: c.id.clone(), snippet: csnip.clone() });
                    }
                }
            }
        }
        let pinned = self.pinned_names();
        // Names are kind-qualified now; make sure nothing a live ref names is still under its old one.
        self.media.adopt_legacy_names(self.all_media_refs().iter());
        let mut rows: Vec<MediaRow> = self
            .media
            .stored_blobs()
            .into_iter()
            .map(|(name, bytes, mtime_secs)| {
                let kind = *ref_kind.get(&name).unwrap_or(&"image");
                let is_pinned = pinned.contains(&name);
                let mtime_ms = mtime_secs.saturating_mul(1000);
                if let Some(o) = owner.get(&name) {
                    let is_dm = o.circle_id.starts_with("dm:");
                    MediaRow {
                        reference: name.clone(),
                        bytes,
                        mtime_ms,
                        kind,
                        circle_name: if is_dm {
                            "Direct message".to_string()
                        } else {
                            circle_names.get(&o.circle_id).cloned().unwrap_or_else(|| "A circle".to_string())
                        },
                        snippet: if o.snippet.is_empty() { None } else { Some(o.snippet.clone()) },
                        is_orphan: false,
                        is_pinned,
                    }
                } else {
                    let scheduled = scheduled_names.contains(&name);
                    MediaRow {
                        reference: name,
                        bytes,
                        mtime_ms,
                        kind,
                        circle_name: if scheduled { "Scheduled to send".to_string() } else { "Unused".to_string() },
                        snippet: None,
                        is_orphan: !scheduled,
                        is_pinned,
                    }
                }
            })
            .collect();
        rows.sort_by(|a, b| b.bytes.cmp(&a.bytes));
        rows
    }

    /// Delete the LOCAL blobs for these refs (the event/metadata stays). A ref a LIVE feed/comment
    /// event still references is recorded in the evicted set with its size, so it re-renders as a
    /// "Download N" placeholder instead of being auto-refetched (which would undo the cleanup). Pinned
    /// rows are skipped. Returns freed bytes. iOS `FeedStore.deleteSelectedMedia`.
    pub fn media_delete_selected(self: &Arc<Self>, refs: Vec<String>) -> u64 {
        let referenced = self.media_referenced_names();
        let pinned = self.pinned_names();
        let mut freed = 0u64;
        for reference in refs {
            let name = LocalMedia::storage_name(&reference);
            if pinned.contains(&name) {
                continue; // "Keep on this device" — never delete
            }
            let bytes = self.media.delete(&reference);
            freed += bytes;
            self.dyn_state.lock().web_large_asked.remove(&reference);
            // A ref a LIVE event still references becomes a re-downloadable placeholder (recorded
            // evicted so the missing-media sweep won't silently refetch it); a pure orphan just goes.
            if referenced.contains(&name) {
                self.mark_evicted(&reference, bytes);
            }
        }
        if freed > 0 {
            self.emit_changed();
        }
        freed
    }

    // ---- #3 on-demand download of an evicted blob ----------------------------------------

    /// User tapped "Download" on an evicted placeholder: clear the eviction (so the normal missing-
    /// media path may fetch it), then fetch this one ref now — relay/S3 first (idempotent), peer
    /// fallback second — like `request_missing_media`'s per-ref path. iOS `FeedStore.downloadEvicted`.
    /// The page shows these media right now: fetch the ones not held, relay first.
    ///
    /// In a browser this is the ONLY thing that downloads media. The background sweep
    /// ([`request_missing_media`](Self::request_missing_media)) prefetches a week of full-size
    /// media and every thumbnail there is, which suits an app with a disk and makes a browser
    /// download an account's whole recent history the moment it is linked. There the sweep is
    /// narrowed to what was wanted here, so the page loads what the person scrolled to.
    /// Bounded: a wanted set that grows past a few thousand entries is started over.
    pub fn media_want(self: &Arc<Self>, circle_id: &str, references: Vec<String>) {
        let now = now_ms();
        let named: Vec<String> =
            references.into_iter().filter(|r| !r.is_empty() && !LocalMedia::is_synthetic(r)).collect();
        // Deliberately removed: only an explicit Download brings it back. A browser's cache is the
        // exception: it drops media by itself to stay small, so showing it again fetches it again.
        // Only what is too large to hold without being asked stays left alone.
        let browser = self.is_web_device();
        let mut evicted: HashSet<String> = HashSet::new();
        for r in &named {
            match self.evicted_size(r) {
                Some(bytes) if browser && bytes <= Self::WEB_LARGE_MEDIA_BYTES => self.clear_evicted(r),
                Some(_) => {
                    evicted.insert(r.clone());
                }
                None => {}
            }
        }
        {
            let mut st = self.dyn_state.lock();
            if st.web_media_wanted.len() > 4000 {
                st.web_media_wanted.clear();
                st.web_media_asked.clear();
            }
            let mut fetch = Vec::new();
            for r in named {
                st.web_media_wanted.insert(r.clone());
                // Asked again while still on screen: try again, once the wait after the last try
                // is over.
                let due = st.web_media_asked.get(&r).map_or(0, |&(_, due)| due);
                if now >= due && !self.media.has(&r) && !evicted.contains(&r) && !st.media_unopenable.contains(&r) {
                    fetch.push(r);
                }
            }
            st.web_queue.ask(circle_id, &fetch, now);
        }
        self.start_wanted_downloads();
    }

    /// What is happening to something the page is waiting for: `ready`, `loading`, `queued`,
    /// `no_key` (downloaded, but nothing here opens it yet), `failed` (the last try got nothing; it
    /// is tried again later) or `idle` (not asked for).
    pub fn media_state(&self, reference: &str) -> &'static str {
        if self.media.has(reference) {
            return "ready";
        }
        let fetching = self.media.fetch_in_flight(reference);
        let st = self.dyn_state.lock();
        if fetching || st.web_queue.is_active(reference) {
            "loading"
        } else if st.web_queue.is_pending(reference) {
            "queued"
        } else if st.media_unopenable.contains(reference) {
            "no_key"
        } else if st.web_media_asked.contains_key(reference) {
            "failed"
        } else {
            "idle"
        }
    }

    /// The person asked to try again now: forget what held the last try back.
    pub fn media_retry(self: &Arc<Self>, circle_id: &str, reference: String) {
        {
            let mut st = self.dyn_state.lock();
            st.web_media_asked.remove(&reference);
            st.media_unopenable.remove(&reference);
        }
        self.media_want(circle_id, vec![reference]);
    }

    /// Start as many of the page's waiting downloads as there are free slots
    /// ([`crate::wantqueue`]). Each one that ends starts the next.
    fn start_wanted_downloads(self: &Arc<Self>) {
        loop {
            let now = now_ms();
            let want = {
                let mut st = self.dyn_state.lock();
                let Some(want) = st.web_queue.take(now) else { return };
                if self.media.has(&want.reference) || self.media.fetch_in_flight(&want.reference) {
                    st.web_queue.done(&want.reference);
                    continue;
                }
                let tries = st.web_media_asked.get(&want.reference).map_or(0, |&(tries, _)| tries);
                st.web_media_asked
                    .insert(want.reference.clone(), (tries.saturating_add(1), now + Self::web_reask_delay_ms(tries)));
                want
            };
            let me = self.clone();
            crate::rt::spawn(async move {
                let got = me.fetch_media_healing(&want.circle, &want.reference).await;
                me.dyn_state.lock().web_queue.done(&want.reference);
                if got {
                    me.emit_changed();
                }
                me.start_wanted_downloads();
            });
        }
    }

    /// How long after a download the page asked for before its asking may start another: 10 s,
    /// doubling to half an hour. The page asks for what stays on screen every few seconds, and each
    /// download of something that is not there asks every relay.
    pub(crate) fn web_reask_delay_ms(tries: u32) -> u64 {
        (10_000u64 << tries.min(8)).min(30 * 60 * 1000)
    }

    /// For a test: as if a download of `reference` could not be opened.
    #[cfg(test)]
    pub(crate) fn dyn_state_for_test_unopenable(&self, reference: &str) {
        self.dyn_state.lock().media_unopenable.insert(reference.to_string());
    }

    /// For a test: every stored copy is due to be checked again.
    #[cfg(test)]
    pub(crate) fn forget_audits(&self) {
        self.dyn_state.lock().media_audited.clear();
    }

    /// For a test: let the next [`Self::media_want`] count as a fresh ask, without waiting.
    #[cfg(test)]
    pub(crate) fn forget_web_asks(&self) {
        self.dyn_state.lock().web_media_asked.clear();
    }

    pub fn media_download(self: &Arc<Self>, reference: String) {
        // The person asked for this one: in a browser that is what lets a large blob through.
        self.dyn_state.lock().web_large_asked.insert(reference.clone());
        self.clear_evicted(&reference);
        if self.media.has(&reference) {
            self.emit_changed();
            return;
        }
        // Find a circle that references it (drives relay selection); media is permission-free so any
        // circle's relays can serve it, but the owning circle is the best first try.
        let mut circle_id: Option<String> = None;
        for c in self.social.circles() {
            for item in self.social.feed(c.id.clone(), now_ms(), None) {
                if item.media.iter().any(|r| r == &reference)
                    || item.comments.iter().any(|cm| cm.media.iter().any(|r| r == &reference))
                {
                    circle_id = Some(c.id.clone());
                    break;
                }
            }
            if circle_id.is_some() {
                break;
            }
        }
        let circle_id = circle_id
            .or_else(|| self.social.circles().first().map(|c| c.id.clone()))
            .unwrap_or_default();
        let me = self.clone();
        let my_hex = self.node_id_hex();
        crate::rt::spawn(async move {
            if me.fetch_media_healing(&circle_id, &reference).await {
                me.emit_changed();
                return;
            }
            // Relay couldn't serve it → ask peers directly (same payload shape as request_missing_media).
            me.dyn_state.lock().requested_refs.insert(reference.clone());
            let mut payload = my_hex.clone().into_bytes();
            payload.extend_from_slice(reference.as_bytes());
            let ids: Vec<String> = me.prefs.lock().contacts.iter().map(|c| c.id_hex.clone()).collect();
            me.ask_for_media(&reference, &my_hex, payload, ids); // resumes from a partial when we have one
        });
    }

    // ---- #4 local limits (age/size caps) -------------------------------------------------

    pub fn get_media_limits(&self) -> (u32, u32) {
        let p = self.prefs.lock();
        (p.local_media_max_days, p.local_media_max_gb)
    }

    /// Persist the device-local age/size caps and enforce them immediately (bypassing the throttle).
    pub fn set_media_limits(self: &Arc<Self>, days: u32, gb: u32) {
        {
            let mut p = self.prefs.lock();
            p.local_media_max_days = days;
            p.local_media_max_gb = gb;
            let _ = p.save(&self.paths);
        }
        self.enforce_local_limits(true);
    }

    /// Enforce the device-local age/size caps (Settings ▸ Storage): delete local blobs (metadata stays
    /// → placeholder) oldest-first, skipping pinned + in-flight media. `force` bypasses the ~10-min
    /// throttle (used on a settings change). No-op when both caps are off. Runs off-thread.
    /// iOS `FeedStore.enforceLocalLimits`.
    pub fn enforce_local_limits(self: &Arc<Self>, force: bool) {
        let (max_days, max_gb) = self.get_media_limits();
        if max_days == 0 && max_gb == 0 {
            return;
        }
        {
            let mut st = self.dyn_state.lock();
            if st.limit_sweep_in_flight {
                return;
            }
            let now = now_ms();
            if !force && now.saturating_sub(st.last_limit_sweep_ms) < 600_000 {
                return; // at most every 10 min otherwise
            }
            st.last_limit_sweep_ms = now;
            st.limit_sweep_in_flight = true;
        }
        let me = self.clone();
        crate::rt::spawn_blocking(move || {
            let mut pinned = me.pinned_names();
            pinned.extend(me.only_copy_names());
            let in_use = me.media_referenced_names();
            let (bytes, files, evict) = me.media.perform_limit_sweep(max_days, max_gb, &pinned, &in_use, 48 * 3600);
            me.dyn_state.lock().limit_sweep_in_flight = false;
            if files > 0 {
                for (name, b) in &evict {
                    me.mark_evicted(name, *b);
                }
                me.emit_changed();
                log::info!("media limit sweep: freed {bytes}B across {files} files");
            }
        });
    }

    /// How much media a browser tab keeps: everything a tab stores lives in the page's memory (and
    /// is mirrored, encrypted, into its storage), so an unbounded media cache is an unbounded tab.
    pub const WEB_MEDIA_BUDGET_BYTES: u64 = 256 * 1024 * 1024;

    /// In a browser, media larger than this is not fetched on its own. A tab has no disk: what it
    /// fetches sits in the page's memory, and showing it costs that again (and again as the URL the
    /// page plays). So a large video is left as a placeholder that says how big it is, and the
    /// person can SAVE it — fetched once, handed to the browser as a file, and dropped again
    /// ([`Self::media_download`] is the pass; `web-host.js` `media_save_to_disk` does the rest).
    /// The relay cannot decrypt it, so it cannot simply serve it to the browser to play.
    pub const WEB_LARGE_MEDIA_BYTES: u64 = 64 * 1024 * 1024;

    /// The decision behind [`Self::web_defers_large`], on its own so a test can hold it: a blob of
    /// `bytes` is left alone in a browser when it is over the limit and nobody asked.
    pub(crate) fn web_large_deferred(bytes: u64, asked: bool) -> Option<u64> {
        (bytes > Self::WEB_LARGE_MEDIA_BYTES && !asked).then_some(bytes)
    }

    /// In a browser: should this chunked blob be left on the relay for now? If so it is recorded as
    /// a placeholder carrying its (rounded-up) size, exactly like a blob evicted to save space, so
    /// the missing-media sweep stops asking for it. Always false outside a browser.
    fn web_defers_large(self: &Arc<Self>, reference: &str, bytes: u64) -> bool {
        if !cfg!(target_arch = "wasm32") {
            return false;
        }
        let asked = self.dyn_state.lock().web_large_asked.contains(reference);
        match Self::web_large_deferred(bytes, asked) {
            Some(bytes) => {
                self.mark_evicted(reference, bytes);
                self.emit_changed();
                true
            }
            None => false,
        }
    }

    /// In a browser, keep the media cache under [`Self::WEB_MEDIA_BUDGET_BYTES`]: the oldest blobs
    /// go first and become "Download" placeholders, exactly as a user-set storage limit does on
    /// the apps (nothing is lost — the relay still has them). Media touched in the last ten
    /// minutes is left alone, so what is on screen or being posted is never pulled out from under
    /// the page. A no-op everywhere else.
    pub(crate) fn enforce_web_media_budget(self: &Arc<Self>) {
        #[cfg(target_arch = "wasm32")]
        {
            {
                let mut st = self.dyn_state.lock();
                let now = now_ms();
                if st.limit_sweep_in_flight || now.saturating_sub(st.last_web_budget_sweep_ms) < 60_000 {
                    return;
                }
                st.last_web_budget_sweep_ms = now;
            }
            let mut pinned = self.pinned_names();
            pinned.extend(self.only_copy_names());
            let in_use = self.media_referenced_names();
            let (bytes, files, evict) =
                self.media.perform_size_sweep(Self::WEB_MEDIA_BUDGET_BYTES, &pinned, &in_use, 600);
            if files > 0 {
                for (name, b) in &evict {
                    self.mark_evicted(name, *b);
                }
                self.emit_changed();
                log::info!("web media budget: freed {bytes}B across {files} files");
            }
        }
    }

    /// Media refs any circle member flagged sensitive. Desktop has no on-device classifier (Apple's
    /// SCA has no equivalent here), so we author no flags — but we HONOR the federated ones, which is
    /// the whole point of `SensitiveFlag` riding the event log. See `apple/HavenApp/SensitiveContent.swift`.
    pub fn sensitive_refs(&self, circle_id: &str) -> Vec<String> {
        self.social.sensitive_refs(circle_id.to_string())
    }

    /// `retention_secs` = disappearing messages. Desktop passed a hard-coded `None` here, so a
    /// desktop user could not set one at all — the control simply did not exist on this platform,
    /// while Apple and Android both had it. (A disappearing post authored elsewhere always expired
    /// correctly here; it is only authoring that was missing.)
    pub fn post(self: &Arc<Self>, circle_id: String, body: String, media: Vec<String>, music: Option<TrackRefFfi>, mute_video: bool, retention_secs: Option<u64>) {
        self.post_at(circle_id, body, media, music, mute_video, retention_secs, now_ms());
    }

    /// Author ONE post with an explicit `created_at`, returning its event id (None if nothing was
    /// authored). `post` is this with the wall clock.
    fn post_at(self: &Arc<Self>, circle_id: String, body: String, media: Vec<String>, music: Option<TrackRefFfi>, mute_video: bool, retention_secs: Option<u64>, ts: u64) -> Option<String> {
        self.try_post_at(circle_id, body, media, music, mute_video, retention_secs, ts).ok().flatten()
    }

    /// [`Self::post_at`] that says why nothing was authored. `Ok(None)` is an empty post (nothing to
    /// author); `Err` is the core refusing it (not in the circle, no key yet).
    fn try_post_at(self: &Arc<Self>, circle_id: String, body: String, media: Vec<String>, music: Option<TrackRefFfi>, mute_video: bool, retention_secs: Option<u64>, ts: u64) -> std::result::Result<Option<String>, String> {
        let body = self.rewrite_emoji_body(&circle_id, body);
        if body.trim().is_empty() && media.is_empty() && music.is_none() {
            return Ok(None);
        }
        // The timestamp is hoisted so the engine-derived id of THIS post can be read back (ids are
        // content-addressed at author time) — the sealed banner's `p` tag. Apple FeedView parity.
        match self.social.post(circle_id.clone(), body.clone(), media.clone(), music, retention_secs, false, mute_video, ts) {
            Ok(env) => {
                let post_id = self.social.last_authored_event_id(circle_id.clone(), ts);
                self.announce_post(&circle_id, &env, post_id.clone(), &body, &media, false);
                self.upload_authored_media(circle_id, media);
                Ok(post_id)
            }
            Err(e) => {
                log::error!("post failed: {e}");
                Err(e.to_string())
            }
        }
    }

    /// Author one post at an EXPLICIT `created_at` and return its event id. Event ids are
    /// content-addressed (BLAKE3 of author, `created_at`, kind), so authoring the same post at the
    /// same `ts` a second time yields the same id, which every device folds into one item. The
    /// Haven agent relies on that to make a crash between "authored" and "recorded" harmless: it
    /// writes `ts` down first, and after a restart authors at that same `ts` again. The caller owns
    /// `ts` uniqueness (two different posts at one `ts` collide).
    pub fn post_with_ts(self: &Arc<Self>, circle_id: &str, body: String, media: Vec<String>, ts: u64) -> std::result::Result<String, String> {
        match self.try_post_at(circle_id.to_string(), body, media, None, false, None, ts)? {
            Some(id) => Ok(id),
            None => Err("nothing to post".into()),
        }
    }

    /// Write the engine's state to disk now (the normal path coalesces writes). The agent calls it
    /// after authoring and before it records a request as done.
    pub fn flush_state(&self) {
        self.persist();
    }

    /// The id of the post THIS device authored in `circle_id` at exactly `ts`, if it holds one.
    pub fn authored_post_id(&self, circle_id: &str, ts: u64) -> Option<String> {
        self.social.last_authored_event_id(circle_id.to_string(), ts)
    }

    /// Post the same content to several circles and remember the copies as one group, so a later
    /// edit of any copy reaches all of them. Media must already be re-sealed for every circle (the
    /// UI calls `media_reseal_for_circles` first). Each copy gets its own strictly increasing
    /// `created_at` — an event id is BLAKE3(author‖created_at‖kind), so identical bodies authored in
    /// the same millisecond would otherwise collide.
    pub fn post_multi(self: &Arc<Self>, circle_ids: Vec<String>, body: String, media: Vec<String>, music: Option<TrackRefFfi>, mute_video: bool, retention_secs: Option<u64>) {
        let mut members = Vec::new();
        for cid in circle_ids {
            let ts = {
                let mut last = self.last_post_ts.lock();
                let ts = now_ms().max(*last + 1);
                *last = ts;
                ts
            };
            if let Some(id) = self.post_at(cid.clone(), body.clone(), media.clone(), music.clone(), mute_video, retention_secs, ts) {
                members.push((cid, id));
            }
        }
        let mut g = self.post_groups.lock();
        if g.register(members) {
            if let Err(e) = g.save(&self.paths.post_groups_file()) {
                log::warn!("post groups save failed: {e}");
            }
        }
    }

    /// Author a post that came from an ARCHIVE IMPORT (Instagram et al) — silent by construction.
    ///
    /// An import republishes a whole back-catalogue at once: a 900-post Instagram archive would fire
    /// 900 lock-screen banners at every member. That is the one case where the content genuinely is
    /// not news — the owner is backfilling history that is often years old, not saying something just
    /// happened. So this passes NO banner, which `after_author` already turns into a bannerless
    /// content-available wake (the same property the 25-re-shares note above depends on): the event
    /// still delivers, still syncs, still reaches offline members through the mailbox.
    ///
    /// Deliberately a SEPARATE entry point rather than a `silent` flag on `post`: silence is a
    /// property of importing, not a mode the user can leave switched on, so no normal authoring path
    /// can reach it. Apple `FeedStore.postImported` / Android `HavenNet.postImported` parity.
    ///
    /// `created_at` is the ORIGINAL capture time in ms (Instagram exports SECONDS — multiply). The
    /// feed orders by it, so backdating is what slots an imported archive into history instead of
    /// heaping it at today's date.
    pub fn post_imported(self: &Arc<Self>, circle_id: String, body: String, media: Vec<String>,
                         music: Option<TrackRefFfi>, story: bool, created_at: u64) {
        if body.trim().is_empty() && media.is_empty() && music.is_none() {
            return;
        }
        match self.social.post(circle_id.clone(), body, media.clone(), music, None, story, false, created_at) {
            Ok(env) => {
                self.after_author_bulk(&circle_id, &env, None, None); // silent wake, coalesced write
                self.upload_authored_media(circle_id, media);
            }
            Err(e) => log::error!("imported post failed: {e}"),
        }
    }

    /// The UI always passes `DEFAULT_CIRCLE` (stories live in the personal circle); the circle is
    /// a parameter so the qa-cmd driver can honor an explicit `circle_id` (docs/QA.md).
    pub fn post_story(self: &Arc<Self>, circle_id: String, body: String, media: Option<String>, music: Option<TrackRefFfi>) {
        if body.trim().is_empty() && media.is_none() && music.is_none() {
            return;
        }
        let media_vec: Vec<String> = media.iter().cloned().collect();
        let ts = now_ms(); // hoisted for the `p` read-back (see `post`)
        match self.social.post(circle_id.clone(), body.clone(), media_vec.clone(), music, Some(86_400), true, false, ts) {
            Ok(env) => {
                let post_id = self.social.last_authored_event_id(circle_id.clone(), ts);
                self.announce_post(&circle_id, &env, post_id, &body, &media_vec, true);
                if media.is_some() {
                    self.upload_authored_media(circle_id, media_vec);
                }
            }
            Err(e) => log::error!("post_story failed: {e}"),
        }
    }

    pub fn comment(self: &Arc<Self>, circle_id: String, target: String, body: String) {
        if body.trim().is_empty() {
            return;
        }
        let body = self.rewrite_emoji_body(&circle_id, body);
        let banner = haven_p2p::pushbanner::for_comment(&body, &circle_id, &self.circle_name(&circle_id));
        if let Ok(env) = self.social.comment(circle_id.clone(), target.clone(), body, vec![], now_ms()) {
            // `p` = the PARENT post, so the tap opens the thread the comment landed on.
            self.after_author(&circle_id, &env, Some(banner), Some(target));
        }
    }

    /// A reply with attachments (a GIF, a photo). Text may be empty when there is media.
    pub fn comment_with_media(self: &Arc<Self>, circle_id: String, target: String, body: String, media: Vec<String>) {
        if body.trim().is_empty() && media.is_empty() {
            return;
        }
        let body = self.rewrite_emoji_body(&circle_id, body);
        let banner = haven_p2p::pushbanner::for_comment(&body, &circle_id, &self.circle_name(&circle_id));
        if let Ok(env) = self.social.comment(circle_id.clone(), target.clone(), body, media.clone(), now_ms()) {
            self.after_author_with_media(&circle_id, &env, Some(banner), Some(target), &media);
            self.upload_authored_media(circle_id, media);
        }
    }

    pub fn react(self: &Arc<Self>, circle_id: String, target: String, emoji: String) {
        let banner = haven_p2p::pushbanner::for_reaction(&emoji, &circle_id);
        if let Ok(env) = self.social.react(circle_id.clone(), target.clone(), emoji.clone(), now_ms()) {
            // `p` = the reacted post. A GIF reaction is a picture: the alert waits for that too.
            let gif: Vec<String> = reaction_gif(&emoji).into_iter().collect();
            self.after_author_with_media(&circle_id, &env, Some(banner), Some(target), &gif);
        }
    }

    /// Add a custom emoji (`:name:`) to the circle's shared set. `content_ref` is the media ref of
    /// the already-stored image. Anyone in the circle may add; the core refuses a bad name or an
    /// over-cap image, which comes back as the error string.
    pub fn add_emoji(
        self: &Arc<Self>,
        circle_id: String,
        name: String,
        content_ref: String,
        animated: bool,
        w: u32,
        h: u32,
        bytes: u64,
    ) -> Result<(), String> {
        let env = self
            .social
            .add_emoji(circle_id.clone(), name, content_ref, animated, w, h, bytes, now_ms())
            .map_err(|e| e.to_string())?;
        self.after_author(&circle_id, &env, None, None);
        Ok(())
    }

    /// Remove a custom emoji you added.
    pub fn remove_emoji(self: &Arc<Self>, circle_id: String, name: String) {
        if let Ok(env) = self.social.remove_emoji(circle_id.clone(), name, now_ms()) {
            self.after_author(&circle_id, &env, None, None);
        }
    }

    /// The circle's custom emoji set (sorted by name).
    pub fn circle_emoji(&self, circle_id: &str) -> Vec<haven_ffi::CircleEmojiFfi> {
        self.social.circle_emoji(circle_id.to_string())
    }

    /// `:name:` → `:name#ref8:` for every name in the circle's emoji set — the ONE rewrite every
    /// send path (posts, comments, messages, edits, the QA driver) goes through.
    pub fn rewrite_emoji_body(&self, circle_id: &str, body: String) -> String {
        if !body.contains(':') {
            return body;
        }
        let mut set: Vec<(String, String)> = self.circle_emoji(circle_id).into_iter().map(|e| (e.name, e.token)).collect();
        // A name the circle does not define may name a TRUSTED relay-pack emoji (circle set first).
        for pack in self.relay_emoji_packs().into_iter().filter(|p| p.trusted) {
            for e in pack.entries {
                if !set.iter().any(|(n, _)| *n == e.name) {
                    set.push((e.name, e.token));
                }
            }
        }
        crate::emojitext::rewrite_tokens(&body, &set)
    }

    fn relay_emoji_root(&self) -> String {
        self.paths.root.to_string_lossy().to_string()
    }

    fn relay_emoji_dir(&self) -> std::path::PathBuf {
        self.paths.root.join("relay-emoji")
    }

    /// Load the on-disk copy of the last refresh into the cache once per launch, so a relay that is
    /// offline still has its emoji. Never touches the network.
    fn relay_emoji_ensure_loaded(&self) {
        let root = self.relay_emoji_root();
        let need = crate::emojitext::with_relay_cache(&root, |s| !std::mem::replace(&mut s.loaded, true));
        if !need {
            return;
        }
        let Ok(raw) = std::fs::read(self.relay_emoji_dir().join("packs.json")) else { return };
        let Ok(rows) = serde_json::from_slice::<Vec<(String, String, Vec<u8>)>>(&raw) else { return };
        let mut p = self.prefs.lock();
        let restored = crate::relayemoji::PackCache::restore(rows, &mut p.relay_emoji_pins);
        crate::emojitext::with_relay_cache(&root, |s| s.cache = restored);
    }

    /// The relay packs as last verified, each with its trusted / verified / rejected state.
    pub fn relay_emoji_packs(&self) -> Vec<crate::relayemoji::PackRec> {
        self.relay_emoji_ensure_loaded();
        let pins = self.prefs.lock().relay_emoji_pins.clone();
        crate::emojitext::with_relay_cache(&self.relay_emoji_root(), |s| s.cache.view(&pins))
    }

    /// Every (relay, pack id) the cache knows — including one that never verified — with its
    /// refusal count, for the QA dump.
    pub fn relay_emoji_states(&self) -> Vec<(String, String, bool, u32)> {
        self.relay_emoji_ensure_loaded();
        crate::emojitext::with_relay_cache(&self.relay_emoji_root(), |s| {
            s.cache.states.iter().map(|st| (st.relay.clone(), st.id.clone(), st.verified, st.rejected)).collect()
        })
    }

    /// Ask every relay with an HTTP interface for its emoji packs, through the same signed relay GET
    /// the media fetch uses: `haven/emoji/index`, then each manifest, each verified against the pack
    /// id the index named (a refused manifest is counted and the last good pack kept; a pack the
    /// index stops listing is dropped). At most every 15 minutes unless `force`. The images of
    /// trusted packs are then fetched and hash-checked (bounded per refresh).
    pub async fn relay_emoji_refresh(self: &Arc<Self>, force: bool) -> Vec<crate::relayemoji::PackRec> {
        self.relay_emoji_ensure_loaded();
        let root = self.relay_emoji_root();
        let at = crate::emojitext::with_relay_cache(&root, |s| s.refreshed_at_ms);
        let now = now_ms();
        if !force && at != 0 && now.saturating_sub(at) < 15 * 60 * 1000 {
            return self.relay_emoji_packs();
        }
        let relays: Vec<String> = {
            let p = self.prefs.lock();
            p.relay_entries.iter().filter(|(_, e)| !e.http_urls.is_empty() && !e.http_token.is_empty()).map(|(h, _)| h.clone()).collect()
        };
        log::info!("relay emoji refresh: force={force} relays={}", relays.len());
        for relay in relays {
            // A relay that cannot be reached says nothing about its packs: change nothing.
            let Some(index) = self.http_get_from_relay(&relay, "haven/emoji/index").await else {
                let (held, tok) = {
                    let p = self.prefs.lock();
                    p.relay_entries.get(&relay).map(|e| (e.http_urls.clone(), !e.http_token.is_empty())).unwrap_or_default()
                };
                let state: Vec<String> = held.iter().map(|u| format!("{u}{}", if self.http_url_bad(u) { " [parked]" } else { "" })).collect();
                log::info!(
                    "relay emoji refresh: {} gave no index (unreachable, parked, refused or empty) — holds urls={:?} token={} reachable_now={}",
                    &relay[..relay.len().min(8)], state, tok, self.relay_http_reachable(&relay).is_some()
                );
                continue;
            };
            let ids = crate::relayemoji::parse_index(&index);
            log::info!("relay emoji refresh: {} lists {} pack(s)", &relay[..relay.len().min(8)], ids.len());
            crate::emojitext::with_relay_cache(&root, |s| s.cache.index_seen(&relay, &ids));
            for id in ids {
                let Some(bytes) = self.http_get_from_relay(&relay, &format!("haven/emoji/{id}")).await else {
                    log::info!("relay emoji refresh: {} manifest {id} not fetched", &relay[..relay.len().min(8)]);
                    continue;
                };
                let r = {
                    let mut p = self.prefs.lock();
                    let r = crate::emojitext::with_relay_cache(&root, |s| s.cache.offer(&relay, &id, &bytes, &mut p.relay_emoji_pins));
                    let _ = p.save(&self.paths);
                    r
                };
                if let Err(e) = r {
                    log::warn!("relay emoji pack {id} from {} refused: {e}", &relay[..relay.len().min(12)]);
                }
            }
        }
        let rows = crate::emojitext::with_relay_cache(&root, |s| s.cache.raw_rows());
        let _ = std::fs::create_dir_all(self.relay_emoji_dir());
        if let Ok(j) = serde_json::to_vec(&rows) {
            let _ = std::fs::write(self.relay_emoji_dir().join("packs.json"), j);
        }
        crate::emojitext::with_relay_cache(&root, |s| s.refreshed_at_ms = now);
        // Fetch and hash-check the images of trusted packs (a refusal marks the ref bad, never drawn).
        let mut budget = 64;
        for pack in self.relay_emoji_packs().into_iter().filter(|p| p.trusted) {
            for e in pack.entries.into_iter().filter(|e| !e.image_ok) {
                if budget == 0 {
                    break;
                }
                budget -= 1;
                let _ = self.relay_emoji_image(&e.content_ref).await;
            }
        }
        self.emit_changed();
        self.relay_emoji_packs()
    }

    /// Trust another pack id from `relay` (it replaces the pinned one).
    pub fn relay_emoji_trust(&self, relay: &str, pack_id: &str) {
        {
            let mut p = self.prefs.lock();
            crate::relayemoji::trust(&mut p.relay_emoji_pins, relay, pack_id);
            let _ = p.save(&self.paths);
        }
        self.emit_changed();
    }

    /// The bytes of a relay-pack image: from the on-disk cache, else fetched from the relay that
    /// lists it and checked against its ref before being cached. `None` = not available (yet), or
    /// the relay served bytes that do not hash to the ref — which is remembered, so the image is
    /// never drawn and never re-served.
    pub async fn relay_emoji_image(self: &Arc<Self>, content_ref: &str) -> Option<Vec<u8>> {
        if !crate::relayemoji::ref_is_file_safe(content_ref) {
            return None;
        }
        let root = self.relay_emoji_root();
        self.relay_emoji_ensure_loaded();
        if crate::emojitext::with_relay_cache(&root, |s| s.cache.image_known_bad(content_ref)) {
            return None;
        }
        let cache = self.relay_emoji_dir().join("img").join(content_ref);
        if let Ok(b) = std::fs::read(&cache) {
            if crate::relayemoji::image_ok(&b, content_ref) {
                crate::emojitext::with_relay_cache(&root, |s| s.cache.image_checked(content_ref, true));
                return Some(b);
            }
        }
        let (relay, id) = self
            .relay_emoji_packs()
            .into_iter()
            .find(|p| p.entries.iter().any(|e| e.content_ref == content_ref))
            .map(|p| (p.relay, p.id))?;
        let bytes = self.http_get_from_relay(&relay, &crate::relayemoji::image_key(&id, content_ref)).await?;
        let ok = crate::relayemoji::image_ok(&bytes, content_ref);
        crate::emojitext::with_relay_cache(&root, |s| s.cache.image_checked(content_ref, ok));
        if !ok {
            log::warn!("relay emoji image {} failed verification", &content_ref[..content_ref.len().min(12)]);
            return None;
        }
        let _ = std::fs::create_dir_all(cache.parent()?);
        let _ = std::fs::write(&cache, &bytes);
        Some(bytes)
    }

    /// Store an emoji image (already downscaled by the UI, or raw from the QA driver) and add it to
    /// the circle's set. Sniffs the bytes (never trusts a file name or MIME type), enforces the
    /// size/shape caps and the name rules, seals the image as circle media, authors `EmojiAdd` and
    /// uploads the image so other members can fetch it.
    pub fn emoji_add_image(self: &Arc<Self>, circle_id: String, name: String, bytes: Vec<u8>) -> Result<(), String> {
        let info = haven_p2p::emoji::sniff_image(&bytes).ok_or("not a PNG, GIF, WebP or JPEG image")?;
        if !haven_p2p::emoji::valid_name(&name) {
            return Err("name must be 1-32 characters of a-z, 0-9, _ or -".into());
        }
        let cap = if info.animated { haven_p2p::emoji::MAX_EMOJI_ANIMATED_BYTES } else { haven_p2p::emoji::MAX_EMOJI_STATIC_BYTES };
        let edge = haven_p2p::emoji::MAX_EMOJI_EDGE_PX;
        if bytes.len() as u64 > cap || info.w == 0 || info.h == 0 || info.w > edge || info.h > edge {
            return Err(if info.animated {
                "animated emoji must be at most 256x256 px and 2 MB".into()
            } else {
                "emoji must be at most 256x256 px and 256 KB".into()
            });
        }
        if let Some(existing) = self.circle_emoji(&circle_id).into_iter().find(|e| e.name == name) {
            if existing.author != self.node_id_hex() {
                return Err("that name is already taken in this circle".into());
            }
        }
        let n = bytes.len() as u64;
        let content_ref = self.add_local_media(&circle_id, &bytes, false);
        self.add_emoji(circle_id.clone(), name, content_ref.clone(), info.animated, info.w, info.h, n)?;
        self.upload_authored_media(circle_id, vec![content_ref]);
        Ok(())
    }

    /// Stage a GIF / animated image for a post, comment, message or reaction: sniff it, enforce
    /// `cap` bytes, seal it as circle media. Returns `(ref, animated, bytes)`. The QA dump's
    /// `last_gif` records the outcome whether or not it was accepted.
    pub fn stage_gif(self: &Arc<Self>, circle_id: &str, bytes: &[u8], cap: u64) -> Result<(String, bool, u64), String> {
        let n = bytes.len() as u64;
        let info = haven_p2p::emoji::sniff_image(bytes);
        let animated = info.map(|i| i.animated).unwrap_or(false);
        let refuse = |why: &str| -> Result<(String, bool, u64), String> {
            crate::emojitext::set_last_gif(&self.relay_emoji_root(), Some((animated, n, false)));
            Err(why.to_string())
        };
        if info.is_none() {
            return refuse("not a PNG, GIF, WebP or JPEG image");
        }
        if n > cap {
            return refuse(&format!("that image is over the {} MB limit", cap / (1024 * 1024)));
        }
        let r = self.add_local_media(circle_id, bytes, false);
        crate::emojitext::set_last_gif(&self.relay_emoji_root(), Some((animated, n, true)));
        Ok((r, animated, n))
    }

    /// React to `target` with a GIF (`gif:<ref>`): at most 2 MB, sealed as circle media and uploaded
    /// so the other members can fetch it for the chip.
    pub fn gif_react(self: &Arc<Self>, circle_id: String, target: String, bytes: Vec<u8>) -> Result<(), String> {
        let (r, animated, _) = self.stage_gif(&circle_id, &bytes, haven_p2p::emoji::MAX_GIF_REACTION_BYTES)?;
        if !animated {
            return Err("a GIF reaction needs an animated image".into());
        }
        let emoji = format!("gif:{r}");
        if !haven_p2p::emoji::valid_reaction(&emoji) {
            return Err("that image cannot be used as a reaction".into());
        }
        self.upload_authored_media(circle_id.clone(), vec![r]);
        self.react(circle_id, target, emoji);
        Ok(())
    }

    /// What the webview's animation controller last reported (playing / resting / peak large).
    pub fn set_emoji_motion_report(&self, playing: u32, resting: u32, max_playing_large: u32) {
        crate::emojitext::set_motion_report(&self.relay_emoji_root(), crate::emojitext::MotionReport { playing, resting, max_playing_large });
    }

    /// Settings → Motion: `"auto"` | `"tap"` | `"never"`.
    pub fn motion_mode(&self) -> String {
        crate::emojitext::normalize_motion(self.prefs.lock().motion_mode.as_deref().unwrap_or("auto")).to_string()
    }

    pub fn set_motion_mode(&self, mode: &str) {
        let m = crate::emojitext::normalize_motion(mode);
        {
            let mut p = self.prefs.lock();
            p.motion_mode = Some(m.into());
            let _ = p.save(&self.paths);
        }
        crate::emojitext::reset_motion_peak(&self.relay_emoji_root());
        self.emit_changed();
    }

    /// The QA dump's `emoji` section (docs/GIFS-AND-CUSTOM-EMOJI.md, "Soren QA coverage"): the
    /// circle sets, how many `:name#ref8:` tokens in posts / comments / messages resolve, the
    /// reaction chips by kind, the motion state the webview last reported, and the last staged GIF.
    pub fn emoji_qa_section(&self) -> serde_json::Value {
        use serde_json::json;
        let circles = self.feed_circles();
        let mut set: Vec<(String, String, bool, u64)> = Vec::new();
        let mut known: Vec<String> = Vec::new();
        for c in &circles {
            for e in self.circle_emoji(&c.id) {
                known.push(e.token.clone());
                if !set.iter().any(|(n, r, ..)| *n == e.name && *r == e.content_ref) {
                    set.push((e.name, e.content_ref, e.animated, e.bytes));
                }
            }
        }
        set.sort();
        // Trusted relay-pack emoji resolve exactly like circle ones.
        let relay_view = self.relay_emoji_packs();
        for p in relay_view.iter().filter(|p| p.trusted) {
            known.extend(p.entries.iter().map(|e| e.token.clone()));
        }
        let relay_packs: Vec<serde_json::Value> = self
            .relay_emoji_states()
            .into_iter()
            .map(|(relay, id, verified, rejected)| {
                let rec = relay_view.iter().find(|p| p.relay == relay && p.id == id);
                json!({
                    "relay": relay, "id": id,
                    "name": rec.map(|p| p.name.clone()).unwrap_or_default(),
                    "rev": rec.map(|p| p.rev).unwrap_or(0),
                    "verified": verified, "rejected": rejected,
                    "entries": rec.map(|p| p.entries.iter().map(|e| json!({
                        "name": e.name, "ref": e.content_ref, "animated": e.animated, "image_ok": e.image_ok,
                    })).collect::<Vec<_>>()).unwrap_or_default(),
                })
            })
            .collect();
        let mut texts: Vec<String> = Vec::new();
        let mut reactions: Vec<String> = Vec::new();
        for c in &circles {
            for it in self.feed(&c.id) {
                texts.push(it.body.clone());
                reactions.extend(it.reactions.iter().map(|r| r.emoji.clone()));
                for cm in &it.comments {
                    texts.push(cm.body.clone());
                    reactions.extend(cm.reactions.iter().map(|r| r.emoji.clone()));
                }
            }
        }
        for (cid, ..) in self.dm_threads() {
            for m in self.messages(&cid) {
                texts.push(m.body.clone());
                reactions.extend(m.reactions.iter().map(|r| r.emoji.clone()));
            }
        }
        let (resolved, unresolved) = crate::emojitext::count_tokens(texts.iter().map(String::as_str), &known);
        let (e, c, g) = crate::emojitext::count_chips(reactions.iter().map(String::as_str));
        let m = crate::emojitext::motion_report(&self.relay_emoji_root());
        let last = crate::emojitext::last_gif(&self.relay_emoji_root());
        json!({
            "circle_set": set.iter().map(|(n, r, a, b)| json!({ "name": n, "ref": r, "animated": a, "bytes": b })).collect::<Vec<_>>(),
            "inline": { "resolved": resolved, "unresolved": unresolved },
            "reaction_chips": { "emoji": e, "custom": c, "gif": g },
            "motion": { "mode": self.motion_mode(), "playing": m.playing, "resting": m.resting, "max_playing_large": m.max_playing_large },
            "relay_packs": relay_packs,
            "last_gif": match last {
                Some((animated, bytes, attached)) => json!({ "animated": animated, "bytes": bytes, "attached": attached }),
                None => json!({ "animated": false, "bytes": 0, "attached": false }),
            },
        })
    }

    pub fn unreact(self: &Arc<Self>, circle_id: String, target: String, emoji: String) {
        if let Ok(env) = self.social.unreact(circle_id.clone(), target, emoji, now_ms()) {
            self.after_author(&circle_id, &env, None, None); // taking a reaction back is not news
        }
    }

    /// Edit your own post, comment or message.
    ///
    /// An Edit carries a FULL media array and the reducer REPLACES with it (`EventKind::Edit` in
    /// haven-p2p `social.rs` — `it.media = media.clone()`, pinned by tests there). It is not a patch.
    /// This used to pass `vec![], None` unconditionally, and BOTH UI call sites used it, so fixing a
    /// typo in a caption silently detached every photo and song from that item for the whole circle.
    ///
    /// Two belts, because this failure is silent and permanent from the member's side:
    ///  - callers pass the item's current attachments explicitly (`Some(...)`), which is what the
    ///    feed and DM editors now do; and
    ///  - `None` does NOT mean "strip" — it means "look them up", so a future caller that forgets
    ///    the argument entirely still cannot destroy anyone's media.
    pub fn edit_post(
        self: &Arc<Self>,
        circle_id: String,
        target: String,
        body: String,
        media: Option<Vec<String>>,
        music: Option<TrackRefFfi>,
        // None = keep whatever the post already had. Passing an explicit media array used to force
        // this to false, so editing a caption silently un-muted the post's video for the whole
        // circle — a setting the author chose, changed by an edit that never mentioned it.
        mute_video: Option<bool>,
    ) -> Result<(), String> {
        let body = self.rewrite_emoji_body(&circle_id, body);
        // `reoptimize_targets` lists every one of my items that carries media (it is NOT filtered to
        // oversized ones — that happens later), so "absent" genuinely means "carries none".
        let looked_up = self
            .reoptimize_targets()
            .into_iter()
            .find(|t| t.circle_id == circle_id && t.event_id == target);
        let (media, music, mute_video) = match (media, looked_up) {
            (Some(m), found) => {
                let carried = found.as_ref().map(|t| t.mute_video).unwrap_or(false);
                (m, music.or_else(|| found.and_then(|t| t.music)), mute_video.unwrap_or(carried))
            }
            (None, Some(t)) => {
                let carried = t.mute_video;
                (t.media, t.music, mute_video.unwrap_or(carried))
            }
            (None, None) => (vec![], None, mute_video.unwrap_or(false)),
        };
        let group = {
            let g = self.post_groups.lock();
            let circles = g.circle_set(&circle_id, &target);
            let live = g.live_siblings(&circle_id, &target, |c| self.social.circles().iter().any(|x| x.id == c));
            (circles, live)
        };
        let (group_circles, siblings) = group;
        match self.social.edit(circle_id.clone(), target.clone(), body.clone(), media.clone(), music.clone(), mute_video, now_ms()) {
            Ok(env) => {
                self.after_author(&circle_id, &env, None, None); // edits keep their place — no banner
                // Multi-circle post: author the SAME edit into every other copy. Best-effort — one
                // failing circle never stops the rest, and the edit above already succeeded.
                if !siblings.is_empty() {
                    if !media.is_empty() {
                        if let Err(e) = self.reseal_media_for_circles(&circle_id, &media, &group_circles) {
                            log::warn!("multi-circle edit: {e}; skipping sibling copies");
                            return Ok(());
                        }
                    }
                    for (cid, eid) in siblings {
                        match self.social.edit(cid.clone(), eid, body.clone(), media.clone(), music.clone(), mute_video, now_ms()) {
                            Ok(env) => self.after_author(&cid, &env, None, None),
                            Err(e) => log::warn!("multi-circle edit: sibling {cid} failed: {e}"),
                        }
                    }
                    self.upload_authored_media(circle_id.clone(), media);
                }
                Ok(())
            }
            // Surfaced rather than swallowed. An edit that fails looked EXACTLY like one that
            // worked — the dialog closed either way — so a save that did nothing was indis-
            // tinguishable from a save that did. The caller toasts this.
            Err(e) => {
                log::error!("edit_post failed: {e}");
                Err(format!("{e}"))
            }
        }
    }

    /// Someone asked for the page of MY history older than their cursor. Answer with ordinary EVENT
    /// frames — `sync_envelopes_page` re-seals only what I authored, so authorship is unchanged.
    fn handle_history_request(self: &Arc<Self>, body: &[u8]) {
        let Some((requester, before_ms, cid)) = wire::parse_history_req(body) else { return };
        // Members only. The reply is sealed to the circle epoch regardless, so a stranger could not
        // open it — but there is no reason to spend the sealing on them, and an unbounded
        // stranger-triggered re-seal is a free CPU drain.
        if !self.contacts().iter().any(|c| c.id_hex.eq_ignore_ascii_case(&requester)) {
            return;
        }
        let page = self.social.sync_envelopes_page(cid.clone(), before_ms, wire::HISTORY_PAGE);
        self.durable_key_state();
        log::info!("history: serving {} envelopes before {} in {}", page.len(), before_ms, cid);
        for env in page {
            self.send_frame(wire::EVENT, &wire::event_payload(&cid, &env), &requester);
        }
    }

    /// Ask this circle's members for the page of history older than the oldest post we hold.
    ///
    /// Idempotent per cursor: asking again only happens once an older page has actually arrived and
    /// moved it. If nobody answers, the periodic full re-send still reconciles.
    pub fn request_older_history(self: &Arc<Self>, circle_id: String, oldest_created_at: u64) {
        if oldest_created_at == 0 {
            return;
        }
        {
            let mut asked = self.history_asked_before.lock();
            if asked.get(&circle_id) == Some(&oldest_created_at) {
                return;
            }
            asked.insert(circle_id.clone(), oldest_created_at);
        }
        let me = self.social.my_node_hex();
        let payload = wire::history_req_payload(&me, oldest_created_at, &circle_id);
        for c in self.contacts() {
            self.send_frame(wire::HISTORY_REQ, &payload, &c.id_hex);
        }
        log::info!("history: asked for the page before {} in {}", oldest_created_at, circle_id);
    }

    /// Withdraw posts this device published more than once, keeping the oldest of each — the repair
    /// for an archive imported twice. Parity with iOS `sweepDuplicateImports` and Android
    /// `sweepDuplicateImportsOnce`, and it MUST agree with them: all three sweep the same circle, so
    /// a rule that differs would have one device withdrawing posts another keeps.
    ///
    /// The key is what an import cannot change — the backdated capture time, the caption, and how
    /// many items the post carries. Deliberately NOT the media refs: the importer re-encodes what it
    /// stages and re-encoding is not reproducible, so the same photo gets a different content hash on
    /// the second run. That is what made the first version of this find nothing at all.
    ///
    /// Desktop has no perceptual hash yet, so it uses the caption+count fallback that the other two
    /// use when a picture cannot be read — strictly more conservative: it merges less, never more.
    pub fn sweep_duplicate_imports(self: &Arc<Self>, circle_id: &str) -> usize {
        let mut mine: Vec<FeedItemFfi> = self
            .feed(circle_id)
            .into_iter()
            .filter(|i| i.is_me && !i.unsent && !i.story)
            .collect();
        mine.sort_by_key(|i| i.created_at);
        let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();
        let mut doomed: Vec<String> = vec![];
        for item in &mine {
            let count = haven_p2p::mediavariants::display_refs(&item.media).len();
            if count == 0 {
                continue; // text-only: the key is weakest exactly where a repeat may be deliberate
            }
            let caption = item.body.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase();
            let signature = format!("{}|{}|{}", item.created_at, count, caption);
            if !seen.insert(signature) {
                doomed.push(item.id.clone());
            }
        }
        if doomed.is_empty() {
            log::info!("dedupe: nothing duplicated across {} of my posts", mine.len());
            return 0;
        }
        log::info!("dedupe: withdrawing {} duplicate posts of {}", doomed.len(), mine.len());
        for id in &doomed {
            self.clone().unsend_post(circle_id.to_string(), id.clone());
        }
        doomed.len()
    }

    pub fn unsend_post(self: &Arc<Self>, circle_id: String, target: String) {
        self.drop_held(&target); // never announce what I have taken back
        if let Ok(env) = self.social.unsend(circle_id.clone(), target, now_ms()) {
            self.after_author(&circle_id, &env, None, None);
        }
    }

    // ---- reports (decentralized moderation) -----------------------------------------------

    /// File a report against event `target`: seal + broadcast it to the whole circle (every member
    /// sees it and acts with the power they already hold) and append a content-free entry to the
    /// developer ledger. Returns the reported author's FULL node hex — resolved by the core from
    /// the event log — so the caller can offer block-in-the-same-motion. The caller hides the post
    /// locally (the reporter never sees it again).
    pub fn report(self: &Arc<Self>, circle_id: String, target: String, reason: String, comment: String) -> Option<String> {
        match self.social.report(circle_id.clone(), target.clone(), reason.clone(), comment, now_ms()) {
            Ok(env) => {
                self.after_author(&circle_id, &env, None, None);
                let author = self
                    .social
                    .reports(circle_id)
                    .into_iter()
                    .find(|r| r.target == target)
                    .map(|r| r.author);
                self.moderation_report(author.clone().unwrap_or_default(), reason);
                author
            }
            Err(e) => {
                log::error!("report failed: {e}");
                None
            }
        }
    }

    /// Every report filed in this circle (by any member), straight from the core event log.
    pub fn reports(&self, circle_id: &str) -> Vec<haven_ffi::ReportFfi> {
        self.social.reports(circle_id.to_string())
    }

    /// Fire-and-forget, content-free entry to the developer moderation ledger on the push Worker
    /// (App Review 1.2 parity with Apple/Android): subject × action × offense category — opaque
    /// node hexes only, never content. Free-text comments stay sealed to the circle.
    ///
    /// Only an explicit REPORT comes here (audit F1). **Blocking never touches the network**: it is
    /// a private, local decision to stop seeing someone, and it stays on the device. `action` is
    /// report-only server-side, so a block is unrepresentable here by construction.
    fn moderation_report(&self, subject: String, reason: String) {
        // The moderation flag is signed with the account identity key. A seedless device holds no
        // account seed, so it can't sign one (the primary owns this, like push registration — S6).
        let Some(seed) = self.seed else { return };
        let Some(body) = flag_body(&seed, &subject, &reason, now_ms() / 1000) else {
            return;
        };
        if crate::netgate::offline() {
            return;   // HAVEN_NO_NET: no ledger row leaves the harness
        }
        let http = self.http.clone();
        crate::rt::spawn(async move {
            // Manual JSON body — this crate's reqwest is built without the `json` feature
            // (default-features = false), which is what broke the beta.30 release build.
            let _ = http
                .post(format!("{PUSH_RELAY}/flag"))
                .header("content-type", "application/json")
                .timeout(std::time::Duration::from_secs(15))
                .body(body.to_string())
                .send()
                .await;
        });
    }

    /// Persist, bump the UI, and broadcast a freshly-authored sealed envelope to members.
    ///
    /// `banner` is the lock-screen copy each recipient's device shows after decrypting the sealed
    /// notification — decided HERE at send time, sealed+SIGNED per recipient, forwarded blind by
    /// the push Worker (it never sees plaintext). `None` is SILENT: the event still delivers and
    /// syncs, but nobody's phone banners (re-optimize republishes / edits / unsends / un-reacts —
    /// content nobody just wrote). Mirrors iOS `broadcastEvent(_:banner:silent:)`.
    ///
    /// `post_id` is the banner's `p` deep-link tag — the authored post's engine-derived id (read
    /// back via `last_authored_event_id`, Apple parity) or the reaction/comment's PARENT post — so
    /// the recipient's tap opens THAT item. Best-effort: `None` keeps the legacy circle route.
    /// `bulk` = one of MANY posts authored back to back (an archive import).
    ///
    /// Two things that are right for one post are ruinous three hundred times over:
    ///
    ///   `persist()` serialises the ENTIRE engine state and writes it. Per post that is O(n^2)
    ///   across an import — by the last one it re-writes all 372 posts' worth of state, having
    ///   already done so 371 times. That is the work that made the window beachball.
    ///
    ///   `emit_changed()` tells the webview to rebuild the feed. Per post that is 372 rebuilds
    ///   racing the user's own scrolling and clicking.
    ///
    /// Bulk coalesces the write and leaves the UI nudge to the importer, which throttles it. Safe
    /// because the importer checkpoints separately: a crash between writes costs at most the last
    /// couple of seconds, and re-authored events dedupe by id.
    fn after_author(
        self: &Arc<Self>,
        circle_id: &str,
        env: &[u8],
        banner: Option<haven_p2p::pushbanner::BannerCopy>,
        post_id: Option<String>,
    ) {
        self.after_author_inner(circle_id, env, banner, post_id, &[], false)
    }

    /// [`Self::after_author`] for something that shows media: friends are alerted once there is
    /// something of it to look at (`alerthold.rs`).
    fn after_author_with_media(
        self: &Arc<Self>,
        circle_id: &str,
        env: &[u8],
        banner: Option<haven_p2p::pushbanner::BannerCopy>,
        post_id: Option<String>,
        media: &[String],
    ) {
        self.after_author_inner(circle_id, env, banner, post_id, media, false)
    }

    fn after_author_bulk(
        self: &Arc<Self>,
        circle_id: &str,
        env: &[u8],
        banner: Option<haven_p2p::pushbanner::BannerCopy>,
        post_id: Option<String>,
    ) {
        self.after_author_inner(circle_id, env, banner, post_id, &[], true)
    }

    fn after_author_inner(
        self: &Arc<Self>,
        circle_id: &str,
        env: &[u8],
        banner: Option<haven_p2p::pushbanner::BannerCopy>,
        post_id: Option<String>,
        media: &[String],
        bulk: bool,
    ) {
        self.bump_activity(); // I just posted/messaged → keep sync tight
        if bulk {
            self.persist_coalesced();
        } else {
            self.persist();
            self.emit_changed();
        }
        let payload = wire::event_payload(circle_id, env);
        let members = self.social.contact_node_ids(circle_id.to_string());
        for id_hex in &members {
            self.send_frame(wire::EVENT, &payload, id_hex);
        }
        // My own sleeping devices ingest the inline event without a mailbox round-trip. No alert: silent.
        let event_b64 = base64::engine::general_purpose::STANDARD.encode(env);
        self.push_wake(&self.node_id_hex(), None, Some(event_b64.clone()), true);
        // Push leg for everyone else: a blind wake per member so their PHONES banner / fetch even when
        // no live path is up. It waits until the event is in the mailbox, so the alert never sounds
        // before there is something to open (`alerthold.rs`).
        let landed = Arc::new(tokio::sync::Notify::new());
        {
            let me = self.clone();
            let cid = circle_id.to_string();
            let mailbox_key = Self::mailbox_key(circle_id, env);
            // Only what this device can upload: a blob it does not hold will never land.
            let mut looks = alerthold::first_looks(media);
            looks.retain(|any| any.iter().any(|r| self.media.has(r)));
            let landed = landed.clone();
            crate::rt::spawn(async move {
                me.hold_alert(&cid, landed, looks).await;
                me.wake_members(&cid, &members, banner, post_id, &mailbox_key, &event_b64);
            });
        }
        // Hand it to MY other devices too while they're online. contact_node_ids deliberately
        // excludes us, so before this a post authored here only reached my other devices via their
        // mailbox poll — the send-path half of the same cross-device gap the receive path had.
        // Strictly an optimisation: the upload_event below is unconditional and stays what a
        // sleeping / not-yet-linked device gets. iOS/Android parity.
        self.live_deliver_to_my_devices(wire::EVENT, &payload);
        let me = self.clone();
        let cid = circle_id.to_string();
        let env = env.to_vec();
        crate::rt::spawn(async move {
            // The epoch HEAD (roster + current key commit) rides along with every authored event:
            // a relay-only peer could otherwise pull the event long before the commit that opens it
            // (it would sit in their pending-epoch buffer until the next full backfill). Cheap —
            // the commit is cached until the epoch/recipient set changes, and the persisted
            // seen-set dedupes the re-upload. iOS/Android parity.
            //
            // RETRY until the envelope actually LANDS somewhere durable (field bug: one failed
            // attempt — every relay in backoff, or a marked-bad URL — stranded the event until the
            // next launch's backfill; the author had to restart the app for peers to see it).
            // Quick tries for the first few minutes, then one every five minutes for a day (offline, a relay
            // that is down): the next full catch-up is the daily one or the one after a restart, and until
            // then the post is on this device only. Every attempt is idempotent (content-addressed keys +
            // per-(relay,key) seen skip).
            let mut tries = 0;
            loop {
                let mut ok = true;
                let heads = me.social.export_epoch_head(cid.clone());
                me.durable_key_state();
                for head in heads {
                    ok &= me.upload_event_now(&cid, &head).await;
                }
                let in_mailbox = me.upload_event_now(&cid, &env).await;
                if in_mailbox {
                    landed.notify_one();
                }
                ok &= in_mailbox;
                me.flush_seen_mailbox();
                if ok {
                    break;
                }
                let here = me.social.circles().iter().any(|c| c.id == cid);
                let Some(secs) = authored_retry_secs(tries).filter(|_| here) else {
                    log::info!("upload_event: giving up live retries for an authored event in {} — daily backfill will carry it", &cid.chars().take(16).collect::<String>());
                    break;
                };
                tries += 1;
                crate::rt::sleep(std::time::Duration::from_secs(secs)).await;
            }
        });
    }

    /// Wake every member about something I authored: the banner sealed+SIGNED to each of them, or a
    /// silent wake when there is none.
    fn wake_members(
        &self,
        circle_id: &str,
        members: &[String],
        banner: Option<haven_p2p::pushbanner::BannerCopy>,
        post_id: Option<String>,
        mailbox_key: &str,
        event_b64: &str,
    ) {
        let notif_json: Option<Vec<u8>> = banner.map(|b| {
            let my_name = self.prefs.lock().profile.name.clone();
            let title = if my_name.is_empty() { "Someone".to_string() } else { my_name };
            // `{t,b,bp,c,k,e?,p?,mk}`: the cross-platform sealed-banner wire (Apple PushBanner.jsonObject).
            let mut o = serde_json::json!({
                "t": title, "b": b.body, "bp": b.private_body, "c": circle_id, "k": b.kind,
                // Send time (unix ms): lets a receiving extension refuse a copy replayed much later.
                "ts": now_ms(),
                // Where the event is in the mailbox, inside the seal: an iPhone fetches it before the
                // banner shows. Without it a banner from here had nothing to fetch first.
                "mk": mailbox_key,
            });
            if let Some(e) = &b.emoji {
                o["e"] = e.clone().into();
            }
            if let Some(p) = post_id.as_ref().filter(|p| !p.is_empty()) {
                o["p"] = p.clone().into();
            }
            serde_json::to_vec(&o).unwrap_or_default()
        });
        for member in members {
            let sealed = notif_json.as_ref().filter(|j| !j.is_empty()).and_then(|j| {
                self.social.seal_signed_notification(member.clone(), j.clone()).ok()
            });
            let silent = sealed.is_none();
            self.push_wake(
                member,
                sealed.map(|sd| base64::engine::general_purpose::STANDARD.encode(sd)),
                Some(event_b64.to_string()),
                silent,
            );
        }
    }

    /// The first half of announcing a held post: my own devices get it, friends do not.
    pub(super) fn send_to_my_own_devices_only(self: &Arc<Self>, circle_id: &str, env: &[u8]) {
        self.bump_activity();
        self.persist();
        self.emit_changed();
        self.push_wake(&self.node_id_hex(), None, Some(base64::engine::general_purpose::STANDARD.encode(env)), true);
        self.live_deliver_to_my_devices(wire::EVENT, &wire::event_payload(circle_id, env));
        let me = self.clone();
        let cid = circle_id.to_string();
        crate::rt::spawn(async move {
            // The keys that will open it can go up now: they say nothing about the post.
            let heads = me.social.export_epoch_head(cid.clone());
            me.durable_key_state();
            for head in heads {
                me.upload_event(&cid, &head).await;
            }
            me.flush_seen_mailbox();
        });
    }

    // ---- DMs ----------------------------------------------------------------------------

    pub fn dm_circle_id(&self, id_hex: &str) -> String {
        let mut pair = [self.node_id_hex(), id_hex.to_string()];
        pair.sort();
        format!("dm:{}-{}", pair[0], pair[1])
    }

    fn dm_allows(circle_id: &str, node_hex: &str) -> bool {
        // 2+ members so group DMs are admitted too; the sender must be one of the encoded members.
        let parts: Vec<&str> = circle_id.trim_start_matches("dm:").split('-').collect();
        parts.len() >= 2 && parts.contains(&node_hex)
    }

    /// Deterministic GROUP-DM circle id — sorted node ids of every member (me + others).
    pub fn group_dm_circle_id(&self, other_hexes: &[String]) -> String {
        let mut all: Vec<String> = other_hexes.iter().map(|h| h.to_lowercase()).collect();
        all.push(self.node_id_hex());
        all.sort();
        all.dedup();
        format!("dm:{}", all.join("-"))
    }

    /// Materialize a `dm:` thread this device doesn't hold yet when a LIVE-delivered event names
    /// it (see `handle_event`). The id is deterministic and names its participants, so this only
    /// fires when it names MY account and every OTHER participant is an existing CONTACT — the
    /// own-device echo and a friend's first DM both qualify; a stranger's id never does. The
    /// envelope still has to open/verify inside `receive`, so nothing is admitted that a (much
    /// slower) self-sync apply wouldn't have admitted anyway. Deliberately NO hello: the thread
    /// demonstrably exists on the sender's side already — this only creates the local circle,
    /// wires it to the active relays so the next mailbox poll covers it, and lets my own devices
    /// learn it over self-sync.
    fn adopt_unknown_dm_circle(self: &Arc<Self>, circle_id: &str) {
        if !circle_id.starts_with("dm:") {
            return;
        }
        if self.social.circles().iter().any(|c| c.id == circle_id) {
            return;
        }
        let me = self.node_id_hex().to_lowercase();
        let parts: Vec<String> =
            circle_id.trim_start_matches("dm:").split('-').map(str::to_lowercase).collect();
        if parts.len() < 2
            || parts.iter().any(|p| p.len() != 64 || !p.bytes().all(|b| b.is_ascii_hexdigit()))
            || !parts.contains(&me)
        {
            return;
        }
        let contacts = self.contacts();
        let mut members: Vec<(String, String)> = Vec::new(); // (hex, display name)
        for p in parts.iter().filter(|p| **p != me) {
            match contacts.iter().find(|c| c.id_hex.eq_ignore_ascii_case(p)) {
                Some(c) => members.push((p.clone(), c.name.clone())),
                None => return, // a non-contact participant → not ours to open
            }
        }
        if members.is_empty() {
            return;
        }
        let title = members.iter().map(|(_, n)| n.clone()).collect::<Vec<_>>().join(", ");
        self.social.create_circle(circle_id.to_string(), title);
        for (hex, _) in &members {
            let _ = self.social.add_existing_to_circle(circle_id.to_string(), hex.clone());
        }
        self.pin_dm_authority(circle_id);
        self.ensure_relay_scope(circle_id);
        {
            let mut p = self.prefs.lock();
            // A DM's relays: every known relay EXCEPT a friend's who is not a party to this thread — the
            // DM's mailbox must not land on a third friend's relay.
            let actives: Vec<String> = p
                .all_active_relay_hexes()
                .into_iter()
                .filter(|h| p.relay_scope.inherits(circle_id, h))
                .collect();
            let list = p.relays.entry(circle_id.to_string()).or_default();
            for hex in actives {
                if !list.contains(&hex) {
                    list.push(hex);
                }
            }
            let _ = p.save(&self.paths);
        }
        self.persist();
        self.nudge_self_sync(); // my other devices learn the thread on the next pass
        log::info!(
            "adopted live-delivered DM thread {}… ({} member(s))",
            &circle_id.chars().take(20).collect::<String>(),
            members.len()
        );
    }

    pub fn start_dm(self: &Arc<Self>, contact_id_hex: String, contact_name: String) -> String {
        let id = self.dm_circle_id(&contact_id_hex);
        self.social.create_circle(id.clone(), contact_name);
        let _ = self.social.add_existing_to_circle(id.clone(), contact_id_hex.clone());
        self.pin_dm_authority(&id); // §5 live-lane + §2 deterministic creator pin
        self.persist();
        self.nudge_self_sync(); // the new thread's `circle:` record rides a prompt pass
        self.send_hello(&id, &contact_id_hex);
        id
    }

    /// Open (or create) a GROUP DM with 2+ contacts (each `(id_hex, name)`); returns the dm circle id.
    pub fn start_group_dm(self: &Arc<Self>, members: Vec<(String, String)>) -> String {
        if members.len() == 1 {
            return self.start_dm(members[0].0.clone(), members[0].1.clone());
        }
        let hexes: Vec<String> = members.iter().map(|(h, _)| h.clone()).collect();
        let id = self.group_dm_circle_id(&hexes);
        let title = members.iter().map(|(_, n)| n.clone()).collect::<Vec<_>>().join(", ");
        self.social.create_circle(id.clone(), title);
        for (hex, _) in &members {
            let _ = self.social.add_existing_to_circle(id.clone(), hex.clone());
        }
        self.pin_dm_authority(&id); // §5 live-lane + §2 deterministic creator pin
        self.persist();
        self.nudge_self_sync(); // the new thread's `circle:` record rides a prompt pass
        for (hex, _) in &members {
            self.send_hello(&id, hex);
        }
        id
    }

    pub fn messages(&self, circle_id: &str) -> Vec<FeedItemFfi> {
        let mut m = self.social.feed(circle_id.to_string(), now_ms(), None);
        // Hide anything exchanged before this DM was cleared (see `delete_conversation`). A DM's circle id is
        // deterministic, so a re-started/re-synced thread would otherwise resurrect the old messages.
        if let Some(&cutoff) = self.prefs.lock().dm_cleared_before.get(circle_id) {
            m.retain(|i| i.created_at >= cutoff);
        }
        m.sort_by_key(|i| i.created_at);
        m
    }

    /// Delete a whole DM conversation locally: record a "cleared before" watermark (so re-syncing or
    /// re-starting this deterministic-id DM won't restore old messages — true network deletion is
    /// impossible in P2P) and leave the circle. Mirrors iOS `FeedStore.deleteConversation`.
    pub fn delete_conversation(self: &Arc<Self>, circle_id: String) {
        if !circle_id.starts_with("dm:") {
            return;
        }
        {
            let mut p = self.prefs.lock();
            p.dm_cleared_before.insert(circle_id.clone(), now_ms());
            let _ = p.save(&self.paths);
        }
        self.leave_circle(circle_id);
    }

    /// A DM carries a song exactly like a post does — the core's `post` has always taken a track
    /// (see `Engine::post`), this wrapper just never passed one, so the DM composer had no Song
    /// row and a SCHEDULED DM silently dropped the track the scheduler had already built for it.
    pub fn send_dm(self: &Arc<Self>, circle_id: String, body: String, media: Vec<String>, music: Option<TrackRefFfi>, retention_secs: Option<u64>) {
        // A song alone is a valid message — mirrors `post`'s guard.
        if body.trim().is_empty() && media.is_empty() && music.is_none() {
            return;
        }
        let body = self.rewrite_emoji_body(&circle_id, body);
        let ts = now_ms(); // hoisted for the `p` read-back (see `post`)
        if let Ok(env) = self.social.post(circle_id.clone(), body.clone(), media.clone(), music, retention_secs, false, false, ts) {
            let post_id = self.social.last_authored_event_id(circle_id.clone(), ts);
            self.announce_post(&circle_id, &env, post_id, &body, &media, false);
            self.upload_authored_media(circle_id, media);
        }
    }

    /// DM a post's author about that post, from the post's ⋯ menu. Returns the DM circle id (`None`
    /// when the author isn't a contact — you can't DM someone you don't hold).
    ///
    /// Carries the post's MEDIA and not its body: echoing someone's own words back at them reads as
    /// a quote they didn't write, while the media is the unambiguous "this post".
    ///
    /// Media can't simply be forwarded by reference: every blob is sealed under the circle it was
    /// posted to, so a ref carried into a DM would be undecryptable there. It's re-sealed under the
    /// DM's key, off the caller's thread — a blob is decrypted and re-encrypted whole, which is not
    /// an amount of work to do on the UI's round trip for a video.
    /// Open (or reuse) the DM with a post's author and return the thread id plus an UNSENT draft
    /// referencing the post.
    ///
    /// It used to SEND the post's media into the new conversation immediately — publishing something
    /// the user had not written yet, and re-sealing whole videos into the DM circle before they had
    /// decided to send anything at all. Now it sends nothing: the caller opens the thread with the
    /// draft waiting in the composer, so the message is still the user's to write.
    ///
    /// The reference is the post's LINK, not its media. The link opens the real post — with its
    /// media — for anyone already in the circle, and costs nothing to stage.
    pub fn message_author(
        self: &Arc<Self>,
        author_short: String,
        circle_id: String,
        post_id: String,
    ) -> Option<MessageAuthorTarget> {
        let (hex, name) = {
            let p = self.prefs.lock();
            let c = p.contacts.iter().find(|c| c.id_hex.starts_with(&author_short))?;
            (c.id_hex.clone(), c.name.clone())
        };
        let dm = self.start_dm(hex, name.clone());
        Some(MessageAuthorTarget { dm, name, draft: wire::post_url(&circle_id, &post_id).unwrap_or_default() })
    }

    /// The user is viewing a DM thread: advance its watermark to "now or the newest visible message,
    /// whichever is later". Taking the message time into account absorbs sender clock skew — a
    /// message stamped slightly in our future would otherwise stay "unread" forever. Monotonic; the
    /// new watermark reaches our other devices via self-sync (`setting:dmLastRead`, per-key MAX).
    /// Deliberately does NOT emit `haven:changed` — the caller is mid-render (feedback loop).
    pub fn mark_dm_read(&self, circle_id: String) {
        let newest = self.messages(&circle_id).iter().map(|m| m.created_at).max().unwrap_or(0);
        let mark = now_ms().max(newest);
        {
            let mut p = self.prefs.lock();
            if mark <= p.dm_last_read.get(&circle_id).copied().unwrap_or(0) {
                return;
            }
            p.dm_last_read.insert(circle_id, mark);
            let _ = p.save(&self.paths);
        }
        self.nudge_self_sync(); // clear the badge on my other devices promptly
    }

    /// DM threads as (circleId, partnerName, lastBody, lastAt, memberCount, unread). Sorted
    /// most-recently-active first. `memberCount` lets the UI tell a group DM (2+ others) from a 1:1;
    /// `unread` = inbound messages newer than the thread's read watermark (row/pin badge).
    pub fn dm_threads(&self) -> Vec<(String, String, String, u64, u32, u32)> {
        let (cleared, reads, seed) = {
            let p = self.prefs.lock();
            (p.dm_cleared_before.clone(), p.dm_last_read.clone(), p.dm_read_seeded_at)
        };
        let mut out = vec![];
        for c in self.social.circles() {
            if !c.id.starts_with("dm:") {
                continue;
            }
            let cutoff = cleared.get(&c.id).copied();
            let wm = reads.get(&c.id).copied().unwrap_or(seed);
            let feed = self.social.feed(c.id.clone(), now_ms(), None);
            let visible: Vec<_> =
                feed.iter().filter(|i| cutoff.map_or(true, |cut| i.created_at >= cut)).collect();
            let (last_body, last_at) = visible
                .iter()
                .max_by_key(|i| i.created_at)
                .map(|i| (crate::secret::preview(&i.body), i.created_at))
                .unwrap_or_default();
            let unread =
                visible.iter().filter(|i| !i.is_me && !i.unsent && i.created_at > wm).count() as u32;
            out.push((c.id.clone(), c.name.clone(), last_body, last_at, c.member_count, unread));
        }
        out.sort_by(|a, b| b.3.cmp(&a.3));
        out
    }

    // ---- connect / handshake ------------------------------------------------------------

    /// Read a `haven://` / reach-me link WITHOUT acting on it: who it names, the safety words to
    /// compare out loud, and whether that account is someone I removed or blocked. No side effects —
    /// nothing is stored, sent or cleared. `None` when the text is not a reach-me link.
    ///
    /// A link can arrive from anywhere (a tapped URL, a QR code, a paste), so the UI shows this and
    /// asks before calling [`Self::connect_by_link`] with `confirmed = true`.
    pub fn preview_link(&self, uri: String) -> Option<LinkPreview> {
        let trimmed = uri.trim().to_string();
        let info = parse_link(trimmed.clone()).ok()?;
        let id = info.id_hex.to_lowercase();
        let (contact_name, is_contact, is_blocked, contact_removed) = {
            let p = self.prefs.lock();
            let c = p.contacts.iter().find(|c| c.id_hex.eq_ignore_ascii_case(&id));
            (
                c.map(|c| c.name.clone()).filter(|n| !n.is_empty()),
                c.is_some(),
                p.blocked.iter().any(|b| b.eq_ignore_ascii_case(&id)),
                p.is_contact_removed(&id),
            )
        };
        let is_removed = contact_removed || self.is_removed_from_circle(DEFAULT_CIRCLE, &id);
        Some(LinkPreview {
            safety_words: safety_words(&info.verification_hex),
            is_self: self.node_id_hex().eq_ignore_ascii_case(&id),
            display_name: contact_name,
            is_contact,
            is_blocked,
            is_removed,
            is_removed_or_blocked: is_blocked || is_removed,
            has_invite_ticket: Self::friend_invite_extract(&trimmed).is_some(),
            id_hex: id,
            verification_hex: info.verification_hex,
        })
    }

    /// Connect to the account a reach-me link names — ONLY once the user has confirmed it.
    ///
    /// `confirmed = false` does nothing and returns false: a link alone (a tapped URL, a QR code)
    /// must never connect, clear a removal, or accept a ticketed invite. Show [`Self::preview_link`]
    /// first and call again with `confirmed = true` from the user's explicit "Connect".
    ///
    /// Confirmed, this is a deliberate (re-)add: a removal tombstone for that account is lifted and
    /// the hello is sent. A BLOCKED account is never connected here, confirmed or not — the user
    /// unblocks it explicitly first (`unblock`). Returns whether a connection attempt was started.
    pub fn connect_by_link(self: &Arc<Self>, uri: String, confirmed: bool) -> bool {
        if !confirmed {
            return false;
        }
        let trimmed = uri.trim().to_string();
        let info = match parse_link(trimmed.clone()) {
            Ok(i) => i,
            Err(_) => return false,
        };
        let id = info.id_hex.to_lowercase();
        if self.node_id_hex().eq_ignore_ascii_case(&id)
            || self.prefs.lock().blocked.iter().any(|b| b.eq_ignore_ascii_case(&id))
        {
            return false;
        }
        // Scanning/pasting an invite is a DELIBERATE add: clear any old removal tombstone, or their
        // hellos stay dropped (handshake guard) and self-sync re-severs them (re-add never sticks).
        self.clear_circle_removal(DEFAULT_CIRCLE, &info.id_hex);
        self.prefs.lock().friend_requests_ignored.remove(&id);
        // Store the invite's device-id hints BEFORE the hello, so the very first dial can reach
        // their device (their account id resolves to no node post-device-seed).
        self.record_device_hints(&info.id_hex, Self::extract_invite_hints(&trimmed));
        self.dyn_state
            .lock()
            .initiated
            .insert(info.id_hex.clone(), info.verification_hex.clone());
        // Ticketed invite: park a sealed acceptance on THEIR relays too, so this works even if
        // they're offline for days — the live hello below still wins when both are online.
        if let Some(tv) = Self::friend_invite_extract(&trimmed) {
            self.friend_invite_accept(&tv);
            let me = self.clone();
            crate::rt::spawn(async move { me.friend_invite_tick().await });
        }
        self.send_hello(DEFAULT_CIRCLE, &info.id_hex);
        true
    }

    pub fn pending(&self) -> Vec<PendingRequest> {
        self.dyn_state.lock().pending.clone()
    }

    pub fn approve(self: &Arc<Self>, id_hex: String) {
        let req = {
            let mut st = self.dyn_state.lock();
            let idx = st.pending.iter().position(|p| p.id_hex == id_hex);
            idx.map(|i| st.pending.remove(i))
        };
        if let Some(req) = req {
            self.save_friend_requests();
            // Approving IS a deliberate re-add — clear any old removal tombstone or their hellos
            // stay dropped (handshake guard) and self-sync re-severs them on every pass.
            self.clear_circle_removal(DEFAULT_CIRCLE, &req.id_hex);
            self.accept_contact(DEFAULT_CIRCLE, &req.bundle, &req.id_hex, &req.name, &req.verify_hex, true);
            // Teach the relay I HOST in-process the new member now: nothing else refreshes its
            // allow-list on approval, so the new friend's writes bounced 403 until an unrelated
            // roster announce or transport rebind (iOS/Android parity; no-op when not hosting).
            self.authorize_membership();
            self.forgive_dials(&req.id_hex, None); // a fresh start on their dial gate (iOS/Android parity)
            self.nudge_self_sync(); // the new contact (+ lifted tombstone) rides a prompt pass
            // If this approval answers a ticketed offline invite, park the grant on my relays so
            // the acceptor completes the friendship whenever they next come online.
            let me = self.clone();
            let hex = req.id_hex.clone();
            crate::rt::spawn(async move { me.friend_invite_note_approved(&hex).await });
            self.emit_changed();
        }
    }

    /// Ignore a request. The other person is told nothing. It used to come straight back — the
    /// request is still parked on the relay, and their app says hello again whenever it runs — so
    /// the choice is remembered (see [`Self::friend_request_ignored`]).
    pub fn dismiss(self: &Arc<Self>, id_hex: String) {
        self.dyn_state.lock().pending.retain(|p| p.id_hex != id_hex);
        {
            let mut p = self.prefs.lock();
            let now = friend_invite_now();
            p.friend_requests_ignored.retain(|_, at| now.saturating_sub(*at) < FRIEND_IGNORE_SECS);
            p.friend_requests_ignored.insert(id_hex.to_lowercase(), now);
        }
        self.save_friend_requests();
        self.emit_changed();
    }

    /// Did I ignore this account's request within the last month?
    fn friend_request_ignored(&self, id_hex: &str) -> bool {
        self.prefs
            .lock()
            .friend_requests_ignored
            .get(&id_hex.to_lowercase())
            .is_some_and(|at| friend_invite_now().saturating_sub(*at) < FRIEND_IGNORE_SECS)
    }

    /// Hold a request until the person answers it — on disk too, so it is there at the next start.
    fn hold_friend_request(self: &Arc<Self>, req: PendingRequest) {
        if self.friend_request_ignored(&req.id_hex) {
            return;
        }
        {
            let mut st = self.dyn_state.lock();
            if st.pending.iter().any(|p| p.id_hex == req.id_hex) || st.pending.len() >= 200 {
                return;
            }
            st.pending.push(req);
        }
        self.save_friend_requests();
        self.emit_changed();
    }

    fn save_friend_requests(&self) {
        use base64::Engine as _;
        let saved: Vec<crate::store::SavedFriendRequest> = self
            .dyn_state
            .lock()
            .pending
            .iter()
            .take(MAX_SAVED_REQUESTS)
            .map(|r| crate::store::SavedFriendRequest {
                id_hex: r.id_hex.clone(),
                name: r.name.clone(),
                verify_hex: r.verify_hex.clone(),
                bundle_b64: base64::engine::general_purpose::STANDARD.encode(&r.bundle),
            })
            .collect();
        let mut p = self.prefs.lock();
        p.friend_requests = saved;
        let _ = p.save(&self.paths);
    }

    /// QA: forward a UI action to the webview (`haven:qa-ui`). See qa.rs `"ui"`.
    pub fn qa_ui(&self, action: String, dm_to: String) {
        if let Some(app) = self.app.lock().clone() {
            let _ = app.emit("haven:qa-ui", serde_json::json!({ "action": action, "to": dm_to }));
        }
    }

    pub fn contacts(&self) -> Vec<Contact> {
        self.prefs.lock().contacts.clone()
    }

    pub fn blocked(&self) -> Vec<String> {
        self.prefs.lock().blocked.clone()
    }

    /// Blocking is local and private (audit F1) — it sends NOTHING to the network. No ledger flag,
    /// no developer notification: stopping seeing someone is nobody's business but the user's.
    pub fn block(self: &Arc<Self>, id_hex: String) {
        self.social.block_member(id_hex.clone());
        {
            let mut p = self.prefs.lock();
            p.contacts.retain(|c| c.id_hex != id_hex);
            // LWW contact tombstone so the removal sticks fleet-wide (a sibling's additive `contact:`
            // record can't resurrect them). Mirrors iOS ContactsStore.remove.
            p.mark_contact_removed(&id_hex);
            if !p.blocked.contains(&id_hex) {
                p.blocked.push(id_hex.clone());
            }
            let _ = p.save(&self.paths);
        }
        self.dyn_state.lock().pending.retain(|r| r.id_hex != id_hex);
        self.save_friend_requests();
        self.persist();
        self.nudge_self_sync(); // block + contact tombstone reach my other devices promptly
        self.emit_changed();
    }

    pub fn unblock(self: &Arc<Self>, id_hex: String) {
        {
            let mut p = self.prefs.lock();
            p.blocked.retain(|b| *b != id_hex);
            let _ = p.save(&self.paths);
        }
        self.nudge_self_sync();
    }

    fn accept_contact(self: &Arc<Self>, circle_id: &str, bundle: &[u8], id_hex: &str, name: &str, verify_hex: &str, hello_back: bool) {
        self.bump_activity(); // a peer just connected → sync tight for the catch-up burst
        let _ = self.social.add_contact_bundle(circle_id.to_string(), bundle.to_vec());
        {
            let mut p = self.prefs.lock();
            // A deliberate (re-)add lifts any contact tombstone (LWW), so a previously-removed person can
            // be added back and a stale removal can't re-drop them. Mirrors iOS ContactsStore.add.
            p.mark_contact_readded(id_hex);
            if !p.contacts.iter().any(|c| c.id_hex == id_hex) {
                p.contacts.push(Contact {
                    id_hex: id_hex.to_string(),
                    name: name.to_string(),
                    verify_hex: verify_hex.to_string(),
                    emoji: String::new(),
                    avatar: String::new(),
                    bio: String::new(),
                    link: String::new(),
                });
            }
            let _ = p.save(&self.paths);
        }
        self.persist();
        if hello_back {
            self.send_hello(circle_id, id_hex);
            // I'm the accepter sharing history → make sure the relay holds it ASAP so the new member
            // can pull it from the relay if the direct back-fill doesn't reach them.
            let me = self.clone();
            let cid = circle_id.to_string();
            crate::rt::spawn(async move { me.backfill_history_to_relay(&cid).await; });
        }
    }

    /// Ensure the relay holds this circle's FULL history (every event + every media blob I hold, not
    /// just my own) ASAP, so a newly-added member who can't receive it directly can pull it from the
    /// relay — no fragmented posts. Parity with iOS/Android. No-op without a mailbox.
    async fn backfill_history_to_relay(self: &Arc<Self>, circle_id: &str) {
        let has_relay = !self.relays_for(circle_id).is_empty();
        let has_s3 = self.prefs.lock().s3.is_some();
        if !has_relay && !has_s3 {
            return;
        }
        let history = self.social.sync_envelopes(circle_id.to_string());
        self.durable_key_state();
        for env in history {
            self.upload_event(circle_id, &env).await;
        }
        let feed = self.social.feed(circle_id.to_string(), now_ms(), None);
        let mut refs: Vec<String> = vec![];
        for item in feed {
            for r in item.media {
                if !refs.contains(&r) {
                    refs.push(r);
                }
            }
            for cm in item.comments {
                for r in cm.media {
                    if !refs.contains(&r) {
                        refs.push(r);
                    }
                }
            }
        }
        for r in refs {
            if self.media.has(&r) {
                self.upload_media(circle_id, &r).await;
            }
        }
    }

    /// Resolve a feed item's short author id (8 hex) to a contact's display name.
    /// A circle's display name (falls back to the generic copy the banners use).
    fn circle_name(&self, circle_id: &str) -> String {
        self.social
            .circles()
            .into_iter()
            .find(|c| c.id == circle_id)
            .map(|c| c.name)
            .unwrap_or_else(|| "your circle".into())
    }

    pub fn display_name(&self, author_short: &str) -> String {
        let p = self.prefs.lock();
        p.contacts
            .iter()
            .find(|c| c.id_hex.starts_with(author_short))
            .map(|c| c.name.clone())
            .unwrap_or_else(|| {
                if author_short.len() >= 6 {
                    format!("Someone ({})", &author_short[..6])
                } else {
                    author_short.to_string()
                }
            })
    }

    // ---- outbound helpers ---------------------------------------------------------------

    /// The hello a friend request or its answer carries: my ordinary one, without the profile photo
    /// when the photo would take it past what a relay accepts in that lane.
    fn invite_hello(&self) -> Option<Vec<u8>> {
        let full = self.hello_payload(DEFAULT_CIRCLE)?;
        if full.len() <= haven_p2p::friend_invite::MAX_INVITE_PAYLOAD {
            return Some(full);
        }
        self.hello_payload_with(DEFAULT_CIRCLE, false)
    }

    fn hello_payload(&self, circle_id: &str) -> Option<Vec<u8>> {
        self.hello_payload_with(circle_id, true)
    }

    fn hello_payload_with(&self, circle_id: &str, photo: bool) -> Option<Vec<u8>> {
        let profile = self.prefs.lock().profile.clone();
        let name = if profile.name.trim().is_empty() { "Someone".to_string() } else { profile.name.clone() };
        let circle_name = self
            .social
            .circles()
            .into_iter()
            .find(|c| c.id == circle_id)
            .map(|c| c.name)
            .unwrap_or_else(|| "My Circle".to_string());
        let bundle = self.social.my_bundle();
        // The avatar rides the signed card, same as iOS (`Profile.swift:90`) and Android
        // (`HavenNet.kt:1105`). The UI already caps it at 192px / JPEG q0.7 (`avatarDataUrl`), so
        // it's the same handful of KB those two send — but we store it as a `data:` URL and the
        // wire is RAW base64 (iOS decodes with `Data(base64Encoded:)`), hence the strip.
        let signed = if photo {
            self.social.my_signed_profile(name, profile.bio, profile.link, raw_base64(&profile.avatar), profile.emoji)
        } else {
            self.social.my_photoless_profile(name, profile.bio, profile.link, profile.emoji)
        };
        Some(wire::hello_payload(circle_id, &circle_name, &bundle, &signed))
    }

    /// Content-addressed store-and-forward slot for a HELLO under a circle mailbox
    /// (membership-gated like events): `haven/mailbox/<circle>/__hello__/<toAcct>/<fromAcct>/<sha256>`.
    /// Both id slots are ACCOUNT hexes — a device id in the recipient slot rots the moment the
    /// peer rotates or relinks (the matrix "invite never arrived" shape: the hello sat in a slot
    /// none of their current ids match), while the account slot is claimed by every device they
    /// own. iOS `helloMailboxKey` parity.
    fn hello_mailbox_key(circle_id: &str, to_hex: &str, from_hex: &str, body: &[u8]) -> String {
        let mut h = Sha256::new();
        h.update(body);
        let digest: String = h.finalize().iter().map(|b| format!("{b:02x}")).collect();
        format!(
            "haven/mailbox/{circle_id}/__hello__/{}/{}/{digest}",
            to_hex.to_lowercase(),
            from_hex.to_lowercase()
        )
    }

    /// Store-and-forward leg of [`Self::send_hello`]: park the hello on every relay serving the
    /// circle, for when no direct iroh path to the peer ever comes up (matrix / cross-NAT — the
    /// exact case where the invite otherwise silently vanishes). Deduped per (relay, key), NOT
    /// per key alone, so a relay learned AFTER the first offer still receives it on a later greet
    /// cycle instead of being starved by an "any relay landed" latch. Only a landed PUT marks the
    /// pair, so a failed upload retries next tick.
    async fn offer_hello_mailbox(self: &Arc<Self>, circle_id: &str, to_hex: &str, hello: &[u8]) {
        let key = Self::hello_mailbox_key(circle_id, to_hex, &self.node_id_hex(), hello);
        let hosted = self.relay_host.lock().as_ref().map(|h| h.node_id_hex());
        for node_hex in self.relays_for(circle_id) {
            // The S3 mailbox loop feeds receive() only — a hello parked there would never route.
            if node_hex.starts_with("s3:") {
                continue;
            }
            let offered = format!("{node_hex}|{key}");
            if self.hello_offered.lock().contains(&offered) {
                continue;
            }
            // Our OWN hosted relay: store directly into the local mailbox (no iroh self-dial).
            if hosted.as_deref() == Some(node_hex.as_str()) {
                let ok = match self.relay_host.lock().as_ref() {
                    Some(h) => h.local_put(key.clone(), hello.to_vec()),
                    None => false,
                };
                if ok {
                    self.hello_offered.lock().insert(offered);
                }
                continue;
            }
            // Plain-HTTP first (an HTTP-mailbox-only host never iroh-dials), then the warm iroh
            // client — the same ladder the mailbox poll runs, in the same order.
            let mut landed = false;
            if let Some((bases, token)) = self.relay_http_reachable(&node_hex) {
                for base in &bases {
                    if self.http_url_bad(base) {
                        continue;
                    }
                    match self.http_put(base, &token, &key, hello.to_vec()).await {
                        Ok(()) => {
                            self.mark_relay_ok(&node_hex);
                            landed = true;
                            break;
                        }
                        Err(RelayErr::Forbidden) => {
                            self.note_refused(&node_hex, "hello put");
                            break; // same store behind every URL — the refusal stands
                        }
                        Err(RelayErr::Unreachable) => self.mark_http_url_bad(base),
                    }
                }
            }
            if !landed {
                if let Some(client) = self.relay_client_for(&node_hex).await {
                    match client.put(key.clone(), hello.to_vec()).await {
                        Ok(()) => {
                            self.mark_relay_ok(&node_hex);
                            landed = true;
                        }
                        Err(e) => {
                            log::debug!("hello put failed ({node_hex}): {e}");
                            self.relay_failed(&node_hex).await;
                        }
                    }
                }
            }
            if landed {
                log::info!(
                    "hello offered to={} relay={}",
                    &to_hex.chars().take(8).collect::<String>(),
                    &node_hex.chars().take(8).collect::<String>()
                );
                self.hello_offered.lock().insert(offered);
            }
        }
    }

    /// Send our Hello + back-fill this circle's events to one node.
    fn send_hello(self: &Arc<Self>, circle_id: &str, to_node_hex: &str) {
        let Some(hello) = self.hello_payload(circle_id) else { return };
        self.send_frame(wire::HELLO, &hello, to_node_hex);
        // Park the same hello on the circle's relays for a peer no direct path reaches. Callers
        // hand this an ACCOUNT id (the transport expansion to device ids happens in send_frame),
        // which is exactly what the recipient slot must carry.
        {
            let me = self.clone();
            let cid = circle_id.to_string();
            let to = to_node_hex.to_string();
            let hello = hello.clone();
            crate::rt::spawn(async move {
                me.offer_hello_mailbox(&cid, &to, &hello).await;
            });
        }
        // A PAGE, not the whole history — parity with iOS/Android "lazy history".
        //
        // This is the moment someone is added, and it used to re-seal and ship every event ever
        // authored to the circle: real cryptography per event here, an unseal per event there, and
        // the media backlog dragged along behind it. They get the newest page now and ask for older
        // ones (wire::HISTORY_REQ) as they scroll. DMs are read from the beginning and small, so they
        // keep the full send.
        let first_page = if circle_id.starts_with("dm:") {
            self.social.sync_envelopes(circle_id.to_string())
        } else {
            self.social.sync_envelopes_page(circle_id.to_string(), 0, wire::HISTORY_PAGE)
        };
        self.durable_key_state();
        for env in first_page {
            self.send_frame(wire::EVENT, &wire::event_payload(circle_id, &env), to_node_hex);
        }
        // Tell this peer about every relay I know for the circle, so we share all mailboxes.
        for node_hex in self.relays_for(circle_id) {
            if let Ok(sealed) = self.social.seal_circle_media(circle_id.to_string(), node_hex.into_bytes()) {
                self.send_frame(wire::RELAY_NODE, &wire::event_payload(circle_id, &sealed), to_node_hex);
            }
        }
    }

    pub fn sync_with_contacts(self: &Arc<Self>) {
        // Contacts come from prefs (this device's own add-contact flow) UNION every circle's
        // members. A LINKED DEVICE never runs add-contact — it adopts the account seed and learns
        // circles over self-sync — so prefs.contacts is EMPTY on it (measured: 0 on the QA desktop).
        // Driving roster announce/pull from prefs alone therefore did nothing at all there: it
        // never announced its roster and, worse, never PULLED the peer's. With the peer's devices
        // unresolvable, receive_key_commit can never authorize their commit, so every envelope they
        // author parks in pending_epoch forever while our own posts keep arriving over self-sync.
        // That is exactly the "desktop gets my content but never my friend's" blackout.
        let ids: Vec<String> = {
            let mut out: Vec<String> = self
                .prefs
                .lock()
                .contacts
                .iter()
                .map(|c| c.id_hex.clone())
                .collect();
            let me = self.social.my_node_hex().to_lowercase();
            for c in self.social.circles() {
                for m in self.social.contact_node_ids(c.id.clone()) {
                    if m.to_lowercase() != me {
                        out.push(m);
                    }
                }
            }
            out.iter_mut().for_each(|h| *h = h.to_lowercase());
            out.sort();
            out.dedup();
            out
        };
        for id_hex in &ids {
            self.send_hello(DEFAULT_CIRCLE, id_hex);
        }
        // Proactively announce MY device roster (frame 27) every greet cycle — under device-id
        // transport a friend can only dial + authorize this desktop once they hold its signed
        // roster (iOS/Android parity; small, signed, receiver version-checks + dedups).
        let roster_wire = self.social.my_device_roster_wire();
        if !roster_wire.is_empty() {
            for id_hex in &ids {
                self.send_frame(wire::DEVICE_ROSTER, &roster_wire, id_hex);
            }
            // Bootstrap the device-id exchange over the RELAY too: when a friend flips to the
            // per-device transport their account id stops resolving, so a direct send can't carry
            // my roster — but their relay node IS reachable. Never announce to ourselves (a
            // self-dial sends iroh path discovery into the runaway loop).
            let my_acct = self.social.my_node_hex().to_lowercase();
            let my_dev = self.social.my_device_node_hex().to_lowercase();
            for c in self.social.circles() {
                for relay_hex in self.relays_for(&c.id) {
                    let h = relay_hex.to_lowercase();
                    if h == my_acct || h == my_dev || h.starts_with("s3:") {
                        continue;
                    }
                    self.send_frame(wire::DEVICE_ROSTER, &roster_wire, &relay_hex);
                }
            }
        }
        // PULL the rosters we're MISSING. Announcing ours (frame 27, above) only works when the
        // contact is DIRECTLY reachable; between two CGNAT networks it never lands in either
        // direction, so neither side can resolve the other's devices — and a device-signed call
        // frame, the ACCEPT included, then fails the declared-vs-signer check and is dropped as a
        // forgery. Their roster is already sitting on the relay, so ask for it. Cheap and idempotent:
        // only contacts we currently can't resolve, and the ingest is a no-op once we hold it.
        let unresolved: Vec<String> = ids
            .iter()
            .filter(|hex| {
                self.social
                    .device_node_ids_for((*hex).clone())
                    .iter()
                    .all(|d| d.eq_ignore_ascii_case(hex))
            })
            .cloned()
            .collect();
        // STRICTLY BOUNDED — see the note on `roster_pull_in_flight`. One pass at a time, a few
        // contacts per pass, and a long per-contact backoff, so an unresolvable contact costs
        // almost nothing instead of being re-dialled on every tick forever.
        const ROSTER_PULL_PER_PASS: usize = 3;
        const ROSTER_PULL_BACKOFF: std::time::Duration = std::time::Duration::from_secs(600);
        let due: Vec<String> = {
            let seen = self.roster_pull_at.lock();
            unresolved
                .into_iter()
                .filter(|hex| {
                    seen.get(&hex.to_lowercase())
                        .map(|t| t.elapsed() > ROSTER_PULL_BACKOFF)
                        .unwrap_or(true)
                })
                .take(ROSTER_PULL_PER_PASS)
                .collect()
        };
        // Diagnostic: distinguishes "we know nobody" from "everyone already resolves". Without it,
        // a silent sync_with_contacts is ambiguous — and that ambiguity is what made the desktop
        // blackout so hard to place (zero devroster lines could mean either).
        log::info!(
            "devroster: contacts={} unresolved-due={} (pull fires only when due>0)",
            ids.len(),
            due.len()
        );
        if !due.is_empty()
            && !self
                .roster_pull_in_flight
                .swap(true, std::sync::atomic::Ordering::SeqCst)
        {
            log::info!("devroster: pulling {} contact roster(s) from relays", due.len());
            let me = self.clone();
            crate::rt::spawn(async move {
                for hex in due {
                    me.roster_pull_at
                        .lock()
                        .insert(hex.to_lowercase(), web_time::Instant::now());
                    me.fetch_contact_roster(&hex).await;
                }
                me.roster_pull_in_flight
                    .store(false, std::sync::atomic::Ordering::SeqCst);
            });
        }
        // Own-device catch-up over the INTERNET. The receive-time fan-out in `handle_event` only
        // helps events arriving from NOW ON — a DM already sitting on one device and missing from
        // another stays missing, because handle_event never runs for it again. Desktop has no local
        // proximity transport at all, so without this two of the user's devices on different
        // networks never reconciled and anything that reached only one of them stayed there.
        //
        // BOUNDED, deliberately, and it must stay that way:
        //  - only when I actually HAVE other devices (no targets → no work at all),
        //  - at most OWN_DEVICE_CATCHUP_LIMIT events per circle,
        //  - no more often than every 5 minutes — this RE-SEALS per envelope, so it is real CPU and
        //    must not ride the sync tick,
        //  - single-flight, so a slow pass cannot overlap itself and pile up (the roster-pull
        //    dial-storm shape guarded above),
        //  - batched into ONE task per sweep, not one dial per envelope.
        // Siblings dedupe on receive, so repeating a sweep is harmless.
        const OWN_DEVICE_CATCHUP_LIMIT: u32 = 50;
        let catchup_due = {
            let mut st = self.dyn_state.lock();
            let now = now_ms();
            if !st.own_device_catchup_in_flight
                && now.saturating_sub(st.last_own_device_catchup_ms) > 300_000
            {
                st.last_own_device_catchup_ms = now;
                st.own_device_catchup_in_flight = true;
                true
            } else {
                false
            }
        };
        if catchup_due {
            if self.my_other_device_hexes().is_empty() {
                self.dyn_state.lock().own_device_catchup_in_flight = false;
            } else {
                let me = self.clone();
                crate::rt::spawn(async move {
                    for c in me.social.circles() {
                        // ALL authors — the point is my friends' messages that reached one device only.
                        let envs = me
                            .social
                            .export_recent_envelopes(c.id.clone(), OWN_DEVICE_CATCHUP_LIMIT);
                        me.durable_key_state();
                        if !envs.is_empty() {
                            let payloads: Vec<Vec<u8>> =
                                envs.iter().map(|e| wire::event_payload(&c.id, e)).collect();
                            me.live_deliver_many_to_my_devices(wire::EVENT, payloads);
                        }
                    }
                    me.dyn_state.lock().own_device_catchup_in_flight = false;
                });
            }
        }
        // Re-emit our own relay id whenever we re-greet contacts, so a peer that just came online surfaces
        // our relay instead of missing the one-shot announce.
        self.reannounce_own_relay();
        // …and my own other devices how to reach those relays (a browser device has no other way).
        self.teach_my_devices_relay_interfaces();
    }

    /// Send one frame to exactly this DEVICE id (no account expansion, no hints). For frames
    /// between the devices of one account, whose ids come straight from the account's roster.
    fn send_frame_direct(self: &Arc<Self>, t: u8, payload: &[u8], device_hex: &str) {
        let node = self.node.lock().clone();
        let Some(node) = node else { return };
        let frame = wire::frame(t, payload);
        let to = device_hex.to_string();
        // My own device, asked for on purpose: an earlier failed dial must not hold this back.
        let _ = node.forgive_dial(to.clone());
        crate::rt::spawn(async move {
            if let Err(e) = node.send_to_node(to.clone(), frame).await {
                log::debug!("send type={t} to my device {} failed: {e}", &to.chars().take(8).collect::<String>());
            }
        });
    }

    fn send_frame(self: &Arc<Self>, t: u8, payload: &[u8], to_node_hex: &str) {
        let node = self.node.lock().clone();
        let Some(node) = node else { return };
        let frame = wire::frame(t, payload);
        // Transport edge (parity with iOS sendIroh / Android sendFrame): callers address an ACCOUNT
        // id so the social/allow logic stays on account ids; expand to that account's authorized
        // DEVICE ids here — under device-seed transport the account id alone resolves to NO node.
        // device_node_ids_for is identity for an unknown/device-id input, so pre-expanded callers
        // stay correct.
        let mut targets = self.social.device_node_ids_for(to_node_hex.to_string());
        if targets.is_empty() {
            targets.push(to_node_hex.to_string());
        }
        // Invite-link dial hints bridge the roster bootstrap: until this contact's signed roster
        // lands, their account id resolves to no node — the hint is the only real id. Hints go
        // FIRST, and with a hint in hand the bare account id is dropped: only per-device builds mint
        // hints, and their account id resolves to no endpoint — a guaranteed connect timeout plus a
        // dial-gate strike per send (iOS/Android `DialOrder` parity).
        let hints = self.device_hints_for(to_node_hex);
        for h in hints.iter().rev() {
            if !targets.iter().any(|t| t.eq_ignore_ascii_case(h)) {
                targets.insert(0, h.clone());
            }
        }
        if !hints.is_empty() && targets.len() > 1 {
            targets.retain(|t| !t.eq_ignore_ascii_case(to_node_hex));
        }
        // Nothing but the account id, which is an identity and not an address: this peer is
        // unreachable except through a relay we happen to share. Ask the public directory for their
        // devices — the answer lands in the hint store above and the NEXT send can dial it.
        if hints.is_empty() && targets.iter().all(|t| t.eq_ignore_ascii_case(to_node_hex)) {
            self.resolve_missing_device_ids(to_node_hex);
        }
        for to in targets {
            let node = node.clone();
            let frame = frame.clone();
            crate::rt::spawn(async move {
                if let Err(e) = node.send_to_node(to.clone(), frame).await {
                    log::debug!("send type={t} to {} failed: {e}", &to.chars().take(8).collect::<String>());
                }
            });
        }
    }

    // ---- inbound dispatch ---------------------------------------------------------------

    fn dispatch(self: &Arc<Self>, payload: Vec<u8>) {
        self.dispatch_from(None, payload)
    }

    /// `sender_device` = the AUTHENTICATED transport id the frame arrived from (None when relayed/
    /// unknown). A direct HELLO teaches us a dialable device id for its account — the reply-path
    /// bootstrap (an invitee holds no invite hints for the initiator).
    fn dispatch_from(self: &Arc<Self>, sender_device: Option<String>, payload: Vec<u8>) {
        if payload.is_empty() {
            return;
        }
        if let Some(dev) = sender_device.as_deref() {
            self.teach_relay_interfaces_on_contact(dev);
        }
        let t = payload[0];
        let body = payload[1..].to_vec();
        // Call/media frames lead with a 64-char sender hex — drop blocked senders early.
        // 33 (resume) sits here with frame 3 rather than in the sealed call-frame set below: it asks
        // for a strict SUBSET of what frame 3 already asks for in the clear, so sealing it would buy
        // nothing while making it fail in exactly the places its own frame-3 fallback still works.
        if matches!(t, wire::MEDIA_REQ | wire::HISTORY_REQ | wire::MEDIA_RESUME_REQ | wire::CALL_INVITE | wire::CALL_ACCEPT | wire::CALL_HANGUP | wire::SDP_OFFER | wire::SDP_ANSWER | wire::ICE | wire::GROUP_INVITE | wire::CALL_CAMERA | wire::MEDIA_WANTED | wire::MEDIA_AVAILABLE) {
            if body.len() >= 64 {
                let head = String::from_utf8_lossy(&body[..64]).into_owned();
                if head.len() == 64 && self.prefs.lock().blocked.contains(&head) {
                    return;
                }
            }
        }
        // Stranger gate. The sender id below is the transport-authenticated one; a frame that makes
        // this device DO work for a named requester (serve history or media, forward a relay frame)
        // must come from that requester itself or from someone this device already knows. Frames that
        // carry their own proof (hello, signed call frames, ticket-bound enrollment, sealed events)
        // are not gated here.
        if matches!(t, wire::MEDIA_REQ | wire::MEDIA_RESUME_REQ | wire::HISTORY_REQ) {
            if body.len() < 64 || !self.sender_is_requester(sender_device.as_deref(), &body[..64]) {
                return;
            }
        }
        if t == wire::RELAY && !sender_device.as_deref().is_some_and(|d| self.sender_is_known(d) || self.is_my_relay(d)) {
            return;
        }
        let me = self.clone();
        crate::rt::spawn(async move {
            me.dyn_state.lock().internet_active = true;
            match t {
                wire::HELLO => {
                    me.handle_hello_from(sender_device.as_deref(), &body);
                    me.retry_parked_relay_announces();
                }
                wire::EVENT => {
                    me.handle_event(&body, sender_device.as_deref());
                    me.retry_parked_relay_announces();
                }
                wire::RELAY_NODE => me.handle_relay_node(&body).await,
                wire::RELAY_INTERFACE => me.handle_relay_interface(&body).await,
                wire::MEDIA_REQ => me.handle_media_request(&body).await,
                wire::MEDIA_RESUME_REQ => me.handle_media_resume_request(&body).await,
                wire::MEDIA_CHUNK => me.handle_media_chunk(&body),
                // CALL_HANDLED (30) rides the same sealed+signed path: it can silence a ringing
                // device, so it must be no more forgeable than an invite or a hangup.
                wire::CALL_INVITE | wire::GROUP_INVITE | wire::CALL_ACCEPT | wire::CALL_HANGUP
                | wire::SDP_OFFER | wire::SDP_ANSWER | wire::ICE | wire::CALL_HANDLED
                | wire::CALL_ENDED_ELSEWHERE
                | wire::CALL_CAMERA => me.handle_call(t, &body),
                // 31/32 are media frames, not call signaling, so they're handled here rather than
                // emitted to the UI — but they borrow the call path's sealing, because one asks an
                // author to spend upload bandwidth and the other triggers a notification and a fetch.
                wire::MEDIA_WANTED => me.handle_media_wanted(&body).await,
                wire::HISTORY_REQ => me.handle_history_request(&body),
                wire::MEDIA_AVAILABLE => me.handle_media_available(&body),
                wire::DEVICE_ENROLL => me.handle_enrollment_request(&body),
                wire::DEVICE_GRANT => me.handle_device_grant(&body),
                wire::SEEDLESS_ENROLL_REQ => me.handle_seedless_enroll_request(sender_device.as_deref(), &body),
                wire::SEEDLESS_ENROLL_GRANT => me.handle_seedless_enroll_grant(&body).await,
                wire::DEVICE_ROSTER => me.handle_device_roster_announce(&body),
                wire::KEY_HANDOFF_REQ => me.handle_key_handoff_request(sender_device.as_deref()),
                wire::KEY_HANDOFF => me.handle_key_handoff(&body),
                // "Look at the account lane now": the request itself is on the relay, and only
                // my own devices can write there, so the frame carries no authority.
                wire::HISTORY_NUDGE => {
                    me.history_serve().await;
                    me.media_keys_serve().await;
                }
                wire::RELAY => me.handle_relay(&body),
                _ => log::debug!("ignoring frame type {t} (not yet handled)"),
            }
            me.emit_changed();
        });
    }

    fn handle_hello(self: &Arc<Self>, payload: &[u8]) {
        self.handle_hello_from(None, payload)
    }

    /// Verify and store the appearance half of a hello's signed profile card (emoji, avatar,
    /// bio/link — and a fresher name) onto an EXISTING contact record. Parity with Apple's
    /// ContactsStore.setCard (FeedView.swift:7770); desktop received the same blob in every hello
    /// and dropped it, so peers rendered as initials in calls and the feed forever. Only
    /// non-empty appearance fields overwrite (a legacy blob must not wipe a stored photo).
    fn apply_profile_card(self: &Arc<Self>, id_hex: &str, bundle: &[u8], signed_profile: &[u8]) {
        if signed_profile.is_empty() {
            return;
        }
        let Some(card) = self
            .social
            .verify_profile_card(bundle.to_vec(), signed_profile.to_vec())
        else {
            return;
        };
        if card.name.is_empty() {
            return;
        }
        let avatar = if card.avatar.is_empty() || card.avatar.starts_with("data:") {
            card.avatar.clone()
        } else {
            format!("data:image/jpeg;base64,{}", card.avatar)
        };
        let mut changed = false;
        {
            let mut p = self.prefs.lock();
            if let Some(c) = p.contacts.iter_mut().find(|c| c.id_hex == id_hex) {
                if c.name != card.name {
                    c.name = card.name.clone();
                    changed = true;
                }
                if !card.emoji.is_empty() && c.emoji != card.emoji {
                    c.emoji = card.emoji.clone();
                    changed = true;
                }
                if !avatar.is_empty() && c.avatar != avatar {
                    c.avatar = avatar;
                    changed = true;
                }
                if c.bio != card.bio {
                    c.bio = card.bio.clone();
                    changed = true;
                }
                if c.link != card.link {
                    c.link = card.link.clone();
                    changed = true;
                }
                if changed {
                    let _ = p.save(&self.paths);
                }
            }
        }
        if changed {
            self.emit_changed();
        }
    }

    fn handle_hello_from(self: &Arc<Self>, sender_device: Option<&str>, payload: &[u8]) {
        let Some(hello) = wire::parse_hello(payload) else { return };
        let id_hex = wire::node_hex(&hello.bundle);
        self.prefs.lock().relay_scope.invalidate(); // a contact may be new: who is a friend's relay changes with it
        self.note_keyless_scope(); // …and what a key-less circle may be guessed onto changes with it too
        if self.prefs.lock().blocked.contains(&id_hex) {
            return;
        }
        // A hello delivered DIRECTLY teaches us the sender's dialable device id for this account —
        // the reply-path bootstrap. The signed roster (frame 27) supersedes; a hint can at worst
        // misroute sealed frames (they stay unreadable), same trust as invite-link hints.
        if let Some(dev) = sender_device {
            if dev.len() == 64 && !dev.eq_ignore_ascii_case(&id_hex) {
                self.record_device_hints(&id_hex, vec![dev.to_lowercase()]);
            }
        }
        // A LIVE-lane hello is fresh evidence they're reachable: drop any dial backoff armed while
        // they weren't (a relayed/mailbox hello proves nothing about reachability).
        if sender_device.is_some() {
            self.forgive_dials(&id_hex, sender_device);
        }
        let Ok(actual_verify) = self.social.bundle_verification_hex(hello.bundle.clone()) else { return };
        // Switch-Flip 1.0.7 §0/§1: learn this peer's seed-drop + MLS capability from their signed
        // profile card (verified in-core; a forged/absent marker reads as legacy 0). This is the
        // affirmative signal every gate depends on — a circle stays legacy until ALL members are seen
        // capable. Piggybacks on the hello we already consume, so no extra round-trip.
        let _ = self.social.profile_seed_drop_version(hello.bundle.clone(), hello.signed_profile.clone());
        let name = self
            .social
            .verify_profile(hello.bundle.clone(), hello.signed_profile.clone())
            .unwrap_or_else(|| "Someone".to_string());

        if hello.circle_id.starts_with("dm:") && !Self::dm_allows(&hello.circle_id, &id_hex) {
            return;
        }
        // A member you explicitly removed from THIS circle must NOT auto-rejoin on their handshake
        // (parity with iOS/Android). Deliberate re-adds (approve / add_to_circle / connect_by_link)
        // clear the tombstone first, so this only blocks the unsolicited rejoin.
        if self.is_removed_from_circle(&hello.circle_id, &id_hex) {
            return;
        }
        // A hello is unsigned, so what it names (a circle id, a circle name) is only acted on for
        // someone this device already has a relationship with, and an unfamiliar circle id only when
        // the frame arrived on the sender's own connection. A stranger's hello creates nothing.
        let hello_circle_ok = {
            let c = hello.circle_id.as_str();
            c == DEFAULT_CIRCLE
                || c.starts_with("dm:")
                || sender_device.is_some_and(|d| self.account_of_sender(d).eq_ignore_ascii_case(&id_hex))
        };
        let setup_circle = |me: &Arc<Self>| {
            if !hello_circle_ok {
                return false;
            }
            me.social.create_circle(hello.circle_id.clone(), hello.circle_name.chars().take(120).collect());
            if hello.circle_id.starts_with("dm:") {
                me.pin_dm_authority(&hello.circle_id); // §5 live-lane + §2 deterministic creator pin
            }
            true
        };
        let expected = self.dyn_state.lock().initiated.get(&id_hex).cloned();
        if let Some(expected) = expected {
            if !expected.is_empty() && expected != actual_verify {
                log::warn!("verify mismatch for {id_hex} — dropping (possible MITM)");
                return;
            }
            let circle = if setup_circle(self) { hello.circle_id.clone() } else { DEFAULT_CIRCLE.to_string() };
            self.accept_contact(&circle, &hello.bundle, &id_hex, &name, &actual_verify, true);
            self.apply_profile_card(&id_hex, &hello.bundle, &hello.signed_profile);
            self.dyn_state.lock().initiated.remove(&id_hex);
            return;
        }
        if self.prefs.lock().contacts.iter().any(|c| c.id_hex == id_hex) {
            if setup_circle(self) {
                let _ = self.social.add_contact_bundle(hello.circle_id.clone(), hello.bundle.clone());
            }
            self.apply_profile_card(&id_hex, &hello.bundle, &hello.signed_profile);
            return;
        }
        // A hello carrying a DEVICE bundle of an account we ALREADY know is not a new person. A linked
        // (seedless) device signs with its own key and carries its OWN bundle, so without this it
        // lands as a SECOND contact for someone we're already connected to: a connection request from
        // an identity we're already connected to, which — once accepted — shows as "Someone" and is
        // never online, because a contact record built from a device id names no account to route to.
        //
        // The device→account mapping comes from their ACCOUNT-SIGNED roster (`verify_devroster`), so a
        // stranger cannot claim to be somebody's device; an unknown device id maps to nothing and
        // still takes the normal approval path below.
        if let Some(account) = self.social.account_for_device(id_hex.clone()) {
            let account = account.to_lowercase();
            if !account.eq_ignore_ascii_case(&id_hex) {
                self.record_device_hints(&account, vec![id_hex.to_lowercase()]);
                log::info!(
                    "hello from {} is a DEVICE of known account {} — recorded as their device, not a new contact",
                    &id_hex.chars().take(8).collect::<String>(),
                    &account.chars().take(8).collect::<String>()
                );
                return;
            }
        }
        // A hello from an account the ENGINE already lists as a member of one of my circles is not a
        // stranger — we have an established relationship (I invited or approved them, possibly on a
        // LINKED DEVICE before this device's own contact list ever converged). Re-gating them as a
        // stranger strands every hello they send: it becomes a connection request nobody sees, the
        // roster exchange never completes, so `st.device_lists` never learns their devices, so
        // `receive_key_commit` can never authorize their DEVICE-signed commit, and every envelope
        // they author parks in pending_epoch forever. Our own account's content keeps arriving over
        // self-sync, which is what made it look like a mailbox bug for so long.
        //
        // This branch exists on Apple (FeedView.swift:6156) and Android (HavenNet.kt:1453) and was
        // simply missing here — a seed-adopted desktop has an EMPTY prefs.contacts (measured: 0), so
        // the known-contact branch above never fires for it either. Same principle as the
        // device-of-known-account rule above, at account level.
        let engine_knows = !self.prefs.lock().is_contact_removed(&id_hex)
            && self.social.circles().iter().any(|c| {
                self.social
                    .contact_node_ids(c.id.clone())
                    .iter()
                    .any(|m| m.eq_ignore_ascii_case(&id_hex))
            });
        if engine_knows {
            if setup_circle(self) {
                let _ = self.social.add_contact_bundle(hello.circle_id.clone(), hello.bundle.clone());
            }
            {
                let mut p = self.prefs.lock();
                if !p.contacts.iter().any(|c| c.id_hex == id_hex) {
                    p.contacts.push(Contact {
                        id_hex: id_hex.clone(),
                        name: name.clone(),
                        verify_hex: actual_verify.clone(),
                        emoji: String::new(),
                        avatar: String::new(),
                        bio: String::new(),
                        link: String::new(),
                    });
                    let _ = p.save(&self.paths);
                }
            }
            self.apply_profile_card(&id_hex, &hello.bundle, &hello.signed_profile);
            log::info!(
                "hello from {} is an engine-known circle member — adopted as contact, handshake continues",
                &id_hex.chars().take(8).collect::<String>()
            );
            self.persist_coalesced(); // network-driven: coalesce (see persist_coalesced)
            return;
        }
        if !hello.circle_id.starts_with("dm:") {
            self.hold_friend_request(PendingRequest { id_hex, name, verify_hex: actual_verify, bundle: hello.bundle });
        }
    }

    /// `sender_device` = the authenticated transport id this frame arrived from (None when relayed
    /// or unknown), used to tell a CONTACT's delivery apart from one of my own devices'.
    fn handle_event(self: &Arc<Self>, payload: &[u8], sender_device: Option<&str>) {
        let Some(ev) = wire::parse_event(payload) else { return };
        // Did this come from one of MY devices? Those already have it, and re-sharing it back is how
        // a fan-out becomes a loop.
        let from_own_device = sender_device
            .map(|s| {
                let l = s.to_lowercase();
                l == self.social.my_node_hex().to_lowercase()
                    || self.my_other_device_hexes().iter().any(|d| *d == l)
            })
            .unwrap_or(false);
        // A live-delivered event for a DM thread this device hasn't learned yet was silently
        // DROPPED: `social.receive` returns Ok(false) for an unknown circle id, and a dm:<a>-<b>
        // circle only reached this device via a (minutes-slow) self-sync apply — the "dm echo
        // (own devices) never lands inside the budget" E2E RED. A DM circle id is deterministic
        // and names its participants, so when it names MY account and every other participant is
        // an existing CONTACT (the own-device echo and a friend's first DM both qualify — a
        // stranger's cannot), create the thread first and let the envelope ingest now. The
        // envelope itself still has to open/verify inside `receive`, so this admits no content a
        // later self-sync apply wouldn't have admitted anyway.
        self.adopt_unknown_dm_circle(&ev.circle_id);
        let changed = match self.social.receive(ev.circle_id.clone(), ev.envelope) {
            Ok(c) => c,
            Err(e) => {
                log::warn!(
                    "live event receive FAILED circle={}: {e}",
                    &ev.circle_id.chars().take(12).collect::<String>()
                );
                false
            }
        };
        if changed {
            // FAN OUT to my other devices. A sender dials the device ids ITS copy of my roster
            // resolves — often just one — so a DM delivered straight to one device never reached the
            // others, which were left waiting on a mailbox poll (and got nothing at all if the relay
            // refused them). The send path does this for my OWN posts (after_author); the receive
            // path did not, so anything a CONTACT sent stopped at whichever device they reached.
            //
            // Cannot loop: `receive` returns true only for a genuinely NEW event, so a sibling that
            // already holds it stops here — and a frame that came FROM one of my devices is never
            // re-shared at all. Volume is bounded by real new-event traffic. Deliberately NO push
            // amplification: a push per inbound event would storm during a sync burst.
            if !from_own_device {
                self.live_deliver_to_my_devices(wire::EVENT, payload);
            }
            self.bump_activity(); // a live event arrived → keep sync tight while the conversation is active
            self.persist_coalesced(); // network-driven: coalesce (see persist_coalesced)
            self.emit_changed();
            self.request_missing_media();
            // Freshness + persisted dedupe: a re-delivered / re-sealed old envelope (history
            // resend, epoch churn, key commit) must not re-notify (see notify_circle).
            self.notify_circle(&ev.circle_id);
        }
    }

    // ---- relay / mailbox ----------------------------------------------------------------

    /// Re-process parked relay announces (a key may have landed). Cheap when nothing is parked; the
    /// ones still unopenable are parked again by [`Self::ingest_relay_announce`].
    fn retry_parked_relay_announces(self: &Arc<Self>) {
        let drained = self.dyn_state.lock().parked_relay_announces.drain(now_ms());
        for p in drained {
            let me = self.clone();
            crate::rt::spawn(async move {
                me.handle_relay_node(&wire::event_payload(&p.circle_id, &p.sealed)).await; // [LP cid][sealed]
            });
        }
    }

    async fn handle_relay_node(self: &Arc<Self>, body: &[u8]) {
        let Some((circle_id, news)) = self.ingest_relay_announce(body) else { return };
        if news {
            self.note_keyless_scope(); // a relay a key-less circle may use may have just been learned
        }
        if !news {
            // A RE-announce of a relay we already hold for this circle, unchanged. Members send
            // these every sync tick for every relay of every circle; each one used to re-export this
            // device's ENTIRE history into the circle (backfill_mailbox → export_my_envelopes, a full
            // epoch bundle under the engine lock) and run a poll. With three relays in play the
            // desktop spent the multirelay e2e inside those exports — engine lock held 20 s, 34 s,
            // 144 s, dumps taking 150 s — and never got to the private post it was waiting for. iOS
            // backfills only for a NEW relay (`wasNew`); so does this now.
            return;
        }
        self.refresh_haven_fabric();
        self.backfill_mailbox(&circle_id).await;
        self.poll_mailbox().await;
    }

    /// Decode + apply one sealed frame-19 relay announce (live frame OR a durable `__relay__/`
    /// mailbox blob — the bytes are identical). Pure state: learns/reactivates the relay, records
    /// its HTTP/DERP/TURN interface. Returns the circle id on success so the LIVE path can chase
    /// it with a backfill+poll; the mailbox path must NOT (it is already inside a poll).
    /// The bool is "news": the relay was new for this circle, reactivated, or its HTTP interface
    /// changed — the only cases worth a backfill (see [`relay_announce_is_news`]).
    fn ingest_relay_announce(&self, body: &[u8]) -> Option<(String, bool)> {
        let mut r = wire::Reader::new(body);
        let cid = r.lp()?;
        let circle_id = String::from_utf8_lossy(&cid).into_owned();
        let sealed = r.rest();
        if circle_id.is_empty() || sealed.is_empty() {
            return None;
        }
        let Some(opened) = self.social.open_circle_media_sender(circle_id.clone(), sealed.clone()) else {
            // Not openable YET: this device does not hold the circle's key. Dropping the announce meant
            // a freshly (re)installed device never learned its first relay (an invite carries device
            // ids, not a relay) and ran relay-less. Park it and retry when keys may have landed
            // (next hello / event / heartbeat) — Android/iOS parity.
            self.dyn_state.lock().parked_relay_announces.park(&circle_id, &sealed, now_ms());
            return None;
        };
        let announcer_hex = opened.sender_hex.to_lowercase(); // signature-proven sender, or empty
        let text = String::from_utf8_lossy(&opened.data).trim().to_string();
        // Extended announce: JSON {node, urls, token, derp, turn, turnUser, turnPass}.
        // Legacy announces are the bare 64-hex id.
        let mut announced_urls: Vec<String> = Vec::new();
        let mut announced_token = String::new();
        let mut announced_added_at: u64 = 0;
        let mut announced_derp: Option<String> = None;
        let mut announced_turn: Vec<String> = Vec::new();
        let mut announced_turn_user = String::new();
        let mut announced_turn_pass = String::new();
        let node_hex = if text.starts_with('{') {
            let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) else { return None };
            announced_urls = v["urls"]
                .as_array()
                .map(|a| {
                    a.iter()
                        .filter_map(|u| u.as_str())
                        .filter(|u| u.starts_with("http") && u.len() <= MAX_ANNOUNCED_FIELD)
                        .take(MAX_ANNOUNCED_ENDPOINTS)
                        .map(|u| u.to_string())
                        .collect()
                })
                .unwrap_or_default();
            announced_token = v["token"].as_str().unwrap_or_default().to_string();
            if announced_token.len() > MAX_ANNOUNCED_FIELD {
                announced_token.clear();
            }
            announced_added_at = v["addedAt"].as_u64().unwrap_or(0);
            if let Some(d) = v["derp"].as_str() {
                let d = d.trim().trim_end_matches('/');
                if d.starts_with("http") && d.len() <= MAX_ANNOUNCED_FIELD {
                    announced_derp = Some(d.to_string());
                }
            }
            announced_turn = crate::net::parse_turn_urls(&v["turn"]);
            announced_turn.retain(|u| u.len() <= MAX_ANNOUNCED_FIELD);
            announced_turn.truncate(MAX_ANNOUNCED_ENDPOINTS);
            announced_turn_user = v["turnUser"].as_str().unwrap_or_default().to_string();
            announced_turn_pass = v["turnPass"].as_str().unwrap_or_default().to_string();
            if announced_turn_user.len() > MAX_ANNOUNCED_FIELD || announced_turn_pass.len() > MAX_ANNOUNCED_FIELD {
                announced_turn.clear();
                announced_turn_user.clear();
                announced_turn_pass.clear();
            }
            // Fallback: reuse media token as TURN password when user/pass omitted.
            if announced_turn_user.is_empty() && !announced_turn.is_empty() {
                announced_turn_user = crate::net::DEFAULT_TURN_USER.to_string();
            }
            if announced_turn_pass.is_empty() && !announced_turn.is_empty() && !announced_token.is_empty()
            {
                announced_turn_pass = announced_token.clone();
            }
            v["node"].as_str().unwrap_or_default().trim().to_lowercase()
        } else {
            text.to_lowercase()
        };
        if node_hex.len() != 64 {
            return None;
        }
        let news;
        {
            // A contact RE-ANNOUNCED a circle relay. Reactivating a deactivated/forgotten entry is
            // allowed ONLY when the announce comes from the relay's OWNER — the announced id is one of
            // the sender's own authorized device ids (their in-app relay; that's what lets your PC's
            // relay come back on your phone when the PC itself re-announces it), or their account id
            // (legacy account-id relay). A THIRD-PARTY echo must never resurrect it: every member
            // re-announces every relay they hold proof-of-life for, so a relay the user deliberately
            // deleted — but which is still RUNNING somewhere (an old docker container, a forgotten
            // daemon) — bounced back within one sync tick, forever. Non-owner announces of a tombstoned
            // relay are dropped; brand-new relays still auto-pool below. iOS/Android parity.
            // `announcer_hex` is empty unless the envelope's signature proved who sent it — any
            // member can seal an announce under the circle key and write any sender into the header.
            let announcer_owns_relay = !announcer_hex.is_empty()
                && (node_hex == announcer_hex
                    || self
                    .social
                    .device_node_ids_for(announcer_hex.clone())
                    .iter()
                    .any(|d| d.to_lowercase() == node_hex));
            let mut p = self.prefs.lock();
            // `addedAt` is peer JSON: it only counts when the relay's owner sent it (proven by the
            // signature). Anyone else's stamp is ignored, so no member can force a re-add with a huge one.
            if !announcer_owns_relay {
                announced_added_at = 0;
            }
            // A member's announce may INTRODUCE a relay, but may never change the endpoints of one
            // this device already holds (that is how traffic would be redirected). Those come from the
            // relay's owner, the relay itself, or the account's own signed interface frame.
            let relay_known = p.relay_entries.contains_key(&node_hex) || p.relays.values().flatten().any(|h| *h == node_hex);
            let may_set_endpoints = announcer_owns_relay || !relay_known;
            // An announce is REMOTE data: any member can send one naming any URL, and each device
            // then makes signed requests there. So only https endpoints on a public host are taken
            // from one (one shared predicate, haven-p2p `relayurl`: every numeric IPv4 form, mapped /
            // transition / unique-local / link-local IPv6, RFC 1918, CGNAT, metadata, `.local` /
            // `.internal` names, userinfo tricks, a port policy). A private or CGNAT literal is kept
            // only when this device ALREADY holds that exact URL for that relay (a family NAS or
            // Tailscale relay the owner typed in or scanned is not judged by this check, and other
            // devices reach it over the iroh path). A relay reached over plain http (a home LAN relay)
            // is added directly by the person on that network.
            // Only a relay the OWNER added counts as "held": a relay that merely arrived in an earlier
            // announce is never promoted by having been stored.
            let held_urls: Vec<String> = p.owner_held_http_urls(&node_hex);
            announced_urls.retain(|u| haven_p2p::relayurl::announced_relay_url_ok_given(u, &held_urls));
            if announced_derp.as_deref().is_some_and(|d| !haven_p2p::relayurl::announced_derp_url_ok(d)) {
                announced_derp = None;
            }
            announced_turn.retain(|u| haven_p2p::relayurl::announced_turn_url_ok(u));
            // Bounded learning: an announce may add a relay to a circle's pool only while the pool and the
            // account-wide table have room. A full pool REJECTS the newcomer (it never evicts a relay
            // the person or an earlier member set up), so no member can push the legitimate ones out
            // or make this device track an unbounded set of hosts. Relays already held are unaffected.
            if !p.announce_has_room_for_relay(&circle_id, &node_hex) {
                return None;
            }
            let is_forgotten = p.suppressed_relays.contains(&node_hex);
            let is_inactive = !p.relay_is_active(&node_hex);
            let mut was_reactivated = false;
            if is_forgotten {
                // The user DELIBERATELY DELETED this relay. It comes back ONLY on a genuine re-add whose
                // adoption stamp is NEWER than our deletion (pure LWW) — NOT because its owner merely
                // reopened the app (that re-announces the relay's ORIGINAL, older adoption time). A stale
                // third-party echo and a legacy announce (addedAt=0) also lose. iOS/Android parity (the
                // "deleted relays came back when mom opened the app" fix).
                if announced_added_at <= p.relay_forgotten_at_ms(&node_hex) {
                    return None;
                }
                // Clear the forget AND record a re-add timestamp so this legit newer re-add propagates
                // to my other devices via self-sync (relay-readd) — else a sibling keeps it deleted.
                p.relay_clear_forget(&node_hex);
                was_reactivated = true;
            } else if is_inactive {
                // Merely INACTIVE (deactivated, not deleted) — the owner may bring it back, or a newer
                // re-add. Keeps a PC's relay coming back on the phone when the PC re-announces it.
                let newer_re_add = announced_added_at > 0 && announced_added_at > p.relay_forgotten_at_ms(&node_hex);
                if !announcer_owns_relay && !newer_re_add {
                    return None;
                }
                was_reactivated = true;
            }
            p.ensure_relay_entry(&node_hex, None, node_hex.starts_with("s3:"), was_reactivated);
            // Propagate the announced adoption stamp (not now()) so the freshest legit re-add flows across
            // the circle without any echo fabricating a new timestamp.
            p.set_relay_added_at(&node_hex, announced_added_at);
            let was_suppressed_or_inactive = was_reactivated;
            let list = p.relays.entry(circle_id.clone()).or_default();
            let new_for_circle = !list.contains(&node_hex);
            if new_for_circle {
                list.push(node_hex.clone());
            }
            // Record the relay's announced HTTP media interface (the reliable cross-NAT path).
            let iface_changed = may_set_endpoints
                && !announced_urls.is_empty()
                && !announced_token.is_empty()
                && p.set_relay_http(&node_hex, announced_urls.clone(), announced_token.clone());
            if iface_changed {
                self.roster_on_new_interface(&node_hex);
            }
            news = relay_announce_is_news(new_for_circle, was_reactivated, iface_changed);
            if let Some(derp) = announced_derp.filter(|_| may_set_endpoints) {
                p.set_relay_derp(&node_hex, &derp);
            }
            if may_set_endpoints && !announced_turn.is_empty() {
                p.set_relay_turn(
                    &node_hex,
                    announced_turn,
                    &announced_turn_user,
                    &announced_turn_pass,
                );
            }
            let _ = p.save(&self.paths);
            // Clear any stale backoff so a just-reactivated relay is retried immediately.
            if was_suppressed_or_inactive {
                drop(p);
                self.relay_health.lock().remove(&node_hex);
            }
        }
        Some((circle_id, news))
    }

    /// Fetch a relay's SELF-PUBLISHED interface (`haven/relay/__interface__` — its current public
    /// HTTP URLs + token + DERP/TURN, written by the relay process at startup) over the iroh
    /// channel that still works, and adopt it exactly like a frame-19 announce. This is the
    /// self-heal for the failure that stranded media while posts flowed: a CLI relay restart
    /// rotates its free-tunnel URL, every client keeps polling the mailbox over iroh (fine) and
    /// fetching media over a front door that no longer exists (dead) — and the paste-wire flow
    /// only ever ran once at adopt time. After adopting we re-announce, so members with no iroh
    /// reach — including builds older than this one — learn the URL from the mailbox.
    /// iOS `FeedStore.refreshRelayInterfaceIfNeeded` parity.
    ///
    /// `force`: the caller WATCHED the front door fail in a way only a fresh interface can fix (a
    /// 401 — the relay's token rotated), so fetch even though we hold usable-looking URLs, and
    /// allow it once a minute instead of the speculative path's five (iOS/Android parity).
    /// The relay's own statement of how it is reached now, asked of the relay's NODE.
    #[cfg(not(target_arch = "wasm32"))]
    async fn fetch_relay_interface_doc(self: &Arc<Self>, relay_hex: &str) -> Option<Vec<u8>> {
        // relay_client_for self-guards (own node) and honors the backoff window.
        let client = self.relay_client_for(relay_hex).await?;
        client.get(crate::net::blobstore::RELAY_INTERFACE_KEY.to_string()).await
    }

    /// In a browser there is no mailbox client over the node transport, only this one question
    /// (`HavenNode::relay_get`): without it a browser whose relay moved could never find it again.
    #[cfg(target_arch = "wasm32")]
    async fn fetch_relay_interface_doc(self: &Arc<Self>, relay_hex: &str) -> Option<Vec<u8>> {
        if crate::netgate::offline() || relay_hex.starts_with("s3:") {
            return None;
        }
        let node = self.node.lock().clone()?;
        let short: String = relay_hex.chars().take(8).collect();
        log::info!("relay {short}: no address of it answers; asking its node where it is now");
        match node.relay_get(relay_hex.to_string(), crate::net::blobstore::RELAY_INTERFACE_KEY.to_string()).await {
            Ok(Some(doc)) => Some(doc),
            Ok(None) => {
                log::info!("relay {short}: its node publishes no address");
                None
            }
            Err(e) => {
                log::info!("relay {short}: its node could not be asked: {e}");
                None
            }
        }
    }

    /// Apply a relay's self-published interface document. The document is REMOTE data: a relay a
    /// circle announcement introduced can name anything, so every address (media urls, derp, turn)
    /// goes through the shared predicate (haven-p2p `relayurl`), judged by who added the relay.
    /// A relay may only describe ITSELF (`node` must match). Returns the adopted urls and the
    /// circles that use the relay, or `None` when nothing usable was in the document.
    pub(crate) fn adopt_relay_interface_doc(self: &Arc<Self>, lower: &str, v: &serde_json::Value) -> Option<(Vec<String>, Vec<String>)> {
        if v["node"].as_str().unwrap_or_default().trim().to_lowercase() != lower {
            return None;
        }
        let owner_added = self.prefs.lock().relay_owner_added(lower);
        let (urls, derp, turn) = vet_interface_document(v, owner_added);
        let token = v["token"].as_str().unwrap_or_default().to_string();
        if urls.is_empty() || token.is_empty() {
            return None;
        }
        let turn_user = v["turnUser"].as_str().unwrap_or_default().to_string();
        let turn_pass = v["turnPass"].as_str().unwrap_or_default().to_string();
        log::info!(
            "relay interface {}: learned {} url(s) over iroh — adopting + re-announcing",
            &lower.chars().take(10).collect::<String>(),
            urls.len()
        );
        let circles: Vec<String> = {
            let mut p = self.prefs.lock();
            if p.set_relay_http(lower, urls.clone(), token) {
                self.roster_on_new_interface(lower);
            }
            if let Some(d) = &derp {
                p.set_relay_derp(lower, d);
            }
            if !turn.is_empty() {
                p.set_relay_turn(lower, turn, &turn_user, &turn_pass);
            }
            let _ = p.save(&self.paths);
            p.relays
                .iter()
                .filter(|(_, list)| list.iter().any(|h| h == lower))
                .map(|(cid, _)| cid.clone())
                .collect()
        };
        Some((urls, circles))
    }

    fn refresh_relay_interface_if_needed(self: &Arc<Self>, node_hex: &str, force: bool) {
        let lower = node_hex.to_lowercase();
        // Only when we hold no usable HTTP interface, or every URL we hold is in its bad window.
        if !force {
            if let Some((urls, _)) = self.relay_http_reachable(&lower) {
                if urls.iter().any(|u| !self.http_url_bad(u)) {
                    return;
                }
            }
        }
        let now = now_ms();
        {
            let mut m = self.relay_interface_refresh_ms.lock();
            if !interface_refresh_due(m.get(&lower).copied(), now, force) {
                return;
            }
            m.insert(lower.clone(), now);
        }
        if force {
            log::info!(
                "relay {} could not verify us (401) — its token rotated? re-learning its interface over iroh",
                &lower.chars().take(8).collect::<String>()
            );
        }
        let me = self.clone();
        crate::rt::spawn(async move {
            let Some(data) = me.fetch_relay_interface_doc(&lower).await else { return };
            let Ok(v) = serde_json::from_slice::<serde_json::Value>(&data) else { return };
            let Some((urls, circles)) = me.adopt_relay_interface_doc(&lower, &v) else { return };
            for u in &urls {
                me.clear_http_url_bad(u);
            }
            me.refresh_haven_fabric();
            // React like a frame-19 that taught us a public URL: pull what we were missing and
            // push what the circle was missing, then re-announce so everyone else learns it too.
            if !circles.is_empty() {
                for cid in &circles {
                    me.backfill_mailbox(cid).await;
                }
                me.backfill_media_to_relays().await;
                me.dyn_state.lock().last_media_backfill_ms = now_ms();
            }
            me.poll_mailbox().await;
            me.reannounce_own_relay();
        });
    }

    pub fn relay_status(&self) -> (bool, bool, bool, bool, bool) {
        let st = self.dyn_state.lock();
        let prefs = self.prefs.lock();
        // Only ACTIVE relays count — a fully-deactivated set means "no relay" even though configs linger.
        let has_relay = prefs
            .relays
            .values()
            .flatten()
            .any(|h| prefs.relay_is_active(h))
            || (!prefs.default_relay.is_empty() && prefs.relay_is_active(&prefs.default_relay))
            || prefs.s3.is_some();
        (st.hosting, has_relay, st.relay_active, st.internet_active, st.started)
    }

    /// The host's media limits, `(days, bytes)`; `0` on either = no limit for that dimension.
    pub fn relay_media_limits(&self) -> (u32, u64) {
        self.prefs.lock().relay_media_limits()
    }

    /// Set the host's media limits. Takes effect when the relay NEXT STARTS — the retention is handed
    /// to the store at attach time, so the UI says so rather than pretending a live change applied.
    /// Change how the hosted relay binds / what web client it may serve. Takes effect at the next
    /// [`start_hosting`](Self::start_hosting).
    pub fn set_hosting_options(&self, options: HostingOptions) {
        *self.hosting.lock() = options;
    }

    /// Relays an upgrade could not place (see [`RelayEntry::owner_trust_unsure`]) whose name this
    /// device has since been refused for resolving to a private or tailnet address: the owner's one
    /// question, `(hex, name)` each. Empty on a browser, which never resolves a name itself.
    pub fn relay_owner_decisions(&self) -> Vec<(String, String)> {
        #[cfg(not(target_arch = "wasm32"))]
        {
            self.prefs.lock().relays_awaiting_owner_decision(&crate::relaydns::private_refused_hosts())
        }
        #[cfg(target_arch = "wasm32")]
        {
            Vec::new()
        }
    }

    /// The owner's answer to [`Self::relay_owner_decisions`]: `keep` makes the relay theirs (a private
    /// or tailnet answer is then fine), otherwise it stays an announced relay and is not asked about
    /// again.
    pub fn resolve_relay_owner_decision(self: &Arc<Self>, hex: &str, keep: bool) -> bool {
        let hex = hex.trim().to_lowercase();
        let ok = {
            let mut p = self.prefs.lock();
            let ok = p.resolve_owner_decision(&hex, keep);
            if ok {
                let _ = p.save(&self.paths);
            }
            ok
        };
        if ok {
            self.refresh_haven_fabric();
            self.emit_changed();
        }
        ok
    }

    /// Offer (or stop offering) the web client from this device's hosted relay. Off by default.
    /// Takes effect at the next [`start_hosting`](Self::start_hosting).
    pub fn set_relay_web_access(&self, on: bool) {
        let mut p = self.prefs.lock();
        p.relay_web_access = on;
        let _ = p.save(&self.paths);
    }

    /// `(available, enabled)`: whether this host handed over a web client to serve at all, and
    /// whether the operator turned web access on.
    pub fn web_access_status(&self) -> (bool, bool) {
        (self.hosting.lock().web_app.is_some(), self.prefs.lock().relay_web_access)
    }

    pub fn set_relay_media_limits(&self, max_age_days: u32, max_bytes: u64) {
        let mut p = self.prefs.lock();
        p.relay_media_max_age_days = Some(max_age_days);
        p.relay_media_max_bytes = Some(max_bytes);
        let _ = p.save(&self.paths);
    }

    /// The relay's node id (64-hex), which a friend pastes into "Adopt relay" so we share a
    /// mailbox. `None` unless we're currently hosting.
    pub fn relay_link(&self) -> Option<String> {
        self.relay_host.lock().as_ref().map(|h| h.node_id_hex())
    }

    /// Start serving the circle's mailbox from this device + adopt it for every circle.
    pub async fn start_hosting(self: &Arc<Self>) -> Result<String> {
        if crate::netgate::offline() {
            return Err(anyhow::anyhow!("relay host: offline (HAVEN_NO_NET)"));
        }
        {
            if let Some(h) = self.relay_host.lock().as_ref() {
                return Ok(h.node_id_hex());
            }
        }
        // Attach the relay to the EXISTING messaging node's endpoint (one iroh node, two ALPNs) — a
        // second in-process iroh node made iroh churn paths unboundedly (the tens-of-GB leak). The relay
        // id is therefore the account node id.
        let Some(node) = self.node.lock().clone() else {
            return Err(anyhow::anyhow!("relay host: messaging node not started yet"));
        };
        let dir = self.paths.relay_dir();
        crate::fs::create_dir_all(&dir).ok();
        // attach_with_limits, not attach: plain `attach` runs media UNLIMITED, so hosting meant
        // volunteering the whole disk with no way to say otherwise.
        let (max_age_days, max_bytes) = self.prefs.lock().relay_media_limits();
        let handle = RelayServerHandle::attach_with_limits(
            node,
            dir.to_string_lossy().to_string(),
            max_age_days,
            max_bytes,
        );
        let node_hex = handle.node_id_hex();
        *self.relay_host.lock() = Some(handle.clone());
        self.dyn_state.lock().hosting = true;
        #[cfg(not(target_arch = "wasm32"))]
        self.apply_hosted_relay_legacy_auth();
        // Lock the mailbox to circle members before announcing it (audit transport-F4).
        self.authorize_membership();
        // Plain-HTTP media interface — the DEFAULT cross-NAT media transport (the iroh blob ALPN
        // drops datagrams on pure-relay cross-NAT paths). Token-gated; the token travels only
        // inside the sealed frame-19 announce.
        self.start_relay_http(&handle, &node_hex).await;
        self.adopt_relay(node_hex.clone()).await;
        self.emit_changed();
        Ok(node_hex)
    }

    /// The legacy request-signature setting of the relay this device hosts: the owner's explicit
    /// choice (see [`Self::set_hosted_relay_legacy_auth`]), else `HAVEN_RELAY_LEGACY_AUTH`, else the
    /// dated default (on for an install that existed before 2027-03-01, off for one created after).
    /// Returns whether the legacy signature is accepted.
    #[cfg(not(target_arch = "wasm32"))]
    pub fn apply_hosted_relay_legacy_auth(&self) -> bool {
        let (explicit, installed) = {
            let p = self.prefs.lock();
            // `0` (no record) counts as an install that predates the record: the legacy form stays on.
            (p.hosted_relay_legacy_auth, p.install_first_run_ms.unwrap_or(0))
        };
        haven_net::httprelay::apply_legacy_auth_setting(explicit, installed)
    }

    /// The owner's switch for the legacy request signature on the relay this device hosts:
    /// `Some(false)` refuses it, `Some(true)` accepts it, `None` goes back to the default. Applies at
    /// once and is remembered.
    #[cfg(not(target_arch = "wasm32"))]
    pub fn set_hosted_relay_legacy_auth(&self, choice: Option<bool>) -> bool {
        {
            let mut p = self.prefs.lock();
            p.hosted_relay_legacy_auth = choice;
            let _ = p.save(&self.paths);
        }
        self.apply_hosted_relay_legacy_auth()
    }

    /// `(accepted now, the owner's explicit choice)` for the hosted relay's legacy request signature.
    #[cfg(not(target_arch = "wasm32"))]
    pub fn hosted_relay_legacy_auth(&self) -> (bool, Option<bool>) {
        (haven_net::httprelay::legacy_auth_allowed(), self.prefs.lock().hosted_relay_legacy_auth)
    }

    /// Serve the hosted relay's store over HTTP and record our URLs+token on our own RelayEntry so
    /// every announce carries them. URLs = the optional configured public URL first, then the LAN IP.
    async fn start_relay_http(self: &Arc<Self>, handle: &Arc<RelayServerHandle>, node_hex: &str) {
        let token = {
            let mut p = self.prefs.lock();
            if p.relay_http_token.is_empty() {
                use rand::TryRng;
                let mut bytes = [0u8; 16];
                rand::rngs::SysRng.try_fill_bytes(&mut bytes).expect("OS CSPRNG unavailable");
                p.relay_http_token = bytes.iter().map(|b| format!("{b:02x}")).collect();
                let _ = p.save(&self.paths);
            }
            p.relay_http_token.clone()
        };
        let hosting = self.hosting.lock().clone();
        let port = match handle.serve_http(hosting.http_bind.clone(), token.clone()).await {
            Ok(p) => p,
            Err(_) => match handle.serve_http("0.0.0.0:0".into(), token.clone()).await {
                Ok(p) => p,
                Err(e) => {
                    log::warn!("relay http serve failed: {e}");
                    return;
                }
            },
        };
        // A configured public URL wins OUTRIGHT — the LAN address is not appended to it. The operator
        // has said how members reach this box; adding `192.168.x` behind that only gives every remote
        // member something to try and time out on, which is precisely the failure the CLI relay never
        // had: it announces nothing unless told, so callers go straight to the path that works.
        //
        // With no public URL we still announce the LAN address, because a member on the SAME network
        // should use it — that is the fast local path and it genuinely works. Remote members discard it
        // on receipt (`relay_http_reachable` keeps a private address only when we are on that /24), so
        // the useless case is filtered by the side that can actually tell.
        let (mode, configured_public, tunnel_token, auto_tunnel, configured_derp) = {
            let p = self.prefs.lock();
            let mode = p.front_door_mode();
            let pub_url = p.relay_public_url.trim();
            let pub_url = if !pub_url.is_empty() {
                Some(pub_url.trim_end_matches('/').to_string())
            } else {
                None
            };
            let tok = p.relay_cf_tunnel_token.trim().to_string();
            let tok = if tok.is_empty() { None } else { Some(tok) };
            let d = p.relay_derp_url.trim().trim_end_matches('/').to_string();
            let derp = if d.is_empty() { None } else { Some(d) };
            (mode, pub_url, tok, p.auto_tunnel(), derp)
        };

        // Start DERP first so the path router can unify media + fabric on one public origin.
        let derp_local = self.spawn_desktop_derp_local().await;

        // Sibling hostname = dedicated derp URL that differs from media public URL.
        let sibling_derp: Option<String> = configured_derp.as_ref().and_then(|d| {
            let is_sibling = configured_public
                .as_ref()
                .map(|m| m != d)
                .unwrap_or(true);
            if is_sibling {
                Some(d.clone())
            } else {
                None
            }
        });
        let mut front_port = port;
        let mut path_routed = false;
        if let Some(dport) = derp_local {
            if sibling_derp.is_none() {
                // The web client rides the same origin, but only when this build ships one AND the
                // host turned web access on (off by default: a web session's code is delivered by
                // this relay and whatever sits in front of it — docs/WEB-PARITY.md).
                let web_app = if self.prefs.lock().relay_web_access { hosting.web_app.clone() } else { None };
                let rcfg = crate::net::PathRouterConfig {
                    bind: hosting.proxy_bind.clone(),
                    media_backend: format!("127.0.0.1:{port}"),
                    derp_backend: format!("127.0.0.1:{dport}"),
                    http_token: token.clone(),
                    web_app,
                    // The hosted relay's own circle members and devices may join a call hairpin.
                    #[cfg(not(target_arch = "wasm32"))]
                    members: haven_net::members::Gate::Global,
                };
                // Prefer path proxy (one free cloudflared). Retry once on ephemeral bind if :8675 busy.
                for attempt in 1u8..=2 {
                    let bind = if attempt == 1 {
                        hosting.proxy_bind.clone()
                    } else {
                        "127.0.0.1:0".into()
                    };
                    let mut try_cfg = rcfg.clone();
                    try_cfg.bind = bind;
                    match crate::net::PathRouter::spawn(&try_cfg).await {
                        Ok(Some(router)) => {
                            front_port = router.local_port();
                            path_routed = true;
                            log::info!(
                                "path router on {} — single origin media+DERP (one cloudflared)",
                                router.local_addr
                            );
                            *self.path_router.lock() = Some(router);
                            break;
                        }
                        Ok(None) => {}
                        Err(e) => {
                            log::warn!("path router attempt {attempt} failed: {e:#}");
                            if attempt == 1 {
                                crate::rt::sleep(std::time::Duration::from_millis(400)).await;
                            }
                        }
                    }
                }
                if !path_routed {
                    log::warn!(
                        "path proxy unavailable — free auto will use dual trycloudflare \
                         (media + DERP); both URLs are exposed to the UI"
                    );
                }
            }
        }
        *self.path_routed.lock() = path_routed;

        let mut urls = Vec::new();
        // Manual = announce-only. Bundled/Auto may spawn cloudflared → path router when unified.
        match Self::start_desktop_front_door(
            front_port,
            mode,
            configured_public.as_deref(),
            tunnel_token.as_deref(),
            auto_tunnel,
        ) {
            Ok(DeskFrontDoor::Spawned(t)) => {
                log::info!(
                    "relay {} tunnel{}: {}",
                    t.kind,
                    if path_routed { " (media+DERP path router)" } else { " (media)" },
                    t.public_url
                );
                urls.push(t.public_url.clone());
                *self.quick_tunnel.lock() = Some(t);
            }
            Ok(DeskFrontDoor::AnnounceOnly(u)) => {
                log::info!(
                    "relay manual front door (no cloudflared): {u}{}",
                    if path_routed {
                        format!(" — point proxy at http://127.0.0.1:{front_port}")
                    } else {
                        String::new()
                    }
                );
                urls.push(u);
            }
            Ok(DeskFrontDoor::LanOnly) => {
                if let Some(ip) = Self::primary_lan_ip() {
                    urls.push(format!("http://{ip}:{port}"));
                }
            }
            Err(e) => {
                log::warn!("relay front door unavailable: {e}");
                if let Some(u) = configured_public {
                    if let Ok(n) = crate::net::cfquicktunnel::normalize_public_url(&u) {
                        urls.push(n);
                    } else {
                        urls.push(u);
                    }
                } else if let Some(ip) = Self::primary_lan_ip() {
                    urls.push(format!("http://{ip}:{port}"));
                }
            }
        }
        log::info!("relay http on :{port} front=:{front_port} path_routed={path_routed} urls={urls:?}");

        // Resolve public DERP URL (single-origin shares media URL so call signaling hairpins).
        let derp_url = self
            .finalize_desktop_derp_public(
                path_routed,
                urls.first().cloned(),
                configured_derp,
                sibling_derp,
            )
            .await;

        let turn_info = if hosting.turn { self.start_desktop_turn(&urls).await } else { None };

        // Always record HTTP when we have URLs; DERP can land even on LAN-only media
        // (local DERP still useful, public DERP only if we resolved a URL).
        if urls.is_empty() && derp_url.is_none() && turn_info.is_none() {
            return;
        }
        let mut p = self.prefs.lock();
        p.mark_relay_owner_added(node_hex);
        let mut changed = if !urls.is_empty() {
            p.set_relay_http(node_hex, urls.clone(), token.clone())
        } else {
            false
        };
        if let Some(ref d) = derp_url {
            changed |= p.set_relay_derp(node_hex, d);
        }
        if let Some((ref turn_urls, ref user, ref pass)) = turn_info {
            changed |= p.set_relay_turn(node_hex, turn_urls.clone(), user, pass);
        }
        if changed {
            let _ = p.save(&self.paths);
        }
        drop(p);
        self.refresh_haven_fabric();
        self.write_host_interface_json(
            node_hex,
            &urls,
            &token,
            derp_url.as_deref(),
            turn_info.as_ref(),
        );
        // Free trycloudflare rotates hostname on every restart — burst frame-19 so peers
        // drop the dead URL and learn the new one (parity with Apple RelayHost.reannounceBurst).
        self.reannounce_own_relay();
        let me = Arc::clone(self);
        crate::rt::spawn(async move {
            for secs in [2u64, 5, 12, 25] {
                crate::rt::sleep(std::time::Duration::from_secs(secs)).await;
                if !me.dyn_state.lock().hosting {
                    return;
                }
                me.reannounce_own_relay();
            }
        });
    }

    /// Paste-ready interface blob (CLI parity) so headless / operators can copy media + DERP + TURN.
    fn write_host_interface_json(
        &self,
        node_hex: &str,
        urls: &[String],
        token: &str,
        derp: Option<&str>,
        turn: Option<&(Vec<String>, String, String)>,
    ) {
        let mut interface = serde_json::json!({
            "node": node_hex,
            "urls": urls,
            "token": token,
            "derp": derp.unwrap_or(""),
        });
        if let Some((turn_urls, user, pass)) = turn {
            if !turn_urls.is_empty() {
                interface["turn"] = serde_json::json!(turn_urls);
                interface["turnUser"] = serde_json::json!(user);
                interface["turnPass"] = serde_json::json!(pass);
            }
        }
        let path = self.paths.relay_dir().join("interface.json");
        if let Ok(bytes) = serde_json::to_vec_pretty(&interface) {
            let _ = crate::fs::write(&path, bytes);
            // Holds the relay token and the TURN password: owner-only, like the relay CLI's copy.
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = crate::fs::set_permissions(&path, crate::fs::Permissions::from_mode(0o600));
            }
            log::info!("relay interface written to {}", path.display());
        }
    }

    /// Bind local iroh-relay only; public URL is filled after the front door / path router is up.
    async fn spawn_desktop_derp_local(self: &Arc<Self>) -> Option<u16> {
        let dcfg = crate::net::DerpConfig {
            enabled: true,
            bind: self.hosting.lock().derp_bind.clone(),
            public_url: String::new(),
        };
        match crate::net::DerpServer::spawn(&dcfg).await {
            Ok(Some(srv)) => {
                let port = srv.local_port();
                log::info!("iroh DERP fabric on {}", srv.local_addr);
                *self.derp_server.lock() = Some(srv);
                Some(port)
            }
            Ok(None) => None,
            Err(e) => {
                log::warn!("iroh DERP failed to start: {e:#}");
                None
            }
        }
    }

    /// Set public DERP URL for frame-19: path-routed single origin shares media URL (call hairpin);
    /// sibling hostname uses configured URL; free dual-origin only when path router is off.
    async fn finalize_desktop_derp_public(
        self: &Arc<Self>,
        path_routed: bool,
        media_public: Option<String>,
        configured_derp: Option<String>,
        sibling_derp: Option<String>,
    ) -> Option<String> {
        let mut guard = self.derp_server.lock();
        let Some(srv) = guard.as_mut() else {
            return None;
        };
        if let Some(sib) = sibling_derp {
            srv.public_url = sib;
        } else if path_routed {
            if let Some(u) = media_public {
                srv.public_url = u;
            }
        } else if let Some(d) = configured_derp {
            srv.public_url = d;
        } else if let Some(u) = media_public.clone() {
            if !u.contains("trycloudflare") {
                srv.public_url = u;
            }
        }
        if srv.public_url.is_empty() {
            let port = srv.local_port();
            drop(guard);
            match Self::start_desktop_derp_quick_tunnel(port) {
                Ok(t) => {
                    log::info!(
                        "relay dual free tunnels — DERP trycloudflare: {} (media uses separate origin; both shown in UI)",
                        t.public_url
                    );
                    let url = t.public_url.clone();
                    *self.derp_tunnel.lock() = Some(t);
                    *self.path_routed.lock() = false;
                    if let Some(srv) = self.derp_server.lock().as_mut() {
                        srv.public_url = url.clone();
                    }
                    return Some(url);
                }
                Err(e) => {
                    log::warn!("DERP quick tunnel failed: {e:#}");
                    return None;
                }
            }
        }
        let out = if srv.public_url.is_empty() {
            None
        } else {
            Some(srv.public_url.clone())
        };
        if path_routed {
            if let Some(ref u) = out {
                log::info!(
                    "DERP public={u} (single-tunnel fabric — call signaling hairpins over HTTPS /relay)"
                );
            }
        }
        out
    }

    /// Start embedded TURN for WebRTC ICE. Own UDP socket — not a second iroh Endpoint.
    /// Returns `(urls, user, pass)` when running.
    async fn start_desktop_turn(
        self: &Arc<Self>,
        media_urls: &[String],
    ) -> Option<(Vec<String>, String, String)> {
        let secret = {
            let mut p = self.prefs.lock();
            if p.relay_turn_token.is_empty() {
                use rand::TryRng;
                let mut bytes = [0u8; 16];
                rand::rngs::SysRng.try_fill_bytes(&mut bytes).expect("OS CSPRNG unavailable");
                p.relay_turn_token = bytes.iter().map(|b| format!("{b:02x}")).collect();
                let _ = p.save(&self.paths);
            }
            p.relay_turn_token.clone()
        };
        let lan = Self::primary_lan_ip();
        let public_ip = lan
            .clone()
            .or_else(|| {
                media_urls
                    .iter()
                    .find_map(|u| crate::net::host_from_http_url(u))
                    .filter(|h| !h.contains("trycloudflare.com"))
            })
            .unwrap_or_else(|| "127.0.0.1".into());
        let public_urls =
            crate::net::suggest_turn_urls(media_urls, lan.as_deref(), 3478);
        let tcfg = crate::net::TurnConfig {
            enabled: true,
            bind: crate::net::DEFAULT_TURN_BIND.into(),
            public_ip,
            secret,
            public_urls,
        };
        match crate::net::TurnServer::spawn(&tcfg).await {
            Ok(Some(srv)) => {
                log::info!(
                    "circle TURN on {} urls={:?}",
                    srv.local_addr,
                    srv.public_urls
                );
                let out = (
                    srv.public_urls.clone(),
                    srv.username.clone(),
                    srv.password.clone(),
                );
                *self.turn_server.lock() = Some(srv);
                Some(out)
            }
            Ok(None) => None,
            Err(e) => {
                log::warn!("circle TURN failed to start: {e:#}");
                None
            }
        }
    }

    fn start_desktop_derp_quick_tunnel(
        port: u16,
    ) -> anyhow::Result<crate::net::cfquicktunnel::QuickTunnel> {
        use crate::net::cfquicktunnel::{
            ensure_cloudflared, executable_dir, QuickTunnel, TunnelSpec,
        };
        let local = format!("http://127.0.0.1:{port}");
        let mut search = Vec::new();
        if let Ok(exe) = std::env::current_exe() {
            if let Some(d) = exe.parent() {
                search.push(d.to_path_buf());
            }
        }
        if let Ok(d) = executable_dir() {
            search.push(d);
        }
        let install = search
            .first()
            .cloned()
            .unwrap_or_else(|| std::env::temp_dir().join("haven-cloudflared"));
        let bin = ensure_cloudflared(&search, &install, true)?;
        QuickTunnel::start_spec(&bin, TunnelSpec::Quick { local_http: local })
    }

    /// Locate bundled/PATH cloudflared and apply front-door mode (manual never spawns).
    fn start_desktop_front_door(
        port: u16,
        mode: crate::net::cfquicktunnel::FrontDoorMode,
        public_url: Option<&str>,
        tunnel_token: Option<&str>,
        auto_quick: bool,
    ) -> anyhow::Result<DeskFrontDoor> {
        use crate::net::cfquicktunnel::{
            ensure_cloudflared, executable_dir, resolve_front_door, FrontDoorAction, QuickTunnel,
        };
        let local = format!("http://127.0.0.1:{port}");
        match resolve_front_door(mode, public_url, tunnel_token, auto_quick, &local)? {
            FrontDoorAction::AnnounceOnly { public_url } => {
                Ok(DeskFrontDoor::AnnounceOnly(public_url))
            }
            FrontDoorAction::LanOnly => Ok(DeskFrontDoor::LanOnly),
            FrontDoorAction::Spawn(spec) => {
                let mut search = Vec::new();
                if let Ok(exe) = executable_dir() {
                    search.push(exe.clone());
                    search.push(exe.join("binaries"));
                    search.push(exe.join("../Resources"));
                    search.push(exe.join("../Helpers"));
                }
                if let Ok(res) = std::env::var("TAURI_RESOURCE_DIR") {
                    search.push(std::path::PathBuf::from(res));
                }
                let install = executable_dir()
                    .unwrap_or_else(|_| std::env::temp_dir())
                    .join("haven-cloudflared");
                let bin = ensure_cloudflared(&search, &install, true)?;
                Ok(DeskFrontDoor::Spawned(QuickTunnel::start_spec(&bin, spec)?))
            }
        }
    }

    /// Public HTTPS front door settings (device-local prefs).
    /// Returns `(media_url, tunnel_token, auto_tunnel, front_door, derp_url)`.
    pub fn relay_public_settings(&self) -> (String, String, bool, String, String) {
        let p = self.prefs.lock();
        (
            p.relay_public_url.clone(),
            p.relay_cf_tunnel_token.clone(),
            p.auto_tunnel(),
            p.front_door_mode().as_str().to_string(),
            p.relay_derp_url.clone(),
        )
    }

    pub fn set_relay_public_settings(
        self: &Arc<Self>,
        public_url: String,
        tunnel_token: String,
        auto_tunnel: bool,
        front_door: String,
        derp_url: String,
    ) {
        let mut p = self.prefs.lock();
        p.relay_public_url = public_url.trim().trim_end_matches('/').to_string();
        p.relay_cf_tunnel_token = tunnel_token.trim().to_string();
        p.relay_auto_tunnel = Some(auto_tunnel);
        let mode = crate::net::cfquicktunnel::FrontDoorMode::parse(&front_door);
        p.relay_front_door = Some(mode.as_str().to_string());
        p.relay_derp_url = derp_url.trim().trim_end_matches('/').to_string();
        let _ = p.save(&self.paths);
    }

    /// A relay's HTTP interface as seen FROM HERE — `None` means "iroh-only", which is the honest
    /// answer rather than a fast path that cannot work.
    ///
    /// PRIVATE addresses are dropped unless we are on that subnet ourselves. A relay hosted inside the
    /// app announces every LAN IPv4 it has, which is right for a member on the same network and
    /// useless to everyone else — a `192.168.4.x` URL cannot be reached from a `10.0.0.x` network,
    /// ever. Those URLs are tried FIRST anyway (HTTP is the preferred media path), so every remote
    /// member burned a connect attempt and a timeout per operation on an address that could never
    /// work, then fell through to iroh in a worse state. In one 20-minute field window every single
    /// media failure was this.
    ///
    /// It is also why the Dockerised NAS relay behaved better than the in-app relays: it announces no
    /// HTTP interface at all, so callers go straight to the path that works. iOS
    /// `RelayMailboxStore.httpInterface` parity.
    fn relay_http_reachable(&self, hex: &str) -> Option<(Vec<String>, String)> {
        // HAVEN_NO_NET: the whole relay HTTP lane hangs off this lookup — hello put/fetch, mailbox
        // LIST/GET, announce, self-sync slots, media. Refusing here retires all of it through the
        // branch every caller already handles, and (unlike failing the requests) marks no URL bad
        // and records no health, so a harness run leaves prefs exactly as it found them.
        let (urls, token) = self.prefs.lock().relay_http(hex)?;
        let usable: Vec<String> = urls
            .into_iter()
            .filter(|u| !crate::netgate::relay_http_offline_for(u) && Self::url_plausibly_reachable(u))
            .collect();
        if usable.is_empty() {
            return None;
        }
        Some((usable, token))
    }

    /// Is this URL worth trying from where we are? Public hosts always; a private address only when
    /// our own interface sits on the same /24. Unlike Apple/Android (which enumerate every interface)
    /// std gives us only the route-to-internet address, so a machine on several private subnets keeps
    /// just the one — under-claiming, which costs at most an iroh fallback rather than a timeout.
    fn url_plausibly_reachable(url: &str) -> bool {
        let host = match url.split("://").nth(1).and_then(|r| r.split('/').next()) {
            Some(h) => h.rsplit_once(':').map(|(h, _)| h).unwrap_or(h).to_string(),
            None => return false,
        };
        let parts: Vec<u8> = host.split('.').filter_map(|p| p.parse::<u8>().ok()).collect();
        if parts.len() != 4 || host.split('.').count() != 4 {
            return true; // a hostname/domain — assume routable
        }
        let is_private = parts[0] == 10
            || (parts[0] == 172 && (16..=31).contains(&parts[1]))
            || (parts[0] == 192 && parts[1] == 168);
        if !is_private {
            return true;
        }
        match Self::primary_lan_ip() {
            Some(ip) => {
                let ours: Vec<&str> = ip.split('.').take(3).collect();
                let theirs: Vec<String> = parts.iter().take(3).map(|p| p.to_string()).collect();
                ours == theirs
            }
            None => false,
        }
    }

    /// This machine's primary LAN IPv4 (UDP-connect trick — no packet is actually sent).
    fn primary_lan_ip() -> Option<String> {
        let s = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
        s.connect("8.8.8.8:80").ok()?;
        let ip = s.local_addr().ok()?.ip();
        if ip.is_loopback() {
            return None;
        }
        Some(ip.to_string())
    }

    /// The frame-19 announce body for one relay: bare 64-hex, or JSON
    /// `{"node","urls","token","derp","turn","turnUser","turnPass"}` when media/fabric/TURN known.
    fn relay_announce_body(&self, hex: &str) -> Vec<u8> {
        let p = self.prefs.lock();
        let added_at = p.relay_entries.get(hex).map(|e| e.added_at_ms).unwrap_or(0);
        let http = p.relay_http(hex);
        let entry = p.relay_entries.get(hex);
        let derp = entry
            .map(|e| e.derp_url.clone())
            .filter(|u| !u.is_empty());
        let turn_urls = entry.map(|e| e.turn_urls.clone()).unwrap_or_default();
        let turn_user = entry.map(|e| e.turn_user.clone()).unwrap_or_default();
        let turn_pass = entry.map(|e| e.turn_pass.clone()).unwrap_or_default();
        drop(p);
        // Always carry the adoption timestamp so receivers can LWW a stale tombstone. Use the JSON form
        // whenever we have HTTP, DERP, TURN, or a non-zero adoption stamp; a legacy receiver ignores
        // JSON it can't read as a bare hex (wrong length), so mixed versions stay compatible.
        if http.is_some() || derp.is_some() || !turn_urls.is_empty() || added_at > 0 {
            let mut obj = serde_json::json!({ "node": hex, "addedAt": added_at });
            if let Some((urls, token)) = http {
                obj["urls"] = serde_json::json!(urls);
                obj["token"] = serde_json::json!(token);
            }
            if let Some(d) = derp {
                obj["derp"] = serde_json::json!(d);
            }
            if !turn_urls.is_empty() {
                obj["turn"] = serde_json::json!(turn_urls);
                if !turn_user.is_empty() {
                    obj["turnUser"] = serde_json::json!(turn_user);
                }
                if !turn_pass.is_empty() {
                    obj["turnPass"] = serde_json::json!(turn_pass);
                }
            }
            if let Ok(json) = serde_json::to_vec(&obj) {
                return json;
            }
        }
        hex.as_bytes().to_vec()
    }

    /// Apply known circle DERP URLs as the process-wide Haven fabric (n0 off when non-empty)
    /// and surface them to the WebView for WebRTC ICE policy.
    ///
    /// Safe anytime (launch, frame-19 learn, adopt, host DERP start). Process policy updates
    /// immediately. When fabric becomes active (or the DERP URL set changes) while a messaging
    /// node is already running, schedules a debounced soft rebind so the next bind uses Haven
    /// RelayMap without requiring a full app restart.
    pub fn refresh_haven_fabric(self: &Arc<Self>) {
        let urls = {
            let p = self.prefs.lock();
            // Keep the connect-time DNS guard's list of owner-added hosts current.
            #[cfg(not(target_arch = "wasm32"))]
            crate::relaydns::set_owner_hosts(p.owner_relay_hosts());
            p.all_derp_urls()
        };
        crate::net::apply_derp_urls(urls.clone());
        let target = if crate::net::haven_fabric_active() {
            crate::net::active_derp_urls()
        } else {
            Vec::new()
        };
        let node_up = self.node.lock().is_some();
        let (bound, in_flight) = {
            let st = self.fabric_rebind.lock();
            (st.bound_derp_urls.clone(), st.in_flight)
        };
        // Soft-rebind only when we have a non-empty fabric the live node was not bound with.
        // Empty → n0: do not rebind mid-session (disruptive; cold start is fine).
        let need_rebind = node_up && !target.is_empty() && target != bound && !in_flight;
        let rebind_pending = need_rebind || in_flight;
        self.emit_haven_fabric(&urls, rebind_pending);
        if need_rebind {
            self.schedule_fabric_rebind();
        }
    }

    fn emit_haven_fabric(&self, urls: &[String], rebind_pending: bool) {
        let (turn_urls, turn_user, turn_pass) = self.prefs.lock().all_turn_ice();
        if let Some(app) = self.app.lock().as_ref() {
            let _ = app.emit(
                "haven-fabric",
                serde_json::json!({
                    "derpUrls": urls,
                    "turnUrls": turn_urls,
                    "turnUser": turn_user,
                    "turnPass": turn_pass,
                    "rebindPending": rebind_pending,
                }),
            );
        }
    }

    /// Debounce 2s so flapping frame-19 / multi-relay learn coalesces into one stop+start.
    fn schedule_fabric_rebind(self: &Arc<Self>) {
        let gen = {
            let mut st = self.fabric_rebind.lock();
            st.debounce_gen = st.debounce_gen.wrapping_add(1);
            st.debounce_gen
        };
        let eng = Arc::clone(self);
        crate::rt::spawn(async move {
            crate::rt::sleep(std::time::Duration::from_secs(2)).await;
            if eng.fabric_rebind.lock().debounce_gen != gen {
                return; // superseded by a newer schedule
            }
            eng.rebind_transport_for_fabric().await;
        });
    }

    /// Stop the messaging node cleanly, re-apply fabric policy, start again with the same device
    /// seed, re-attach relay host if we were hosting, re-authorize membership and re-announce.
    ///
    /// Guarantees: old endpoint is fully shut down before the new spawn (no same-key dual endpoint).
    pub async fn rebind_transport_for_fabric(self: &Arc<Self>) {
        {
            let mut st = self.fabric_rebind.lock();
            if st.in_flight {
                return;
            }
            st.in_flight = true;
        }
        let urls = self.prefs.lock().all_derp_urls();
        self.emit_haven_fabric(&urls, true);

        let outcome = self.rebind_transport_for_fabric_inner().await;

        let urls_after = self.prefs.lock().all_derp_urls();
        match outcome {
            Ok(()) => {
                log::info!(
                    "fabric rebind ok — messaging node on Haven RelayMap ({})",
                    crate::net::active_derp_urls().join(", ")
                );
                self.fabric_rebind.lock().in_flight = false;
                self.emit_haven_fabric(&urls_after, false);
                self.emit_changed();
                // Learns that arrived while we were rebound: schedule another pass if the map moved.
                self.refresh_haven_fabric();
            }
            Err(e) => {
                log::error!("fabric rebind failed: {e:#}");
                self.fabric_rebind.lock().in_flight = false;
                // Still pending so UI can hint; a later refresh or next launch recovers.
                self.emit_haven_fabric(&urls_after, true);
            }
        }
    }

    async fn rebind_transport_for_fabric_inner(self: &Arc<Self>) -> Result<()> {
        let target = {
            crate::net::apply_derp_urls(self.prefs.lock().all_derp_urls());
            if crate::net::haven_fabric_active() {
                crate::net::active_derp_urls()
            } else {
                Vec::new()
            }
        };
        if target.is_empty() {
            return Ok(()); // nothing to rebind onto
        }
        {
            let bound = self.fabric_rebind.lock().bound_derp_urls.clone();
            if bound == target {
                return Ok(()); // already on this map (debounce race)
            }
        }
        if self.node.lock().is_none() {
            // Not started yet — next `start()` applies fabric before bind.
            self.fabric_rebind.lock().bound_derp_urls = target;
            return Ok(());
        }

        // Detach relay host first (same endpoint as messaging — must not outlive the node).
        // Keep cloudflared + embedded DERP: they are separate sockets and still front the same ports.
        let was_hosting = {
            let mut g = self.relay_host.lock();
            if let Some(h) = g.take() {
                h.disable();
                true
            } else {
                false
            }
        };

        // Drop warm relay clients (bound to the old endpoint).
        self.relay_clients.lock().await.clear();

        // Fully close the old endpoint before same-seed spawn.
        let old = self.node.lock().take();
        if let Some(old) = old {
            old.shutdown().await;
            // Brief pause so OS UDP / iroh internals finish teardown.
            crate::rt::sleep(std::time::Duration::from_millis(250)).await;
        }

        // Policy again (may have learned more during debounce), then bind.
        crate::net::apply_derp_urls(self.prefs.lock().all_derp_urls());
        let listener: Arc<dyn InboundListener> = Arc::new(NodeListener {
            engine: Arc::downgrade(self),
        });
        let device_seed = self.roster.lock().device_seed.clone();
        let node = HavenNode::start(device_seed, listener)
            .await
            .map_err(|e| anyhow::anyhow!("HavenNode::start after fabric rebind: {e}"))?;
        *self.node.lock() = Some(node);
        // Clear the relay-client cache AGAIN now that the new node is live: a client minted between
        // the clear above and the `take()` rode the OLD endpoint (closed since), and one that would
        // have been minted inside the window no longer exists at all (`relay_client_for` answers
        // None while the node is down instead of binding a same-key clone). Everything from here on
        // dials warm over this endpoint.
        self.relay_clients.lock().await.clear();
        self.fabric_rebind.lock().bound_derp_urls = crate::net::active_derp_urls();
        self.dyn_state.lock().started = true;

        if was_hosting {
            if let Err(e) = self.reattach_hosting_after_rebind().await {
                log::error!("fabric rebind: re-attach relay host failed: {e:#}");
                self.dyn_state.lock().hosting = false;
            }
        }

        // Re-push membership + announce so peers learn we are back on fabric.
        self.authorize_membership();
        self.reannounce_own_relay();
        // Warm path again after a brief settle.
        self.sync_with_contacts();
        Ok(())
    }

    /// Re-attach in-process mailbox to the new messaging node without re-spawning tunnels/DERP.
    async fn reattach_hosting_after_rebind(self: &Arc<Self>) -> Result<()> {
        let Some(node) = self.node.lock().clone() else {
            return Err(anyhow::anyhow!("messaging node missing after rebind"));
        };
        let dir = self.paths.relay_dir();
        crate::fs::create_dir_all(&dir).ok();
        let (max_age_days, max_bytes) = self.prefs.lock().relay_media_limits();
        let handle = RelayServerHandle::attach_with_limits(
            node,
            dir.to_string_lossy().to_string(),
            max_age_days,
            max_bytes,
        );
        let node_hex = handle.node_id_hex();
        let token = self.prefs.lock().relay_http_token.clone();
        if !token.is_empty() {
            // Prefer the well-known port so existing cloudflared front doors keep working.
            let http_bind = self.hosting.lock().http_bind.clone();
            if let Err(e) = handle.serve_http(http_bind, token.clone()).await {
                log::warn!("reattach http :8674 failed ({e}); trying ephemeral");
                let _ = handle
                    .serve_http("0.0.0.0:0".into(), token.clone())
                    .await
                    .map_err(|e| anyhow::anyhow!("reattach http: {e}"))?;
            }
        }
        // Re-publish media URLs from the *live* tunnel. Without this, fabric rebind left
        // LAN-only media URLs while DERP still had trycloudflare → iroh works, media never does.
        let mut urls: Vec<String> = Vec::new();
        if let Some(t) = self.quick_tunnel.lock().as_ref() {
            let u = t.public_url.trim().trim_end_matches('/').to_string();
            if !u.is_empty() {
                urls.push(u);
            }
        }
        if urls.is_empty() {
            let pub_url = self.prefs.lock().relay_public_url.clone();
            let t = pub_url.trim().trim_end_matches('/');
            if !t.is_empty() {
                if let Ok(n) = crate::net::cfquicktunnel::normalize_public_url(t) {
                    urls.push(n);
                } else {
                    urls.push(t.to_string());
                }
            }
        }
        if urls.is_empty() {
            if let Some(ip) = Self::primary_lan_ip() {
                urls.push(format!("http://{ip}:8674"));
            }
        }
        if !urls.is_empty() && !token.is_empty() {
            let path_routed = *self.path_routed.lock();
            let mut p = self.prefs.lock();
            p.mark_relay_owner_added(&node_hex);
            let mut changed = p.set_relay_http(&node_hex, urls.clone(), token);
            // Path-proxy single origin: keep DERP on the same public URL.
            if path_routed {
                if let Some(u) = urls.first() {
                    changed |= p.set_relay_derp(&node_hex, u);
                }
            }
            if changed {
                let _ = p.save(&self.paths);
            }
            log::info!("reattach media announce urls={urls:?}");
        }
        *self.relay_host.lock() = Some(handle);
        self.dyn_state.lock().hosting = true;
        Ok(())
    }

    /// A contact's signed device roster (frame 27): learn which DEVICE ids to dial/seal for them,
    /// then re-authorize our hosted relay so those devices can read their mailboxes (iOS/Android
    /// parity — without this a friend's device-seed phone stays "forbidden" at this relay).
    fn handle_device_roster_announce(self: &Arc<Self>, body: &[u8]) {
        if self.social.ingest_roster_wire(body.to_vec()) {
            self.persist_coalesced(); // network-driven: coalesce (see persist_coalesced)
            self.authorize_membership();
            self.note_if_this_device_was_revoked();
        }
    }

    // ── Key hand-off between my own devices (haven_ffi `key_handoff`) ─────────────────────────

    /// Ask the other devices of my account for the content keys they hold. Cheap (an empty frame
    /// per device) and rate-limited: at most once a minute, whoever calls.
    pub fn request_key_handoff(self: &Arc<Self>) {
        const EVERY_MS: u64 = 60_000;
        {
            let mut last = self.key_handoff_asked.lock();
            let now = now_ms();
            if *last != 0 && now.saturating_sub(*last) < EVERY_MS {
                return;
            }
            *last = now;
        }
        let me = self.social.my_device_node_hex().to_lowercase();
        let acct = self.social.my_node_hex().to_lowercase();
        let mut asked = 0;
        for d in self.social.device_node_ids_for(acct.clone()) {
            let d = d.to_lowercase();
            if d == me || d == acct {
                continue; // not myself; and the bare account id is no device to dial
            }
            self.send_frame_direct(wire::KEY_HANDOFF_REQ, &[], &d);
            asked += 1;
        }
        if asked > 0 {
            log::info!("key hand-off: asked {asked} of my devices");
        }
    }

    /// One of my account's devices asks for keys: seal them to it. The core refuses anything
    /// that is not an authorized device of my own account, so there is nothing to decide here
    /// beyond not answering the same device more than once in half a minute.
    fn handle_key_handoff_request(self: &Arc<Self>, sender_device: Option<&str>) {
        const EVERY_MS: u64 = 30_000;
        let Some(dev) = sender_device.map(|d| d.to_lowercase()) else { return };
        {
            let mut answered = self.key_handoff_answered.lock();
            let now = now_ms();
            if answered.get(&dev).is_some_and(|t| now.saturating_sub(*t) < EVERY_MS) {
                return;
            }
            answered.insert(dev.clone(), now);
            if answered.len() > 64 {
                answered.retain(|_, t| now.saturating_sub(*t) < EVERY_MS);
            }
        }
        self.send_key_handoff_to(&dev);
    }

    /// Seal what this device holds to one device of my account and send it (nothing is sent to
    /// a device the core does not recognise as mine).
    fn send_key_handoff_to(self: &Arc<Self>, device_hex: &str) {
        let blob = self.social.export_key_handoff(device_hex.to_string());
        if blob.is_empty() {
            return;
        }
        log::info!("key hand-off: sent {} bytes to one of my devices", blob.len());
        self.send_frame_direct(wire::KEY_HANDOFF, &blob, device_hex);
    }

    /// Keys from another device of my account. The core verifies who sealed them. If a circle
    /// gained a key, what this device skipped for want of one is on the relay still: forget that
    /// those entries were seen, so the next passes fetch and open them.
    fn handle_key_handoff(self: &Arc<Self>, body: &[u8]) {
        let gained = self.social.import_key_handoff(body.to_vec());
        if gained.is_empty() {
            return;
        }
        log::info!("key hand-off: {} circle(s) gained keys", gained.len());
        // A photo tried before its key arrived was set aside as unopenable for the session.
        self.retry_media_after_new_keys();
        // A linked browser gets what it could not open from the history hand-off, re-sealed
        // under a key it holds. Forgetting the mailbox marks here made it fetch every envelope
        // of those circles a second time.
        if self.history_replaces_backlog() {
            self.persist();
            self.emit_changed();
            let me = self.clone();
            crate::rt::spawn(async move {
                me.history_pull().await;
            });
            return;
        }
        {
            let mut st = self.dyn_state.lock();
            let before = st.seen_mailbox.len();
            st.seen_mailbox.retain(|k| {
                k.contains("/__live__/") || !gained.iter().any(|cid| k.starts_with(&format!("haven/mailbox/{cid}/")))
            });
            if st.seen_mailbox.len() != before {
                st.seen_journal.note_removed();
            }
            st.mailbox_list_digests.retain(|k, _| !gained.iter().any(|cid| k.ends_with(&format!("|{cid}"))));
            st.next_poll_due_ms = 0;
        }
        self.flush_seen_mailbox();
        self.persist();
        self.emit_changed();
        let me = self.clone();
        crate::rt::spawn(async move {
            me.poll_mailbox().await;
            let mut passes = 0;
            while me.mailbox_backlog.swap(false, std::sync::atomic::Ordering::SeqCst) && passes < MAILBOX_BACKLOG_PASSES {
                passes += 1;
                crate::rt::sleep(std::time::Duration::from_millis(150)).await;
                me.poll_mailbox().await;
            }
        });
    }

    /// A LINKED device that holds no account key learns it was removed: its own account's signed
    /// roster (verified and version-checked on the way in) no longer lists it. Nothing it holds
    /// will ever update again and every relay now refuses it, so the host is told once
    /// ([`EVENT_DEVICE_REVOKED`]) and decides what to do. A browser forgets everything and shows
    /// its link screen again; before this it sat on stale posts for ever with no way to tell why.
    fn note_if_this_device_was_revoked(self: &Arc<Self>) {
        if !self.is_seedless() || !self.seedless.lock().linked {
            return;
        }
        let devices = self.social.device_node_ids_for(self.social.my_node_hex());
        if !this_device_was_revoked(&devices, &self.social.my_node_hex(), &self.social.my_device_node_hex()) {
            return;
        }
        if self.revoked_told.swap(true, std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        log::info!("this device was removed from its account");
        self.emit_event(EVENT_DEVICE_REVOKED, serde_json::Value::Null);
    }

    /// Push current circle membership to the in-process relay so each circle's mailbox is served ONLY
    /// to its members (+ sibling relays for mesh sync) — a stranger who learns the relay id gets
    /// nothing (audit transport-F4). Idempotent; call on host start and whenever membership changes.
    pub fn authorize_membership(self: &Arc<Self>) {
        let Some(handle) = self.relay_host.lock().clone() else { return };
        let me = self.social.my_node_hex();
        for c in self.social.circles() {
            let mut accounts = self.social.contact_node_ids(c.id.clone());
            if !me.is_empty() && !accounts.contains(&me) {
                accounts.push(me.clone());
            }
            // Authorize each member at the TRANSPORT layer by their DEVICE ids (peers connect as
            // their device under device-seed transport), keeping the account id too for any
            // pre-multidevice peer. Includes MY OWN device ids so a sibling device can read this
            // host's mailbox. De-duplicated. Parity with iOS circleMemberships().
            let mut members: Vec<String> = Vec::new();
            for a in &accounts {
                if !members.contains(a) {
                    members.push(a.clone());
                }
                for d in self.social.device_node_ids_for(a.clone()) {
                    if !members.contains(&d) {
                        members.push(d);
                    }
                }
            }
            let relays = self.relays_for(&c.id);
            handle.authorize_circle(c.id.clone(), members, relays);
        }
    }

    pub fn stop_hosting(self: &Arc<Self>) {
        *self.relay_host.lock() = None;
        // Drop kills cloudflared; the trycloudflare hostname dies with it.
        *self.quick_tunnel.lock() = None;
        *self.derp_tunnel.lock() = None;
        *self.derp_server.lock() = None;
        *self.path_router.lock() = None;
        *self.path_routed.lock() = false;
        *self.turn_server.lock() = None;
        // Also sweep orphans — lost Process/Child refs leave dual free tunnels that make the
        // public URL look like "Iroh Relay only" or 401 after toggle off/on.
        crate::net::cfquicktunnel::kill_orphan_cloudflareds(&[]);
        self.dyn_state.lock().hosting = false;
        self.emit_changed();
    }

    /// Live free/named front-door URLs for the Settings UI (media + optional dual DERP).
    /// `(live_media, live_derp, path_routed)`.
    pub fn live_front_door(&self) -> (Option<String>, Option<String>, bool) {
        let media = self
            .quick_tunnel
            .lock()
            .as_ref()
            .map(|t| t.public_url.clone());
        let derp = self
            .derp_tunnel
            .lock()
            .as_ref()
            .map(|t| t.public_url.clone());
        let path_routed = *self.path_routed.lock();
        (media, derp, path_routed)
    }

    /// Re-emit THIS host's own relay id (frame 19) to every circle's contacts, WITHOUT adopt_relay's heavy
    /// backfill. Frame 19 used to fire only once at relay start, so a sibling/friend that wasn't reachable
    /// at that instant never learned the relay (the iPhone "sees the PC but won't show its relay"). Cheap
    /// (one sealed announce per circle per contact), so it's safe to run every sync tick. No-op unless we're
    /// hosting. (Desktop has no nearby/Bluetooth mesh, so this is the iroh-only subset of the iOS fix.)
    pub fn reannounce_own_relay(self: &Arc<Self>) {
        // Re-emit EVERY relay this device knows for each circle — not just the one it hosts. A
        // frame-19 announce used to fire once at relay start / adopt time, so a member who wasn't
        // reachable at that instant never learned an adopted EXTERNAL relay (NAS docker daemon).
        // Android re-announces all circle relays per hello; this is that parity (iOS too).
        let own_hex = self
            .relay_host
            .lock()
            .as_ref()
            .map(|h| h.node_id_hex())
            .filter(|h| h.len() == 64);
        for c in self.social.circles() {
            // ONLY announce relays WE have proof of life for (a successful op within 5 min) or the
            // one we host. Re-announcing everything ever LEARNED made dead relay ids echo around
            // the mesh forever (each member re-broadcast them; receivers reactivated them).
            let now = now_ms();
            let mut hexes: Vec<String> = {
                let p = self.prefs.lock();
                let health = self.relay_health.lock();
                p.relays
                    .get(&c.id)
                    .cloned()
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|h| {
                        h.len() == 64
                            && !h.starts_with("s3:")
                            && p.relay_is_active(h)
                            && health.get(h).map(|hh| hh.proven_alive(now, 300_000)).unwrap_or(false)
                    })
                    .collect()
            };
            if let Some(own) = &own_hex {
                if !hexes.iter().any(|h| h == own) {
                    hexes.push(own.clone());
                }
            }
            if hexes.is_empty() {
                continue;
            }
            let members = self.social.contact_node_ids(c.id.clone());
            for hex in &hexes {
                let body = self.relay_announce_body(hex);
                let Ok(sealed) = self.social.seal_circle_media(c.id.clone(), body.clone()) else { continue };
                let frame = wire::event_payload(&c.id, &sealed);
                for id_hex in &members {
                    self.send_frame(wire::RELAY_NODE, &frame, id_hex);
                }
            }
        }
    }

    /// Tell my OWN other devices how to reach the relays I know (frame 37, `wire::RELAY_INTERFACE`):
    /// each relay's HTTP URLs + token and DERP URL, sealed per device and signed by the account key.
    /// Only a seed-holding device sends it — a seedless device has no account key to sign with, and
    /// receivers accept nothing less. Cheap (one small sealed frame per sibling), so it rides the
    /// sync tick: a sibling that was offline when it linked still learns its relays.
    /// One of MY OWN devices just reached this one: make sure it knows how to reach our relays.
    /// The details are otherwise sent when a device is linked — exactly when a browser reloads its
    /// page — and on the re-greet tick; a browser that missed them had a relay it could not use and
    /// could only be reached live. At most once a minute per device (one map lookup otherwise).
    /// iOS/Android parity: `teachRelayInterfacesOnContact`.
    fn teach_relay_interfaces_on_contact(self: &Arc<Self>, sender_device: &str) {
        if self.seed.is_none() {
            return;
        }
        let dev = sender_device.to_lowercase();
        let now = now_ms();
        {
            let st = self.dyn_state.lock();
            if st.relay_taught_ms.get(&dev).is_some_and(|last| now.saturating_sub(*last) < 60_000) {
                return;
            }
        }
        if !self.my_other_device_hexes().iter().any(|d| d.eq_ignore_ascii_case(&dev)) {
            return;
        }
        self.dyn_state.lock().relay_taught_ms.insert(dev, now);
        self.teach_my_devices_relay_interfaces();
    }

    /// What a frame-37 body carries: one object per relay the OWNER added (see [`RelayEntry::owner_added`]),
    /// each with the circles it serves and an explicit `ownerAdded` flag. Relays only a circle
    /// announcement introduced are never sent.
    fn relay_interface_bodies(self: &Arc<Self>) -> Vec<serde_json::Value> {
        let hexes: Vec<String> = {
            let p = self.prefs.lock();
            p.relay_entries
                .values()
                // ONLY relays the owner added. A relay a circle announcement introduced is not the
                // owner's to vouch for: sending it here would have my other devices treat it as
                // theirs and trust its LAN / tailnet addresses.
                .filter(|e| e.active && e.owner_added && !e.is_s3 && e.hex.len() == 64 && !e.http_urls.is_empty())
                .map(|e| e.hex.clone())
                .collect()
        };
        // WHICH circles each relay serves here rides along (`circles`), and the receiver assigns the
        // relay to exactly those. It used to assign every relay to every circle it had, which put a
        // private circle on a friend's relay the moment a sibling device heard this frame: its media
        // was mirrored there (e2e `multirelay: no private circle's media on a friend's relay`).
        let by_circle: Vec<(String, Vec<String>)> =
            self.social.circles().into_iter().map(|c| (c.id.clone(), self.relays_for(&c.id))).collect();
        let relays: Vec<serde_json::Value> = hexes
            .iter()
            .filter_map(|h| {
                let mut v = serde_json::from_slice::<serde_json::Value>(&self.relay_announce_body(h)).ok()?;
                let circles: Vec<&str> =
                    by_circle.iter().filter(|(_, l)| l.contains(h)).map(|(c, _)| c.as_str()).collect();
                let o = v.as_object_mut()?;
                o.insert("circles".into(), serde_json::json!(circles));
                // Explicit, signed with the rest of the body: the receiver trusts a relay as the
                // owner's only on this flag, never because it already holds or was told the relay.
                o.insert("ownerAdded".into(), serde_json::json!(true));
                Some(v)
            })
            .collect();
        relays
    }

    fn teach_my_devices_relay_interfaces(self: &Arc<Self>) {
        if self.seed.is_none() {
            return;
        }
        let others = self.my_other_device_hexes();
        if others.is_empty() {
            return;
        }
        let relays = self.relay_interface_bodies();
        if relays.is_empty() {
            return;
        }
        let Ok(json) = serde_json::to_vec(&relays) else { return };
        let frame = wire::relay_interface_frame(&self.social.my_node_hex(), &json);
        for dev in others {
            self.send_call_frame(wire::RELAY_INTERFACE, &frame, &dev);
        }
    }

    /// A frame-37 relay interface arrived. Accept it ONLY when it is signed by MY OWN ACCOUNT KEY:
    /// not a contact (they use the circle-sealed frame 19), and not another device of mine speaking
    /// for the account — a linked device that was compromised must not be able to repoint its
    /// siblings at a relay of an attacker's choosing.
    /// How many circle ids one relay's entry in a frame-37 body may name.
    const RELAY_INTERFACE_MAX_CIRCLES: usize = 512;

    async fn handle_relay_interface(self: &Arc<Self>, sealed: &[u8]) {
        let Some(opened) = self.social.open_call_frame(wire::RELAY_INTERFACE, sealed.to_vec()) else { return };
        let me = self.social.my_node_hex().to_lowercase();
        if me.len() != 64 || !opened.sender_hex.eq_ignore_ascii_case(&me) {
            return; // signer is not my account key
        }
        let Some((declared, relays)) = wire::parse_relay_interface_frame(&opened.data) else { return };
        if declared != me {
            return;
        }
        let circle_ids: Vec<String> = self.social.circles().into_iter().map(|c| c.id).collect();
        let mut changed = false;
        {
            let mut p = self.prefs.lock();
            for v in relays.iter().take(32) {
                let node = v["node"].as_str().unwrap_or_default().trim().to_lowercase();
                if node.len() != 64 || !node.bytes().all(|b| b.is_ascii_hexdigit()) {
                    continue;
                }
                // A relay the user deleted on THIS device stays deleted; self-sync carries re-adds.
                if p.suppressed_relays.contains(&node) || p.relay_forgotten_at_ms(&node) > 0 {
                    continue;
                }
                // The frame is signed by my own account key (checked above), so it comes from one of my
                // devices. That makes a relay the SENDER ADDED the owner's relay here too: LAN and
                // tailnet addresses are fine, loopback / metadata / malformed ones are not. Only the
                // sender's explicit `ownerAdded` flag says so. A body without it (an older build sent
                // every relay it knew, announced ones included) is judged like an announcement and
                // never marks anything owner-added.
                let owner = v["ownerAdded"].as_bool() == Some(true);
                let (urls, derp37, _turn) = vet_interface_document(v, owner);
                let token = v["token"].as_str().unwrap_or_default().to_string();
                // Judged BEFORE this frame can promote the relay: an unflagged frame must not teach an
                // owner-added relay any new address, DERP included (its host joins the owner-trust DNS set).
                let held_owner_added = p.relay_owner_added(&node);
                if !urls.is_empty() || !token.is_empty() {
                    if owner && !urls.is_empty() {
                        p.mark_relay_owner_added(&node);
                    }
                    // MERGE, never replace (see `Prefs::merge_relay_http`): the sibling's list is what ITS
                    // network reaches, and replacing it left this device with only dead urls / no token.
                    changed |= p.merge_relay_http(&node, urls, token, owner);
                }
                if let Some(d) = derp37.as_deref() {
                    if owner {
                        p.mark_relay_owner_added(&node);
                    }
                    if owner || !held_owner_added {
                        changed |= p.set_relay_derp(&node, d);
                    }
                }
                // Only the circles the sender says this relay serves, and only ones held here. A
                // frame that names none teaches how to REACH the relay and assigns it nowhere: the
                // circle's own relay list arrives by self-sync. Never "every circle I have" — that
                // carried a private circle onto relays its members never chose.
                let serves: Vec<&str> = v["circles"]
                    .as_array()
                    .map(|a| a.iter().filter_map(|c| c.as_str()).take(Self::RELAY_INTERFACE_MAX_CIRCLES).collect())
                    .unwrap_or_default();
                for cid in circle_ids.iter().filter(|c| serves.contains(&c.as_str())) {
                    let list = p.relays.entry(cid.clone()).or_default();
                    if !list.contains(&node) {
                        list.push(node.clone());
                        changed = true;
                    }
                }
            }
            if changed {
                let _ = p.save(&self.paths);
            }
        }
        if !changed {
            return; // the every-tick repeat of what we already hold
        }
        log::info!("relay interface learned from my account ({} relay(s))", relays.len());
        self.refresh_haven_fabric();
        self.poll_self_sync().await;
        self.poll_mailbox().await;
        self.emit_changed();
    }

    /// Periodically mirror MY OWN media to every circle relay I know (idempotent backup). The cross-device
    /// chunk request/response path is unreliable, so instead each device durably mirrors its own media to
    /// the relays it knows — including a sibling's hosted relay — and the other side reads it back during
    /// its normal poll/restore. upload_media is content-addressed + idempotent (re-puts are cheap), so this
    /// just fills gaps. Throttled to ~once per 2 min by the caller.
    async fn backfill_media_to_relays(self: &Arc<Self>) {
        let circle_ids: Vec<String> = self.social.circles().into_iter().map(|c| c.id).collect();
        for circle_id in circle_ids {
            // Broaden to media_dests (every known relay, not just the circle's own) so media still
            // backs up when a circle's own relays are all offline but some OTHER relay is reachable.
            let has_relay = !self.media_dests(&circle_id).is_empty();
            let has_s3 = self.prefs.lock().s3.is_some();
            if !has_relay && !has_s3 {
                continue;
            }
            let feed = self.social.feed(circle_id.clone(), now_ms(), None);
            let mut refs: Vec<String> = vec![];
            for item in feed {
                if !item.is_me {
                    continue; // only MY media — others' media is mirrored by their own devices
                }
                for r in item.media {
                    if !LocalMedia::is_synthetic(&r) && self.media.has(&r) && !refs.contains(&r) {
                        refs.push(r);
                    }
                }
                for cm in item.comments {
                    for r in cm.media {
                        if !LocalMedia::is_synthetic(&r) && self.media.has(&r) && !refs.contains(&r) {
                            refs.push(r);
                        }
                    }
                }
            }
            for r in refs {
                self.upload_media(&circle_id, &r).await;
            }
        }
    }

    /// Publish THIS account's account-SIGNED device roster to EVERY known relay under the permission-free
    /// key `haven/devroster/<accountHex>`. A device connects to a relay AS its DEVICE id, but a HEADLESS
    /// relay only knows ACCOUNT ids (from its operator's link), so without this it `ERR forbidden`s every
    /// one of the account's devices' mailbox ops — "my own NAS relay rejects my PC". The wire (from
    /// `export_own_roster`) carries the account bundle + an account-signed DeviceList, so the relay
    /// verifies it WITHOUT decrypting anything and then authorizes the account's device ids. The key is
    /// permission-free, so this bootstrap write is allowed BEFORE authorization. Idempotent + cheap;
    /// called on the sync timer so a restarted relay re-learns our devices promptly. Mirrors iOS
    /// `publishDeviceRoster(social:)`.
    async fn publish_device_roster(self: &Arc<Self>) {
        self.publish_device_roster_inner(false).await
    }

    /// `force` = publish even to a relay we believe already holds these exact bytes. Required by
    /// `heal_forbidden_relays`: a refusal means the relay does NOT have a usable roster from us, so
    /// the content-hash skip must not suppress the very publish that fixes it.
    ///
    /// A roster is ~30 KB (hybrid PQ credentials are simply that big) and this ran on the sync tick
    /// against every relay regardless of change — tens of KB per relay every couple of minutes,
    /// forever, which is what produced `relay put timed out` / ConnectionLost in the field logs and
    /// starved the rest of sync. Content is what matters, so key on the wire's hash: an unchanged
    /// roster is re-sent only after ROSTER_REPUBLISH_MS as liveness, and any CHANGE publishes at once.
    /// Tell every relay serving a circle who its MEMBERS are.
    ///
    /// Publishing our own roster says "these are MY devices"; it cannot say "this new person belongs
    /// here". So a contact invited AFTER the operator pasted the relay link was refused by that relay
    /// forever — every media fetch, mailbox put and devroster read forbidden — which presents as
    /// broken sync rather than a permissions gap. `RelayAuth::learn` has always accepted this from a
    /// caller the relay already serves; the verb simply had no caller here. We must name ourselves or
    /// the relay declines by rule (2). iOS `enrollMembers` / Android `enrollCircleMembers` parity.
    async fn enroll_circle_members(self: &Arc<Self>) {
        self.enroll_circle_members_in(None).await
    }

    /// Introduce ourselves to every relay that JOINED one of our circles since the last heartbeat:
    /// our signed device roster FIRST (the enroll is refused unless the relay already serves this
    /// device, and a headless relay learns our device ids only from it), then the circle's members.
    /// Unchanged-roster skips keep the publish to relays that have never had it. See `relayintro`.
    async fn introduce_to_joined_relays(self: &Arc<Self>) {
        let current = {
            let p = self.prefs.lock();
            let mut m: HashMap<String, std::collections::BTreeSet<String>> = p
                .relays
                .iter()
                .map(|(c, rs)| {
                    (c.clone(), rs.iter().filter(|h| p.relay_is_active(h)).map(|h| h.to_lowercase()).collect())
                })
                .collect();
            if !p.default_relay.is_empty() && p.relay_is_active(&p.default_relay) {
                m.insert(crate::relayintro::ALL_CIRCLES.to_string(), [p.default_relay.to_lowercase()].into());
            }
            m
        };
        if !self.dyn_state.lock().relay_intro.observe(now_ms(), current) {
            return;
        }
        let ids: Vec<String> = self.social.circles().into_iter().map(|c| c.id).collect();
        let cids = self.dyn_state.lock().relay_intro.drain(&ids);
        if cids.is_empty() {
            return;
        }
        log::info!("introducing to newly joined relay(s): {} circle(s)", cids.len());
        self.publish_device_roster().await;
        self.enroll_circle_members_in(Some(&cids)).await;
    }

    /// [`Self::enroll_circle_members`] for `only` these circles (all when `None`). `force` is the
    /// periodic re-assert (every ~2 min on the backfill tick — faster than iOS/Android's 10-minute
    /// steady gate); the unforced heartbeat call only acts when the member set differs from the one a
    /// relay last accepted, a relay joined, or a failed attempt is due its one-minute retry.
    async fn enroll_circle_members_in(self: &Arc<Self>, only: Option<&[String]>) {
        self.enroll_circle_members_gated(only, true).await
    }

    async fn enroll_circle_members_gated(self: &Arc<Self>, only: Option<&[String]>, force: bool) {
        let me = self.social.my_node_hex();
        let my_dev = self.node_id_hex();
        for c in self.social.circles() {
            if only.is_some_and(|o| !o.contains(&c.id)) {
                continue;
            }
            let relays: Vec<String> = self
                .relays_for(&c.id)
                .into_iter()
                .filter(|h| !h.starts_with("s3:") && h.len() == 64)
                .collect();
            if relays.is_empty() {
                continue;
            }
            let mut members: std::collections::BTreeSet<String> =
                self.social.contact_node_ids(c.id.clone()).into_iter().map(|m| m.to_lowercase()).collect();
            members.insert(me.to_lowercase());
            members.insert(my_dev.to_lowercase());
            if members.len() <= 1 {
                continue;
            }
            let now = now_ms();
            {
                let mut d = self.dyn_state.lock();
                let st = d.enroll.entry(c.id.clone()).or_default();
                let due = crate::relayintro::enroll_due(
                    now,
                    st.last_ms,
                    &st.relays,
                    &relays,
                    force,
                    members != st.members,
                    st.landed || st.last_ms.is_none(),
                );
                if !due {
                    continue;
                }
                st.last_ms = Some(now);
                st.relays = relays.iter().map(|r| r.to_lowercase()).collect();
            }
            let list: Vec<String> = members.iter().cloned().collect();
            let mut landed = false;
            for hex in relays {
                let Some(client) = self.relay_client_for(&hex).await else { continue };
                if client.enroll_members(c.id.clone(), list.clone()).await {
                    landed = true;
                    log::info!("enrolled {} members of {} at {}", list.len(), c.id, &hex[..8.min(hex.len())]);
                }
            }
            let mut d = self.dyn_state.lock();
            let st = d.enroll.entry(c.id.clone()).or_default();
            st.landed = landed;
            if landed {
                st.members = members;
            }
        }
    }

    async fn publish_device_roster_inner(self: &Arc<Self>, force: bool) {
        const ROSTER_REPUBLISH_MS: u64 = 1_800_000; // 30 min
        let Some(r) = self.social.export_own_roster().into_iter().next() else { return };
        let key = format!("haven/devroster/{}", r.account_hex);
        let wire = r.wire;
        if wire.is_empty() {
            return;
        }
        let wire_hash = {
            use std::hash::{Hash, Hasher};
            let mut h = std::collections::hash_map::DefaultHasher::new();
            wire.hash(&mut h);
            h.finish()
        };
        let hosted = self.relay_host.lock().as_ref().map(|h| h.node_id_hex());
        let nodes: Vec<String> = {
            let p = self.prefs.lock();
            p.all_active_relay_hexes().into_iter().filter(|h| !h.starts_with("s3:")).collect()
        };
        let mut skipped = 0usize;
        for node_hex in nodes {
            // Our OWN hosted relay: write straight into the local store (no iroh self-dial).
            if hosted.as_deref() == Some(node_hex.as_str()) {
                if let Some(h) = self.relay_host.lock().as_ref() {
                    h.local_put(key.clone(), wire.clone());
                }
                continue;
            }
            // Already holds these exact bytes and confirmed recently → nothing to say.
            if !force {
                let seen = self.roster_published.lock().get(&node_hex).copied();
                if let Some((hash, at)) = seen {
                    if hash == wire_hash && now_ms().saturating_sub(at) < ROSTER_REPUBLISH_MS {
                        skipped += 1;
                        continue;
                    }
                }
            }
            // Plain-HTTP interface first (the reliable cross-NAT path), else the iroh dial.
            let http_iface = self.relay_http_reachable(&node_hex);
            let short = node_hex.chars().take(8).collect::<String>();
            match &http_iface {
                None => log::info!("devroster relay={short} no HTTP interface — dialing"),
                Some((urls, _)) if urls.iter().all(|u| self.http_url_bad(u)) => {
                    log::info!("devroster relay={short} every HTTP url backed off — dialing")
                }
                _ => {}
            }
            if let Some((urls, token)) = http_iface {
                let mut done = false;
                let mut refused = false;
                for base in urls.iter().filter(|u| !self.http_url_bad(u)) {
                    match self.http_put(base, &token, &key, wire.clone()).await {
                        Ok(()) => {
                            self.mark_relay_ok(&node_hex);
                            self.roster_published.lock().insert(node_hex.clone(), (wire_hash, now_ms()));
                            log::info!("devroster http-put OK relay={short} ({} B)", wire.len());
                            done = true;
                            break;
                        }
                        // The devroster key is permission-FREE, so a refusal here is the relay rejecting
                        // our roster BODY (rollback defense: it already holds a NEWER version of our own
                        // account's roster, usually published by a sibling device) — `note_refused` would
                        // only schedule a heal that repeats this very publish. Still never back the URL
                        // off: this is the one write that authorizes all the others, and sealing it for
                        // two minutes is how a device stays unauthorized far longer than it needs to.
                        Err(RelayErr::Forbidden) => {
                            refused = true;
                            log::info!(
                                "devroster http-put REFUSED relay={} — out-versioned or rejected, adopting theirs",
                                &node_hex.chars().take(8).collect::<String>()
                            );
                        }
                        Err(RelayErr::Unreachable) => self.mark_http_url_bad(base),
                    }
                }
                if done {
                    continue;
                }
                if refused {
                    // The deadlock-breaker (see `adopt_newer_own_roster_and_retry`): this used to fall
                    // through to the iroh dial with the SAME stale wire — refused again (or lost to a
                    // dial cooldown on an HTTP-only relay), so the device stayed unauthorized until a
                    // SIBLING happened to republish a roster containing it. On the matrix fleet that
                    // was a ~20-minute mailbox blackout for every circle on the stub.
                    self.adopt_newer_own_roster_and_retry(&node_hex, &key, &wire, "forbidden").await;
                    continue;
                }
            }
            if let Some(client) = self.relay_client_for(&node_hex).await {
                match client.put(key.clone(), wire.clone()).await {
                    Ok(()) => {
                        self.mark_relay_ok(&node_hex);
                        self.roster_published.lock().insert(node_hex.clone(), (wire_hash, now_ms()));
                    }
                    Err(e) => {
                        self.relay_failed(&node_hex).await;
                        log::info!("devroster put FAIL relay={}: {e}", &node_hex.chars().take(8).collect::<String>());
                        self.adopt_newer_own_roster_and_retry(&node_hex, &key, &wire, &e.to_string()).await;
                    }
                }
            }
        }
        if skipped > 0 {
            log::info!("devroster: {skipped} relay(s) already hold this exact roster — not re-sending {} B each", wire.len());
        }
    }

    /// Recover from a REFUSED publish of our own roster.
    ///
    /// `verify_devroster_put` applies a rollback defense: a validly-signed roster whose version is
    /// strictly OLDER than the one already stored is refused (audit R6). Correct against replay, but a
    /// deadlock for a device that has simply fallen behind another of its own: the publish IS the
    /// bootstrap that authorizes the device, so a refused publish means it can never become
    /// authorized, and every later op (media PUT, media GET, frame-9 forwarding of a call accept) is
    /// forbidden too — the call never connects and blobs never land. `heal_forbidden_relays` cannot
    /// help: it answers a refusal by re-publishing, and the publish is what is refused.
    ///
    /// So adopt what we are being out-versioned by, then publish again at that version. Pulling our
    /// own roster back is safe for the same reason the relay's check is: `ingest_roster_wire` verifies
    /// the ACCOUNT signature, and only our account key could have produced it — a relay can serve it,
    /// never forge it. Mirrors iOS `SharedStore.adoptNewerOwnRosterAndRetry`.
    async fn adopt_newer_own_roster_and_retry(self: &Arc<Self>, node_hex: &str, key: &str, sent: &[u8], error: &str) {
        if !error.to_lowercase().contains("forbidden") {
            return;
        }
        let Some(acct) = self.social.export_own_roster().into_iter().next().map(|r| r.account_hex) else { return };
        let short = node_hex.chars().take(8).collect::<String>();
        log::info!("devroster refused by {short} — pulling the newer roster it holds and re-publishing");
        if !self.fetch_contact_roster(&acct).await {
            log::info!("devroster: could not read our own stored roster back from any relay — still unauthorized on {short}");
            return;
        }
        let Some(fresh) = self.social.export_own_roster().into_iter().next() else { return };
        if fresh.wire == sent {
            log::info!("devroster: adopted roster is identical to the one refused — refusal is NOT a version rollback on {short}");
            return;
        }
        // Retry over the SAME transport ladder as the publish: plain HTTP first (an HTTP-only
        // relay — the matrix stub, a free-CF NAS — never accepts an iroh dial, so retrying only
        // via dial left the recovery dead exactly where it was needed), then the iroh client.
        if let Some((urls, token)) = self.relay_http_reachable(node_hex) {
            for base in urls.iter().filter(|u| !self.http_url_bad(u)) {
                match self.http_put(base, &token, key, fresh.wire.clone()).await {
                    Ok(()) => {
                        self.mark_relay_ok(node_hex);
                        log::info!("devroster put OK relay={short} after adopting its newer roster — this device is authorized again");
                        return;
                    }
                    Err(RelayErr::Forbidden) => {
                        log::info!("devroster STILL refused by {short} over http after adopting");
                        return;
                    }
                    Err(RelayErr::Unreachable) => self.mark_http_url_bad(base),
                }
            }
        }
        let Some(client) = self.relay_client_for(node_hex).await else { return };
        match client.put(key.to_string(), fresh.wire).await {
            Ok(()) => {
                self.mark_relay_ok(node_hex);
                log::info!("devroster put OK relay={short} after adopting its newer roster — this device is authorized again");
            }
            Err(e) => log::info!("devroster STILL refused by {short} after adopting: {e}"),
        }
    }

    /// PULL a CONTACT's device roster from the relays and ingest it — the missing half of
    /// `publish_device_roster`, which only ever PUSHED our own.
    ///
    /// The only other way to learn a contact's roster is frame 27, sent over a DIRECT iroh send on the
    /// periodic sweep. That never arrives when neither peer is directly reachable — two CGNAT
    /// networks, Starlink being the everyday case. Without their roster `account_for_device` cannot map
    /// their signing device to their account, so every device-signed call frame they send us fails the
    /// declared-vs-signer check in `handle_call` and is discarded as a forgery. That is precisely "the
    /// callee answers, the caller sits on Calling forever": their ACCEPT arrives and we throw it away.
    /// The relay held their roster the whole time — nobody ever asked it for one.
    ///
    /// Safe against a hostile relay: `ingest_roster_wire` verifies the ACCOUNT signature over the
    /// DeviceList and refuses anything not bound to the account named in the key, so a relay can serve
    /// these bytes but cannot forge or alter them. Mirrors iOS `SharedStore.fetchContactRoster`.
    async fn fetch_contact_roster(self: &Arc<Self>, account_hex: &str) -> bool {
        let acct = account_hex.to_lowercase();
        if acct.len() != 64 {
            return false;
        }
        let key = format!("haven/devroster/{acct}");
        let short = acct.chars().take(8).collect::<String>();
        let hosted = self.relay_host.lock().as_ref().map(|h| h.node_id_hex());
        // -1 refused, 0 already current, 1 stored (changed). `known` records that we HAVE the
        // roster while still letting the loop ask the remaining relays: stopping at the first one
        // holding a stale-but-equal copy pins this device a version behind its siblings forever.
        let mut known = false;
        let mut ingest = |me: &Arc<Self>, w: Vec<u8>, node: Option<&str>| -> bool {
            let status = me.social.ingest_roster_wire_status(w);
            if status < 0 {
                log::warn!("devroster REFUSED {short} — forged, or a rollback to an older version");
                return false;
            }
            known = true;
            if let Some(n) = node {
                me.mark_relay_ok(n);
            }
            me.authorize_membership();
            if status == 0 {
                return false; // already current — keep looking for a NEWER copy
            }
            log::info!("devroster PULLED {short} — roster CHANGED");
            // Scoped: drain the engine's epoch_moved flags instead of force-resealing EVERY
            // circle (the all-circles bundle was the ~100s stall class). If the keying hasn't
            // advanced yet the flag is unset here and the poll_mailbox drain catches it.
            let moved = me.social.take_epoch_moved_circles();
            if !moved.is_empty() {
                me.reseal_after_epoch_change(moved);
            }
            true
        };

        // Our own hosted store first — no dial, and a relay-hosting device usually already holds it.
        if hosted.is_some() {
            let local = self.relay_host.lock().as_ref().and_then(|h| h.local_get(key.clone()));
            if let Some(w) = local {
                if !w.is_empty() && ingest(self, w, None) {
                    return true;
                }
            }
        }
        let nodes: Vec<String> = {
            let p = self.prefs.lock();
            p.all_active_relay_hexes().into_iter().filter(|h| !h.starts_with("s3:")).collect()
        };
        for node_hex in nodes {
            if hosted.as_deref() == Some(node_hex.as_str()) {
                continue;
            }
            let http_iface = self.relay_http_reachable(&node_hex);
            if let Some((urls, token)) = http_iface {
                for base in urls.iter().filter(|u| !self.http_url_bad(u)) {
                    match self.http_get(base, &token, &key).await {
                        Ok(Some(w)) => {
                            if !w.is_empty() && ingest(self, w, Some(&node_hex)) {
                                return true;
                            }
                        }
                        // A refusal routes through note_refused, so a relay that doesn't know us yet
                        // triggers a roster publish rather than a backoff — same self-heal as media.
                        Err(RelayErr::Forbidden) => self.note_refused(&node_hex, &format!("devroster read for {short}")),
                        Err(RelayErr::Unreachable) => self.mark_http_url_bad(base),
                        _ => {}
                    }
                }
            }
            if let Some(client) = self.relay_client_for(&node_hex).await {
                if let Some(w) = client.get(key.clone()).await {
                    if !w.is_empty() && ingest(self, w, Some(&node_hex)) {
                        return true;
                    }
                }
            }
        }
        known
    }

    /// Re-seal my history under the circle's NEW epoch after a roster change. Throttled: each pass
    /// is a hybrid PQ signature per event, so a burst of roster changes coalesces into one.
    fn reseal_after_epoch_change(self: &Arc<Self>, circle_ids: Vec<String>) {
        const MIN_INTERVAL_MS: u64 = 30_000;
        {
            let mut last = self.last_epoch_reseal.lock();
            let now = now_ms();
            if now.saturating_sub(*last) < MIN_INTERVAL_MS {
                return;
            }
            *last = now;
        }
        let me = self.clone();
        crate::rt::spawn(async move {
            // Scoped: only the circles whose epoch actually moved (Android measured 96s when this
            // re-signed every circle's history per trigger).
            for cid in circle_ids {
                me.backfill_mailbox(&cid).await;
            }
        });
    }

    /// Adopt a relay node for all circles (ADDED to the redundant set, not replacing existing
    /// relays) + tell contacts via frame 19. Accepts a bare 64-hex id **or** the JSON interface
    /// blob printed by `haven-relay` (`{"node","urls","token","derp","turn",…}`) so one paste
    /// learns media HTTP + Haven DERP fabric + TURN and re-announces them to the circle.
    pub async fn adopt_relay(self: &Arc<Self>, node_hex: String) {
        let raw = node_hex.trim();
        let mut hex = raw.to_lowercase();
        let mut urls: Vec<String> = Vec::new();
        let mut token = String::new();
        let mut derp = String::new();
        let mut turn_urls: Vec<String> = Vec::new();
        let mut turn_user = String::new();
        let mut turn_pass = String::new();
        if raw.starts_with('{') {
            let Ok(v) = serde_json::from_str::<serde_json::Value>(raw) else { return };
            hex = v["node"].as_str().unwrap_or_default().trim().to_lowercase();
            urls = v["urls"]
                .as_array()
                .map(|a| {
                    a.iter()
                        .filter_map(|u| u.as_str())
                        .filter(|u| u.starts_with("http"))
                        .map(|u| u.to_string())
                        .collect()
                })
                .unwrap_or_default();
            token = v["token"].as_str().unwrap_or_default().to_string();
            if let Some(d) = v["derp"].as_str() {
                derp = d.trim().trim_end_matches('/').to_string();
            }
            turn_urls = crate::net::parse_turn_urls(&v["turn"]);
            turn_user = v["turnUser"].as_str().unwrap_or_default().to_string();
            turn_pass = v["turnPass"].as_str().unwrap_or_default().to_string();
            if turn_user.is_empty() && !turn_urls.is_empty() {
                turn_user = crate::net::DEFAULT_TURN_USER.to_string();
            }
            if turn_pass.is_empty() && !turn_urls.is_empty() && !token.is_empty() {
                turn_pass = token.clone();
            }
        }
        if hex.len() != 64 {
            return;
        }
        {
            // Explicit adoption overrides a prior Forget AND reactivates the entry — re-adding a
            // previously-deactivated relay always works. Mirrors iOS `add(circleId:nodeHex:)`.
            let mut p = self.prefs.lock();
            p.relay_clear_forget(&hex);        // explicit adoption clears the deletion stamp + records re-add
            p.ensure_relay_entry(&hex, None, false, true);
            p.mark_relay_owner_added(&hex);    // the owner typed / scanned it: their relay, their network
            p.set_relay_added_at(&hex, 0);     // fresh adoption stamp = now()
            if !urls.is_empty() && !token.is_empty() {
                p.set_relay_http(&hex, urls, token);
            }
            if !derp.is_empty() {
                p.set_relay_derp(&hex, &derp);
            }
            if !turn_urls.is_empty() {
                p.set_relay_turn(&hex, turn_urls, &turn_user, &turn_pass);
            }
            let _ = p.save(&self.paths);
        }
        self.refresh_haven_fabric();
        for c in self.social.circles() {
            {
                let mut p = self.prefs.lock();
                let list = p.relays.entry(c.id.clone()).or_default();
                if !list.contains(&hex) {
                    list.push(hex.clone());
                }
                let _ = p.save(&self.paths);
            }
            if let Ok(sealed) = self.social.seal_circle_media(c.id.clone(), self.relay_announce_body(&hex)) {
                let frame = wire::event_payload(&c.id, &sealed);
                for id_hex in self.social.contact_node_ids(c.id.clone()) {
                    self.send_frame(wire::RELAY_NODE, &frame, &id_hex);
                }
            }
            self.backfill_mailbox(&c.id).await;
        }
        // A circle's relays ride self-sync; frame 19 above reaches only the circle's OTHER members,
        // so without this my own devices waited out the periodic pass before they could read a
        // circle that now lives on this relay (e2e multirelay, 2026-10-06).
        self.nudge_self_sync();
        self.poll_mailbox().await;
    }

    /// Normalize a relay hex: lower/trim a Haven node id, but leave a synthetic `s3:<bucket>` id as-is.
    fn norm_relay_hex(node_hex: &str) -> String {
        if node_hex.starts_with("s3:") {
            node_hex.to_string()
        } else {
            node_hex.trim().to_lowercase()
        }
    }

    /// DEACTIVATE a relay across EVERY circle (the old "forget" entry point, now non-destructive):
    /// flip active=false, KEEP its name + circle associations, suppress auto-relearn while inactive, and
    /// drop its cached connection + health. The config survives so it can be reactivated later.
    /// `relays_for` already filters inactive entries out, so it stops being dialed/served immediately.
    /// Mirrors iOS `forget(nodeHex:)`.
    pub async fn forget_relay(self: &Arc<Self>, node_hex: String) {
        let hex = Self::norm_relay_hex(&node_hex);
        {
            let mut p = self.prefs.lock();
            let is_s3 = hex.starts_with("s3:");
            p.ensure_relay_entry(&hex, None, is_s3, false);
            if let Some(e) = p.relay_entries.get_mut(&hex) {
                e.active = false;
            }
            if !p.suppressed_relays.contains(&hex) {
                p.suppressed_relays.push(hex.clone());
            }
            p.relay_stamp_forgot(&hex);   // LWW: stamp forgot now (+ syncs the deletion), re-add only wins if newer
            let _ = p.save(&self.paths);
        }
        self.relay_clients.lock().await.remove(&hex);
        self.relay_health.lock().remove(&hex);
        // A forgotten relay may be wiped — drop its media confirmations so a re-adopted one is re-mirrored.
        self.forget_media_backed_up(&hex);
        self.flush_media_backed_up();
        self.nudge_self_sync(); // the relay deletion (LWW) rides a prompt pass to my other devices
        self.emit_changed();
    }

    /// Reactivate a deactivated relay: flip active=true and clear its suppression + backoff so it's
    /// dialed again. Mirrors iOS `reactivate`.
    pub async fn reactivate_relay(self: &Arc<Self>, node_hex: String) {
        let hex = Self::norm_relay_hex(&node_hex);
        {
            let mut p = self.prefs.lock();
            p.relay_clear_forget(&hex);        // explicit reactivation clears the deletion stamp + records re-add
            p.ensure_relay_entry(&hex, None, hex.starts_with("s3:"), true);
            p.set_relay_added_at(&hex, 0);     // fresh adoption stamp = now()
            let _ = p.save(&self.paths);
        }
        self.relay_health.lock().remove(&hex);
        self.nudge_self_sync(); // the re-add (LWW) rides a prompt pass
        self.emit_changed();
    }

    /// Rename a relay (user-facing label only). Mirrors iOS `rename`.
    pub fn rename_relay(self: &Arc<Self>, node_hex: String, name: String) {
        let hex = Self::norm_relay_hex(&node_hex);
        let trimmed = name.trim();
        if trimmed.is_empty() {
            return;
        }
        let mut p = self.prefs.lock();
        if let Some(e) = p.relay_entries.get_mut(&hex) {
            e.name = trimmed.to_string();
            let _ = p.save(&self.paths);
            drop(p);
            self.emit_changed();
        }
    }

    /// Pick the all-circles default relay (every present + future circle inherits it). Empty = unset.
    /// Mirrors iOS `setDefault`.
    pub fn set_default_relay(self: &Arc<Self>, node_hex: String) {
        let mut p = self.prefs.lock();
        if node_hex.is_empty() {
            p.default_relay.clear();
        } else {
            let hex = Self::norm_relay_hex(&node_hex);
            p.ensure_relay_entry(&hex, None, hex.starts_with("s3:"), true);
            p.default_relay = hex;
        }
        let _ = p.save(&self.paths);
        drop(p);
        self.note_keyless_scope(); // the default is inherited by key-less circles too
        self.nudge_self_sync(); // the default reaches my other devices promptly
        self.emit_changed();
    }

    /// ERASE a relay for good — removes its associations across every circle, its entry, the default, and
    /// its caches. Used by "Delete now" + purge_stale. Mirrors iOS `eraseNow`.
    pub async fn erase_relay(self: &Arc<Self>, node_hex: String) {
        let hex = Self::norm_relay_hex(&node_hex);
        {
            let mut p = self.prefs.lock();
            let served: Vec<String> =
                p.relays.iter().filter(|(_, v)| v.contains(&hex)).map(|(k, _)| k.clone()).collect();
            for list in p.relays.values_mut() {
                list.retain(|h| h != &hex);
            }
            p.relays.retain(|_, v| !v.is_empty());
            // Archive BEFORE the entry and its associations are gone — afterwards there is nothing
            // left to reconstruct it from. Capped at 12 / 30 days: enough to undo a mistake, not a
            // permanent record of every relay the app ever auto-purged.
            if let Some(e) = p.relay_entries.remove(&hex) {
                let now = now_ms();
                let was_default = p.default_relay == hex;
                p.erased_relays.insert(
                    hex.clone(),
                    crate::store::ErasedRelay { entry: e, circles: served, was_default, erased_at: now },
                );
                let cutoff = now.saturating_sub(30 * 24 * 60 * 60 * 1000);
                p.erased_relays.retain(|_, r| r.erased_at > cutoff);
                while p.erased_relays.len() > 12 {
                    if let Some(oldest) = p.erased_relays.values().min_by_key(|r| r.erased_at).map(|r| r.entry.hex.clone()) {
                        p.erased_relays.remove(&oldest);
                    } else {
                        break;
                    }
                }
            }
            if p.default_relay == hex {
                p.default_relay.clear();
            }
            if !p.suppressed_relays.contains(&hex) {
                p.suppressed_relays.push(hex.clone());
            }
            p.relay_stamp_forgot(&hex);   // LWW deletion stamp (+ syncs the deletion to my other devices)
            let _ = p.save(&self.paths);
        }
        self.relay_clients.lock().await.remove(&hex);
        self.relay_health.lock().remove(&hex);
        self.nudge_self_sync(); // …on a prompt pass, not the next periodic one
        self.emit_changed();
    }

    /// Deleted relays that can still be brought back, newest deletion first (the "Deleted relays"
    /// disclosure on the Relays screen). Mirrors iOS `erasedRelays` / Android `erasedRelayList`.
    pub fn erased_relays(&self) -> Vec<crate::store::ErasedRelay> {
        let p = self.prefs.lock();
        let cutoff = now_ms().saturating_sub(30 * 24 * 60 * 60 * 1000);
        let mut out: Vec<_> = p.erased_relays.values().filter(|r| r.erased_at > cutoff).cloned().collect();
        out.sort_by(|a, b| b.erased_at.cmp(&a.erased_at));
        out
    }

    /// Undo a "Delete now": put the entry, its circle associations and (if it held it) the default
    /// pick back, clearing the suppression + deletion stamps so the next self-sync pass cannot read
    /// our own tombstone and delete it again.
    pub async fn restore_erased_relay(self: &Arc<Self>, node_hex: String) {
        let hex = Self::norm_relay_hex(&node_hex);
        {
            let mut p = self.prefs.lock();
            let Some(rec) = p.erased_relays.remove(&hex) else { return };
            let now = now_ms();
            let mut entry = rec.entry.clone();
            entry.active = true;
            entry.last_seen_ms = now;
            entry.added_at_ms = now;   // a re-add stamped NOW beats any sibling's older removal record
            p.relay_entries.insert(hex.clone(), entry);
            for cid in &rec.circles {
                let list = p.relays.entry(cid.clone()).or_default();
                if !list.contains(&hex) {
                    list.push(hex.clone());
                }
            }
            if rec.was_default && p.default_relay.is_empty() {
                p.default_relay = hex.clone();
            }
            p.relay_clear_forget(&hex);   // publish an explicit CLEAR so a sibling's tombstone loses
            let _ = p.save(&self.paths);
        }
        self.relay_health.lock().remove(&hex);   // retry it immediately, not after a backoff
        log::info!("restored deleted relay {}", &hex[..8.min(hex.len())]);
        self.emit_changed();
        self.poll_mailbox().await;
    }

    /// Forget an archived deletion for good (the user chose not to keep the undo around).
    pub fn drop_erased_relay(self: &Arc<Self>, node_hex: String) {
        let hex = Self::norm_relay_hex(&node_hex);
        let mut p = self.prefs.lock();
        if p.erased_relays.remove(&hex).is_some() {
            let _ = p.save(&self.paths);
        }
        drop(p);
        self.emit_changed();
    }

    /// ERASE only relays that are BOTH inactive AND unseen for > 7 days. An ACTIVE relay that's merely
    /// unreachable is never purged. Called on launch + on the sync timer. Mirrors iOS `purgeStale`.
    pub async fn purge_stale_relays(self: &Arc<Self>) {
        let dead = self.prefs.lock().stale_relay_hexes();
        for hex in dead {
            self.erase_relay(hex).await;
        }
    }

    /// Add or remove a single relay's ASSOCIATION with exactly one circle (the per-circle override).
    /// Mirrors iOS `setCircleRelay`.
    pub async fn set_circle_relay(self: &Arc<Self>, node_hex: String, circle_id: String, on: bool) {
        let hex = Self::norm_relay_hex(&node_hex);
        {
            let mut p = self.prefs.lock();
            if on {
                p.relay_clear_forget(&hex);   // turning a relay on for a circle is an explicit re-add
                p.ensure_relay_entry(&hex, None, hex.starts_with("s3:"), true);
                let list = p.relays.entry(circle_id.clone()).or_default();
                if !list.contains(&hex) {
                    list.push(hex.clone());
                }
            } else if let Some(list) = p.relays.get_mut(&circle_id) {
                list.retain(|h| h != &hex);
                if list.is_empty() {
                    p.relays.remove(&circle_id);
                }
            }
            let _ = p.save(&self.paths);
        }
        if on {
            self.backfill_mailbox(&circle_id).await;
        }
        self.nudge_self_sync(); // the per-circle override reaches my other devices promptly
        self.poll_mailbox().await;
        self.emit_changed();
    }

    /// Add an S3 bucket as a (store-and-forward) relay: validate + persist its creds (secret → keychain
    /// via the existing s3_configure path), record an `s3:<bucket>` RelayEntry so it shows in the Relays
    /// list, associate it with every circle, and optionally make it the default. Returns its synthetic id.
    /// Mirrors iOS `addS3Relay`.
    pub async fn add_s3_relay(
        self: &Arc<Self>,
        pub_cfg: store::S3Public,
        secret_key: String,
        name: String,
        set_default: bool,
    ) -> Result<String> {
        let bucket = pub_cfg.bucket.clone();
        let hex = format!("s3:{bucket}");
        // s3_configure validates connectivity, stores the secret in the keychain, and sets prefs.s3.
        self.s3_configure(pub_cfg, secret_key).await?;
        {
            let mut p = self.prefs.lock();
            let label = if name.trim().is_empty() { format!("S3 · {bucket}") } else { name.trim().to_string() };
            p.ensure_relay_entry(&hex, Some(&label), true, true);
            for c in self.social.circles() {
                let list = p.relays.entry(c.id).or_default();
                if !list.contains(&hex) {
                    list.push(hex.clone());
                }
            }
            if set_default {
                p.default_relay = hex.clone();
            }
            let _ = p.save(&self.paths);
        }
        for c in self.social.circles() {
            self.backfill_mailbox(&c.id).await;
        }
        self.nudge_self_sync(); // the circle → bucket mapping reaches my other devices promptly
        self.poll_mailbox().await;
        self.emit_changed();
        Ok(hex)
    }

    /// Full per-relay detail (active + inactive) for the Relays hub. One row per configured RelayEntry,
    /// sorted active-first then by name. Mirrors iOS `allEntries`.
    pub fn relays_detail(&self) -> Vec<RelayDetail> {
        let now = now_ms();
        let hosted = self.relay_host.lock().as_ref().map(|h| h.node_id_hex());
        let prefs = self.prefs.lock();
        let health = self.relay_health.lock();
        let mut out: Vec<RelayDetail> = prefs
            .relay_entries
            .values()
            .map(|e| RelayDetail {
                node_hex: e.hex.clone(),
                name: e.name.clone(),
                active: e.active,
                is_s3: e.is_s3,
                is_default: prefs.default_relay == e.hex,
                hosted: hosted.as_deref() == Some(e.hex.as_str()),
                reachable: health.get(&e.hex).map(|h| h.available(now)).unwrap_or(true),
            })
            .collect();
        out.sort_by(|a, b| match (a.active, b.active) {
            (true, false) => std::cmp::Ordering::Less,
            (false, true) => std::cmp::Ordering::Greater,
            _ => a.name.to_lowercase().cmp(&b.name.to_lowercase()),
        });
        out
    }

    /// The set of relay hexes explicitly associated with a circle (INCLUDING inactive) — for the
    /// per-circle override toggles. Mirrors iOS `explicitRelays(forCircle:)`.
    pub fn circle_relay_hexes(&self, circle_id: &str) -> Vec<String> {
        self.prefs.lock().relays.get(circle_id).cloned().unwrap_or_default()
    }

    /// The redundant ACTIVE relay set for a circle (mirrored writes, fallback reads). Deactivated relays
    /// are filtered out so they aren't dialed/served, but their config survives. Includes the all-circles
    /// default. Mirrors iOS `relays(forCircle:)`.
    fn relays_for(&self, circle_id: &str) -> Vec<String> {
        self.ensure_relay_scope(circle_id);
        self.prefs.lock().active_relays_for(circle_id)
    }

    /// Coalescing window for [`Engine::note_keyless_scope`]; tests park it so a re-scope runs only when called.
    const KEYLESS_RESCOPE_DELAY_MS: u64 = if cfg!(test) { 3_600_000 } else { 500 };

    /// A relay was learned / a circle record landed / the default or a contact changed: re-scope the circles
    /// that had no relay list of their own, off the caller's lock and coalesced. See
    /// [`crate::relayscope::KeylessScopeWatch`].
    fn note_keyless_scope(self: &Arc<Self>) {
        {
            let mut st = self.dyn_state.lock();
            if st.keyless_rescope_pending {
                return;
            }
            st.keyless_rescope_pending = true;
        }
        let me = self.clone();
        crate::rt::spawn(async move {
            crate::rt::sleep(std::time::Duration::from_millis(Self::KEYLESS_RESCOPE_DELAY_MS)).await;
            me.dyn_state.lock().keyless_rescope_pending = false;
            me.rescope_keyless_circles().await;
        });
    }

    /// Backfill each circle that was key-less at the last look and can now use a relay it could not before:
    /// an event authored before the relay was known had uploaded to nowhere. Returns the circles re-sent.
    pub async fn rescope_keyless_circles(self: &Arc<Self>) -> Vec<String> {
        let circles: Vec<String> = self.social.circles().into_iter().map(|c| c.id).collect();
        for c in &circles {
            self.ensure_relay_scope(c);
        }
        let cur: std::collections::HashMap<String, crate::relayscope::ScopeSeen> = {
            let p = self.prefs.lock();
            circles
                .iter()
                .map(|cid| {
                    let keyless = !p.relays.contains_key(cid);
                    let relays = if keyless { p.fallback_relays_for(cid) } else { p.active_relays_for(cid) };
                    (cid.clone(), crate::relayscope::ScopeSeen { keyless, relays: relays.into_iter().collect() })
                })
                .collect()
        };
        let gained = self.dyn_state.lock().keyless_watch.gained(cur);
        if gained.is_empty() {
            return gained;
        }
        log::info!("relay scope: {} key-less circle(s) gained a relay — backfilling", gained.len());
        for cid in &gained {
            self.backfill_mailbox(cid).await;
        }
        self.poll_mailbox().await;
        gained
    }

    /// Keep [`Prefs::relay_scope`] fresh enough to judge `circle_id`: rebuilt when it expires, a
    /// contact joins, or the circle is new to it. A circle created a moment ago is looked up fresh, so
    /// a brand-new private circle is never judged on stale membership. See [`crate::relayscope`].
    fn ensure_relay_scope(&self, circle_id: &str) {
        let now = now_ms();
        let (stale, expired) = {
            let p = self.prefs.lock();
            (p.relay_scope.stale(circle_id, now), p.relay_scope.expired(now))
        };
        if !stale {
            return;
        }
        let me = self.social.my_node_hex().to_lowercase();
        let my_dev = self.social.my_device_node_hex().to_lowercase();
        let members_of = |cid: &str| -> std::collections::HashSet<String> {
            let mut out = std::collections::HashSet::new();
            for a in self.social.contact_node_ids(cid.to_string()) {
                for d in self.social.device_node_ids_for(a.clone()) {
                    out.insert(d.to_lowercase());
                }
                out.insert(a.to_lowercase());
            }
            out.remove(&me);
            out.remove(&my_dev);
            out
        };
        if expired {
            let mut m: std::collections::HashMap<String, std::collections::HashSet<String>> =
                std::collections::HashMap::new();
            for c in self.social.circles() {
                let ms = members_of(&c.id);
                m.insert(c.id, ms);
            }
            for cid in [DEFAULT_CIRCLE, circle_id] {
                if !m.contains_key(cid) {
                    m.insert(cid.to_string(), members_of(cid));
                }
            }
            self.prefs.lock().relay_scope = crate::relayscope::RelayScope::build(now, m);
        } else {
            let ms = members_of(circle_id);
            self.prefs.lock().relay_scope.learn_circle(circle_id, ms);
        }
    }

    /// Relay hexes to MIRROR media to / FETCH media from — the circle's own active relays PLUS every
    /// OTHER active relay this device knows (s3 excluded, deduped). Media keys (`haven/media/<ref>`) are
    /// content-addressed AND permission-free on a relay (unlike membership-gated mailbox keys — a relay
    /// can `ERR forbidden` a device for messages while still storing its media), so a blob may safely
    /// live on ANY relay the members can reach. Broadening beyond the circle's own (possibly all-NAT'd)
    /// relays is what lands media when those are offline but some OTHER known relay is reachable; content
    /// addressing keeps the extra puts idempotent and mesh anti-entropy replicates it back later. Mirrors
    /// iOS `mediaDests(_:)`. Leave MAILBOX (message) paths on `relays_for` — those are membership-gated.
    fn media_dests(&self, circle_id: &str) -> Vec<String> {
        self.ensure_relay_scope(circle_id);
        let p = self.prefs.lock();
        let mut out: Vec<String> = p
            .active_relays_for(circle_id)
            .into_iter()
            .filter(|h| !h.starts_with("s3:"))
            .collect();
        for h in p.all_active_relay_hexes() {
            if !h.starts_with("s3:") && !out.contains(&h) {
                out.push(h);
            }
        }
        out
    }

    fn relay_available(&self, node_hex: &str) -> bool {
        let now = now_ms();
        self.relay_health.lock().get(node_hex).map(|h| h.available(now)).unwrap_or(true)
    }

    fn mark_relay_ok(&self, node_hex: &str) {
        self.relay_health.lock().entry(node_hex.to_string()).or_default().record_success_at(now_ms());
        // Stamp the relay's last-seen so purge_stale never reaps a relay that's actually working, and
        // an inactive relay's stale-clock only counts time since it last succeeded. Mirrors iOS markSeen.
        let mut p = self.prefs.lock();
        if p.relay_entries.contains_key(node_hex) {
            p.relay_mark_seen(node_hex);
            let _ = p.save(&self.paths);
        }
    }

    fn mark_relay_fail(&self, node_hex: &str) {
        let now = now_ms();
        self.relay_health.lock().entry(node_hex.to_string()).or_default().record_failure(now);
    }

    async fn relay_client_for(self: &Arc<Self>, node_hex: &str) -> Option<Arc<RelayClient>> {
        self.relay_client(node_hex, false).await
    }
    /// `even_if_resting`: for what someone just posted, a relay that failed a moment ago is asked all the same.
    async fn relay_client(self: &Arc<Self>, node_hex: &str, even_if_resting: bool) -> Option<Arc<RelayClient>> {
        if crate::netgate::offline() {
            return None;   // HAVEN_NO_NET: no dials (the node is not up either, but say so here)
        }
        // An `s3:<bucket>` relay is a store-and-forward bucket, NOT a dialable iroh node — it's served
        // by the separate `s3_client()` path in upload_event/backfill. Never try to iroh-dial it.
        if node_hex.starts_with("s3:") {
            return None;
        }
        {
            let clients = self.relay_clients.lock().await;
            if let Some(c) = clients.get(node_hex) {
                return Some(c.clone());
            }
        }
        // NEVER dial our OWN node ids (account id — a pre-device-seed leftover in a relay list — or
        // our device id). A self-dial sends iroh's path discovery into a tight loop
        // (open_path_on_all_conns), exploding memory by tens of GB — THE runaway leak. We never need
        // a client to ourselves. Same root cause + fix as iOS/macOS.
        if self.social.my_node_hex().eq_ignore_ascii_case(node_hex)
            || self.social.my_device_node_hex().eq_ignore_ascii_case(node_hex)
        {
            return None;
        }
        if let Some(h) = self.relay_host.lock().as_ref() {
            if h.node_id_hex() == node_hex {
                return None;
            }
        }
        // Skip a relay that's in its backoff window — try the others instead.
        if !even_if_resting && !self.relay_available(node_hex) {
            return None;
        }
        // Warm path (parity with iOS): dial over the messaging node's LONG-LIVED, DERP-established
        // endpoint instead of RelayClient::connect binding a fresh endpoint per client — the cold
        // endpoint restarts DERP discovery every time, which is exactly the cross-NAT 30s timeout
        // while messaging on the same relay path works.
        // Clone the node OUT of the lock before awaiting: `relay_client` is async, and holding a
        // std::sync MutexGuard across an await point is what makes the future non-Send.
        let node = self.node.lock().clone();
        let Some(node) = node else {
            // No messaging node right now: boot, or the fabric rebind's stop→start window. This used
            // to fall back to `RelayClient::connect(device_seed, …)` — a SECOND iroh endpoint bound
            // under this device's key. A relay delivers to the most recent registration of an id,
            // so that clone stole the DERP registration from the real node the moment it came (back)
            // up: the relay actor logged "Another endpoint connected with the same endpoint id. No
            // more messages will be received" (63 times in one e2e run) and inbound relay-path
            // delivery to this leg was dead until the next reconnect kicked it back — the desktop
            // "received after the budget" while its peers were fine. The clone also stayed cached in
            // `relay_clients`, so the fight never ended, and every extra endpoint ran its own
            // net-report loop (a QAD + HTTPS probe of every relay every ~20 s — the net-report storm
            // in tauri.log). Same family as the same-key traps haven-net documents: never a second
            // endpoint under a live key. Not a relay failure either, so no backoff — the next tick
            // finds the node up and dials warm.
            log::debug!(
                "relay {}: messaging node not up — no client this tick",
                &node_hex[..node_hex.len().min(8)]
            );
            return None;
        };
        match node.relay_client(node_hex.to_string()).await {
            Ok(c) => {
                self.relay_clients.lock().await.insert(node_hex.to_string(), c.clone());
                Some(c)
            }
            Err(e) => {
                log::debug!("relay connect failed ({node_hex}): {e}");
                self.mark_relay_fail(node_hex);
                None
            }
        }
    }

    /// On a put/list/get failure: back the relay off and drop its cached connection.
    async fn relay_failed(self: &Arc<Self>, node_hex: &str) {
        self.mark_relay_fail(node_hex);
        self.relay_clients.lock().await.remove(node_hex);
    }

    fn mailbox_key(circle_id: &str, env: &[u8]) -> String {
        let mut h = Sha256::new();
        h.update(env);
        let hex: String = h.finalize().iter().map(|b| format!("{b:02x}")).collect();
        format!("haven/mailbox/{circle_id}/{hex}")
    }

    /// Record a mailbox key as ingested/uploaded; [`Self::flush_seen_mailbox`] persists the set
    /// (call it once after a poll/backfill pass) so the cursor survives restarts.
    fn mark_mailbox_seen(&self, key: String) {
        let mut st = self.dyn_state.lock();
        if st.seen_mailbox.insert(key.clone()) {
            st.seen_journal.note_inserted(&key);
        }
    }
    /// Append the marks since the last flush (the whole set used to be re-joined and rewritten
    /// after every pass — 20+ MB on a mature account); a full rewrite only after removals.
    fn flush_seen_mailbox(&self) {
        let _w = crate::seenjournal::WRITE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let write = {
            let mut st = self.dyn_state.lock();
            let st = &mut *st;
            st.seen_journal.take(&st.seen_mailbox)
        };
        let Some(write) = write else { return };
        if !crate::seenjournal::perform(&write, &self.paths.root.join("mailbox-seen.txt")) {
            self.dyn_state.lock().seen_journal.requeue();
        }
    }

    /// Is `reference` confirmed present on `dest` (relay node hex, or "s3")? See DynState docs.
    /// Which destinations are confirmed to hold each of `refs`, plus every relay this circle
    /// publishes to (even ones holding nothing — that is the case you most need to see).
    ///
    /// Powers the "Where this is stored" sheet. Desktop had no way to answer this at all: the
    /// ledger was private to the engine, so the only route to "which relay actually has my photo"
    /// was reading the log. Apple has had `BackupDetailView` for this since the day the tick said
    /// yes and nobody could fetch anything. Returns `(destination, how many of refs it holds)`.
    pub fn media_backup_rows(&self, circle_id: String, refs: Vec<String>) -> Vec<(String, u32)> {
        let ledger = self.dyn_state.lock().media_backed_up.clone();
        let mut dests: std::collections::BTreeSet<String> =
            self.relays_for(&circle_id).into_iter().collect();
        for entry in &ledger {
            if let Some((dest, reference)) = entry.rsplit_once('|') {
                if refs.iter().any(|r| r == reference) {
                    dests.insert(dest.to_string());
                }
            }
        }
        dests
            .into_iter()
            .map(|dest| {
                let have = refs
                    .iter()
                    .filter(|r| ledger.contains(&format!("{dest}|{r}")))
                    .count() as u32;
                (dest, have)
            })
            .collect()
    }

    /// The relay this app is hosting in-process, or "" when it hosts none. A copy that only ever
    /// reached THIS is a local file write — it looks backed up and nobody else can fetch it.
    pub fn own_hosted_relay_hex(&self) -> String {
        self.relay_link().unwrap_or_default()
    }

    fn media_backed_up_has(&self, dest: &str, reference: &str) -> bool {
        self.dyn_state.lock().media_backed_up.contains(&format!("{dest}|{reference}"))
    }
    fn mark_media_backed_up(&self, dest: &str, reference: &str) {
        let mut st = self.dyn_state.lock();
        if st.media_backed_up.insert(format!("{dest}|{reference}")) {
            st.media_backed_up_dirty = true;
        }
    }
    /// `flush_media_backed_up`, at most every 30 s — a history recovery marks hundreds of refs, and
    /// each flush rewrites the whole ledger file. The in-memory set is authoritative meanwhile; the
    /// next upload pass flushes unconditionally.
    fn flush_media_backed_up_throttled(&self) {
        static LAST: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let now = now_ms();
        let last = LAST.load(std::sync::atomic::Ordering::Relaxed);
        if now.saturating_sub(last) >= 30_000 {
            LAST.store(now, std::sync::atomic::Ordering::Relaxed);
            self.flush_media_backed_up();
        }
    }
    fn flush_media_backed_up(&self) {
        let snapshot = {
            let mut st = self.dyn_state.lock();
            if !st.media_backed_up_dirty {
                return;
            }
            st.media_backed_up_dirty = false;
            st.media_backed_up.iter().cloned().collect::<Vec<_>>().join("\n")
        };
        let _ = crate::fs::write(self.paths.root.join("media-backed-up.txt"), snapshot);
    }
    /// Put one sealed blob on `dest`: in one, or in parts and then their manifest. Parts go by how fast this destination
    /// took the last ones, and an earlier try goes on where it stopped (`mediaresume`, which also says why a part is only
    /// skipped when WE wrote it from THESE bytes). `put` stores a key, `get` reads one, `exists` asks for it (`None`: no answer),
    /// `connection` tells an error of the way there from the relay's own word.
    #[allow(clippy::too_many_arguments)]
    async fn put_media<Er, X, XF, G, GF, P, PF>(
        &self, dest: &str, reference: &str, blob: &[u8], force: bool, exists: X, get: G, put: P, connection: fn(&Er) -> bool,
    ) -> Result<(), Er>
    where
        G: Fn(String) -> GF,
        GF: std::future::Future<Output = Option<Vec<u8>>>,
        X: Fn(String) -> XF,
        XF: std::future::Future<Output = Option<bool>>,
        P: Fn(String, Vec<u8>) -> PF,
        PF: std::future::Future<Output = Result<(), Er>>,
    {
        use crate::mediaresume::{send_parts, PartRecord, PartsUpload};
        // The same file twice at once (just posted, and asked for by a friend) would be cut twice, each in its own way,
        // over the same keys: the second waits, and has nothing left to do when the first got it there.
        let turn = {
            let mut st = self.dyn_state.lock();
            st.upload_turns.retain(|_, t| Arc::strong_count(t) > 1);
            st.upload_turns.entry(format!("{dest}|{reference}")).or_default().clone()
        };
        let (mut there, waited) = match turn.try_lock() {
            Ok(t) => (t, false),
            Err(_) => (turn.lock().await, true),
        };
        if waited && !force && *there == crate::mediaresume::seal_fingerprint(blob) {
            return Ok(());
        }
        let began = web_time::Instant::now();
        let now = || began.elapsed().as_secs_f64();
        let mut speed = self.dyn_state.lock().part_speeds.get(dest).cloned().unwrap_or_default();
        let key = Self::media_key(reference);
        if speed.as_one(blob.len()) {
            let r = put(key.clone(), blob.to_vec()).await;
            match &r {
                Ok(()) => speed.landed(blob.len(), now()),
                Err(e) if connection(e) => speed.failed(blob.len(), now()),
                Err(_) => {}
            }
            self.dyn_state.lock().part_speeds.insert(dest.to_string(), speed.clone());
            if r.is_ok() || speed.as_one(blob.len()) {
                return r;
            }
            log::info!("{}: too slow for {} bytes at once, going on in parts", short(reference), blob.len());
        }
        // Identity of the exact bytes being uploaded: a seal is not byte-stable (see `mediaresume`).
        let fp = crate::mediaresume::seal_fingerprint(blob);
        let seen_key = format!("{dest}|{reference}|{fp}");
        let (prior, seen) = {
            let mut st = self.dyn_state.lock();
            if st.upload_totals.len() > 2_000 {
                st.upload_totals.clear();
            }
            st.upload_totals.insert(reference.to_string(), blob.len());
            let prior = st.media_upload_progress.get(&format!("{dest}|{reference}")).and_then(|v| PartRecord::decode(v));
            st.parts_seen.retain(|_, (_, at)| at.elapsed().as_secs() < 600);
            (prior, st.parts_seen.get(&seen_key).map_or(0, |(n, _)| *n))
        };
        let layout = match exists(key.clone()).await {
            Some(true) => get(key.clone()).await.map(|m| Self::manifest_sizes(&m)).filter(|s| s.iter().sum::<usize>() == blob.len()),
            _ => None,
        };
        let (exists, put) = (&exists, &put);
        let sent = send_parts(
            PartsUpload { size: blob.len(), fp: &fp, force, prior, seen, layout: layout.unwrap_or_default() },
            &mut speed,
            |i| exists(Self::media_chunk_key(reference, i)),
            |i, from, to| put(Self::media_chunk_key(reference, i), blob[from..to].to_vec()),
            connection,
            |r| {
                self.record_media_parts(dest, reference, Some(r));
                self.dyn_state.lock().parts_seen.insert(seen_key.clone(), (r.sizes.len(), web_time::Instant::now()));
            },
            now,
            |ms| crate::rt::sleep(std::time::Duration::from_millis(ms)),
        )
        .await;
        self.dyn_state.lock().part_speeds.insert(dest.to_string(), speed);
        // The manifest is what makes the blob readable, so it is written last, and nothing is left to resume after it.
        put(key, Self::make_manifest(&sent?)).await?;
        self.record_media_parts(dest, reference, None);
        self.dyn_state.lock().parts_seen.remove(&seen_key);
        *there = fp;
        Ok(())
    }

    /// `(fingerprint, windows)` this destination was last given for `reference`, or `None` if we have
    /// no record — which safely means "re-send everything".
    #[cfg(test)]
    fn media_upload_progress(&self, dest: &str, reference: &str) -> Option<(String, usize)> {
        let st = self.dyn_state.lock();
        let r = crate::mediaresume::PartRecord::decode(st.media_upload_progress.get(&format!("{dest}|{reference}"))?)?;
        Some((r.fp, r.sizes.len()))
    }

    /// Remember which parts of THESE sealed bytes are on `dest`. Written after each part, nothing beside the PUT it
    /// follows. Losing the last write or two to a kill is harmless: it understates progress and costs a part sent again.
    /// `None` clears the record: a finished upload needs none.
    fn record_media_parts(&self, dest: &str, reference: &str, r: Option<&crate::mediaresume::PartRecord>) {
        let snapshot = {
            let mut st = self.dyn_state.lock();
            let k = format!("{dest}|{reference}");
            match r {
                None => {
                    if st.media_upload_progress.remove(&k).is_none() {
                        return;
                    }
                }
                Some(r) => {
                    let v = r.encode();
                    if st.media_upload_progress.get(&k) == Some(&v) {
                        return;
                    }
                    st.media_upload_progress.insert(k, v);
                }
            }
            // Bounded like every other durable record here. Eviction only costs a full re-upload of a
            // long-idle ref (the safe direction), never correctness.
            while st.media_upload_progress.len() > 2_000 {
                let victim = match st.media_upload_progress.keys().next() {
                    Some(k) => k.clone(),
                    None => break,
                };
                st.media_upload_progress.remove(&victim);
            }
            st.media_upload_progress
                .iter()
                .map(|(k, v)| format!("{k}\t{v}"))
                .collect::<Vec<_>>()
                .join("\n")
        };
        let _ = crate::fs::write(self.paths.root.join("media-upload-progress.txt"), snapshot);
    }

    /// Forget a destination's media confirmations (relay forgotten/erased) so we re-mirror to it
    /// if it ever comes back. iOS `MediaBackupLedger.forgetDest` parity.
    /// Forget every confirmation for ONE ref, so the next pass re-probes every destination instead of
    /// trusting a verdict that has since turned out to be wrong.
    ///
    /// The ledger is otherwise write-once, which is right while a stored blob is immutable AND
    /// complete — and wrong the moment one isn't. A relay copy missing chunks is never re-examined, so
    /// it stays broken forever while this device keeps reporting the post as safely backed up. The
    /// complement of [`Self::forget_media_backed_up`], which drops a whole destination.
    fn forget_media_backed_up_ref(&self, reference: &str) {
        let mut st = self.dyn_state.lock();
        let before = st.media_backed_up.len();
        let suffix = format!("|{reference}");
        st.media_backed_up.retain(|k| !k.ends_with(&suffix));
        if st.media_backed_up.len() != before {
            st.media_backed_up_dirty = true;
        }
    }

    fn forget_media_backed_up(&self, dest: &str) {
        let mut st = self.dyn_state.lock();
        let before = st.media_backed_up.len();
        let prefix = format!("{dest}|");
        st.media_backed_up.retain(|k| !k.starts_with(&prefix));
        if st.media_backed_up.len() != before {
            st.media_backed_up_dirty = true;
        }
    }

    /// Build (and cache) the BYO S3 mailbox client from prefs + the keychain secret, if configured.
    async fn s3_client(self: &Arc<Self>) -> Option<Arc<S3Mailbox>> {
        if crate::netgate::offline() {
            return None;   // HAVEN_NO_NET: no bucket ops
        }
        if let Some(c) = self.s3.lock().await.as_ref() {
            return Some(c.clone());
        }
        let pub_cfg = self.prefs.lock().s3.clone()?;
        let secret = store::load_s3_secret()?;
        let cfg = S3Config {
            endpoint: pub_cfg.endpoint,
            region: pub_cfg.region,
            bucket: pub_cfg.bucket,
            access_key: pub_cfg.access_key,
            secret_key: secret,
            prefix: pub_cfg.prefix,
        };
        let client = Arc::new(S3Mailbox::new(cfg).ok()?);
        *self.s3.lock().await = Some(client.clone());
        Some(client)
    }

    /// Get something small to one relay, by every way there is (`quicksend::ways`): for what someone just posted. An
    /// address, or a relay, that failed a moment ago is asked all the same.
    async fn send_small(self: &Arc<Self>, node_hex: &str, key: &str, body: &[u8]) -> Small {
        use crate::quicksend::{self, Way};
        let (bases, token) = self.relay_http_reachable(node_hex).unwrap_or_default();
        let resting: HashSet<String> = bases.iter().filter(|b| self.http_url_bad(b)).cloned().collect();
        let ways = quicksend::ways(&bases, &resting);
        let failed: StdMutex<HashSet<String>> = StdMutex::new(HashSet::new());
        let (failed_ref, token_ref) = (&failed, token.as_str());
        let tries: Vec<quicksend::Try<'_, Small>> = ways
            .iter()
            .map(|way| -> quicksend::Try<'_, Small> {
                Box::pin(async move {
                    match way {
                        // It didn't hang, it failed: another connection would do no better.
                        Way::Again(base) if failed_ref.lock().contains(base) => Small::Unreachable,
                        Way::Address(base) | Way::Again(base) => {
                            match self.http_put(base, token_ref, key, body.to_vec()).await {
                                Ok(()) => {
                                    self.clear_http_url_bad(base);
                                    Small::Took(Some(base.clone()))
                                }
                                Err(RelayErr::Forbidden) => Small::Refused,
                                Err(RelayErr::Unreachable) => {
                                    failed_ref.lock().insert(base.clone());
                                    Small::Unreachable
                                }
                            }
                        }
                        Way::Direct => {
                            let Some(client) = self.relay_client(node_hex, true).await else { return Small::Unreachable };
                            match client.put(key.to_string(), body.to_vec()).await {
                                Ok(()) => Small::Took(None),
                                Err(e) if e.to_string().to_lowercase().contains("forbidden") => Small::Refused,
                                Err(_) => {
                                    self.relay_failed(node_hex).await;
                                    Small::Unreachable
                                }
                            }
                        }
                    }
                })
            })
            .collect();
        let (gap, cap) = quicksend::time(body.len());
        let got = quicksend::race(tries, gap, cap, |g| g.values().any(|a| *a != Small::Unreachable)).await;
        let answer = got
            .values()
            .find(|a| matches!(a, Small::Took(_)))
            .or_else(|| got.values().find(|a| **a != Small::Unreachable))
            .cloned()
            .unwrap_or(Small::Unreachable);
        // What goes next doesn't start with an address that said nothing while another way worked.
        let mut failed = failed.lock().clone();
        for (i, way) in ways.iter().enumerate() {
            if let Way::Address(base) = way {
                if !got.contains_key(&i) && (got.is_empty() || got.keys().any(|k| *k > i)) {
                    failed.insert(base.clone());
                }
            }
        }
        if let Small::Took(Some(base)) = &answer {
            failed.remove(base);
        }
        failed.iter().for_each(|b| self.mark_http_url_bad(b));
        answer
    }

    /// One relay's copy of something just written. True once it is there.
    async fn put_event_now(self: &Arc<Self>, node_hex: &str, key: &str, env: &[u8]) -> bool {
        match self.send_small(node_hex, key, env).await {
            Small::Took(_) => {
                self.mark_relay_ok(node_hex);
                self.dyn_state.lock().relay_active = true;
                self.mark_mailbox_seen(format!("put:{node_hex}|{key}"));
                true
            }
            Small::Refused => {
                self.note_refused(node_hex, "mailbox put");
                false
            }
            Small::Unreachable => false,
        }
    }

    /// [`Self::upload_event`] for what someone has just written: pauses after earlier failures don't count, and no way
    /// to a relay is waited out before the next is tried.
    async fn upload_event_now(self: &Arc<Self>, circle_id: &str, env: &[u8]) -> bool {
        self.upload_event_to(circle_id, env, true).await
    }
    async fn upload_event(self: &Arc<Self>, circle_id: &str, env: &[u8]) -> bool {
        self.upload_event_to(circle_id, env, false).await
    }
    async fn upload_event_to(self: &Arc<Self>, circle_id: &str, env: &[u8], now: bool) -> bool {
        let key = Self::mailbox_key(circle_id, env);
        // Landed once = durable (content-addressed; the global key mark is set only on success).
        // Without this, a retry pass re-checking an ALREADY-landed envelope sees every relay
        // seen-filtered away and would misreport failure.
        if self.dyn_state.lock().seen_mailbox.contains(&key) {
            return true;
        }
        let mut landed = false;
        // Per-relay outcome, logged only when the envelope landed NOWHERE (it then waits for the
        // next backfill sweep, minutes away) — the e2e otherwise sees a post that "never" arrived
        // with nothing in the log to say why.
        let mut misses: Vec<String> = Vec::new();
        // 1) Mirror to EVERY configured Haven relay (redundancy). Content-addressed keys make
        //    re-puts idempotent, and a relay in backoff is skipped — graceful fallback.
        //    SYMMETRIC with poll_mailbox's ephemeral fallback: a selfsync-learned circle whose
        //    winning record carried an EMPTY relay list has NO key in prefs.relays (circle-sync
        //    records only ever learn real associations from announces/sync). Its explicit set is
        //    empty, so an authored event (post OR reaction/comment — all funnel through here via
        //    after_author) would upload to ZERO relays and relay-only members (cross-NAT peers,
        //    the matrix stub) would never receive it. So for such a circle, upload to every ACTIVE
        //    relay this device knows — exactly what the poll side reads from. Ephemeral by design:
        //    this never writes prefs.relays.
        self.ensure_relay_scope(circle_id);
        let relay_hexes: Vec<String> = {
            let p = self.prefs.lock();
            let explicit = p.active_relays_for(circle_id);
            if !explicit.is_empty() || p.relays.contains_key(circle_id) {
                explicit
            } else {
                p.fallback_relays_for(circle_id)
            }
        };
        // One info line per authored upload so a future empty-relay-set drop (relays=0 → nothing
        // reaches relay-only members) is visible in the log instead of silently vanishing.
        log::info!(
            "upload_event circle={} relays={}",
            &circle_id.chars().take(16).collect::<String>(),
            relay_hexes.len()
        );
        let hosted = self.relay_host.lock().as_ref().map(|h| h.node_id_hex());
        // PER-(relay,key) skip (iOS parity): the old global "seen once anywhere -> skip forever"
        // starved every relay adopted, recovered, or GC-swept AFTER a key first landed. The
        // epoch-head KEY COMMIT has a stable content-addressed key, so it landed once long ago and
        // never reached the relay a peer actually polls -- their copy of every event sealed under
        // that epoch buffered in pending_epoch forever (the content blackout's sender half).
        let relay_hexes: Vec<String> = {
            let st = self.dyn_state.lock();
            relay_hexes
                .into_iter()
                .filter(|n| !st.seen_mailbox.contains(&format!("put:{n}|{key}")))
                .collect()
        };
        // All relays at once. One after the other, a post stood behind every relay that was away until each way to it had
        // run out of time, with a good one next in line. What is still under way when one has it goes on.
        let relay_hexes = if now {
            let (mine, others): (Vec<String>, Vec<String>) =
                relay_hexes.into_iter().partition(|n| hosted.as_deref() == Some(n.as_str()));
            let (tell, mut told) = tokio::sync::mpsc::unbounded_channel::<bool>();
            for node in others {
                let (me, tell, key, env) = (self.clone(), tell.clone(), key.clone(), env.to_vec());
                crate::rt::spawn(async move {
                    let _ = tell.send(me.put_event_now(&node, &key, &env).await);
                });
            }
            drop(tell);
            let first = async {
                while let Some(took) = told.recv().await {
                    if took { return true; }
                }
                false
            };
            if crate::rt::timeout(std::time::Duration::from_secs(60), first).await.unwrap_or(false) {
                landed = true;
                let _ = crate::rt::timeout(crate::quicksend::OTHERS, async { while told.recv().await.is_some() {} }).await;
            }
            mine
        } else {
            relay_hexes
        };
        for node_hex in relay_hexes {
            // Our OWN hosted relay: store directly into the local mailbox (no iroh self-dial).
            if hosted.as_deref() == Some(node_hex.as_str()) {
                if let Some(h) = self.relay_host.lock().as_ref() {
                    h.local_put(key.clone(), env.to_vec());
                    self.dyn_state.lock().relay_active = true;
                    landed = true;
                }
                self.mark_mailbox_seen(format!("put:{node_hex}|{key}"));
                continue;
            }
            // Plain-HTTP FIRST (an HTTP-mailbox-only host — a cloudflared / free-CF / LAN-NAS relay,
            // the DEFAULT cross-NAT transport — never iroh-dials), then the warm iroh client: the
            // SAME ladder the mailbox poll + hello-put run, in the same order. upload_event was the
            // one mailbox-WRITE path still iroh-only, so an authored envelope could only ride the
            // iroh blob ALPN — which drops on pure-relay cross-NAT paths — and never reached an
            // HTTP-only relay. That is the SEND half of the exact "iOS put via HTTP, Tauri polled
            // via iroh, nothing landed" gap poll_mailbox already fixed on the read side: relay-only
            // members (the matrix stub, cross-NAT peers) never saw this device's posts/reactions.
            let mut put_ok = false;
            if let Some((bases, token)) = self.relay_http_reachable(&node_hex) {
                for base in &bases {
                    if self.http_url_bad(base) {
                        misses.push(format!("{}:{}=cooldown", &node_hex[..8.min(node_hex.len())], base));
                        continue;
                    }
                    match self.http_put(base, &token, &key, env.to_vec()).await {
                        Ok(()) => {
                            self.mark_relay_ok(&node_hex);
                            self.dyn_state.lock().relay_active = true;
                            self.mark_mailbox_seen(format!("put:{node_hex}|{key}"));
                            put_ok = true;
                            landed = true;
                            break;
                        }
                        // Same store behind every URL — a membership refusal stands, don't fall
                        // through to iroh (it would be refused too) or hammer the other bases.
                        Err(RelayErr::Forbidden) => {
                            self.note_refused(&node_hex, "mailbox put");
                            put_ok = true; // "handled" — skip the iroh leg for a refusal
                            break;
                        }
                        Err(RelayErr::Unreachable) => {
                            misses.push(format!("{}:{}=unreachable", &node_hex[..8.min(node_hex.len())], base));
                            self.mark_http_url_bad(base)
                        }
                    }
                }
            }
            if !put_ok {
                if let Some(client) = self.relay_client_for(&node_hex).await {
                    match client.put(key.clone(), env.to_vec()).await {
                        Ok(()) => {
                            self.mark_relay_ok(&node_hex);
                            self.dyn_state.lock().relay_active = true;
                            self.mark_mailbox_seen(format!("put:{node_hex}|{key}"));
                            landed = true;
                        }
                        Err(e) => {
                            log::debug!("mailbox put failed ({node_hex}): {e}");
                            misses.push(format!("{}:iroh={e}", &node_hex[..8.min(node_hex.len())]));
                            self.relay_failed(&node_hex).await;
                        }
                    }
                }
            }
        }
        // 2) BYO S3 bucket — an additional, independent mailbox (also idempotent).
        if let Some(s3) = self.s3_client().await {
            if s3.put(&key, env).await.is_ok() {
                self.dyn_state.lock().relay_active = true;
                landed = true;
            }
        }
        if landed {
            self.mark_mailbox_seen(key);
        } else if !misses.is_empty() {
            log::warn!(
                "upload_event circle={} landed nowhere: {}",
                &circle_id.chars().take(16).collect::<String>(),
                misses.join(", ")
            );
        }
        landed
    }

    async fn backfill_mailbox(self: &Arc<Self>, circle_id: &str) {
        // Mirror upload_event's fallback: a selfsync-learned circle with no explicit relay set
        // (no prefs.relays key) still has somewhere to land if this device knows any active relay,
        // so the catch-up sweep must not short-circuit it the way an S3-less, relay-less circle is.
        self.ensure_relay_scope(circle_id);
        let has_relay = {
            let p = self.prefs.lock();
            !p.active_relays_for(circle_id).is_empty()
                || (!p.relays.contains_key(circle_id) && !p.fallback_relays_for(circle_id).is_empty())
        };
        let has_s3 = self.prefs.lock().s3.is_some();
        if !has_relay && !has_s3 {
            return;
        }
        let envs = self.social.export_my_envelopes(circle_id.to_string());
        self.durable_key_state();
        for env in &envs {
            self.upload_event(circle_id, env).await;
        }
        // TOUCH the same refs on every relay so mailbox GC keeps them (upload_event is
        // seen-set-skipped once an envelope landed ONCE — without this, nothing would ever
        // refresh a live entry and the relay's 30-day TTL would eat real history). Misses
        // are re-PUT inside, so the refresh also repairs a relay that lost our entries.
        self.refresh_mailbox(circle_id, &envs).await;
        self.flush_seen_mailbox();
        self.audit_stored_media(circle_id).await;
        let feed = self.social.feed(circle_id.to_string(), now_ms(), None);
        for item in feed {
            if item.is_me {
                for r in item.media {
                    if self.media.has(&r) {
                        self.upload_media(circle_id, &r).await;
                    }
                }
            }
        }
    }

    /// My own chunked media that a relay is recorded as holding: is it still whole there? A record
    /// of an upload was never looked at again, so a window lost afterwards stayed lost: every
    /// reader got "not found" for it, and this device believed it was stored. A few per pass; one
    /// found whole is not looked at again for a week.
    ///
    /// Only a PARTIAL copy is repaired. An item gone altogether is left alone: a relay whose owner
    /// limits its storage removes old media, and sending it back would undo that. Only media I
    /// posted: mine is the copy that says who may open it.
    pub(crate) async fn audit_stored_media(self: &Arc<Self>, circle_id: &str) {
        use crate::mediaholding::{pick_for_audit, Verdict, AUDIT_PER_PASS};
        let mut mine: Vec<String> = Vec::new();
        for item in self.social.feed(circle_id.to_string(), now_ms(), None) {
            let own = item.is_me.then_some(item.media).into_iter().flatten();
            let said = item.comments.into_iter().filter(|c| c.is_me).flat_map(|c| c.media);
            for r in own.chain(said) {
                if !mine.contains(&r) && self.own_copy_is_chunked(&r) {
                    mine.push(r);
                }
            }
        }
        if mine.is_empty() {
            return;
        }
        let hosted = self.relay_host.lock().as_ref().map(|h| h.node_id_hex());
        let dests: Vec<String> = self
            .media_dests(circle_id)
            .into_iter()
            .filter(|d| !d.starts_with("s3:") && hosted.as_deref() != Some(d.as_str()))
            .collect();
        let candidates: Vec<((String, String), Option<u64>)> = {
            let st = self.dyn_state.lock();
            dests
                .iter()
                .flat_map(|d| mine.iter().map(move |r| (d.clone(), r.clone())))
                .filter(|(d, r)| st.media_backed_up.contains(&format!("{d}|{r}")))
                .map(|(d, r)| {
                    let last = st.media_audited.get(&format!("{d}|{r}")).copied();
                    ((d, r), last)
                })
                .collect()
        };
        let mut checked = false;
        for (dest, reference) in pick_for_audit(candidates, now_ms(), AUDIT_PER_PASS) {
            let Some((urls, token)) = self.relay_http_reachable(&dest) else { continue };
            let Some(base) = urls.iter().find(|u| !self.http_url_bad(u)) else { continue };
            match self.probe_http_hold(&reference, base, &token).await {
                Verdict::Complete | Verdict::Absent => {}
                Verdict::Incomplete => {
                    log::warn!(
                        "media audit: relay {} holds only part of {} — sending it again",
                        &dest[..8.min(dest.len())],
                        short(&reference)
                    );
                    self.forget_media_copy(&dest, &reference);
                    // No record of windows already sent, so every one goes up again from this copy
                    // (windows of two different seals would join into something nobody can open),
                    // and the manifest last.
                    if !self.upload_media(circle_id, &reference).await || !self.media_backed_up_has(&dest, &reference) {
                        continue; // not repaired: due again next pass
                    }
                }
                Verdict::Refused | Verdict::Unreachable => continue,
            }
            self.dyn_state.lock().media_audited.insert(format!("{dest}|{reference}"), now_ms());
            checked = true;
        }
        if checked {
            self.flush_media_audited();
        }
    }

    /// Forget that `dest` holds `reference`, and anything sent to it so far.
    fn forget_media_copy(&self, dest: &str, reference: &str) {
        {
            let mut st = self.dyn_state.lock();
            if st.media_backed_up.remove(&format!("{dest}|{reference}")) {
                st.media_backed_up_dirty = true;
            }
        }
        self.record_media_parts(dest, reference, None);
        self.flush_media_backed_up();
    }

    fn flush_media_audited(&self) {
        let snapshot: Vec<String> =
            self.dyn_state.lock().media_audited.iter().map(|(k, at)| format!("{k}\t{at}")).collect();
        let _ = crate::fs::write(self.paths.root.join("media-audited.txt"), snapshot.join("\n"));
    }

    /// Refresh the liveness of `envs` (my deterministically re-sealed envelopes) on every iroh
    /// relay serving `circle_id` — ONE batched TOUCH per relay bumps their mailbox-GC clocks;
    /// the relay replies with the keys it does NOT hold and those are re-PUT (refresh doubles
    /// as repair). Deliberately ignores the seen-set: "seen" means uploaded once, and this
    /// exists precisely to re-assert entries that already exist. Our own hosted relay is
    /// touched locally (no iroh self-dial); S3 mailboxes have no GC.
    async fn refresh_mailbox(self: &Arc<Self>, circle_id: &str, envs: &[Vec<u8>]) {
        if envs.is_empty() {
            return;
        }
        let by_key: HashMap<String, &Vec<u8>> =
            envs.iter().map(|e| (Self::mailbox_key(circle_id, e), e)).collect();
        let keys: Vec<String> = by_key.keys().cloned().collect();
        let prefix = format!("haven/mailbox/{circle_id}/");
        let hosted = self.relay_host.lock().as_ref().map(|h| h.node_id_hex());
        for node_hex in self.relays_for(circle_id) {
            if hosted.as_deref() == Some(node_hex.as_str()) {
                let misses = match self.relay_host.lock().as_ref() {
                    Some(h) => h.local_touch(keys.clone()),
                    None => continue,
                };
                if let Some(h) = self.relay_host.lock().as_ref() {
                    for k in misses {
                        if let Some(env) = by_key.get(&k) {
                            h.local_put(k, env.to_vec());
                        }
                    }
                }
                continue;
            }
            let Some(client) = self.relay_client_for(&node_hex).await else { continue };
            match client.touch(prefix.clone(), keys.clone()).await {
                Ok(misses) => {
                    self.mark_relay_ok(&node_hex);
                    for k in misses {
                        if let Some(env) = by_key.get(&k) {
                            let _ = client.put(k, env.to_vec()).await;
                        }
                    }
                }
                // Unreachable, or a pre-GC relay without TOUCH — it isn't sweeping, skip safely.
                Err(e) => log::debug!("mailbox touch failed ({node_hex}): {e}"),
            }
        }
    }

    /// See `card_backfill_done`. Runs once, after the first poll (fleet links are up by then).
    fn backfill_profile_cards(self: &Arc<Self>) {
        if self.card_backfill_done.swap(true, std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        let faceless: Vec<String> = self
            .prefs
            .lock()
            .contacts
            .iter()
            .filter(|c| c.emoji.is_empty() && c.avatar.is_empty())
            .map(|c| c.id_hex.clone())
            .collect();
        if faceless.is_empty() {
            return;
        }
        log::info!("card backfill: hello-ing {} appearance-less contact(s)", faceless.len());
        for id in faceless {
            self.send_hello(DEFAULT_CIRCLE, &id);
        }
    }

    /// GET one mailbox key from a relay's HTTP interface, trying each of its addresses in turn.
    /// `None` = nobody had it, or nobody could be asked (a refusal is noted for the roster heal,
    /// a dead address is marked so the next key does not wait on it again).
    async fn http_get_from_relay(self: &Arc<Self>, node_hex: &str, key: &str) -> Option<Vec<u8>> {
        let (bases, token) = self.relay_http_reachable(node_hex)?;
        let tries: Vec<String> = {
            let mut health = self.http_url_bad.lock();
            crate::relayhealth::urls_to_try(&bases, &mut health, now_ms()).into_iter().map(String::from).collect()
        };
        for base in &tries {
            match self.http_get(base, &token, key).await {
                Ok(Some(bytes)) => return Some(bytes),
                Ok(None) => {}
                Err(RelayErr::Forbidden) => {
                    self.note_refused(
                        node_hex,
                        &format!("mailbox get {}", key.rsplit('/').next().unwrap_or(key).chars().take(16).collect::<String>()),
                    );
                }
                Err(RelayErr::Unreachable) => self.mark_http_url_bad(base),
            }
        }
        None
    }

    /// Upgrade stored cleartext relay URLs on public hosts to https, silently and idempotently.
    ///
    /// For each relay holding an `http://` URL on a public host, the `https://` form of the same host
    /// is tried with the usual signed request. Only a verified answer (a certificate the system
    /// trusts, and the relay's own interface document naming this relay: a 404 or any other
    /// service's reply does not count) replaces the http URL; otherwise the entry is left exactly
    /// as it was (it keeps working over the iroh path, and the http URL is not in the active set,
    /// see `Prefs::relay_http`). A relay entry is never removed. Rate-limited to once per ten minutes.
    pub async fn upgrade_relay_http(self: &Arc<Self>) {
        let work: Vec<(String, Vec<String>, String)> = {
            let now = now_ms();
            let mut m = self.relay_interface_refresh_ms.lock();
            if m.get("https-upgrade").is_some_and(|t| now.saturating_sub(*t) < 600_000) {
                return;
            }
            m.insert("https-upgrade".into(), now);
            drop(m);
            let p = self.prefs.lock();
            p.relay_entries
                .values()
                .filter(|e| !e.is_s3 && !e.http_token.is_empty() && e.http_urls.iter().any(|u| crate::store::is_cleartext_public(u)))
                .map(|e| (e.hex.clone(), e.http_urls.clone(), e.http_token.clone()))
                .collect()
        };
        for (hex, urls, token) in work {
            let mut next: Vec<String> = Vec::new();
            let mut changed = false;
            for u in &urls {
                if !crate::store::is_cleartext_public(u) {
                    next.push(u.clone());
                    continue;
                }
                let Some(https) = crate::store::https_form(u) else {
                    next.push(u.clone());
                    continue;
                };
                if next.contains(&https) || urls.contains(&https) {
                    changed = true; // the https form is already held: just drop the cleartext one
                    continue;
                }
                let answer = self.http_get(https.trim_end_matches('/'), &token, crate::net::blobstore::RELAY_INTERFACE_KEY).await;
                if https_upgrade_verified(&answer, &hex) {
                    next.push(https);
                    changed = true;
                } else {
                    next.push(u.clone());
                }
            }
            if changed {
                next.dedup();
                let mut p = self.prefs.lock();
                // Re-check under the lock: the relay may have been re-announced meanwhile.
                if p.relay_entries.get(&hex).is_some_and(|e| e.http_urls == urls) {
                    if let Some(e) = p.relay_entries.get_mut(&hex) {
                        e.http_urls = next;
                    }
                    let _ = p.save(&self.paths);
                }
            }
        }
    }

    pub async fn poll_mailbox(self: &Arc<Self>) {
        {
            let me = self.clone();
            crate::rt::spawn(async move { me.upgrade_relay_http().await });
        }
        // Before the first listing: a linked browser's backlog comes from my other devices.
        self.ensure_history_want();
        // THE EPOCH MOVED -> re-seal my history under it (see `take_epoch_moved`). Asked directly
        // rather than inferred from a roster change, which is only a proxy and missed the rotation
        // and tree-commit cases.
        let moved = self.social.take_epoch_moved_circles();
        if !moved.is_empty() {
            self.reseal_after_epoch_change(moved);
        }
        self.backfill_profile_cards();   // one-shot; hellos queue fine even on the first poll
        let mut changed = false;
        // Content-envelope seen-marks, applied only AFTER persist() lands the engine state
        // holding their events (see the tail of this function).
        let mut pending_marks: Vec<String> = Vec::new();
        // Circles whose peer keys just became usable because a KEY COMMIT actually applied, plus
        // the control keys that did it. Content sitting in this circle's mailbox may have been
        // marked seen back when it could not be opened, so it has to be re-queued — see the
        // repair after the poll loop.
        let mut unlocked_circles: std::collections::HashSet<String> = Default::default();
        let mut applied_control_keys: std::collections::HashSet<String> = Default::default();
        // ONE-SHOT storm-burn repair (iOS/Android parity): earlier builds marked keys seen before
        // the engine state persisted; a kill in the gap burned keys whose events — including
        // friends' KEY COMMITS — never landed. Clear the whole mailbox seen-set once (live-call
        // lanes kept) so everything re-drains under the mark-after-persist contract above.
        // Publish every circle's epoch HEAD (roster + current key commit) once per launch (iOS
        // parity): a member who hasn't posted since a relay was adopted/recovered/GC-swept never
        // re-offers the commit, and peers buffer every event of theirs forever. Cheap: cached
        // commit + per-(relay,key) upload marks make repeats a no-op.
        static LAUNCH_HEADS_PUBLISHED: std::sync::atomic::AtomicBool =
            std::sync::atomic::AtomicBool::new(false);
        if !LAUNCH_HEADS_PUBLISHED.swap(true, std::sync::atomic::Ordering::SeqCst) {
            let cids: Vec<String> = self.social.circles().into_iter().map(|c| c.id).collect();
            for cid in cids {
                let heads = self.social.export_epoch_head(cid.clone());
                self.durable_key_state();
                for head in heads {
                    self.upload_event(&cid, &head).await;
                }
            }
        }
        let repair_marker = self.paths.root.join("repair-storm-burn-v1");
        if !crate::fs::exists(&repair_marker) {
            let removed = {
                let mut st = self.dyn_state.lock();
                let before = st.seen_mailbox.len();
                st.seen_mailbox.retain(|k| k.contains("/__live__/"));
                st.seen_journal.note_removed();
                before - st.seen_mailbox.len()
            };
            let _ = crate::fs::write(&repair_marker, b"1");
            if removed > 0 {
                self.flush_seen_mailbox();
                log::info!("mailbox seen: storm-burn repair forgot {removed} keys — full re-drain");
            }
        }
        // Control-plane blobs ROUTED this pass (hellos to me / durable frame-19 announces) — they
        // change engine/prefs state without being circle events, so they persist+emit on their own.
        let mut routed_control = false;
        let mut relay_announced = false;
        // Circles whose engine state changed this pass — notified ONCE each, after ingest,
        // through notify_circle's freshness + dedupe guards. Notifying per changed ENVELOPE
        // (the old shape) fired for key commits and epoch-rotation re-seals of old history
        // too, so the same "new message" banner repeated forever on a churning circle.
        let mut changed_circles: std::collections::BTreeSet<String> = Default::default();
        // NEW envelopes this pass — fan out to my other linked devices after ingest. Mailbox was
        // the hole in receive-time fan-out: a friend's post landed on whichever of my devices
        // polled first and never reached the rest when their mailbox auth/relay set differed.
        // (`handle_event` already live-delivers for direct/iroh paths.)
        let mut newly_ingested: Vec<(String, Vec<u8>)> = Vec::new();
        // Every id a stored hello can legitimately address to reach THIS device: the account hex
        // (the canonical slot addressing) plus my transport device id(s) — a legacy sender
        // addressed the recipient's TRANSPORT id, and the account-only claim filter dropped those
        // hellos forever (the "circle invite never arrived" leg of the dead hello lane).
        let my_hello_ids: Vec<String> = {
            let acct = self.node_id_hex().to_lowercase();
            let mut ids = vec![acct.clone(), self.social.my_device_node_hex().to_lowercase()];
            for d in self.social.device_node_ids_for(acct) {
                ids.push(d.to_lowercase());
            }
            ids.sort();
            ids.dedup();
            ids
        };
        // (circle_id, relay_node_hex) for every circle × every configured relay — reading from
        // all of them means a message present on any reachable relay still arrives.
        let relay_targets: Vec<(String, String)> = {
            let engine_circles: Vec<String> =
                self.social.circles().into_iter().map(|c| c.id).collect();
            for cid in &engine_circles {
                self.ensure_relay_scope(cid);
            }
            let prefs = self.prefs.lock();
            let mut out: Vec<(String, String)> = prefs
                .relays
                .iter()
                .flat_map(|(cid, list)| list.iter().map(move |hex| (cid.clone(), hex.clone())))
                .collect();
            // Circles the ENGINE holds but no relay announce / synced circle record has wired yet —
            // a fresh selfsync-learned circle whose winning record carried an empty relay list, or a
            // live-adopted DM thread. Un-polled they stay content-less forever (the "photo/DM never
            // lands on the linked desktop" E2E RED), so read them from every ACTIVE relay. Ephemeral
            // by design: prefs.relays (what circle-sync records export) only ever learns real
            // associations from announces/sync, never these fallback guesses.
            for cid in engine_circles {
                if !prefs.relays.contains_key(&cid) {
                    for hex in prefs.fallback_relays_for(&cid) {
                        out.push((cid.clone(), hex));
                    }
                }
            }
            out
        };
        for (circle_id, node_hex) in relay_targets {
            let prefix = format!("haven/mailbox/{circle_id}/");
            // Prefer plain-HTTP mailbox when the relay advertised URLs (matrix stub / free CF /
            // LAN NAS). iroh-only dial fails against an HTTP-mailbox-only host, which is exactly
            // the linked-device RED: iOS put via HTTP, Tauri polled via iroh, nothing landed.
            let mut keys: Vec<String> = Vec::new();
            let mut got_via_http = false;
            // Delta-LIST (the idle radio saver): echo the last digest for this (relay, circle) so
            // an unchanged mailbox is one bodiless 204 instead of a full key dump + N seen-set
            // walks. The fresh digest is only COMMITTED once this pass's GET batch finished with
            // no deferrals — otherwise a 204 next poll would skip keys we listed but never fetched.
            let digest_key = format!("{node_hex}|{circle_id}");
            let mut fresh_digest: Option<String> = None;
            // A browser asks for the listing newest arrival first (`GET /n/`), so what it reads
            // first is what is recent. A relay that cannot say so is listed the plain way.
            let mut newest_first = false;
            let ask_newest = self.is_web_device();
            if let Some((bases, token)) = self.relay_http_reachable(&node_hex) {
                let cached =
                    self.dyn_state.lock().mailbox_list_digests.get(&digest_key).cloned();
                for base in &bases {
                    if self.http_url_bad(base) {
                        continue;
                    }
                    let mut listed = None;
                    if ask_newest && !self.no_newest_listing.lock().contains(base) {
                        match self.http_list_newest(base, &token, &prefix, cached.as_deref()).await {
                            Some(answer) => {
                                newest_first = true;
                                listed = Some(Ok(answer));
                            }
                            None => {
                                self.no_newest_listing.lock().insert(base.clone());
                            }
                        }
                    }
                    let listed = match listed {
                        Some(l) => l,
                        None => self.http_list_delta(base, &token, &prefix, cached.as_deref()).await,
                    };
                    match listed {
                        // 204: byte-identical key set — nothing to walk, nothing to GET.
                        Ok((None, _)) => {
                            got_via_http = true;
                            self.mark_relay_ok(&node_hex);
                            self.dyn_state.lock().relay_active = true;
                            break;
                        }
                        Ok((Some(list), digest)) => {
                            keys = list;
                            fresh_digest = digest;
                            got_via_http = true;
                            self.mark_relay_ok(&node_hex);
                            break;
                        }
                        Err(RelayErr::Forbidden) => {
                            // Name the CIRCLE: a bare "mailbox list" hid WHICH prefix a relay was
                            // refusing (a stale circle vs the one the user is staring at).
                            self.note_refused(
                                &node_hex,
                                &format!(
                                    "mailbox list {}",
                                    &circle_id.chars().take(16).collect::<String>()
                                ),
                            );
                            let _ = self.heal_forbidden_relays().await;
                        }
                        Err(RelayErr::Unreachable) => {
                            self.mark_http_url_bad(base);
                        }
                    }
                }
            }
            if !got_via_http {
                // A browser has no mailbox client over the node transport: every HTTPS address it
                // holds for this relay failed, so ask the relay's node where it is now.
                #[cfg(target_arch = "wasm32")]
                self.refresh_relay_interface_if_needed(&node_hex, false);
                let Some(client) = self.relay_client_for(&node_hex).await else { continue };
                // list() now surfaces transport errors (was unwrap_or_default, which hid a dead
                // dial as an empty mailbox); a failed iroh list here just means try the next relay.
                match client.list(prefix.clone()).await {
                    Ok(k) => { keys = k; self.mark_relay_ok(&node_hex); }
                    Err(_) => continue,
                }
                // We reached this relay over iroh but hold no usable HTTP interface for it —
                // exactly the state a restarted CLI relay (rotated free-tunnel URL) leaves every
                // client in, where mailbox flows and MEDIA silently dies (the blob dial drops
                // cross-NAT). Fetch its self-published interface and adopt + re-announce.
                self.refresh_relay_interface_if_needed(&node_hex, false);
            }
            if !keys.is_empty() {
                self.dyn_state.lock().relay_active = true;
            }
            // A LINKED BROWSER DOES NOT DRAIN THE BACKLOG. What is in a mailbox the first time
            // this device lists it is history: thousands of envelopes in no order, most sealed
            // under keys it never held. Another device of the account hands that over newest
            // first (`historyhandoff`), so what is here now is marked seen unfetched and only
            // what arrives from now on is read. Lanes with their own routing are left alone.
            //
            // Where the relay lists newest first, the newest of the backlog IS read (a browser
            // then shows recent posts with no other device awake), and the next stretch is
            // opened each time the reader reaches the end of the feed.
            let backlog: Vec<String> = keys.iter().filter(|k| historyhandoff::is_backlog_key(k)).cloned().collect();
            let plan = if got_via_http && !backlog.is_empty() {
                self.history_plan_backlog(&digest_key, &backlog, newest_first)
            } else {
                historyhandoff::BacklogPlan::default()
            };
            if !plan.reopen.is_empty() {
                let mut st = self.dyn_state.lock();
                for k in &plan.reopen {
                    st.seen_mailbox.remove(k);
                }
                st.seen_journal.note_removed();
            }
            if !plan.skip.is_empty() {
                let skipped = plan.skip.len();
                for k in plan.skip {
                    self.mark_mailbox_seen(k);
                }
                log::info!(
                    "mailbox circle={}: {skipped} backlog entries left for the history hand-off",
                    &circle_id.chars().take(12).collect::<String>()
                );
            }
            // Cap unopened keys processed per pass. A fat mailbox (matrix stub ~1k entries,
            // mostly `__live__` / history) used to GET+crypto every unseen key every poll →
            // multi-minute 90%+ CPU. 48 opens/pass drains backlog without melting the laptop.
            const MAX_FRESH_PER_PASS: usize = 48;
            let mut fresh = 0usize;
            // A deferral (cap hit, failed GET, or an envelope that only buffered) means listed
            // keys remain un-ingested — the fresh LIST digest must NOT be committed below.
            let mut deferred = false;
            // FETCH SEVERAL AT ONCE. Each GET is a round trip to the relay (through a tunnel, for
            // most), and they used to go one after another: a device with a real history to catch
            // up on, a newly linked browser above all, took the better part of an hour to show
            // it. The keys this pass will open are chosen first, by the same cheap tests the loop
            // below applies, and their bytes are fetched `MAILBOX_FETCH_AT_ONCE` at a time. What
            // is done with each envelope, and in which order, is unchanged.
            let mut prefetched: HashMap<String, Option<Vec<u8>>> = HashMap::new();
            if got_via_http {
                let wanted: Vec<String> = {
                    let st = self.dyn_state.lock();
                    let now = now_ms();
                    keys.iter()
                        .filter(|k| {
                            mailbox_key_wants_fetch(
                                k,
                                st.seen_mailbox.contains(*k),
                                st.control_retry_at.get(*k).copied(),
                                now,
                                &my_hello_ids,
                            )
                        })
                        .take(MAX_FRESH_PER_PASS)
                        .cloned()
                        .collect()
                };
                use futures_util::StreamExt;
                let got: Vec<(String, Option<Vec<u8>>)> = futures_util::stream::iter(wanted)
                    .map(|k| {
                        let (me, node_hex) = (self.clone(), node_hex.clone());
                        async move {
                            let bytes = me.http_get_from_relay(&node_hex, &k).await;
                            (k, bytes)
                        }
                    })
                    .buffer_unordered(MAILBOX_FETCH_AT_ONCE)
                    .collect()
                    .await;
                prefetched.extend(got);
            }
            for key in keys {
                if fresh >= MAX_FRESH_PER_PASS {
                    deferred = true;
                    // More is waiting than one pass opens: say so, and the loop that called us
                    // comes straight back instead of waiting out its 30 s (`mailbox_backlog`).
                    self.mailbox_backlog.store(true, std::sync::atomic::Ordering::SeqCst);
                    break;
                }
                // seen_mailbox is keyed by the content-addressed key, so the same envelope
                // mirrored on several relays is ingested exactly once.
                if self.dyn_state.lock().seen_mailbox.contains(&key) {
                    continue;
                }
                // A control blob we already fetched and could not apply yet: skip the GET until its
                // backoff ages out. It deliberately stays UNSEEN (so it can still apply later), and
                // `deferred` keeps the LIST digest uncommitted so we keep seeing the key.
                {
                    const CONTROL_RETRY_MS: u64 = 120_000;
                    let st = self.dyn_state.lock();
                    if let Some(t) = st.control_retry_at.get(&key) {
                        if now_ms().saturating_sub(*t) < CONTROL_RETRY_MS {
                            drop(st);
                            deferred = true;
                            continue;
                        }
                    }
                }
                // Live-call frames are claimed by the in-call poll — never content; mark & skip.
                if key.contains("/__live__/") {
                    self.mark_mailbox_seen(key);
                    continue;
                }
                // Control-plane blobs are ROUTED below, not fed to receive() (iOS pullMailbox
                // parity): a `__hello__/` blob is a connection request and a `__relay__/` blob is
                // a durable frame-19 announce. Feeding them to receive() burned crypto budget
                // forever (announces never open) or dropped them on the floor (hellos to me).
                let is_hello = key.contains("/__hello__/");
                let is_relay_announce = key.contains("/__relay__/");
                // A hello names its recipient IN THE KEY, so filter BEFORE spending a GET: claim
                // it for any of MY ids, and skip one addressed to someone else WITHOUT marking it
                // seen — it isn't ours to retire (mark-and-drop was how this device buried hellos
                // it would recognize under a later claim set), and unfetched it costs nothing.
                if is_hello {
                    let parts: Vec<&str> = key.split('/').collect();
                    let to = parts
                        .iter()
                        .position(|p| *p == "__hello__")
                        .and_then(|i| parts.get(i + 1))
                        .map(|s| s.to_lowercase());
                    let mine =
                        to.map(|t| my_hello_ids.iter().any(|m| *m == t)).unwrap_or(false);
                    if !mine {
                        continue;
                    }
                }
                // Prefer HTTP GET when we listed over HTTP (same URL set). Most keys were already
                // fetched, several at a time, before this loop (`prefetched`).
                let env = if let Some(got) = prefetched.remove(&key) {
                    got
                } else if got_via_http {
                    self.http_get_from_relay(&node_hex, &key).await
                } else if let Some(client) = self.relay_client_for(&node_hex).await {
                    client.get(key.clone()).await
                } else {
                    None
                };
                let Some(env) = env else {
                    deferred = true;
                    continue;
                };
                // Only mark seen after a successful open (iOS parity). Marking first left
                // epoch-buffered envelopes permanently unretried — the linked-matrix
                // "story green / photo+video RED" shape when commit landed after the first poll.
                let env_len = env.len();
                fresh += 1; // count attempts (open or buffer) toward the pass budget
                if is_hello {
                    // Addressed to me (filtered above the GET) — route into the pending-request
                    // path (the rest of the circle's requests ride the same shared prefix).
                    self.handle_hello(&env);
                    routed_control = true;
                    log::info!(
                        "hello mailbox-ingest circle={}",
                        &circle_id.chars().take(12).collect::<String>()
                    );
                    self.mark_mailbox_seen(key);
                    continue;
                }
                if is_relay_announce {
                    // Durable frame-19: friends who can't iroh-dial the host still learn the relay
                    // (+ public media URLs/token) from the mailbox — iOS handleRelayNode parity.
                    if self.ingest_relay_announce(&env).is_some() {
                        routed_control = true;
                        relay_announced = true;
                    }
                    self.mark_mailbox_seen(key);
                    continue;
                }
                match self.social.receive(circle_id.clone(), env.clone()) {
                    Ok(true) => {
                        // A key commit that ACTUALLY applied unlocks this circle's peer keys —
                        // events already marked seen while unopenable can now be read, so flag the
                        // circle for the re-queue repair below.
                        if matches!(env.first(), Some(0x03)) {
                            unlocked_circles.insert(circle_id.clone());
                            applied_control_keys.insert(key.clone());
                        }
                        pending_marks.push(key);
                        changed = true;
                        changed_circles.insert(circle_id.clone());
                        newly_ingested.push((circle_id.clone(), env));
                        log::info!(
                            "mailbox ingest circle={} via_http={got_via_http} bytes={env_len}",
                            &circle_id.chars().take(12).collect::<String>(),
                        );
                    }
                    // A KEY COMMIT (0x03) or DEVICE ROSTER (0x04) that did NOT take effect must be
                    // retried, never retired. `receive()` answers Ok(false) for a commit whose
                    // committer this device cannot authorize YET — B's roster hasn't landed, or the
                    // commit arrived before it. Marking that key seen burns the ONE blob that would
                    // ever have opened B's content: it is content-addressed, so nothing re-publishes
                    // it, and from then on every envelope B authors parks in pending_epoch forever.
                    // That is the whole "desktop never receives peer-authored content" failure — and
                    // it is silent, because our own account's posts keep arriving over self-sync.
                    // Unfetched costs one LIST entry; burned costs the conversation.
                    Ok(false)
                        if matches!(env.first(), Some(0x03) | Some(0x04)) =>
                    {
                        // Leave it UNSEEN so a later pass can apply it — but BACK OFF. A commit can
                        // be unauthorizable for a long time (126 attempts in one observed run), and
                        // re-GETting + re-verifying it every poll is a measurable tax on a leg that
                        // is already the slowest in the fleet. Retry roughly every 2 minutes.
                        // Stamp it; the loop head skips the GET entirely until the stamp ages out.
                        self.dyn_state.lock().control_retry_at.insert(key.clone(), now_ms());
                        log::debug!(
                            "mailbox control blob not yet applicable circle={} key={} — UNSEEN, retry later",
                            &circle_id.chars().take(12).collect::<String>(),
                            key.rsplit('/').next().unwrap_or(&key).chars().take(16).collect::<String>(),
                        );
                        deferred = true; // don't commit the LIST digest: we must see this key again
                    }
                    Ok(false) => {
                        // Duplicate (nothing changed) or BUFFERED until its key/roster arrives —
                        // mark seen EITHER way: the pending buffer is durable (persist() runs right
                        // after this loop), so the mailbox copy is redundant. Leaving false-returns
                        // unseen melted the relay-hosting Mac once convergence made re-applied
                        // commits honest no-ops: a storm-wiped seen-set re-fetched and re-decrypted
                        // thousands of envelopes on every poll, forever.
                        log::debug!(
                            "mailbox receive no-op circle={} key={} bytes={env_len} (buffered/dup) — marked seen",
                            &circle_id.chars().take(12).collect::<String>(),
                            key.rsplit('/').next().unwrap_or(&key).chars().take(16).collect::<String>(),
                        );
                        pending_marks.push(key);
                    }
                    Err(e) => {
                        // Hard per-key failure (malformed envelope, verify error). Re-fetching the
                        // SAME bytes cannot improve — mark seen; the deterministic re-seal backstop
                        // delivers a fresh copy under a new key if the content still matters.
                        log::warn!(
                            "mailbox receive FAILED circle={} key={} bytes={env_len}: {e} — marked seen",
                            &circle_id.chars().take(12).collect::<String>(),
                            key.rsplit('/').next().unwrap_or(&key).chars().take(16).collect::<String>(),
                        );
                        pending_marks.push(key);
                    }
                }
            }
            if !deferred {
                if let Some(d) = fresh_digest {
                    self.dyn_state.lock().mailbox_list_digests.insert(digest_key, d);
                }
            }
        }
        // BYO S3 bucket mailbox (the same circle-sealed envelopes, in the user's own bucket).
        if let Some(s3) = self.s3_client().await {
            for c in self.social.circles() {
                let keys = s3.list(&format!("haven/mailbox/{}", c.id)).await.unwrap_or_default();
                if !keys.is_empty() {
                    self.dyn_state.lock().relay_active = true;
                }
                for key in keys {
                    if self.dyn_state.lock().seen_mailbox.contains(&key) {
                        continue;
                    }
                    let env = match s3.get(&key).await {
                        Ok(Some(e)) => e,
                        _ => continue,
                    };
                    match self.social.receive(c.id.clone(), env.clone()) {
                        Ok(true) => {
                            pending_marks.push(key);
                            changed = true;
                            changed_circles.insert(c.id.clone());
                            newly_ingested.push((c.id.clone(), env));
                        }
                        // Duplicate/buffered-durable/garbage: seen either way (see the relay-path
                        // comment above — unmarked false-returns re-fetch forever).
                        Ok(false) => pending_marks.push(key),
                        Err(e) => {
                            log::warn!(
                                "s3 mailbox receive FAILED circle={} key={}: {e} — marked seen",
                                &c.id.chars().take(12).collect::<String>(),
                                key.rsplit('/').next().unwrap_or(&key).chars().take(16).collect::<String>(),
                            );
                            pending_marks.push(key);
                        }
                    }
                }
            }
        }
        // A NEW key commit landed: re-queue that circle's mailbox content (minus the control keys
        // we just applied). Without this, a device that once marked an event seen while it could
        // not be opened never looks at it again — the key that would have opened it arrives later,
        // and the content stays dark forever even though it is still sitting on the relay. This is
        // the repair for installs already in that state; the two fixes above only stop NEW damage.
        // iOS FeedView parity, damper included: competing (account, epoch) commits are normal, so
        // an undamped re-queue would re-fetch and re-decrypt the whole mailbox every poll.
        // DISABLED (measured): re-queuing did NOT recover the content, because the key commit that
        // would open it is not merely missing — it is UNAUTHORIZABLE on this device (126 "control
        // blob not yet applicable" vs 2 unlocks in one run). So every re-queue re-fetched and
        // re-decrypted the circle's whole mailbox, everything re-buffered, all of it was marked
        // seen again, and the next unlock repeated it. That storm pushed own-account gates
        // (profile, story, music) past their budgets. Re-enable only once a peer's key commit can
        // actually apply — see the devroster note in the task; until then this is pure cost.
        if false && !unlocked_circles.is_empty() {
            const REQUEUE_DAMPER_MS: u64 = 10 * 60 * 1000;
            let now = now_ms();
            let mut requeued_any = false;
            for cid in &unlocked_circles {
                {
                    let mut st = self.dyn_state.lock();
                    let due = st
                        .seen_requeued_at
                        .get(cid)
                        .map(|t| now.saturating_sub(*t) >= REQUEUE_DAMPER_MS)
                        .unwrap_or(true);
                    if !due {
                        continue;
                    }
                    st.seen_requeued_at.insert(cid.clone(), now);
                    let needle = format!("haven/mailbox/{cid}/");
                    let before = st.seen_mailbox.len();
                    // Keep the control keys just applied (re-reading them is pure waste) and the
                    // live-call lane (claimed by the in-call poll, never content).
                    st.seen_mailbox.retain(|k| {
                        !k.contains(&needle)
                            || k.contains("/__live__/")
                            || applied_control_keys.contains(k)
                    });
                    let dropped = before.saturating_sub(st.seen_mailbox.len());
                    if dropped > 0 {
                        st.seen_journal.note_removed();
                        requeued_any = true;
                        log::info!(
                            "key commit unlocked circle={} — re-queued {dropped} mailbox keys",
                            &cid.chars().take(12).collect::<String>()
                        );
                    }
                }
                // Drop the LIST digests for this circle too, or the next poll answers 204
                // ("unchanged") and we never re-list the keys we just un-marked.
                self.dyn_state
                    .lock()
                    .mailbox_list_digests
                    .retain(|k, _| !k.ends_with(&format!("|{cid}")));
            }
            if requeued_any {
                self.flush_seen_mailbox();
            }
        }
        if relay_announced {
            self.refresh_haven_fabric();
        }
        for cid in changed_circles {
            self.notify_circle(&cid);
        }
        if routed_control && !changed {
            // A hello/announce changed engine/prefs state without any circle event ingesting.
            self.persist();
            self.emit_changed();
        }
        if changed {
            if !newly_ingested.is_empty() {
                let payloads: Vec<Vec<u8>> = newly_ingested
                    .iter()
                    .map(|(cid, env)| wire::event_payload(cid, env))
                    .collect();
                self.live_deliver_many_to_my_devices(wire::EVENT, payloads);
                // Push leg of the same fan-out: a silent syncSelf wake with the inline event so my
                // SLEEPING devices ingest without their own mailbox round-trip (iOS parity; capped
                // — a cold-drain backlog still converges via their poll).
                for (_cid, env) in newly_ingested.iter().take(3) {
                    self.push_wake(
                        &self.node_id_hex(),
                        None,
                        Some(base64::engine::general_purpose::STANDARD.encode(env)),
                        true,
                    );
                }
            }
            self.bump_activity(); // a message arrived → keep sync tight while the conversation is live
            self.persist();
            self.emit_changed();
            self.request_missing_media();
        }
        // Seen-marks STRICTLY AFTER the persist() calls above land the engine state (iOS parity):
        // marking (and flushing the seen file) ahead of the engine save let a kill burn keys whose
        // events — including friends' KEY COMMITS — never landed; all content beneath the push
        // layer went dark fleet-wide. Control-plane marks above are idempotent routes, and their
        // file flush also happens here, after the saves.
        //
        // ...but "after persist()" only holds when a persist actually RAN. Both branches above are
        // conditional: a pass whose envelopes merely BUFFERED (receive() -> Ok(false), waiting on
        // the author's key commit) leaves changed == false and routed_control == false, so nothing
        // was saved — while the buffered keys below are still written to the seen file. The engine
        // state holding pending_epoch dies with the process and those keys are never re-fetched.
        // It is self-reinforcing: the KEY COMMIT itself buffers, gets marked seen, is never fetched
        // again, and from then on nothing that peer authors can ever be opened. Own-account content
        // hides the damage because it also rides self-sync, which persists separately — which is
        // precisely the asymmetry the E2E fleet showed (peer posts/DMs/reactions/comments "never"
        // on desktop, everything from our own devices fine).
        //
        // REVERTED (measured): saving on every buffered-only pass costs more than it buys here.
        // Desktop's persist() writes the whole engine state, and doing it per poll pass took this
        // leg from 2.5s convergence to 57-68s and pushed own-account gates (story, music) past
        // their budgets — while NOT fixing the peer-content loss it was aimed at. The durability
        // hole it targeted is real but narrow (a kill in the window between buffering and the next
        // state-changing pass); the fix for it has to be a cheap targeted save of pending_epoch,
        // not a full-state write per poll. Tracked rather than papered over.
        //
        // What actually protects the content is NOT burning the key commit — see the Ok(false)
        // control-blob arm above, which leaves it unseen so a later pass can apply it.
        if !pending_marks.is_empty() && self.persist_failed.load(std::sync::atomic::Ordering::SeqCst) && !self.persist() {
            // A full disk, or a file that can't be written: what this pass fetched is only in memory. Left
            // unmarked, it is fetched again; marked, it would be gone at the next start.
            return;
        }
        for k in pending_marks {
            self.mark_mailbox_seen(k);
        }
        self.flush_seen_mailbox();
    }

    /// Notify about a circle whose state just changed — but only when its newest INBOUND item
    /// is genuinely fresh (< 10 min) and hasn't been notified before (persisted dedupe). The
    /// change signal alone also fires for key commits, backfilled history, and epoch-rotation
    /// re-seals of old events; none of those deserve a banner.
    fn notify_circle(self: &Arc<Self>, circle_id: &str) {
        let feed = self.social.feed(circle_id.to_string(), now_ms(), None);
        let announced = |id: &str| self.dyn_state.lock().notified.contains(&format!("{circle_id}:{id}"));
        let Some(newest) = alerthold::newest_news(&feed, announced) else { return };
        if now_ms().saturating_sub(newest.created_at) > 10 * 60 * 1000 {
            return;
        }
        let key = format!("{circle_id}:{}", newest.id);
        {
            let mut st = self.dyn_state.lock();
            if !st.notified.insert(key) {
                return;
            }
            // Cheap cap — the recency guard is what really stops ancient items re-notifying.
            if st.notified.len() > 2000 {
                st.notified.clear();
            }
            st.notified_dirty = true;
        }
        self.flush_notified();
        // Kind-aware copy (parity with Apple PushBanner / Android notifyInbound).
        let circle_name = self
            .social
            .circles()
            .into_iter()
            .find(|c| c.id == circle_id)
            .map(|c| c.name)
            .unwrap_or_else(|| "your circle".into());
        let author = self.display_name(&newest.author_short);
        let media_refs: Vec<&str> = newest.media.iter().map(|s| s.as_str()).collect();
        let copy = if newest.story {
            haven_p2p::pushbanner::for_post(circle_id, &circle_name, &newest.body, &media_refs, true)
        } else if newest.body.trim().is_empty()
            && newest.media.is_empty()
            && !newest.reactions.is_empty()
        {
            // Pure reaction bumps leave body empty with a reaction list (Android parity).
            let emoji = newest
                .reactions
                .first()
                .map(|r| r.emoji.as_str())
                .unwrap_or("");
            haven_p2p::pushbanner::for_reaction(emoji, circle_id)
        } else {
            haven_p2p::pushbanner::for_post(circle_id, &circle_name, &newest.body, &media_refs, false)
        };
        let detail = self
            .prefs
            .lock()
            .notification_detail
            .clone()
            .unwrap_or_else(|| "full".into());
        let (use_name, body) = haven_p2p::pushbanner::display_body(
            &copy.body,
            Some(&copy.private_body),
            Some(copy.kind),
            &detail,
        );
        let title: String = if use_name {
            if author.is_empty() { "Someone".into() } else { author }
        } else {
            "Haven".into()
        };
        // The tap target: DMs open the Messages thread, circle posts open the post — routed through
        // the same DeepLink table a pasted link uses. (The OS toast itself still only raises the
        // window — see notify_with_link — but the in-app toast and the bell row both jump.)
        let link = wire::interaction_link(circle_id, Some(&newest.id));
        // PREFETCH-BEFORE-NOTIFY: pull the item's small companions (thumbs, posters, images) so
        // that by the time the user acts on the banner the card has real pixels, not placeholders.
        // Bounded + time-capped; videos never prefetch here.
        let mut prefetch: Vec<String> = Self::small_companion_refs(&newest.media);
        prefetch.extend(
            haven_p2p::mediavariants::display_refs(&newest.media)
                .into_iter()
                .filter(|r| r.starts_with("img_") || r.starts_with("i:")),
        );
        prefetch.dedup();
        prefetch.truncate(4);
        prefetch.retain(|r| !LocalMedia::is_synthetic(r) && !self.media.has(r) && !self.evicted_contains(r));
        let me = self.clone();
        let cid = circle_id.to_string();
        crate::rt::spawn(async move {
            for r in &prefetch {
                let _ = crate::rt::timeout(
                    std::time::Duration::from_secs(5),
                    me.fetch_media_healing(&cid, r),
                )
                .await;
            }
            if !prefetch.is_empty() {
                me.emit_changed();
            }
            me.notify_with_link(&title, &body, Some(&link));
        });
    }

    // ---- `thumb:` companions (MediaVariants parity — tiny compose-time previews) ----------

    /// `thumb:<content>:<thumb>` → (content, thumb). Desktop mirror of Apple
    /// `MediaVariants.parseThumb` (the Rust core doesn't carry thumb helpers yet).
    fn parse_thumb_marker(r: &str) -> Option<(&str, &str)> {
        let rest = r.strip_prefix("thumb:")?;
        let colon = rest.rfind(':')?;
        let (content, thumb) = rest.split_at(colon);
        let thumb = &thumb[1..];
        if content.is_empty() || thumb.is_empty() {
            None
        } else {
            Some((content, thumb))
        }
    }

    /// Every thumb image ref a media list declares (≤32KB by contract — prefetched everywhere).
    fn thumb_refs(media: &[String]) -> Vec<String> {
        media.iter().filter_map(|r| Self::parse_thumb_marker(r).map(|(_, t)| t.to_string())).collect()
    }

    /// `preview:<content>:<preview>` → (content, preview) — the 512px preview tier
    /// (docs/PREVIEW-TIER-DESIGN.md). Same shape as `thumb:`; Apple/Android `MediaVariants.parsePreview`.
    fn parse_preview_marker(r: &str) -> Option<(&str, &str)> {
        let rest = r.strip_prefix("preview:")?;
        let colon = rest.rfind(':')?;
        let (content, preview) = rest.split_at(colon);
        let preview = &preview[1..];
        if content.is_empty() || preview.is_empty() {
            None
        } else {
            Some((content, preview))
        }
    }

    /// The small companions a receiver prefetches for an item, previews first: previews (≤8 KB — the
    /// only media a satellite sender uploads at all), thumbs, then posters. Each is named only inside
    /// its marker, never listed bare, so a loop over `media` never asks for one. Previews were missing
    /// from every desktop fetch path, so a satellite post's preview sat on the relay unrequested
    /// (e2e `satellite preview blob (stub→) → desktop`). Apple/Android `MediaVariants.prefetchCompanions`.
    fn small_companion_refs(media: &[String]) -> Vec<String> {
        let previews = media.iter().filter_map(|r| Self::parse_preview_marker(r).map(|(_, p)| p.to_string()));
        let posters = media
            .iter()
            .filter_map(|r| haven_p2p::mediavariants::parse_poster(r).map(|(_, p)| p.to_string()));
        let mut out: Vec<String> = Vec::new();
        for r in previews.chain(Self::thumb_refs(media)).chain(posters) {
            if !out.contains(&r) {
                out.push(r);
            }
        }
        out
    }

    /// Relay-upload order for a fresh post's media: thumbs FIRST (tiny — they unblock every
    /// member's placeholder), then posters, then content in list order. Markers/synthetic refs
    /// (they carry no bytes) are dropped. Mirrors Apple `MediaVariants.uploadOrder`.
    fn upload_order(media: &[String]) -> Vec<String> {
        let thumbs = Self::thumb_refs(media);
        let posters: Vec<String> = media
            .iter()
            .filter_map(|r| haven_p2p::mediavariants::parse_poster(r).map(|(_, p)| p.to_string()))
            .collect();
        let rank = |r: &String| {
            if thumbs.contains(r) {
                0
            } else if posters.contains(r) {
                1
            } else {
                2
            }
        };
        // Thumbs ride only inside their marker, so surface them explicitly, then the real refs.
        let mut out: Vec<String> = thumbs.clone();
        out.extend(media.iter().filter(|r| !LocalMedia::is_synthetic(r)).cloned());
        out.dedup();
        let mut indexed: Vec<(usize, String)> = out.into_iter().enumerate().collect();
        indexed.sort_by_key(|(i, r)| (rank(r), *i));
        let mut seen = std::collections::HashSet::new();
        indexed.into_iter().map(|(_, r)| r).filter(|r| seen.insert(r.clone())).collect()
    }

    fn flush_notified(&self) {
        let snapshot = {
            let mut st = self.dyn_state.lock();
            if !st.notified_dirty {
                return;
            }
            st.notified_dirty = false;
            st.notified.iter().cloned().collect::<Vec<_>>().join("\n")
        };
        let _ = crate::fs::write(self.paths.root.join("notified.txt"), snapshot);
    }

    /// Configure (and verify) a BYO S3/R2/B2 bucket. Stores the secret in the keychain, the rest
    /// in prefs, caches the client, and back-fills + polls. Errors if the bucket can't be reached.
    pub async fn s3_configure(self: &Arc<Self>, pub_cfg: store::S3Public, secret_key: String) -> Result<()> {
        let cfg = S3Config {
            endpoint: pub_cfg.endpoint.clone(),
            region: pub_cfg.region.clone(),
            bucket: pub_cfg.bucket.clone(),
            access_key: pub_cfg.access_key.clone(),
            secret_key: secret_key.clone(),
            prefix: pub_cfg.prefix.clone(),
        };
        let client = S3Mailbox::new(cfg)?;
        // Connectivity / auth check.
        client.list("haven/mailbox").await.map_err(|e| anyhow::anyhow!("bucket unreachable: {e}"))?;
        store::save_s3_secret(&secret_key)?;
        {
            let mut p = self.prefs.lock();
            p.s3 = Some(pub_cfg);
            p.save(&self.paths)?;
        }
        *self.s3.lock().await = Some(Arc::new(client));
        let me = self.clone();
        crate::rt::spawn(async move {
            for c in me.social.circles() {
                me.backfill_mailbox(&c.id).await;
            }
            me.poll_mailbox().await;
        });
        Ok(())
    }

    pub async fn s3_clear(self: &Arc<Self>) {
        {
            let mut p = self.prefs.lock();
            p.s3 = None;
            let _ = p.save(&self.paths);
        }
        store::delete_s3_secret();
        *self.s3.lock().await = None;
        self.emit_changed();
    }

    pub fn s3_status(&self) -> Option<store::S3Public> {
        self.prefs.lock().s3.clone()
    }

    // ---- cross-device media bytes (frame 3 request / frame 5 sealed chunks) -------------

    fn media_key(reference: &str) -> String {
        format!("haven/media/{reference}")
    }
    // Chunks live in a SIBLING dir "<ref>.p/", not nested under the manifest key "haven/media/<ref>":
    // a disk relay maps each key segment to a directory, so "<ref>/<i>" would force "<ref>" to be both a
    // manifest FILE and a chunk DIRECTORY (a collision that fails the manifest write). "<ref>.p" is distinct.
    fn media_chunk_key(reference: &str, i: usize) -> String {
        format!("haven/media/{reference}.p/{i}")
    }
    // Scope marker (core `blobstore::media_scope_key`): PUT to a relay BEFORE the blob, it scopes the
    // ref to the circle it was posted in, so relay mesh replication carries it only to relays that
    // serve that circle — never to a friend's relay that merely shares some OTHER circle with us. A
    // relay that doesn't serve the circle refuses the marker (403) and is then no destination for this
    // circle's media. Blob keys are unchanged, so readers (and older clients/relays) are unaffected.
    fn media_scope_key(reference: &str, circle_id: &str) -> String {
        crate::net::blobstore::media_scope_key(reference, circle_id)
    }

    /// "<node>|<circle>" → until-ms: that relay refused to scope media into that circle.
    fn scope_refusals() -> &'static StdMutex<HashMap<String, u64>> {
        static REFUSED: std::sync::OnceLock<StdMutex<HashMap<String, u64>>> = std::sync::OnceLock::new();
        REFUSED.get_or_init(|| StdMutex::new(HashMap::new()))
    }
    fn scope_refused(node_hex: &str, circle_id: &str) -> bool {
        Self::scope_refusals().lock().get(&format!("{node_hex}|{circle_id}")).is_some_and(|until| *until > now_ms())
    }
    /// A relay refused this circle's scope marker. One of the circle's OWN relays is enrollment lag
    /// (heal + retry like any refusal); any other relay simply doesn't serve the circle, so it is no
    /// media destination for it (re-checked after 30 min).
    fn note_scope_refused(&self, node_hex: &str, circle_id: &str, own: bool) {
        if own {
            self.note_refused(node_hex, "media scope");
            return;
        }
        let mut m = Self::scope_refusals().lock();
        if m.len() > 4096 {
            m.clear();
        }
        m.insert(format!("{node_hex}|{circle_id}"), now_ms() + 30 * 60_000);
        log::info!("relay {} doesn't serve {} — not a media destination for it",
                   &node_hex[..8.min(node_hex.len())], short(circle_id));
    }

    // ---- Chunked media transfer (large-blob fix) -----------------------------------------------
    // A relay/S3 blob is capped at MAX_BLOB = 256 MB (core/haven-net). Large sealed videos (600 MB+)
    // stored as ONE blob under "haven/media/<ref>" exceed that → a GET truncates and the receiver can't
    // play them. Fix: slice the SEALED bytes into 8 MB chunks under "haven/media/<ref>/<i>" and store a
    // tiny manifest under "haven/media/<ref>". Download fetches chunks IN ORDER and appends to a temp file
    // on disk (streaming — never the whole blob in RAM). Small media (<= one chunk) stays a single sealed
    // blob (no manifest) for back-compat. BYTE-IDENTICAL to iOS/macOS + Android (same 8 MB size, key
    // scheme, and manifest bytes: a 9-byte magic then JSON).
    fn make_manifest(sizes: &[usize]) -> Vec<u8> {
        let total: usize = sizes.iter().sum();
        let json = serde_json::json!({ "v": 1, "chunks": sizes.len(), "total": total, "sizes": sizes });
        let mut out = MEDIA_MANIFEST_MAGIC.to_vec();
        out.extend_from_slice(&serde_json::to_vec(&json).unwrap_or_else(|_| b"{}".to_vec()));
        out
    }
    /// If `blob` is a chunk manifest, return its chunk count; else None (legacy/small single blob).
    fn parse_manifest(blob: &[u8]) -> Option<usize> {
        if blob.len() <= MEDIA_MANIFEST_MAGIC.len() || &blob[..MEDIA_MANIFEST_MAGIC.len()] != MEDIA_MANIFEST_MAGIC {
            return None;
        }
        let body = &blob[MEDIA_MANIFEST_MAGIC.len()..];
        let obj: serde_json::Value = serde_json::from_slice(body).ok()?;
        let n = obj.get("chunks")?.as_u64()? as usize;
        if n > 0 { Some(n) } else { None }
    }

    /// How the file of a manifest was cut. Empty when it is none, or doesn't say.
    fn manifest_sizes(blob: &[u8]) -> Vec<usize> {
        let body = blob.strip_prefix(MEDIA_MANIFEST_MAGIC).unwrap_or_default();
        let sizes = serde_json::from_slice::<serde_json::Value>(body).ok().and_then(|o| o.get("sizes")?.as_array().cloned());
        let sizes: Vec<usize> = sizes.unwrap_or_default().iter().map(|n| n.as_u64().unwrap_or(0) as usize).collect();
        if sizes.contains(&0) || sizes.iter().any(|n| *n > crate::mediaresume::UploadParts::LARGEST) { Vec::new() } else { sizes }
    }

    /// All the bytes a manifest speaks of. Parts are not all alike: over a poor connection they are small and many.
    fn manifest_bytes(blob: &[u8]) -> u64 {
        let body = blob.strip_prefix(MEDIA_MANIFEST_MAGIC).unwrap_or_default();
        let total = serde_json::from_slice::<serde_json::Value>(body).ok().and_then(|o| o.get("total")?.as_u64());
        total.unwrap_or_else(|| Self::parse_manifest(blob).unwrap_or(0) as u64 * MEDIA_CHUNK_BYTES as u64)
    }

    /// Which key proves a destination holds a COMPLETE copy of `reference`, given whatever it returned
    /// for the manifest key. `None` = the presence of `head` alone is proof (a small, unchunked blob);
    /// `Some(key)` = that key must be present too.
    ///
    /// A probe that asks only "is `haven/media/<ref>` there?" cannot tell a finished upload from a
    /// manifest stranded over a partial chunk set, and answering yes to the second is PERMANENT: the
    /// ref goes into the backup ledger, no later pass revisits it, and the missing windows are never
    /// sent again. Readers then stall on the same absent chunk on every retry until the post gives up
    /// as "no longer available", while this device keeps reporting it as safely backed up. Field case
    /// (Apple, 2026-08-07): a 5-chunk video whose relay copy held chunks 0–2, stuck for days with the
    /// original sitting on the author's other device.
    ///
    /// The LAST window is the one to check: an upload that dies partway leaves a TAIL of missing
    /// chunks, so one probe catches that whole class at O(1) rather than N round-trips against a
    /// 137-window video. Mirrors iOS `SharedStore.holdsCompleteBlob` and Android `holdsCompleteBlob`;
    /// the guarantee that mesh replication never CREATES a mid-blob hole lives in
    /// `haven-net::pull_missing_from_peer`.
    fn completeness_probe_key(reference: &str, head: &[u8]) -> Option<String> {
        Self::parse_manifest(head).map(|n| Self::media_chunk_key(reference, n - 1))
    }

    /// A symmetric key derived from the ACCOUNT seed — every one of the user's own devices derives the
    /// identical key, so own-device media chunks sealed with it always open on a sibling. KEM-sealing to
    /// your own account doesn't decap reliably (the engine's per-device identity makes it fail), which is
    /// why media between a user's own devices never decrypted. HKDF-SHA256(ikm=seed, salt="haven-own-
    /// media-v1", info="", len=32) — byte-identical to the iOS CryptoKit derivation, so a chunk sealed on
    /// the PC opens on the iPhone and vice-versa.
    fn own_media_key(&self) -> [u8; 32] {
        // Primary/legacy: IKM = account seed (every own device derives the identical key). Seedless: no
        // account seed, so IKM = the granted self-sync key (also account-derived + shared by all the
        // account's devices via the grant). NB: a seedless device's own-media key won't match a
        // seed-holding sibling's — cross-open of THIS legacy own-media path degrades on seedless; the
        // seed-drop C7 device-bundle sealing is the real cross-device media path there. (S4 follow-on.)
        let ikm: Vec<u8> = match &self.seed {
            Some(seed) => seed.to_vec(),
            None => self.self_sync_key().map(|k| k.to_vec()).unwrap_or_default(),
        };
        let hk = hkdf::Hkdf::<Sha256>::new(Some(b"haven-own-media-v1"), &ikm);
        let mut okm = [0u8; 32];
        hk.expand(&[], &mut okm).expect("32 is a valid HKDF length");
        okm
    }

    /// HELD is not the same as READABLE, and only one of those is what a user sees.
    ///
    /// A blob we hold but cannot open is excluded from [`Self::request_missing_media`] — the bytes
    /// ARE on disk — so nothing notices it and nothing repairs it. Media is sealed once to a fixed
    /// recipient list and never re-sealed, so a member who joined after a post can never open its
    /// media: the bytes arrive perfectly and decrypt to nothing, forever, while the post's TEXT
    /// renders fine. Observed on a real device sitting at "0 missing" with 23 broken tiles.
    ///
    /// So actually TEST a few held refs per pass and ask the author to re-seal the failures. Bounded
    /// per pass (an open is real crypto over real bytes) and once per ref per launch, so the cost is
    /// the size of the library rather than a rate. Apple/Android parity.
    fn verify_held_media(self: &Arc<Self>, limit: usize) {
        let mut tested = 0usize;
        for c in self.social.circles() {
            if tested >= limit { return; }
            for item in self.social.feed(c.id.clone(), now_ms(), None) {
                if tested >= limit { return; }
                for reference in item.media.iter() {
                    if tested >= limit { return; }
                    if LocalMedia::is_synthetic(reference) { continue; }
                    {
                        let st = self.dyn_state.lock();
                        if st.media_probed_session.contains(reference) { continue; }
                    }
                    if !self.media.has(reference) { continue; }
                    self.dyn_state.lock().media_probed_session.insert(reference.clone());
                    tested += 1;
                    if self.media.load_any_circle(&self.social, reference).is_some() { continue; }
                    log::warn!("held-but-unreadable {} — asking {} to re-seal",
                               short(reference), short(&item.author_short));
                    self.clone().request_media_when_available(
                        reference.clone(), c.id.clone(), item.id.clone(), item.author_short.clone(),
                        false);   // automatic repair — never notifies
                }
            }
        }
    }

    /// Keys arrived: media that would not open, or was backing off, is worth asking for now. In a
    /// browser the latest requests line up again behind whatever is already waiting.
    pub(crate) fn retry_media_after_new_keys(self: &Arc<Self>) {
        let web = self.is_web_device();
        {
            let mut st = self.dyn_state.lock();
            st.web_media_asked.clear();
            st.media_unopenable.clear();
            if web {
                st.web_queue.ask_again(now_ms(), |r| self.media.has(r));
            }
        }
        if web {
            self.start_wanted_downloads();
        } else {
            self.request_missing_media();
        }
    }

    pub fn request_missing_media(self: &Arc<Self>) {
        self.clone().verify_held_media(6);   // held != readable; see verify_held_media
        // In a browser nothing is swept: what the page shows is downloaded through its queue
        // ([`Self::media_want`]), which the page repeats while an item stays on screen. Sweeping
        // everything ever shown started it all at once, ahead of what was being looked at.
        if self.is_web_device() {
            return;
        }
        let my_hex = self.node_id_hex();
        // Refs whose relay copy was found and could not be opened (see `accept_fetched_blob`). Fetching
        // them again this session just re-downloads the same unopenable bytes; only the author's
        // re-seal can fix them, and the set is dropped on restart so a repair is picked up.
        let unopenable = self.dyn_state.lock().media_unopenable.clone();
        let now = now_ms();
        // A ref on an event < 5 min old rides the FRESH lane below: its author is right there
        // uploading it, so it retries at 5s..90s instead of waiting out the 5-min throttle.
        const FRESH_WINDOW_MS: u64 = 5 * 60 * 1000;
        // Older than this and a newly-ingested post is BACKFILL (archive import / history sync),
        // not news — its full-size media prefetch becomes lazy (see the `backfill` gate below).
        // A week is well past anything the live feed treats as recent, so normal posting and
        // catch-up after a few days offline are unaffected.
        const BACKFILL_LAZY_MS: u64 = 7 * 24 * 60 * 60 * 1000;
        let mut missing: Vec<(String, String, bool)> = vec![]; // (ref, circleId, fresh)
        let mut thumbs: Vec<(String, String)> = vec![]; // declared `thumb:` companions, missing
        for c in self.social.circles() {
            let feed = self.social.feed(c.id.clone(), now_ms(), None);
            for item in feed {
                // Skip synthetic refs (geo: location pins): they carry no fetchable bytes, so a sweep
                // would fire a doomed S3-404 + ~30s iroh dial for them every cycle and never converge.
                // Skip refs the user DELIBERATELY evicted (#3 cleanup screen / #4 limit sweep): auto-
                // refetching them would silently undo the space the user just freed — they re-download
                // only on an explicit "Download" tap (media_download clears the eviction first).
                let fresh = now.saturating_sub(item.created_at) < FRESH_WINDOW_MS;
                // BACKFILL IS LAZY (Apple/Android parity). A post whose creation date is far older
                // than now did not just happen — it arrived from an archive import or a history
                // sync. Prefetching those eagerly is how ONE member importing a back-catalogue turns
                // into every other member silently downloading gigabytes: an Instagram archive is
                // ~370 posts / 1100 files / 1.2 GB, and a viewer on the DEFAULT retention
                // (0 = forever) expires none of it. Thumbs and posters still prefetch below (≤32 KB
                // by contract), so backfilled history renders as browsable tiles and the full
                // photo/video downloads when it is actually opened. Fresh posts are untouched.
                let backfill = now.saturating_sub(item.created_at) > BACKFILL_LAZY_MS;
                // Small companions (previews, thumbs, posters) ride the no-lane prefetch below.
                for t in Self::small_companion_refs(&item.media) {
                    if !self.media.has(&t) && !unopenable.contains(&t) && !thumbs.iter().any(|(tt, _)| tt == &t) {
                        thumbs.push((t, c.id.clone()));
                    }
                }
                if !backfill {
                    for r in item.media {
                        if !LocalMedia::is_synthetic(&r) && !self.media.has(&r) && !self.evicted_contains(&r) && !missing.iter().any(|(rr, _, _)| rr == &r) {
                            missing.push((r, c.id.clone(), fresh));
                        }
                    }
                    // Same lazy rule as the post — a backfilled thread's attachments load on tap.
                    for cm in item.comments {
                        let cm_fresh = now.saturating_sub(cm.created_at) < FRESH_WINDOW_MS;
                        for r in cm.media {
                            if !LocalMedia::is_synthetic(&r) && !self.media.has(&r) && !self.evicted_contains(&r) && !missing.iter().any(|(rr, _, _)| rr == &r) {
                                missing.push((r, c.id.clone(), cm_fresh));
                            }
                        }
                    }
                }
            }
        }
        // THROTTLE the direct (peer) fallback. A missing ref used to be re-requested from EVERY contact
        // on every 15s sweep, so a backlog of missing media flooded the network with hundreds of thousands
        // of frames per cycle, drowning real delivery (the iOS "nothing communicates" flood). Direct-request
        // each ref at most once per 5 min, and only a handful per cycle — the relay/mailbox restore below is
        // the real, idempotent path and runs unthrottled. FRESH refs ride their own 5s..90s lane
        // instead (then park and age into this throttle naturally).
        const FAST_STEPS: [u64; 5] = [5_000, 10_000, 20_000, 45_000, 90_000];
        let mut direct_budget = 8;
        {
            let mut st = self.dyn_state.lock();
            if st.media_req_at.len() > 4000 {
                st.media_req_at.clear(); // bound the throttle map
            }
            if st.fast_req.len() > 500 {
                st.fast_req.clear();
            }
        }
        // Thumbs: no lanes, no data-saver gate — tiny by contract; a plain 90s per-ref throttle.
        for (t, cid) in thumbs {
            {
                let mut st = self.dyn_state.lock();
                if st.thumb_req_at.get(&t).is_some_and(|&at| now.saturating_sub(at) < 90_000) {
                    continue;
                }
                st.thumb_req_at.insert(t.clone(), now);
                if st.thumb_req_at.len() > 2000 {
                    st.thumb_req_at.clear();
                }
            }
            let me = self.clone();
            crate::rt::spawn(async move {
                if me.fetch_media_healing(&cid, &t).await {
                    me.emit_changed();
                }
            });
        }
        // Fresh refs first so the shared per-cycle budget favors the post someone is watching land.
        let mut missing = missing;
        missing.sort_by_key(|(_, _, fresh)| !*fresh);
        let mut fast_active = false;
        for (reference, circle_id, fresh) in missing {
            // Decide direct-eligibility up front (cooldown + per-cycle budget) so the spawned task only
            // peer-blasts when the gate allows; the relay restore always runs.
            let direct_ok = {
                let mut st = self.dyn_state.lock();
                if fresh {
                    // FRESH lane: 5s/10s/20s/45s/90s, then park (the ref ages into the old lane).
                    let (n, due) = st.fast_req.get(&reference).copied().unwrap_or((0, 0));
                    if (n as usize) < FAST_STEPS.len() {
                        fast_active = true;
                    }
                    if (n as usize) < FAST_STEPS.len() && now >= due && direct_budget > 0 {
                        st.fast_req.insert(reference.clone(), (n + 1, now + FAST_STEPS[n as usize]));
                        st.media_req_at.insert(reference.clone(), now);
                        direct_budget -= 1;
                        true
                    } else {
                        false
                    }
                } else {
                    // AN ACTIVE PEER TRANSFER GETS A FASTER HEARTBEAT THAN THE 5-MINUTE COOLDOWN.
                    //
                    // That cooldown is sized for a ref nobody is sending: don't nag. A partial that is
                    // still GROWING is the opposite case — the bytes are arriving, but a serve is ONE
                    // pass over the file and then it ends, so the remainder only moves if we ask again.
                    // At five minutes a large video crawls, and if a pass ends near the tail it can
                    // look stopped entirely. (Apple: a transfer sat at 1101/1231 with the sender online
                    // and holding the rest, because nothing re-asked.) `ask_for_media` upgrades to
                    // frame 33, so each heartbeat costs the sender only the windows we still lack.
                    let in_flight = st
                        .reassembly
                        .progress(&reference)
                        .is_some_and(|held| held > 0);
                    let cooldown: u64 = if in_flight { 10_000 } else { 300_000 };
                    let stale = st.media_req_at.get(&reference).map(|&t| now.saturating_sub(t) > cooldown).unwrap_or(true);
                    if stale && direct_budget > 0 {
                        st.media_req_at.insert(reference.clone(), now);
                        direct_budget -= 1;
                        true
                    } else {
                        false
                    }
                }
            };
            let me = self.clone();
            let my_hex = my_hex.clone();
            let skip_relay = unopenable.contains(&reference);
            crate::rt::spawn(async move {
                // ALWAYS try the circle's mailbox (relay/S3) first — content-addressed + idempotent, no flood.
                //
                // Except for a ref whose stored copy we already downloaded and could not decrypt:
                // re-pulling it repairs nothing and costs a full download every sweep. That flag used
                // to gate the whole SCAN, which also silenced the peer ask below — and the peer lane
                // carries different bytes under a different key, so it is frequently the one that can
                // still succeed. (Apple hit exactly that: an own-device transfer died mid-flight at
                // 823/1231 chunks the instant a relay copy failed to open, with nothing left to
                // re-ask.) Gate the relay half only.
                if !skip_relay && me.fetch_media_healing(&circle_id, &reference).await {
                    me.emit_changed();
                    return;
                }
                // Relay couldn't serve it → re-request from peers, but only when the throttle allowed it
                // (capped at 8/cycle with a 5-min per-ref cooldown). An interrupted peer transfer still
                // completes over successive sweeps; chunk re-sends just fill the gaps.
                if !direct_ok {
                    return;
                }
                me.dyn_state.lock().requested_refs.insert(reference.clone());
                let mut payload = my_hex.clone().into_bytes();
                payload.extend_from_slice(reference.as_bytes());
                // NOTE: we deliberately do NOT add our own ACCOUNT node id as a request target here.
                // iroh publishes this device's endpoint under the shared account id, so dialing it is a
                // self-dial, which sends iroh's QUIC path-discovery into an unbounded loop (the multi-GB
                // leak the RelayClient guard already prevents).
                //
                // Sibling DEVICE ids are a different matter and `ask_for_media` now sends to them (see
                // `live_deliver_to_my_devices`, which excludes both the account id and this device). The
                // old claim here — that own-device media converges via the relay backfill, "the reliable
                // path" — does not survive contact: a relay copy can be incomplete, or sealed to a
                // recipient set a sibling isn't in, and then the backfill converges on nothing at all
                // while the device holding the original sits idle a metre away.
                let ids: Vec<String> = me.prefs.lock().contacts.iter().map(|c| c.id_hex.clone()).collect();
                // A partial we already hold upgrades this to frame 33, so an interrupted transfer
                // finishes on its missing chunks instead of re-sending everything each sweep.
                me.ask_for_media(&reference, &my_hex, payload, ids);
            });
        }
        // Re-arm while any fresh-lane retry is pending — the ordinary sweeps run on a much coarser
        // cadence than 5s. Single-flight so bursts of calls can't stack timers.
        if fast_active {
            let arm = {
                let mut st = self.dyn_state.lock();
                !std::mem::replace(&mut st.fast_sweep_armed, true)
            };
            if arm {
                let me = self.clone();
                crate::rt::spawn(async move {
                    crate::rt::sleep(std::time::Duration::from_secs(5)).await;
                    me.dyn_state.lock().fast_sweep_armed = false;
                    me.request_missing_media();
                });
            }
        }
    }

    // ---- Relay plain-HTTP media interface (client side) -----------------------------------------
    // GET/PUT against a relay's HTTP interface (core httprelay.rs): `<base>/k/<key>` with the relay's
    // bearer token (learned from the sealed frame-19 announce). This is the DEFAULT cross-NAT media
    // transport; a URL that doesn't answer is backed off 5s, then 10s, 20s … up to 2 minutes, so a
    // dead LAN address doesn't cost a connect-timeout per chunk and a startup transient doesn't cost
    // two minutes. Keys are already URL-path-safe (haven/media/… ascii), so no encoding.

    fn http_url_bad(&self, base: &str) -> bool {
        let now = now_ms();
        self.http_url_bad.lock().get(base).map(|h| !h.available(now)).unwrap_or(false)
    }
    /// One URL didn't answer. Park it — briefly the first time, harder each time it keeps failing.
    ///
    /// This used to be a flat `now + 120_000` from the FIRST failure, and that is how a single
    /// refused connect turned into a two-minute outage: a relay that speaks only plain HTTP (the
    /// matrix stub on one loopback port, a free-CF/NAS relay behind one hostname) has NOTHING under
    /// the HTTP lane — the iroh fallback every caller drops to cannot reach it — so parking its only
    /// URL parks mailbox, self-sync, hello and media together. Measured on the desktop e2e leg: the
    /// app's very first mailbox PUT was refused ~300ms after launch (the stub was mid relay-rebind),
    /// and the next 140s of self-sync passes all read `listed=0` — not "the relay is empty", but
    /// "we never asked" — until the window expired. A profile edit made on iPhone took 94.6s to
    /// reach the desktop; every step after it converged in 2.5s.
    fn mark_http_url_bad(&self, base: &str) {
        let (fails, window) = {
            let mut m = self.http_url_bad.lock();
            let h = m.entry(base.to_string()).or_default();
            let window = h.record_failure(now_ms());
            (h.fails, window)
        };
        // Permanent breadcrumb: this back-off is invisible from the outside — every caller just
        // skips the URL — so the blackout it can cause has to say its own name in the log.
        log::info!(
            "relay http {base} did not answer ({fails} in a row) — parked {}s; a relay that speaks \
             only HTTP has no fallback under this, so the window is a blackout, not a detour",
            window / 1000
        );
    }
    /// Forget a URL's bad window — a just-adopted relay interface must be tried immediately.
    fn clear_http_url_bad(&self, base: &str) {
        self.http_url_bad.lock().remove(base);
    }
    fn http_key_url(base: &str, key: &str) -> String {
        format!("{}/k/{}", base.trim_end_matches('/'), key)
    }
    /// LIST URL: `GET /l/<prefix>` — signed over the raw store prefix (not the `/l/` route).
    /// Parity with iOS SharedStore / Android relayHttpList. Prefixes are ASCII store paths
    /// (`haven/mailbox/…`); only `/` and a few reserved chars need encoding.
    fn http_list_url(base: &str, prefix: &str) -> String {
        let enc = prefix
            .replace('%', "%25")
            .replace('/', "%2F")
            .replace(' ', "%20")
            .replace('?', "%3F")
            .replace('#', "%23");
        format!("{}/l/{}", base.trim_end_matches('/'), enc)
    }
    /// Sign ONE request to a relay's plain-HTTP media interface.
    ///
    /// The relay no longer accepts a shared bearer token: it verifies a signature over this
    /// device's transport key to learn WHO is asking, then runs the same circle-membership check
    /// the iroh path runs (core httprelay.rs). The frame-19 token is folded into the signed
    /// transcript rather than sent, so it never crosses the wire.
    ///
    /// The seed MUST be the same one `HavenNode::start` binds the transport to (the roster's
    /// per-device seed), or the relay sees a node id that is in no roster and answers 403.
    ///
    /// NEVER cache the returned header: it carries a timestamp, a one-shot nonce and a digest of
    /// THIS body, so reusing one is a replay and the relay refuses it.
    fn http_auth(&self, token: &str, method: &str, key: &str, body: &[u8]) -> Option<String> {
        let seed: [u8; 32] = self.roster.lock().device_seed.clone().try_into().ok()?;
        let secret = haven_p2p::identity::Identity::from_seed(&seed).node_secret_bytes();
        Some(crate::net::httprelay::auth_header(&secret, token, method, key, body))
    }
    /// GET one key. `Ok(Some)` = bytes, `Ok(None)` = reachable but 404 (a real MISS — the iroh path
    /// serves the same store, so skip dialing it), `Err(Unreachable)` = dead endpoint,
    /// `Err(Forbidden)` = the relay REFUSED us.
    async fn http_get(self: &Arc<Self>, base: &str, token: &str, key: &str) -> Result<Option<Vec<u8>>, RelayErr> {
        if crate::netgate::relay_http_offline_for(base) {
            return Err(RelayErr::Unreachable);
        }
        let auth = self.http_auth(token, "GET", key, b"").ok_or(RelayErr::Unreachable)?;
        let resp = self
            .http
            .get(Self::http_key_url(base, key))
            .header("authorization", auth)
            .timeout(HTTP_GET_TIMEOUT)
            .send()
            .await
            .map_err(|_| RelayErr::Unreachable)?;
        match resp.status().as_u16() {
            200..=299 => Ok(Some(resp.bytes().await.map_err(|_| RelayErr::Unreachable)?.to_vec())),
            404 => Ok(None),
            401 => {
                self.note_unverified(base);
                Err(RelayErr::Forbidden)
            }
            403 => Err(RelayErr::Forbidden),
            _ => Err(RelayErr::Unreachable),
        }
    }

    /// GET the last [`mediakeys::TAIL_BYTES`] of one key. A relay that honors `Range` sends
    /// those (`partial` true); an older one sends the whole body (`partial` false).
    async fn http_get_tail(self: &Arc<Self>, base: &str, token: &str, key: &str) -> Result<Option<(Vec<u8>, bool)>, RelayErr> {
        if crate::netgate::relay_http_offline_for(base) {
            return Err(RelayErr::Unreachable);
        }
        let auth = self.http_auth(token, "GET", key, b"").ok_or(RelayErr::Unreachable)?;
        let resp = self
            .http
            .get(Self::http_key_url(base, key))
            .header("authorization", auth)
            .header("range", format!("bytes=-{}", mediakeys::TAIL_BYTES))
            .timeout(HTTP_GET_TIMEOUT)
            .send()
            .await
            .map_err(|_| RelayErr::Unreachable)?;
        match resp.status().as_u16() {
            code @ 200..=299 => {
                let body = resp.bytes().await.map_err(|_| RelayErr::Unreachable)?.to_vec();
                Ok(Some((body, code == 206)))
            }
            404 => Ok(None),
            401 => {
                self.note_unverified(base);
                Err(RelayErr::Forbidden)
            }
            403 => Err(RelayErr::Forbidden),
            _ => Err(RelayErr::Unreachable),
        }
    }

    /// HEAD one key — held or not, no body. haven-relay serves `HEAD /k/<key>` (signed exactly like a
    /// GET, method "HEAD"); 400/405/501 (an old relay or a proxy) is `Unsupported` and the caller falls
    /// back to GET. Apple `SharedStore.httpHead` parity.
    async fn http_head(self: &Arc<Self>, base: &str, token: &str, key: &str) -> crate::mediaholding::Head {
        use crate::mediaholding::Head;
        if crate::netgate::relay_http_offline_for(base) {
            return Head::Unreachable;
        }
        let Some(auth) = self.http_auth(token, "HEAD", key, b"") else { return Head::Unreachable };
        let Ok(resp) = self
            .http
            .head(Self::http_key_url(base, key))
            .header("authorization", auth)
            .timeout(HTTP_GET_TIMEOUT)
            .send()
            .await
        else {
            return Head::Unreachable;
        };
        match resp.status().as_u16() {
            200..=299 => Head::Present,
            404 => Head::Absent,
            401 => {
                self.note_unverified(base);
                Head::Refused
            }
            403 => Head::Refused,
            400 | 405 | 501 => Head::Unsupported,
            _ => Head::Unreachable,
        }
    }

    /// Plain existence of one key (a chunk window), HEAD-first; GET only where HEAD is unsupported.
    /// `None`: no answer to that.
    async fn http_exists(self: &Arc<Self>, base: &str, token: &str, key: &str) -> Option<bool> {
        use crate::mediaholding::Head;
        match self.http_head(base, token, key).await {
            Head::Present => Some(true),
            Head::Absent => Some(false),
            Head::Unsupported => {
                qa_media::bump(&qa_media::PROBE_FULL_GETS, 1);
                self.http_get(base, token, key).await.ok().map(|d| d.is_some_and(|d| !d.is_empty()))
            }
            Head::Refused | Head::Unreachable => None,
        }
    }

    /// Does the relay behind `base` hold a COMPLETE copy of `reference`? HEAD-first
    /// (`mediaholding::probe`): the old probe GET the whole blob — every photo, in full — just to
    /// learn "yes"; full GETs now happen only against a relay that won't answer HEAD.
    /// Is this device's own copy of `reference` one that is stored in windows?
    fn own_copy_is_chunked(&self, reference: &str) -> bool {
        self.media
            .sealed_path(reference)
            .and_then(|p| crate::fs::metadata(&p).ok())
            .is_some_and(|m| m.len() > MEDIA_CHUNK_BYTES as u64)
    }

    async fn probe_http_hold(self: &Arc<Self>, reference: &str, base: &str, token: &str) -> crate::mediaholding::Verdict {
        use crate::mediaholding::Fetch;
        let (verdict, full_gets) = crate::mediaholding::probe(
            &Self::media_key(reference),
            |i| Self::media_chunk_key(reference, i),
            |k| async move { self.http_head(base, token, &k).await },
            |k| async move {
                match self.http_get(base, token, &k).await {
                    Ok(Some(d)) => Fetch::Data(d),
                    Ok(None) => Fetch::Miss,
                    Err(RelayErr::Forbidden) => Fetch::Refused,
                    Err(RelayErr::Unreachable) => Fetch::Unreachable,
                }
            },
            |m| Self::parse_manifest(m),
            self.own_copy_is_chunked(reference),
        )
        .await;
        if full_gets > 0 {
            qa_media::bump(&qa_media::PROBE_FULL_GETS, full_gets as u64);
            log::debug!("backup probe ref={reference}: relay {base} has no HEAD — {full_gets} GET probe(s)");
        }
        verdict
    }

    /// Delta-LIST (the radio saver): echo the last-seen `X-Haven-List-Digest` for this prefix and
    /// an UNCHANGED key set comes back as a bodiless 204 (`keys == None`) instead of the same list
    /// again. A 200 carries the fresh keys plus the digest to echo next time. A relay that doesn't
    /// speak the header simply never answers 204 and never hands us a digest — today's behavior.
    /// LIST newest arrival first (`GET /n/<prefix>`, `haven_net::httprelay`). `None` when this
    /// relay cannot (it predates the route, or keeps no creation times) or could not be asked:
    /// the caller then lists the plain way, which also reports what actually went wrong.
    async fn http_list_newest(
        self: &Arc<Self>,
        base: &str,
        token: &str,
        prefix: &str,
        digest: Option<&str>,
    ) -> Option<(Option<Vec<String>>, Option<String>)> {
        if crate::netgate::relay_http_offline_for(base) {
            return None;
        }
        let auth = self.http_auth(token, "GET", prefix, b"")?;
        let url = Self::http_list_url(base, prefix).replacen("/l/", "/n/", 1);
        let mut req = self.http.get(url).header("authorization", auth).timeout(HTTP_LIST_TIMEOUT);
        if let Some(d) = digest.filter(|d| !d.is_empty()) {
            req = req.header(crate::net::httprelay::LIST_DIGEST_HEADER, d);
        }
        let resp = req.send().await.ok()?;
        let resp_digest = resp
            .headers()
            .get(crate::net::httprelay::LIST_DIGEST_HEADER)
            .and_then(|v| v.to_str().ok())
            .map(str::to_string);
        // An older relay hands an unknown path to its status page or its web client, which can
        // answer 200 with a page. Only a real listing carries the digest.
        resp_digest.as_ref()?;
        match resp.status().as_u16() {
            204 => Some((None, resp_digest)),
            200 => {
                let text = resp.text().await.ok()?;
                Some((Some(text.lines().map(str::trim).filter(|l| !l.is_empty()).map(str::to_string).collect()), resp_digest))
            }
            _ => None,
        }
    }

    async fn http_list_delta(
        self: &Arc<Self>,
        base: &str,
        token: &str,
        prefix: &str,
        digest: Option<&str>,
    ) -> Result<(Option<Vec<String>>, Option<String>), RelayErr> {
        if crate::netgate::relay_http_offline_for(base) {
            return Err(RelayErr::Unreachable);
        }
        let auth = self.http_auth(token, "GET", prefix, b"").ok_or(RelayErr::Unreachable)?;
        let mut req = self
            .http
            .get(Self::http_list_url(base, prefix))
            .header("authorization", auth)
            .timeout(HTTP_LIST_TIMEOUT);
        if let Some(d) = digest.filter(|d| !d.is_empty()) {
            req = req.header(crate::net::httprelay::LIST_DIGEST_HEADER, d);
        }
        let resp = req.send().await.map_err(|_| RelayErr::Unreachable)?;
        let resp_digest = resp
            .headers()
            .get(crate::net::httprelay::LIST_DIGEST_HEADER)
            .and_then(|v| v.to_str().ok())
            .map(str::to_string);
        match resp.status().as_u16() {
            204 => Ok((None, resp_digest)), // nothing new — skip the GETs
            200..=299 => {
                let text = resp.text().await.map_err(|_| RelayErr::Unreachable)?;
                Ok((
                    Some(
                        text.lines()
                            .map(str::trim)
                            .filter(|l| !l.is_empty())
                            .map(str::to_string)
                            .collect(),
                    ),
                    resp_digest,
                ))
            }
            401 => {
                self.note_unverified(base);
                Err(RelayErr::Forbidden)
            }
            403 => Err(RelayErr::Forbidden),
            _ => Err(RelayErr::Unreachable),
        }
    }

    // ---- relay refusal self-heal (mirrors iOS SharedStore.noteRefused / healForbiddenRelays) ------

    /// Relays that have refused us since our roster last reached them. A refusal is NOT a dead
    /// endpoint — it means the relay has never been told this DEVICE id belongs to our account, so
    /// `blob_forbidden` denies us before it ever considers the key. (Audit F4 extended that gate to
    /// `haven/media/`, which is why media a few days old became unreachable while fresh media — whose
    /// author was usually still online to answer peer-to-peer — looked fine.) Publishing the
    /// account-signed roster is precisely the remedy, so record the refusal and fix the CAUSE rather
    /// than backing off from a relay that is working perfectly.
    /// A relay refused this device its OWN account's sync slots. Just after linking that is
    /// ordinary (the relay has not seen the roster that lists this device yet) and heals in
    /// seconds. A browser that is refused for minutes on end, with no relay accepting it in
    /// between, has been removed from the account: the relay holds a newer roster without it,
    /// and nothing else will ever tell it so if the removing device's notice was missed. Then the
    /// host is told, exactly as when the roster itself arrives ([`EVENT_DEVICE_REVOKED`]).
    ///
    /// Web devices only: a browser keeps nothing that a re-link does not bring back, so being
    /// wrong costs one scan. A phone or computer would lose more, and is left alone.
    fn note_self_refused(self: &Arc<Self>) {
        if !self.is_seedless() || !self.seedless.lock().linked || !self.is_web_device() {
            return;
        }
        let now = now_ms();
        let removed = {
            let mut r = self.self_refused.lock();
            if r.0 == 0 {
                *r = (now, 0);
            }
            r.1 = r.1.saturating_add(1);
            self_refusals_mean_removed(r.0, r.1, now)
        };
        if removed && !self.revoked_told.swap(true, std::sync::atomic::Ordering::SeqCst) {
            log::info!("this browser has been refused its own account for minutes: removed");
            self.emit_event(EVENT_DEVICE_REVOKED, serde_json::Value::Null);
        }
    }

    /// A relay accepted this device for its own account: it is not removed.
    fn note_self_accepted(&self) {
        *self.self_refused.lock() = (0, 0);
    }

    fn note_refused(&self, node_hex: &str, what: &str) {
        self.roster_needed.lock().insert(node_hex.to_string());
        log::info!(
            "relay {} REFUSED {what} — not an outage; our device id isn't authorized there yet",
            &node_hex.chars().take(8).collect::<String>()
        );
    }

    /// A relay's HTTP interface was just learned or changed (announce, interface refresh): queue a
    /// roster publish to it. The devroster PUT is what authorizes this device on a headless relay,
    /// and its only other triggers are a refusal (`note_refused`) or the 2-minute backfill tick — so
    /// a relay learned over HTTP after the publish already failed over an unreachable iroh dial
    /// stayed unauthorized until one of those came round. Rides the next `heal_forbidden_relays`
    /// (end of every self-sync pass; rate-limited to one publish per 30 s).
    fn roster_on_new_interface(&self, node_hex: &str) {
        self.roster_published.lock().remove(node_hex);
        self.roster_needed.lock().insert(node_hex.to_string());
    }

    /// Re-publish our device roster to every relay that refused us, so the next attempt is allowed.
    /// True if anything was published (i.e. a retry is worth making). Rate-limited to 30s: a relay
    /// that refuses us for some OTHER reason must not turn every media miss into a publish storm.
    async fn heal_forbidden_relays(self: &Arc<Self>) -> bool {
        let nodes: Vec<String> = {
            let mut needed = self.roster_needed.lock();
            let mut last = self.last_heal_ms.lock();
            if needed.is_empty() || now_ms().saturating_sub(*last) < 30_000 {
                return false;
            }
            *last = now_ms();
            needed.drain().collect()
        };
        log::info!(
            "re-publishing device roster after refusal from [{}]",
            nodes.iter().map(|n| n.chars().take(8).collect::<String>()).collect::<Vec<_>>().join(",")
        );
        // force: a refusal means the relay does NOT have a usable roster from us, so the "already
        // holds these bytes" skip must not suppress the very publish that fixes it.
        self.publish_device_roster_inner(true).await;
        true
    }
    /// PUT one key. `Ok` = stored; `Err(Forbidden)` = the relay is up and will take this write the
    /// moment it knows our device; `Err(Unreachable)` = a genuine transport failure. The same
    /// three-way split `http_get` needs, for the mirror-image reason: a device that has never been
    /// authorized cannot upload at all, and a 403 read as an outage backs off the very relay the write
    /// needs — so the blob never lands, and the damage surfaces much later as a fetch that genuinely
    /// 404s. A real absence, manufactured by a permissions problem.
    async fn http_put(self: &Arc<Self>, base: &str, token: &str, key: &str, body: Vec<u8>) -> Result<(), RelayErr> {
        // HAVEN_NO_NET backstop. `relay_http_reachable` already refuses, so no live caller reaches
        // here — but these three primitives are the only place our own bytes hit the relay wire, and
        // a future route built from a base and token some other way must not slip past.
        if crate::netgate::relay_http_offline_for(base) {
            return Err(RelayErr::Unreachable);
        }
        // Digest over the EXACT bytes sent — `.body(body)` puts this buffer on the wire verbatim.
        let auth = self.http_auth(token, "PUT", key, &body).ok_or(RelayErr::Unreachable)?;
        let resp = self
            .http
            .put(Self::http_key_url(base, key))
            .header("authorization", auth)
            .header("content-type", "application/octet-stream")
            .timeout(http_put_timeout(body.len()))
            .body(body)
            .send()
            .await
            .map_err(|_| RelayErr::Unreachable)?;
        match resp.status().as_u16() {
            200..=299 => Ok(()),
            401 => {
                self.note_unverified(base);
                Err(RelayErr::Forbidden)
            }
            403 => Err(RelayErr::Forbidden),
            _ => Err(RelayErr::Unreachable),
        }
    }

    /// The relay could not VERIFY our request (401) — unlike a 403, where it verified us and refused
    /// a non-member. The usual cause is a token we no longer share: the operator rotated the relay's
    /// `http_token` (or reinstalled it), our signatures fold in the old one, and every request is
    /// unverifiable. A roster re-publish (the 403 remedy) cannot fix that, and nothing else ever
    /// re-learned the token — the interface self-heal only ran when we held NO usable URL, and a 401
    /// never marks one bad — so the relay stayed refused forever (e2e `multirelay`, token rotation).
    /// Fetch the relay's self-published interface over iroh (not token-gated) and adopt it; rate
    /// limited per relay (see [`interface_refresh_due`]). iOS `SharedStore.noteUnverified` parity.
    fn note_unverified(self: &Arc<Self>, base: &str) {
        let Some(hex) = self.prefs.lock().relay_hex_for_http_url(base) else { return };
        self.refresh_relay_interface_if_needed(&hex, true);
    }

    async fn upload_media(self: &Arc<Self>, circle_id: &str, reference: &str) -> bool {
        if self.upload_media_inner(circle_id, reference, false).await {
            return true;
        }
        // Nothing took the blob and at least one relay REFUSED it rather than being down: publish our
        // roster to the refusers and try once more, exactly as `fetch_media_healing` does for the read
        // side. A device that has never been authorized anywhere otherwise never gets its FIRST blob up
        // — and because that upload failure is invisible, the damage surfaces much later as a fetch
        // that genuinely 404s, an absence manufactured entirely by a permissions problem.
        if self.heal_forbidden_relays().await {
            return self.upload_media_inner(circle_id, reference, false).await;
        }
        false
    }

    /// A file just posted: to the first relay that answers. The others get their copy from the backfill, as on Apple.
    /// Asked one after the other, each until its time was up, a small photo waited minutes behind a relay that was away.
    async fn upload_media_quick(self: &Arc<Self>, circle_id: &str, reference: &str) -> bool {
        if self.media_quick_once(circle_id, reference).await {
            return true;
        }
        self.heal_forbidden_relays().await && self.media_quick_once(circle_id, reference).await
    }
    async fn media_quick_once(self: &Arc<Self>, circle_id: &str, reference: &str) -> bool {
        let circle_relays = self.relays_for(circle_id);
        let mut left: Vec<String> = self
            .media_dests(circle_id)
            .into_iter()
            .filter(|n| circle_relays.contains(n) || !Self::scope_refused(n, circle_id))
            .collect();
        if left.is_empty() || left.iter().any(|n| self.media_backed_up_has(n, reference)) {
            return self.upload_media_inner(circle_id, reference, false).await;
        }
        let mut more = true;
        while more && !left.is_empty() {
            let there;
            (there, more) = self.who_answers(&left, reference, circle_id, &circle_relays).await;
            if there.is_empty() {
                return false;
            }
            if self.upload_media_to(circle_id, reference, false, false, Some(&there)).await {
                return true;
            }
            left.retain(|n| !there.contains(n));   // it didn't take it: then another one
        }
        false
    }
    /// The relays of `ask` that say something now: the first that takes the file's marker, and those that answered before
    /// it. Someone else's relay only ends the wait when none of the circle's is left. True when one took it: others may not
    /// have had the time to say anything then.
    async fn who_answers(self: &Arc<Self>, ask: &[String], reference: &str, circle_id: &str, circle_relays: &[String]) -> (Vec<String>, bool) {
        use crate::quicksend;
        let scope_key = Self::media_scope_key(reference, circle_id);
        let own: Vec<usize> = (0..ask.len()).filter(|i| circle_relays.contains(&ask[*i])).collect();
        let key = scope_key.as_str();
        let tries: Vec<quicksend::Try<'_, Small>> = ask
            .iter()
            .map(|n| -> quicksend::Try<'_, Small> {
                Box::pin(async move { self.send_small(n, key, crate::net::blobstore::MEDIA_SCOPE_BODY).await })
            })
            .collect();
        let got = quicksend::race(tries, quicksend::NEXT_RELAY, quicksend::GIVE_UP, |g| {
            let ready: Vec<usize> = g.iter().filter(|(_, a)| matches!(a, Small::Took(_))).map(|(i, _)| *i).collect();
            ready.iter().any(|i| own.contains(i)) || (!ready.is_empty() && own.iter().all(|i| g.contains_key(i)))
        })
        .await;
        let took = got.values().any(|a| matches!(a, Small::Took(_)));
        (got.iter().filter(|(_, a)| **a != Small::Unreachable).map(|(i, _)| ask[*i].clone()).collect(), took)
    }

    /// Register `reference` in `circle_id`'s scope on every destination the ledger says already
    /// holds the blob. The "already uploaded?" ledger is keyed by (destination, ref) — NOT circle —
    /// so a multi-circle post's second circle would otherwise hit the ledger, skip the scope PUT
    /// and never be authorised to fetch the blob from a relay the first circle uploaded to. The
    /// scope marker is a tiny idempotent write; fresh-authored media only (never the backlog).
    async fn scope_ledgered_media(self: &Arc<Self>, circle_id: &str, reference: &str) {
        let scope_key = Self::media_scope_key(reference, circle_id);
        let circle_relays = self.relays_for(circle_id);
        for node_hex in self.media_dests(circle_id) {
            if node_hex.starts_with("s3:") || !self.media_backed_up_has(&node_hex, reference) {
                continue;
            }
            let own_relay = circle_relays.contains(&node_hex);
            if !own_relay && Self::scope_refused(&node_hex, circle_id) {
                continue;
            }
            let mut scoped = false;
            if let Some((urls, token)) = self.relay_http_reachable(&node_hex) {
                for base in urls.iter().filter(|u| !self.http_url_bad(u)) {
                    match self.http_put(base, &token, &scope_key, crate::net::blobstore::MEDIA_SCOPE_BODY.to_vec()).await {
                        Ok(()) => { scoped = true; break; }
                        Err(RelayErr::Forbidden) => { self.note_scope_refused(&node_hex, circle_id, own_relay); scoped = true; break; }
                        Err(RelayErr::Unreachable) => self.mark_http_url_bad(base),
                    }
                }
            }
            if scoped { continue; }
            if let Some(client) = self.relay_client_for(&node_hex).await {
                if let Err(e) = client.put(scope_key.clone(), crate::net::blobstore::MEDIA_SCOPE_BODY.to_vec()).await {
                    if e.to_string().to_lowercase().contains("forbidden") {
                        self.note_scope_refused(&node_hex, circle_id, own_relay);
                    } else {
                        self.mark_relay_fail(&node_hex);
                    }
                }
            }
        }
    }

    /// PRIORITY LANE for a just-authored event's media: upload thumbs first, then posters, then
    /// content (see `upload_order` — the placeholder-feeding bytes land before the big blob starts),
    /// and ANNOUNCE each fresh blob to the circle the moment it lands (frame 32 + a silent push
    /// wake) so members prefetch NOW instead of on their next missing-media sweep. Mirrors iOS
    /// `MediaBackupQueue`'s priority lane + `announceMediaLanded`.
    fn upload_authored_media(self: &Arc<Self>, circle_id: String, media: Vec<String>) {
        if media.is_empty() {
            return;
        }
        let ordered = Self::upload_order(&media);
        let authored_at = now_ms();
        let me = self.clone();
        crate::rt::spawn(async move {
            let mut waiting = ordered;
            let mut failed = 0;
            loop {
                let mut left = vec![];
                for r in waiting {
                    // A ref another circle's post of the same (multi-circle) attachment already
                    // uploaded sits in the (dest, ref) ledger: scope it into THIS circle too.
                    me.scope_ledgered_media(&circle_id, &r).await;
                    let landed = me.upload_media_quick(&circle_id, &r).await;
                    if landed {
                        me.release_watchable_posts();
                    }
                    // Only a FRESH post's landing is worth announcing — a slow backlog drain isn't news.
                    // Nothing about a post friends have not been told of is announced.
                    if landed && !me.is_held_media(&r) && now_ms().saturating_sub(authored_at) < 600_000 {
                        me.announce_media_landed(&circle_id, &r);
                    }
                    if !landed && me.media.has(&r) {
                        left.push(r);
                    }
                }
                // Again in seconds. What failed waited for the next look at everything unsent, up to two minutes later;
                // that look still takes over after ten.
                if left.is_empty() || me.media_dests(&circle_id).is_empty() || now_ms().saturating_sub(authored_at) > 600_000 {
                    return;
                }
                waiting = left;
                crate::rt::sleep(std::time::Duration::from_secs(crate::quicksend::retry_secs(failed))).await;
                failed += 1;
            }
        });
    }

    /// Author push-ahead (frame 32): tell every member a fresh post's blob is now on a relay, plus
    /// a silent push wake so a backgrounded phone fetches before its user opens the app. Unsolicited
    /// on the receiving side — their `handle_media_available` prefetches bounded + deduped.
    fn announce_media_landed(self: &Arc<Self>, circle_id: &str, reference: &str) {
        let post_id = self
            .social
            .feed(circle_id.to_string(), now_ms(), None)
            .into_iter()
            .find(|i| {
                i.is_me
                    && (i.media.iter().any(|m| m == reference)
                        || Self::small_companion_refs(&i.media).iter().any(|t| t == reference))
            })
            .map(|i| i.id)
            .unwrap_or_default();
        let body = self.media_frame_body(reference, circle_id, &post_id);
        for member in self.social.contact_node_ids(circle_id.to_string()) {
            self.send_call_frame(wire::MEDIA_AVAILABLE, &body, &member);
            self.push_wake(&member, None, None, true);
        }
        log::info!(
            "media-landed {} announced to circle {}",
            &reference.chars().take(10).collect::<String>(),
            &circle_id.chars().take(12).collect::<String>()
        );
    }

    /// `force` = the 1.0.8 media-recovery path: skip every "already held?" probe and the persisted
    /// ledger, and OVERWRITE the blob on every reachable destination. A blob is content-addressed +
    /// write-once, so a 1.0.7 build that device-signed it froze it forever; the only cure is to
    /// re-seal (now account-signed, done by the core fix) and overwrite the stored copy.
    ///
    /// Returns whether some destination now holds the blob (a probe hit, or — under `force` — accepted
    /// the freshly re-sealed overwrite). The recovery migration uses this to know a ref is repaired.
    async fn upload_media_inner(self: &Arc<Self>, circle_id: &str, reference: &str, force: bool) -> bool {
        self.upload_media_inner_reseal(circle_id, reference, force, false).await
    }

    /// `reseal` seals afresh from the plaintext rather than re-sending the stored seal. `force` only
    /// bypasses the "already uploaded" ledger — it re-PUTs the SAME bytes, which repairs nothing
    /// when what changed is the RECIPIENT SET. Media is sealed once and never re-sealed, so a member
    /// who joined after a blob was posted is not one of its recipients and can never open it;
    /// answering their ask with the old seal reports success while fixing nothing.
    async fn upload_media_inner_reseal(
        self: &Arc<Self>,
        circle_id: &str,
        reference: &str,
        force: bool,
        reseal: bool,
    ) -> bool {
        self.upload_media_to(circle_id, reference, force, reseal, None).await
    }
    /// `only`: these relays and no others.
    async fn upload_media_to(
        self: &Arc<Self>,
        circle_id: &str,
        reference: &str,
        force: bool,
        reseal: bool,
        only: Option<&[String]>,
    ) -> bool {
        let key = Self::media_key(reference);
        let mut landed = false; // a destination holds it (probe hit) or accepted it (upload)

        // ---- Probe phase: NO blob read. The media key is content-addressed (independent of the
        // sealed bytes), so every unconfirmed destination can be asked "do you already hold it?"
        // BEFORE the sealed file is loaded into RAM — a large video used to be re-read from disk
        // AND re-uploaded on every 2-min backfill pass. Probe hits go into the persisted ledger;
        // only a destination that is REACHABLE and MISSING the blob justifies the read below, and
        // a relay that is unreachable or in its backoff window waits for a later pass.
        // `force` bypasses the probe entirely — every reachable dest is an upload (overwrite).
        let mut s3_needs = false;
        if let Some(s3) = self.s3_client().await {
            if force {
                s3_needs = true;
            } else if !self.media_backed_up_has("s3", reference) {
                match s3.get(&key).await {
                    Ok(Some(head)) => {
                        // COMPLETE, not merely present — see `completeness_probe_key`.
                        let complete = match Self::completeness_probe_key(reference, &head) {
                            None => true,
                            Some(k) => matches!(s3.get(&k).await, Ok(Some(_))),
                        };
                        if complete { self.mark_media_backed_up("s3", reference); landed = true; }
                        else {
                            log::info!("backup probe ref={reference} s3: manifest present but chunks INCOMPLETE — re-uploading");
                            s3_needs = true;
                        }
                    }
                    Ok(None) => s3_needs = true,
                    Err(_) => {} // bucket unreachable — don't read the blob on its behalf
                }
            } else {
                landed = true; // ledger already confirms it here
            }
        }
        let mut http_uploads: Vec<(String, String, String)> = vec![]; // (node, base url, token)
        let mut dial_uploads: Vec<(String, Arc<RelayClient>)> = vec![];
        let scope_key = Self::media_scope_key(reference, circle_id);
        let circle_relays = self.relays_for(circle_id);
        for node_hex in self.media_dests(circle_id) {
            if node_hex.starts_with("s3:") { continue; }
            if only.is_some_and(|o| !o.contains(&node_hex)) { continue; }
            let own_relay = circle_relays.contains(&node_hex);
            // A relay that refused this circle's scope holds none of its media.
            if !own_relay && Self::scope_refused(&node_hex, circle_id) { continue; }
            if !force && self.media_backed_up_has(&node_hex, reference) { landed = true; continue; }
            // Relay HTTP interface — a reachable relay is authoritative (the iroh path serves the
            // SAME store): hit → ledger, 404 → upload over HTTP; only unreachable falls to the dial.
            // Bind out of the lock FIRST so the MutexGuard is dropped before any `.await` below.
            let http_iface = self.relay_http_reachable(&node_hex);
            let mut scoped = false;
            if let Some((urls, token)) = &http_iface {
                // Scope the ref on this relay BEFORE anything else (a probe hit — e.g. a reshare into
                // this circle — or an upload). A refusal: this relay doesn't serve the circle.
                let mut refused = false;
                for base in urls.iter().filter(|u| !self.http_url_bad(u)) {
                    match self.http_put(base, token, &scope_key, crate::net::blobstore::MEDIA_SCOPE_BODY.to_vec()).await {
                        Ok(()) => { scoped = true; break; }
                        Err(RelayErr::Forbidden) => { refused = true; break; }
                        Err(RelayErr::Unreachable) => self.mark_http_url_bad(base),
                    }
                }
                if refused {
                    self.note_scope_refused(&node_hex, circle_id, own_relay);
                    continue;
                }
            }
            if let (true, Some((urls, token))) = (scoped, http_iface) {
                if force {
                    // Overwrite over the first good HTTP base without asking whether it's held.
                    if let Some(base) = urls.iter().find(|u| !self.http_url_bad(u)) {
                        http_uploads.push((node_hex.clone(), base.clone(), token.clone()));
                        continue;
                    }
                } else {
                    let mut resolved = false;
                    for base in urls.iter().filter(|u| !self.http_url_bad(u)) {
                        use crate::mediaholding::Verdict;
                        // HEAD, not GET (`probe_http_hold`). COMPLETE, not merely present — paid at
                        // most once per (ref, relay): a copy that checks out goes into the ledger and
                        // is never re-probed.
                        match self.probe_http_hold(reference, base, &token).await {
                            Verdict::Complete => {
                                self.mark_relay_ok(&node_hex);
                                self.mark_media_backed_up(&node_hex, reference);
                                landed = true;
                                resolved = true;
                            }
                            v @ (Verdict::Incomplete | Verdict::Absent) => {
                                if v == Verdict::Incomplete {
                                    self.mark_relay_ok(&node_hex);
                                    log::info!("backup probe ref={reference} relay={}: manifest present but chunks INCOMPLETE — re-uploading",
                                               &node_hex[..8.min(node_hex.len())]);
                                }
                                http_uploads.push((node_hex.clone(), base.clone(), token.clone()));
                                resolved = true;
                            }
                            // Reachable and healthy — it just doesn't know us. Backing off here would
                            // strand our media on a relay that would happily store it once authorized.
                            Verdict::Refused => self.note_refused(&node_hex, "media probe"),
                            Verdict::Unreachable => self.mark_http_url_bad(base),
                        }
                        if resolved { break; }
                    }
                    if resolved { continue; }
                }
            }
            // iroh fallback — relay_client_for honors the backoff window (None = skip, no read).
            if let Some(client) = self.relay_client_for(&node_hex).await {
                if !scoped {
                    // No HTTP door took the marker: scope over the dial (same store, same gate).
                    if let Err(e) = client.put(scope_key.clone(), crate::net::blobstore::MEDIA_SCOPE_BODY.to_vec()).await {
                        if e.to_string().to_lowercase().contains("forbidden") {
                            self.note_scope_refused(&node_hex, circle_id, own_relay);
                        } else {
                            self.mark_relay_fail(&node_hex);
                        }
                        continue;
                    }
                }
                if force {
                    dial_uploads.push((node_hex.clone(), client));
                } else {
                    // An Err here is a FAILED DIAL, not "the relay lacks the blob" — the two used to
                    // be conflated by `unwrap_or(false)`, which queued an upload the put then bailed
                    // on, burning a full re-seal (~2x file size) every pass. Unreachable ⇒ skip this
                    // relay and retry next pass, after its backoff. (Parity with the Apple path.)
                    match client.has(key.clone()).await {
                        Ok(true) => {
                            self.mark_relay_ok(&node_hex);
                            // COMPLETE, not merely present — see `completeness_probe_key`. `has`
                            // carries no bytes, so the manifest is only fetched once chunk 0 proves
                            // the blob is chunked (and its manifest key therefore tiny rather than a
                            // whole media file).
                            let chunked = client
                                .has(Self::media_chunk_key(reference, 0))
                                .await
                                .unwrap_or(false)
                                || self.own_copy_is_chunked(reference);
                            let head = if chunked { client.get(key.clone()).await } else { None };
                            let mut complete = true;
                            if let Some(n) = head.as_deref().and_then(Self::parse_manifest) {
                                for i in 0..n {
                                    if !client.has(Self::media_chunk_key(reference, i)).await.unwrap_or(false) {
                                        complete = false;
                                        break;
                                    }
                                }
                            }
                            if complete {
                                self.mark_media_backed_up(&node_hex, reference);
                                landed = true;
                            } else {
                                log::info!("backup probe ref={reference} relay={}: manifest present but chunks INCOMPLETE — re-uploading",
                                           &node_hex[..8.min(node_hex.len())]);
                                dial_uploads.push((node_hex.clone(), client.clone()));
                            }
                        }
                        Ok(false) => {
                            self.mark_relay_ok(&node_hex);   // it answered — it just lacks it
                            dial_uploads.push((node_hex.clone(), client));
                        }
                        Err(e) => {
                            log::debug!("backup probe SKIP ref={reference} relay={} — dial failed: {e}",
                                        &node_hex[..8.min(node_hex.len())]);
                            self.mark_relay_fail(&node_hex);
                        }
                    }
                }
            }
        }
        if !s3_needs && http_uploads.is_empty() && dial_uploads.is_empty() {
            self.flush_media_backed_up();
            return landed;
        }

        // ---- Read the sealed blob, now known to be needed by at least one reachable destination.
        // A repair must produce NEW bytes: open our own copy and seal it again so the fresh envelope
        // addresses the circle's CURRENT members (and carries the epoch entry). Re-sending
        // raw_sealed() hands back the very recipient list that already excluded the asker.
        let resealed: Option<Vec<u8>> = if reseal {
            match self.media.load_any_circle(&self.social, reference) {
                Some(plain) => match self.social.seal_circle_media(circle_id.to_string(), plain) {
                    Ok(fresh) => {
                        let _ = self.media.write_raw_sealed(reference, &fresh);
                        log::info!("reseal {}: sealed afresh for the circle's current members ({} B)",
                                   short(reference), fresh.len());
                        Some(fresh)
                    }
                    Err(e) => { log::warn!("reseal {} failed: {e} — sending the stored seal", short(reference)); None }
                },
                None => { log::info!("reseal {}: cannot open our own copy — sending the stored seal", short(reference)); None }
            }
        } else { None };
        let Some(blob) = resealed.or_else(|| self.media.raw_sealed(reference)) else { return landed };
        // S3/HTTP bucket FIRST — the DEFAULT media transport. Plain HTTPS traverses any NAT, whereas
        // the iroh blob ALPN (haven/blob/1) drops its outbound datagrams over a pure-relay cross-NAT
        // path (noq/iroh fork bug): blob transfers that must cross a NAT stall and die even while
        // messaging works over the same relay path.
        if s3_needs {
            if let Some(s3) = self.s3_client().await {
                let s3 = &s3;
                let r = self
                    .put_media(
                        "s3", reference, &blob, force,
                        |k| async move { s3.get(&k).await.ok().map(|d| d.is_some()) },
                        |k| async move { s3.get(&k).await.ok().flatten() },
                        |k, d| async move { s3.put(&k, &d).await.map_err(|_| ()) },
                        |_| true,
                    )
                    .await;
                if r.is_ok() { self.mark_media_backed_up("s3", reference); landed = true; }
            }
        }
        // Then mirror to every relay that probed reachable-and-missing. An HTTP interface that dies
        // mid-upload falls back to the iroh dial (same store).
        for (node_hex, base, token) in http_uploads {
            let (base_ref, token_ref) = (&base, &token);
            let res = self
                .put_media(
                    &node_hex, reference, &blob, force,
                    // HEAD, not GET: each resume question used to download the 8 MB window it asked about.
                    |k| async move { self.http_exists(base_ref, token_ref, &k).await },
                    |k| async move { self.http_get(base_ref, token_ref, &k).await.ok().flatten() },
                    |k, d| async move { self.http_put(base_ref, token_ref, &k, d).await },
                    |e| matches!(e, RelayErr::Unreachable),
                )
                .await;
            match res {
                Ok(()) => {
                    self.mark_relay_ok(&node_hex);
                    self.mark_media_backed_up(&node_hex, reference);
                    landed = true;
                }
                // Reachable and healthy — it just doesn't know this device yet. Neither remedy below
                // applies: backing the URL off strands the blob on a relay that would store it, and the
                // iroh dial goes through the SAME membership gate, so it only repeats the refusal.
                // Record it and let the heal + retry in `upload_media` publish our roster first.
                Err(RelayErr::Forbidden) => {
                    self.note_refused(&node_hex, &format!("media upload {}", &reference.chars().take(10).collect::<String>()));
                }
                Err(RelayErr::Unreachable) => {
                    self.mark_http_url_bad(&base);
                    if let Some(client) = self.relay_client_for(&node_hex).await {
                        dial_uploads.push((node_hex, client));
                    }
                }
            }
        }
        for (node_hex, client) in dial_uploads {
            let client = &client;
            let res = self
                .put_media(
                    &node_hex, reference, &blob, force,
                    // `has` is an exact, cheap existence check here — no download, unlike the S3 probe.
                    |k| async move { client.has(k).await.ok() },
                    |k| async move { client.get(k).await },
                    |k, d| async move { client.put(k, d).await.map_err(|_| ()) },
                    |_| true,
                )
                .await;
            match res {
                Ok(()) => {
                    self.mark_relay_ok(&node_hex);
                    self.mark_media_backed_up(&node_hex, reference);
                    landed = true;
                }
                Err(()) => self.relay_failed(&node_hex).await,
            }
        }
        self.flush_media_backed_up();
        landed
    }

    // ---- Resumable chunked RESTORE bookkeeping ------------------------------------------------
    // A chunked relay download used to be all-or-nothing: any chunk miss threw the part file away,
    // so a 600 MB video over a flaky tunnel restarted from chunk 0 every retry — the mirror image
    // of the upload-resume problem (`mediaresume` fixed the peer path). Chunks are fetched IN
    // ORDER and appended, so resume state is just "how many leading chunks are in the part file",
    // persisted in a sidecar next to it. The manifest's chunk count keys validity: a mismatch
    // (a different seal uploaded meanwhile) discards the partial. iOS SharedStore parity.

    fn restore_meta_path(part: &std::path::Path) -> std::path::PathBuf {
        let name = part.file_name().and_then(|n| n.to_str()).unwrap_or("part");
        part.with_file_name(format!("{name}.resume"))
    }

    /// How many leading chunks of `reference` are already on disk (0 = no valid partial).
    /// Identity of the exact sealed bytes a manifest describes.
    ///
    /// Two seals of the SAME media are not byte-identical — the envelope carries per-recipient key
    /// material and a fresh nonce — and their chunk COUNT is normally identical, so the count cannot
    /// tell them apart. A partial built from one seal must never be continued from another: the
    /// result reassembles to a plausible length and decrypts to nothing. (Observed on Apple: windows
    /// 0–2 from one relay's seal plus 3–4 from another's produced 40,352,062 bytes against a manifest
    /// declaring 40,342,326, and failed to open for every circle.) The manifest encodes the per-window
    /// sizes and the total, so hashing it distinguishes the seals. Mirror of iOS
    /// `SharedStore.manifestFingerprint`.
    fn manifest_fingerprint(head: &[u8]) -> String {
        use sha2::{Digest, Sha256};
        let d = Sha256::digest(head);
        d.iter().take(8).map(|b| format!("{b:02x}")).collect()
    }

    /// How many leading windows of THIS seal are already on disk. `fp` is what makes that "of this
    /// seal" rather than merely "of something with the same number of windows" — see
    /// [`Self::manifest_fingerprint`]. A sidecar written by an older build carries no fingerprint and
    /// therefore fails the match and restarts, which is the safe direction.
    fn restore_resume_load(&self, reference: &str, chunks: usize, fp: &str) -> usize {
        let part = self.media.sealed_part_path(reference);
        let Ok(txt) = crate::fs::read_to_string(Self::restore_meta_path(&part)) else { return 0 };
        let mut it = txt.split_whitespace();
        let (Some(c), Some(g)) = (
            it.next().and_then(|v| v.parse::<usize>().ok()),
            it.next().and_then(|v| v.parse::<usize>().ok()),
        ) else {
            return 0;
        };
        let recorded_fp = it.next().unwrap_or("");
        if c == chunks && recorded_fp == fp && g > 0 && g <= chunks && crate::fs::exists(&part) {
            g
        } else {
            0
        }
    }

    fn restore_resume_save(&self, reference: &str, chunks: usize, got: usize, fp: &str) {
        let part = self.media.sealed_part_path(reference);
        let _ = crate::fs::write(Self::restore_meta_path(&part), format!("{chunks} {got} {fp}"));
    }

    fn restore_resume_clear(&self, reference: &str) {
        let part = self.media.sealed_part_path(reference);
        let _ = crate::fs::remove_file(Self::restore_meta_path(&part));
    }

    /// Open (or start) the resumable part file for `reference` given the manifest's chunk count.
    /// Returns (part path, chunks already held).
    fn restore_resume_open(&self, reference: &str, chunks: usize, fp: &str) -> (std::path::PathBuf, usize) {
        let have = self.restore_resume_load(reference, chunks, fp);
        if have == 0 {
            (self.media.new_sealed_part(reference), 0)
        } else {
            log::info!(
                "media restore {}: resuming at chunk {have}/{chunks}",
                &reference.chars().take(12).collect::<String>()
            );
            (self.media.sealed_part_path(reference), have)
        }
    }

    /// Returns the source that served a COMPLETE blob — a relay node hex, or "s3" — or None.
    async fn fetch_media_from_relay(self: &Arc<Self>, circle_id: &str, reference: &str) -> Option<String> {
        let key = Self::media_key(reference);
        // S3/HTTP bucket FIRST — the DEFAULT media transport (see upload_media): an iroh blob dial
        // that must cross a NAT stalls ~30s and dies, so the bucket is tried before any dial.
        if let Some(s3) = self.s3_client().await {
            if let Ok(Some(head)) = s3.get(&key).await {
                if let Some(count) = Self::parse_manifest(&head) {
                    if self.web_defers_large(reference, Self::manifest_bytes(&head)) {
                        return None;
                    }
                    let fp = Self::manifest_fingerprint(&head);
                    let (part, have) = self.restore_resume_open(reference, count, &fp);
                    let mut ok = true;
                    for i in have..count {
                        match s3.get(&Self::media_chunk_key(reference, i)).await {
                            Ok(Some(chunk)) if self.media.append_sealed_part(&part, &chunk) => {
                                self.restore_resume_save(reference, count, i + 1, &fp);
                            }
                            _ => { ok = false; break; }
                        }
                    }
                    if ok && self.media.adopt_sealed_part(reference, &part) {
                        self.restore_resume_clear(reference);
                        return Some("s3".into());
                    }
                    // KEEP the partial + sidecar — the next attempt resumes where this one stalled.
                } else if self.media.write_raw_sealed(reference, &head) {
                    return Some("s3".into());
                }
                // An EMPTY body is a miss, not a found-but-corrupt copy: fall through to the relays.
            }
        }
        // Then each relay in turn — the circle's own PLUS every other known relay (media is
        // permission-free, so a blob can be served by any reachable relay). Per relay, its plain-HTTP
        // interface is tried FIRST (the reliable cross-NAT path); the iroh blob dial is the fallback.
        for node_hex in self.media_dests(circle_id) {
            if node_hex.starts_with("s3:") { continue; }
            // Relay HTTP interface — the DEFAULT cross-NAT path. Bind out of the lock FIRST so the
            // MutexGuard is dropped before any `.await` below (a guard held across await isn't Send).
            let http_iface = self.relay_http_reachable(&node_hex);
            if let Some((urls, token)) = http_iface {
                let mut http_miss = false;
                for base in urls.iter().filter(|u| !self.http_url_bad(u)) {
                    match self.http_get(base, &token, &key).await {
                        // NOT a miss and NOT an outage: never mark the URL bad (the relay is healthy)
                        // and never set http_miss, or the iroh fallback below is skipped too and a
                        // refusal is laundered into "nobody has it".
                        Err(RelayErr::Forbidden) => {
                            self.note_refused(&node_hex, &format!("media fetch {}", &reference.chars().take(10).collect::<String>()));
                            continue;
                        }
                        Err(RelayErr::Unreachable) => { self.mark_http_url_bad(base); continue; }
                        Ok(None) => { http_miss = true; break; } // reachable, doesn't hold it
                        Ok(Some(head)) => {
                            if let Some(count) = Self::parse_manifest(&head) {
                                if self.web_defers_large(reference, Self::manifest_bytes(&head)) {
                                    return None;
                                }
                    let fp = Self::manifest_fingerprint(&head);
                                let (part, have) = self.restore_resume_open(reference, count, &fp);
                                let mut ok = true;
                                for i in have..count {
                                    match self.http_get(base, &token, &Self::media_chunk_key(reference, i)).await {
                                        Ok(Some(chunk)) if self.media.append_sealed_part(&part, &chunk) => {
                                            self.restore_resume_save(reference, count, i + 1, &fp);
                                        }
                                        _ => { ok = false; break; }
                                    }
                                }
                                if ok && self.media.adopt_sealed_part(reference, &part) {
                                    self.restore_resume_clear(reference);
                                    self.mark_relay_ok(&node_hex);
                                    return Some(node_hex);
                                }
                                // Partial + sidecar kept — the retry resumes on the missing chunks.
                            } else if self.media.write_raw_sealed(reference, &head) {
                                self.mark_relay_ok(&node_hex);
                                return Some(node_hex);
                            }
                            // 200 with an empty body (or a failed local write) counts as a miss —
                            // never as a stored copy that "failed to open" and gets blacklisted.
                            http_miss = true; // answered, but nothing usable landed — don't dial
                            break;
                        }
                    }
                }
                // Reachable HTTP relay that answered 404 (or a completed HTTP attempt): the iroh path
                // serves the SAME store, so skip the ~30s doomed dial for this relay.
                if http_miss { continue; }
            }
            if let Some(client) = self.relay_client_for(&node_hex).await {
                if let Some(head) = client.get(key.clone()).await {
                    if let Some(count) = Self::parse_manifest(&head) {
                        if self.web_defers_large(reference, Self::manifest_bytes(&head)) {
                            return None;
                        }
                    let fp = Self::manifest_fingerprint(&head);
                        // Stream each chunk to the resumable part file on disk — never the whole
                        // blob in RAM, never chunk 0 again after a stall.
                        let (part, have) = self.restore_resume_open(reference, count, &fp);
                        let mut ok = true;
                        for i in have..count {
                            match client.get(Self::media_chunk_key(reference, i)).await {
                                Some(chunk) if self.media.append_sealed_part(&part, &chunk) => {
                                    self.restore_resume_save(reference, count, i + 1, &fp);
                                }
                                _ => { ok = false; break; }
                            }
                        }
                        if ok && self.media.adopt_sealed_part(reference, &part) {
                            self.restore_resume_clear(reference);
                            self.mark_relay_ok(&node_hex);
                            return Some(node_hex);
                        }
                        // Partial + sidecar kept for the next attempt.
                        continue;
                    }
                    if self.media.write_raw_sealed(reference, &head) {
                        self.mark_relay_ok(&node_hex);
                        return Some(node_hex);
                    }
                }
            }
        }
        // Say WHICH it was. Reporting a permissions failure as absence is what made this read as data
        // loss for days — the blob was on the relay the whole time and the device simply wasn't
        // allowed to ask for it.
        let refused = self.roster_needed.lock().len();
        let short = reference.chars().take(12).collect::<String>();
        if refused == 0 {
            log::info!("media restore {short}: NOT FOUND on any relay/S3");
            // A full miss is ALSO the signature of a relay whose HTTP front door we can't use
            // (rotated tunnel / never learned): the blob may sit on a relay we only failed to
            // ASK properly. Try to fetch each dest relay's self-published interface over iroh —
            // if one lands, the retry path finds the blob and the URL gets re-announced. (Our own
            // hosted relay is skipped by relay_client_for's self-guard; media_dests excludes s3.)
            for node_hex in self.media_dests(circle_id) {
                self.refresh_relay_interface_if_needed(&node_hex, false);
            }
        } else {
            log::info!("media restore {short}: REFUSED by {refused} relay(s) — not missing; re-publishing our roster so the retry is allowed");
        }
        None
    }

    /// Fetch a blob, and if every relay REFUSED us rather than lacking it, publish our device roster
    /// to the refusers and try once more. Without this the fetch degrades to a peer ask that only
    /// works while the author happens to be online — which is exactly how media a few days old became
    /// permanently unreachable while fresh media (author still around) looked fine.
    ///
    /// SINGLE-FLIGHT per ref: a caller that finds a fetch of the same ref already running waits for
    /// it and reports whether the blob is now held, instead of downloading it a second time into the
    /// same file (that race is what left a satellite post's preview permanently missing on desktop).
    async fn fetch_media_healing(self: &Arc<Self>, circle_id: &str, reference: &str) -> bool {
        // In a browser, media is fetched only when the page has it on screen (`media_want`) or the
        // person asked for it (`media_download`). Checked HERE, at the one door every download
        // goes through, because the sweep is not the only caller: a new post prefetched its
        // pictures for the notification, and an announce prefetched what it named.
        if self.is_web_device() {
            let st = self.dyn_state.lock();
            if !st.web_media_wanted.contains(reference) && !st.web_large_asked.contains(reference) {
                return false;
            }
        }
        let _claim = loop {
            if let Some(claim) = self.media.claim_fetch(reference) {
                break claim;
            }
            while self.media.fetch_in_flight(reference) {
                crate::rt::sleep(std::time::Duration::from_millis(100)).await;
            }
            if self.media.has(reference) {
                return true;
            }
            // The leader came up empty (or was cancelled): take our own turn.
        };
        if self.media.has(reference) {
            return true; // landed between the caller's check and our claim
        }
        let mut holder = self.fetch_media_from_relay(circle_id, reference).await;
        if holder.is_none() && self.heal_forbidden_relays().await {
            holder = self.fetch_media_from_relay(circle_id, reference).await;
        }
        let got = holder.is_some() && self.accept_fetched_blob(reference);
        // The source we just downloaded a complete, openable copy from HOLDS it — record that, or the
        // 2-minute backfill treats this freshly downloaded blob as unbacked and probes it again (the
        // rc.3 "hot after Load history from your relays" report). Never for a partial / unopenable copy.
        if let Some(dest) = crate::mediaholding::holder_to_record(holder.as_deref(), holder.is_some(), got) {
            self.mark_media_backed_up(&dest, reference);
            self.flush_media_backed_up_throttled();
            qa_media::bump(&qa_media::HOLDER_MARKED_ON_FETCH, 1);
        }
        if got {
            qa_media::bump(&qa_media::RECEIVED_VIA_RELAY, 1);
            // It opens now: drop any session-unopenable mark (Apple `mediaArrived` parity).
            self.dyn_state.lock().media_unopenable.remove(reference);
        }
        got
    }

    /// Gate a just-fetched sealed blob on it actually OPENING before we call the fetch a success.
    ///
    /// A relay serves opaque bytes, so "the GET returned 200" is not "the media arrived". When the
    /// bytes are there and cannot be decrypted for ANY of our circles, the stored copy is BAD, not
    /// missing — and until now that was a permanent, silent dead end on this platform: the unopenable
    /// blob was written to disk, `LocalMedia::has` began answering true, the ref dropped out of
    /// `request_missing_media`, and the post kept a broken placeholder forever with nothing logged.
    ///
    /// The most likely way a blob gets into this state is a resumed chunked upload that stitched
    /// windows from two DIFFERENT seals: sealing is not byte-stable (per-recipient key material plus a
    /// fresh nonce), so the result reassembles to exactly the right length and decrypts to nothing.
    /// That is fixed at the source now (a seal is reused across retries), but blobs written during the
    /// window are still out there.
    ///
    /// So: say what actually happened, drop the bad bytes rather than let them masquerade as held
    /// media, and remember the ref for this session so the 20-second sweep stops re-downloading the
    /// same unopenable blob every cycle. Only the AUTHOR can really repair it — they still hold the
    /// plaintext and their forced re-seal (`maybe_reseal_own_media`) overwrites the stored copy — and
    /// because the skip is in-session only, a repaired blob is picked up on the next run.
    /// iOS `SharedStore.restore`'s "found … but OPEN FAILED" branch.
    fn accept_fetched_blob(self: &Arc<Self>, reference: &str) -> bool {
        let Some(path) = self.media.sealed_path(reference) else { return false };
        let circles = self.social.circles();
        if circles.is_empty() {
            return true; // nothing to judge it against — under-claiming corruption is the safe direction
        }
        let size = crate::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
        if size == 0 {
            // Nothing to judge: an empty file is a MISS, never "found but corrupt" — blacklisting
            // it would stop every retry this session for a blob that may be fine on the relay.
            self.media.delete(reference);
            return false;
        }
        // Above ~64 MB decrypt file→file (native, streaming) rather than pulling the blob — and a copy
        // of it per circle — into RAM. "Too big to check in memory" must never become "declared
        // corrupt": that would delete perfectly good video.
        //
        // Not in a browser: `open_circle_media_file` reads and writes real files, which a browser doesn't have, so there
        // every video over 64 MB was taken for corrupt and thrown away. It is checked in memory like any other.
        let opened = if size > 64 * 1024 * 1024 && !cfg!(target_arch = "wasm32") {
            let probe = path.with_extension("openprobe");
            let ok = circles.iter().any(|c| {
                self.social.open_circle_media_file(
                    c.id.clone(),
                    path.to_string_lossy().into_owned(),
                    probe.to_string_lossy().into_owned(),
                )
            });
            let _ = crate::fs::remove_file(&probe);
            ok
        } else {
            let Some(stored) = self.media.raw_sealed(reference) else { return false };
            circles
                .iter()
                .any(|c| self.social.open_circle_media(c.id.clone(), stored.clone()).is_some())
        };
        if opened {
            return true;
        }
        let short = reference.chars().take(12).collect::<String>();
        log::warn!(
            "media restore {short}: found ({size}B) but OPEN FAILED for all {} circles — the stored copy is bad, not missing; dropping it and not re-fetching this session",
            circles.len()
        );
        self.media.delete(reference);
        self.dyn_state.lock().media_unopenable.insert(reference.to_string());
        false
    }

    /// Ask `targets` for `reference`: frame 33 with our bitmap when we hold a partial of it, else the
    /// plain frame 3 the callers already built.
    ///
    /// The frame-3 path is byte-for-byte what it always was, deliberately — a FIRST request has no
    /// bitmap to send, and keeping it identical is what keeps the common case compatible with every
    /// peer in the field. Only a RE-request for a ref we're part-way through upgrades to 33.
    ///
    /// An un-upgraded peer drops frame 33 on the floor and says nothing, so silence is the only
    /// signal we get: fall back to a full frame 3 after 8s if no chunk arrived. That fallback is
    /// bounded to ONE pending task per ref — never one per incoming request, or a peer could make us
    /// spawn tasks by re-asking.
    fn ask_for_media(self: &Arc<Self>, reference: &str, my_hex: &str, plain: Vec<u8>, targets: Vec<String>) {
        // MY OWN DEVICES GET THE ASK TOO. `targets` is the contact list, and my own devices are not
        // contacts — they live in the account's device roster. Without this a desktop and a phone on
        // the same account could each be holding what the other needs, both online, with no lane
        // between them: the fetch just kept "asking peers" that could never answer. (Apple parity:
        // `FeedStore.askForMedia`; Android: `askForMedia`.)
        let hint = self.dyn_state.lock().reassembly.resume_hint(reference);
        let Some((total, got)) = hint else {
            for id_hex in &targets {
                self.send_frame(wire::MEDIA_REQ, &plain, id_hex);
            }
            self.live_deliver_to_my_devices(wire::MEDIA_REQ, &plain);
            return;
        };
        let before = got.len() as u32;
        let resume = wire::resume_frame(my_hex, reference, total, &got);
        log::debug!(
            "media RESUME asking for {}: have {}/{}",
            &reference[..reference.len().min(12)],
            before,
            total
        );
        for id_hex in &targets {
            self.send_frame(wire::MEDIA_RESUME_REQ, &resume, id_hex);
        }
        self.live_deliver_to_my_devices(wire::MEDIA_RESUME_REQ, &resume);
        if !self.dyn_state.lock().resume_fallback.insert(reference.to_string()) {
            return; // a fallback for this ref is already armed
        }
        let me = self.clone();
        let reference = reference.to_string();
        crate::rt::spawn(async move {
            crate::rt::sleep(std::time::Duration::from_secs(8)).await;
            let progressed = {
                let mut st = me.dyn_state.lock();
                st.resume_fallback.remove(&reference);
                st.reassembly.progress(&reference).map(|n| n != before).unwrap_or(true)
            };
            if progressed || me.media.has(&reference) {
                return; // chunks arrived (or the whole thing did) — the peer understood 33
            }
            log::debug!(
                "media RESUME {}: no answer to frame 33 — falling back to a full request",
                &reference[..reference.len().min(12)]
            );
            for id_hex in &targets {
                me.send_frame(wire::MEDIA_REQ, &plain, id_hex);
            }
            me.live_deliver_to_my_devices(wire::MEDIA_REQ, &plain);
        });
    }

    async fn handle_media_request(self: &Arc<Self>, body: &[u8]) {
        if body.len() <= 64 {
            return;
        }
        let requester = String::from_utf8_lossy(&body[..64]).into_owned();
        if requester.len() != 64 {
            return;
        }
        let reference = String::from_utf8_lossy(&body[64..]).into_owned();
        if reference.is_empty() || !self.media.has(&reference) {
            return;
        }
        if !self.relay_first_allows_stream(&reference, &requester).await {
            return;
        }
        let Some(bytes) = self.media.load_any_circle(&self.social, &reference) else { return };
        // Frame 3 means "send everything" and always has — see `wire::MEDIA_RESUME_REQ`.
        self.serve_chunks_once(&reference, &requester, &bytes, None).await;
    }

    /// Relay-first serving (Apple `HeavyWorkPolicy.decideServe` / Android parity, desktop subset).
    ///
    /// A friend asking us for a blob a relay already holds is pointed at the relay (frame 32) instead
    /// of being streamed a KEM-sealed chunk at a time — the phone-side version of this is what kept a
    /// user's iPhone hot mid-call. Up to three hints per ref per requester per 30 minutes; a requester
    /// that keeps asking after that provably cannot read the relay copy and is served directly. Nothing
    /// is streamed while a call is up here (it owns the uplink). Returns whether to stream now.
    async fn relay_first_allows_stream(self: &Arc<Self>, reference: &str, requester: &str) -> bool {
        let allowed = self.relay_first_decide(reference, requester).await;
        if !requester.eq_ignore_ascii_case(&self.social.my_node_hex()) {
            qa_media::bump(&qa_media::REQUESTS_FROM_FRIENDS, 1);
        }
        allowed
    }

    async fn relay_first_decide(self: &Arc<Self>, reference: &str, requester: &str) -> bool {
        const MAX_HINTS: u32 = 3;
        const WINDOW_MS: u64 = 30 * 60_000;
        static HINTS: std::sync::OnceLock<StdMutex<HashMap<String, (u32, u64)>>> = std::sync::OnceLock::new();
        let short = |r: &str| r.chars().take(12).collect::<String>();
        let own = requester.eq_ignore_ascii_case(&self.social.my_node_hex());
        if matches!(self.qa_call_state(), Some((ringing, in_call)) if ringing || in_call) {
            log::info!("media REQ {}: not serving — a call is up", short(reference));
            qa_media::bump(&qa_media::DECLINED, 1);
            return false;
        }
        let own_relay = self.own_hosted_relay_hex();
        let suffix = format!("|{reference}");
        let on_relay = {
            let st = self.dyn_state.lock();
            st.media_backed_up.iter().any(|k| {
                k.ends_with(&suffix) && (own_relay.is_empty() || !k.starts_with(&format!("{own_relay}|")))
            })
        };
        if !on_relay {
            return true;
        }
        // They had to come to US for bytes we already backed up — so no relay served them. That is a
        // signal about our own backup, not just a request to answer.
        self.reverify_backup_after_direct_ask(reference).await;
        if own {
            return true; // own devices ride the cheap account-key lane
        }
        let mut circle_id: Option<String> = None;
        'outer: for c in self.social.circles() {
            for item in self.social.feed(c.id.clone(), now_ms(), None) {
                if item.media.iter().any(|m| m == reference)
                    || item.comments.iter().any(|cm| cm.media.iter().any(|m| m == reference))
                {
                    circle_id = Some(c.id.clone());
                    break 'outer;
                }
            }
        }
        let Some(circle_id) = circle_id else { return true };
        if self.relays_for(&circle_id).is_empty() {
            return true;
        }
        let now = now_ms();
        let hinted = {
            let mut map = HINTS.get_or_init(|| StdMutex::new(HashMap::new())).lock();
            if map.len() > 2_000 {
                map.clear();
            }
            let e = map.entry(format!("{reference}|{requester}")).or_insert((0, now));
            if now.saturating_sub(e.1) >= WINDOW_MS {
                *e = (0, now);
            }
            if e.0 >= MAX_HINTS {
                false
            } else {
                e.0 += 1;
                true
            }
        };
        if !hinted {
            return true; // hint budget spent — their relay fetch keeps failing; serve directly
        }
        log::info!(
            "media REQ {} from {}: on a relay — hinting instead of streaming",
            short(reference),
            &requester[..requester.len().min(8)]
        );
        let body = self.media_frame_body(reference, &circle_id, "");
        self.send_call_frame(wire::MEDIA_AVAILABLE, &body, requester);
        qa_media::bump(&qa_media::HINTS_SENT, 1);
        false
    }

    /// A peer asked us DIRECTLY for a blob we hold — meaning they could not fetch it from any relay we
    /// share. That is the only signal in the system that a STORED copy has gone bad, and until now
    /// nothing listened to it: the backup ledger is write-once, so a relay copy that is missing chunks
    /// stays missing forever while this device goes on showing the post as safely backed up.
    ///
    /// Throttled to once an hour per ref — an unreachable peer re-asks on a timer, and a re-verify
    /// must never become a re-upload storm. Deliberately not a FORCED backup: this is a probe, and it
    /// re-uploads only the windows a destination actually turns out to lack (see
    /// [`Self::completeness_probe_key`]). Apple parity: `FeedStore.reverifyBackupAfterDirectAsk`;
    /// Android: `reverifyBackupAfterDirectAsk`.
    async fn reverify_backup_after_direct_ask(self: &Arc<Self>, reference: &str) {
        const INTERVAL_MS: u64 = 3_600_000;
        let now = now_ms();
        {
            let mut st = self.dyn_state.lock();
            if let Some(at) = st.backup_reverified_at.get(reference) {
                if now.saturating_sub(*at) < INTERVAL_MS {
                    return;
                }
            }
            st.backup_reverified_at.insert(reference.to_string(), now);
            if st.backup_reverified_at.len() > 2_000 {
                st.backup_reverified_at.clear();
            }
        }
        // The circle whose feed references this blob — the one whose relays should hold its bytes.
        let mut circle_id: Option<String> = None;
        'outer: for c in self.social.circles() {
            for item in self.social.feed(c.id.clone(), now_ms(), None) {
                let hit = item.media.iter().any(|m| m == reference)
                    || item.comments.iter().any(|cm| cm.media.iter().any(|m| m == reference));
                if hit {
                    circle_id = Some(c.id.clone());
                    break 'outer;
                }
            }
        }
        let Some(circle_id) = circle_id else { return };
        self.forget_media_backed_up_ref(reference); // the verdict we're re-testing
        log::info!(
            "media REQ {}: asked directly for media we backed up — re-probing its relay copies",
            &reference[..reference.len().min(10)]
        );
        self.upload_media(&circle_id, reference).await;
    }

    /// Frame 33 — a RESUME request carrying a bitmap of what the requester already holds, so the
    /// serve can skip it. A transfer that died on chunk 1,599 of 1,600 costs one chunk to finish
    /// rather than the whole file again. See `wire::MEDIA_RESUME_REQ` for why frame 3 is untouched.
    async fn handle_media_resume_request(self: &Arc<Self>, body: &[u8]) {
        let Some(req) = wire::parse_resume_frame(body) else { return };
        if !self.media.has(&req.reference) {
            return;
        }
        if !self.relay_first_allows_stream(&req.reference, &req.requester_hex).await {
            return;
        }
        let Some(bytes) = self.media.load_any_circle(&self.social, &req.reference) else { return };
        let total = ((bytes.len() + MEDIA_CHUNK_SIZE - 1) / MEDIA_CHUNK_SIZE).max(1) as u32;
        // A total that disagrees with ours means their partial was built against different bytes, so
        // their bitmap indexes something else and honouring it would leave permanent holes. Send the
        // whole file and let the content-address check at adoption sort out which copy is real.
        // Expanding their bitmap only HERE — after the totals agree — is what bounds the work by a
        // file we hold rather than by the chunk count the peer declared (see wire::ResumeReq).
        let missing: HashSet<u32> = if total == req.total {
            let theirs = wire::bitmap_indices(&req.bitmap, total);
            (0..total).filter(|i| !theirs.contains(i)).collect()
        } else {
            (0..total).collect()
        };
        if missing.is_empty() {
            return; // they have it all; the last chunk is presumably still in flight
        }
        log::debug!(
            "media RESUME {}: {}/{} chunks still needed by {}",
            &req.reference[..req.reference.len().min(12)],
            missing.len(),
            total,
            &req.requester_hex[..8]
        );
        self.serve_chunks_once(&req.reference, &req.requester_hex, &bytes, Some(&missing)).await;
    }

    /// Run the ONE serve for this (ref, requester), or do nothing if one is already streaming.
    /// See [`DynState::chunk_serving`] for why doing nothing is the correct answer mid-transfer.
    async fn serve_chunks_once(
        self: &Arc<Self>,
        reference: &str,
        requester_hex: &str,
        bytes: &[u8],
        missing: Option<&HashSet<u32>>,
    ) {
        let key = format!("{reference}|{requester_hex}");
        {
            let mut st = self.dyn_state.lock();
            if !st.chunk_serving.insert(key.clone()) {
                log::debug!(
                    "media serve {}: already streaming to {}, ignoring",
                    &reference[..reference.len().min(12)],
                    &requester_hex[..requester_hex.len().min(8)]
                );
                return;
            }
        }
        self.send_media_chunks(reference, bytes, requester_hex, missing).await;
        // Cleared however the serve ends — a seal failure returns early mid-file, and leaving the key
        // behind would lock this pair out of ever being served again this session.
        self.dyn_state.lock().chunk_serving.remove(&key);
    }

    /// Send a frame and WAIT for it, rather than spawning a task that outlives the caller.
    ///
    /// [`Self::send_frame`] spawns per target, which is right for one-off frames and very wrong for a
    /// serve loop: a 200 MB video is ~6,400 chunks, each spawning a task per device holding its own
    /// 32 KB frame clone. Nothing awaited them, so the loop finished in milliseconds and left tens of
    /// thousands of queued sends holding the whole file in memory — an unbounded backlog that gets
    /// worse the slower the link is.
    ///
    /// Awaiting makes the serve loop self-pacing: it cannot outrun the transport, memory stays at one
    /// chunk, and the rate follows the actual link instead of a fixed sleep (which would be slower
    /// than necessary on a fast link and still unbounded on a slow one).
    async fn send_frame_awaited(self: &Arc<Self>, t: u8, payload: &[u8], to_node_hex: &str) {
        let node = self.node.lock().clone();
        let Some(node) = node else { return };
        let frame = wire::frame(t, payload);
        let mut targets = self.social.device_node_ids_for(to_node_hex.to_string());
        if targets.is_empty() {
            targets.push(to_node_hex.to_string());
        }
        for h in self.device_hints_for(to_node_hex) {
            if !targets.iter().any(|t| t.eq_ignore_ascii_case(&h)) {
                targets.push(h);
            }
        }
        for to in targets {
            if let Err(e) = node.send_to_node(to.clone(), frame.clone()).await {
                log::debug!("send type={t} to {} failed: {e}", &to.chars().take(8).collect::<String>());
            }
        }
    }

    /// Stream a media file to the requester as individually-sealed 32 KB chunks.
    ///
    /// `missing` (from a resume request, frame 33) restricts the stream to the chunks the requester
    /// says it still needs. Skipping one is FREE — no seal, no frame, no send — which is the whole
    /// economy of resume. `None` sends everything, which is what a frame-3 first request means.
    async fn send_media_chunks(
        self: &Arc<Self>,
        reference: &str,
        bytes: &[u8],
        requester_hex: &str,
        missing: Option<&HashSet<u32>>,
    ) {
        let total = ((bytes.len() + MEDIA_CHUNK_SIZE - 1) / MEDIA_CHUNK_SIZE).max(1) as u32;
        let ref_bytes = reference.as_bytes();
        // Own-device (the requester is MY OWN account) → seal each chunk with the symmetric account-key, which
        // a sibling can always open (KEM-to-self decap is unreliable). A friend requester → per-recipient KEM
        // seal as before. The receiver tries the symmetric open first, then falls back to the engine's KEM.
        let own = requester_hex == self.node_id_hex();
        let own_key = if own { Some(self.own_media_key()) } else { None };
        qa_media::bump(if own { &qa_media::SERVED_DIRECT_OWN } else { &qa_media::SERVED_DIRECT_FRIEND }, 1);
        for index in 0..total {
            if missing.is_some_and(|m| !m.contains(&index)) {
                continue; // requester already has it
            }
            let offset = index as usize * MEDIA_CHUNK_SIZE;
            let end = (offset + MEDIA_CHUNK_SIZE).min(bytes.len());
            if offset >= end {
                break;
            }
            let chunk = &bytes[offset..end];
            let sealed = if let Some(key) = own_key.as_ref() {
                haven_p2p::crypto::seal(key, chunk)
            } else {
                match self.social.seal_media(requester_hex.to_string(), chunk.to_vec()) {
                    Ok(s) => s,
                    Err(_) => return,
                }
            };
            self.send_frame_awaited(wire::MEDIA_CHUNK, &wire::chunk_frame(ref_bytes, index, total, &sealed), requester_hex)
                .await;
            if !own {
                qa_media::bump(&qa_media::SERVED_DIRECT_FRIEND_BYTES, chunk.len() as u64);
            }
        }
    }

    fn handle_media_chunk(self: &Arc<Self>, body: &[u8]) {
        if body.len() < 2 {
            return;
        }
        let ref_len = (body[0] as usize) | ((body[1] as usize) << 8);
        if body.len() < 2 + ref_len + 8 {
            return;
        }
        let reference = String::from_utf8_lossy(&body[2..2 + ref_len]).into_owned();
        let mut off = 2 + ref_len;
        let index = u32::from_le_bytes([body[off], body[off + 1], body[off + 2], body[off + 3]]);
        off += 4;
        let total = u32::from_le_bytes([body[off], body[off + 1], body[off + 2], body[off + 3]]);
        off += 4;
        let sealed = &body[off..];
        // `total` is peer-controlled and now sizes a bitmap, so it is bounded here as well as at the
        // frame-33 parse: believed, `u32::MAX` would ask for a 536 MB `Vec` of bits.
        if reference.is_empty() || total == 0 || total > wire::MAX_RESUME_CHUNKS || index >= total {
            return;
        }
        // A peer-named ref becomes a map key, a file name and a line of the resume index: only a
        // well-formed content ref may pass (no separators, tabs, newlines or traversal).
        if !haven_p2p::mediaref::is_safe(&reference) {
            return;
        }
        // A chunk's ciphertext is at most one chunk plus sealing overhead; anything larger is not ours.
        if sealed.len() > MEDIA_CHUNK_SIZE + 4096 {
            return;
        }
        if self.media.has(&reference) {
            return;
        }
        // Own-device chunks are symmetric (account-key) sealed; friend chunks are KEM. Try the cheap
        // symmetric open first, then fall back to the engine's KEM open.
        let plain = haven_p2p::crypto::open(&self.own_media_key(), sealed)
            .ok()
            .or_else(|| self.social.open_media(sealed.to_vec()));
        let Some(plain) = plain else { return };
        if plain.len() > MEDIA_CHUNK_SIZE {
            return;
        }
        // Reassembly is POSITIONAL and ON DISK: chunk N's plaintext goes at offset N*chunkSize, so
        // the partial is a valid sparse file with holes exactly where the missing chunks are. That is
        // what makes it resumable — and it removes the old in-memory accumulation (with its silent
        // 1 GB cap, above which a fully-received transfer was simply dropped).
        let part_name = {
            let mut st = self.dyn_state.lock();
            if st.reassembly.get(&reference).map(|r| r.got.contains(&index)).unwrap_or(false) {
                return; // already on disk — a re-send filling someone else's gap, or our own resume
            }
            let (name, is_new) = st.reassembly.begin(&reference, LocalMedia::part_name(&reference), total);
            if is_new {
                // Truncate ONLY for a transfer starting from nothing: a RESUMED one must never lose
                // the 99% already on disk. Done under the same lock as the record it belongs to —
                // chunks arrive concurrently, and a truncate racing another chunk's positional write
                // would erase bytes the bitmap already claims, the one direction it must never lie in.
                self.media.new_plain_part(&reference);
            }
            name
        };
        let part = self.media.part_path(&part_name);
        if !self.media.write_part_at(&part, index as u64 * MEDIA_CHUNK_SIZE as u64, &plain) {
            // A chunk whose bytes did NOT land must not enter the bitmap. Understating progress costs
            // one re-sent chunk; overstating it leaves a hole nothing will ever ask for again.
            return;
        }
        let complete = {
            let mut st = self.dyn_state.lock();
            st.reassembly.mark(&reference, index).unwrap_or(false)
        };
        if !complete {
            return;
        }
        // Adoption verifies the content address (streamed) before sealing. Either way the reassembly
        // is over: on rejection the partial is already discarded, so leaving the record behind would
        // resurrect a bitmap whose bytes are gone and stall the ref forever.
        let ok = self.media.adopt_plain_part(&self.social, DEFAULT_CIRCLE, &reference, &part);
        {
            let mut st = self.dyn_state.lock();
            st.reassembly.clear(&reference);
            st.resume_fallback.remove(&reference);
        }
        if ok {
            qa_media::bump(&qa_media::RECEIVED_VIA_DIRECT, 1);
            self.emit_changed();
        }
    }

    // ---- local media (attach + display) -------------------------------------------------

    pub fn add_local_media(&self, circle_id: &str, bytes: &[u8], is_video: bool) -> String {
        self.media.store(&self.social, circle_id, bytes, is_video)
    }

    /// Stage a media FILE already on disk (drag-drop / file picker) sealed to the circle, via the core's
    /// off-heap file→file seal so a large video never doubles peak RAM as a plaintext + sealed `Vec` pair
    /// in this process. Returns the media ref, or `None` on an IO error. Mirrors iOS' file-based backup.
    pub fn add_local_media_file(&self, circle_id: &str, path: &str, is_video: bool) -> Option<String> {
        let kind = if is_video {
            crate::localmedia::MediaKind::Video
        } else {
            crate::localmedia::MediaKind::Image
        };
        self.media
            .store_file(&self.social, circle_id, std::path::Path::new(path), kind)
            .ok()
    }

    /// Mint the 512px AVIF preview for an image and store it, returning its ref.
    ///
    /// Desktop's composer downscales and re-encodes in the WEBVIEW, but Chromium's canvas cannot
    /// write AVIF — only PNG, JPEG and WebP — so this one encode has to happen in Rust
    /// (`docs/PREVIEW-TIER-DESIGN.md` §2). The caller hands over the same sanitized bytes it is
    /// about to attach; we decode, fit to 512 on the longest edge, and encode to the shared byte
    /// budget.
    ///
    /// `None` means "no preview for this item" — a picture we cannot decode, or one the encoder
    /// could not fit. It is never a reason to send full media on a constrained link.
    pub fn mint_preview(&self, circle_id: &str, bytes: &[u8]) -> Option<String> {
        let avif = crate::preview::encode_image_bytes(bytes)?;
        Some(self.media.store(&self.social, circle_id, &avif, false))
    }

    pub fn add_local_audio(&self, circle_id: &str, bytes: &[u8]) -> String {
        self.media.store_kind(&self.social, circle_id, bytes, crate::localmedia::MediaKind::Audio)
    }

    /// Zip / file attachment (`file_` prefix) — Apple/Android parity.
    pub fn add_local_file(&self, circle_id: &str, bytes: &[u8]) -> String {
        self.media
            .store_kind(&self.social, circle_id, bytes, crate::localmedia::MediaKind::File)
    }

    /// Make every stored blob in `references` openable by every circle in `circle_ids` (see
    /// [`LocalMedia::reseal_for_circles`]). Synthetic markers (`thumb:`/`geo:`…) are skipped. Errs
    /// naming the first ref that could not be re-sealed, so the caller never posts an attachment
    /// that the extra circles' members could not open.
    pub fn reseal_media_for_circles(
        &self,
        origin_circle: &str,
        references: &[String],
        circle_ids: &[String],
    ) -> Result<(), String> {
        for r in references {
            if crate::localmedia::LocalMedia::is_synthetic(r) {
                continue;
            }
            if !self.media.reseal_for_circles(&self.social, origin_circle, r, circle_ids) {
                return Err(format!("cannot re-seal media {} for the selected circles", short(r)));
            }
        }
        Ok(())
    }

    /// Is this blob's sealed copy held here right now? (Cheap: it opens nothing.)
    pub fn media_held(&self, reference: &str) -> bool {
        self.media.has(reference)
    }

    /// Decrypt a stored media ref for display, trying the given circle then any circle.
    pub fn media_bytes(&self, circle_id: &str, reference: &str) -> Option<Vec<u8>> {
        self.media
            .load(&self.social, circle_id, reference)
            .or_else(|| self.media.load_any_circle(&self.social, reference))
    }

    // ---- calls (signaling only; WebRTC media lives in the WebView) ----------------------

    /// Parse an inbound call frame and forward it to the UI's WebRTC mesh via `haven:call`.
    ///
    /// The frame is sealed + signed to us (audit R1). Open + verify BEFORE anything else: drop any
    /// frame we can't decrypt or whose Ed25519 signature doesn't verify against the carried sender
    /// bundle for this recipient + frame type (a relay-forged, relay-rewritten, or replayed-as-
    /// another-type frame all fail here), and drop one whose PROVEN sender doesn't match the
    /// self-declared `from` prefix the parsers key on. This runs identically for direct and
    /// frame-9-relayed frames — authentication is the signature, not a transport id.
    fn handle_call(self: &Arc<Self>, t: u8, sealed: &[u8]) {
        // One line per frame at info: the qa_last_call_event slot is single-value and the ICE flood
        // overwrites it in seconds — "did the ACCEPT ever arrive" was undiagnosable after the fact.
        log::info!("call-frame recv t={t} ({} bytes)", sealed.len());
        *self.qa_last_call_event.lock() = format!("recv:{t}");
        let Some(app) = self.app.lock().clone() else {
            *self.qa_last_call_event.lock() = format!("recv-no-app:{t}");
            return;
        };
        // The verified sender is re-derived per frame type below, from the parser's own `from` field
        // — `open_sealed_frame` has already proven the two agree.
        let Some((_declared, body)) = self.open_sealed_frame(t, sealed) else {
            // An unopenable frame is otherwise identical to one that never arrived — the exact
            // ambiguity that made the stuck-call bug unreadable from outside.
            log::warn!("call-frame t={t} UNOPENABLE (seal/signature)");
            *self.qa_last_call_event.lock() = format!("recv-unopenable:{t}");
            return;
        };
        // Only a frame that OPENED is remembered: a forged copy must not be able to shadow the real one.
        if !self.dyn_state.lock().sdp_replay.first_time(t, sealed) {
            log::info!("call-frame t={t} already applied (a late copy by another route) — ignored");
            return;
        }
        let body = body.as_slice();
        let Some(ev) = self.call_event(t, body) else { return };
        if !self.call_event_allowed(t, &ev) {
            return;
        }
        if let Err(e) = app.emit("haven:call", ev) {
            *self.qa_last_call_event.lock() = format!("emit-failed:{t}:{e}");
        } else {
            *self.qa_last_call_event.lock() = format!("emitted:{t}");
        }
    }

    /// Parse one OPENED call frame into the event the webview consumes (`haven:call`), or `None` when
    /// it is malformed, stale, or not a call frame. Also settles the dialing retransmit loop for the
    /// frames that answer it. Split out of `handle_call` so the parsing is testable without a window.
    fn call_event(&self, t: u8, body: &[u8]) -> Option<serde_json::Value> {
        match t {
            wire::CALL_INVITE => callwire::parse_invite_name(body).map(|(from, name)| {
                serde_json::json!({ "kind": "invite", "from": from, "name": name, "sessionId": format!("legacy:{from}"), "roster": [from] })
            }),
            wire::GROUP_INVITE => callwire::parse_group_invite(body).and_then(|g| {
                // Optional 4th field (newer senders): the invite's send time. A copy older than
                // the caller's entire dialing window (180s, generous for clock skew) is a replay —
                // a relay hop or reconnect delivering it long after the caller gave up. It must
                // not reach the UI (ring or resurrect a session's roster).
                if let Some(ts) = g.sent_at {
                    let age = (now_ms() / 1000).saturating_sub(ts);
                    if age > 180 {
                        log::info!("dropping stale call invite (age={age}s)");
                        return None;
                    }
                }
                Some(serde_json::json!({ "kind": "groupInvite", "from": g.from, "sessionId": g.session_id, "groupName": g.group_name, "roster": g.roster }))
            }),
            wire::CALL_ACCEPT => callwire::parse_accept(body).map(|a| {
                self.dialing.lock().settle(&a.session_id);   // answered — stop re-sending the invite
                serde_json::json!({ "kind": "accept", "from": a.from, "sessionId": a.session_id })
            }),
            wire::CALL_HANGUP => callwire::parse_hangup(body).map(|(from, sid)| {
                self.dialing.lock().settle(&sid);   // declined / gone — stop re-sending the invite
                // Carry the session up to the UI so it can ignore a BYE for a call it is not in.
                serde_json::json!({ "kind": "hangup", "from": from, "sessionId": sid })
            }),
            wire::CALL_HANDLED => callwire::parse_accept(body).map(|a| {
                serde_json::json!({ "kind": "handledElsewhere", "from": a.from, "sessionId": a.session_id })
            }),
            // 35: my account ENDED this session elsewhere. Distinct from handledElsewhere, which the
            // UI deliberately applies only while still ringing — this one must also end a call this
            // device has already answered, which is the case that left desktop in a dead call.
            wire::CALL_ENDED_ELSEWHERE => callwire::parse_accept(body).map(|a| {
                serde_json::json!({ "kind": "endedElsewhere", "from": a.from, "sessionId": a.session_id })
            }),
            wire::SDP_OFFER | wire::SDP_ANSWER | wire::ICE => callwire::parse_signal(body, "").map(|s| {
                let kind = match t { wire::SDP_OFFER => "offer", wire::SDP_ANSWER => "answer", _ => "ice" };
                serde_json::json!({ "kind": kind, "from": s.from, "sessionId": s.session_id, "json": String::from_utf8_lossy(&s.json) })
            }),
            // Frame 22 — a peer's camera went on/off. Without it a peer who stops their video
            // leaves everyone staring at a frozen last frame instead of their avatar.
            wire::CALL_CAMERA => callwire::parse_camera_state(body).filter(|(from, _)| self.camera_state_is_current(from, body)).map(|(from, on)| {
                serde_json::json!({ "kind": "camera", "from": from, "on": on })
            }),
            _ => None,
        }
    }

    /// The gate between a parsed call event and the webview: only a known contact's frames pass (a
    /// stranger can't ring, inject, or negotiate a call), and frames 30/35 pass only from MY OWN
    /// account. Split out of `handle_call` for the same reason as [`Self::call_event`].
    fn call_event_allowed(&self, t: u8, ev: &serde_json::Value) -> bool {
        // Only a known contact's call frames reach the UI — a stranger can't ring, inject, or
        // negotiate a call (audit F3, iOS/Android parity). These frames are unsealed, so the
        // self-asserted `from` is gated against the contact list here.
        let from = ev.get("from").and_then(|v| v.as_str()).unwrap_or("");
        // Frame 30 comes from MY OWN account, which is never in my contact list — gate it on that
        // instead. Narrow on purpose: only my own account may silence my ring, and the signature
        // verified above is what proves it. (The UI then refuses to act on one for a call it has
        // already answered, so a late copy can never hang up a live conversation.)
        // 30 AND 35 come from MY OWN account, which is never in my contact list. When 35 was
        // added, only 30 got the own-account exemption — so the teardown frame was received,
        // opened, verified… and silently dropped three lines from the webview. The engine's own
        // diagnostic said "recv:35" while the UI never heard a thing, which is exactly the split
        // the call_engine dump block finally made visible.
        if t == wire::CALL_HANDLED || t == wire::CALL_ENDED_ELSEWHERE {
            if !from.eq_ignore_ascii_case(&self.social.my_node_hex()) {
                return false;
            }
        } else if !self.is_contact(from) {
            log::warn!("call-frame t={t} DROPPED at contact gate (from={})", &from.chars().take(12).collect::<String>());
            return false;
        }
        true
    }

    // ---- "Tell me when this media is back" (frames 31/32) --------------------------------

    /// Body of both media frames, addressed from us. The format itself lives in `wire`.
    fn media_frame_body(&self, reference: &str, circle_id: &str, post_id: &str) -> Vec<u8> {
        wire::media_frame(&self.social.my_node_hex(), reference, circle_id, post_id)
    }

    /// Whether a PERSON is waiting to hear that `reference` is back.
    ///
    /// The manual list, not `media_wanted`: the automatic sweep writes to the latter, and telling
    /// someone "we'll tell you when it's back" about a repair that deliberately never notifies both
    /// promises something that won't happen and hides the button that would earn it.
    pub fn media_is_wanted(&self, reference: &str) -> bool {
        self.prefs.lock().media_wanted_manual.iter().any(|r| r == reference)
    }

    /// Ask a post's AUTHOR to re-upload media a relay has swept, and remember that we asked.
    ///
    /// The request rides the sealed frame path, which means the circle mailbox carries it: an author
    /// offline for a week gets it the moment they next sync. That is the whole mechanism — nothing is
    /// parked on a relay by hand, and no relay-side change was needed.
    /// `manual` = a PERSON asked ("Notify me when it's back"). The held-but-unreadable sweep calls
    /// this too, on its own, and those asks must stay silent — see `Prefs::media_wanted_manual`.
    pub fn request_media_when_available(
        self: &Arc<Self>,
        reference: String,
        circle_id: String,
        post_id: String,
        author_short: String,
        manual: bool,
    ) {
        let Some(author_hex) = self.id_hex_for(&author_short) else {
            log::info!("media-wanted {}: author not resolvable — cannot ask", short(&reference));
            return;
        };
        {
            let mut p = self.prefs.lock();
            if manual && !p.media_wanted_manual.iter().any(|r| *r == reference) {
                p.media_wanted_manual.push(reference.clone());
                while p.media_wanted_manual.len() > 500 {
                    p.media_wanted_manual.remove(0);
                }
                let _ = p.save(&self.paths);
            }
            if !p.media_wanted.iter().any(|r| *r == reference) {
                p.media_wanted.push(reference.clone());
                // Bounded: someone who taps this on everything shouldn't grow an unbounded list, and
                // the oldest asks are the least likely to still matter.
                while p.media_wanted.len() > 500 {
                    p.media_wanted.remove(0);
                }
                let _ = p.save(&self.paths);
            }
        }
        let body = self.media_frame_body(&reference, &circle_id, &post_id);
        self.send_call_frame(wire::MEDIA_WANTED, &body, &author_hex);
        log::info!("media-wanted {} → author {}", short(&reference), short(&author_hex));
        self.emit_changed();
    }

    /// Author side: someone wants media from a post of ours that a relay no longer holds. If we still
    /// have the original, put it back on a relay we share and tell them when it lands.
    ///
    /// This is the point of the feature: media stays reachable for as long as its AUTHOR keeps a copy,
    /// rather than for as long as a relay's retention window.
    async fn handle_media_wanted(self: &Arc<Self>, sealed: &[u8]) {
        let Some((from, body)) = self.open_sealed_frame(wire::MEDIA_WANTED, sealed) else { return };
        let Some((reference, circle_id, post_id)) = wire::parse_media_frame(&body) else { return };
        if !self.is_contact(&from) {
            return; // only our circle may ask
        }
        // Only serve a circle they're actually IN — a request names a circle, and naming one is not
        // the same as belonging to it.
        let members = self.social.contact_node_ids(circle_id.clone());
        if !members.iter().any(|m| m.eq_ignore_ascii_case(&from)) {
            log::info!(
                "media-wanted {} from {} — not a member of {}, ignoring",
                short(&reference), short(&from), short(&circle_id)
            );
            return;
        }
        if !self.media.has(&reference) {
            log::info!("media-wanted {} from {} — we don't hold it either", short(&reference), short(&from));
            return;
        }
        // Holding the SEALED blob is not enough to REPAIR it. An asker who cannot open a blob is
        // almost always not one of its recipients — media is sealed once to a fixed list and never
        // re-sealed, so anyone who joined later is excluded permanently. Fixing that needs a FRESH
        // seal, which needs the PLAINTEXT. Re-uploading a sealed copy someone else produced puts the
        // same recipient list back and then answers "it's back": true, and useless. Stay quiet so
        // the ask reaches a device that can actually repair it. (Apple/Android parity.)
        if self.media.load_any_circle(&self.social, &reference).is_none() {
            log::info!(
                "media-wanted {} from {} — cannot open our own copy; cannot re-seal, not answering",
                short(&reference), short(&from)
            );
            return;
        }
        // A frame 31 costs the RECIPIENT a full blob upload, so serving one per inbound frame with no
        // bound is a bandwidth amplifier any circle member could aim at us. Inside the cooldown we
        // answer from what we already did: the blob really is on the relay, which is all 32 claims,
        // so re-sending it is both cheaper and honest. An in-flight guard collapses concurrent asks
        // for the same ref into one upload.
        const RESERVE_COOLDOWN_MS: u64 = 10 * 60 * 1000;
        let now = now_ms();
        // The cache may only answer for a ref we have actually RE-SEALED this session. A timer alone
        // swallows the very first repair: a peer that could not open a blob asks, we served that ref
        // minutes ago for an unrelated reason, and we reply "it's back" without re-sealing. Nothing
        // changed, they re-fetch identical bytes and fail identically — so whether a photo is ever
        // repaired depends on where its ask lands in the window, which reads as "some media loads,
        // some doesn't, at random". Observed on a real pair of devices.
        let resealed_before = {
            let st = self.dyn_state.lock();
            st.media_resealed_session.contains(&reference)
        };
        let served_recently = resealed_before && {
            let st = self.dyn_state.lock();
            st.media_served_at.get(&reference).is_some_and(|at| now.saturating_sub(*at) < RESERVE_COOLDOWN_MS)
        };
        if served_recently {
            let body = self.media_frame_body(&reference, &circle_id, &post_id);
            self.send_call_frame(wire::MEDIA_AVAILABLE, &body, &from);
            log::info!("media-wanted {}: served recently — re-answering without re-upload", short(&reference));
            return;
        }
        {
            let mut st = self.dyn_state.lock();
            if !st.media_serving.insert(reference.clone()) {
                log::info!("media-wanted {}: re-upload already in flight — dropping duplicate ask", short(&reference));
                return;
            }
        }
        log::info!("media-wanted {} from {} — re-uploading to a shared relay", short(&reference), short(&from));
        // force: true — the "already has it" probe consults a ledger and the relay's own answer, and a
        // relay that has SWEPT the blob is exactly the case where both can say "held" and skip the
        // upload the asker is waiting for.
        let ok = self.upload_media_inner_reseal(&circle_id, &reference, true, true).await;
        if ok {
            let mut st = self.dyn_state.lock();
            st.media_resealed_session.insert(reference.clone());
        }
        {
            let mut st = self.dyn_state.lock();
            st.media_serving.remove(&reference);
            if ok {
                st.media_served_at.insert(reference.clone(), now);
                if st.media_served_at.len() > 500 {
                    st.media_served_at.clear();
                }
            }
        }
        if !ok {
            log::info!("media-wanted {}: re-upload failed — they'll re-ask", short(&reference));
            return;
        }
        let body = self.media_frame_body(&reference, &circle_id, &post_id);
        self.send_call_frame(wire::MEDIA_AVAILABLE, &body, &from);
        log::info!("media-wanted {}: back on a relay, told {}", short(&reference), short(&from));
    }

    /// Requester side: media we asked about is back. Notify with a deep link straight to the post,
    /// and re-fetch immediately, while the blob is known to be present.
    fn handle_media_available(self: &Arc<Self>, sealed: &[u8]) {
        let Some((from, body)) = self.open_sealed_frame(wire::MEDIA_AVAILABLE, sealed) else { return };
        let Some((reference, circle_id, post_id)) = wire::parse_media_frame(&body) else { return };
        if !self.is_contact(&from) {
            return;
        }
        // "It's on a relay, fetch it there" is no use to a device that knows no relay for this circle:
        // re-ask the author right away (so they reach "hints exhausted" and stream it) and nudge them
        // to re-announce their relay. Android `onUnusableRelayHint` parity.
        self.on_unusable_relay_hint(&circle_id, &reference, &from);
        // Something we asked for → the full "it's back" flow below. Anything else is the author's
        // push-ahead announce (their fresh post's media just landed on a relay): prefetch it
        // quietly — bounded, deduped, data-saver aware — with NO notification; the post's own
        // banner is the news, this is just its media arriving on time.
        {
            let mut p = self.prefs.lock();
            match p.media_wanted.iter().position(|r| *r == reference) {
                Some(i) => {
                    p.media_wanted.remove(i);
                    let _ = p.save(&self.paths);
                }
                None => {
                    drop(p);
                    self.prefetch_announced_media(&reference, &circle_id);
                    return;
                }
            }
        }
        self.clear_evicted(&reference);
        // The author re-sealed and re-uploaded it: the session-unopenable mark described the OLD
        // stored copy, and kept the missing-media sweep off the new one (Android parity).
        self.dyn_state.lock().media_unopenable.remove(&reference);
        self.media_download(reference.clone()); // pull it now, while we know it's there
        // Silent unless the user personally asked. The sweep asks on its own for media nobody has
        // heard of; the fetch above still runs, which is the part that matters — the picture
        // appears either way.
        let person_asked = {
            let mut p = self.prefs.lock();
            match p.media_wanted_manual.iter().position(|r| *r == reference) {
                Some(i) => { p.media_wanted_manual.remove(i); let _ = p.save(&self.paths); true }
                None => false,
            }
        };
        if !person_asked {
            log::info!("media-wanted {}: author says it's back — fetching (automatic, no notification)",
                       short(&reference));
            self.emit_changed();
            return;
        }
        let who = self.display_name(&from[..from.len().min(8)]);
        // The on-device link form: it never leaves this machine, so routing it through the web
        // landing page would be a pointless round trip.
        let link = (!post_id.is_empty()).then(|| format!("haven://p/{circle_id}/{post_id}"));
        self.notify_with_link(
            "Media is available again",
            &format!("{who} put back the media you asked for."),
            link.as_deref(),
        );
        log::info!("media-wanted {}: author says it's back — fetching", short(&reference));
        self.emit_changed();
    }

    /// Does this device know ANY relay (or an S3 bucket) it could fetch `circle_id`'s media from?
    /// False for a freshly (re)installed device that has not yet learned one (frame 19).
    fn media_circle_has_relay(&self, circle_id: &str) -> bool {
        !self.media_dests(circle_id).is_empty() || self.prefs.lock().s3.is_some()
    }

    /// Whether a media ref's circle is relay-less here — drives the "Finding a relay…" placeholder
    /// (nothing was asked, so nothing is "missing"). See `relayparking`.
    pub fn media_finding_relay(&self, circle_id: &str) -> bool {
        let asked = self.media_dests(circle_id).len() + usize::from(self.prefs.lock().s3.is_some());
        !crate::relayparking::relays_answered_empty(asked)
    }

    /// Ask `author` to re-announce their circle relay (a Hello makes them re-send frame 19) — at most
    /// once per [`crate::relayparking::INTRO_NUDGE_EVERY_MS`] per (author, circle), and only while this
    /// device knows no relay for the circle.
    fn nudge_author_to_announce_relay(self: &Arc<Self>, circle_id: &str, author: &str) {
        if author.len() != 64 || self.media_circle_has_relay(circle_id) {
            return;
        }
        let now = now_ms();
        let key = format!("{author}|{circle_id}");
        {
            let mut st = self.dyn_state.lock();
            let last = st.intro_nudged_at.get(&key).copied();
            if !crate::relayparking::intro_nudge_due(false, last, now) {
                return;
            }
            st.intro_nudged_at.insert(key, now);
            if st.intro_nudged_at.len() > 500 {
                st.intro_nudged_at.clear();
            }
        }
        log::info!("no relay known for {} — asking {} to re-announce theirs", short(circle_id), short(author));
        self.send_hello(circle_id, author);
    }

    /// A friend hinted "it's on a relay" for a ref of a circle we know NO relay for: the hint cannot be
    /// acted on. Re-ask the author at once (spaced and capped at the author's hint budget) so they
    /// stream the bytes instead of waiting out the 5-minute direct-ask cooldown per hint, and nudge them
    /// to re-announce the circle relay. Android `onUnusableRelayHint` parity.
    fn on_unusable_relay_hint(self: &Arc<Self>, circle_id: &str, reference: &str, author: &str) {
        if self.media_circle_has_relay(circle_id) || self.media.has(reference) {
            return;
        }
        let now = now_ms();
        let reask = {
            let mut st = self.dyn_state.lock();
            let (n, last) = st.hint_reasks.get(reference).copied().unwrap_or((0, 0));
            if crate::relayparking::re_ask_after_unusable_hint(false, n, (n > 0).then_some(last), now) {
                st.hint_reasks.insert(reference.to_string(), (n + 1, now));
                if st.hint_reasks.len() > 5000 {
                    st.hint_reasks.clear();
                }
                true
            } else {
                false
            }
        };
        if reask {
            log::info!("hint for {} but no relay known for {} — re-asking {} so they stream it",
                       short(reference), short(circle_id), short(author));
            let my_hex = self.node_id_hex();
            let mut payload = my_hex.clone().into_bytes();
            payload.extend_from_slice(reference.as_bytes());
            self.ask_for_media(reference, &my_hex, payload, vec![author.to_string()]);
        }
        self.nudge_author_to_announce_relay(circle_id, author);
    }

    /// Act on an UNSOLICITED frame-32 announce (author push-ahead): fetch the just-landed blob so
    /// it's here before the user opens the post. Bounded: per-ref 60s throttle, skip held/evicted/
    /// synthetic refs, and under super data saver only small kinds prefetch (videos stay
    /// tap-to-play). Mirrors the iOS `handleMediaAvailable` push-ahead branch.
    fn prefetch_announced_media(self: &Arc<Self>, reference: &str, circle_id: &str) {
        if LocalMedia::is_synthetic(reference)
            || self.media.has(reference)
            || self.evicted_contains(reference)
        {
            return;
        }
        // Ask the SHARED policy table, not a local bool — this is the same ruling the iPhone and
        // Android clients get for the same link (docs/SATELLITE-DESIGN.md §5). A speculative
        // prefetch is exactly the traffic low-data mode exists to stop, so anything short of a
        // plain `Allow` means don't.
        let level = match self.low_data_level().as_str() {
            "ultra" => haven_p2p::transport::LinkConstraint::Ultra,
            "low" => haven_p2p::transport::LinkConstraint::Low,
            _ => haven_p2p::transport::LinkConstraint::Normal,
        };
        let small = reference.starts_with("img_")
            || reference.starts_with("i:")
            || reference.starts_with("aud_")
            || reference.starts_with("a:")
            || reference.starts_with("file_");
        let kind = if small {
            haven_p2p::transport::Traffic::Thumbnail
        } else {
            haven_p2p::transport::Traffic::Media
        };
        if haven_p2p::transport::allowance(level, kind) != haven_p2p::transport::Allowance::Allow {
            return;
        }
        {
            let mut st = self.dyn_state.lock();
            let now = now_ms();
            if st.announced_media_at.get(reference).is_some_and(|&at| now.saturating_sub(at) < 60_000) {
                return;
            }
            st.announced_media_at.insert(reference.to_string(), now);
            if st.announced_media_at.len() > 1000 {
                st.announced_media_at.clear();
            }
        }
        let me = self.clone();
        let reference = reference.to_string();
        let circle_id = circle_id.to_string();
        crate::rt::spawn(async move {
            if me.fetch_media_healing(&circle_id, &reference).await {
                me.emit_changed();
                log::info!(
                    "media push-ahead {}: prefetched on announce",
                    &reference.chars().take(10).collect::<String>()
                );
            }
        });
    }

    /// A contact's FULL node id from the short (8-hex) author id a feed item carries — the short id
    /// is all a post has, but anything addressed to a person needs the full hex. Mirrors iOS
    /// `ContactsStore.idHex(forNodePrefix:)`.
    fn id_hex_for(&self, author_short: &str) -> Option<String> {
        if author_short.is_empty() {
            return None;
        }
        self.prefs
            .lock()
            .contacts
            .iter()
            .find(|c| c.id_hex.starts_with(author_short))
            .map(|c| c.id_hex.clone())
    }

    /// Open + verify a sealed+signed frame, returning `(declared sender hex, plaintext body)`.
    ///
    /// The ONE verification implementation for every sealed frame type — call signaling and the
    /// media frames 31/32 alike — so a guard tightened here is tightened for all of them. Drops any
    /// frame we can't decrypt, whose signature doesn't verify for this recipient AND frame type (a
    /// relay-forged, relay-rewritten, or replayed-as-another-type frame all fail), or whose PROVEN
    /// sender doesn't match the self-declared `from` the parsers key on.
    fn open_sealed_frame(&self, t: u8, sealed: &[u8]) -> Option<(String, Vec<u8>)> {
        let opened = self.social.open_call_frame(t, sealed.to_vec())?;
        let verified = opened.sender_hex.to_lowercase();
        let body = opened.data;
        if verified.len() != 64 || body.len() < 64 {
            return None;
        }
        let declared = String::from_utf8_lossy(&body[..64]).to_lowercase();
        if declared != verified {
            // D9: a SEEDLESS sender signs with its DEVICE key, so the proven signer is the device id
            // while the body's `from` is the account id. Accept when the verified device resolves
            // (via the verified roster) to the declared account — otherwise it's a forgery.
            match self.social.account_for_device(verified) {
                Some(acct) if acct.eq_ignore_ascii_case(&declared) => {}
                _ => return None, // proven sender must equal, or speak for, the self-declared `from`
            }
        }
        // Block by ACCOUNT id (`declared`), which for a device-signed frame is the account behind the
        // device, not the transient device hex.
        if self.prefs.lock().blocked.contains(&declared) {
            return None;
        }
        Some((declared, body))
    }

    /// The account a transport id belongs to (itself when no roster names it).
    fn account_of_sender(&self, dev: &str) -> String {
        self.social.account_for_device(dev.to_string()).unwrap_or_else(|| dev.to_lowercase()).to_lowercase()
    }

    /// The authenticated transport id is this device's own account, one of its devices, or a contact.
    fn sender_is_known(&self, dev: &str) -> bool {
        let acct = self.account_of_sender(dev);
        acct == self.social.my_node_hex().to_lowercase() || dev.eq_ignore_ascii_case(&self.social.my_device_node_hex()) || self.is_contact(&acct)
    }

    fn is_my_relay(&self, dev: &str) -> bool {
        self.prefs.lock().relays.values().flatten().any(|r| r.eq_ignore_ascii_case(dev))
    }

    /// The 64-hex requester a frame names is the account (or device) of the connection it arrived on,
    /// and is somebody this device knows.
    fn sender_is_requester(&self, sender: Option<&str>, requester_bytes: &[u8]) -> bool {
        let Some(dev) = sender else { return false };
        let Ok(req) = std::str::from_utf8(requester_bytes) else { return false };
        let req = req.to_lowercase();
        let acct = self.account_of_sender(dev);
        (req == acct || req == dev.to_lowercase()) && self.sender_is_known(dev)
    }

    /// Whether `hex` is a known contact — gates unsealed call control frames.
    fn is_contact(&self, hex: &str) -> bool {
        self.prefs.lock().contacts.iter().any(|c| c.id_hex == hex)
    }

    /// Send a call-signaling frame direct AND live-forwarded through the circle relays (frame 9 —
    /// the relay host unwraps and sends the inner frame onward over its own connections). Cross-NAT
    /// fallback: a callee whose direct dial back to the caller fails still lands the ACCEPT within
    /// the ring window. (The invite push rings the callee, but the answer path was direct-only.)
    fn send_call_frame(self: &Arc<Self>, t: u8, frame_body: &[u8], to_hex: &str) {
        // Seal + sign the frame to the recipient before it leaves the device (audit R1): the body is
        // encrypted (a relay on the frame-9 path can't read candidate IPs or rewrite the DTLS-SRTP
        // fingerprint) and signed (the recipient proves the sender). No plaintext fallback — if
        // sealing fails we send NOTHING, so a relay can't force a downgrade to the spoofable form.
        // `seal_media` can only seal to a recipient it can RESOLVE to a bundle: our own account, a
        // circle member, or a known device bundle. If none match this drops the frame silently —
        // nothing transmitted, nothing recorded. For an ACCEPT that is indistinguishable from the
        // network eating it: the callee has already flipped itself in-call, so it looks connected while
        // the caller waits out the full invite timer. Say so.
        //
        // ONE SEAL PER DEVICE. A frame sealed to the callee's ACCOUNT key opens only on a device
        // that holds that key — a linked device that never received the seed (every browser, and
        // any phone or tablet linked the seedless way) got the frame and could not open it, so it
        // never rang. Each device the account's signed roster names gets its own copy, sealed to
        // that device's key and addressed to its id (the receiver accepts a frame addressed to
        // either of its ids). An account with no known devices keeps the single account-sealed
        // frame, as does any device whose key is not known yet.
        let account_sealed = self.social.seal_call_frame(to_hex.to_string(), t, frame_body.to_vec()).ok().filter(|s| !s.is_empty());
        let mut dests = self.social.device_node_ids_for(to_hex.to_string());
        for h in self.device_hints_for(to_hex) {
            if !dests.iter().any(|d| d.eq_ignore_ascii_case(&h)) {
                dests.push(h);
            }
        }
        if dests.is_empty() {
            dests.push(to_hex.to_string());
        }
        // A call is the user saying "this person, now": a peer sitting in a dial backoff from earlier
        // failures must be tried immediately (iOS/Android `CallDialPolicy` parity).
        if crate::relayintro::call_setup_forgives_dial(t) {
            self.forgive_dials(to_hex, None);
        }
        let mut sent = 0usize;
        for dest in &dests {
            let sealed = if dest.eq_ignore_ascii_case(to_hex) {
                account_sealed.clone()
            } else {
                self.social
                    .seal_call_frame(dest.clone(), t, frame_body.to_vec())
                    .ok()
                    .filter(|s| !s.is_empty())
                    .or_else(|| account_sealed.clone())
            };
            let Some(sealed) = sealed else { continue };
            self.send_frame(t, &sealed, dest);
            let framed = wire::frame(t, &sealed);
            self.originate_relay_internet(std::slice::from_ref(dest), &framed);
            // …and on the relay's live lane, where the recipient's in-call poll picks it up.
            if crate::relayintro::uses_call_mailbox(t) {
                self.upload_live_call_frame(dest.clone(), framed);
            }
            sent += 1;
        }
        if sent == 0 {
            log::info!(
                "call frame type={t} NOT SENT to {} — seal failed (recipient unresolvable: {} known device id(s))",
                &to_hex.chars().take(8).collect::<String>(),
                self.social.device_node_ids_for(to_hex.to_string()).len(),
            );
        }
    }

    /// Where a call frame for `dest` waits on a relay: `haven/mailbox/<circle>/__live__/<dest>/<sha256
    /// of the frame>`. The recipient lists that prefix every couple of seconds while it is in a
    /// call. Content-addressed, so a re-sent frame is one slot. iOS `liveCallKey` / Android parity.
    pub(crate) fn live_call_key(circle_id: &str, dest_hex: &str, frame: &[u8]) -> String {
        let mut h = Sha256::new();
        h.update(frame);
        let digest: String = h.finalize().iter().map(|b| format!("{b:02x}")).collect();
        format!("haven/mailbox/{circle_id}/__live__/{}/{digest}", dest_hex.to_lowercase())
    }

    /// The circles a call frame is left under: the default circle and every direct-message
    /// circle — exactly the ones a device lists while it is in a call.
    pub(crate) fn live_call_circles(&self) -> Vec<String> {
        let mut out = vec![DEFAULT_CIRCLE.to_string()];
        for c in self.social.circles() {
            if c.id.starts_with("dm:") && !out.contains(&c.id) {
                out.push(c.id);
            }
        }
        out
    }

    /// Leave a sealed call frame on the relay's live lane for `dest`, as well as sending it.
    ///
    /// The apps have always done both. This engine only SENT — directly and through the relay's
    /// live forward — and both need the recipient to be listening on its messaging node at that
    /// moment. A phone in a call is not, reliably: it sheds that work to stay cool, and reads the
    /// live lane instead. So a call placed from the desktop app or a browser rang and connected
    /// (the opening frames got through), and then nothing sent after that arrived: the camera
    /// coming on, a shared screen starting, hanging up.
    fn upload_live_call_frame(self: &Arc<Self>, dest: String, frame: Vec<u8>) {
        if frame.is_empty() || dest.len() != 64 {
            return;
        }
        let me = self.clone();
        crate::rt::spawn(async move {
            let hosted = me.relay_host.lock().as_ref().map(|h| h.node_id_hex());
            for circle_id in me.live_call_circles() {
                let key = Self::live_call_key(&circle_id, &dest, &frame);
                for node_hex in me.relays_for(&circle_id) {
                    if node_hex.starts_with("s3:") {
                        continue;
                    }
                    // Our OWN hosted relay: straight into the local mailbox (no iroh self-dial).
                    if hosted.as_deref() == Some(node_hex.as_str()) {
                        let ok = me.relay_host.lock().as_ref().is_some_and(|h| h.local_put(key.clone(), frame.clone()));
                        if ok {
                            break;
                        }
                        continue;
                    }
                    let Some((bases, token)) = me.relay_http_reachable(&node_hex) else { continue };
                    let mut landed = false;
                    for base in bases.iter().filter(|b| !me.http_url_bad(b)) {
                        match me.http_put(base, &token, &key, frame.clone()).await {
                            Ok(()) => {
                                me.mark_relay_ok(&node_hex);
                                landed = true;
                                break;
                            }
                            Err(RelayErr::Forbidden) => {
                                me.note_refused(&node_hex, "live-call put");
                                break;
                            }
                            Err(RelayErr::Unreachable) => me.mark_http_url_bad(base),
                        }
                    }
                    if landed {
                        break; // one relay per circle is enough: the recipient lists them all
                    }
                }
            }
        });
    }

    /// Originate a frame-9 live forward of `inner` to `dests` via up to 3 adopted internet relays.
    /// Wire format parity with iOS emitRelay: [16B msgId][1B ttl][1B destCount][32B×dest][inner].
    fn originate_relay_internet(self: &Arc<Self>, dests: &[String], inner: &[u8]) {
        let dest_bytes: Vec<Vec<u8>> = dests.iter().filter_map(|h| hex_to_bytes32(h)).collect();
        if dest_bytes.is_empty() {
            return;
        }
        let mut msg_id = [0u8; 16];
        {
            use rand::TryRng;
            rand::rngs::SysRng.try_fill_bytes(&mut msg_id).expect("OS CSPRNG unavailable");
        }
        self.seen_relay.lock().insert(bytes_to_hex(&msg_id)); // don't reprocess our own
        let mut p = Vec::with_capacity(18 + dest_bytes.len() * 32 + inner.len());
        p.extend_from_slice(&msg_id);
        p.push(3); // ttl
        p.push(dest_bytes.len().min(255) as u8);
        for d in dest_bytes.iter().take(255) {
            p.extend_from_slice(d);
        }
        p.extend_from_slice(inner);
        let my_acct = self.social.my_node_hex().to_lowercase();
        let my_dev = self.social.my_device_node_hex().to_lowercase();
        let relays: Vec<String> = self.prefs.lock().relays.values().flatten().cloned().collect();
        let mut used = std::collections::HashSet::new();
        let mut sent = 0;
        for r in relays {
            let h = r.to_lowercase();
            if h.starts_with("s3:") || h == my_acct || h == my_dev || !used.insert(h) {
                continue;
            }
            self.send_frame(wire::RELAY, &p, &r);
            sent += 1;
            if sent >= 3 {
                break;
            }
        }
    }

    /// Whether `dest_hex` is somewhere this device may forward a frame-9 payload: a contact's account
    /// id, a device the contact's signed roster names, a dial hint recorded for a contact, or one of
    /// this device's relays.
    pub(crate) fn forward_target_trusted(&self, dest_hex: &str) -> bool {
        let dest = dest_hex.to_lowercase();
        if self.is_my_relay(&dest) {
            return true;
        }
        let contacts: Vec<String> = self.prefs.lock().contacts.iter().map(|c| c.id_hex.to_lowercase()).collect();
        if contacts.iter().any(|c| *c == dest) {
            return true;
        }
        if let Some(acct) = self.social.account_for_device(dest.clone()) {
            if contacts.iter().any(|c| c.eq_ignore_ascii_case(&acct)) {
                return true;
            }
        }
        let p = self.prefs.lock();
        contacts.iter().any(|c| p.device_hints.get(c).is_some_and(|h| h.iter().any(|d| d.eq_ignore_ascii_case(&dest))))
    }

    /// Frame-9 mesh relay: process the inner frame if we're a destination, and forward it onward to
    /// the other destinations over our own connections (we may be the relay host the sender hopped
    /// through). Dedup by msgId (loop protection, parity with iOS handleRelay).
    fn handle_relay(self: &Arc<Self>, body: &[u8]) {
        if body.len() < 18 {
            return;
        }
        {
            let mut seen = self.seen_relay.lock();
            if !seen.insert(bytes_to_hex(&body[..16])) {
                return;
            }
            if seen.len() > 2000 {
                seen.clear();
            }
        }
        let ttl = body[16];
        let dest_count = body[17] as usize;
        // Call signaling is small and goes to a handful of devices: bound what one frame can fan out
        // to and how big a payload this device will pass on.
        if dest_count > 16 || body.len() > 256 * 1024 {
            return;
        }
        let mut off = 18;
        if body.len() < off + dest_count * 32 {
            return;
        }
        let mut dests = Vec::with_capacity(dest_count);
        for _ in 0..dest_count {
            dests.push(bytes_to_hex(&body[off..off + 32]));
            off += 32;
        }
        let inner = &body[off..];
        if inner.is_empty() {
            return;
        }
        let me_acct = self.social.my_node_hex().to_lowercase();
        let me_dev = self.social.my_device_node_hex().to_lowercase();
        let for_me = dests.iter().any(|d| {
            let l = d.to_lowercase();
            l == me_acct || l == me_dev
        });
        if for_me {
            self.dispatch(inner.to_vec());
        }
        if ttl == 0 {
            return;
        }
        let node = self.node.lock().clone();
        let Some(node) = node else { return };
        for dest in dests {
            let l = dest.to_lowercase();
            if l == me_acct || l == me_dev {
                continue;
            }
            // Pass a frame on only toward addresses this device already trusts: a contact, one of a
            // contact's devices, or one of this device's relays. An instruction naming anyone else is
            // not carried out, so a forwarded frame cannot make this device dial third parties.
            if !self.forward_target_trusted(&l) {
                continue;
            }
            let node = node.clone();
            let inner = inner.to_vec();
            crate::rt::spawn(async move {
                let _ = node.send_to_node(dest, inner).await;
            });
        }
    }

    /// Ring `to`, then keep re-sending the invite every 2.5s (~30s) until someone accepts or the
    /// call is hung up — one lost invite must not mean the callee never rings. Each copy carries a
    /// fresh send time; receivers dedupe by session and re-send their ACCEPT on a repeat.
    pub fn call_group_invite(self: &Arc<Self>, session_id: String, group_name: String, roster: Vec<String>, to: Vec<String>) {
        let me = self.node_id_hex();
        let roster_csv = roster.join(",");
        let frame = callwire::group_invite(&me, &session_id, &group_name, &roster_csv, now_ms() / 1000);
        for t in &to {
            self.send_call_frame(wire::GROUP_INVITE, &frame, t);
        }
        if session_id.is_empty() || to.is_empty() {
            return;
        }
        self.dialing.lock().begin(&session_id);
        let this = self.clone();
        crate::rt::spawn(async move {
            for _ in 0..callwire::INVITE_RETRANSMIT_MAX {
                crate::rt::sleep(std::time::Duration::from_millis(callwire::INVITE_RETRANSMIT_MS)).await;
                if !this.dialing.lock().is_dialing(&session_id) {
                    return;
                }
                let frame = callwire::group_invite(&me, &session_id, &group_name, &roster_csv, now_ms() / 1000);
                for t in &to {
                    this.send_call_frame(wire::GROUP_INVITE, &frame, t);
                }
            }
            this.dialing.lock().settle(&session_id);
        });
    }

    pub fn call_accept(self: &Arc<Self>, session_id: String, to: Vec<String>) {
        let frame = callwire::accept(&self.node_id_hex(), &session_id);
        for t in to {
            self.send_call_frame(wire::CALL_ACCEPT, &frame, &t);
        }
    }

    /// Tell my OTHER devices this ringing call was handled here (answered or declined), so they stop
    /// ringing and never join.
    ///
    /// Every device of mine rings — that part is right. Nothing told the losers to stand down, so the
    /// one I didn't answer on kept its session live, completed signalling when the offer arrived, and
    /// joined the mesh: "I answered on my phone and my PC took the audio", then the reverse when I
    /// touched the PC. Two devices in one call also explains one of them sounding choppy — they were
    /// competing, not degraded.
    ///
    /// Sealed PER DEVICE rather than to my account, so a seedless device (which holds no account key)
    /// can open it too. Mirrors iOS `CallManager.notifyOwnDevicesHandled`.
    pub fn call_handled_elsewhere(self: &Arc<Self>, session_id: String) {
        if session_id.is_empty() {
            return;
        }
        let others = self.my_other_device_hexes();
        if others.is_empty() {
            return; // no roster yet = no way to address them; that is the honest answer
        }
        log::info!(
            "call {} handled here — standing down {} other device(s) of mine",
            &session_id.chars().take(8).collect::<String>(),
            others.len()
        );
        let frame = callwire::handled_elsewhere(&self.social.my_node_hex(), &session_id);
        for dev in others {
            self.send_call_frame(wire::CALL_HANDLED, &frame, &dev);
        }
    }

    /// Push a frame straight to my own other devices while they're online. Best-effort BY CONTRACT:
    /// a sibling that's asleep is the EXPECTED case, not an error — every caller's durable mailbox
    /// path runs regardless of what happens here. iOS `liveDeliverToMyDevices` parity.
    fn live_deliver_to_my_devices(self: &Arc<Self>, t: u8, payload: &[u8]) {
        for dev in self.my_other_device_hexes() {
            self.send_frame(t, payload, &dev);
        }
    }

    /// Batched [`live_deliver_to_my_devices`] — ONE task for MANY frames rather than one per frame.
    /// The catch-up sweep hands over dozens of envelopes at once, and `send_frame` spawns a task per
    /// call: spawning one each would be a needless pile of concurrent dials at the same few devices,
    /// which is exactly the shape that drives iroh path-discovery churn. Sends sequentially inside a
    /// single task instead.
    fn live_deliver_many_to_my_devices(self: &Arc<Self>, t: u8, payloads: Vec<Vec<u8>>) {
        let targets = self.my_other_device_hexes();
        if targets.is_empty() || payloads.is_empty() {
            return;
        }
        let node = self.node.lock().clone();
        let Some(node) = node else { return };
        let frames: Vec<Vec<u8>> = payloads.iter().map(|p| wire::frame(t, p)).collect();
        crate::rt::spawn(async move {
            for dev in targets {
                for f in &frames {
                    let _ = node.send_to_node(dev.clone(), f.clone()).await;
                }
            }
        });
    }

    /// My OWN other devices' node ids (excluding this one and my account id, which under per-device
    /// transport seeds resolves to no endpoint). Invite/device hints for MY account are included
    /// too: until self-sync merges the signed own-roster, a freshly-linked sibling is otherwise
    /// invisible to fan-out and never gets contact events that only this device received.
    fn my_other_device_hexes(&self) -> Vec<String> {
        let account = self.social.my_node_hex().to_lowercase();
        let mine = self.social.my_device_node_hex().to_lowercase();
        let mut out: Vec<String> = Vec::new();
        let mut seen = std::collections::HashSet::new();
        let mut add = |h: String| {
            let l = h.to_lowercase();
            if l.len() == 64 && l != mine && l != account && seen.insert(l.clone()) {
                out.push(l);
            }
        };
        for d in self.social.device_node_ids_for(account.clone()) {
            add(d);
        }
        for h in self.device_hints_for(&account) {
            add(h);
        }
        out
    }

    /// Frame 22 — tell the other participants my camera just went on or off. Without it, disabling
    /// the local video track leaves every peer staring at a frozen last frame instead of my avatar.
    /// Bounded by the call roster the caller passes; this is a user action, not a tick.
    pub fn call_camera_state(self: &Arc<Self>, session_id: String, on: bool, to: Vec<String>) {
        // Stamped, and strictly later than the last one sent: two toggles in one millisecond must
        // still be told apart by whoever receives them out of order.
        let stamp = {
            let mut st = self.dyn_state.lock();
            st.camera_stamp_sent = now_ms().max(st.camera_stamp_sent + 1);
            st.camera_stamp_sent
        };
        let frame = callwire::camera_state_stamped(&self.node_id_hex(), &session_id, on, stamp);
        for t in to {
            self.send_call_frame(wire::CALL_CAMERA, &frame, &t);
        }
    }

    /// Is this camera-state frame the newest heard from `from`? A frame older than one already
    /// applied is a late copy from the slower lane and is dropped; one with no stamp (an older
    /// sender) is applied as it arrives.
    fn camera_state_is_current(&self, from: &str, body: &[u8]) -> bool {
        let Some(stamp) = callwire::camera_state_stamp(body) else { return true };
        // Per call: the stamp is the sender's clock, and a clock put back between two calls must
        // not leave every later state looking stale.
        let n = u16::from_le_bytes([body[64], body[65]]) as usize;
        let session = String::from_utf8_lossy(&body[66..66 + n]).into_owned();
        let mut st = self.dyn_state.lock();
        if st.camera_stamp_seen.len() > 256 {
            st.camera_stamp_seen.clear();
        }
        let last = st.camera_stamp_seen.entry(format!("{}|{session}", from.to_lowercase())).or_insert(0);
        if stamp < *last {
            return false;
        }
        *last = stamp;
        true
    }

    /// QA-visible call state, pushed from the webview.
    ///
    /// Desktop's call UI lives entirely in JS, so the Rust-built qa-dump could not report whether
    /// this leg was ringing or in a call — and the e2e call step only ever asserted on ios and stub.
    /// That blind spot let an established call ended on iOS strand THIS leg in a dead call while the
    /// suite reported green; only someone looking at the screen could tell. Two bools close it.
    pub fn set_qa_call_state(self: &Arc<Self>, ringing: bool, in_call: bool, session: String, trail: String) {
        // Every push is LOGGED. The dump can only show the latest state; the stuck-call bug produced
        // a state no code path pushes at all, so the sequence itself is the evidence that matters.
        log::info!("qa-call push ringing={ringing} in_call={in_call} session={} trail=[{trail}]",
                   if session.is_empty() { "-" } else { &session[..session.len().min(12)] });
        // bit2 = KNOWN. Set on the first push and never cleared.
        self.qa_call.store(
            0b100 | (ringing as u8) | ((in_call as u8) << 1),
            std::sync::atomic::Ordering::Relaxed,
        );
        *self.qa_call_session.lock() = session;
        *self.qa_call_trail.lock() = trail;
    }

    pub fn qa_call_session(&self) -> String { self.qa_call_session.lock().clone() }
    pub fn qa_call_trail(&self) -> String { self.qa_call_trail.lock().clone() }
    pub fn qa_last_call_event(&self) -> String { self.qa_last_call_event.lock().clone() }

    /// `None` until the webview has pushed at least once.
    ///
    /// This must NOT default to "not in a call". It did, and that made a leg which never reported at
    /// all — stale bundle, failed invoke, anything — indistinguishable from one that had cleanly hung
    /// up. The e2e assertion passed on desktop at the same moment desktop was visibly sitting in a
    /// live call. A default that reads as healthy turns "not measuring" into "working".
    /// What the engine is HOLDING BACK — parked (received-but-unopenable) envelopes per circle plus
    /// the rosters we know. A short feed alone cannot distinguish "never arrived" from "arrived and
    /// could not be opened", and those have opposite fixes.
    pub fn diag_delivery_json(&self) -> String {
        self.social.diag_delivery_json()
    }

    pub fn debug_tree_chain_json(&self) -> String {
        self.social.debug_tree_chain_json()
    }

    pub fn qa_call_state(&self) -> Option<(bool, bool)> {
        let v = self.qa_call.load(std::sync::atomic::Ordering::Relaxed);
        if v & 0b100 == 0 { return None; }
        Some((v & 1 != 0, v & 2 != 0))
    }

    pub fn call_hangup(self: &Arc<Self>, to: Vec<String>, session_id: String) {
        self.dialing.lock().settle(&session_id);
        let frame = callwire::hangup(&self.node_id_hex(), &session_id);
        for t in to {
            self.send_call_frame(wire::CALL_HANGUP, &frame, &t);
        }
    }

    /// The join object a relay's hairpin endpoint requires: `ts` (unix seconds) and `sig` (lowercase hex
    /// Ed25519 by this node's key over the join transcript). `None` when an id is malformed, the account
    /// seed is not on this device (a seedless device cannot sign), or the signing identity is not `me`.
    #[cfg(not(target_arch = "wasm32"))]
    pub fn hairpin_join(&self, session: &str, remote: &str, ts: u64) -> Option<serde_json::Value> {
        let seed = self.seed?;
        let acct = Account::from_seed(seed.to_vec()).ok()?;
        let peer = acct.node_id_hex().to_lowercase();
        let far = remote.to_lowercase();
        let is_hex = |s: &str| s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
        if session.is_empty() || !is_hex(&peer) || !is_hex(&far) {
            return None;
        }
        let sig = acct.sign_hairpin_join(session.to_string(), far.clone(), ts);
        Some(serde_json::json!({ "v": 1, "session": session, "peer": peer, "remote": far, "ts": ts, "sig": sig }))
    }

    /// A browser never hosts or joins a relay hairpin (no relay process, no account seed).
    #[cfg(target_arch = "wasm32")]
    pub fn hairpin_join(&self, _session: &str, _remote: &str, _ts: u64) -> Option<serde_json::Value> {
        None
    }

    /// Relays offering TURN whose time-limited credentials have under 10 minutes left, are expired or are
    /// not the REST shape.
    #[cfg(not(target_arch = "wasm32"))]
    fn relays_needing_turn_refresh(&self) -> Vec<String> {
        let now = now_ms() / 1000;
        self.prefs
            .lock()
            .relay_entries
            .iter()
            .filter(|(_, e)| {
                e.active && !e.turn_urls.is_empty() && !haven_net::turn::credentials_usable(&e.turn_user, now, 600)
            })
            .map(|(h, _)| h.to_lowercase())
            .collect()
    }

    /// Before a call: re-read each such relay's own interface for fresh `turnUser` / `turnPass` (bounded;
    /// on failure the call goes ahead STUN-only) and push the result to the UI's ICE config.
    #[cfg(not(target_arch = "wasm32"))]
    pub async fn refresh_turn_credentials(self: &Arc<Self>) {
        let targets = self.relays_needing_turn_refresh();
        if targets.is_empty() {
            return;
        }
        let me = self.clone();
        let _ = crate::rt::timeout(std::time::Duration::from_secs(3), async move {
            for lower in targets {
                let Some(data) = me.fetch_relay_interface_doc(&lower).await else { continue };
                let Ok(v) = serde_json::from_slice::<serde_json::Value>(&data) else { continue };
                if v["node"].as_str().unwrap_or_default().trim().to_lowercase() != lower {
                    continue;
                }
                let user = v["turnUser"].as_str().unwrap_or_default().to_string();
                let pass = v["turnPass"].as_str().unwrap_or_default().to_string();
                let fresh = haven_net::turn::credential_expiry(&user).is_some_and(|e| e > now_ms() / 1000);
                if !fresh || pass.is_empty() {
                    continue;
                }
                let mut p = me.prefs.lock();
                let owner_added = p.relay_owner_added(&lower);
                let published: Vec<String> = crate::net::parse_turn_urls(&v["turn"])
                    .into_iter()
                    .filter(|u| haven_p2p::relayurl::interface_turn_ok(u, owner_added))
                    .collect();
                let urls = if published.is_empty() {
                    p.relay_entries.get(&lower).map(|e| e.turn_urls.clone()).unwrap_or_default()
                } else {
                    published
                };
                if urls.is_empty() {
                    continue;
                }
                p.set_relay_turn(&lower, urls, &user, &pass);
                let _ = p.save(&me.paths);
            }
        })
        .await;
        self.refresh_haven_fabric();
    }

    /// Browsers take TURN credentials from the page's own ICE config; nothing to refresh here.
    #[cfg(target_arch = "wasm32")]
    pub async fn refresh_turn_credentials(self: &Arc<Self>) {}

    pub fn call_signal(self: &Arc<Self>, kind: String, session_id: String, json: String, to: String) {
        let t = match kind.as_str() {
            "offer" => wire::SDP_OFFER,
            "answer" => wire::SDP_ANSWER,
            _ => wire::ICE,
        };
        let frame = callwire::signal(&self.node_id_hex(), &session_id, json.as_bytes());
        self.send_call_frame(t, &frame, &to);
    }

    // ---- persistence --------------------------------------------------------------------

    /// Write the engine state at most once every few seconds instead of once per call.
    ///
    /// Bulk authoring (`after_author_inner`) and every NETWORK-driven mutation — a live event, a
    /// hello, a roster announce, a self-sync apply — go through here. Each `persist()` is a full
    /// clone + serialisation of every circle's events under the ONE engine lock (and on a tokio
    /// worker, which blocks the runtime while it waits); run once per inbound frame, the desktop
    /// spent the multirelay e2e in `export_state` — 13 holds totalling 356 s, one of 180 s — with
    /// its self-sync loop and mailbox poll parked behind it for ten minutes, so it never read the
    /// post it was waiting for. Everything these paths ingest is re-fetchable from the mailbox (the
    /// poll path, whose seen-set makes a key permanent, still persists synchronously). The flag is
    /// the whole mechanism: a write is already scheduled, so this call is a no-op.
    fn persist_coalesced(self: &Arc<Self>) {
        if !claim_coalesced_write(&self.persist_pending) {
            return;
        }
        let me = self.clone();
        // A thread of its own natively: the write is a long blocking hold and must not sit on a
        // runtime worker.
        #[cfg(not(target_arch = "wasm32"))]
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_secs(3));
            me.persist_pending.store(false, std::sync::atomic::Ordering::SeqCst);
            me.persist();
        });
        // A browser has no threads to start (`std::thread::spawn` PANICS there, which killed the
        // frame handler that called this and left the flag claimed, so nothing network-driven was
        // ever written again). The page's own event loop runs the delayed write instead.
        #[cfg(target_arch = "wasm32")]
        crate::rt::spawn(async move {
            crate::rt::sleep(std::time::Duration::from_secs(3)).await;
            me.persist_pending.store(false, std::sync::atomic::Ordering::SeqCst);
            me.persist();
        });
    }

    /// Quit: a coalesced (network-driven) write still waiting out its 3 s delay lands now, so the
    /// last few seconds of ingested state survive a Cmd-Q. User actions never wait on it — they
    /// persist synchronously before anything is sent (`after_author_inner`).
    pub fn flush_pending_persist(&self) {
        if self.persist_pending.swap(false, std::sync::atomic::Ordering::SeqCst) {
            self.persist();
        }
    }

    /// Save-before-send for key material authored OUTSIDE a post (Apple/Android parity): building a
    /// bundle / head / backfill can rotate an epoch or author a key commit, a genesis, an
    /// Add/Remove/Update commit or a (re-)Welcome — minted with fresh randomness. Called after
    /// producing envelopes and BEFORE sending them, so a kill after the send can never relaunch on
    /// state that minted different ones (the fork the e2e `launch` kill exposed).
    fn durable_key_state(&self) {
        if self.social.key_state_unsaved() {
            self.persist();
        }
    }

    /// False when it did not reach the disk: whatever is only true once it is saved (a post counted as
    /// fetched) must then wait.
    fn persist(&self) -> bool {
        let _order = self.persist_order.lock();
        let r = store::write_state(&self.paths, &self.social.export_state());
        if let Err(e) = &r {
            log::error!("persist failed: {e}");
        }
        self.persist_failed.store(r.is_err(), std::sync::atomic::Ordering::SeqCst);
        r.is_ok()
    }

    // ---- demo/screenshot seeding (debug builds only — see demo.rs) ----------------------
    //
    // The seeder drives this engine offline, which the public API can't express: authoring needs a
    // backdated `created_at` and a friend's sync bundle needs a raw `receive`, while every public
    // wrapper (`post`, `set_profile`, …) also talks to the wire. These hand out the internals it
    // needs; they compile out of release entirely, along with their only caller.

    #[cfg(debug_assertions)]
    pub fn demo_social(&self) -> &Arc<HavenSocial> {
        &self.social
    }

    #[cfg(debug_assertions)]
    pub fn demo_persist(&self) {
        self.persist();
    }

    /// Mutate + save prefs directly, skipping the networked broadcast `set_profile` does.
    #[cfg(debug_assertions)]
    pub fn demo_with_prefs(&self, f: impl FnOnce(&mut Prefs)) {
        let mut p = self.prefs.lock();
        f(&mut p);
        if let Err(e) = p.save(&self.paths) {
            log::error!("demo prefs save failed: {e}");
        }
    }

    /// Report the node as started without one: demo mode never binds it, and the status dot reads
    /// `dyn_state`, so the UI would otherwise sit on "starting…" through every screenshot.
    #[cfg(debug_assertions)]
    pub fn demo_mark_started(&self) {
        self.dyn_state.lock().started = true;
        self.emit_changed();
    }

    // ---- multi-device self-sync (D16, Phase 3 — port of iOS SelfSync.swift) -------------

    /// §6 — resolve the account-state self-sync crypto parameters for THIS device this pass:
    /// `(accepted, seed_key, seal_epoch)`.
    /// * `accepted` — the rotated `(epoch → key)` map we currently honor (empty on the v0 path). A v1
    ///   blob at any other epoch (a revoked device's stale write) is refused.
    /// * `seed_key` — the v0 seed-derived key to accept legacy blobs during the transition window, or
    ///   `None` once fully retired (which refuses legacy blobs and completes the revocation cut).
    /// * `seal_epoch` — `Some((epoch, key))` to seal our own slot v1, or `None` for the v0 seal.
    ///
    /// Primary: derives the v0 key from the seed; loads the rotated state; drops the seed key once
    /// `account_leaf_retired()` (the fully-capable proxy). Seedless: uses its granted key — the
    /// v0-equivalent grant (epoch 0) opens legacy blobs, a rotated grant (epoch > 0) means it's in the
    /// fully-retired regime and only its epoch is honored.
    fn self_sync_crypto(
        &self,
    ) -> (
        std::collections::BTreeMap<u64, [u8; 32]>,
        Option<[u8; 32]>,
        Option<(u64, [u8; 32])>,
    ) {
        use std::collections::BTreeMap;
        match &self.seed {
            Some(seed) => {
                let v0 = haven_p2p::identity::Identity::from_seed(seed).self_sync_key();
                let rot = crate::selfsyncrot::SelfSyncRotation::load(&self.paths);
                match rot.key32() {
                    Some(key) if rot.rotated() => {
                        // Rotation only ever fires when fully device-capable, so this is normally true;
                        // keep the seed key during the brief transition window, then drop it.
                        let seed_key = if self.social.account_leaf_retired() { None } else { Some(v0) };
                        (rot.accepted(), seed_key, Some((rot.epoch, key)))
                    }
                    _ => (BTreeMap::new(), Some(v0), None),
                }
            }
            None => {
                let s = self.seedless.lock();
                let epoch = s.self_sync_epoch;
                match s.self_sync_key32() {
                    Some(key) if epoch > 0 => {
                        let mut accepted = BTreeMap::new();
                        accepted.insert(epoch, key);
                        (accepted, None, Some((epoch, key)))
                    }
                    Some(key) => (BTreeMap::new(), Some(key), None), // v0-equivalent grant
                    None => (BTreeMap::new(), None, None),           // not yet granted
                }
            }
        }
    }

    /// §6 (seedless survivor) — read the keygrant mailbox and adopt a NEWER rotated key/epoch the
    /// primary sealed to this device after a revocation. Verifies the account signature + that the
    /// grant was sealed to our device bundle; persists the higher epoch's key (guarded like a seed).
    async fn adopt_rotated_self_sync_grant(self: &Arc<Self>) {
        let device_seed = self.roster.lock().device_seed.clone();
        let account_bundle = self.account_bundle();
        let cur_epoch = self.seedless.lock().self_sync_epoch;
        let account_hex = wire::node_hex(&account_bundle);
        if account_hex.len() != 64 {
            return;
        }
        let transports = self.gather_self_sync_transports().await;
        if transports.is_empty() {
            return;
        }
        let prefix = format!("haven/{}", haven_p2p::selfsync::grant_slot_prefix(&account_hex));
        let mut best: Option<(u64, Vec<u8>)> = None;
        for t in &transports {
            for key in self.self_sync_list(t, &prefix).await {
                let Some(env) = self.self_sync_fetch(t, &key).await else { continue };
                if let Ok(grant) = haven_ffi::multidevice::open_self_sync_key_epoch_grant(
                    device_seed.clone(),
                    account_bundle.clone(),
                    env,
                ) {
                    let newer = best.as_ref().map(|(e, _)| grant.epoch > *e).unwrap_or(true);
                    if grant.epoch > cur_epoch && grant.key.len() == 32 && newer {
                        best = Some((grant.epoch, grant.key));
                    }
                }
            }
        }
        if let Some((epoch, key)) = best {
            let mut s = self.seedless.lock();
            s.self_sync_epoch = epoch;
            s.self_sync_key = key;
            let _ = s.save(&self.paths);
            log::info!("adopted rotated self-sync key at epoch {epoch} (§6 revocation rotation)");
        }
    }

    /// One full self-sync pass across the user's OWN devices: fold local changes into the base
    /// CRDT with fresh stamps, merge every peer slot from every transport, apply the converged
    /// result locally, persist, and re-publish our own sealed slot. Coalesces if already running.
    /// No-op without any transport (a relay OR the user's S3 bucket).
    pub async fn poll_self_sync(self: &Arc<Self>) {
        use haven_p2p::selfsync::{slot_key, slot_prefix, AccountState, Stamp};

        // Coalesce concurrent passes (the 15s loop must never overlap itself).
        {
            let mut st = self.dyn_state.lock();
            if st.self_syncing {
                return;
            }
            st.self_syncing = true;
        }
        // Always clear the in-flight flag on the way out.
        struct Guard<'a>(&'a Engine);
        impl Drop for Guard<'_> {
            fn drop(&mut self) {
                self.0.dyn_state.lock().self_syncing = false;
            }
        }
        let _guard = Guard(self);

        let account_hex = self.node_id_hex();
        if account_hex.is_empty() {
            return;
        }
        let transports = self.gather_self_sync_transports().await;
        if transports.is_empty() {
            // Permanent breadcrumb: the silent early return here is what made the dead lane
            // undebuggable (an empty transport list looks identical to a healthy no-op pass).
            log::info!("selfsync: no transport (no active relay, no S3) — pass skipped");
            return; // needs a relay OR an S3 bucket
        }
        log::info!(
            "selfsync pass: account={} transports=[{}]",
            &account_hex.chars().take(8).collect::<String>(),
            transports.iter().map(|t| t.label()).collect::<Vec<_>>().join(",")
        );

        // §6: a seedless survivor first checks the keygrant mailbox — if the primary rotated the key
        // on a revocation, adopt the new epoch/key before reading (else it opens nothing at the new
        // epoch and silently falls off the channel).
        if self.is_seedless() {
            self.adopt_rotated_self_sync_grant().await;
        }

        // §6 dual-key crypto: `accepted` = the rotated epoch→key map we honor (a stale-epoch write from
        // a revoked device is refused); `seed_key` = the v0 seed-derived key during the transition
        // window, dropped to `None` once fully retired (completing the cut); `seal_epoch` = seal under
        // the rotated key/epoch, or None for the v0 path. Byte-identical to 1.0.6 until the first
        // rotation. A seedless device with no grant yet can't self-sync.
        let (accepted, seed_key, seal_epoch) = self.self_sync_crypto();
        if accepted.is_empty() && seed_key.is_none() {
            return; // seedless, not yet granted a key
        }

        // 1. Base = last converged state (or empty).
        let saved_base = crate::fs::read(self.paths.selfsync_state_file()).ok().and_then(|b| AccountState::from_bytes(&b).ok());
        let fresh_base = saved_base.is_none();
        let mut base = saved_base.unwrap_or_default();

        // 2. Fold in whatever changed locally since last sync (stamp = now, this device). Only
        //    stamp a key when its value actually differs from base, so stamps advance on real
        //    change (otherwise two devices ping-pong).
        let now = now_ms();
        let device = crate::selfsync::device_id(&self.paths);
        let stamp = Stamp::new(now, device);
        // Collapse any superseded/upgraded circle into a synced LWW deletion tombstone BEFORE snapshotting
        // local state, so the tombstone rides THIS pass's slot (mirrors iOS refreshCircles before export).
        self.reconcile_superseded_circles();
        let local = {
            let prefs = self.prefs.lock();
            crate::selfsync::current_local(&prefs, &self.social)
        };
        let empty_circles: std::collections::HashSet<String> = self
            .social
            .circles()
            .into_iter()
            .filter(|c| self.social.contact_node_ids(c.id.clone()).is_empty())
            .map(|c| format!("circle:{}", c.id))
            .collect();
        for (key, value) in &local {
            if let Some(value) = crate::selfsync::fold_value(key, value, base.get(key)) {
                let first = (self.started_empty || fresh_base) && empty_circles.contains(key.as_str());
                base.set(key, value, if first { Stamp::new(1, device) } else { stamp });
            }
        }
        // A contact deleted, a circle left, a peer unblocked: say so, or a sibling re-adds them. Only what the
        // person removed, never what this device merely doesn't hold (see `removal_intended`).
        let gone: Vec<String> = {
            let prefs = self.prefs.lock();
            base.entries()
                .map(|(k, _)| k)
                .filter(|k| crate::selfsync::DYNAMIC_PREFIXES.iter().any(|p| k.starts_with(p)))
                .filter(|k| !local.contains_key(*k) && crate::selfsync::may_tombstone(k, base.get(k)))
                .filter(|k| crate::selfsync::removal_intended(k, &prefs))
                .map(str::to_string)
                .collect()
        };
        for key in gone {
            base.remove(&key, stamp);
        }

        // Snapshot post-fold so we can tell whether the merge below actually brought anything new.
        let pre_merge = base.to_bytes();

        // 3. Pull + merge every peer slot from every relay/bucket.
        let prefix = format!("haven/{}", slot_prefix(&account_hex));
        let own_key = format!(
            "haven/{}",
            slot_key(&account_hex, &hex::encode(device))
        );
        for t in &transports {
            let keys = self.self_sync_list(t, &prefix).await;
            let listed = keys.len();
            let (mut fetched, mut opened) = (0usize, 0usize);
            for key in keys {
                if key == own_key {
                    continue;
                }
                let Some(blob) = self.self_sync_fetch(t, &key).await else { continue };
                fetched += 1;
                if let Ok(peer) = AccountState::open_any(&blob, seed_key.as_ref(), &accepted) {
                    opened += 1;
                    base.merge(&peer);
                }
            }
            // Per-transport outcome (counts only, never contents): `opened < fetched` is a key-
            // derivation/epoch mismatch, `fetched < listed-1` a GET failure, `listed == 0` an
            // empty/refused LIST — each of which previously failed in total silence.
            log::info!(
                "selfsync {}: listed={listed} peer_slots_fetched={fetched} opened={opened}",
                t.label()
            );
        }

        let changed = base.to_bytes() != pre_merge;

        // 4. Apply the converged state locally + persist the new base.
        let entries: Vec<(String, Vec<u8>)> =
            base.entries().map(|(k, v)| (k.to_string(), v.to_vec())).collect();
        // Synced contact rosters FIRST, with no lock held. Each wire re-verifies a contact's device
        // credentials (ML-DSA per device) — the expensive part of a pass — and it used to run INSIDE
        // the prefs lock below, so every prefs reader (feed, DM threads, profile, the QA dump)
        // parked behind the whole apply. Measured on the e2e desktop leg (a debug build): QA dumps
        // of 5–53 s, every one of them coinciding with a self-sync apply.
        crate::selfsync::ingest_synced_rosters(&entries, &self.social);
        let applied = {
            let mut prefs = self.prefs.lock();
            let applied = crate::selfsync::apply_local(&entries, &mut prefs, &self.social);
            if applied {
                let _ = prefs.save(&self.paths);
            }
            applied
        };
        if applied {
            self.note_keyless_scope(); // a circle record may have landed with its relay list
            self.persist_coalesced(); // network-driven: coalesce (see persist_coalesced)
            self.emit_changed();
        }
        log::info!(
            "selfsync converged: entries={} merged_change={changed} applied={applied}",
            entries.len()
        );
        // Membership just arrived (or moved), so the set of peers we need device rosters for has
        // changed. sync_with_contacts is otherwise only called ONCE, at startup — on a linked
        // device that runs BEFORE self-sync delivers any circle, so it saw no members, pulled no
        // rosters, and the peer's key commit stayed unauthorizable forever. It is cheap to repeat:
        // single-flighted, capped at 3 contacts per pass, with a 10-minute per-contact backoff, and
        // the roster ingest is a no-op once we hold it.
        // NOT gated on `applied`: that means "this pass merged NEW state", which is false on the
        // steady-state passes (measured: 0 of 5 passes applied) — yet those are exactly the passes
        // where we already hold the membership and still have never pulled the peer's roster.
        // Unconditional is safe: sync_with_contacts single-flights, takes at most 3 contacts per
        // pass, backs off 10 minutes per contact, and skips anyone already resolvable.
        self.sync_with_contacts();
        let _ = crate::fs::write(self.paths.selfsync_state_file(), base.to_bytes());

        // 5. Re-publish our own slot (sealed) to every relay/bucket for redundancy. Seal under the
        //    rotated key/epoch (v1) once rotated, else the v0 seed-derived key — byte-identical to today.
        let sealed = match seal_epoch {
            Some((epoch, key)) => base.seal_epoch(&key, epoch),
            None => base.seal(&seed_key.expect("v0 path always has a seed key")),
        };
        for t in &transports {
            let _ = self.self_sync_put(t, &own_key, &sealed).await;
        }

        // A refusal anywhere above means a relay doesn't know this DEVICE id yet — publish the
        // roster to the refusers now (rate-limited; no-op when nothing refused) so the NEXT pass
        // converges instead of 403ing forever.
        let _ = self.heal_forbidden_relays().await;
    }

    /// Every place this device can read/write its self-sync slots: all distinct configured relays
    /// plus the user's OWN S3 bucket (so sync works with no relay at all — BYO storage is enough).
    async fn gather_self_sync_transports(self: &Arc<Self>) -> Vec<SelfSyncTransport> {
        let mut out: Vec<SelfSyncTransport> = vec![];
        let relays: std::collections::BTreeSet<String> = {
            let prefs = self.prefs.lock();
            prefs
                .relays
                .values()
                .flatten()
                .filter(|h| prefs.relay_is_active(h) && !h.starts_with("s3:"))
                .cloned()
                .collect()
        };
        for node_hex in relays {
            out.push(SelfSyncTransport::Relay(node_hex));
        }
        if let Some(s3) = self.s3_client().await {
            out.push(SelfSyncTransport::S3(s3));
        }
        out
    }

    /// Our in-process hosted relay's handle when `node_hex` IS that relay. Its store must be
    /// served locally: `relay_client_for` self-guards (a self-dial is THE runaway leak), so the
    /// iroh path can never reach it, and the self-sync ladder would otherwise silently skip the
    /// one relay a hosting desktop always has.
    fn hosted_relay_for(&self, node_hex: &str) -> Option<Arc<RelayServerHandle>> {
        let g = self.relay_host.lock();
        g.as_ref().filter(|h| h.node_id_hex() == node_hex).cloned()
    }

    // The three self-sync transport ops run the SAME ladder as the mailbox poll, in the same
    // order: own hosted store → signed plain-HTTP → warm iroh client. Iroh-only was the
    // desktop leg of the dead self-sync lane: an HTTP-mailbox-only relay (matrix stub, free-CF
    // NAS) never iroh-dials, so two linked devices sharing only such a relay never converged.

    async fn self_sync_list(self: &Arc<Self>, t: &SelfSyncTransport, prefix: &str) -> Vec<String> {
        match t {
            SelfSyncTransport::Relay(node_hex) => {
                if let Some(h) = self.hosted_relay_for(node_hex) {
                    return h.local_list(prefix.to_string());
                }
                if let Some((bases, token)) = self.relay_http_reachable(node_hex) {
                    for base in &bases {
                        if self.http_url_bad(base) {
                            continue;
                        }
                        // No digest echo — a slot prefix is a handful of keys, not a fat mailbox.
                        match self.http_list_delta(base, &token, prefix, None).await {
                            Ok((keys, _)) => {
                                self.mark_relay_ok(node_hex);
                                self.note_self_accepted();
                                return keys.unwrap_or_default();
                            }
                            Err(RelayErr::Forbidden) => {
                                // The refusal stands for the WHOLE relay (same store + same gate
                                // behind every URL AND the iroh path), so don't fall through to an
                                // iroh dial that will be refused too — a slow-failing dial here
                                // stalls the coalesced pass for minutes. The roster heal at the end
                                // of the pass is the remedy; the NEXT pass converges. (Android's
                                // selfSyncHttpList returns null on 403 for the same reason.)
                                self.note_refused(node_hex, "selfsync list");
                                self.note_self_refused();
                                return vec![];
                            }
                            Err(RelayErr::Unreachable) => self.mark_http_url_bad(base),
                        }
                    }
                }
                let Some(client) = self.relay_client_for(node_hex).await else { return vec![] };
                match client.list(prefix.to_string()).await {
                    Ok(keys) => { self.mark_relay_ok(node_hex); keys }
                    Err(_) => vec![],
                }
            }
            SelfSyncTransport::S3(c) => c.list(prefix).await.unwrap_or_default(),
        }
    }

    async fn self_sync_fetch(self: &Arc<Self>, t: &SelfSyncTransport, key: &str) -> Option<Vec<u8>> {
        match t {
            SelfSyncTransport::Relay(node_hex) => {
                if let Some(h) = self.hosted_relay_for(node_hex) {
                    return h.local_get(key.to_string());
                }
                if let Some((bases, token)) = self.relay_http_reachable(node_hex) {
                    for base in &bases {
                        if self.http_url_bad(base) {
                            continue;
                        }
                        match self.http_get(base, &token, key).await {
                            // Some = bytes; None = a REAL miss — the iroh path serves the same
                            // store, so don't burn a dial re-asking it.
                            Ok(found) => {
                                self.mark_relay_ok(node_hex);
                                self.note_self_accepted();
                                return found;
                            }
                            Err(RelayErr::Forbidden) => {
                                // Same-gate refusal — the iroh path would 403 too; heal, next pass.
                                self.note_refused(node_hex, "selfsync get");
                                self.note_self_refused();
                                return None;
                            }
                            Err(RelayErr::Unreachable) => self.mark_http_url_bad(base),
                        }
                    }
                }
                let client = self.relay_client_for(node_hex).await?;
                client.get(key.to_string()).await
            }
            SelfSyncTransport::S3(c) => c.get(key).await.ok().flatten(),
        }
    }

    /// True when the store took it.
    async fn self_sync_put(self: &Arc<Self>, t: &SelfSyncTransport, key: &str, data: &[u8]) -> bool {
        match t {
            SelfSyncTransport::Relay(node_hex) => {
                if let Some(h) = self.hosted_relay_for(node_hex) {
                    h.local_put(key.to_string(), data.to_vec());
                    return true;
                }
                if let Some((bases, token)) = self.relay_http_reachable(node_hex) {
                    for base in &bases {
                        if self.http_url_bad(base) {
                            continue;
                        }
                        match self.http_put(base, &token, key, data.to_vec()).await {
                            Ok(()) => {
                                self.mark_relay_ok(node_hex);
                                self.note_self_accepted();
                                return true;
                            }
                            Err(RelayErr::Forbidden) => {
                                // Same-gate refusal — the iroh path would 403 too; heal, next pass.
                                self.note_refused(node_hex, "selfsync put");
                                self.note_self_refused();
                                return false;
                            }
                            Err(RelayErr::Unreachable) => self.mark_http_url_bad(base),
                        }
                    }
                }
                if let Some(client) = self.relay_client_for(node_hex).await {
                    return match client.put(key.to_string(), data.to_vec()).await {
                        Ok(()) => {
                            self.mark_relay_ok(node_hex);
                            true
                        }
                        Err(_) => {
                            self.relay_failed(node_hex).await;
                            false
                        }
                    };
                }
                false
            }
            SelfSyncTransport::S3(c) => c.put(key, data).await.is_ok(),
        }
    }

    pub fn reset(self: &Arc<Self>) {
        {
            let mut p = self.prefs.lock();
            // Which install this is does not change when an identity is erased: keep the install date.
            let installed = p.install_first_run_ms;
            *p = Prefs::default();
            p.install_first_run_ms = installed;
            // Nothing saved before provenance existed is left, so there is nothing to settle again.
            p.relay_owner_migrated = true;
            // Re-stamp the unread seed for the next identity (0 would badge all of history).
            p.dm_read_seeded_at = now_ms();
            let _ = p.save(&self.paths);
        }
        {
            let mut st = self.dyn_state.lock();
            *st = DynState::default();
        }
        self.media.clear();
        store::remove_if_exists(&self.paths.state_file());
        store::remove_history_copies(&self.paths);
        store::remove_if_exists(&self.paths.root.join("relay-history.journal"));
        store::remove_if_exists(&self.paths.root.join(HISTORY_MISSING));
        // A new identity must not inherit the old ingestion cursor.
        store::remove_if_exists(&self.paths.root.join("mailbox-seen.txt"));
        // Clear the self-sync base too, so adopting a new identity doesn't diff an empty engine against
        // a stale base and tombstone the account (the data-loss bug).
        store::remove_if_exists(&self.paths.selfsync_state_file());
        {
            let mut r = self.roster.lock();
            *r = crate::roster::DeviceRoster::load(&self.paths);
            r.step_down();
            let _ = r.save(&self.paths);
        }
        store::delete_s3_secret();
        let _ = store::delete_seed();
        self.emit_changed();
    }
}

/// Adapter so the Rust iroh node can deliver inbound bytes back into the engine without a
/// strong reference cycle (the engine owns the node).
struct NodeListener {
    engine: Weak<Engine>,
}

impl InboundListener for NodeListener {
    fn on_inbound(&self, from_hex: String, payload: Vec<u8>) {
        if let Some(engine) = self.engine.upgrade() {
            engine.dispatch_from(if from_hex.is_empty() { None } else { Some(from_hex) }, payload);
        }
    }
}

/// Test-only views into an engine, for this crate's tests and for the tests of the crates that host
/// one (the desktop app's command and QA tests). Not compiled into a shipped build.
/// Harness only (`examples/web_primary_engine`): a post from long ago, whose media is on the relay
/// under circle keys this account has since rotated away from — what a browser linked today finds
/// behind every older photo (DECISIONS D27).
#[cfg(feature = "test-util")]
impl Engine {
    pub async fn harness_post_before_the_keys(self: &Arc<Self>, circle_id: &str, body: &str, reference: String) -> bool {
        let long_ago = now_ms() - 90 * 24 * 3_600_000;
        let posted = self
            .social
            .post(circle_id.into(), body.into(), vec![reference.clone()], None, None, false, false, long_ago)
            .is_ok();
        if !posted {
            return false;
        }
        // The relay this device hosts may still be starting when the harness asks.
        let mut uploaded = false;
        for _ in 0..120 {
            if self.upload_media(circle_id, &reference).await {
                uploaded = true;
                break;
            }
            crate::rt::sleep(std::time::Duration::from_millis(500)).await;
        }
        if !uploaded {
            return false;
        }
        // More rotations than any device keeps keys for.
        for n in 0..6u64 {
            self.social.rotate_circle(circle_id.into());
            if self.social.post(circle_id.into(), format!("since then {n}"), vec![], None, None, false, false, long_ago + 1 + n).is_err() {
                return false;
            }
        }
        self.persist();
        true
    }
}

#[cfg(any(test, feature = "test-util"))]
pub mod testing {
    use super::*;

    /// Feed `from`'s signed hello into `to`, the way the transport would deliver it.
    pub fn hello_into(to: &Arc<Engine>, from: &Arc<Engine>) {
        to.handle_hello(&from.hello_payload(DEFAULT_CIRCLE).expect("hello builds"));
    }

    /// The engine's live prefs, locked.
    pub fn prefs_of(e: &Engine) -> parking_lot::MutexGuard<'_, Prefs> {
        e.prefs.lock()
    }

    pub fn is_foreground(e: &Engine) -> bool {
        e.dyn_state.lock().foreground
    }
}

#[cfg(test)]
#[path = "tests_engine.rs"]
pub mod cov_engine_tests;
#[cfg(test)]
#[path = "tests_engine_media.rs"]
mod cov_engine_media_tests;
#[cfg(test)]
#[path = "tests_engine_http.rs"]
pub mod cov_engine_http_tests;
#[cfg(test)]
#[path = "tests_engine_peermedia.rs"]
mod cov_engine_peermedia_tests;
#[cfg(test)]
#[path = "tests_friend_requests.rs"]
mod friend_request_tests;
#[cfg(test)]
#[path = "tests_nodataloss.rs"]
mod no_data_loss_tests;

#[cfg(test)]
mod flag_tests {
    use crate::engine::flag_body;

    /// The moderation ledger row is signed (audit F1). Proven against a REAL worker rather than a
    /// mock, because the thing that broke was a contract mismatch a mock would have reproduced
    /// wrongly: desktop kept POSTing the old unsigned body and the worker's 401 went unnoticed
    /// behind fire-and-forget.
    ///
    /// Needs the worker running locally, so it's `#[ignore]` by default:
    ///     cd push && npx wrangler dev --port 8799 --local
    ///     cargo test --lib flag -- --ignored --nocapture
    #[tokio::test]
    #[ignore = "needs `wrangler dev --port 8799` in push/"]
    async fn signed_report_is_accepted_and_unsigned_is_not() {
        let url = "http://127.0.0.1:8799/flag";
        let http = reqwest::Client::new();
        let seed = [7u8; 32];
        let subject = "a".repeat(64);
        let post = |body: String| {
            http.post(url).header("content-type", "application/json").body(body).send()
        };

        // BEFORE (the bug): the old unsigned body desktop shipped through beta.33.
        let old = serde_json::json!({
            "actor": "b".repeat(64), "subject": subject, "action": "report", "reason": "Spam or scam",
        });
        assert_eq!(post(old.to_string()).await.unwrap().status(), 401, "unsigned flag must be refused");

        // AFTER (the fix): the exact bytes moderation_report puts on the wire.
        let ts = crate::engine::now_ms() / 1000;
        let body = flag_body(&seed, &subject, "Spam or scam", ts).expect("signable");
        assert_eq!(post(body.to_string()).await.unwrap().status(), 200, "signed flag lands");

        // A flag can't be re-aimed: same signature, different victim.
        let mut stolen = body.clone();
        stolen["subject"] = serde_json::json!("c".repeat(64));
        assert_eq!(post(stolen.to_string()).await.unwrap().status(), 401, "signature binds the subject");

        // Block is unrepresentable server-side — belt to the braces of desktop never sending one.
        let mut blocked = body.clone();
        blocked["action"] = serde_json::json!("block");
        assert_eq!(post(blocked.to_string()).await.unwrap().status(), 400, "a block has no ledger row");
    }

    /// No subject / no signable identity → we send nothing at all, rather than a flag the worker
    /// would refuse anyway.
    #[test]
    fn unsignable_or_subjectless_reports_are_not_sent() {
        assert!(flag_body(&[7u8; 32], "", "Spam or scam", 1).is_none(), "no subject, no row");
        assert!(flag_body(&[7u8; 32], &"a".repeat(64), "x", 1).is_some());
    }
}

#[cfg(test)]
mod round_trip_tests {
    use crate::wire;
    use haven_ffi::HavenSocial;

    /// The frontend hands us `data:` URLs; peers expect bare base64. Getting this backwards ships
    /// an avatar that every Apple client silently drops (`Data(base64Encoded:)` returns nil).
    #[test]
    fn avatar_rides_the_card_as_bare_base64() {
        assert_eq!(crate::engine::raw_base64("data:image/jpeg;base64,AQID"), "AQID");
        assert_eq!(crate::engine::raw_base64("AQID"), "AQID", "already-bare base64 is untouched");
        assert_eq!(crate::engine::raw_base64(""), "", "no avatar stays empty");

        // ...and it survives the sign/verify round trip the Hello actually performs.
        let alice = HavenSocial::new([11u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([22u8; 32].to_vec()).unwrap();
        let signed = alice.my_signed_profile(
            "Alice".into(),
            String::new(),
            String::new(),
            crate::engine::raw_base64("data:image/jpeg;base64,AQID"),
            String::new(),
        );
        let hello = wire::hello_payload("default", "My Circle", &alice.my_bundle(), &signed);
        let parsed = wire::parse_hello(&wire::frame(wire::HELLO, &hello)[1..]).expect("hello parses");
        assert_eq!(
            bob.verify_profile(parsed.bundle, parsed.signed_profile).as_deref(),
            Some("Alice"),
            "the card still verifies with an avatar aboard"
        );
    }

    /// Two parties handshake and exchange a post + a sealed media chunk through the exact
    /// `wire` framing the engine moves over iroh — a stand-in for a real cross-device test
    /// (Windows ↔ iPhone ↔ Android) that doesn't need two machines or the network.
    #[test]
    fn two_parties_exchange_post_and_media_over_wire() {
        let alice = HavenSocial::new([11u8; 32].to_vec()).unwrap();
        let bob = HavenSocial::new([22u8; 32].to_vec()).unwrap();
        let cid = "default".to_string();

        // --- Hello handshake (frame 0) ---
        let hello = wire::hello_payload(
            &cid,
            "My Circle",
            &alice.my_bundle(),
            &alice.my_signed_profile("Alice".into(), String::new(), String::new(), String::new(), String::new()),
        );
        let frame = wire::frame(wire::HELLO, &hello);
        assert_eq!(frame[0], wire::HELLO);
        let parsed = wire::parse_hello(&frame[1..]).expect("hello parses");
        assert_eq!(
            bob.verify_profile(parsed.bundle.clone(), parsed.signed_profile.clone()).as_deref(),
            Some("Alice"),
            "bob reads alice's signed name"
        );
        bob.add_contact_bundle(cid.clone(), parsed.bundle).unwrap();
        alice.add_contact_bundle(cid.clone(), bob.my_bundle()).unwrap();

        // --- Post (frame 1) ---
        let env = alice.post(cid.clone(), "hello from windows".into(), vec![], None, None, false, false, 1_000).unwrap();
        // The EVENT wire frame still round-trips through the codec.
        let ev_frame = wire::frame(wire::EVENT, &wire::event_payload(&cid, &env));
        let ev = wire::parse_event(&ev_frame[1..]).expect("event parses");
        assert_eq!(ev.circle_id, cid, "event frame carries the circle id");
        // Posts are sealed under Alice's epoch key (group-keying), so Bob must receive her key commit
        // before he can open them. Her sync bundle carries the commit + the event — deliver it the way
        // the live sync path does (mirrors the core net_tests `sync` helper).
        let mut got_new = false;
        for envelope in alice.sync_envelopes(cid.clone()) {
            if bob.receive(cid.clone(), envelope).unwrap() { got_new = true; }
        }
        assert!(got_new, "bob ingests new content on first sync");
        let feed = bob.feed(cid.clone(), 2_000, None);
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].body, "hello from windows");
        assert!(!feed[0].is_me);

        // --- Sealed media chunk (frame 5) ---
        let blob = vec![9u8; 1000];
        let sealed = alice.seal_media(bob.my_node_hex(), blob.clone()).unwrap();
        let chunk = wire::chunk_frame(b"v:abc", 0, 1, &sealed);
        let ref_len = (chunk[0] as usize) | ((chunk[1] as usize) << 8);
        assert_eq!(String::from_utf8_lossy(&chunk[2..2 + ref_len]), "v:abc");
        let mut off = 2 + ref_len;
        let index = u32::from_le_bytes([chunk[off], chunk[off + 1], chunk[off + 2], chunk[off + 3]]);
        off += 4;
        let total = u32::from_le_bytes([chunk[off], chunk[off + 1], chunk[off + 2], chunk[off + 3]]);
        off += 4;
        assert_eq!((index, total), (0, 1));
        assert_eq!(bob.open_media(chunk[off..].to_vec()), Some(blob), "bob reassembles + decrypts the media");
    }
}

/// What a reach-me link names, read without acting on it ([`Engine::preview_link`]). The UI shows
/// it in the confirm sheet before calling `connect_by_link(uri, true)`.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct LinkPreview {
    /// The account the link names (lowercase hex).
    pub id_hex: String,
    /// The link's verification fingerprint (hex).
    pub verification_hex: String,
    /// Four words derived from the fingerprint — same words as the Apple/Android apps show.
    pub safety_words: Vec<String>,
    /// The name I already know them by, when they are (or were) a contact.
    pub display_name: Option<String>,
    /// The link is my own.
    pub is_self: bool,
    /// Already a contact.
    pub is_contact: bool,
    /// I blocked this account. `connect_by_link` refuses it until the user unblocks.
    pub is_blocked: bool,
    /// I removed this account (from my contacts or my main circle). Connecting re-adds them.
    pub is_removed: bool,
    /// `is_blocked || is_removed` — the sheet should say so plainly.
    pub is_removed_or_blocked: bool,
    /// The link carries an offline invite ticket (`?t=`), accepted on confirm.
    pub has_invite_ticket: bool,
}

/// The safety words for a verification fingerprint: the first four bytes, each mapped onto a fixed
/// word list. Byte-for-byte the same as Apple's `SafetyWords.words(fromHex:)`.
pub fn safety_words(verification_hex: &str) -> Vec<String> {
    const LIST: [&str; 76] = [
        "apple", "amber", "anchor", "aspen", "basil", "bay", "bear", "berry",
        "birch", "bloom", "breeze", "brook", "cedar", "clay", "clover", "cloud",
        "coral", "cove", "crane", "daisy", "dawn", "deer", "dove", "dune",
        "ember", "fern", "finch", "fox", "frost", "garden", "grove", "harbor",
        "hazel", "heron", "honey", "ivy", "lake", "lark", "leaf", "lily",
        "lotus", "maple", "meadow", "mint", "moon", "moss", "olive", "otter",
        "panda", "peach", "pearl", "pine", "poppy", "quail", "rain", "reed",
        "river", "robin", "sage", "shell", "sky", "snow", "sparrow", "spruce",
        "stone", "storm", "sun", "swan", "thistle", "tide", "topaz", "tulip",
        "vale", "violet", "willow", "wren",
    ];
    verification_hex
        .as_bytes()
        .chunks(2)
        .filter_map(|c| std::str::from_utf8(c).ok().and_then(|h| u8::from_str_radix(h, 16).ok()))
        .take(4)
        .map(|b| LIST[b as usize % LIST.len()].to_string())
        .collect()
}

/// Where "Message the author" should take the user, and what should be WAITING there — the thread id,
/// the contact's name for the header, and an UNSENT draft naming the post. Nothing is sent.
#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageAuthorTarget {
    pub dm: String,
    pub name: String,
    pub draft: String,
}

// ---- qa-cmd v2 driver support (DEBUG builds only — see qa.rs / docs/QA.md) ----------------

#[cfg(debug_assertions)]
impl Engine {
    /// The active identity's data dir — where `qa-cmd.json` / `qa-dump.json` live (next to the
    /// `qa-account-hex.txt` / `qa-device-hex.txt` the matrix harness already reads).
    pub fn data_root(&self) -> std::path::PathBuf {
        self.paths.root.clone()
    }

    /// The dump's media-blob gate for one ref: real refs are "present" when the sealed blob is on
    /// disk; synthetic refs (geo pins etc.) are vacuously present — nothing can ever fetch them,
    /// so gating on them would fail every media check forever.
    pub fn media_present(&self, reference: &str) -> bool {
        LocalMedia::is_synthetic(reference) || self.media.has(reference)
    }

    /// A circle's member account ids (excludes me) — the dump's `members` array.
    pub fn circle_member_ids(&self, circle_id: &str) -> Vec<String> {
        self.social.contact_node_ids(circle_id.to_string())
    }
}

// ═══ Offline friend invites (docs/OFFLINE-FRIEND-INVITES.md) — iOS parity ══════════════════════
//
// Persisted in Prefs. Inviter: invite_uri/invite_link ride a `?t=` ticket; the heartbeat sync bucket
// polls haven/invite/<my-acct>/ on my relays, opens every request answering one of my links, and
// feeds it through handle_hello_from — the normal approval prompt. approve() parks the reply hello
// under that friend's grant key; the link stays good for the next friend. Acceptor: connect_by_link
// persists a ticketed acceptance; the tick parks my hello in my own slot on the INVITER's relays
// (retried until landed, repeated weekly), polls the grant, ingests it, and adopts the ticket relays
// so standard sync carries everything else.

/// How long an ignored request stays quiet.
const FRIEND_IGNORE_SECS: u64 = 30 * 24 * 3600;
/// Unanswered requests kept across a restart.
const MAX_SAVED_REQUESTS: usize = 50;
/// A request that has been waiting this long is sent again: a relay keeps one for 30 days at most,
/// and the person it is for may be away for longer.
const FRIEND_RESEND_SECS: u64 = 7 * 24 * 3600;
/// How long I keep asking somebody who never answers.
const FRIEND_ASK_SECS: u64 = 90 * 24 * 3600;
/// Requests one link has open at a time (a relay holds at most 64 blobs for one inviter).
const MAX_LINK_GUESTS: usize = 64;

fn load_friend_requests(prefs: &Prefs) -> Vec<PendingRequest> {
    use base64::Engine as _;
    prefs
        .friend_requests
        .iter()
        .filter(|r| !prefs.blocked.contains(&r.id_hex) && !prefs.contacts.iter().any(|c| c.id_hex == r.id_hex))
        .filter_map(|r| {
            Some(PendingRequest {
                id_hex: r.id_hex.clone(),
                name: r.name.clone(),
                verify_hex: r.verify_hex.clone(),
                bundle: base64::engine::general_purpose::STANDARD.decode(&r.bundle_b64).ok()?,
            })
        })
        .collect()
}

fn friend_invite_now() -> u64 {
    let now = web_time::SystemTime::now()
        .duration_since(web_time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    #[cfg(test)]
    let now = now + invite_stub::SKEW.with(|s| *s.borrow());
    now
}

fn friend_invite_live(issued_at: u64) -> bool {
    friend_invite_now().saturating_sub(issued_at)
        <= haven_p2p::friend_invite::DEFAULT_TTL_SECS
}

/// Are answers to this link still read? For a month after it stops being shared: a friend may have
/// answered on its last day, while I was away. (Replacing the link ends it at once.)
fn friend_invite_readable(issued_at: u64) -> bool {
    friend_invite_now().saturating_sub(issued_at) <= haven_p2p::friend_invite::DEFAULT_TTL_SECS + FRIEND_IGNORE_SECS
}

/// The sender account hex inside a hello body.
fn friend_invite_hello_sender(body: &[u8]) -> Option<String> {
    friend_invite_hello_bundle(body).map(|id| hex::encode(id.node_id_bytes()))
}

/// The sender's bundle inside a hello body (`[LP circleId][LP circleName][LP bundle][profile]`).
fn friend_invite_hello_bundle(body: &[u8]) -> Option<haven_p2p::identity::HavenId> {
    // LP here is the HELLO wire's u16-LE prefix — NOT the enroll/invite wires' u32.
    let mut i = 0usize;
    let mut lp = || -> Option<&[u8]> {
        if body.len() < i + 2 {
            return None;
        }
        let n = u16::from_le_bytes(body[i..i + 2].try_into().ok()?) as usize;
        i += 2;
        if body.len() < i + n {
            return None;
        }
        let s = &body[i..i + n];
        i += n;
        Some(s)
    };
    lp()?;
    lp()?;
    let bundle = lp()?;
    haven_p2p::identity::HavenId::from_bytes(bundle).ok()
}

fn friend_invite_hex32(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (i, chunk) in s.as_bytes().chunks(2).enumerate() {
        let hi = (chunk[0] as char).to_digit(16)?;
        let lo = (chunk[1] as char).to_digit(16)?;
        out[i] = (hi as u8) << 4 | lo as u8;
    }
    Some(out)
}

impl Engine {
    /// The `?t=` value for the share link. Reuses the newest live ticket; mints when none is
    /// live; `None` when this device has no relays (an offline acceptance would have nowhere to
    /// land — the link stays live-only, exactly as before).
    fn friend_invite_link_value(&self) -> Option<String> {
        self.friend_invite_prune();
        let relays = self.active_relay_hexes();
        {
            let p = self.prefs.lock();
            if let Some(live) = p
                .friend_invites_issued
                .iter()
                .rev()
                .find(|i| i.consumed_at == 0 && friend_invite_live(i.issued_at))
                // A link naming only relays I no longer use would send every answer where I never look.
                .filter(|i| {
                    relays.is_empty()
                        || haven_p2p::friend_invite::FriendTicket::parse_text(&i.ticket)
                            .is_ok_and(|t| t.relays.iter().any(|r| relays.iter().any(|m| m.eq_ignore_ascii_case(r))))
                })
            {
                return live.ticket.strip_prefix("haven-friend:").map(str::to_string);
            }
        }
        if relays.is_empty() {
            log::info!("friend-invite: mint skipped — no relays (live-only link)");
            return None;
        }
        let bundle = self.account_bundle();
        let id = haven_p2p::identity::HavenId::from_bytes(&bundle).ok()?;
        let mut hint_hexes: Vec<String> = vec![self.social.my_device_node_hex()];
        for d in self.social.device_node_ids_for(self.social.my_node_hex()) {
            if !hint_hexes.iter().any(|h| h.eq_ignore_ascii_case(&d)) {
                hint_hexes.push(d);
            }
        }
        let hints: Vec<[u8; 32]> = hint_hexes
            .iter()
            .filter_map(|h| friend_invite_hex32(&h.to_lowercase()))
            .take(4)
            .collect();
        let t = haven_p2p::friend_invite::FriendTicket::issue(&id, friend_invite_now(), relays, hints);
        let text = t.encode_text();
        {
            let mut p = self.prefs.lock();
            p.friend_invites_issued.push(crate::store::IssuedFriendInvite {
                ticket: text.clone(),
                issued_at: t.issued_at,
                ..Default::default()
            });
            let _ = p.save(&self.paths);
        }
        log::info!("friend-invite: minted ticket");
        text.strip_prefix("haven-friend:").map(str::to_string)
    }

    /// Append the ticket to an invite link (after the `?d=` hints, before the `#` fragment).
    fn friend_invite_embed(&self, link: String) -> String {
        let Some(t) = self.friend_invite_link_value() else { return link };
        let hash = link.find('#').unwrap_or(link.len());
        let sep = if link[..hash].contains('?') { "&" } else { "?" };
        format!("{}{}t={}{}", &link[..hash], sep, t, &link[hash..])
    }

    /// The `t=` value from a pasted/scanned link (None when absent).
    fn friend_invite_extract(link: &str) -> Option<String> {
        let q_start = link.find('?')?;
        let end = link.find('#').unwrap_or(link.len());
        if q_start >= end {
            return None;
        }
        for pair in link[q_start + 1..end].split('&') {
            let Some((k, v)) = pair.split_once('=') else { continue };
            if k == "t" && !v.is_empty() {
                return Some(v.to_string());
            }
        }
        None
    }

    /// `connect_by_link` saw a `?t=` value: persist the acceptance so the tick parks the drop.
    fn friend_invite_accept(&self, link_value: &str) {
        let Ok(t) = haven_p2p::friend_invite::FriendTicket::parse_text(&format!("haven-friend:{link_value}")) else {
            return;
        };
        let text = t.encode_text();
        let mut p = self.prefs.lock();
        if p.friend_invites_accepted.iter().any(|a| a.ticket == text) {
            return;
        }
        p.friend_invites_accepted.push(crate::store::AcceptedFriendInvite {
            ticket: text,
            accepted_at: friend_invite_now(),
            slot: hex::encode(haven_p2p::friend_invite::new_slot()),
            ..Default::default()
        });
        let _ = p.save(&self.paths);
        log::info!("friend-invite: accepted ticket (relays={})", t.relays.len());
    }

    fn friend_invite_prune(&self) {
        let now = friend_invite_now();
        let mut p = self.prefs.lock();
        for i in p.friend_invites_issued.iter_mut() {
            // A link from before slots: its one unanswered request sits at the shared key.
            if i.guests.is_empty() && i.consumed_at == 0 && !i.acceptor_hex.is_empty() {
                let g = crate::store::InviteGuest {
                    acceptor_hex: std::mem::take(&mut i.acceptor_hex).to_lowercase(),
                    seen_at: now,
                    ..Default::default()
                };
                i.guests.push(g);
            }
        }
        // An expired link still holding a request I have not answered stays until that request would
        // have left the relay too: approving it needs the link's secret.
        let waiting = |i: &crate::store::IssuedFriendInvite| {
            i.guests.iter().any(|g| g.granted_at == 0 && now.saturating_sub(g.seen_at) < FRIEND_IGNORE_SECS)
        };
        p.friend_invites_issued
            .retain(|i| i.consumed_at != 0 || friend_invite_readable(i.issued_at) || waiting(i));
        while p.friend_invites_issued.iter().filter(|i| i.consumed_at == 0).count() > 16 {
            if let Some(idx) = p.friend_invites_issued.iter().position(|i| i.consumed_at == 0) {
                p.friend_invites_issued.remove(idx);
            } else {
                break;
            }
        }
        p.friend_invites_accepted
            .retain(|a| !a.granted && now.saturating_sub(a.accepted_at) <= FRIEND_ASK_SECS);
    }

    // The lane's relay I/O. The in-process relay this device hosts is read and written directly
    // (`relay_client_for` refuses a self-dial); everything else goes through a client.
    async fn invite_put(self: &Arc<Self>, relay: &str, key: &str, blob: &[u8]) -> bool {
        #[cfg(test)]
        if let Some(ok) = invite_stub::put(relay, key, blob) {
            return ok;
        }
        match self.relay_client_for(relay).await {
            Some(c) => c.put(key.to_string(), blob.to_vec()).await.is_ok(),
            None => false,
        }
    }

    async fn invite_get(self: &Arc<Self>, relay: &str, key: &str) -> Option<Vec<u8>> {
        #[cfg(test)]
        if let Some(b) = invite_stub::get(relay, key) {
            return b;
        }
        let c = self.relay_client_for(relay).await?;
        c.get(key.to_string()).await.filter(|b| !b.is_empty())
    }

    async fn invite_list(self: &Arc<Self>, relay: &str, prefix: &str) -> Vec<String> {
        #[cfg(test)]
        if let Some(l) = invite_stub::list(relay, prefix) {
            return l;
        }
        match self.relay_client_for(relay).await {
            Some(c) => c.list(prefix.to_string()).await.unwrap_or_default(),
            None => Vec::new(),
        }
    }

    /// One pass of every pending invite duty — heartbeat sync bucket; cheap no-op when idle.
    pub async fn friend_invite_tick(self: &Arc<Self>) {
        self.friend_invite_prune();
        self.friend_invite_write_drops().await;
        self.friend_invite_poll_grants().await;
        self.friend_invite_poll_drops().await;
    }

    /// Every relay the lane may use for `me`, with the store of the relay I host read directly.
    async fn invite_get_any(self: &Arc<Self>, relays: &[String], key: &str) -> Option<Vec<u8>> {
        let hosted = self.relay_host.lock().clone().and_then(|h| h.local_get(key.to_string()));
        if hosted.as_ref().is_some_and(|b| !b.is_empty()) {
            return hosted;
        }
        for relay in relays {
            if let Some(b) = self.invite_get(relay, key).await {
                return Some(b);
            }
        }
        None
    }

    /// Park my request in my own slot on the inviter's relays, and again every week until they answer.
    async fn friend_invite_write_drops(self: &Arc<Self>) {
        use haven_p2p::friend_invite as fi;
        let now = friend_invite_now();
        let due: Vec<crate::store::AcceptedFriendInvite> = {
            let p = self.prefs.lock();
            p.friend_invites_accepted
                .iter()
                .filter(|a| !a.granted && (!a.drop_landed || !a.sealed || now.saturating_sub(a.landed_at) >= FRIEND_RESEND_SECS))
                .cloned()
                .collect()
        };
        for mut a in due {
            let Ok(t) = fi::FriendTicket::parse_text(&a.ticket) else { continue };
            let inviter = hex::encode(t.account_id);
            // I have since removed or blocked them: take the request back instead of repeating it.
            if self.is_removed_from_circle(DEFAULT_CIRCLE, &inviter)
                || self.prefs.lock().blocked.iter().any(|b| b.eq_ignore_ascii_case(&inviter))
            {
                self.friend_invite_clear_slot(&t, &a.slot).await;
                let mut p = self.prefs.lock();
                p.friend_invites_accepted.retain(|x| x.ticket != a.ticket);
                let _ = p.save(&self.paths);
                continue;
            }
            let Some(hello) = self.invite_hello() else { continue };
            // A request sent before slots existed gets one now.
            a.shared |= a.slot.is_empty() && a.drop_landed;
            let slot = friend_invite_hex32(&a.slot).unwrap_or_else(fi::new_slot);
            a.slot = hex::encode(slot);
            {
                let mut p = self.prefs.lock();
                if let Some(e) = p.friend_invites_accepted.iter_mut().find(|x| x.ticket == a.ticket) {
                    (e.slot, e.shared) = (a.slot.clone(), a.shared);   // before it leaves: a re-send reuses it
                }
                let _ = p.save(&self.paths);
            }
            let expires = fi::blob_expires(now);
            let Ok(blob) = fi::owner_drop_wire(&t, &slot, expires, &hello) else { continue };
            let key = t.for_slot(&slot).drop_key();
            let mut landed = false;
            for relay in &t.relays {
                if !self.invite_put(relay, &key, &blob).await {
                    continue;
                }
                landed = true;
                log::info!("friend-invite: drop landed on {}", &relay[..8.min(relay.len())]);
                // What an earlier version of this app left at the shared key goes, now that this is here.
                if a.shared {
                    self.friend_invite_empty_shared(&t, std::slice::from_ref(relay), &self.social.my_node_hex()).await;
                }
            }
            if landed {
                {
                    let mut p = self.prefs.lock();
                    if let Some(e) = p.friend_invites_accepted.iter_mut().find(|x| x.ticket == a.ticket) {
                        (e.drop_landed, e.landed_at, e.sealed) = (true, now, true);
                    }
                    let _ = p.save(&self.paths);
                }
                // Wake the inviter (silent, no banner): if they can be woken, the request shows now.
                self.push_wake(&inviter, None, None, true);
            }
        }
    }

    /// Empty the link's shared key where it still holds `sender`'s request — never somebody else's.
    async fn friend_invite_empty_shared(self: &Arc<Self>, t: &haven_p2p::friend_invite::FriendTicket, relays: &[String], sender: &str) {
        use haven_p2p::friend_invite as fi;
        let now = friend_invite_now();
        let theirs = |blob: Vec<u8>| {
            fi::open_invite_blob(t, false, &blob, now)
                .ok()
                .and_then(|h| friend_invite_hello_sender(&h))
                .is_some_and(|s| s.eq_ignore_ascii_case(sender))
        };
        let (key, empty) = (t.drop_key(), fi::invite_drop_wire(t, now + 3600, b""));
        if let Some(h) = self.relay_host.lock().clone() {
            if h.local_get(key.clone()).is_some_and(theirs) {
                h.local_put(key.clone(), empty.clone());
            }
        }
        for relay in relays {
            if self.invite_get(relay, &key).await.is_some_and(theirs) {
                self.invite_put(relay, &key, &empty).await;
            }
        }
    }

    /// Empty my slot on their relays (request answered or taken back): nothing about me stays there,
    /// and the relay's hourly sweep frees the room. Best effort — both blobs expire anyway.
    async fn friend_invite_clear_slot(self: &Arc<Self>, t: &haven_p2p::friend_invite::FriendTicket, slot: &str) {
        use haven_p2p::friend_invite as fi;
        let Some(slot) = friend_invite_hex32(slot) else { return };
        let mine = t.for_slot(&slot);
        let soon = friend_invite_now() + 3600;
        for relay in &t.relays {
            if let Ok(empty) = fi::owner_drop_wire(t, &slot, soon, b"") {
                self.invite_put(relay, &mine.drop_key(), &empty).await;
            }
            if self.invite_get(relay, &mine.grant_key()).await.is_some() {
                self.invite_put(relay, &mine.grant_key(), &fi::invite_grant_wire(&mine, soon, b"")).await;
            }
        }
    }

    async fn friend_invite_poll_grants(self: &Arc<Self>) {
        let pending: Vec<crate::store::AcceptedFriendInvite> = {
            let p = self.prefs.lock();
            p.friend_invites_accepted
                .iter()
                .filter(|a| a.drop_landed && !a.granted)
                .cloned()
                .collect()
        };
        for a in pending {
            let Ok(t) = haven_p2p::friend_invite::FriendTicket::parse_text(&a.ticket) else { continue };
            // My slot's answer; the shared key's only when my own request is the one standing there.
            let mut asks = Vec::new();
            if let Some(slot) = friend_invite_hex32(&a.slot) {
                asks.push(t.for_slot(&slot));
            }
            if a.shared || a.slot.is_empty() {
                asks.push(t.clone());
            }
            let mut answer = None;
            'found: for ask in &asks {
                for relay in &t.relays {
                    let Some(blob) = self.invite_get(relay, &ask.grant_key()).await else { continue };
                    match haven_p2p::friend_invite::open_invite_blob(ask, true, &blob, friend_invite_now()) {
                        // Whoever holds the link could write to the shared key: the answer must carry
                        // the very identity the link promised.
                        Ok(hello) if friend_invite_hello_bundle(&hello).is_some_and(|b| t.matches(&b)) => {
                            answer = Some(hello);
                            break 'found;
                        }
                        _ => log::info!("friend-invite: grant blob refused (tamper/expiry/identity)"),
                    }
                }
            }
            let Some(hello) = answer else { continue };
            log::info!("friend-invite: grant received — completing friendship");
            // What I scanned is remembered only while the app runs; the ticket says it again, or an
            // approval arriving after a restart would come up as a request from THEM.
            self.dyn_state.lock().initiated.insert(hex::encode(t.account_id), hex::encode(t.verification));
            self.handle_hello_from(None, &hello);
            self.adopt_friend_invite_relays(&t.relays).await;
            {
                let mut p = self.prefs.lock();
                if let Some(e) = p.friend_invites_accepted.iter_mut().find(|x| x.ticket == a.ticket) {
                    e.granted = true;
                }
                let _ = p.save(&self.paths);
            }
            self.friend_invite_clear_slot(&t, &a.slot).await;
            self.sync_with_contacts();
        }
    }

    async fn friend_invite_poll_drops(self: &Arc<Self>) {
        use haven_p2p::friend_invite as fi;
        let mut links: Vec<(crate::store::IssuedFriendInvite, fi::FriendTicket)> = {
            let p = self.prefs.lock();
            p.friend_invites_issued
                .iter()
                .filter(|i| i.consumed_at == 0 && friend_invite_readable(i.issued_at))
                .filter_map(|i| Some((i.clone(), fi::FriendTicket::parse_text(&i.ticket).ok()?)))
                .collect()
        };
        let my_acct = self.social.my_node_hex().to_lowercase();
        if links.is_empty() || my_acct.len() != 64 {
            return;
        }
        let prefix = format!("haven/invite/{my_acct}/");
        let relays = self.active_relay_hexes();
        let mut keys: std::collections::BTreeSet<String> = Default::default();
        if let Some(h) = self.relay_host.lock().clone() {
            keys.extend(h.local_list(prefix.clone()));
        }
        for relay in &relays {
            keys.extend(self.invite_list(relay, &prefix).await);
        }
        keys.retain(|k| !k.ends_with(".grant"));
        let now = friend_invite_now();
        // Newest link first: it is the one being shared.
        links.reverse();
        for key in keys {
            let shared = links.iter().position(|(_, t)| t.drop_key() == key);
            let known = links.iter().enumerate().find_map(|(l, (iss, t))| {
                iss.guests
                    .iter()
                    .find(|g| friend_invite_hex32(&g.slot).is_some_and(|s| t.for_slot(&s).drop_key() == key))
                    .map(|g| (l, g.clone()))
            });
            let on_screen = |hex: &str| {
                self.dyn_state.lock().pending.iter().any(|p| p.id_hex.eq_ignore_ascii_case(hex))
            };
            // Approved already: look again once a day (a friend who was away longer than a relay keeps
            // the answer asks again). The shared key, once read: every ten minutes, because the next
            // friend on an older Haven writes over the last one's request there.
            let settled = match (shared, &known) {
                (Some(l), _) => links[l]
                    .0
                    .guests
                    .iter()
                    .any(|g| g.slot.is_empty() && (g.granted_at != 0 || on_screen(&g.acceptor_hex)))
                    .then_some(600),
                (None, Some((_, g))) => (g.granted_at != 0).then_some(24 * 3600),
                _ => None,
            };
            // Still waiting for my answer on screen: nothing to learn from fetching it again.
            if known.as_ref().is_some_and(|(_, g)| g.granted_at == 0 && on_screen(&g.acceptor_hex)) {
                continue;
            }
            {
                let mut st = self.dyn_state.lock();
                if st.invite_foreign.contains(&key) {
                    continue;
                }
                if let Some(every) = settled {
                    let last = st.invite_rechecked.get(&key).copied().unwrap_or(0);
                    if now.saturating_sub(last) < every {
                        continue;
                    }
                    st.invite_rechecked.insert(key.clone(), now);
                }
            }
            let Some(blob) = self.invite_get_any(&relays, &key).await else { continue };
            let tickets: Vec<String> = links.iter().map(|(i, _)| i.ticket.clone()).collect();
            let opened = self
                .social
                .friend_invite_open_answer(tickets, key.clone(), blob, now)
                .map(|a| (a.ticket_index as usize, hex::encode(a.slot), a.payload));
            let Some((l, slot, hello)) = opened else {
                if shared.is_none() && known.is_none() {
                    let mut st = self.dyn_state.lock();
                    if st.invite_foreign.len() < 4096 {
                        st.invite_foreign.insert(key);
                    }
                }
                continue;
            };
            // An emptied slot (answered and collected, or taken back) carries no hello.
            let Some(acceptor) = friend_invite_hello_sender(&hello) else { continue };
            if acceptor == my_acct {
                continue;
            }
            let ticket = links[l].0.ticket.clone();
            let guest = crate::store::InviteGuest { slot, acceptor_hex: acceptor.clone(), seen_at: now, granted_at: 0 };
            self.friend_invite_answered(&ticket, links[l].0.issued_at, guest, &hello).await;
            // A friend on an older Haven left this at the link's shared key. It has been read, and is
            // kept here if it needs an answer: free the place, for the next one too.
            if shared.is_some() && self.friend_request_is_settled_here(&acceptor) {
                self.friend_invite_empty_shared(&links[l].1, &relays, &acceptor).await;
            }
            // Later keys in this pass see what was just recorded.
            if let Some(i) = self.prefs.lock().friend_invites_issued.iter().find(|i| i.ticket == ticket) {
                links[l].0 = i.clone();
            }
        }
    }

    /// Nothing is lost when this person's request leaves the relay: it is saved here, or needs no answer.
    fn friend_request_is_settled_here(&self, hex: &str) -> bool {
        let same = |x: &String| x.eq_ignore_ascii_case(hex);
        let p = self.prefs.lock();
        p.friend_requests.iter().any(|r| same(&r.id_hex))
            || p.contacts.iter().any(|c| same(&c.id_hex))
            || p.blocked.iter().any(same)
            || p.friend_requests_ignored.keys().any(same)
    }

    /// Somebody answered one of my links: put their request on screen, or — when we are friends
    /// already — answer it without asking.
    async fn friend_invite_answered(
        self: &Arc<Self>,
        ticket: &str,
        issued_at: u64,
        guest: crate::store::InviteGuest,
        hello: &[u8],
    ) {
        let acceptor = guest.acceptor_hex.clone();
        {
            let mut p = self.prefs.lock();
            if p.blocked.iter().any(|b| b.eq_ignore_ascii_case(&acceptor)) {
                return;
            }
            let Some(iss) = p.friend_invites_issued.iter_mut().find(|i| i.ticket == ticket) else { return };
            if !iss.guests.iter().any(|g| g.slot == guest.slot && g.acceptor_hex == acceptor) {
                if iss.guests.len() >= MAX_LINK_GUESTS {
                    // A link can live for years: whoever was answered, or left unanswered for a month,
                    // makes room. (Asking again, a friend is answered at once.)
                    let old = |g: &crate::store::InviteGuest| g.granted_at != 0 || guest.seen_at.saturating_sub(g.seen_at) >= FRIEND_IGNORE_SECS;
                    let Some(i) = iss.guests.iter().position(old) else { return };
                    iss.guests.remove(i);
                }
                iss.guests.push(guest.clone());
                let _ = p.save(&self.paths);
            }
        }
        let is_contact = self.prefs.lock().contacts.iter().any(|c| c.id_hex.eq_ignore_ascii_case(&acceptor));
        let removed = self.is_removed_from_circle(DEFAULT_CIRCLE, &acceptor);
        let granted = self.prefs.lock().friend_invites_issued.iter().any(|i| {
            i.ticket == ticket && i.guests.iter().any(|g| g.slot == guest.slot && g.acceptor_hex == acceptor && g.granted_at != 0)
        });
        if granted {
            // Approved before. Still friends: put the answer back where they can collect it. Removed
            // since: the old request is spent, and asking again takes a new one.
            if is_contact && !removed {
                self.friend_invite_grant(&acceptor, true).await;
            }
            return;
        }
        // A link I made AFTER ignoring them is a fresh start.
        if self.friend_request_ignored(&acceptor) {
            let mut p = self.prefs.lock();
            if p.friend_requests_ignored.get(&acceptor).is_some_and(|at| issued_at > *at) {
                p.friend_requests_ignored.remove(&acceptor);
            } else {
                return;
            }
        }
        log::info!("friend-invite: acceptance drop opened (from {}) — surfacing prompt", &acceptor[..8]);
        if removed {
            // They answered my link after I removed them: ask me, never re-add on their word (iOS and
            // Android do the same; the handler below drops a removed member's hello).
            if let Some(h) = wire::parse_hello(hello) {
                if let Ok(verify_hex) = self.social.bundle_verification_hex(h.bundle.clone()) {
                    let name = self
                        .social
                        .verify_profile(h.bundle.clone(), h.signed_profile.clone())
                        .unwrap_or_else(|| "Someone".to_string());
                    self.hold_friend_request(PendingRequest { id_hex: acceptor, name, verify_hex, bundle: h.bundle });
                }
            }
            return;
        }
        self.handle_hello_from(None, hello);
        // Friends already (we added each other): no approval tap is coming, so answer now.
        if is_contact {
            self.friend_invite_note_approved(&acceptor).await;
        }
    }

    /// The user approved a connection request (or we were friends already): write the answer for
    /// every link they used.
    pub async fn friend_invite_note_approved(self: &Arc<Self>, account_hex: &str) {
        self.friend_invite_grant(account_hex, false).await;
    }

    /// `again`: also rewrite answers given before.
    async fn friend_invite_grant(self: &Arc<Self>, account_hex: &str, again: bool) {
        use haven_p2p::friend_invite as fi;
        let hex = account_hex.to_lowercase();
        let matches: Vec<(String, String)> = {
            let p = self.prefs.lock();
            p.friend_invites_issued
                .iter()
                .flat_map(|i| i.guests.iter().map(move |g| (i, g)))
                .filter(|(_, g)| g.acceptor_hex == hex && (again || g.granted_at == 0))
                .map(|(i, g)| (i.ticket.clone(), g.slot.clone()))
                .collect()
        };
        if matches.is_empty() {
            return;
        }
        let Some(hello) = self.invite_hello() else { return };
        let mut any = false;
        for (ticket, slot) in matches {
            let Ok(t) = fi::FriendTicket::parse_text(&ticket) else { continue };
            let t = match friend_invite_hex32(&slot) {
                Some(s) => t.for_slot(&s),
                None => t,
            };
            let now = friend_invite_now();
            let blob = fi::invite_grant_wire(&t, fi::blob_expires(now), &hello);
            let key = t.grant_key();
            let mut landed = self
                .relay_host
                .lock()
                .clone()
                .map(|h| h.local_put(key.clone(), blob.clone()))
                .unwrap_or(false);
            for relay in self.active_relay_hexes() {
                landed |= self.invite_put(&relay, &key, &blob).await;
            }
            if landed {
                any = true;
                let mut p = self.prefs.lock();
                for i in p.friend_invites_issued.iter_mut().filter(|i| i.ticket == ticket) {
                    for g in i.guests.iter_mut().filter(|g| g.slot == slot && g.acceptor_hex == hex) {
                        g.granted_at = now;
                    }
                }
                let _ = p.save(&self.paths);
                log::info!("friend-invite: grant parked");
            }
        }
        if any && !again {
            self.push_wake(&hex, None, None, true); // their next poll completes the friendship now
        }
    }
}

/// An in-memory relay for the invite lane's tests, per test thread. It refuses what a real relay
/// refuses (`verify_invite_blob_structure`), and an unknown relay id reads as unreachable.
#[cfg(test)]
pub(crate) mod invite_stub {
    use std::cell::RefCell;
    use std::collections::{BTreeMap, HashMap};

    thread_local! {
        static RELAYS: RefCell<HashMap<String, BTreeMap<String, Vec<u8>>>> = RefCell::new(HashMap::new());
        static GETS: RefCell<Vec<String>> = const { RefCell::new(Vec::new()) };
        /// Seconds the lane's clock runs ahead of the real one.
        pub static SKEW: RefCell<u64> = const { RefCell::new(0) };
    }

    pub fn open(relay: &str) {
        RELAYS.with(|r| {
            r.borrow_mut().entry(relay.to_string()).or_default();
        });
    }
    pub fn unplug(relay: &str) -> BTreeMap<String, Vec<u8>> {
        RELAYS.with(|r| r.borrow_mut().remove(relay)).unwrap_or_default()
    }
    pub fn plug(relay: &str, held: BTreeMap<String, Vec<u8>>) {
        RELAYS.with(|r| r.borrow_mut().insert(relay.to_string(), held));
    }
    pub fn keys(relay: &str) -> Vec<String> {
        RELAYS.with(|r| r.borrow().get(relay).map(|m| m.keys().cloned().collect()).unwrap_or_default())
    }
    pub fn take_gets() -> Vec<String> {
        GETS.with(|g| std::mem::take(&mut *g.borrow_mut()))
    }

    pub fn put(relay: &str, key: &str, blob: &[u8]) -> Option<bool> {
        let hex = |s: &str| super::friend_invite_hex32(s);
        RELAYS.with(|r| {
            let mut r = r.borrow_mut();
            let store = r.get_mut(relay)?;
            let mut it = key.strip_prefix("haven/invite/")?.split('/');
            let (acct, last) = (hex(it.next()?)?, it.next()?);
            let grant = last.ends_with(".grant");
            let token = hex(last.trim_end_matches(".grant"))?;
            let ok = haven_p2p::friend_invite::verify_invite_blob_structure(
                blob, &acct, &token, grant, super::friend_invite_now());
            if ok {
                store.insert(key.to_string(), blob.to_vec());
            }
            Some(ok)
        })
    }
    pub fn get(relay: &str, key: &str) -> Option<Option<Vec<u8>>> {
        RELAYS.with(|r| {
            let r = r.borrow();
            let store = r.get(relay)?;
            GETS.with(|g| g.borrow_mut().push(key.to_string()));
            Some(store.get(key).cloned())
        })
    }
    pub fn list(relay: &str, prefix: &str) -> Option<Vec<String>> {
        RELAYS.with(|r| Some(r.borrow().get(relay)?.keys().filter(|k| k.starts_with(prefix)).cloned().collect()))
    }
}

/// Relay-first media counters for the DEBUG qa dump (e2e step `relayfirst`, docs/QA.md) — Apple
/// `QaMediaStats` / Android `QaStats` parity. Bumps compile to nothing in a release build.
pub mod qa_media {
    use std::sync::atomic::{AtomicU64, Ordering};

    pub static SERVED_DIRECT_FRIEND: AtomicU64 = AtomicU64::new(0);
    pub static SERVED_DIRECT_FRIEND_BYTES: AtomicU64 = AtomicU64::new(0);
    pub static SERVED_DIRECT_OWN: AtomicU64 = AtomicU64::new(0);
    pub static HINTS_SENT: AtomicU64 = AtomicU64::new(0);
    pub static RECEIVED_VIA_RELAY: AtomicU64 = AtomicU64::new(0);
    pub static RECEIVED_VIA_DIRECT: AtomicU64 = AtomicU64::new(0);
    pub static REQUESTS_FROM_FRIENDS: AtomicU64 = AtomicU64::new(0);
    pub static DECLINED: AtomicU64 = AtomicU64::new(0);
    /// Every `/notify` push this device sent (`push_wake`) — the relay-history e2e asserts a resync
    /// adds none of them.
    pub static PUSH_NOTIFY: AtomicU64 = AtomicU64::new(0);
    /// Backup "does this relay hold it?" probes answered with a FULL GET (only a relay that won't
    /// answer HEAD) — the relay-history e2e asserts recovered media is never re-downloaded.
    pub static PROBE_FULL_GETS: AtomicU64 = AtomicU64::new(0);
    /// Relay downloads recorded in the backup ledger as held by the relay they came from.
    pub static HOLDER_MARKED_ON_FETCH: AtomicU64 = AtomicU64::new(0);

    #[inline]
    pub fn bump(counter: &AtomicU64, n: u64) {
        if cfg!(debug_assertions) {
            counter.fetch_add(n, Ordering::Relaxed);
        }
    }

    #[cfg(debug_assertions)]
    pub fn snapshot() -> serde_json::Value {
        let g = |c: &AtomicU64| c.load(Ordering::Relaxed);
        serde_json::json!({
            "served_direct_friend": g(&SERVED_DIRECT_FRIEND),
            "served_direct_friend_bytes": g(&SERVED_DIRECT_FRIEND_BYTES),
            "served_direct_own": g(&SERVED_DIRECT_OWN),
            "relay_hints_sent": g(&HINTS_SENT),
            "received_via_relay": g(&RECEIVED_VIA_RELAY),
            "received_via_direct": g(&RECEIVED_VIA_DIRECT),
            "media_requests_from_friends": g(&REQUESTS_FROM_FRIENDS),
            "serve_declined": g(&DECLINED),
            "push_notify_sent": g(&PUSH_NOTIFY),
            "probe_full_gets": g(&PROBE_FULL_GETS),
            "holder_marked_on_fetch": g(&HOLDER_MARKED_ON_FETCH),
        })
    }
}

#[cfg(test)]
mod companion_tests {
    use super::Engine;

    /// Previews lead, companions only (never the content), each once — every desktop fetch path
    /// walked `media` plus thumbs/posters, so a satellite post's preview was never requested.
    #[test]
    fn small_companions_list_previews_first_and_never_the_content() {
        let media: Vec<String> = [
            "img_a",
            "vid_b",
            "thumb:img_a:img_ta",
            "poster:vid_b:img_pb",
            "preview:img_a:img_va",
            "preview:img_a:img_va",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        assert_eq!(Engine::small_companion_refs(&media), vec!["img_va", "img_ta", "img_pb"]);
        assert!(Engine::small_companion_refs(&["img_a".to_string()]).is_empty());
        assert_eq!(Engine::parse_preview_marker("preview:img_a:img_va"), Some(("img_a", "img_va")));
        assert_eq!(Engine::parse_preview_marker("preview::img_va"), None);
        assert_eq!(Engine::parse_preview_marker("thumb:img_a:img_ta"), None);
    }
}

/// What an in-app host teaches each relay about its siblings: target relay → [(circle, that
/// circle's OTHER relays)]. A circle's relays are those it is configured with that are live now,
/// plus our own hosted relay (`my_hex`, which serves every circle we are in); a circle with a single
/// relay teaches nothing. Per circle — see `teach_sibling_relays`. Apple/Android parity.
pub fn sibling_teach_plan(
    circle_ids: &[String],
    relays_for: impl Fn(&str) -> Vec<String>,
    live: &std::collections::BTreeSet<String>,
    my_hex: &str,
) -> Vec<(String, Vec<(String, Vec<String>)>)> {
    use std::collections::{BTreeMap, BTreeSet};
    let mut by_target: BTreeMap<String, Vec<(String, Vec<String>)>> = BTreeMap::new();
    let circles: BTreeSet<&String> = circle_ids.iter().collect();
    for cid in circles {
        let mut set: BTreeSet<String> =
            relays_for(cid).into_iter().map(|r| r.to_lowercase()).filter(|r| live.contains(r)).collect();
        if my_hex.len() == 64 {
            set.insert(my_hex.to_lowercase());
        }
        if set.len() < 2 {
            continue;
        }
        for target in &set {
            let others: Vec<String> = set.iter().filter(|r| *r != target).cloned().collect();
            by_target.entry(target.clone()).or_default().push((cid.clone(), others));
        }
    }
    by_target.into_iter().collect()
}

#[cfg(test)]
mod multirelay_parity_tests {
    use super::{interface_refresh_due, replace_member_set, sibling_teach_plan};

    /// multirelay: B's second relay is adopted for the shared circle only, so it is taught to A's
    /// relay for C_S — never for C_R (which B was later removed from) or B's private circle.
    #[test]
    fn sibling_teaching_is_per_circle() {
        let (own, ra, rc) = ("b".repeat(64), "a".repeat(64), "c".repeat(64));
        let live: std::collections::BTreeSet<String> = [own.clone(), ra.clone(), rc.clone()].into_iter().collect();
        let circles = vec!["cS".to_string(), "cR".to_string(), "cB".to_string()];
        let relays_for = |c: &str| match c {
            "cS" => vec![ra.clone(), rc.clone()],
            "cR" => vec![ra.clone()],
            _ => vec![],
        };
        let plan: std::collections::HashMap<String, std::collections::HashMap<String, Vec<String>>> =
            sibling_teach_plan(&circles, relays_for, &live, &own)
                .into_iter()
                .map(|(t, l)| (t, l.into_iter().collect()))
                .collect();
        assert_eq!(plan[&ra]["cS"], vec![own.clone(), rc.clone()]);
        assert_eq!(plan[&ra]["cR"], vec![own.clone()]);
        assert!(!plan[&rc].contains_key("cR"), "B's second relay serves no C_R");
        assert_eq!(plan[&rc]["cS"], vec![ra.clone(), own.clone()]);
        assert!(!plan[&own].contains_key("cB"), "a circle with only our relay teaches nothing");
        let dead = "d".repeat(64);
        let only_me: std::collections::BTreeSet<String> = [own.clone()].into_iter().collect();
        assert!(sibling_teach_plan(&circles, |_| vec![dead.clone()], &only_me, &own).is_empty());
    }

    #[test]
    fn a_forced_interface_refresh_may_run_once_a_minute_the_speculative_one_every_five() {
        let t0 = 1_000_000u64;
        assert!(interface_refresh_due(None, t0, false), "never fetched → due");
        assert!(interface_refresh_due(None, t0, true));
        assert!(!interface_refresh_due(Some(t0), t0 + 59_999, true));
        assert!(interface_refresh_due(Some(t0), t0 + 60_000, true), "401 self-heal: 60 s gap");
        assert!(!interface_refresh_due(Some(t0), t0 + 299_999, false));
        assert!(interface_refresh_due(Some(t0), t0 + 300_000, false), "speculative: 5 min gap");
        // A clock that stepped backwards reads as "just fetched" (saturating), never as overdue.
        assert!(!interface_refresh_due(Some(t0), t0 - 5, true));
    }

    #[test]
    fn self_sync_runs_on_its_deadline_or_an_expired_nudge_and_restarts_the_clock() {
        use super::self_sync_schedule;
        // First tick after launch: next_due = 0 → due at once.
        assert_eq!(self_sync_schedule(1_000, 0, 0, 30_000), (true, 31_000));
        // Not due, no nudge → untouched.
        assert_eq!(self_sync_schedule(10_000, 0, 31_000, 30_000), (false, 31_000));
        // An armed nudge that has not expired yet waits…
        assert_eq!(self_sync_schedule(10_000, 12_000, 31_000, 30_000), (false, 31_000));
        // …and fires once it has, restarting the periodic clock.
        assert_eq!(self_sync_schedule(12_000, 12_000, 31_000, 30_000), (true, 42_000));
        // Periodic deadline with an idle-stretched interval.
        assert_eq!(self_sync_schedule(31_000, 0, 31_000, 180_000), (true, 211_000));
    }

    #[test]
    fn a_burst_of_network_mutations_schedules_one_state_write() {
        use super::claim_coalesced_write;
        use std::sync::atomic::{AtomicBool, Ordering};
        let pending = AtomicBool::new(false);
        let claimed = (0..500).filter(|_| claim_coalesced_write(&pending)).count();
        assert_eq!(claimed, 1, "500 inbound frames must cost ONE full export, not 500");
        pending.store(false, Ordering::SeqCst); // the writer takes its snapshot
        assert!(claim_coalesced_write(&pending), "a mutation after the snapshot schedules the next write");
    }

    #[test]
    fn only_a_new_reactivated_or_rewired_relay_announce_is_news() {
        use super::relay_announce_is_news;
        assert!(!relay_announce_is_news(false, false, false), "a plain re-announce must not backfill");
        assert!(relay_announce_is_news(true, false, false));
        assert!(relay_announce_is_news(false, true, false));
        assert!(relay_announce_is_news(false, false, true));
    }

    #[test]
    fn the_replace_set_names_me_and_every_remaining_member_once() {
        let me = "A".repeat(64);
        let dev = "d".repeat(64);
        let accounts = vec!["b".repeat(64), me.to_lowercase()];
        let devices = vec!["C".repeat(64), " ".into(), dev.clone()];
        let got = replace_member_set(&me, &dev, &accounts, &devices);
        assert_eq!(got, vec!["a".repeat(64), "b".repeat(64), "c".repeat(64), dev]);
        // A removed member is simply absent — nothing else in the set speaks for them.
        assert!(!got.contains(&"e".repeat(64)));
    }
}

#[cfg(test)]
mod relay_http_timeout_tests {
    use super::{engine_http_client, http_put_timeout, HTTP_GET_TIMEOUT, HTTP_LIST_TIMEOUT};
    use std::time::{Duration, Instant};

    /// gate-4: a relay that ACCEPTS the connection and never answers held the desktop's mailbox
    /// LIST for ~3 h, wedging the heartbeat and the single-flight self-sync. With a per-request
    /// ceiling the same silent server yields an error (→ `RelayErr::Unreachable`) promptly.
    #[tokio::test]
    async fn silent_relay_frees_the_caller_instead_of_hanging() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        // Accept and hold every connection open without ever writing a byte.
        let _hold = tokio::spawn(async move {
            let mut held = Vec::new();
            while let Ok((s, _)) = listener.accept().await {
                held.push(s);
            }
        });
        let http = engine_http_client();
        let started = Instant::now();
        let out = crate::rt::timeout(
            Duration::from_secs(10),
            http.get(format!("http://{addr}/l/haven%2Fmailbox%2Fdefault"))
                .timeout(Duration::from_millis(300))
                .send(),
        )
        .await
        .expect("a request with a ceiling must not outlive it");
        assert!(out.is_err(), "a silent relay must surface as a transport error");
        assert!(out.unwrap_err().is_timeout());
        assert!(started.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn ceilings_are_bounded_and_scale_with_the_body() {
        assert!(HTTP_LIST_TIMEOUT <= Duration::from_secs(30));
        assert!(HTTP_GET_TIMEOUT <= Duration::from_secs(180));
        assert_eq!(http_put_timeout(0), Duration::from_secs(10), "a marker of one byte doesn't hold anything up");
        assert!(http_put_timeout(64 * 1024) >= Duration::from_secs(30));
        // An 8 MB relay chunk gets a ~1 Mbit/s floor (94 s), never an unbounded wait.
        let chunk = http_put_timeout(8 * 1024 * 1024);
        assert!(chunk >= Duration::from_secs(90) && chunk <= Duration::from_secs(120), "{chunk:?}");
    }
}

#[cfg(test)]
mod page_origin_tests {
    use super::{url_is_origin, vet_interface_document};

    fn o(v: &[&str]) -> Vec<String> { v.iter().map(|s| s.to_string()).collect() }

    #[test]
    fn only_the_exact_front_door_that_served_the_page_matches() {
        let origins = o(&["http://127.0.0.1:45331"]);
        assert!(url_is_origin("http://127.0.0.1:45331", &origins));
        assert!(url_is_origin("  http://127.0.0.1:45331/ ", &origins));
        assert!(url_is_origin("HTTP://127.0.0.1:45331", &origins));
        // Another port, host, scheme, or path under it is a different address.
        assert!(!url_is_origin("http://127.0.0.1:45332", &origins));
        assert!(!url_is_origin("http://localhost:45331", &origins));
        assert!(!url_is_origin("https://127.0.0.1:45331", &origins));
        assert!(!url_is_origin("http://127.0.0.1:45331/x", &origins));
        assert!(!url_is_origin("", &o(&[""])));
        assert!(!url_is_origin("http://127.0.0.1:45331", &[]));
    }

    /// Natively there is no page, so a loopback address in a document is refused for an owner-added
    /// relay too (the web build adds only the page's own origin, see `url_is_origin`).
    #[test]
    fn a_native_engine_still_refuses_loopback_from_a_document() {
        let doc = serde_json::json!({ "urls": ["http://127.0.0.1:45331"] });
        assert!(vet_interface_document(&doc, true).0.is_empty());
        assert!(vet_interface_document(&doc, false).0.is_empty());
    }
}

#[cfg(test)]
mod authored_retry_tests {
    use super::authored_retry_secs;

    /// It used to give up after a little over three minutes, and the next full catch-up could be a day away.
    #[test]
    fn an_upload_is_tried_for_a_day_and_then_left_to_the_daily_catch_up() {
        let waits: Vec<u64> = (0..).map_while(authored_retry_secs).collect();
        assert_eq!(waits[..6], [3, 5, 10, 20, 30, 30]);
        assert!((500..660).contains(&waits.iter().filter(|w| **w < 300).sum::<u64>()), "often for ten minutes");
        assert!(waits[22..].iter().all(|w| *w == 300));
        assert!((86_400..87_000).contains(&waits.iter().sum::<u64>()));
    }
}

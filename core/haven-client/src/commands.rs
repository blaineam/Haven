//! The command surface — what a user interface calls. Each command maps the engine's records into
//! JSON-friendly DTOs. It began as the desktop app's Tauri commands; the ones that need nothing but
//! the engine live here, so the browser build answers the same calls with the same code.
//!
//! Two ways in:
//! * call a command as a plain function (`commands::feed(Eng(&engine), circle_id)`);
//! * [`dispatch`] by name with a JSON argument object, the way a UI's `invoke(name, args)` does —
//!   argument keys are the parameter names in camelCase, exactly as Tauri mapped them.

use std::ops::Deref;
use std::sync::Arc;

use base64::Engine as _;
use haven_ffi::{FeedItemFfi, TrackRefFfi};
use serde::{Deserialize, Serialize};

use crate::engine::{Engine, DEFAULT_CIRCLE};
use crate::store::Profile;

/// The engine a command runs against. A cheap `Copy` handle, so commands can pass it on freely.
#[derive(Clone, Copy)]
pub struct Eng<'a>(pub &'a Arc<Engine>);

impl Deref for Eng<'_> {
    type Target = Arc<Engine>;
    fn deref(&self) -> &Arc<Engine> {
        self.0
    }
}

pub type R<T> = Result<T, String>;

/// Why a [`dispatch`] did not produce a value.
#[derive(Debug, PartialEq, Eq)]
pub enum DispatchError {
    /// No shared command has this name (the host may have one of its own).
    Unknown,
    /// An argument was missing or had the wrong shape.
    BadArgs(String),
    /// The command ran and reported an error.
    Failed(String),
}

impl std::fmt::Display for DispatchError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DispatchError::Unknown => write!(f, "unknown command"),
            DispatchError::BadArgs(m) | DispatchError::Failed(m) => write!(f, "{m}"),
        }
    }
}

/// `circle_id` → `circleId`: the key a UI sends for a parameter.
fn camel(name: &str) -> String {
    let mut out = String::with_capacity(name.len());
    let mut upper = false;
    for c in name.chars() {
        if c == '_' {
            upper = true;
        } else if upper {
            out.extend(c.to_uppercase());
            upper = false;
        } else {
            out.push(c);
        }
    }
    out
}

/// One argument out of the call's JSON object. A missing key reads as `null`, so an `Option`
/// parameter may simply be left out.
#[doc(hidden)]
pub fn arg<T: serde::de::DeserializeOwned>(args: &serde_json::Value, name: &str) -> Result<T, DispatchError> {
    let v = args.get(camel(name)).or_else(|| args.get(name)).cloned().unwrap_or(serde_json::Value::Null);
    serde_json::from_value(v).map_err(|e| DispatchError::BadArgs(format!("invalid args `{}`: {e}", camel(name))))
}

/// A command's return value on its way to JSON. `Result<T, String>` becomes the value or a
/// failure; anything else is serialized as it is. Two traits so the impls do not overlap: called as
/// `Out(x).into_json()`, the by-value impl for `Out<Result<..>>` is found first, and only when it
/// does not apply does the compiler auto-reference and find the general one. (Calling it on
/// `&Out(x)` would pick the general impl for a `Result` too and serialize `{"Err": …}` as data.)
#[doc(hidden)]
pub struct Out<T>(pub T);

#[doc(hidden)]
pub trait OutResult {
    fn into_json(self) -> Result<serde_json::Value, DispatchError>;
}

impl<T: Serialize> OutResult for Out<Result<T, String>> {
    fn into_json(self) -> Result<serde_json::Value, DispatchError> {
        match self.0 {
            Ok(v) => serde_json::to_value(v).map_err(|e| DispatchError::Failed(e.to_string())),
            Err(e) => Err(DispatchError::Failed(e)),
        }
    }
}

#[doc(hidden)]
pub trait OutValue {
    fn into_json(self) -> Result<serde_json::Value, DispatchError>;
}

impl<T: Serialize> OutValue for &Out<T> {
    fn into_json(self) -> Result<serde_json::Value, DispatchError> {
        serde_json::to_value(&self.0).map_err(|e| DispatchError::Failed(e.to_string()))
    }
}

/// Defines every command as an ordinary function AND builds [`dispatch`] / [`NAMES`] from the same
/// list, so a command cannot exist without being reachable by name.
macro_rules! commands {
    // Done: emit the dispatcher. (`$e`/`$a` are the dispatcher's `engine`/`args` parameters, threaded
    // through every step so the arms and the signature agree on the same hygienic names.)
    (@munch ($e:ident $a:ident) [$($arms:tt)*] [$($names:expr,)*]) => {
        /// Every shared command's name.
        pub const NAMES: &[&str] = &[$($names,)*];

        /// Run a command by name. `args` is the call's JSON object (camelCase keys).
        pub async fn dispatch($e: Eng<'_>, name: &str, $a: &serde_json::Value) -> Result<serde_json::Value, DispatchError> {
            match name {
                $($arms)*
                _ => Err(DispatchError::Unknown),
            }
        }
    };
    // An async command.
    (@munch ($e:ident $a:ident) [$($arms:tt)*] [$($names:expr,)*]
        $(#[$meta:meta])*
        pub async fn $name:ident ( $eng:ident : $engty:ty $(, $arg:ident : $ty:ty)* $(,)? ) $(-> $ret:ty)? $body:block
        $($rest:tt)*
    ) => {
        $(#[$meta])*
        pub async fn $name ( $eng : $engty $(, $arg : $ty)* ) $(-> $ret)? $body
        commands!(@munch ($e $a)
            [$($arms)* stringify!($name) => {
                $(let $arg: $ty = arg($a, stringify!($arg))?;)*
                #[allow(clippy::let_unit_value)]
                let out = $name($e $(, $arg)*).await;
                Out(out).into_json()
            }]
            [$($names,)* stringify!($name),]
            $($rest)*);
    };
    // A synchronous command.
    (@munch ($e:ident $a:ident) [$($arms:tt)*] [$($names:expr,)*]
        $(#[$meta:meta])*
        pub fn $name:ident ( $eng:ident : $engty:ty $(, $arg:ident : $ty:ty)* $(,)? ) $(-> $ret:ty)? $body:block
        $($rest:tt)*
    ) => {
        $(#[$meta])*
        pub fn $name ( $eng : $engty $(, $arg : $ty)* ) $(-> $ret)? $body
        commands!(@munch ($e $a)
            [$($arms)* stringify!($name) => {
                $(let $arg: $ty = arg($a, stringify!($arg))?;)*
                #[allow(clippy::let_unit_value)]
                let out = $name($e $(, $arg)*);
                Out(out).into_json()
            }]
            [$($names,)* stringify!($name),]
            $($rest)*);
    };
    ($($all:tt)*) => { commands!(@munch (engine args) [] [] $($all)*); };
}

#[derive(Serialize)]
pub struct ReactionDto {
    pub emoji: String,
    pub count: u32,
    pub mine: bool,
    pub authors: Vec<String>,
}

#[derive(Serialize)]
pub struct TrackDto {
    pub catalog_id: String,
    pub title: String,
    pub artist: String,
    pub artwork_url: String,
    pub duration_ms: u64,
}

#[derive(Serialize)]
pub struct CommentDto {
    pub id: String,
    pub author_short: String,
    pub author_name: String,
    pub is_me: bool,
    pub created_at: u64,
    pub body: String,
    pub media: Vec<String>,
    pub edited: bool,
    pub unsent: bool,
    pub reactions: Vec<ReactionDto>,
}

#[derive(Serialize)]
pub struct FeedItemDto {
    pub id: String,
    pub author_short: String,
    pub author_name: String,
    pub is_me: bool,
    pub created_at: u64,
    pub body: String,
    pub media: Vec<String>,
    pub music: Option<TrackDto>,
    pub edited: bool,
    pub unsent: bool,
    pub story: bool,
    pub mute_video: bool,
    pub comments: Vec<CommentDto>,
    pub reactions: Vec<ReactionDto>,
}

#[derive(Serialize)]
pub struct CircleDto {
    pub id: String,
    pub name: String,
    pub member_count: u32,
}

#[derive(Serialize)]
pub struct ContactDto {
    pub id_hex: String,
    pub name: String,
    pub verify_hex: String,
    pub emoji: String,
    pub avatar: String,
    pub bio: String,
    pub link: String,
}

#[derive(Serialize)]
pub struct PendingDto {
    pub id_hex: String,
    pub name: String,
    pub verify_hex: String,
}

#[derive(Serialize)]
pub struct BootstrapDto {
    pub node_id_hex: String,
    pub invite_uri: String,
    pub invite_link: String,
    pub profile: Profile,
    pub started: bool,
}

#[derive(Serialize)]
pub struct RelayStatusDto {
    pub hosting: bool,
    pub has_relay: bool,
    pub relay_active: bool,
    pub internet_active: bool,
    pub started: bool,
    pub relay_link: Option<String>,
    /// Live free/named media (or path-proxy) public URL while hosting.
    pub live_media_url: Option<String>,
    /// Live free DERP trycloudflare when dual-tunnel fallback is active (else null — fabric
    /// shares `live_media_url` via the path proxy).
    pub live_derp_url: Option<String>,
    /// True when one cloudflared targets the path proxy (:8675) for media+DERP.
    pub path_routed: bool,
}

#[derive(Serialize)]
pub struct DmThreadDto {
    pub circle_id: String,
    pub name: String,
    pub last_body: String,
    pub last_at: u64,
    /// Total members (me + others). > 2 ⇒ a group DM (UI shows sender names on incoming messages).
    pub member_count: u32,
    /// Inbound messages newer than this thread's read watermark (the row/pin badge count).
    pub unread: u32,
}

#[derive(Deserialize)]
pub struct TrackInput {
    pub catalog_id: String,
    pub title: String,
    pub artist: String,
    #[serde(default)]
    pub artwork_url: String,
    #[serde(default)]
    pub duration_ms: u64,
}

impl TrackInput {
    fn into_ffi(self) -> TrackRefFfi {
        TrackRefFfi {
            catalog_id: self.catalog_id,
            title: self.title,
            artist: self.artist,
            artwork_url: self.artwork_url,
            duration_ms: self.duration_ms,
        }
    }
}

pub fn track_dto(t: TrackRefFfi) -> TrackDto {
    TrackDto {
        catalog_id: t.catalog_id,
        title: t.title,
        artist: t.artist,
        artwork_url: t.artwork_url,
        duration_ms: t.duration_ms,
    }
}

pub fn reaction_dto(r: haven_ffi::ReactionFfi) -> ReactionDto {
    ReactionDto { emoji: r.emoji, count: r.count, mine: r.mine, authors: r.authors }
}

pub fn feed_item_dto(engine: &Engine, it: FeedItemFfi) -> FeedItemDto {
    FeedItemDto {
        author_name: if it.is_me { "You".to_string() } else { engine.display_name(&it.author_short) },
        id: it.id,
        author_short: it.author_short,
        is_me: it.is_me,
        created_at: it.created_at,
        body: it.body,
        media: it.media,
        music: it.music.map(track_dto),
        edited: it.edited,
        unsent: it.unsent,
        story: it.story,
        mute_video: it.mute_video,
        comments: it
            .comments
            .into_iter()
            .map(|c| CommentDto {
                author_name: if c.is_me { "You".to_string() } else { engine.display_name(&c.author_short) },
                id: c.id,
                author_short: c.author_short,
                is_me: c.is_me,
                created_at: c.created_at,
                body: c.body,
                media: c.media,
                edited: c.edited,
                unsent: c.unsent,
                reactions: c.reactions.into_iter().map(reaction_dto).collect(),
            })
            .collect(),
        reactions: it.reactions.into_iter().map(reaction_dto).collect(),
    }
}

// ---- identity / lifecycle ----------------------------------------------------------------





















// ---- circles -----------------------------------------------------------------------------





/// An upgrade offer awaiting a decision. `from_name` is resolved here so the banner can NAME whoever
/// is claiming the circle — the one thing the user needs to judge a claim nothing can verify.
#[derive(Serialize)]
pub struct CircleUpgradeOfferDto {
    pub legacy_circle_id: String,
    pub new_circle_id: String,
    /// Who is claiming the circle — full node hex + the resolved display name for the banner.
    pub from_hex: String,
    pub from_name: String,
    pub name: String,
    /// True when I authored this offer — no confirmation needed.
    pub mine: bool,
}





















// ---- feed / authoring --------------------------------------------------------------------













// Interactions get the same empty-circle normalization as `post` — without it an empty
// `circleId` makes the core's author() return Err("unknown circle"), which the engine's
// `if let Ok(env)` swallows with no store, no broadcast, and no log.










// ---- reports (decentralized moderation) ----------------------------------------------------

#[derive(Serialize)]
pub struct ReportDto {
    pub id: String,
    /// Who filed it — full node hex + resolved display name for the banner.
    pub reporter: String,
    pub reporter_name: String,
    /// The reported event id.
    pub target: String,
    /// The reported event's author — FULL node hex, usable directly for block/remove.
    pub author: String,
    pub reason: String,
    pub comment: String,
    pub created_at: u64,
}





// ---- DMs ---------------------------------------------------------------------------------









// ---- Activity (the bell) -----------------------------------------------------------------

#[derive(Serialize)]
pub struct ActivityDto {
    pub rows: Vec<crate::engine::ActivityRow>,
    /// "Seen up to" watermark (unix ms) — rows newer than this are unread.
    pub seen_at: u64,
}



















/// Device-local privacy / media prefs (Apple/Android parity). Not self-synced.
#[derive(serde::Serialize, serde::Deserialize)]
pub struct PrivacyPrefsDto {
    pub notification_detail: String,
    pub super_data_saver: bool,
    pub send_original: bool,
}





// ---- low data mode (docs/SATELLITE-DESIGN.md §5) -------------------------------------------------
//
// The desktop backend links `haven-p2p` directly, so it reaches the SAME policy table the iPhone and
// Android clients reach over UniFFI — no mirror to keep in step here.
//
// What desktop does NOT have is Apple's `NWPath.isUltraConstrained` or Android's
// `NET_CAPABILITY_NOT_BANDWIDTH_CONSTRAINED`. Tauri runs on three OSes whose metered-network APIs
// disagree, and a laptop on Ethernet is the common case, so detection here is the user's preference
// rather than the network's opinion. That is an honest limitation, not a stub: a desktop on a phone
// hotspot or a satellite terminal is a real scenario, and the switch covers it.

/// The low-data preference, as chosen by the user. Mirrors `LowDataMonitor.Preference` on the
/// mobile clients, minus `automatic` — there is nothing to automate from without a path monitor.
#[derive(serde::Serialize, serde::Deserialize)]
pub struct LowDataDto {
    /// `"normal"`, `"low"` or `"ultra"` — the constraint currently in force.
    pub level: String,
    /// True when anything is being held back.
    pub active: bool,
    /// One line for the UI.
    pub description: String,
}

pub fn level_of(name: &str) -> haven_p2p::transport::LinkConstraint {
    match name {
        "ultra" => haven_p2p::transport::LinkConstraint::Ultra,
        "low" => haven_p2p::transport::LinkConstraint::Low,
        _ => haven_p2p::transport::LinkConstraint::Normal,
    }
}







// ---- multi-device roster ----------------------------------------------------------------

#[derive(serde::Serialize)]
pub struct DeviceRosterDto {
    pub enabled: bool,
    pub this_device_authorized: bool,
    pub devices: Vec<crate::roster::RosterDeviceDto>,
}











// ---- seedless enrollment (seed-drop S4) ---------------------------------------------------

#[derive(serde::Serialize)]
pub struct SeedlessStatusDto {
    /// This device holds no account seed (runs seedless).
    pub seedless: bool,
    /// The enroll grant has been accepted — fully credentialed + operational.
    pub linked: bool,
    /// Still waiting on a grant (a scanned ticket, no credential yet).
    pub linking: bool,
}







#[derive(serde::Serialize)]
pub struct EnrollRequestDto {
    pub device_hex: String,
    pub name: String,
}











/// Delete every locally-stored media blob no post, message, comment or scheduled send references
/// anymore (Settings ▸ Advanced ▸ Storage). Returns what was freed so the UI can show it.
#[derive(Serialize)]
pub struct MediaCleanupDto {
    pub bytes: u64,
    pub files: usize,
}



// ---- #1 size-sorted cleanup screen -------------------------------------------------------

/// One row of the "Manage media" screen (see engine::MediaRow). `reference` is the on-disk storage
/// name — the handle for pin/delete/download.
#[derive(Serialize)]
pub struct MediaInventoryRowDto {
    pub reference: String,
    pub bytes: u64,
    pub mtime_ms: u64,
    pub kind: String,
    pub circle_name: String,
    pub snippet: Option<String>,
    pub is_orphan: bool,
    pub is_pinned: bool,
}





// ---- Re-optimize media I already shared --------------------------------------------------
//
// Design: `reoptimize.rs` (and `apple/HavenApp/MediaReoptimize.swift`, which is the spec). The
// WebView drives the batch because the WebView IS the encoder; these commands are the engine half.
// STILLS ONLY on this platform — see the module header.

#[derive(Serialize)]
pub struct ReoptimizeCandidateDto {
    pub reference: String,
    pub circle_id: String,
    pub bytes: u64,
    pub width: u32,
    pub height: u32,
    pub format: String,
    pub reason: String,
    pub first_shared_ms: u64,
    pub legacy_by_age: bool,
}

#[derive(Serialize)]
pub struct ReoptimizeScanDto {
    pub candidates: Vec<ReoptimizeCandidateDto>,
    /// My own video/audio above target that this platform deliberately will not re-encode.
    pub videos_above_target: usize,
    pub video_bytes: u64,
    /// So the UI never hard-codes the batch size the engine actually enforces.
    pub batch_limit: usize,
}



#[derive(Serialize)]
pub struct ReoptimizeTargetDto {
    pub circle_id: String,
    pub event_id: String,
    pub media: Vec<String>,
}











// ---- #2 device pin ("keep on this device") ----------------------------------------------







// ---- Kept stories (held on my profile past the 24h story window) ------------------------





// ---- #3 evicted placeholder + on-demand download ----------------------------------------













// ---- #4 local media limits (age/size caps) ----------------------------------------------

#[derive(Serialize)]
pub struct MediaLimitsDto {
    pub days: u32,
    pub gb: u32,
}







// ---- connect / contacts ------------------------------------------------------------------



















// ---- relay / mailbox ---------------------------------------------------------------------







/// Public HTTPS front door + optional Cloudflare tunnel token (custom domain with bundled cloudflared).
#[derive(serde::Serialize)]
pub struct RelayPublicSettingsDto {
    pub public_url: String,
    pub tunnel_token: String,
    pub auto_tunnel: bool,
    /// `"auto"` | `"manual"` | `"bundled"` — manual = announce-only (operator runs tunnel).
    pub front_door: String,
    /// Optional dedicated DERP fabric public URL (sibling host / path-routed `:3340`).
    pub derp_url: String,
}





#[derive(Serialize)]
pub struct RelayMediaLimitsDto {
    pub max_age_days: u32,
    pub max_bytes: u64,
}





/// A circle's standing on web devices, for its settings screen.
#[derive(Serialize)]
pub struct CircleWebAccessDto {
    /// The circle's answer: web devices get its keys only when true.
    pub allowed: bool,
    /// My account's own position.
    pub mine: bool,
    /// This device can state a position (it holds the account seed).
    pub can_sign: bool,
    /// Decided by the circle's admins (a creator-bound circle) rather than by every member.
    pub decided_by_admins: bool,
    /// My position counts toward the answer.
    pub i_decide: bool,
    /// Where everyone has to agree: the accounts (hex) that have not said yes.
    pub waiting_on: Vec<String>,
    /// This device is itself a web device.
    pub this_is_web: bool,
}

/// A relay the owner is asked about once: an upgrade could not tell how it was added and its name
/// resolves to a private or tailnet address.
#[derive(Serialize)]
pub struct RelayDecisionDto {
    pub hex: String,
    pub name: String,
}

/// The legacy request-signature switch of the relay THIS device hosts.
#[derive(Serialize)]
pub struct LegacyAuthDto {
    /// This build can host a relay at all (a browser tab cannot).
    pub available: bool,
    /// Whether the older request signature is accepted right now (the owner's choice, else the default).
    pub accepted: bool,
    /// The owner's explicit choice; `None` = they never touched the switch (the default decides).
    pub explicit: Option<bool>,
}

#[derive(Serialize)]
pub struct WebAccessDto {
    /// This build ships the web client, so its relay CAN serve it.
    pub available: bool,
    /// The operator turned it on.
    pub enabled: bool,
}

#[derive(Serialize)]
pub struct AutostartDto {
    pub login_item: bool,
    pub host_on_launch: bool,
}







#[derive(Serialize)]
pub struct RelayDto {
    pub node_hex: String,
    pub name: String,
    pub active: bool,
    pub is_s3: bool,
    pub is_default: bool,
    pub reachable: bool,
    pub hosted: bool,
}

























// ---- media -------------------------------------------------------------------------------









/// Extensions the drop path will read back. Anything else is not media and is refused here rather
/// than in JS, so this command can never be turned into a general "read any file" primitive.
pub const DROP_VIDEO_EXTS: &[&str] = &["mp4", "mov", "m4v", "webm", "avi", "mkv", "3gp"];
pub const DROP_IMAGE_EXTS: &[&str] =
    &["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "bmp", "tif", "tiff"];









// ---- scheduled messages ------------------------------------------------------------------

#[derive(Serialize)]
pub struct ScheduledDto {
    pub id: String,
    pub kind: String,
    pub circle_id: String,
    pub body: String,
    pub media_count: usize,
    pub has_music: bool,
    pub send_at_ms: u64,
}







// ---- BYO S3 mailbox ----------------------------------------------------------------------

#[derive(Serialize)]
pub struct S3StatusDto {
    pub configured: bool,
    pub endpoint: String,
    pub bucket: String,
    pub region: String,
    pub access_key: String,
    pub prefix: String,
}







// ---- calls (signaling; the WebRTC mesh runs in the WebView) ------------------------------















// ---- multi-identity ----------------------------------------------------------------------

#[derive(Serialize)]
pub struct IdentityDto {
    pub node_hex: String,
    pub label: String,
    pub active: bool,
}







/// Decode a 32-byte seed from a `haven-seed:<base64>` transfer code (from any client) OR a raw
/// base64 seed, in any base64 variant — so a code copied/scanned from a phone just works.
pub fn decode_seed(input: &str) -> R<[u8; 32]> {
    let s = input.trim();
    let s = s.strip_prefix("haven-seed:").unwrap_or(s).trim();
    use base64::engine::general_purpose as b64;
    let raw = b64::STANDARD
        .decode(s)
        .or_else(|_| b64::URL_SAFE.decode(s))
        .or_else(|_| b64::STANDARD_NO_PAD.decode(s))
        .or_else(|_| b64::URL_SAFE_NO_PAD.decode(s))
        .map_err(|e| format!("bad seed base64: {e}"))?;
    raw.try_into().map_err(|_| "seed is not 32 bytes".to_string())
}

// ---- first-run onboarding ----------------------------------------------------------------
//
// The GUI no longer auto-mints an identity on a fresh install (parity with iOS/Android, which
// both show a welcome screen first). On first launch the backend builds NO engine; the frontend
// calls `needs_onboarding` and shows Create / Link. Both paths persist the chosen seed and then
// `app.restart()` — the relaunch loads the now-present identity through the normal startup path.





/// Persist `seed` as the first (active, legacy-root) identity, mirroring the legacy `master-seed`.
pub fn save_first_identity(seed: [u8; 32]) -> R<()> {
    let base = crate::store::Paths::resolve().map_err(|e| e.to_string())?;
    let hex = haven_ffi::Account::from_seed(seed.to_vec())
        .map_err(|e| format!("derive node id: {e}"))?
        .node_id_hex();
    crate::store::save_identity_seed(&hex, &seed).map_err(|e| e.to_string())?;
    let mut ids = crate::store::Identities::load(&base);
    ids.add(&hex, "Identity 1");
    ids.save(&base).map_err(|e| e.to_string())?;
    crate::store::save_seed(&seed).map_err(|e| e.to_string())?;
    Ok(())
}











// ---- Instagram archive import ---------------------------------------------------------------
//
// Five thin commands over `igimport`, which owns the whole job: the run lives on its own thread,
// survives the sheet being closed and the app being quit, and pushes progress on `haven:import`.
// Nothing here blocks — `instagram_read` and `instagram_run` both return the moment the work is
// handed off.







/// The numeric track id in an iTunes URL: `?i=123` for a track within an album, else the trailing
/// `/id123`. Returns None for anything that is not an iTunes link (a pasted Spotify URL, say).
pub fn itunes_track_id(url: &str) -> Option<String> {
    if !url.contains("music.apple.com") && !url.contains("itunes.apple.com") {
        return None;
    }
    if let Some(rest) = url.split("?i=").nth(1) {
        let id: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
        if !id.is_empty() {
            return Some(id);
        }
    }
    let tail = url.split("/id").last()?;
    let id: String = tail.chars().take_while(|c| c.is_ascii_digit()).collect();
    if id.is_empty() { None } else { Some(id) }
}

// ---- Song picker -----------------------------------------------------------------------------
//
// `songsuggest` has carried a full iTunes-backed search and a caption-driven suggester since the
// importer needed one — and NONE of it was exposed to the frontend, so the desktop picker was three
// text boxes asking the user to type a title, an artist and paste a link by hand. Apple and Android
// both have real pickers; this is the wiring that was simply never done.

#[derive(Serialize)]
pub struct SongDto {
    pub catalog_id: String,
    pub title: String,
    pub artist: String,
    pub artwork_url: String,
    pub duration_ms: u64,
    /// Thirty-second clip for audition-before-attach. Empty when iTunes offers none.
    pub preview_url: String,
}

















// ---- misc --------------------------------------------------------------------------------

/// One custom emoji of a circle (see `haven_p2p::emoji`): the UI draws `content_ref` as an image
/// wherever it finds `token` (`:name#ref8:`) in a body or a reaction.
#[derive(Serialize)]
pub struct CircleEmojiDto {
    pub name: String,
    pub content_ref: String,
    pub animated: bool,
    pub w: u32,
    pub h: u32,
    pub bytes: u64,
    pub author: String,
    pub token: String,
    pub is_me: bool,
}

fn decode_b64(data_base64: &str) -> R<Vec<u8>> {
    base64::engine::general_purpose::STANDARD
        .decode(data_base64.trim())
        .map_err(|e| format!("bad base64: {e}"))
}

/// What the core says an image file is — the UI never sniffs bytes itself.
#[derive(Serialize)]
pub struct ImageSniffDto {
    pub format: String,
    pub w: u32,
    pub h: u32,
    pub animated: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AnimatedPictureDto {
    pub animated: bool,
    /// Over the limit whatever is done.
    pub too_large: bool,
    pub bytes: u64,
    pub data_base64: Option<String>,
}

async fn smaller_animation(bytes: Vec<u8>, high_quality: bool, most: usize) -> haven_anim::Done {
    let options = if high_quality { haven_anim::Options::fine(most) } else { haven_anim::Options::usual(most) };
    #[cfg(not(target_arch = "wasm32"))]
    return crate::rt::spawn_blocking(move || haven_anim::prepare(bytes, options)).await.unwrap_or(haven_anim::Done::Still);
    // A tab has one thread: a picture at a time, and the page gets its turn in between.
    #[cfg(target_arch = "wasm32")]
    {
        let mut job = haven_anim::Job::new(bytes, options);
        let mut since = web_time::Instant::now();
        loop {
            if let Some(done) = job.step() { return done; }
            if since.elapsed().as_millis() > 40 {
                crate::rt::sleep(std::time::Duration::from_millis(1)).await;
                since = web_time::Instant::now();
            }
        }
    }
}

#[derive(Serialize)]
pub struct StagedGifDto {
    #[serde(rename = "ref")]
    pub reference: String,
    pub animated: bool,
    pub bytes: u64,
}

/// One relay-pack emoji (verified; the image is fetched separately by `relay_emoji_image`).
#[derive(Serialize)]
pub struct RelayEmojiDto {
    pub name: String,
    pub content_ref: String,
    pub animated: bool,
    pub w: u32,
    pub h: u32,
    pub bytes: u64,
    pub token: String,
    /// The image was fetched and hashed to its ref; until then (or if it failed) it is not drawn.
    pub image_ok: bool,
}

#[derive(Serialize)]
pub struct RelayEmojiPackDto {
    pub relay: String,
    pub id: String,
    pub name: String,
    pub rev: u64,
    pub trusted: bool,
    pub verified: bool,
    pub rejected: u32,
    pub emoji: Vec<RelayEmojiDto>,
}

fn relay_pack_dtos(packs: Vec<crate::relayemoji::PackRec>) -> Vec<RelayEmojiPackDto> {
    packs
        .into_iter()
        .map(|p| RelayEmojiPackDto {
            relay: p.relay,
            id: p.id,
            name: p.name,
            rev: p.rev,
            trusted: p.trusted,
            verified: p.verified,
            rejected: p.rejected,
            emoji: p
                .entries
                .into_iter()
                .map(|e| RelayEmojiDto { name: e.name, content_ref: e.content_ref, animated: e.animated, w: e.w, h: e.h, bytes: e.bytes, token: e.token, image_ok: e.image_ok })
                .collect(),
        })
        .collect()
}

commands! {

pub fn bootstrap(engine: Eng) -> BootstrapDto {
    BootstrapDto {
        node_id_hex: engine.node_id_hex(),
        invite_uri: engine.invite_uri(),
        invite_link: engine.invite_link("haven.is"),
        profile: engine.get_profile(),
        started: engine.started(),
    }
}

/// Repair an account that was imported into twice. Idempotent and a no-op when nothing is
/// duplicated; the UI calls it once per session on the first non-empty feed.
pub fn sweep_duplicate_imports(engine: Eng, circle_id: String) -> usize {
    engine.sweep_duplicate_imports(&circle_id)
}

/// "Send me the page of your history before this timestamp" — the ask half of lazy history. The UI
/// calls it when the reader reaches the oldest post it holds.
pub fn request_older_history(engine: Eng, circle_id: String, oldest_created_at: u64) {
    engine.request_older_history(circle_id, oldest_created_at);
}

/// Settings ▸ Devices ▸ "Load history from your relays" (engine::relayhistory): start / cancel /
/// dismiss the deep relay pass, and read its progress + summary.
pub fn relay_history_start(engine: Eng) -> bool {
    engine.relay_history_start()
}

pub fn relay_history_cancel(engine: Eng) {
    engine.relay_history_cancel();
}

pub fn relay_history_dismiss(engine: Eng) {
    engine.relay_history_dismiss();
}

pub fn relay_history_status(engine: Eng) -> serde_json::Value {
    engine.relay_history_status()
}

/// The history hand-off from my other devices (engine::historyhandoff): where it stands, "the
/// reader reached the end of the feed, allow the next pages", and "stop waiting, read the relays".
pub fn history_status(engine: Eng) -> serde_json::Value {
    engine.history_status()
}

pub fn history_more(engine: Eng) -> bool {
    engine.history_more()
}

pub fn history_use_relays(engine: Eng) {
    engine.history_use_relays();
}

pub fn get_profile(engine: Eng) -> Profile {
    engine.get_profile()
}

pub fn set_profile(engine: Eng, name: String, bio: String, link: String, emoji: String, avatar: String) {
    engine.set_profile(Profile { name, bio, link, emoji, avatar });
}

pub fn circles(engine: Eng) -> Vec<CircleDto> {
    engine
        .feed_circles()
        .into_iter()
        .map(|c| CircleDto { id: c.id, name: c.name, member_count: c.member_count })
        .collect()
}

pub fn create_circle(engine: Eng, name: String) -> String {
    engine.create_circle(name)
}

/// Upgrade offers on this circle I haven't followed. Every competing offer is returned: two people
/// can both claim a legacy circle, and nothing can settle it — so the UI shows them all and the
/// person picks. Never auto-followed.
pub fn pending_circle_upgrades(engine: Eng, circle_id: String) -> Vec<CircleUpgradeOfferDto> {
    engine
        .pending_circle_upgrades(circle_id)
        .into_iter()
        .map(|o| CircleUpgradeOfferDto {
            from_name: engine.display_name(&o.from_hex),
            legacy_circle_id: o.legacy_circle_id,
            new_circle_id: o.new_circle_id,
            from_hex: o.from_hex,
            name: o.name,
            mine: o.mine,
        })
        .collect()
}

/// Whether the "upgrade this circle" action belongs on this circle — a shared one I made, not yet
/// offered. The created-here set is device-local, so only the engine can answer it.
pub fn can_offer_circle_upgrade(engine: Eng, circle_id: String) -> bool {
    engine.can_offer_circle_upgrade(circle_id)
}

/// Offer to carry a circle I made onto its replacement. Returns the replacement's id.
pub fn upgrade_circle(engine: Eng, circle_id: String) -> Option<String> {
    engine.upgrade_circle(circle_id)
}

/// Follow someone's offer — only ever from an explicit click on a banner that named them.
pub fn accept_circle_upgrade(engine: Eng, circle_id: String, new_circle_id: String) -> bool {
    engine.accept_circle_upgrade(circle_id, new_circle_id)
}

pub fn rename_circle(engine: Eng, id: String, name: String) {
    engine.rename_circle(id, name);
}

pub fn leave_circle(engine: Eng, id: String) {
    engine.leave_circle(id);
}

pub fn add_to_circle(engine: Eng, circle_id: String, contact_id_hex: String) {
    engine.add_to_circle(circle_id, contact_id_hex);
}

pub fn remove_from_circle(engine: Eng, circle_id: String, contact_id_hex: String) {
    engine.remove_from_circle(circle_id, contact_id_hex);
}

/// Switch-Flip 1.0.7 §2: promote a member to circle admin (creator/admin only). Returns whether the
/// grant was authored — false if this device isn't authorized to delegate.
pub fn grant_circle_admin(engine: Eng, circle_id: String, admin_hex: String) -> bool {
    engine.grant_circle_admin(circle_id, admin_hex)
}

/// Where a circle stands on web devices (browsers linked to a member's account).
pub fn circle_web_access(engine: Eng, circle_id: String) -> CircleWebAccessDto {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    let s = engine.circle_web_access(&cid);
    CircleWebAccessDto {
        allowed: s.allowed,
        mine: s.mine,
        can_sign: s.can_sign,
        decided_by_admins: s.decided_by_admins,
        i_decide: s.i_decide,
        waiting_on: s.waiting_on,
        this_is_web: engine.is_web_device(),
    }
}

/// State my account's position on web devices in a circle. False when this device cannot (a linked
/// device, and so every browser, holds no account key).
pub fn set_circle_web_access(engine: Eng, circle_id: String, allow: bool) -> bool {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.set_circle_web_access(cid, allow)
}

/// BROWSER: the key to subscribe to push with, or `None` when Web Push is not available (the push
/// worker has none configured, is unreachable, or this is not a linked browser).
pub async fn web_push_key(engine: Eng<'_>) -> Option<String> {
    engine.web_push_key().await
}

/// BROWSER: file this browser's push endpoint under its account, so it is rung when its tab is
/// closed. The push carries no content. Repeat on every visit — a registration lapses.
pub async fn web_push_register(engine: Eng<'_>, endpoint: String) -> R<()> {
    engine.web_push_register(endpoint).await
}

/// BROWSER: notifications turned off. Ask the push worker to forget this browser's endpoint now
/// (signed with this browser's device key); the page also unsubscribes locally.
pub async fn web_push_unregister(engine: Eng<'_>, endpoint: String) -> R<()> {
    engine.web_push_unregister(endpoint).await
}

/// The current admin accounts (node hex) of a circle — the creator plus creator-delegated admins.
pub fn circle_admins(engine: Eng, circle_id: String) -> Vec<String> {
    engine.circle_admins(&circle_id)
}

pub fn feed(engine: Eng, circle_id: String) -> Vec<FeedItemDto> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.maybe_purge_expired_media(&cid); // feed refresh = the purge hook (throttled, off-thread)
    engine.enforce_web_media_budget(); // a browser's media cache is memory: keep it bounded (throttled)
    engine.feed(&cid).into_iter().map(|it| feed_item_dto(&engine, it)).collect()
}

/// Media refs flagged sensitive by any member of this circle — the frontend blurs these until the
/// viewer reveals them. We only ever read the federated set; desktop authors no flags.
pub fn sensitive_refs(engine: Eng, circle_id: String) -> Vec<String> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.sensitive_refs(&cid)
}

pub fn post(engine: Eng, circle_id: String, body: String, media: Vec<String>, music: Option<TrackInput>, mute_video: Option<bool>, retention_secs: Option<u64>) {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.post(cid, body, media, music.map(|m| m.into_ffi()), mute_video.unwrap_or(false), retention_secs);
}

/// Multi-circle post: one copy per circle, recorded as a group so an edit syncs to all of them.
/// Media must already be re-sealed for every circle (`media_reseal_for_circles`).
pub fn post_multi(engine: Eng, circle_ids: Vec<String>, body: String, media: Vec<String>, music: Option<TrackInput>, mute_video: Option<bool>, retention_secs: Option<u64>) {
    let cids = circle_ids.into_iter().map(|c| if c.is_empty() { DEFAULT_CIRCLE.to_string() } else { c }).collect();
    engine.post_multi(cids, body, media, music.map(|m| m.into_ffi()), mute_video.unwrap_or(false), retention_secs);
}

/// "Where this is stored" — which relays hold each attachment of a post, and how many of them.
/// Returns `[{ dest, have }]` plus the hex of the relay THIS app hosts (a copy that only reached
/// that one is a local file write nobody else can fetch). Apple parity (`BackupDetailView`).
pub fn media_backup_rows(engine: Eng, circle_id: String, refs: Vec<String>) -> serde_json::Value {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    let rows: Vec<serde_json::Value> = engine
        .media_backup_rows(cid, refs)
        .into_iter()
        .map(|(dest, have)| serde_json::json!({ "dest": dest, "have": have }))
        .collect();
    serde_json::json!({ "rows": rows, "ownRelay": engine.own_hosted_relay_hex() })
}

pub fn post_story(engine: Eng, body: String, media: Option<String>, music: Option<TrackInput>) {
    // UI stories always live in the personal circle; only the qa driver targets another.
    engine.post_story(DEFAULT_CIRCLE.to_string(), body, media, music.map(|m| m.into_ffi()));
}

pub fn comment(engine: Eng, circle_id: String, target: String, body: String) {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.comment(cid, target, body);
}

/// Reply with attachments already stored as media (`add_media` / `stage_gif`).
pub fn comment_media(engine: Eng, circle_id: String, target: String, body: String, media: Vec<String>) {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.comment_with_media(cid, target, body, media);
}

pub fn react(engine: Eng, circle_id: String, target: String, emoji: String) {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.react(cid, target, emoji);
}

/// The circle's shared custom emoji, sorted by name.
pub fn circle_emoji(engine: Eng, circle_id: String) -> Vec<CircleEmojiDto> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    let me = engine.node_id_hex();
    engine
        .circle_emoji(&cid)
        .into_iter()
        .map(|e| CircleEmojiDto {
            is_me: e.author == me,
            name: e.name,
            content_ref: e.content_ref,
            animated: e.animated,
            w: e.w,
            h: e.h,
            bytes: e.bytes,
            author: e.author,
            token: e.token,
        })
        .collect()
}

/// Add a custom emoji whose image is already stored as media `content_ref`.
pub fn add_emoji(engine: Eng, circle_id: String, name: String, content_ref: String, animated: bool, w: u32, h: u32, bytes: u64) -> R<()> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.add_emoji(cid, name, content_ref, animated, w, h, bytes)
}

/// Remove a custom emoji you added.
pub fn remove_emoji(engine: Eng, circle_id: String, name: String) {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.remove_emoji(cid, name);
}

pub fn unreact(engine: Eng, circle_id: String, target: String, emoji: String) {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.unreact(cid, target, emoji);
}

pub fn edit_post(
    engine: Eng,
    circle_id: String,
    target: String,
    body: String,
    // Pass the item's current attachments back in — an edit REPLACES the media array rather than
    // merging it. Both call sites in app.js do. Omitting it does not strip: the engine looks the
    // attachments up instead, so a caller that forgets cannot destroy anyone's media.
    media: Option<Vec<String>>,
    music: Option<TrackInput>,
    // Absent = keep the post's current choice.
    mute_video: Option<bool>,
) -> Result<(), String> {
    engine.edit_post(circle_id, target, body, media, music.map(|m| m.into_ffi()), mute_video)
}

pub fn unsend_post(engine: Eng, circle_id: String, target: String) {
    engine.unsend_post(circle_id, target);
}

/// File a report: seals it to the whole circle, appends a content-free ledger entry, and returns
/// the reported author's FULL node hex so the UI can offer block-in-the-same-motion.
pub fn report(engine: Eng, circle_id: String, target: String, reason: String, comment: String) -> Option<String> {
    engine.report(circle_id, target, reason, comment)
}

/// Every report filed in the circle by ANY member — the circle's shared moderation signal.
pub fn reports(engine: Eng, circle_id: String) -> Vec<ReportDto> {
    engine
        .reports(&circle_id)
        .into_iter()
        .map(|r| ReportDto {
            reporter_name: engine.display_name(&r.reporter_short),
            id: r.id,
            reporter: r.reporter,
            target: r.target,
            author: r.author,
            reason: r.reason,
            comment: r.comment,
            created_at: r.created_at,
        })
        .collect()
}

pub fn dm_threads(engine: Eng) -> Vec<DmThreadDto> {
    engine
        .dm_threads()
        .into_iter()
        .map(|(circle_id, name, last_body, last_at, member_count, unread)| DmThreadDto {
            circle_id,
            name,
            last_body,
            last_at,
            member_count,
            unread,
        })
        .collect()
}

/// The user is viewing a DM thread — advance its read watermark (clears its badge here and, via
/// self-sync, on the user's other devices).
pub fn mark_dm_read(engine: Eng, circle_id: String) {
    engine.mark_dm_read(circle_id);
}

/// Pinned DM ids in pin order (synced across the user's devices via self-sync).
pub fn pinned_dms(engine: Eng) -> Vec<String> {
    engine.pinned_dms()
}

pub fn set_pinned_dms(engine: Eng, ids: Vec<String>) {
    engine.set_pinned_dms(ids);
}

/// The activity feed + its read watermark, newest-first (core rows across every circle plus the
/// app-layer notification rows).
pub fn activity(engine: Eng) -> ActivityDto {
    ActivityDto { rows: engine.activity(), seen_at: engine.activity_seen_at() }
}

/// The bare watermark, for callers that don't need the rows.
pub fn activity_seen(engine: Eng) -> u64 {
    engine.activity_seen_at()
}

/// Opening the bell marks everything current as seen (monotonic; synced to the user's devices).
pub fn mark_activity_seen(engine: Eng) {
    engine.mark_activity_seen();
}

/// Delete a whole DM conversation locally (records a "cleared before" watermark so re-syncing this
/// deterministic-id DM won't restore old messages, then leaves the circle).
pub fn delete_conversation(engine: Eng, circle_id: String) {
    engine.delete_conversation(circle_id);
}

pub fn start_dm(engine: Eng, contact_id_hex: String, contact_name: String) -> String {
    engine.start_dm(contact_id_hex, contact_name)
}

/// Start a GROUP DM. `members` is a list of `[id_hex, name]` pairs (2+).
pub fn start_group_dm(engine: Eng, members: Vec<(String, String)>) -> String {
    engine.start_group_dm(members)
}

/// Composer reachability light: "synced" | "local".
pub fn sync_status(engine: Eng, circle_id: String) -> String {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.sync_status(&cid)
}

/// Global "play video sound" toggle (videos start muted otherwise).
pub fn video_sound_on(engine: Eng) -> bool {
    engine.video_sound_on()
}

pub fn set_video_sound(engine: Eng, on: bool) {
    engine.set_video_sound(on);
}

pub fn privacy_prefs(engine: Eng) -> PrivacyPrefsDto {
    let (notification_detail, super_data_saver, send_original) = engine.privacy_prefs();
    PrivacyPrefsDto {
        notification_detail,
        super_data_saver,
        send_original,
    }
}

pub fn set_privacy_prefs(
    engine: Eng,
    notification_detail: Option<String>,
    super_data_saver: Option<bool>,
    send_original: Option<bool>,
) {
    engine.set_privacy_prefs(notification_detail, super_data_saver, send_original);
}

pub fn low_data_state(engine: Eng) -> LowDataDto {
    let level = engine.low_data_level();
    let parsed = level_of(&level);
    LowDataDto {
        active: parsed != haven_p2p::transport::LinkConstraint::Normal,
        description: match parsed {
            haven_p2p::transport::LinkConstraint::Ultra =>
                "Satellite profile — text only. Photos and videos go through only when you ask for them."
                    .into(),
            haven_p2p::transport::LinkConstraint::Low =>
                "Low data — stories, link previews, older history and device sync are paused.".into(),
            haven_p2p::transport::LinkConstraint::Normal =>
                "Full speed. Nothing is being held back.".into(),
        },
        level,
    }
}

/// Set the low-data level: `"normal"`, `"low"` or `"ultra"`.
pub fn set_low_data_level(engine: Eng, level: String) {
    engine.set_low_data_level(&level);
}

/// What the shared policy permits for a traffic kind at the current level. Returns `"allow"`,
/// `"ask_first"` or `"deny"` — the UI uses `ask_first` to offer an explicit "get it anyway".
pub fn low_data_allowance(engine: Eng, traffic: String) -> String {
    use haven_p2p::transport::Traffic::*;
    let t = match traffic.as_str() {
        "text" => Text,
        "key_convergence" => KeyConvergence,
        "presence" => Presence,
        "media" => Media,
        "thumbnail" => Thumbnail,
        "link_preview" => LinkPreview,
        "story" => Story,
        "call" => Call,
        "history_backfill" => HistoryBackfill,
        "self_sync" => SelfSync,
        "enrollment" => Enrollment,
        // An unknown category must not silently become "allow" — treat it as media, the strictest
        // thing a caller is plausibly asking about.
        _ => Media,
    };
    match haven_p2p::transport::allowance(level_of(&engine.low_data_level()), t) {
        haven_p2p::transport::Allowance::Allow => "allow".into(),
        haven_p2p::transport::Allowance::AskFirst => "ask_first".into(),
        haven_p2p::transport::Allowance::Deny => "deny".into(),
    }
}

pub fn device_roster(engine: Eng) -> DeviceRosterDto {
    let (enabled, this_device_authorized, devices) = engine.device_roster_dto();
    DeviceRosterDto { enabled, this_device_authorized, devices }
}

pub fn enable_device_roster(engine: Eng) {
    engine.enable_device_roster();
}

pub fn request_device_enrollment(engine: Eng) {
    engine.request_device_enrollment();
}

pub fn legacy_link_open(engine: Eng) -> bool {
    engine.legacy_link_open()
}

/// "Use the restored copy": accept the saved-state files on disk as they are (see
/// `Engine::accept_restored_state`). The app should then relaunch.
pub fn accept_restored_state(engine: Eng) -> bool {
    engine.accept_restored_state()
}

/// Settings, Security: this computer has no working password store, so what Haven keeps on its disk is
/// not sealed (see `store::at_rest::stored_unencrypted`).
pub fn stored_unencrypted(engine: Eng) -> bool {
    engine.stored_unencrypted()
}

pub fn legacy_link_close(engine: Eng) {
    engine.legacy_link_close();
}

pub fn legacy_link_pending(engine: Eng) -> Vec<(String, String)> {
    engine.legacy_link_pending()
}

pub fn legacy_link_approve(engine: Eng, device_hex: String) -> bool {
    engine.legacy_link_approve(device_hex)
}

pub fn revoke_device(engine: Eng, node_hex: String) {
    engine.revoke_device(node_hex);
}

pub fn step_down_as_primary(engine: Eng) {
    engine.step_down_as_primary();
}

/// UI status for the seedless linking flow (drives the "waiting for your other device…" screen).
pub fn seedless_status(engine: Eng) -> SeedlessStatusDto {
    let (seedless, linked, linking) = engine.seedless_status();
    SeedlessStatusDto { seedless, linked, linking }
}

/// PRIMARY: mint a `haven-enroll:` ticket string (render as QR + copyable) for a new seedless device.
pub fn enroll_mint_ticket(engine: Eng) -> R<String> {
    engine.mint_enroll_ticket().map_err(|e| e.to_string())
}

/// PRIMARY: the person scanned or pasted the `haven-pair:` code another device is showing — send
/// that device a ticket. Its request then appears in [`enroll_pending`] like any other.
pub async fn enroll_scan_code(engine: Eng<'_>, code: String) -> R<()> {
    engine.link_scanned_device(code).await.map_err(|e| e.to_string())
}

/// PRIMARY: the seedless-enroll requests awaiting the user's confirm.
pub fn enroll_pending(engine: Eng) -> Vec<EnrollRequestDto> {
    engine
        .enroll_pending()
        .into_iter()
        .map(|(device_hex, name)| EnrollRequestDto { device_hex, name })
        .collect()
}

/// PRIMARY: confirm a pending seedless-enroll request → issue the grant + push full state.
pub fn enroll_approve(engine: Eng, device_hex: String) -> R<()> {
    engine.approve_enroll(device_hex).map_err(|e| e.to_string())
}

/// PRIMARY: dismiss a pending seedless-enroll request.
pub fn enroll_reject(engine: Eng, device_hex: String) {
    engine.reject_enroll(device_hex);
}

pub fn messages(engine: Eng, circle_id: String) -> Vec<FeedItemDto> {
    engine.maybe_purge_expired_media(&circle_id); // really drop expired DMs + GC their blobs (throttled)
    engine.messages(&circle_id).into_iter().map(|it| feed_item_dto(&engine, it)).collect()
}

/// When the history here suddenly got smaller, if Haven still has what it was before (unix ms).
pub fn history_copy(engine: Eng) -> Option<u64> {
    engine.history_copy_kept_at()
}

/// Bring the earlier history back. False: the copy could not be used.
pub fn history_copy_restore(engine: Eng) -> R<bool> {
    engine.restore_history_copy().map_err(|e| e.to_string())
}

pub fn history_copy_erase(engine: Eng) {
    engine.erase_history_copy();
}

pub fn media_cleanup(engine: Eng) -> MediaCleanupDto {
    let (bytes, files) = engine.cleanup_unused_media();
    MediaCleanupDto { bytes, files }
}

/// Every stored media blob, largest first, joined to the post/DM it belongs to (best-effort). Blocking
/// (walks every circle's feed) — the same precedent as `media_cleanup`.
pub fn media_inventory(engine: Eng) -> Vec<MediaInventoryRowDto> {
    engine
        .media_inventory()
        .into_iter()
        .map(|r| MediaInventoryRowDto {
            reference: r.reference,
            bytes: r.bytes,
            mtime_ms: r.mtime_ms,
            kind: r.kind.to_string(),
            circle_name: r.circle_name,
            snippet: r.snippet,
            is_orphan: r.is_orphan,
            is_pinned: r.is_pinned,
        })
        .collect()
}

/// Delete the LOCAL blobs for these refs (the posts stay; referenced ones become downloadable
/// placeholders). Returns freed bytes.
pub fn media_delete_selected(engine: Eng, refs: Vec<String>) -> u64 {
    engine.media_delete_selected(refs)
}

/// Measure my shared stills. Blocking — it decrypts and probes each blob (everything at rest is
/// sealed), the same precedent as `media_inventory`.
pub fn reoptimize_scan(engine: Eng) -> ReoptimizeScanDto {
    let s = engine.reoptimize_scan();
    ReoptimizeScanDto {
        candidates: s
            .candidates
            .into_iter()
            .map(|c| ReoptimizeCandidateDto {
                reference: c.reference,
                circle_id: c.circle_id,
                bytes: c.bytes,
                width: c.width,
                height: c.height,
                format: c.format,
                reason: c.reason,
                first_shared_ms: c.first_shared_ms,
                legacy_by_age: c.legacy_by_age,
            })
            .collect(),
        videos_above_target: s.videos_above_target,
        video_bytes: s.video_bytes,
        batch_limit: crate::reoptimize::BATCH_LIMIT,
    }
}

/// Every post/comment of mine carrying media, re-read at APPLY time so an item edited or retracted
/// since the scan is not silently reverted. Body/music/mute are deliberately NOT sent to the UI:
/// they are re-read inside `reoptimize_apply`, so the WebView can never be the thing that decides
/// what a signed post says.
pub fn reoptimize_targets(engine: Eng) -> Vec<ReoptimizeTargetDto> {
    engine
        .reoptimize_targets()
        .into_iter()
        .map(|t| ReoptimizeTargetDto {
            circle_id: t.circle_id,
            event_id: t.event_id,
            media: t.media,
        })
        .collect()
}

/// Re-point one of my posts at the new refs and re-share it (an ordinary Edit).
pub fn reoptimize_apply(
    engine: Eng,
    circle_id: String,
    event_id: String,
    media: Vec<String>,
) -> bool {
    engine.reoptimize_apply(circle_id, event_id, media)
}

/// Hand back a re-encoded still. Returns the NEW ref if it was a clear enough win to adopt, or
/// `null` if it was rejected (in which case the original stands and the ref is skipped from now on).
/// The accept/reject decision is made in Rust, not here — see `Engine::reoptimize_accept`.
pub fn reoptimize_accept(
    engine: Eng,
    circle_id: String,
    reference: String,
    data_base64: String,
) -> R<Option<String>> {
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data_base64.trim())
        .map_err(|e| format!("bad base64: {e}"))?;
    Ok(engine.reoptimize_accept(circle_id, reference, bytes))
}

/// Remember that this ref failed or came back no smaller, so no future scan offers it again.
pub fn reoptimize_skip(engine: Eng, reference: String) {
    engine.reoptimize_skip(reference);
}

/// Refuse to start an encode on a nearly-full disk.
pub fn reoptimize_headroom(engine: Eng, bytes: u64) -> bool {
    engine.reoptimize_has_headroom(bytes)
}

pub fn media_pin(engine: Eng, refs: Vec<String>) {
    engine.pin_media(refs);
}

pub fn media_unpin(engine: Eng, refs: Vec<String>) {
    engine.unpin_media(refs);
}

pub fn media_pinned_count(engine: Eng) -> usize {
    engine.pinned_count()
}

/// Every story I chose to keep, newest first. The "You" view unions these with the LIVE feed so a
/// kept story reappears once its event has been purged; the circle story tray does NOT read this, so
/// a kept story still leaves everyone's story row on schedule.
pub fn kept_stories(engine: Eng) -> Vec<crate::store::KeptStory> {
    engine.kept_stories()
}

/// Toggle Keep for one story. Keeping snapshots the content and PINS its media (or the cleanup
/// sweeps reclaim the blobs once the event is gone and it becomes a row of placeholders); un-keeping
/// writes a tombstone so a sibling doesn't quietly re-add it, and releases the pin. Returns the new
/// state so the caller can re-label the control without a round trip.
pub fn toggle_kept_story(engine: Eng, entry: crate::store::KeptStory) -> bool {
    if engine.is_story_kept(&entry.id) {
        engine.unkeep_story(&entry.id);
        false
    } else {
        engine.keep_story(entry);
        true
    }
}

/// If this ref was deliberately evicted, its last-known bytes (drives the "Download N" placeholder);
/// `None` otherwise (the tile is simply still syncing).
pub fn media_evicted_size(engine: Eng, reference: String) -> Option<u64> {
    engine.evicted_size(&reference)
}

/// User tapped "Download" on an evicted placeholder: clear the eviction and fetch this one ref now.
pub fn media_download(engine: Eng, reference: String) {
    engine.media_download(reference);
}

/// A browser's page has put these media on screen (a rendered post, a thumbnail behind a
/// placeholder): fetch them now. In a browser nothing else fetches media at all, so what is
/// downloaded is what the person scrolled to. See [`Engine::media_want`](crate::engine::Engine::media_want).
pub fn media_want(engine: Eng, circle_id: String, references: Vec<String>) {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.media_want(&cid, references);
}

/// Posts of mine still waiting for their video before friends are told, with how far each has got.
pub fn held_posts(engine: Eng) -> Vec<crate::engine::heldposts::HeldStatus> {
    engine.held_status()
}

/// What is happening to media the page is waiting for. See
/// [`Engine::media_state`](crate::engine::Engine::media_state).
pub fn media_state(engine: Eng, reference: String) -> String {
    engine.media_state(&reference).to_string()
}

/// The person tapped the failure mark on a picture: try it again now.
pub fn media_retry(engine: Eng, circle_id: String, reference: String) {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.media_retry(&cid, reference);
}

/// User tapped "Ask for it back": ask the post's AUTHOR to re-upload media a relay has swept.
/// A relay's retention swept it, but the author almost always still has the original — this is the
/// difference between "gone" and "gone from the relay".
pub fn media_request_when_available(
    engine: Eng,
    reference: String,
    circle_id: String,
    post_id: String,
    author_short: String,
) {
    // Reached only from the UI's "Notify me when it's back" — a person asking, so `manual`.
    engine.request_media_when_available(reference, circle_id, post_id, author_short, true);
}

/// Whether we're already waiting to hear that this ref is back, so the placeholder can say
/// "We'll tell you when it's back" instead of offering the ask a second time.
pub fn media_is_wanted(engine: Eng, reference: String) -> bool {
    engine.media_is_wanted(&reference)
}

/// True while this device knows NO relay (or S3 bucket) to fetch `circle_id`'s media from — the
/// placeholder then says "Finding a relay…" instead of implying the sender is at fault (nothing was
/// asked, so nothing is missing). Android/iOS parity; see `relayparking`.
pub fn media_finding_relay(engine: Eng, circle_id: String) -> bool {
    engine.media_finding_relay(&circle_id)
}

/// "Message <author>" from a post's ⋯ menu: open (or reuse) the DM with them and carry the post's
/// media. Returns the DM circle id, or `None` when the author isn't a contact.
pub fn message_author(
    engine: Eng,
    author_short: String,
    circle_id: String,
    post_id: String,
) -> Option<crate::engine::MessageAuthorTarget> {
    engine.message_author(author_short, circle_id, post_id)
}

pub fn get_media_limits(engine: Eng) -> MediaLimitsDto {
    let (days, gb) = engine.get_media_limits();
    MediaLimitsDto { days, gb }
}

pub fn set_media_limits(engine: Eng, days: u32, gb: u32) {
    engine.set_media_limits(days, gb);
}

pub fn send_dm(engine: Eng, circle_id: String, body: String, media: Vec<String>, music: Option<TrackInput>, retention_secs: Option<u64>) {
    engine.send_dm(circle_id, body, media, music.map(|m| m.into_ffi()), retention_secs);
}

/// What a reach-me link names, without acting on it — for the confirm sheet. `null` when the text
/// is not a reach-me link. No side effects.
pub fn preview_link(engine: Eng, uri: String) -> Option<crate::engine::LinkPreview> {
    engine.preview_link(uri)
}

/// Connect to a reach-me link. Does nothing (returns false) unless `confirmed` is true — pass it
/// only from the user's explicit "Connect" in the sheet `preview_link` fed. Blocked accounts are
/// refused even when confirmed.
pub fn connect_by_link(engine: Eng, uri: String, confirmed: Option<bool>) -> bool {
    engine.connect_by_link(uri, confirmed.unwrap_or(false))
}

pub fn pending(engine: Eng) -> Vec<PendingDto> {
    engine
        .pending()
        .into_iter()
        .map(|p| PendingDto { id_hex: p.id_hex, name: p.name, verify_hex: p.verify_hex })
        .collect()
}

pub fn approve(engine: Eng, id_hex: String) {
    engine.approve(id_hex);
}

pub fn dismiss(engine: Eng, id_hex: String) {
    engine.dismiss(id_hex);
}

pub fn contacts(engine: Eng) -> Vec<ContactDto> {
    engine
        .contacts()
        .into_iter()
        .map(|c| ContactDto { id_hex: c.id_hex, name: c.name, verify_hex: c.verify_hex, emoji: c.emoji, avatar: c.avatar, bio: c.bio, link: c.link })
        .collect()
}

pub fn blocked(engine: Eng) -> Vec<String> {
    engine.blocked()
}

pub fn block(engine: Eng, id_hex: String) {
    engine.block(id_hex);
}

pub fn unblock(engine: Eng, id_hex: String) {
    engine.unblock(id_hex);
}

pub fn relay_status(engine: Eng) -> RelayStatusDto {
    let (hosting, has_relay, relay_active, internet_active, started) = engine.relay_status();
    let (live_media_url, live_derp_url, path_routed) = engine.live_front_door();
    RelayStatusDto {
        hosting,
        has_relay,
        relay_active,
        internet_active,
        started,
        relay_link: engine.relay_link(),
        live_media_url,
        live_derp_url,
        path_routed,
    }
}

pub async fn start_hosting(engine: Eng<'_>) -> R<String> {
    engine.start_hosting().await.map_err(|e| e.to_string())
}

pub fn stop_hosting(engine: Eng) {
    engine.stop_hosting();
}

/// Can this device's hosted relay offer the web client, and is it set to?
pub fn relay_web_access(engine: Eng) -> WebAccessDto {
    let (available, enabled) = engine.web_access_status();
    WebAccessDto { available, enabled }
}

/// Turn web access on or off. Takes effect the next time hosting starts.
pub fn set_relay_web_access(engine: Eng, on: bool) {
    engine.set_relay_web_access(on);
}

/// The relays waiting on "we could not tell how this relay was added". Usually empty.
pub fn relay_owner_decisions(engine: Eng) -> Vec<RelayDecisionDto> {
    engine.relay_owner_decisions().into_iter().map(|(hex, name)| RelayDecisionDto { hex, name }).collect()
}

/// Answer for one of them: `keep` = keep using it on this network (it becomes the owner's relay);
/// otherwise leave it as an announced relay. Either way it is not asked about again.
pub fn resolve_relay_owner_decision(engine: Eng, hex: String, keep: bool) -> bool {
    engine.resolve_relay_owner_decision(&hex, keep)
}

/// Does the relay this device hosts accept the older (node-id-free) request signature?
pub fn hosted_relay_legacy_auth(engine: Eng) -> LegacyAuthDto {
    #[cfg(not(target_arch = "wasm32"))]
    {
        let accepted = engine.apply_hosted_relay_legacy_auth();
        LegacyAuthDto { available: true, accepted, explicit: engine.hosted_relay_legacy_auth().1 }
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = engine;
        LegacyAuthDto { available: false, accepted: false, explicit: None }
    }
}

/// The owner's switch: `Some(false)` refuses the older signature, `Some(true)` accepts it, `None`
/// goes back to the default. Applies at once; returns whether it is accepted now.
pub fn set_hosted_relay_legacy_auth(engine: Eng, choice: Option<bool>) -> bool {
    #[cfg(not(target_arch = "wasm32"))]
    {
        engine.set_hosted_relay_legacy_auth(choice)
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (engine, choice);
        false
    }
}

pub fn relay_public_settings(engine: Eng) -> RelayPublicSettingsDto {
    let (public_url, tunnel_token, auto_tunnel, front_door, derp_url) = engine.relay_public_settings();
    RelayPublicSettingsDto {
        public_url,
        tunnel_token,
        auto_tunnel,
        front_door,
        derp_url,
    }
}

pub fn set_relay_public_settings(
    engine: Eng,
    public_url: String,
    tunnel_token: String,
    auto_tunnel: bool,
    front_door: String,
    derp_url: String,
) {
    engine.set_relay_public_settings(public_url, tunnel_token, auto_tunnel, front_door, derp_url);
}

/// How much of your circles' media this host keeps, and for how long. `0` on either = no limit for
/// that dimension.
pub fn get_relay_media_limits(engine: Eng) -> RelayMediaLimitsDto {
    let (max_age_days, max_bytes) = engine.relay_media_limits();
    RelayMediaLimitsDto { max_age_days, max_bytes }
}

pub fn set_relay_media_limits(engine: Eng, max_age_days: u32, max_bytes: u64) {
    engine.set_relay_media_limits(max_age_days, max_bytes);
}

pub async fn adopt_relay(engine: Eng<'_>, node_hex: String) -> R<()> {
    engine.adopt_relay(node_hex).await;
    Ok(())
}

/// Every configured relay (active + inactive) with its metadata + reachability — for the Relays hub.
pub fn relays(engine: Eng) -> Vec<RelayDto> {
    engine
        .relays_detail()
        .into_iter()
        .map(|d| RelayDto {
            node_hex: d.node_hex,
            name: d.name,
            active: d.active,
            is_s3: d.is_s3,
            is_default: d.is_default,
            reachable: d.reachable,
            hosted: d.hosted,
        })
        .collect()
}

/// DEACTIVATE a relay (config survives) — the user-facing "remove". Mirrors iOS `forget`.
pub async fn forget_relay(engine: Eng<'_>, node_hex: String) -> R<()> {
    engine.forget_relay(node_hex).await;
    Ok(())
}

/// Reactivate a deactivated relay.
pub async fn reactivate_relay(engine: Eng<'_>, node_hex: String) -> R<()> {
    engine.reactivate_relay(node_hex).await;
    Ok(())
}

/// Rename a relay (user-facing label only).
pub fn rename_relay(engine: Eng, node_hex: String, name: String) {
    engine.rename_relay(node_hex, name);
}

/// Set (or clear, with an empty string) the all-circles default relay.
pub fn set_default_relay(engine: Eng, node_hex: String) {
    engine.set_default_relay(node_hex);
}

/// ERASE a relay for good ("Delete now"), removing its config + every association.
pub async fn erase_relay(engine: Eng<'_>, node_hex: String) -> R<()> {
    engine.erase_relay(node_hex).await;
    Ok(())
}

/// Deleted relays that can still be restored — the undo list for "Delete now".
pub fn erased_relays(engine: Eng) -> Vec<crate::store::ErasedRelay> {
    engine.erased_relays()
}

/// Undo a "Delete now": the relay returns to the circles it served.
pub async fn restore_erased_relay(engine: Eng<'_>, node_hex: String) -> R<()> {
    engine.restore_erased_relay(node_hex).await;
    Ok(())
}

/// Drop an archived deletion for good (no longer offered for restore).
pub fn drop_erased_relay(engine: Eng, node_hex: String) {
    engine.drop_erased_relay(node_hex);
}

/// Toggle a single relay's association with ONE circle (the per-circle override).
pub async fn set_circle_relay(engine: Eng<'_>, node_hex: String, circle_id: String, on: bool) -> R<()> {
    engine.set_circle_relay(node_hex, circle_id, on).await;
    Ok(())
}

/// The relay hexes explicitly associated with a circle (INCLUDING inactive) — for the override toggles.
pub fn circle_relays(engine: Eng, circle_id: String) -> Vec<String> {
    engine.circle_relay_hexes(&circle_id)
}

/// Add an S3 bucket as a store-and-forward relay (secret → keychain). Returns its synthetic `s3:` id.
pub async fn add_s3_relay(
    engine: Eng<'_>,
    endpoint: String,
    region: String,
    bucket: String,
    access_key: String,
    secret_key: String,
    prefix: String,
    name: String,
    set_default: bool,
) -> R<String> {
    let pub_cfg = crate::store::S3Public { endpoint, region, bucket, access_key, prefix };
    engine.add_s3_relay(pub_cfg, secret_key, name, set_default).await.map_err(|e| e.to_string())
}

pub fn add_media(engine: Eng, circle_id: String, data_base64: String, is_video: bool) -> R<String> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data_base64.trim())
        .map_err(|e| format!("bad base64: {e}"))?;
    Ok(engine.add_local_media(&cid, &bytes, is_video))
}

/// Sniff an image's format, size and whether it moves (GIF / APNG / animated WebP). `null` when the
/// bytes are not a PNG, GIF, WebP or JPEG.
pub fn emoji_sniff(_engine: Eng, data_base64: String) -> R<Option<ImageSniffDto>> {
    let bytes = decode_b64(&data_base64)?;
    Ok(haven_p2p::emoji::sniff_image(&bytes).map(|i| ImageSniffDto {
        format: format!("{:?}", i.format).to_lowercase(),
        w: i.w,
        h: i.h,
        animated: i.animated,
    }))
}

/// Add a custom emoji from an image: sniff, caps, seal as media, `EmojiAdd`. The error string is
/// shown to the user as-is ("emoji must be at most 256x256 px and 256 KB").
pub fn emoji_add_image(engine: Eng, circle_id: String, name: String, data_base64: String) -> R<()> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.emoji_add_image(cid, name, decode_b64(&data_base64)?)
}

/// Stage a GIF / animated image (system keyboard paste, drag-drop, My GIFs) as an attachment:
/// sniffed, capped at `max_bytes` (default 16 MB) and sealed. Returns the media ref to attach.
pub fn stage_gif(engine: Eng, circle_id: String, data_base64: String, max_bytes: Option<u64>) -> R<StagedGifDto> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    let cap = max_bytes.unwrap_or(haven_p2p::emoji::MAX_GIF_COMMENT_BYTES).min(haven_p2p::emoji::MAX_GIF_COMMENT_BYTES);
    let (reference, animated, bytes) = engine.stage_gif(&cid, &decode_b64(&data_base64)?, cap)?;
    Ok(StagedGifDto { reference, animated, bytes })
}

/// An animated picture made ready to share: smaller, with all its frames and their timing, and without its comments and
/// camera data. `animated: false`: it doesn't move, treat it as a photo. `data_base64` is `null` when nothing changed.
pub async fn animated_prepare(_engine: Eng<'_>, data_base64: String, high_quality: Option<bool>) -> R<AnimatedPictureDto> {
    let bytes = decode_b64(&data_base64)?;
    let most = haven_p2p::emoji::MAX_GIF_COMMENT_BYTES as usize;
    let (animated, too_large, data) = match smaller_animation(bytes.clone(), high_quality.unwrap_or(false), most).await {
        haven_anim::Done::Still => (false, false, None),
        haven_anim::Done::TooLarge => (true, true, None),
        haven_anim::Done::Kept(d) | haven_anim::Done::Smaller(d) => (true, false, Some(d).filter(|d| *d != bytes)),
    };
    Ok(AnimatedPictureDto {
        animated,
        too_large,
        bytes: data.as_ref().map_or(bytes.len(), Vec::len) as u64,
        data_base64: data.map(|d| base64::engine::general_purpose::STANDARD.encode(d)),
    })
}

/// React with a GIF (`gif:<ref>`, at most 2 MB, must be animated).
pub fn gif_react(engine: Eng, circle_id: String, target: String, data_base64: String) -> R<()> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    engine.gif_react(cid, target, decode_b64(&data_base64)?)
}

/// The relay emoji packs as last fetched (no network).
pub fn relay_emoji_packs(engine: Eng) -> Vec<RelayEmojiPackDto> {
    relay_pack_dtos(engine.relay_emoji_packs())
}

/// Ask the relays for their packs now (otherwise at most every 15 minutes).
pub async fn relay_emoji_refresh(engine: Eng<'_>, force: Option<bool>) -> Vec<RelayEmojiPackDto> {
    relay_pack_dtos(engine.relay_emoji_refresh(force.unwrap_or(false)).await)
}

/// Trust another pack id from a relay (replaces the one pinned on first sight).
pub fn relay_emoji_trust(engine: Eng, relay: String, pack_id: String) {
    engine.relay_emoji_trust(&relay, &pack_id);
}

/// A verified relay-pack image as a data URL (fetched and cached on first use); `null` if the relay
/// cannot be reached or served bytes that do not match their ref.
pub async fn relay_emoji_image(engine: Eng<'_>, content_ref: String) -> Option<String> {
    let bytes = engine.relay_emoji_image(&content_ref).await?;
    let b64 = base64::engine::general_purpose::STANDARD.encode(&bytes);
    Some(format!("data:{};base64,{b64}", crate::localmedia::image_mime(&bytes)))
}

/// Settings → Motion for this device: `"auto"` | `"tap"` | `"never"`.
pub fn motion_mode(engine: Eng) -> String {
    engine.motion_mode()
}

pub fn set_motion_mode(engine: Eng, mode: String) {
    engine.set_motion_mode(&mode);
}

/// The webview's animation controller reports how many animated images are playing / resting (and
/// the peak of simultaneously playing LARGE ones) so the QA dump can assert the policy.
pub fn emoji_motion_report(engine: Eng, playing: u32, resting: u32, max_playing_large: u32) {
    engine.set_emoji_motion_report(playing, resting, max_playing_large);
}

/// Re-seal already-attached media so EVERY circle in `circle_ids` can open it (multi-circle post
/// with attachments). One blob, same content-addressed ref; call before authoring the per-circle
/// posts. Errors (and changes nothing for that ref) if a blob can't be re-sealed.
pub fn media_reseal_for_circles(
    engine: Eng,
    origin_circle_id: String,
    references: Vec<String>,
    circle_ids: Vec<String>,
) -> R<()> {
    let origin = if origin_circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { origin_circle_id };
    engine.reseal_media_for_circles(&origin, &references, &circle_ids)
}

/// Mint the 512px AVIF preview for a photo the composer is attaching, returning its ref (or null).
///
/// Separate from `add_media` because the webview cannot encode AVIF: JS hands the same sanitized
/// bytes here, Rust re-encodes them, and JS then names the pairing with a `preview:` marker. The
/// preview is the only media that will cross a satellite link, so a photo without one simply cannot
/// be seen off-grid — but a null here is still fine, and never a reason to send the full copy.
/// Push the webview's call state down so the QA dump can report it (see Engine::set_qa_call_state).
pub fn qa_set_call_state(engine: Eng, ringing: bool, in_call: bool, session: Option<String>, trail: Option<String>) {
    engine.set_qa_call_state(ringing, in_call, session.unwrap_or_default(), trail.unwrap_or_default());
}

pub fn mint_preview(engine: Eng, circle_id: String, data_base64: String) -> Option<String> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data_base64.trim())
        .ok()?;
    engine.mint_preview(&cid, &bytes)
}

/// Store a recorded voice note (sealed, content-addressed) and return an `a:` ref.
pub fn add_audio(engine: Eng, circle_id: String, data_base64: String) -> R<String> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data_base64.trim())
        .map_err(|e| format!("bad base64: {e}"))?;
    Ok(engine.add_local_audio(&cid, &bytes))
}

/// Return a `data:` URL for a stored media ref so the WebView can render it inline.
pub fn media_data_url(engine: Eng, circle_id: String, reference: String) -> Option<String> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    let bytes = engine.media_bytes(&cid, &reference)?;
    // Modern img_/vid_/aud_/file_ prefixes (Apple/Android parity) plus legacy v:/a:/i:.
    let mime = if crate::localmedia::LocalMedia::is_video(&reference) {
        "video/mp4"
    } else if crate::localmedia::LocalMedia::is_audio(&reference) {
        crate::localmedia::audio_mime(&bytes)
    } else if crate::localmedia::LocalMedia::is_file_ref(&reference) {
        "application/zip"
    } else {
        crate::localmedia::image_mime(&bytes)
    };
    let b64 = base64::engine::general_purpose::STANDARD.encode(&bytes);
    Some(format!("data:{mime};base64,{b64}"))
}

/// Is this blob held here right now? (Cheap — unlike `media_data_url`, it opens nothing.)
pub fn media_present(engine: Eng, reference: String) -> bool {
    engine.media_held(&reference)
}

/// Store a zip / file attachment as a `file_` ref (Apple/Android parity).
pub fn add_file(engine: Eng, circle_id: String, data_base64: String) -> R<String> {
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data_base64.trim())
        .map_err(|e| format!("bad base64: {e}"))?;
    Ok(engine.add_local_file(&cid, &bytes))
}

/// Queue a post (`kind = "post"`) or DM (`kind = "dm"`) to send at `send_at_ms` (epoch ms).
pub fn schedule_message(
    engine: Eng,
    kind: String,
    circle_id: String,
    body: String,
    media: Vec<String>,
    music: Option<TrackInput>,
    mute_video: Option<bool>,
    send_at_ms: u64,
) -> String {
    let sched_kind = if kind == "dm" {
        crate::scheduled::SchedKind::Dm
    } else {
        crate::scheduled::SchedKind::Post
    };
    let cid = if circle_id.is_empty() { DEFAULT_CIRCLE.to_string() } else { circle_id };
    let track = music.map(|m| crate::scheduled::SchedTrack {
        catalog_id: m.catalog_id,
        title: m.title,
        artist: m.artist,
        artwork_url: m.artwork_url,
        duration_ms: m.duration_ms,
    });
    engine.schedule(sched_kind, cid, body, media, track, mute_video.unwrap_or(false), send_at_ms)
}

pub fn scheduled(engine: Eng) -> Vec<ScheduledDto> {
    engine
        .list_scheduled()
        .into_iter()
        .map(|it| ScheduledDto {
            id: it.id,
            kind: match it.kind {
                crate::scheduled::SchedKind::Post => "post".into(),
                crate::scheduled::SchedKind::Dm => "dm".into(),
            },
            circle_id: it.circle_id,
            body: crate::secret::preview(&it.body),
            media_count: it.media.len(),
            has_music: it.music.is_some(),
            send_at_ms: it.send_at_ms,
        })
        .collect()
}

pub fn cancel_scheduled(engine: Eng, id: String) {
    engine.cancel_scheduled(&id);
}

pub fn s3_status(engine: Eng) -> S3StatusDto {
    match engine.s3_status() {
        Some(c) => S3StatusDto { configured: true, endpoint: c.endpoint, bucket: c.bucket, region: c.region, access_key: c.access_key, prefix: c.prefix },
        None => S3StatusDto { configured: false, endpoint: String::new(), bucket: String::new(), region: String::new(), access_key: String::new(), prefix: String::new() },
    }
}

pub async fn s3_configure(engine: Eng<'_>, endpoint: String, region: String, bucket: String, access_key: String, secret_key: String, prefix: String) -> R<()> {
    let pub_cfg = crate::store::S3Public { endpoint, region, bucket, access_key, prefix };
    engine.s3_configure(pub_cfg, secret_key).await.map_err(|e| e.to_string())
}

pub async fn s3_clear(engine: Eng<'_>) -> R<()> {
    engine.s3_clear().await;
    Ok(())
}

pub fn call_group_invite(engine: Eng, session_id: String, group_name: String, roster: Vec<String>, to: Vec<String>) {
    engine.call_group_invite(session_id, group_name, roster, to);
}

pub fn call_accept(engine: Eng, session_id: String, to: Vec<String>) {
    engine.call_accept(session_id, to);
}

pub fn call_hangup(engine: Eng, to: Vec<String>, session_id: String) {
    engine.call_hangup(to, session_id);
}

/// Answered or declined a ringing call here → tell my other devices to stop ringing.
pub fn call_handled_elsewhere(engine: Eng, session_id: String) {
    engine.call_handled_elsewhere(session_id);
}

pub fn call_camera_state(engine: Eng, session_id: String, on: bool, to: Vec<String>) {
    engine.call_camera_state(session_id, on, to);
}

pub fn call_signal(engine: Eng, kind: String, session_id: String, json: String, to: String) {
    engine.call_signal(kind, session_id, json, to);
}

/// The signed join object for a relay hairpin session (`ts` + `sig`), or an error when it can't be signed.
pub fn call_hairpin_join(engine: Eng, session_id: String, remote: String) -> R<serde_json::Value> {
    engine
        .hairpin_join(&session_id, &remote, crate::engine::now_ms() / 1000)
        .ok_or_else(|| "hairpin join cannot be signed".to_string())
}

/// Refresh the relay's time-limited TURN credentials before a call (bounded; failure means STUN-only).
pub async fn call_refresh_turn(engine: Eng<'_>) {
    engine.refresh_turn_credentials().await;
}

pub fn my_node_hex(engine: Eng) -> String {
    engine.node_id_hex()
}

pub fn identities(engine: Eng) -> Vec<IdentityDto> {
    engine
        .identities()
        .into_iter()
        .map(|(node_hex, label, active)| IdentityDto { node_hex, label, active })
        .collect()
}

pub fn add_identity(engine: Eng, label: String) -> R<String> {
    engine.add_identity(&label).map_err(|e| e.to_string())
}

/// Import an identity from a base64-encoded 32-byte seed (a transfer from another device).
pub fn import_identity(engine: Eng, label: String, seed_b64: String) -> R<String> {
    let seed = decode_seed(&seed_b64)?;
    engine.import_identity(&label, seed).map_err(|e| e.to_string())
}

pub fn rename_identity(engine: Eng, node_hex: String, label: String) -> R<()> {
    engine.rename_identity(&node_hex, &label).map_err(|e| e.to_string())
}

pub fn remove_identity(engine: Eng, node_hex: String) -> R<()> {
    engine.remove_identity(&node_hex).map_err(|e| e.to_string())
}

pub fn set_foreground(engine: Eng, fg: bool) {
    engine.set_foreground(fg);
}

pub fn reset(engine: Eng) {
    engine.reset();
}

}

#[cfg(test)]
mod dispatch_tests {
    use super::*;
    use crate::covtest_util::engine as new_engine;
    use serde_json::json;

    #[test]
    fn camel_case_matches_what_a_ui_sends() {
        assert_eq!(camel("circle_id"), "circleId");
        assert_eq!(camel("contact_id_hex"), "contactIdHex");
        assert_eq!(camel("name"), "name");
        assert_eq!(camel("retention_secs"), "retentionSecs");
    }

    #[test]
    fn every_command_is_named_once() {
        let mut names: Vec<&str> = NAMES.to_vec();
        let total = names.len();
        names.sort_unstable();
        names.dedup();
        assert_eq!(names.len(), total, "a command is listed twice");
        assert!(total > 130, "the shared surface shrank to {total}");
        for must in ["bootstrap", "feed", "post", "circles", "dm_threads", "seedless_status", "start_hosting"] {
            assert!(NAMES.contains(&must), "{must} is not dispatchable");
        }
    }

    #[tokio::test]
    async fn a_hairpin_join_is_signed_by_this_node_and_names_lowercase_ids() {
        let (e, _) = new_engine(204);
        let eng = Eng(&e);
        let far = "CD".repeat(32);
        let j = dispatch(eng, "call_hairpin_join", &json!({ "sessionId": "s1", "remote": far })).await.unwrap();
        assert_eq!(j["peer"], e.node_id_hex().to_lowercase());
        assert_eq!(j["remote"], "cd".repeat(32));
        assert_eq!(j["v"], 1);
        let sig = j["sig"].as_str().unwrap();
        assert_eq!(sig.len(), 128);
        assert!(sig.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')));
        assert!(j["ts"].as_u64().unwrap() > 1_700_000_000);
        // A malformed id, or no session, is refused rather than signed.
        assert!(dispatch(eng, "call_hairpin_join", &json!({ "sessionId": "s1", "remote": "short" })).await.is_err());
        assert!(dispatch(eng, "call_hairpin_join", &json!({ "sessionId": "", "remote": "cd".repeat(32) })).await.is_err());
        // Nothing offers TURN here, so the pre-call refresh has nothing to do and returns.
        assert!(dispatch(eng, "call_refresh_turn", &serde_json::Value::Null).await.is_ok());
    }

    #[tokio::test]
    async fn custom_emoji_commands_round_trip_through_dispatch() {
        let (e, _) = new_engine(202);
        let eng = Eng(&e);
        for must in ["add_emoji", "remove_emoji", "circle_emoji", "emoji_sniff", "emoji_add_image", "stage_gif", "animated_prepare", "gif_react", "motion_mode", "set_motion_mode", "emoji_motion_report", "relay_emoji_packs", "relay_emoji_refresh", "relay_emoji_trust", "relay_emoji_image", "comment_media"] {
            assert!(NAMES.contains(&must), "{must} is not dispatchable");
        }
        assert_eq!(dispatch(eng, "circle_emoji", &json!({ "circleId": "" })).await.unwrap(), json!([]));
        let add = |name: &str, bytes: u64| json!({ "circleId": "", "name": name, "contentRef": "abcdef0123456789", "animated": false, "w": 64, "h": 64, "bytes": bytes });
        assert_eq!(dispatch(eng, "add_emoji", &add("party-parrot", 900)).await, Ok(serde_json::Value::Null));
        let set = dispatch(eng, "circle_emoji", &json!({ "circleId": "" })).await.unwrap();
        assert_eq!(set.as_array().unwrap().len(), 1);
        assert_eq!(set[0]["name"], "party-parrot");
        assert_eq!(set[0]["token"], ":party-parrot#abcdef01:");
        assert_eq!(set[0]["is_me"], true);
        assert_eq!(set[0]["animated"], false);
        // A bad name and an over-cap image come back as errors, not a silent no-op.
        assert!(matches!(dispatch(eng, "add_emoji", &add("Bad Name", 900)).await, Err(DispatchError::Failed(_))));
        assert!(dispatch(eng, "add_emoji", &add("big", 999_999)).await.is_err());
        assert_eq!(dispatch(eng, "circle_emoji", &json!({ "circleId": "" })).await.unwrap().as_array().unwrap().len(), 1);
        // The set also drives a reaction: a custom-emoji token is accepted as a reaction string.
        dispatch(eng, "post", &json!({ "circleId": "", "body": "hi", "media": [] })).await.unwrap();
        let id = dispatch(eng, "feed", &json!({ "circleId": "" })).await.unwrap()[0]["id"].as_str().unwrap().to_string();
        dispatch(eng, "react", &json!({ "circleId": "", "target": id, "emoji": ":party-parrot#abcdef01:" })).await.unwrap();
        let feed = dispatch(eng, "feed", &json!({ "circleId": "" })).await.unwrap();
        assert_eq!(feed[0]["reactions"][0]["emoji"], ":party-parrot#abcdef01:");
        dispatch(eng, "remove_emoji", &json!({ "circleId": "", "name": "party-parrot" })).await.unwrap();
        assert_eq!(dispatch(eng, "circle_emoji", &json!({ "circleId": "" })).await.unwrap(), json!([]));
    }

    /// A two-frame GIF `w`×`h` (the sniffer walks the blocks; it does not decode the pixels).
    fn gif(w: u16, h: u16, frames: usize) -> Vec<u8> {
        let mut g = b"GIF89a".to_vec();
        g.extend([w as u8, (w >> 8) as u8, h as u8, (h >> 8) as u8, 0x80, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff]);
        for _ in 0..frames {
            g.extend([0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0x02, 0x02, 0x44, 0x01, 0x00]);
        }
        g.push(0x3B);
        g
    }

    fn png() -> Vec<u8> {
        vec![
            0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4, 0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41,
            0x54, 0x78, 0xda, 0x63, 0x64, 0x60, 0xf8, 0x5f, 0x0f, 0x00, 0x02, 0x87, 0x01, 0x80, 0xeb, 0x47, 0xba, 0x92, 0x00, 0x00,
            0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
        ]
    }

    fn b64(b: &[u8]) -> String {
        base64::engine::general_purpose::STANDARD.encode(b)
    }

    #[tokio::test]
    async fn an_animated_picture_gets_smaller_and_goes_on_moving() {
        let (e, _) = new_engine(205);
        let eng = Eng(&e);
        let photo = include_bytes!("../../haven-anim/tests/fixtures/photo.gif");
        let got = dispatch(eng, "animated_prepare", &json!({ "dataBase64": b64(photo) })).await.unwrap();
        assert_eq!((got["animated"].as_bool(), got["tooLarge"].as_bool()), (Some(true), Some(false)));
        let small = decode_b64(got["dataBase64"].as_str().unwrap()).unwrap();
        assert_eq!(got["bytes"], small.len());
        assert!(small.len() * 10 < photo.len() * 9, "{}", small.len());
        assert!(haven_p2p::emoji::sniff_image(&small).unwrap().animated);
        // Nothing is left to win from it, and the scan for oversized pictures leaves it alone.
        assert!(crate::reoptimize::probe_image(photo).unwrap().above_target());
        assert!(!crate::reoptimize::probe_image(&small).unwrap().above_target());
        let again = dispatch(eng, "animated_prepare", &json!({ "dataBase64": b64(&small) })).await.unwrap();
        assert_eq!((again["animated"].as_bool(), again["dataBase64"].is_null()), (Some(true), true));
        // Small ones stay as they are, stills are none of its business.
        let little = dispatch(eng, "animated_prepare", &json!({ "dataBase64": b64(&gif(64, 64, 2)) })).await.unwrap();
        assert_eq!((little["animated"].as_bool(), little["dataBase64"].is_null()), (Some(true), true));
        assert_eq!(dispatch(eng, "animated_prepare", &json!({ "dataBase64": b64(&png()) })).await.unwrap()["animated"], false);
        // A still never takes the place of a moving picture that was shared.
        let shared = e.add_local_media(DEFAULT_CIRCLE, photo, false);
        assert_eq!(e.reoptimize_accept(DEFAULT_CIRCLE.into(), shared.clone(), png()), None);
        assert!(e.reoptimize_accept(DEFAULT_CIRCLE.into(), shared, small).is_some());
    }

    #[tokio::test]
    async fn emoji_images_are_sniffed_capped_rewritten_and_reacted_to() {
        let (e, _) = new_engine(203);
        let eng = Eng(&e);
        let call = |name: &'static str, args: serde_json::Value| async move { dispatch(eng, name, &args).await };

        // The core sniffs: animation is read from the bytes, never from a name or MIME type.
        let s = call("emoji_sniff", json!({ "dataBase64": b64(&gif(64, 64, 2)) })).await.unwrap();
        assert_eq!((s["format"].as_str(), s["animated"].as_bool(), s["w"].as_u64()), (Some("gif"), Some(true), Some(64)));
        assert_eq!(call("emoji_sniff", json!({ "dataBase64": b64(&gif(64, 64, 1)) })).await.unwrap()["animated"], false);
        assert_eq!(call("emoji_sniff", json!({ "dataBase64": b64(b"not an image") })).await.unwrap(), serde_json::Value::Null);

        // Add an animated and a static emoji; both land in the set with the right flags.
        let add = |name: &str, bytes: &[u8]| json!({ "circleId": "", "name": name, "dataBase64": b64(bytes) });
        assert_eq!(call("emoji_add_image", add("wave", &gif(64, 64, 2))).await, Ok(serde_json::Value::Null));
        assert_eq!(call("emoji_add_image", add("dot", &png())).await, Ok(serde_json::Value::Null));
        let set = call("circle_emoji", json!({ "circleId": "" })).await.unwrap();
        let by = |n: &str| set.as_array().unwrap().iter().find(|x| x["name"] == n).cloned().unwrap();
        assert_eq!(by("wave")["animated"], true);
        assert_eq!(by("dot")["animated"], false);
        assert!(by("wave")["token"].as_str().unwrap().starts_with(":wave#"));

        // Rejections change nothing: bad name, not an image, over the edge cap, a name someone owns
        // is replaced only by its author (here: me), and the set stays at two.
        for bad in [add("Bad Name", &png()), add("junk", b"not an image"), add("huge", &gif(300, 300, 2))] {
            assert!(call("emoji_add_image", bad).await.is_err());
        }
        assert_eq!(call("circle_emoji", json!({ "circleId": "" })).await.unwrap().as_array().unwrap().len(), 2);

        // The send path rewrites `:name:` to the token — posts and comments alike — and leaves other text.
        let token = by("wave")["token"].as_str().unwrap().to_string();
        call("post", json!({ "circleId": "", "body": "hello :wave: and :nope: at 10:30:45", "media": [] })).await.unwrap();
        let feed = call("feed", json!({ "circleId": "" })).await.unwrap();
        assert_eq!(feed[0]["body"], format!("hello {token} and :nope: at 10:30:45"));
        let id = feed[0]["id"].as_str().unwrap().to_string();
        call("comment", json!({ "circleId": "", "target": id, "body": ":wave:" })).await.unwrap();
        let feed = call("feed", json!({ "circleId": "" })).await.unwrap();
        assert_eq!(feed[0]["comments"][0]["body"], token);

        // GIF reaction: animated + under 2 MB only. A static image is refused; so is an oversize GIF.
        assert_eq!(call("gif_react", json!({ "circleId": "", "target": id, "dataBase64": b64(&gif(32, 32, 3)) })).await, Ok(serde_json::Value::Null));
        assert!(call("gif_react", json!({ "circleId": "", "target": id, "dataBase64": b64(&png()) })).await.is_err());
        let mut big = gif(32, 32, 2);
        big.resize(2 * 1024 * 1024 + 1, 0);
        assert!(call("gif_react", json!({ "circleId": "", "target": id, "dataBase64": b64(&big) })).await.is_err());
        let feed = call("feed", json!({ "circleId": "" })).await.unwrap();
        let chips: Vec<&str> = feed[0]["reactions"].as_array().unwrap().iter().map(|r| r["emoji"].as_str().unwrap()).collect();
        assert_eq!(chips.len(), 1);
        assert!(chips[0].starts_with("gif:"), "{chips:?}");

        // A GIF post attachment: 16 MB cap, `last_gif` records what happened.
        let ok = call("stage_gif", json!({ "circleId": "", "dataBase64": b64(&gif(40, 40, 2)) })).await.unwrap();
        assert_eq!(ok["animated"], true);
        assert!(ok["ref"].as_str().unwrap().len() > 4);
        let mut huge = gif(40, 40, 2);
        huge.resize(16 * 1024 * 1024 + 1, 0);
        assert!(call("stage_gif", json!({ "circleId": "", "dataBase64": b64(&huge) })).await.is_err());
        let q = e.emoji_qa_section();
        assert_eq!(q["last_gif"]["attached"], false);
        assert_eq!(q["last_gif"]["animated"], true);

        // The QA section reflects the converged state.
        assert_eq!(q["circle_set"].as_array().unwrap().len(), 2);
        assert_eq!(q["inline"]["resolved"], 2); // the post and the comment
        assert_eq!(q["inline"]["unresolved"], 0);
        assert_eq!(q["reaction_chips"]["gif"], 1);
    }

    #[tokio::test]
    async fn motion_mode_persists_and_the_report_feeds_the_qa_section() {
        let (e, _) = new_engine(204);
        let eng = Eng(&e);
        assert_eq!(dispatch(eng, "motion_mode", &serde_json::Value::Null).await.unwrap(), "auto");
        dispatch(eng, "set_motion_mode", &json!({ "mode": "tap" })).await.unwrap();
        assert_eq!(dispatch(eng, "motion_mode", &serde_json::Value::Null).await.unwrap(), "tap");
        dispatch(eng, "set_motion_mode", &json!({ "mode": "bogus" })).await.unwrap();
        assert_eq!(e.motion_mode(), "auto", "an unknown mode is auto");
        dispatch(eng, "emoji_motion_report", &json!({ "playing": 1, "resting": 4, "maxPlayingLarge": 1 })).await.unwrap();
        let m = e.emoji_qa_section()["motion"].clone();
        assert_eq!((m["mode"].as_str(), m["playing"].as_u64(), m["resting"].as_u64(), m["max_playing_large"].as_u64()),
                   (Some("auto"), Some(1), Some(4), Some(1)));
    }

    #[tokio::test]
    async fn dispatch_runs_commands_with_camel_case_args_and_optional_ones_left_out() {
        let (e, _) = new_engine(201);
        let eng = Eng(&e);
        // Unit return → null; `music`, `muteVideo`, `retentionSecs` are Options and simply absent.
        let out = dispatch(eng, "post", &json!({ "circleId": "", "body": "via dispatch", "media": [] })).await;
        assert_eq!(out, Ok(serde_json::Value::Null));
        // A DTO list comes back as plain JSON, snake_case fields as the desktop UI has always read.
        let feed = dispatch(eng, "feed", &json!({ "circleId": "" })).await.unwrap();
        assert_eq!(feed[0]["body"], "via dispatch");
        assert_eq!(feed[0]["is_me"], true);
        // A scalar return, no arguments at all (and an empty/null args value is fine).
        let me = dispatch(eng, "my_node_hex", &serde_json::Value::Null).await.unwrap();
        assert_eq!(me, json!(e.node_id_hex()));
        // snake_case keys are accepted too.
        let again = dispatch(eng, "feed", &json!({ "circle_id": "" })).await.unwrap();
        assert_eq!(again.as_array().map(Vec::len), Some(1));
    }

    #[tokio::test]
    async fn dispatch_reports_unknown_bad_args_and_command_failures_differently() {
        let (e, _) = new_engine(202);
        let eng = Eng(&e);
        assert_eq!(dispatch(eng, "no_such_command", &json!({})).await, Err(DispatchError::Unknown));
        // Desktop-only commands are not here: the host answers those itself.
        assert_eq!(dispatch(eng, "instagram_run", &json!({})).await, Err(DispatchError::Unknown));
        match dispatch(eng, "feed", &json!({ "circleId": 7 })).await {
            Err(DispatchError::BadArgs(m)) => assert!(m.contains("circleId"), "{m}"),
            other => panic!("expected BadArgs, got {other:?}"),
        }
        match dispatch(eng, "feed", &json!({})).await {
            Err(DispatchError::BadArgs(m)) => assert!(m.contains("circleId"), "{m}"),
            other => panic!("a required argument left out must be BadArgs, got {other:?}"),
        }
        // A command that returns Err(String) is a Failure carrying its message, not a value.
        let r = dispatch(eng, "edit_post", &json!({ "circleId": "", "target": "nope", "body": "x" })).await;
        assert!(matches!(r, Err(DispatchError::Failed(_))), "{r:?}");
    }

    #[tokio::test]
    async fn async_commands_are_awaited() {
        let (e, _) = new_engine(203);
        let hex = "ab".repeat(32);
        crate::engine::testing::prefs_of(&e).ensure_relay_entry(&hex, Some("R"), false, true);
        let r = dispatch(Eng(&e), "forget_relay", &json!({ "nodeHex": hex.clone() })).await;
        assert!(r.is_ok(), "{r:?}");
        assert!(!crate::engine::testing::prefs_of(&e).relay_is_active(&hex));
    }
}

//! On-device persistence: the master seed in the OS secure store (Windows Credential
//! Manager / macOS Keychain / Linux Secret Service) — keys never leave the device, the
//! same rule the iOS Keychain and Android Keystore enforce — plus a small JSON prefs file
//! and the binary social-state blob on disk in the app data directory.

use crate::fs;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, Context, Result};
// The OS secret store natively; a reserved corner of `crate::fs` in a browser. Same `Entry` API.
use crate::secrets as keyring;
use base64::Engine as _;
use serde::{Deserialize, Serialize};

const SERVICE: &str = "com.blaineam.haven";
const SEED_ACCOUNT: &str = "master-seed";
const S3_SECRET_ACCOUNT: &str = "s3-secret-key";

/// Resolved app-data paths. `base` is the global Haven data dir (holds the cross-identity
/// `identities.json`); `root` is the *active identity's* data dir (its state/prefs/media/relay).
/// For the first/legacy identity `root == base` so existing installs keep their files in place;
/// additional identities live under `base/identities/<node_hex>/`.
#[derive(Clone)]
pub struct Paths {
    pub base: PathBuf,
    pub root: PathBuf,
}

impl Paths {
    pub fn resolve() -> Result<Self> {
        Self::resolve_for("")
    }

    /// Resolve paths for a specific identity data subdir (relative to `base`; `""` = legacy root).
    pub fn resolve_for(dir_rel: &str) -> Result<Self> {
        // QA/dev override: `HAVEN_DESKTOP_DATA` points the WHOLE data tree (base AND identity
        // root) at one directory, so a scratch instance is hermetic — it can run alongside a live
        // fleet without touching `~/Library/Application Support/Haven` at all. The QA scripts
        // already treat this variable as "the dir that holds prefs.json", so `dir_rel` is
        // deliberately ignored: the override names the exact directory to use. Unset ⇒ unchanged.
        // Compiled into debug/QA builds and the agent only: a release build ignores the variable, so
        // whatever launches it cannot redirect where it keeps its data.
        #[cfg(any(debug_assertions, feature = "qa-env"))]
        if let Ok(dir) = std::env::var("HAVEN_DESKTOP_DATA") {
            let dir = dir.trim();
            if !dir.is_empty() {
                let base = PathBuf::from(dir);
                create_private_dir(&base).with_context(|| format!("create {}", base.display()))?;
                return Ok(Self { base: base.clone(), root: base });
            }
        }
        // A browser has no data directory: the tree lives in `crate::fs` under a fixed root, which
        // the page maps onto its own storage.
        #[cfg(target_arch = "wasm32")]
        let base = PathBuf::from("/haven");
        #[cfg(not(target_arch = "wasm32"))]
        let base = dirs::data_dir().ok_or_else(|| anyhow!("no data dir"))?.join("Haven");
        // Owner-only on Unix (0700): the tree holds the engine state, prefs and media cache.
        create_private_dir(&base).with_context(|| format!("create {}", base.display()))?;
        let root = if dir_rel.is_empty() { base.clone() } else { base.join(dir_rel) };
        create_private_dir(&root).with_context(|| format!("create {}", root.display()))?;
        Ok(Self { base, root })
    }

    /// The cross-identity roster file (always at `base`, never per-identity).
    pub fn identities_file(&self) -> PathBuf {
        self.base.join("identities.json")
    }
    pub fn state_file(&self) -> PathBuf {
        self.root.join("haven_social_state.bin")
    }
    /// The spare: the bytes last saved to the state file, under a name no older version knows. A version from
    /// before the state was sealed can't read it, starts empty and saves that over it; this is what survives.
    pub fn state_spare_file(&self) -> PathBuf {
        self.root.join("haven_social_state.spare")
    }
    pub fn prefs_file(&self) -> PathBuf {
        self.root.join("prefs.json")
    }
    /// Local-only multi-circle post groups (see `postgroups`).
    pub fn post_groups_file(&self) -> PathBuf {
        self.root.join("post-groups.json")
    }
    pub fn scheduled_file(&self) -> PathBuf {
        self.root.join("scheduled.json")
    }
    /// The half-finished Instagram import, so a relaunch can pick it back up. DEVICE-LOCAL and
    /// never self-synced: it names a path on THIS machine's disk, which means nothing on a phone.
    pub fn instagram_import_file(&self) -> PathBuf {
        self.root.join("instagram-import.json")
    }
    pub fn relay_dir(&self) -> PathBuf {
        self.root.join("relay")
    }
    pub fn media_dir(&self) -> PathBuf {
        self.root.join("media")
    }
    /// Last-converged self-sync `AccountState` (binary CRDT blob) for change detection.
    pub fn selfsync_state_file(&self) -> PathBuf {
        self.root.join("selfsync-state.bin")
    }
    /// This device's stable 32-byte self-sync id (random, generated once, NEVER synced).
    pub fn selfsync_device_file(&self) -> PathBuf {
        self.root.join("selfsync-device.bin")
    }
}

/// The user's chosen, signed-at-broadcast business card.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Profile {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub bio: String,
    #[serde(default)]
    pub link: String,
    #[serde(default)]
    pub emoji: String,
    /// Base64 JPEG/PNG avatar (small), empty if none.
    #[serde(default)]
    pub avatar: String,
}

/// A known contact (their verified identity + display name).
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Contact {
    pub id_hex: String,
    pub name: String,
    pub verify_hex: String,
    /// Appearance from their signed profile card (hello handshake): chosen emoji, avatar as a
    /// `data:image/jpeg;base64,…` URL, and the card's bio/link. Empty until their card is seen —
    /// iOS/macOS have stored these since the card shipped (ContactsStore.setCard); desktop dropped
    /// the blob, which is why every peer rendered as initials.
    #[serde(default)]
    pub emoji: String,
    #[serde(default)]
    pub avatar: String,
    #[serde(default)]
    pub bio: String,
    #[serde(default)]
    pub link: String,
}

/// One configured relay's metadata (deactivate-not-erase model — mirrors iOS `RelayEntry`).
///
/// `hex` is the iroh node id (64-hex) for a Haven relay, or a synthetic `s3:<bucket>` id for an
/// S3 bucket relay, so the same `relays` association map can address both kinds. The *associations*
/// (which circle uses which relay) still live in `Prefs::relays`; this record layers the per-relay
/// metadata (name / active / last-seen / isS3) on top. "Removing" a relay flips `active=false`
/// (keeping its config) instead of erasing it; only `purge_stale` truly deletes — and only entries
/// that are BOTH inactive AND unseen for > 7 days.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct RelayEntry {
    pub hex: String,
    pub name: String,
    pub active: bool,
    #[serde(default)]
    pub last_seen_ms: u64,
    #[serde(default)]
    pub is_s3: bool,
    /// Plain-HTTP interface of this relay (LAN + optional public URLs) — the DEFAULT cross-NAT
    /// media transport (the iroh blob ALPN drops datagrams on pure-relay cross-NAT paths).
    /// Learned from the sealed frame-19 announce; empty = iroh-only relay.
    #[serde(default)]
    pub http_urls: Vec<String>,
    /// Shared relay secret folded into each request signature (travels ONLY inside sealed
    /// announces, and is never put on the wire — see `Engine::http_auth`).
    #[serde(default)]
    pub http_token: String,
    /// When this relay was last (re-)ADOPTED (unix ms). Rides the announce so a member who FORGOT it
    /// earlier reactivates only on a NEWER re-add (LWW); a stale echo carries the older stamp and loses.
    /// 0 = unknown (legacy). Mirrors iOS/Android `addedAtMs`.
    #[serde(default)]
    pub added_at_ms: u64,
    /// Public HTTPS URL of this relay's embedded iroh-relay (DERP) fabric role. When set, peers
    /// prefer it over n0 for NAT fallback. Empty = use n0 (or another relay's DERP).
    #[serde(default)]
    pub derp_url: String,
    /// Public TURN URLs for WebRTC ICE (`turn:host:port`). When fabric is active and non-empty,
    /// clients use these for WebRTC media ICE (else STUN for srflx).
    #[serde(default)]
    pub turn_urls: Vec<String>,
    /// TURN username (default `haven`).
    #[serde(default)]
    pub turn_user: String,
    /// TURN password (long-lived secret from the relay). Travels only inside sealed announces.
    #[serde(default)]
    pub turn_pass: String,
    /// True when the OWNER added this relay: typed or scanned it, hosted it on this device, or it
    /// arrived in a frame signed by their own account. False when only a circle announcement
    /// introduced it. Only an owner-added relay may be reached at a private / tailnet address or
    /// describe itself at one; an announced relay is judged by the public-https predicate every
    /// time, so being "already held" never promotes it. An entry saved before this field existed
    /// loads as true and is settled ONCE by [`Prefs::migrate_relay_owner_provenance`]: it keeps
    /// owner trust only when an address it stores fails the public-https rule (so an announcement
    /// could not have taught it); every other one becomes an announced relay.
    #[serde(default = "owner_added_legacy")]
    pub owner_added: bool,
    /// Set by the upgrade settle when an entry lost owner trust but its provenance is really unknown
    /// (it is addressed by a public-looking DNS name, which an announcement or a split-horizon home
    /// network could both explain). It does nothing by itself: only if a connection to the relay is
    /// later refused because the name resolves to a private or tailnet address does the app ask the
    /// owner, once, whether to keep using it on their home network. Cleared by that answer or by the
    /// owner adding the relay themselves.
    #[serde(default)]
    pub owner_trust_unsure: bool,
}

/// The value of an entry saved before the field existed. Only the one-time provenance migration
/// ever sees it: it rewrites every entry, and every later save writes the field explicitly.
fn owner_added_legacy() -> bool {
    true
}

/// A deleted relay, kept just long enough to undo the deletion (see `Prefs::erased_relays`).
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ErasedRelay {
    pub entry: RelayEntry,
    /// The circles it served, so a restore puts it back where it was rather than nowhere.
    #[serde(default)]
    pub circles: Vec<String>,
    #[serde(default)]
    pub was_default: bool,
    #[serde(default)]
    pub erased_at: u64,
}

/// Erase an inactive+unseen relay entry after this long (7 days), matching iOS `staleAfterMs`.
pub const RELAY_STALE_AFTER_MS: u64 = 7 * 24 * 3600 * 1000;

/// Default short display name for a relay hex (Haven node or `s3:` synthetic id).
pub fn relay_short_name(hex: &str) -> String {
    if let Some(bucket) = hex.strip_prefix("s3:") {
        format!("S3 · {}", &bucket[..bucket.len().min(16)])
    } else {
        format!("Relay · {}…", &hex[..hex.len().min(8)])
    }
}

/// Non-secret config for a BYO S3/R2/B2 bucket (the secret key lives in the keychain).
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct S3Public {
    pub endpoint: String,
    pub region: String,
    pub bucket: String,
    pub access_key: String,
    #[serde(default)]
    pub prefix: String,
}

/// One kept story — a snapshot of a story held on the author's own profile past the 24h window.
///
/// Music is FLATTENED rather than holding the FFI track type: that is generated binding glue, not a
/// storage format, and pinning a persisted format to it would break on the next regeneration.
///
/// Field names are camelCase to match iOS `KeptStoriesStore.Kept` — this struct's JSON IS the
/// cross-platform self-sync wire, so the names must not drift. Optionals are skipped when absent,
/// matching Swift's JSONEncoder, so a record written here round-trips through a phone unchanged.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct KeptStory {
    /// The original event id, so a story is kept at most once.
    pub id: String,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub media: Vec<String>,
    #[serde(default)]
    pub created_at: u64,
    /// When it was kept — the LWW clock for merging this entry against a sibling's tombstone.
    /// Optional so records written before syncing existed still decode.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kept_at: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub music_catalog_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub music_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub music_artist: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub music_artwork_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub music_duration_ms: Option<u64>,
}

/// The `setting:keptStories` self-sync payload: the collection PLUS its tombstones, so the merge is
/// per-entry rather than a wholesale collection swap. Mirrors iOS `KeptStoriesStore.Wire`.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct KeptStoriesWire {
    #[serde(default)]
    pub kept: Vec<KeptStory>,
    #[serde(default)]
    pub removed: std::collections::HashMap<String, u64>,
}

/// Everything that lives in `prefs.json` (mirrors the Android SharedPreferences set).
#[derive(Clone, Debug, Serialize, Deserialize, Default)]
pub struct IssuedFriendInvite {
    pub ticket: String,
    pub issued_at: u64,
    #[serde(default)]
    pub consumed_at: u64,   // 0 = still live
    /// Written by versions whose links held ONE request; read once into [`Self::guests`].
    #[serde(default)]
    pub acceptor_hex: String,
    /// Everybody who has answered this link. A link is not used up by an answer: it ends when it
    /// expires or is replaced (`consumed_at`).
    #[serde(default)]
    pub guests: Vec<InviteGuest>,
}

/// One friend's answer to one of my links.
#[derive(Clone, Debug, Serialize, Deserialize, Default, PartialEq)]
pub struct InviteGuest {
    /// Their slot, 64 hex; empty = the key all of a link's older-version guests share.
    #[serde(default)]
    pub slot: String,
    pub acceptor_hex: String,
    #[serde(default)]
    pub seen_at: u64,
    #[serde(default)]
    pub granted_at: u64,   // 0 = not approved (yet)
}

/// A connection request that has not been answered, kept so it is still there at the next start
/// even when the relay that carried it cannot be reached.
#[derive(Clone, Debug, Serialize, Deserialize, Default)]
pub struct SavedFriendRequest {
    pub id_hex: String,
    pub name: String,
    pub verify_hex: String,
    pub bundle_b64: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
pub struct AcceptedFriendInvite {
    pub ticket: String,
    pub accepted_at: u64,
    #[serde(default)]
    pub drop_landed: bool,
    #[serde(default)]
    pub granted: bool,
    /// My own slot on their link, 64 hex; empty = a request sent before slots existed.
    #[serde(default)]
    pub slot: String,
    /// When the request last reached one of their relays (0 = never, or before this was kept).
    #[serde(default)]
    pub landed_at: u64,
    /// An earlier version also left my request at the link's shared key: an answer may come there.
    #[serde(default)]
    pub shared: bool,
    /// What is parked can be opened by the link's owner only (false = sent by an earlier version).
    #[serde(default)]
    pub sealed: bool,
}

/// Most relays one circle's pool may hold, as far as announces from members can grow it.
pub const MAX_RELAYS_PER_CIRCLE: usize = 16;
/// Most relay entries this device keeps in total (a family has a handful; this is only a ceiling).
pub const MAX_RELAY_ENTRIES: usize = 64;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Prefs {
    #[serde(default)]
    pub profile: Profile,
    /// The history hand-off (`engine::historyhandoff`): what this device asked my other devices
    /// for and how far it has read, and the runs it is serving to them.
    #[serde(default)]
    pub held_posts: Vec<crate::engine::heldposts::HeldPost>,
    #[serde(default)]
    pub history_want: Option<crate::engine::historyhandoff::Want>,
    #[serde(default)]
    pub history_serves: std::collections::HashMap<String, crate::engine::historyhandoff::Serve>,
    /// Per-item media keys (`engine::mediakeys`): this device's own ask, and the jobs it is
    /// working through for my other devices.
    #[serde(default)]
    pub media_key_want: Option<crate::engine::mediakeys::KeyWant>,
    #[serde(default)]
    pub media_key_jobs: std::collections::HashMap<String, crate::engine::mediakeys::KeyJob>,
    /// Offline friend invites (docs/OFFLINE-FRIEND-INVITES.md): tickets I issued, so the
    /// mailbox pass can poll for parked acceptances and approvals can write grants. Mirrors
    /// iOS FriendInviteStore.issued (there: UserDefaults haven.friendInvites.issued).
    #[serde(default)]
    pub friend_invites_issued: Vec<IssuedFriendInvite>,
    /// Tickets I accepted: park the drop until it lands, then poll for the grant. Mirrors
    /// iOS FriendInviteStore.accepted.
    #[serde(default)]
    pub friend_invites_accepted: Vec<AcceptedFriendInvite>,
    /// Connection requests nobody has answered yet.
    #[serde(default)]
    pub friend_requests: Vec<SavedFriendRequest>,
    /// Accounts whose request was ignored → unix seconds. They stay quiet for a month, or until
    /// they answer a link made after that. Never sent anywhere.
    #[serde(default)]
    pub friend_requests_ignored: std::collections::HashMap<String, u64>,
    #[serde(default)]
    pub contacts: Vec<Contact>,
    #[serde(default)]
    pub blocked: Vec<String>,
    /// Members explicitly removed from a circle, as "circleId|hex". Severances — propagated to our own
    /// devices as intentional `removal:` = 1 records (not inferred from absence) and used to suppress
    /// re-adding the member on an additive re-sync, and to hide their posts/calls. Mirrors iOS/Android.
    #[serde(default)]
    pub circle_removals: Vec<String>,
    /// Removals we deliberately CLEARED (re-added the person). Kept — not deleted — so self-sync can
    /// publish the clear as `removal:<key>` = 0, an explicit newer LWW write that supersedes the stale
    /// removal on our other devices (grow-only removals re-severed a re-added friend on every pass).
    #[serde(default)]
    pub circle_removals_cleared: Vec<String>,
    /// Legacy single-relay-per-circle map (migrated into `relays` on load; kept for back-compat).
    #[serde(default)]
    pub relay_nodes: std::collections::HashMap<String, String>,
    /// circleId -> ordered list of relay node hexes. Posts are mirrored to every relay
    /// (redundancy) and read from all of them (graceful fallback if one is down).
    #[serde(default)]
    pub relays: std::collections::HashMap<String, Vec<String>>,
    /// Relays the user explicitly FORGOT/deactivated — auto-learn (frame-19 announce / self-sync) must
    /// not resurrect a user-forgotten relay while it's inactive, or Forget is a visible no-op. A deliberate
    /// re-announce DOES reactivate it (handle_relay_node clears the suppression + active=true). Cleared on
    /// explicit re-adoption / reactivation. Mirrors iOS/Android.
    #[serde(default)]
    pub suppressed_relays: Vec<String>,
    /// When each relay was FORGOTTEN (unix ms), for LWW against a re-announce's addedAt. A re-add newer
    /// than the forget reactivates; a forget newer than the last add keeps it dead — so a relay's owner
    /// merely REOPENING the app (re-announcing the relay's older adoption time) can't resurrect a relay
    /// the user deleted. Mirrors iOS/Android `forgotAt`.
    #[serde(default)]
    pub forgot_at_relays: std::collections::HashMap<String, u64>,
    /// When each relay was RE-ADDED after a delete (unix ms), for the self-sync LWW gate against a
    /// sibling's deletion. Published as `relay-readd:<hex>`; a re-add NEWER than a sibling's
    /// `relay-removal:` un-forgets the relay fleet-wide, while a delete newer than the last re-add keeps
    /// it dead — so a stale re-add can't resurrect a relay the user has since deleted. Mirrors iOS
    /// `clearedRelayForgets` (UserDefaults `haven.relay.forgotAt.cleared`).
    #[serde(default)]
    pub cleared_relay_forgets: std::collections::HashMap<String, u64>,
    /// Per-relay metadata (name / active / last-seen / isS3), keyed by hex. The config survives a
    /// deactivation here so a relay can be turned back on without re-pasting anything. Mirrors iOS
    /// `RelayMailboxStore.entries` (UserDefaults key `haven.relay.entries`).
    #[serde(default)]
    pub relay_entries: std::collections::HashMap<String, RelayEntry>,
    /// Relays the user DELETED, archived so the delete can be undone. `erase_relay` drops the live
    /// entry, every circle association and the default pick, so nothing about a deleted relay survives
    /// otherwise — and a relay is a 64-character node id, not something anyone re-adds from memory.
    /// Capped + TTL'd in `Engine::erase_relay`. Mirrors iOS `RelayMailboxStore.erasedRelays`.
    #[serde(default)]
    pub erased_relays: std::collections::HashMap<String, ErasedRelay>,
    /// Shared relay secret for OUR hosted relay's plain-HTTP interface (generated once at first
    /// host). A pre-filter mixed into request signatures — membership is what authorizes.
    #[serde(default)]
    pub relay_http_token: String,
    /// Long-lived TURN password for OUR hosted relay (username `haven`). Generated once, like
    /// [`relay_http_token`]. Travels only inside sealed frame-19 / interface.json.
    #[serde(default)]
    pub relay_turn_token: String,
    /// Optional public URL for OUR hosted relay's HTTP interface (port-forward / reverse proxy /
    /// tunnel) — announced ahead of the LAN address when set.
    #[serde(default)]
    pub relay_public_url: String,
    /// When true and `relay_public_url` is empty, start a Cloudflare Quick Tunnel so remote
    /// members can fetch media over HTTPS without port-forwarding. Default true.
    /// `Option` so older prefs files without the field resolve to ON via [`Prefs::auto_tunnel`].
    #[serde(default)]
    pub relay_auto_tunnel: Option<bool>,
    /// Cloudflare Zero Trust tunnel install token. Paired with `relay_public_url` so bundled
    /// cloudflared runs a **named** connector for a stable custom domain.
    #[serde(default)]
    pub relay_cf_tunnel_token: String,
    /// Front-door mode: `"auto"` | `"manual"` | `"bundled"`.
    /// - **manual** — operator runs tunnel/proxy; Haven only announces `relay_public_url`
    ///   (proper path if free/token Cloudflare options go away).
    /// - **bundled** — Haven runs cloudflared with token + custom domain.
    /// - **auto** — free trycloudflare when no URL; infer manual/bundled from fields.
    #[serde(default)]
    pub relay_front_door: Option<String>,
    /// Optional dedicated public HTTPS base for OUR hosted iroh-relay (DERP) fabric role.
    /// Distinct from [`relay_public_url`] (media `:8674`) when the operator uses a sibling
    /// hostname or separate path-routed front door for `:3340`. Empty → named/manual reuse the
    /// media URL; free auto still spins a second trycloudflare origin.
    #[serde(default)]
    pub relay_derp_url: String,
    /// Serve the web client from OUR hosted relay (under `/app/` on its public origin), so circle
    /// members can link a browser as one of their devices. **Off by default**: a web session's code
    /// is delivered by this relay and by whatever sits in front of it, and whoever delivers it can
    /// change it. See `docs/WEB-PARITY.md` § "What the web client trusts".
    #[serde(default)]
    pub relay_web_access: bool,
    /// The owner's explicit choice about the legacy (node-id-free) request signature on the relay
    /// THIS device hosts: `Some(false)` refuses it, `Some(true)` keeps accepting it, `None` follows
    /// the default (on for an install that existed before 2027-03-01, off for one created after).
    #[serde(default)]
    pub hosted_relay_legacy_auth: Option<bool>,
    /// Set once [`Prefs::migrate_relay_owner_provenance`] has settled which saved relays are the
    /// owner's. Never cleared.
    #[serde(default)]
    pub relay_owner_migrated: bool,
    /// When this install first ran, in ms: recorded by the first `Prefs::load` that finds no prefs
    /// file, and `0` when the first load of this build finds an existing one (an install that
    /// predates the record). Never changes afterwards, and an identity erase keeps it. It decides the
    /// dated default of the legacy request signature on the relay this device hosts (off for an
    /// install first run on or after 2027-03-01). `None` only until that first load has run.
    #[serde(default)]
    pub install_first_run_ms: Option<u64>,
    /// Local notification preview detail: "full" | "private" | "minimal" (Apple/Android parity).
    #[serde(default)]
    pub notification_detail: Option<String>,
    /// Super data saver — device-local (Apple parity).
    #[serde(default)]
    pub super_data_saver: bool,
    /// Low-data level: `"normal"` | `"low"` | `"ultra"` (docs/SATELLITE-DESIGN.md §5). Device-local.
    ///
    /// Desktop has no path monitor, so this is chosen rather than detected — see
    /// `commands::low_data_state`. `None` means never set, which resolves to `"normal"` unless
    /// [`Self::super_data_saver`] is on.
    #[serde(default)]
    pub low_data_level: Option<String>,
    /// Settings → Motion: `"auto"` | `"tap"` | `"never"` (how animated GIFs / emoji play).
    /// `None` = never chosen = `"auto"`. Device-local.
    #[serde(default)]
    pub motion_mode: Option<String>,
    /// Relay → the emoji pack id pinned the first time that relay showed one (see `relayemoji`).
    #[serde(default)]
    pub relay_emoji_pins: std::collections::BTreeMap<String, String>,
    /// Also send original media companions when attaching (Apple parity).
    #[serde(default)]
    pub send_original: bool,
    /// The all-circles DEFAULT relay hex (every present + future circle inherits it). Empty = none.
    /// Mirrors iOS `haven.relay.default`.
    #[serde(default)]
    pub default_relay: String,
    /// Which circles may inherit the default relay (engine-maintained snapshot, never persisted):
    /// a friend's relay is not inherited by a circle that friend is not in. See [`crate::relayscope`].
    #[serde(skip)]
    pub relay_scope: crate::relayscope::RelayScope,
    /// Device ids learned from a contact's INVITE LINK (`?d=` dial hints), keyed by lowercased
    /// account hex. The only dialable ids for a device-seed friend until their signed roster
    /// (frame 27) arrives — which the hint itself makes possible. Mirrors iOS/Android.
    #[serde(default)]
    pub device_hints: std::collections::HashMap<String, Vec<String>>,
    /// Retention window in seconds for the viewer's own auto-prune (None = keep all).
    #[serde(default)]
    pub retention_secs: Option<u64>,
    /// BYO bucket config (non-secret); `None` until configured.
    #[serde(default)]
    pub s3: Option<S3Public>,
    /// Auto-host the in-process relay on app launch (so launch-on-login = always-on relay).
    #[serde(default)]
    pub host_on_launch: bool,
    /// Global "play video sound" toggle (iOS parity): feed videos start muted; flipping this unmutes all.
    #[serde(default)]
    pub video_sound_on: bool,
    /// Per-DM "cleared before" watermark (circleId -> epoch ms). Deleting a conversation records now() here;
    /// because a DM's circle id is deterministic, a re-started/re-synced DM would otherwise restore old
    /// messages (true network deletion is impossible in P2P). The watermark hides everything older, so a
    /// re-started DM shows fresh. Mirrors iOS `haven.dm.clearedBefore`.
    #[serde(default)]
    pub dm_cleared_before: std::collections::HashMap<String, u64>,
    /// Per-DM READ watermark (circleId -> epoch ms). A message is unread when it's inbound and newer
    /// than its conversation's watermark; only actually viewing the thread advances it. Monotonic
    /// (never moves backward), which makes the cross-device merge trivial: per-key MAX via the
    /// `setting:dmLastRead` self-sync key. Mirrors iOS `DMReadStore`.
    #[serde(default)]
    pub dm_last_read: std::collections::HashMap<String, u64>,
    /// Watermark for DMs with no `dm_last_read` entry yet — stamped ONCE at first run so the day
    /// this feature ships, pre-existing history doesn't light every conversation up as unread.
    #[serde(default)]
    pub dm_read_seeded_at: u64,
    /// Pinned DM conversation ids, in pin order (the UI caps at 6). Synced across my devices as
    /// `setting:pinnedDMs` (newline-joined, last-writer-wins) — mirrors iOS `DMPinStore`.
    #[serde(default)]
    pub pinned_dms: Vec<String>,
    /// Activity-list "seen up to" watermark (unix ms): activity rows at/before this are read, newer
    /// ones badge the bell. MONOTONIC — merged per-key MAX via `setting:activitySeenAt`, the same
    /// shape as `dm_last_read`, so opening the bell on one device clears the badge on all of them.
    #[serde(default)]
    pub activity_seen_at: u64,
    /// DEVICE-LOCAL "keep on this device" set (#2): media refs the user asked to retain here, exempt
    /// from EVERY cleanup path (orphan sweep, the age/size limit sweep, and the cleanup screen marks
    /// them ineligible). NOT synced to other devices. Refs stored verbatim; callers union each ref's
    /// on-disk storage_name into the sweep keep-sets. Mirrors iOS `PinnedMediaStore`.
    #[serde(default)]
    pub pinned_media: Vec<String>,
    /// DON'T-RETRY set for "re-optimize media I already shared" (see `reoptimize.rs`): refs whose
    /// re-encode FAILED, or came back no smaller than the original.
    ///
    /// Persisted because otherwise every scan would re-decide the same thing forever, burning a
    /// decrypt-and-probe per blob per tap for an answer we already have. BOUNDED
    /// (`reoptimize::SKIP_SET_LIMIT`) because an unbounded don't-retry list is just a slower leak.
    /// DEVICE-LOCAL and never synced: it records what THIS machine's encoder could not improve, which
    /// is not a fact about the account.
    #[serde(default)]
    pub reoptimize_skipped: Vec<String>,
    /// Stories the user chose to KEEP — held on their own profile after the 24h story window closes.
    ///
    /// A story is an ordinary post with a 24h retention, so the event itself is purged on schedule
    /// everywhere, for everyone. Keeping one therefore can't mean "stop it expiring": it means
    /// holding our OWN snapshot of it, which is why this stores the story's content rather than a
    /// reference to an event that is about to stop existing. Keep does NOT re-publish — a kept story
    /// still leaves everyone's story row on schedule; only profile surfaces revive the snapshot.
    ///
    /// Keeping also PINS the media (see `pinned_media`), or the cleanup sweeps reclaim the blobs once
    /// the event is gone and a kept story becomes a row of "no longer available" placeholders.
    ///
    /// SYNCED per ENTRY with tombstones (`kept_stories_removed`), NOT last-writer-wins: keeping story
    /// A on the phone and story B here must end with BOTH kept. Mirrors iOS `KeptStoriesStore`; the
    /// JSON field names below are that type's wire format and must not drift from it.
    #[serde(default)]
    pub kept_stories: Vec<KeptStory>,
    /// Un-kept story ids and WHEN. Absence is NOT removal — a lesson this codebase already paid for
    /// once, when additive-only self-sync silently resurrected deleted things. Without a tombstone a
    /// sibling's stale copy would quietly re-add every story the user un-kept. Bounded on write.
    #[serde(default)]
    pub kept_stories_removed: std::collections::HashMap<String, u64>,
    /// DEVICE-LOCAL "deliberately evicted, do-not-auto-refetch" set (#3/#4): refs whose LOCAL blob was
    /// removed on purpose (cleanup screen selection of a still-referenced item, or the age/size limit
    /// sweep) while the EVENT still lives. The missing-media sweep must NOT auto-refetch these (that
    /// would silently undo the freed space) — they render as an explicit "Download N" placeholder and
    /// re-fetch only on tap. Keyed by ref/bare-hash storage_name -> last-known bytes. Mirrors iOS
    /// `EvictedMediaStore`.
    #[serde(default)]
    pub evicted_media: std::collections::HashMap<String, u64>,
    /// Browsers this account revoked whose push registration the worker has not yet been told to
    /// drop (device hex). Sent until the worker answers; see `Engine::flush_web_push_revokes`.
    #[serde(default)]
    pub web_push_revokes: Vec<String>,
    /// Media we've asked an AUTHOR to put back (frame 31), awaiting their "it's back" (frame 32).
    ///
    /// A relay sweeps media on the operator's retention and a post outlives its blob, so "No longer
    /// available" is a permanent dead end even though the author usually still holds the original.
    /// This records that we want it — and gates acting on frame 32, so an unsolicited "it's back"
    /// from a contact can't make us fetch things we never asked about. Device-local, never synced.
    /// Insertion-ordered by convention and bounded on write. Mirrors iOS `MediaWantedStore`.
    #[serde(default)]
    pub media_wanted: Vec<String>,
    /// The subset of [`media_wanted`] a PERSON asked for. Only these earn the "it's back"
    /// notification: the held-but-unreadable sweep asks automatically, constantly, for media the
    /// user has never heard of, and announcing each repair turned a quiet night into a stack of
    /// "X put back the media you asked for". `media_wanted` alone cannot tell the two apart because
    /// both write to it. (Android split these in 1.2.1; Apple and desktop were left behind — the
    /// parity gap this closes.)
    #[serde(default)]
    pub media_wanted_manual: Vec<String>,
    /// How much of your circles' media THIS host is willing to keep, and for how long — the in-app
    /// equivalent of the headless relay's `--media-max-age-days` / `--media-max-bytes`. Volunteering
    /// a machine shouldn't mean volunteering the whole disk, and until these existed the in-app relay
    /// always ran unlimited media.
    ///
    /// `0` on either means "no limit" for that dimension, so either can be set independently; with
    /// both set the sweep applies whichever frees space first. The mailbox TTL is deliberately NOT
    /// exposed — undelivered messages are a delivery guarantee, not disposable cache.
    ///
    /// Read at ATTACH time, so a change applies when the relay next starts.
    ///
    /// `Option`, resolved through [`Prefs::relay_media_limits`], specifically so `derive(Default)`
    /// can't silently mean "unlimited" on a fresh install: `None` is "the user hasn't chosen", which
    /// resolves to the generous-but-finite defaults, while `Some(0)` is a deliberate "no limit".
    /// A plain `u32` here would have made every new install host without a cap.
    #[serde(default)]
    pub relay_media_max_age_days: Option<u32>,
    #[serde(default)]
    pub relay_media_max_bytes: Option<u64>,
    /// LOCAL media age cap in DAYS (#4): delete this device's cached blobs older than N days
    /// (0 = no age limit, the default). The event stays; the blob becomes a re-downloadable
    /// placeholder. Mirrors iOS `SettingsStore.localMediaMaxDays`.
    #[serde(default)]
    pub local_media_max_days: u32,
    /// LOCAL media size cap in GB (#4): keep this device's cached blobs under this many GB
    /// (0 = no size limit, the default). Oldest-first eviction; pinned blobs are never evicted.
    /// Mirrors iOS `SettingsStore.localMediaMaxGB`.
    #[serde(default)]
    pub local_media_max_gb: u32,
    /// FEED circle ids this device CREATED (Switch-Flip 1.0.7 §2): the local user is the authority
    /// root (creator) of these circles, so we re-pin `set_circle_creator(id, me)` on every launch and
    /// the pin propagates to members via the account-signed self-grant on the control lane. Only
    /// circles created here (never ones a friend invited us into) belong here. Device-local.
    #[serde(default)]
    pub created_circles: Vec<String>,
    /// One-time migration latch (Switch-Flip 1.0.7 §1): set once `retire_account_leaf()` has
    /// successfully shed this account's legacy bare `{account}` roster leaf, so an existing
    /// multi-device upgrader reaches the device-only shape live MLS keying + seed-drop retirement
    /// require. Sticky — never re-run once true; a fresh device-only install never needs it.
    #[serde(default)]
    pub account_leaf_retired: bool,
    /// One-time latch (1.0.8 media recovery): set once we've force-re-sealed + re-uploaded THIS
    /// account's own posted media, overwriting blobs a 1.0.7 build device-signed and froze so a
    /// friend could never open them. Sticky — a fresh 1.0.8+ install never posted a bad blob.
    #[serde(default)]
    pub media_resealed_v108: bool,
    /// Refs already confirmed overwritten on ≥1 destination by the recovery (resumable — a content-
    /// addressed blob is only repairable by the force-overwrite, which lands only on reachable dests,
    /// so we retry across launches until every held ref is confirmed).
    #[serde(default)]
    pub media_reseal_refs: Vec<String>,
    /// How many recovery passes have run — caps the retry so a user with no reachable destination
    /// (nothing was ever uploaded, nothing to repair) still stops.
    #[serde(default)]
    pub media_reseal_attempts: u32,
    /// LWW circle-member removal timestamps (key "circleId|hex" -> unix ms). Source of truth for a
    /// severance: a member is currently removed iff removed_at > readded_at. Replaces the grow-only
    /// `circle_removals` / `circle_removals_cleared` verdict with newest-wins, so a fresh removal beats a
    /// stale re-add and a fresh re-add beats an old removal (the fix for "removals don't stick / re-adds
    /// get re-severed" across a multi-device account). Published as `circle-removed:` / `circle-readd:`
    /// (8-byte LE ms), with the legacy `removal:` = 1/0 kept for older peers. Mirrors iOS ConnectionsStore.
    #[serde(default)]
    pub circle_removed_at: std::collections::HashMap<String, u64>,
    #[serde(default)]
    pub circle_readded_at: std::collections::HashMap<String, u64>,
    /// LWW contact-removal timestamps (idHex -> unix ms). Contacts sync additive-only, so a delete needs
    /// an explicit newest-wins tombstone to stick fleet-wide. Published as `contact-removed:` /
    /// `contact-readd:`. Mirrors iOS ContactsStore.
    #[serde(default)]
    pub contact_removed_at: std::collections::HashMap<String, u64>,
    /// This run started without the saved prefs: what is missing here was not removed by anybody.
    #[serde(skip)]
    pub lost: bool,
    #[serde(default)]
    pub contact_readded_at: std::collections::HashMap<String, u64>,
    /// LWW whole-circle / DM deletion timestamps (circleId -> unix ms). A circle is currently deleted iff
    /// deleted_at > recreated_at; self-sync honors it so deleting a DM/circle on one device deletes it on
    /// all of them instead of a sibling's `circle:` record resurrecting it. Published as `circle-deleted:`
    /// / `circle-recreated:`. Mirrors iOS CircleDeletionStore.
    #[serde(default)]
    pub circle_deleted_at: std::collections::HashMap<String, u64>,
    #[serde(default)]
    pub circle_recreated_at: std::collections::HashMap<String, u64>,
    /// LWW per-field profile-edit timestamps (field -> unix ms) for name/emoji/bio/link. A remote profile
    /// value wins only if it was edited more recently than ours (ends the profile ping-pong where
    /// "non-empty always wins" = "whoever synced last wins"). Published as `profile-at:<field>`. Mirrors
    /// iOS ProfileStore.fieldTs.
    #[serde(default)]
    pub profile_field_ts: std::collections::HashMap<String, u64>,
    /// LWW per-key synced-setting timestamps (setting key -> unix ms). Published as `setting-at:<key>`.
    /// Mirrors iOS SettingsStore.settingTs.
    #[serde(default)]
    pub setting_ts: std::collections::HashMap<String, u64>,
}

impl Prefs {
    /// BOUND the kept-story tombstones: they only need to outlive a sibling being offline, not
    /// forever. Trimmed to the newest 250 once past 500.
    pub fn trim_kept_tombstones(&mut self) {
        if self.kept_stories_removed.len() <= 500 {
            return;
        }
        let mut all: Vec<(String, u64)> = self.kept_stories_removed.drain().collect();
        all.sort_by(|a, b| b.1.cmp(&a.1));
        self.kept_stories_removed = all.into_iter().take(250).collect();
    }

    /// Merge a sibling's kept stories. Per ENTRY, not wholesale: keeping story A on the phone and
    /// story B here must end with BOTH kept, which a last-writer-wins collection swap would not do.
    ///
    /// An entry applies unless a NEWER tombstone exists for it; a tombstone applies unless the local
    /// copy was kept more recently — so re-keeping something later still wins in BOTH directions.
    ///
    /// Newly-arrived entries PIN their media here, so a story kept on another device survives THIS
    /// device's cleanup sweeps — otherwise it would sync in and then be silently reclaimed, leaving
    /// a row of "no longer available" placeholders. Dropped entries release only the blobs no other
    /// kept story still needs (a story shared twice can share refs).
    ///
    /// Lives on `Prefs` rather than the engine because `selfsync::apply_local` holds only `&mut
    /// Prefs`, and pinning is itself just a `Prefs` field.
    pub fn merge_kept_stories(&mut self, data: &[u8]) -> bool {
        let Ok(wire) = serde_json::from_slice::<KeptStoriesWire>(data) else { return false };
        let mut changed = false;
        for (id, ts) in wire.removed {
            if self.kept_stories_removed.get(&id).copied().unwrap_or(0) < ts {
                self.kept_stories_removed.insert(id, ts);
                changed = true;
            }
        }
        let mut to_pin: Vec<String> = Vec::new();
        for entry in wire.kept {
            let entry_at = entry.kept_at.unwrap_or(entry.created_at);
            // Un-kept more recently than it was kept — the tombstone wins.
            if self.kept_stories_removed.get(&entry.id).copied().unwrap_or(0) > entry_at {
                continue;
            }
            match self.kept_stories.iter().position(|k| k.id == entry.id) {
                Some(i) => {
                    if self.kept_stories[i].kept_at.unwrap_or(0) < entry_at {
                        self.kept_stories[i] = entry;
                        changed = true;
                    }
                }
                None => {
                    to_pin.extend(entry.media.iter().cloned());
                    self.kept_stories.push(entry);
                    changed = true;
                }
            }
        }
        // Apply tombstones newer than our own copy.
        let mut dropped: Vec<String> = Vec::new();
        for (id, ts) in self.kept_stories_removed.clone() {
            if let Some(i) = self.kept_stories.iter().position(|k| k.id == id) {
                if self.kept_stories[i].kept_at.unwrap_or(0) < ts {
                    dropped.extend(self.kept_stories.remove(i).media);
                    changed = true;
                }
            }
        }
        let still_needed: std::collections::HashSet<String> =
            self.kept_stories.iter().flat_map(|k| k.media.iter().cloned()).collect();
        for r in to_pin {
            if !self.pinned_media.contains(&r) {
                self.pinned_media.push(r);
            }
        }
        for r in dropped {
            if !still_needed.contains(&r) {
                self.pinned_media.retain(|p| *p != r);
            }
        }
        self.trim_kept_tombstones();
        changed
    }

    /// Generous but finite. An unbounded default is how a helpful relay quietly fills a disk, and
    /// whoever volunteers a machine is the least likely to go looking for a setting first.
    pub const DEFAULT_MEDIA_MAX_AGE_DAYS: u32 = 30;
    pub const DEFAULT_MEDIA_MAX_BYTES: u64 = 32 * 1024 * 1024 * 1024; // 32 GB

    /// The host's chosen media limits as the relay wants them: `(days, bytes)`, where `0` on either
    /// means "no limit" for that dimension. Unset resolves to the defaults, NOT to unlimited.
    pub fn relay_media_limits(&self) -> (u32, u64) {
        (
            self.relay_media_max_age_days.unwrap_or(Self::DEFAULT_MEDIA_MAX_AGE_DAYS),
            self.relay_media_max_bytes.unwrap_or(Self::DEFAULT_MEDIA_MAX_BYTES),
        )
    }

    /// Cloudflare Quick Tunnel when no stable public URL is configured. Default ON.
    pub fn auto_tunnel(&self) -> bool {
        self.relay_auto_tunnel.unwrap_or(true)
    }

    /// Explicit front-door policy (see `crate::net::cfquicktunnel::FrontDoorMode`).
    pub fn front_door_mode(&self) -> crate::net::cfquicktunnel::FrontDoorMode {
        use crate::net::cfquicktunnel::FrontDoorMode;
        match self.relay_front_door.as_deref() {
            Some(s) if !s.trim().is_empty() => FrontDoorMode::parse(s),
            // Legacy: URL without token → manual; token+url → bundled; else auto.
            None if !self.relay_public_url.trim().is_empty()
                && self.relay_cf_tunnel_token.trim().is_empty() =>
            {
                FrontDoorMode::Manual
            }
            None if !self.relay_public_url.trim().is_empty()
                && !self.relay_cf_tunnel_token.trim().is_empty() =>
            {
                FrontDoorMode::Bundled
            }
            _ => FrontDoorMode::Auto,
        }
    }

    pub fn load(paths: &Paths) -> Self {
        // Sealed prefs are opened with the at-rest key; legacy plaintext is read and re-saved sealed.
        let file = paths.prefs_file();
        let mut lost = false;
        let existing = match at_rest::read_checked(paths, &file, &file) {
            Ok(p) => p,
            // Left where it is; nothing is saved over it this run.
            Err(at_rest::Refusal::NotNow(_)) => {
                lost = true;
                None
            }
            // An older copy still knows the contacts and who is blocked, which the defaults do not.
            Err(why) => {
                lost = true;
                let _ = at_rest::set_aside(&file);
                match why {
                    at_rest::Refusal::Older(data) => Some(data),
                    _ => None,
                }
            }
        };
        let had_prefs = existing.is_some();
        let mut prefs: Prefs = match existing {
            Some(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|e| {
                // Contacts, blocks, relays and removal records live here, and the defaults are saved below.
                log::error!("prefs: opened but unreadable ({e}); kept aside, starting with defaults");
                let _ = at_rest::set_aside(&paths.prefs_file());
                lost = true;
                Prefs::default()
            }),
            None => Prefs::default(),
        };
        prefs.lost = lost;
        // The install date: first run now, or `0` for an install that already had prefs when this
        // record was introduced (it predates it, so the dated default keeps the legacy form on).
        if prefs.install_first_run_ms.is_none() {
            prefs.install_first_run_ms = Some(if had_prefs { 0 } else { Self::now_ms() });
            let _ = prefs.save(paths);
        }
        // Migrate the legacy single-relay-per-circle map into the redundant `relays` list.
        // Idempotent: re-runs harmlessly on every load until the next save clears `relay_nodes`.
        for (cid, hex) in std::mem::take(&mut prefs.relay_nodes) {
            let list = prefs.relays.entry(cid).or_default();
            if !list.contains(&hex) {
                list.push(hex);
            }
        }
        // Migrate every relay referenced by `relays` / `default_relay` into a RelayEntry (deactivate-not-
        // erase model). Pre-existing relays become active=true with last_seen=now so their stale-clock
        // starts now. Idempotent: only fills gaps. Mirrors iOS `migrateEntries`.
        prefs.migrate_relay_entries();
        if prefs.migrate_relay_owner_provenance() {
            let _ = prefs.save(paths);
        }
        // MIGRATION: relays deleted BEFORE the deletion-timestamp existed are in `suppressed_relays` but
        // have no `forgot_at_relays` entry. Without a deletion time the LWW gate can't tell a real re-add
        // from a mere reopen, so those old deletions leaked back. Stamp them "deleted now" so a re-announce
        // carrying the relay's ORIGINAL (older) adoption time loses. Mirrors iOS/Android.
        {
            let now = Self::now_ms();
            let mut migrated = false;
            for hex in prefs.suppressed_relays.clone() {
                prefs.forgot_at_relays.entry(hex).or_insert_with(|| { migrated = true; now });
            }
            if migrated {
                let _ = prefs.save(paths);
            }
        }
        // First run (or first run since this feature shipped): stamp the unread seed and PERSIST it,
        // so messages that arrive while the app is closed still count as unread on the next launch.
        if prefs.dm_read_seeded_at == 0 {
            prefs.dm_read_seeded_at = Self::now_ms();
            let _ = prefs.save(paths);
        }
        // One-time migration of the legacy grow-only circle-removal sets into LWW timestamps: old
        // records carry no time, so they land at ts=1 ("long ago") and any real, later action supersedes
        // them. Only when the timestamp maps are still empty (idempotent). Mirrors iOS ConnectionsStore.
        if prefs.circle_removed_at.is_empty() && prefs.circle_readded_at.is_empty() {
            for e in &prefs.circle_removals {
                prefs.circle_removed_at.insert(e.clone(), 1);
            }
            for e in &prefs.circle_removals_cleared {
                prefs.circle_readded_at.insert(e.clone(), 1);
            }
        }
        prefs
    }

    // ---- LWW circle-member removals (source of truth = the timestamp maps) -----------------------

    /// A member is currently removed from a circle iff their removal is NEWER than any re-add.
    pub fn is_circle_member_removed(&self, entry: &str) -> bool {
        self.circle_removed_at.get(entry).copied().unwrap_or(0)
            > self.circle_readded_at.get(entry).copied().unwrap_or(0)
    }
    /// Stamp a removal NOW (LWW — supersedes any older re-add).
    pub fn mark_circle_member_removed(&mut self, entry: &str) {
        self.circle_removed_at.insert(entry.to_string(), Self::now_ms());
    }
    /// Stamp a deliberate re-add NOW (LWW — supersedes any older removal).
    pub fn mark_circle_member_readded(&mut self, entry: &str) {
        self.circle_readded_at.insert(entry.to_string(), Self::now_ms());
    }
    /// Apply a REMOTE removal timestamp (self-sync LWW), keeping the newer. Returns the post-merge verdict.
    pub fn merge_circle_removed_at(&mut self, entry: &str, ms: u64) -> bool {
        if ms > self.circle_removed_at.get(entry).copied().unwrap_or(0) {
            self.circle_removed_at.insert(entry.to_string(), ms);
        }
        self.is_circle_member_removed(entry)
    }
    /// Apply a REMOTE re-add timestamp (self-sync LWW), keeping the newer. Returns the post-merge verdict.
    pub fn merge_circle_readded_at(&mut self, entry: &str, ms: u64) -> bool {
        if ms > self.circle_readded_at.get(entry).copied().unwrap_or(0) {
            self.circle_readded_at.insert(entry.to_string(), ms);
        }
        self.is_circle_member_removed(entry)
    }

    // ---- LWW contact removals -------------------------------------------------------------------

    pub fn is_contact_removed(&self, hex: &str) -> bool {
        self.contact_removed_at.get(hex).copied().unwrap_or(0)
            > self.contact_readded_at.get(hex).copied().unwrap_or(0)
    }
    pub fn mark_contact_removed(&mut self, hex: &str) {
        self.contact_removed_at.insert(hex.to_string(), Self::now_ms());
    }
    pub fn mark_contact_readded(&mut self, hex: &str) {
        self.contact_readded_at.insert(hex.to_string(), Self::now_ms());
    }
    pub fn merge_contact_removed_at(&mut self, hex: &str, ms: u64) -> bool {
        if ms > self.contact_removed_at.get(hex).copied().unwrap_or(0) {
            self.contact_removed_at.insert(hex.to_string(), ms);
        }
        self.is_contact_removed(hex)
    }
    pub fn merge_contact_readded_at(&mut self, hex: &str, ms: u64) -> bool {
        if ms > self.contact_readded_at.get(hex).copied().unwrap_or(0) {
            self.contact_readded_at.insert(hex.to_string(), ms);
        }
        self.is_contact_removed(hex)
    }

    // ---- LWW whole-circle / DM deletions --------------------------------------------------------

    pub fn is_circle_deleted(&self, id: &str) -> bool {
        self.circle_deleted_at.get(id).copied().unwrap_or(0)
            > self.circle_recreated_at.get(id).copied().unwrap_or(0)
    }
    pub fn mark_circle_deleted(&mut self, id: &str) {
        self.circle_deleted_at.insert(id.to_string(), Self::now_ms());
    }
    pub fn mark_circle_recreated(&mut self, id: &str) {
        self.circle_recreated_at.insert(id.to_string(), Self::now_ms());
    }
    pub fn merge_circle_deleted_at(&mut self, id: &str, ms: u64) -> bool {
        if ms > self.circle_deleted_at.get(id).copied().unwrap_or(0) {
            self.circle_deleted_at.insert(id.to_string(), ms);
        }
        self.is_circle_deleted(id)
    }
    pub fn merge_circle_recreated_at(&mut self, id: &str, ms: u64) -> bool {
        if ms > self.circle_recreated_at.get(id).copied().unwrap_or(0) {
            self.circle_recreated_at.insert(id.to_string(), ms);
        }
        self.is_circle_deleted(id)
    }

    // ---- LWW profile-field + setting edit stamps ------------------------------------------------

    /// When a profile field was last edited LOCALLY (0 = never). Namespaced per field name.
    pub fn profile_field_stamp(&self, field: &str) -> u64 {
        self.profile_field_ts.get(field).copied().unwrap_or(0)
    }
    pub fn stamp_profile_field(&mut self, field: &str) {
        self.profile_field_ts.insert(field.to_string(), Self::now_ms());
    }
    /// When a synced setting was last changed LOCALLY (0 = never). Namespaced per setting key.
    pub fn setting_stamp(&self, key: &str) -> u64 {
        self.setting_ts.get(key).copied().unwrap_or(0)
    }
    pub fn stamp_setting(&mut self, key: &str) {
        self.setting_ts.insert(key.to_string(), Self::now_ms());
    }

    pub(crate) fn now_ms() -> u64 {
        web_time::SystemTime::now()
            .duration_since(web_time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0)
    }

    /// Ensure every relay referenced by `relays` / the default has a RelayEntry record.
    pub fn migrate_relay_entries(&mut self) {
        let now = Self::now_ms();
        let mut known: std::collections::BTreeSet<String> = std::collections::BTreeSet::new();
        for list in self.relays.values() {
            for h in list {
                known.insert(h.clone());
            }
        }
        if !self.default_relay.is_empty() {
            known.insert(self.default_relay.clone());
        }
        for hex in known {
            if !self.relay_entries.contains_key(&hex) {
                let is_s3 = hex.starts_with("s3:");
                self.relay_entries.insert(
                    hex.clone(),
                    RelayEntry {
                        name: relay_short_name(&hex),
                        active: true,
                        last_seen_ms: now,
                        is_s3,
                        http_urls: Vec::new(),
                        http_token: String::new(),
                        added_at_ms: now,
                        derp_url: String::new(),
                        turn_urls: Vec::new(),
                        turn_user: String::new(),
                        turn_pass: String::new(),
                        // Known only because a circle lists it: not owner-added until the owner says so.
                        owner_added: false,
                        owner_trust_unsure: false,
                        hex,
                    },
                );
            }
        }
    }

    /// One-time: settle which relays saved before provenance was recorded are the owner's. They all
    /// load as owner-added (`owner_added_legacy`), which would promote every relay a circle ever
    /// announced. An entry keeps owner trust when an address it stores fails the public-https rule or
    /// is a Tailscale name (`*.ts.net`), because only the owner could have typed, scanned or hosted
    /// one (a relay this device hosts is marked again each time hosting starts). Nothing older records
    /// how an entry arrived, so an entry addressed only by a public-looking DNS name cannot be told
    /// apart: it becomes an announced relay and is marked `owner_trust_unsure`, which asks the owner
    /// once if its name is ever refused for resolving to a private or tailnet address. Returns true
    /// when it ran.
    pub fn migrate_relay_owner_provenance(&mut self) -> bool {
        if self.relay_owner_migrated {
            return false;
        }
        let settle = |e: &mut RelayEntry| {
            if e.owner_added
                && !haven_p2p::relayurl::legacy_entry_keeps_owner_trust(&e.http_urls, &e.derp_url, &e.turn_urls)
            {
                e.owner_added = false;
                e.owner_trust_unsure =
                    haven_p2p::relayurl::legacy_entry_needs_owner_decision(&e.http_urls, &e.derp_url, &e.turn_urls);
            }
        };
        for e in self.relay_entries.values_mut() {
            settle(e);
        }
        for er in self.erased_relays.values_mut() {
            settle(&mut er.entry);
        }
        self.relay_owner_migrated = true;
        true
    }

    /// True when this relay has no entry (freshly announced) OR has an active entry. An unknown hex is
    /// treated as active so nothing breaks before its entry lands. Mirrors iOS `isActive`.
    pub fn relay_is_active(&self, hex: &str) -> bool {
        self.relay_entries.get(hex).map(|e| e.active).unwrap_or(true)
    }

    /// When a relay was FORGOTTEN (0 if never), for the LWW reactivation gate.
    pub fn relay_forgotten_at_ms(&self, hex: &str) -> u64 {
        self.forgot_at_relays.get(hex).copied().unwrap_or(0)
    }

    /// When a relay was last RE-ADDED after a delete (0 if never), for the self-sync LWW gate.
    pub fn relay_cleared_forget_ms(&self, hex: &str) -> u64 {
        self.cleared_relay_forgets.get(hex).copied().unwrap_or(0)
    }

    /// A relay's adoption stamp (0 if unknown/no entry) — the newer-local-re-add side of the LWW gate.
    pub fn relay_added_at_ms(&self, hex: &str) -> u64 {
        self.relay_entries.get(hex).map(|e| e.added_at_ms).unwrap_or(0)
    }

    /// Every distinct ACTIVE relay this device knows (any circle + the all-circles default + every
    /// relay entry), regardless of which circle it's attached to. Media keys are content-addressed AND
    /// permission-free on a relay, so a blob may live on ANY reachable relay; and a device roster is
    /// published to every known relay. Deduped; inactive/forgotten excluded. Mirrors iOS `allRelays()`.
    pub fn all_active_relay_hexes(&self) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for e in self.relay_entries.values() {
            if e.active && !out.contains(&e.hex) {
                out.push(e.hex.clone());
            }
        }
        // Defensive: fold in any relay referenced by a circle / the default that lacks an entry.
        for hex in self.relays.values().flatten() {
            if self.relay_is_active(hex) && !out.contains(hex) {
                out.push(hex.clone());
            }
        }
        if !self.default_relay.is_empty() && self.relay_is_active(&self.default_relay) && !out.contains(&self.default_relay) {
            out.push(self.default_relay.clone());
        }
        out
    }

    /// Every active non-s3 relay a circle with NO relays of its own may be guessed onto — see
    /// [`crate::relayscope::RelayScope::fallback`]. Not "every active relay".
    pub fn fallback_relays_for(&self, circle_id: &str) -> Vec<String> {
        let lists: std::collections::HashMap<String, Vec<String>> = self
            .relays
            .iter()
            .map(|(c, v)| (c.clone(), v.iter().filter(|h| self.relay_is_active(h)).cloned().collect()))
            .collect();
        let wired: std::collections::HashSet<&String> = self.relays.values().flatten().collect();
        let unwired: Vec<String> = self
            .all_active_relay_hexes()
            .into_iter()
            .filter(|h| !wired.contains(h) && *h != self.default_relay)
            .collect();
        let mut out = self.active_relays_for(circle_id);
        for h in self.relay_scope.fallback(circle_id, &lists, &unwired) {
            if !out.contains(&h) {
                out.push(h);
            }
        }
        out.into_iter()
            .filter(|h| !h.starts_with("s3:") && self.relay_scope.inherits(circle_id, h))
            .collect()
    }

    /// Clear a relay's FORGOTTEN state on an explicit/legit RE-ADD, recording a re-add timestamp (now)
    /// in `cleared_relay_forgets` so self-sync supersedes a sibling's stale deletion tombstone (LWW).
    /// Returns whether the relay had actually been forgotten. Mirrors iOS `unforget`.
    pub fn relay_clear_forget(&mut self, hex: &str) -> bool {
        let had_suppressed = self.suppressed_relays.iter().any(|h| h == hex);
        self.suppressed_relays.retain(|h| h != hex);
        let had_forget = self.forgot_at_relays.remove(hex).is_some();
        if had_suppressed || had_forget {
            let now = Self::now_ms();
            let e = self.cleared_relay_forgets.entry(hex.to_string()).or_insert(0);
            *e = (*e).max(now);
            true
        } else {
            false
        }
    }

    /// Stamp a relay as FORGOTTEN now (delete/deactivate), superseding any prior re-add clear so a
    /// fresh delete wins LWW — and so the deletion SYNCS to my other devices via `relay-removal:`.
    /// Mirrors iOS forget/eraseNow forgotAt stamping.
    pub fn relay_stamp_forgot(&mut self, hex: &str) {
        self.forgot_at_relays.insert(hex.to_string(), Self::now_ms());
        self.cleared_relay_forgets.remove(hex);
    }

    /// Apply a sibling's relay-DELETION tombstone from self-sync (LWW): forget the relay locally ONLY
    /// if the deletion is NEWER than our own re-add/adoption of it. Returns true if state changed (so
    /// the caller can persist + drop cached clients/health). Mirrors iOS `applyForgottenTombstone`.
    pub fn apply_forgotten_tombstone(&mut self, hex: &str, at_ms: u64) -> bool {
        if at_ms == 0 {
            return false;
        }
        // A newer local re-add wins (a fresh adoption stamp, or a re-add clear newer than this delete).
        if self.relay_added_at_ms(hex) > at_ms {
            return false;
        }
        if self.relay_cleared_forget_ms(hex) > at_ms {
            return false;
        }
        // Already forgotten at/after this time → nothing to do.
        if self.relay_forgotten_at_ms(hex) >= at_ms {
            return false;
        }
        if let Some(e) = self.relay_entries.get_mut(hex) {
            e.active = false;
        }
        if !self.suppressed_relays.iter().any(|h| h == hex) {
            self.suppressed_relays.push(hex.to_string());
        }
        self.forgot_at_relays.insert(hex.to_string(), at_ms);
        // Drop any stale re-add record so THIS device stops re-broadcasting a clear that this newer
        // deletion supersedes (otherwise the two ping-pong across the fleet).
        self.cleared_relay_forgets.remove(hex);
        true
    }

    /// Apply a sibling's relay RE-ADD from self-sync (LWW): un-forget the relay locally ONLY if the
    /// re-add is NEWER than our local deletion. Returns true if state changed. Mirrors iOS
    /// `applyClearedRelayForget`.
    pub fn apply_cleared_relay_forget(&mut self, hex: &str, at_ms: u64) -> bool {
        if at_ms == 0 {
            return false;
        }
        // Our local deletion is newer than this re-add → the delete wins; ignore the stale clear.
        if self.relay_forgotten_at_ms(hex) > at_ms {
            return false;
        }
        // Already cleared at/after this time (and not currently forgotten) → nothing to do.
        let suppressed = self.suppressed_relays.iter().any(|h| h == hex);
        if !suppressed
            && !self.forgot_at_relays.contains_key(hex)
            && self.relay_cleared_forget_ms(hex) >= at_ms
        {
            return false;
        }
        self.suppressed_relays.retain(|h| h != hex);
        self.forgot_at_relays.remove(hex);
        let e = self.cleared_relay_forgets.entry(hex.to_string()).or_insert(0);
        *e = (*e).max(at_ms);
        true
    }

    /// Move a relay's adoption stamp FORWARD (max) — set to now() for `ms == 0` (an explicit local
    /// adoption) or to the announced value otherwise (propagate a peer's stamp; never invent now() on an
    /// echo, or a stale re-announce would keep beating a user's forget = the zombie loop). Mirrors the
    /// `adoptedAtMs` handling in iOS/Android `ensureEntry`.
    pub fn set_relay_added_at(&mut self, hex: &str, ms: u64) {
        let stamp = if ms > 0 { ms } else { Self::now_ms() };
        if let Some(e) = self.relay_entries.get_mut(hex) {
            e.added_at_ms = e.added_at_ms.max(stamp);
        }
    }

    /// Whether a relay learned from a circle ANNOUNCE may still be added: a relay this device already
    /// holds for the circle is always fine; a new one needs room in the circle's pool
    /// ([`MAX_RELAYS_PER_CIRCLE`]) and, when this device has never held it, in the account-wide relay
    /// table ([`MAX_RELAY_ENTRIES`]). Reject-when-full (never evict) so a member cannot displace
    /// the relays a family really uses.
    pub fn announce_has_room_for_relay(&self, circle: &str, hex: &str) -> bool {
        let in_circle = self.relays.get(circle).map(|l| l.iter().any(|h| h == hex)).unwrap_or(false);
        if in_circle {
            return true;
        }
        if self.relays.get(circle).map(|l| l.len()).unwrap_or(0) >= MAX_RELAYS_PER_CIRCLE {
            return false;
        }
        self.relay_entries.contains_key(hex) || self.relay_entries.len() < MAX_RELAY_ENTRIES
    }

    /// Create-or-update a RelayEntry. `activate` flips it on; last_seen + added_at are stamped now on first
    /// creation so a freshly-added relay's stale-clock (and adoption LWW clock) start now. Mirrors iOS
    /// `ensureEntry`. Callers propagate a peer's announced adoption stamp via `set_relay_added_at`.
    pub fn ensure_relay_entry(&mut self, hex: &str, name: Option<&str>, is_s3: bool, activate: bool) {
        let now = Self::now_ms();
        match self.relay_entries.get_mut(hex) {
            Some(e) => {
                if let Some(n) = name {
                    if !n.is_empty() {
                        e.name = n.to_string();
                    }
                }
                if activate {
                    e.active = true;
                }
            }
            None => {
                self.relay_entries.insert(
                    hex.to_string(),
                    RelayEntry {
                        hex: hex.to_string(),
                        name: name.filter(|n| !n.is_empty()).map(|n| n.to_string()).unwrap_or_else(|| relay_short_name(hex)),
                        active: true,
                        last_seen_ms: now,
                        is_s3,
                        http_urls: Vec::new(),
                        http_token: String::new(),
                        added_at_ms: now,
                        derp_url: String::new(),
                        turn_urls: Vec::new(),
                        turn_user: String::new(),
                        turn_pass: String::new(),
                        owner_added: false,
                        owner_trust_unsure: false,
                    },
                );
            }
        }
    }

    /// The owner added this relay themselves (typed, scanned, pinned, hosted here, or described by a
    /// frame signed by their own account). See [`RelayEntry::owner_added`].
    pub fn mark_relay_owner_added(&mut self, hex: &str) {
        self.ensure_relay_entry(hex, None, hex.starts_with("s3:"), false);
        if let Some(e) = self.relay_entries.get_mut(hex) {
            e.owner_added = true;
            e.owner_trust_unsure = false;
        }
    }

    /// The relays whose upgrade left their provenance unknown AND whose name has since been refused for
    /// resolving to a private or tailnet address (`refused_hosts`, lower-case): `(hex, name)` each. This
    /// is the owner's one-time question "we could not tell how this relay was added".
    pub fn relays_awaiting_owner_decision(&self, refused_hosts: &std::collections::HashSet<String>) -> Vec<(String, String)> {
        let mut out: Vec<(String, String)> = self
            .relay_entries
            .values()
            .filter(|e| e.owner_trust_unsure && !e.owner_added && e.active)
            .filter(|e| {
                e.http_urls
                    .iter()
                    .chain(std::iter::once(&e.derp_url))
                    .chain(e.turn_urls.iter())
                    .filter_map(|u| haven_p2p::relayurl::stored_host(u))
                    .any(|h| refused_hosts.contains(h.trim_end_matches('.')))
            })
            .map(|e| (e.hex.clone(), e.name.clone()))
            .collect();
        out.sort();
        out
    }

    /// The owner's answer: `keep` makes it their relay (private and tailnet answers allowed); otherwise
    /// it stays an announced relay and is not asked about again. Returns false for an unknown relay.
    pub fn resolve_owner_decision(&mut self, hex: &str, keep: bool) -> bool {
        let Some(e) = self.relay_entries.get_mut(hex) else { return false };
        if keep {
            e.owner_added = true;
        }
        e.owner_trust_unsure = false;
        true
    }

    /// True for a relay the owner added. A relay with no entry is not owner-added.
    pub fn relay_owner_added(&self, hex: &str) -> bool {
        self.relay_entries.get(hex).is_some_and(|e| e.owner_added)
    }

    /// The URLs a circle announcement may treat as "already held": only the owner's own relays count.
    pub fn owner_held_http_urls(&self, hex: &str) -> Vec<String> {
        match self.relay_entries.get(hex) {
            Some(e) if e.owner_added => e.http_urls.clone(),
            _ => Vec::new(),
        }
    }

    /// Hosts the owner added whose DNS answers may land on a private or tailnet address
    /// (see `haven_p2p::relayurl::dns_answer_ok`).
    pub fn owner_relay_hosts(&self) -> std::collections::HashSet<String> {
        let mut out = std::collections::HashSet::new();
        for e in self.relay_entries.values().filter(|e| e.owner_added) {
            for u in e.http_urls.iter().chain(std::iter::once(&e.derp_url)) {
                if let Some(p) = haven_p2p::relayurl::parse_url(u) {
                    out.insert(p.host);
                }
            }
        }
        out
    }

    /// Record a relay's plain-HTTP media interface (from our own host start or a sealed announce).
    /// Returns true when something changed (caller saves + may re-announce).
    pub fn set_relay_http(&mut self, hex: &str, urls: Vec<String>, token: String) -> bool {
        self.ensure_relay_entry(hex, None, hex.starts_with("s3:"), true);
        if let Some(e) = self.relay_entries.get_mut(hex) {
            if e.http_urls == urls && e.http_token == token {
                return false;
            }
            e.http_urls = urls;
            e.http_token = token;
            return true;
        }
        false
    }

    /// Teach a relay's HTTP interface WITHOUT forgetting what already works: the learned urls are added
    /// to the held ones (deduped, held first), and an empty learned token never erases a held one.
    ///
    /// A sibling device's frame 37 used to go through [`Self::set_relay_http`], which REPLACES. The
    /// sibling's list is what ITS network can reach (a raw bind address that is refused from here, or a
    /// loopback proxy that only exists there); replacing left this device with only urls that never
    /// answered, or no token at all, and `relay_http` then returned None for the rest of the session —
    /// every HTTP lane (emoji packs, media, mailbox) silently skipped the relay. e2e `relay emoji`: a
    /// tampered manifest was never fetched and an operator removal never landed on the desktop.
    pub fn merge_relay_http(&mut self, hex: &str, urls: Vec<String>, token: String, frame_owner_added: bool) -> bool {
        self.ensure_relay_entry(hex, None, hex.starts_with("s3:"), true);
        let Some(e) = self.relay_entries.get_mut(hex) else { return false };
        // A relay the owner added on THIS device keeps the addresses the owner gave it: a frame that
        // does not carry the signed `ownerAdded` flag may not put another name on it (those names
        // feed the owner-trust DNS set, `owner_relay_hosts`). A rotated TOKEN is still taken: it gives
        // no new destination, the held addresses are all it can reach.
        let may_add_urls = !(e.owner_added && !frame_owner_added);
        // The held token must never ride to an address the frame chose. A frame with no token of its
        // own therefore adds NO address while a token is held (a path or port variant of a held host
        // is a new address too); addresses are taken only together with their own token, which then
        // replaces the held one.
        let guard_token = token.is_empty() && !e.http_token.is_empty();
        let mut merged = e.http_urls.clone();
        if may_add_urls && !guard_token {
            for u in urls {
                // Held addresses are never evicted to make room: a full list takes nothing more.
                if merged.len() >= Self::MAX_RELAY_HTTP_URLS {
                    break;
                }
                let k = url_key(&u);
                if !merged.iter().any(|m| url_key(m) == k) {
                    merged.push(u);
                }
            }
        }
        // Only a legacy list already past the cap is cut, from the end.
        merged.truncate(Self::MAX_RELAY_HTTP_URLS);
        let token = if token.is_empty() { e.http_token.clone() } else { token };
        if merged == e.http_urls && token == e.http_token {
            return false;
        }
        e.http_urls = merged;
        e.http_token = token;
        true
    }

    /// Most HTTP addresses one relay may hold (and one frame may teach).
    pub const MAX_RELAY_HTTP_URLS: usize = 8;

    /// Record a relay's public iroh-relay (DERP) fabric URL. Empty clears it.
    pub fn set_relay_derp(&mut self, hex: &str, derp_url: &str) -> bool {
        self.ensure_relay_entry(hex, None, hex.starts_with("s3:"), true);
        let next = derp_url.trim().trim_end_matches('/').to_string();
        if let Some(e) = self.relay_entries.get_mut(hex) {
            if e.derp_url == next {
                return false;
            }
            e.derp_url = next;
            return true;
        }
        false
    }

    /// Every live DERP URL across active relays — Haven-first fabric map.
    pub fn all_derp_urls(&self) -> Vec<String> {
        let mut urls: Vec<String> = self
            .relay_entries
            .values()
            .filter(|e| e.active && !e.derp_url.is_empty())
            .map(|e| e.derp_url.clone())
            .collect();
        urls.sort();
        urls.dedup();
        urls
    }

    /// Record a relay's circle TURN URLs + credentials for WebRTC ICE.
    pub fn set_relay_turn(
        &mut self,
        hex: &str,
        urls: Vec<String>,
        user: &str,
        pass: &str,
    ) -> bool {
        self.ensure_relay_entry(hex, None, hex.starts_with("s3:"), true);
        let cleaned: Vec<String> = urls
            .into_iter()
            .map(|u| u.trim().to_string())
            .filter(|u| u.starts_with("turn:") || u.starts_with("turns:"))
            .collect();
        let user = user.trim().to_string();
        let pass = pass.trim().to_string();
        if let Some(e) = self.relay_entries.get_mut(hex) {
            if e.turn_urls == cleaned && e.turn_user == user && e.turn_pass == pass {
                return false;
            }
            e.turn_urls = cleaned;
            e.turn_user = user;
            e.turn_pass = pass;
            return true;
        }
        false
    }

    /// Union of live TURN URLs + first non-empty credentials across active relays.
    /// Returns `(urls, user, pass)`.
    pub fn all_turn_ice(&self) -> (Vec<String>, String, String) {
        let mut urls: Vec<String> = Vec::new();
        let mut user = String::new();
        let mut pass = String::new();
        for e in self.relay_entries.values() {
            if !e.active || e.turn_urls.is_empty() {
                continue;
            }
            for u in &e.turn_urls {
                if !urls.contains(u) {
                    urls.push(u.clone());
                }
            }
            if user.is_empty() && !e.turn_user.is_empty() && !e.turn_pass.is_empty() {
                user = e.turn_user.clone();
                pass = e.turn_pass.clone();
            }
        }
        urls.sort();
        urls.dedup();
        (urls, user, pass)
    }

    /// The relay's HTTP interface (urls, token), or None for an iroh-only relay. Plain `http://` to a
    /// PUBLIC host is not part of the active set (it is upgraded to https once the host answers it, see
    /// the engine's `upgrade_relay_http`); private-LAN / loopback `http://` stays for relays the user
    /// added on their own network.
    pub fn relay_http(&self, hex: &str) -> Option<(Vec<String>, String)> {
        let e = self.relay_entries.get(hex)?;
        let urls: Vec<String> = e.http_urls.iter().filter(|u| !is_cleartext_public(u)).cloned().collect();
        if urls.is_empty() || e.http_token.is_empty() {
            return None;
        }
        Some((urls, e.http_token.clone()))
    }

    /// Which relay announced `base` as one of its HTTP URLs? The HTTP primitives only see the base
    /// URL; a 401 there must be pinned on the relay whose interface (token) went stale. Lowest hex
    /// wins on the (misconfigured) chance two relays share a URL, so the answer is deterministic.
    pub fn relay_hex_for_http_url(&self, base: &str) -> Option<String> {
        let base = url_key(base);
        self.relay_entries
            .values()
            .filter(|e| e.http_urls.iter().any(|u| url_key(u) == base))
            .map(|e| e.hex.clone())
            .min()
    }

    /// Stamp a relay as just-seen (a successful op). Mirrors iOS `markSeen`.
    pub fn relay_mark_seen(&mut self, hex: &str) {
        if let Some(e) = self.relay_entries.get_mut(hex) {
            e.last_seen_ms = Self::now_ms();
        }
    }

    /// Every distinct ACTIVE relay configured for a circle: its own list + the all-circles default
    /// (deduped, inactive filtered out). Mirrors iOS `relays(forCircle:)`.
    pub fn active_relays_for(&self, circle_id: &str) -> Vec<String> {
        let mut out: Vec<String> = self
            .relays
            .get(circle_id)
            .map(|v| v.iter().filter(|h| self.relay_is_active(h)).cloned().collect())
            .unwrap_or_default();
        if !self.default_relay.is_empty()
            && self.relay_is_active(&self.default_relay)
            && !out.contains(&self.default_relay)
            && self.relay_scope.inherits(circle_id, &self.default_relay)
        {
            out.push(self.default_relay.clone());
        }
        out
    }

    /// Entries that are BOTH inactive AND unseen for > 7 days — to be erased. Mirrors iOS `purgeStale`.
    pub fn stale_relay_hexes(&self) -> Vec<String> {
        let now = Self::now_ms();
        self.relay_entries
            .values()
            .filter(|e| !e.active && now.saturating_sub(e.last_seen_ms) > RELAY_STALE_AFTER_MS)
            .map(|e| e.hex.clone())
            .collect()
    }
    /// Persist, sealed when this device has an at-rest key (it holds relay tokens and TURN
    /// secrets), atomically and owner-only.
    pub fn save(&self, paths: &Paths) -> Result<()> {
        let bytes = serde_json::to_vec_pretty(self)?;
        at_rest::write_tracked(paths, &paths.prefs_file(), &bytes).context("write prefs")
    }
}

/// Load the 32-byte master seed from the secure store, or `None` if there isn't one yet.
/// Distinguishes "no entry" (new device → caller generates) from a locked/error read, so
/// we never clobber an existing identity by treating a transient failure as "new".
///
/// Matrix QA: if `HAVEN_QA_SEED_B64` is set (standard base64 of 32 bytes), or
/// `HAVEN_QA_SEED_FILE` points at a file whose first line is `haven-seed:<b64>` / raw b64,
/// that seed wins — skips the macOS keychain prompt so automation can link Tauri to the
/// iOS Simulator identity without a human clicking Always Allow.
pub fn load_seed() -> Result<Option<[u8; 32]>> {
    if let Some(seed) = qa_seed_override()? {
        return Ok(Some(seed));
    }
    let entry = keyring::Entry::new(SERVICE, SEED_ACCOUNT).context("open keyring entry")?;
    match entry.get_password() {
        Ok(b64) => {
            let raw = base64::engine::general_purpose::STANDARD
                .decode(b64.trim())
                .context("decode stored seed")?;
            let seed: [u8; 32] = raw
                .try_into()
                .map_err(|_| anyhow!("stored seed is not 32 bytes"))?;
            Ok(Some(seed))
        }
        Err(keyring::Error::NoEntry) => Ok(None),
        Err(e) => Err(anyhow!("keyring read failed: {e}")),
    }
}

/// Decode a 32-byte seed from matrix-QA env vars (never used in production packaging).
/// Public so startup can force this identity even when a multi-identity roster already exists
/// (linked-device matrix was ignoring HAVEN_QA_SEED_FILE and booting the prior active account).
#[cfg(not(any(debug_assertions, feature = "qa-env")))]
pub fn qa_seed_override() -> Result<Option<[u8; 32]>> {
    // A release build never takes its identity from the environment.
    Ok(None)
}

/// See above. Debug/QA builds only.
#[cfg(any(debug_assertions, feature = "qa-env"))]
pub fn qa_seed_override() -> Result<Option<[u8; 32]>> {
    let mut s = std::env::var("HAVEN_QA_SEED_B64").ok().unwrap_or_default();
    if s.is_empty() {
        if let Ok(path) = std::env::var("HAVEN_QA_SEED_FILE") {
            s = fs::read_to_string(path).unwrap_or_default();
        }
    }
    let s = s.trim();
    if s.is_empty() {
        return Ok(None);
    }
    let s = s.strip_prefix("haven-seed:").unwrap_or(s).trim();
    let raw = base64::engine::general_purpose::STANDARD
        .decode(s)
        .or_else(|_| base64::engine::general_purpose::URL_SAFE.decode(s))
        .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(s))
        .context("HAVEN_QA_SEED_* base64")?;
    let seed: [u8; 32] = raw
        .try_into()
        .map_err(|_| anyhow!("HAVEN_QA_SEED is not 32 bytes"))?;
    Ok(Some(seed))
}

/// Persist the master seed to the secure store.
pub fn save_seed(seed: &[u8; 32]) -> Result<()> {
    let entry = keyring::Entry::new(SERVICE, SEED_ACCOUNT).context("open keyring entry")?;
    let b64 = base64::engine::general_purpose::STANDARD.encode(seed);
    entry.set_password(&b64).context("write seed to keyring")
}

/// Wipe the stored seed (Start Over).
pub fn delete_seed() -> Result<()> {
    let entry = keyring::Entry::new(SERVICE, SEED_ACCOUNT).context("open keyring entry")?;
    match entry.delete_credential() {
        Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
        Err(e) => Err(anyhow!("keyring delete failed: {e}")),
    }
}

// ---- multi-identity roster ------------------------------------------------------------------

/// One identity the user keeps on this device. The 32-byte seed lives in the OS secure store
/// (keyring account `seed-<node_hex>`); only this non-secret descriptor is on disk.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct IdentityEntry {
    pub node_hex: String,
    pub label: String,
    /// Data subdir relative to `base` (`""` = legacy root, kept for the first identity).
    #[serde(default)]
    pub dir: String,
}

/// The roster of identities + which one is active. Persisted to `identities.json` at `base`.
#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct Identities {
    #[serde(default)]
    pub active: String,
    #[serde(default)]
    pub items: Vec<IdentityEntry>,
}

impl Identities {
    pub fn load(paths: &Paths) -> Self {
        match fs::read(paths.identities_file()) {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|_| {
                let _ = at_rest::set_aside(&paths.identities_file());
                Identities::default()
            }),
            Err(_) => Identities::default(),
        }
    }

    pub fn save(&self, paths: &Paths) -> Result<()> {
        let bytes = serde_json::to_vec_pretty(self)?;
        write_atomic(&paths.identities_file(), &bytes).context("write identities")
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    pub fn find(&self, node_hex: &str) -> Option<&IdentityEntry> {
        self.items.iter().find(|i| i.node_hex == node_hex)
    }

    pub fn active_entry(&self) -> Option<&IdentityEntry> {
        self.find(&self.active)
    }

    /// Add an identity (no-op if its node_hex is already present). The first one added becomes
    /// active and keeps the legacy root (`dir = ""`); later ones get `identities/<hex>`.
    pub fn add(&mut self, node_hex: &str, label: &str) {
        if self.find(node_hex).is_some() {
            return;
        }
        let dir = if self.items.is_empty() { String::new() } else { format!("identities/{node_hex}") };
        let first = self.items.is_empty();
        self.items.push(IdentityEntry { node_hex: node_hex.to_string(), label: label.to_string(), dir });
        if first {
            self.active = node_hex.to_string();
        }
    }

    pub fn set_active(&mut self, node_hex: &str) -> bool {
        if self.find(node_hex).is_some() {
            self.active = node_hex.to_string();
            true
        } else {
            false
        }
    }

    pub fn rename(&mut self, node_hex: &str, label: &str) -> bool {
        if let Some(e) = self.items.iter_mut().find(|i| i.node_hex == node_hex) {
            e.label = label.to_string();
            true
        } else {
            false
        }
    }

    /// Remove an identity (refuses to remove the active one). Returns its data subdir if removed.
    pub fn remove(&mut self, node_hex: &str) -> Option<String> {
        if node_hex == self.active {
            return None;
        }
        let idx = self.items.iter().position(|i| i.node_hex == node_hex)?;
        Some(self.items.remove(idx).dir)
    }
}

/// Per-identity seed in the OS secure store, keyed by node hex (distinct from the legacy
/// `master-seed`, which we keep mirrored to the active identity for the headless relay).
fn id_seed_account(node_hex: &str) -> String {
    format!("seed-{node_hex}")
}

pub fn save_identity_seed(node_hex: &str, seed: &[u8; 32]) -> Result<()> {
    let entry = keyring::Entry::new(SERVICE, &id_seed_account(node_hex)).context("open id keyring")?;
    let b64 = base64::engine::general_purpose::STANDARD.encode(seed);
    entry.set_password(&b64).context("write id seed")
}

pub fn load_identity_seed(node_hex: &str) -> Result<Option<[u8; 32]>> {
    let entry = keyring::Entry::new(SERVICE, &id_seed_account(node_hex)).context("open id keyring")?;
    match entry.get_password() {
        Ok(b64) => {
            let raw = base64::engine::general_purpose::STANDARD.decode(b64.trim()).context("decode id seed")?;
            let seed: [u8; 32] = raw.try_into().map_err(|_| anyhow!("id seed not 32 bytes"))?;
            Ok(Some(seed))
        }
        Err(keyring::Error::NoEntry) => Ok(None),
        Err(e) => Err(anyhow!("id keyring read failed: {e}")),
    }
}

pub fn delete_identity_seed(node_hex: &str) {
    if let Ok(entry) = keyring::Entry::new(SERVICE, &id_seed_account(node_hex)) {
        let _ = entry.delete_credential();
    }
}

/// Store / read / clear the S3 secret access key in the OS secure store (never in prefs.json).
pub fn save_s3_secret(secret: &str) -> Result<()> {
    let entry = keyring::Entry::new(SERVICE, S3_SECRET_ACCOUNT).context("open s3 keyring entry")?;
    entry.set_password(secret).context("write s3 secret")
}

pub fn load_s3_secret() -> Option<String> {
    let entry = keyring::Entry::new(SERVICE, S3_SECRET_ACCOUNT).ok()?;
    entry.get_password().ok()
}

pub fn delete_s3_secret() {
    if let Ok(entry) = keyring::Entry::new(SERVICE, S3_SECRET_ACCOUNT) {
        let _ = entry.delete_credential();
    }
}

/// Read the persisted social-state blob, if any. Sealed state is opened with the at-rest key;
/// legacy plaintext is read as before and re-saved sealed (see [`at_rest`]).
pub fn read_state(paths: &Paths) -> Option<Vec<u8>> {
    at_rest::read_tracked(paths, &paths.state_file())
}

/// Write the social-state blob (sealed when this device has an at-rest key).
pub fn write_state(paths: &Paths, data: &[u8]) -> Result<()> {
    // Nothing at all is never an engine's state (that is what it answers when it can't write one out).
    anyhow::ensure!(!data.is_empty(), "write state: empty");
    let kept = week_copy::keep_before(paths, data.len() as u64);
    if let Err(e) = at_rest::write_tracked(paths, &paths.state_file(), data) {
        // Nothing was replaced, so there is nothing to keep.
        if let Some(copy) = kept {
            remove_if_exists(&copy);
        }
        return Err(e).context("write state");
    }
    refresh_spare(paths);
    Ok(())
}

/// The 7-day copy. When a save is about to make the history suddenly much smaller, the file it replaces is
/// kept for a week. Every loss so far had a cause of its own, and each looked like this on the way out. The
/// copy is not merged by itself: a person who left a large circle would get it back. Settings offers it, and
/// a start that finds the history missing takes it.
///
/// The numbers and rules are the same on every platform: `HistoryCopy` in Apple's `StateAtRest.swift` and
/// Android's `HistoryCopies.kt`.
pub mod week_copy {
    use super::*;

    pub const KEEP_SECS: u64 = 7 * 24 * 3600;
    /// More than one, so that a second shrink doesn't cost what the first one saved.
    pub const MAX_COPIES: usize = 3;
    const PREFIX: &str = "haven_social_state.week-";

    /// Over a quarter gone at once, and more than a few posts' worth.
    pub fn is_sudden_shrink(old: u64, new: u64) -> bool {
        old.saturating_sub(new) >= 4096 && new.saturating_mul(4) < old.saturating_mul(3)
    }

    /// Which of `copies` (kept at, bytes) have had their week, or are the smallest beyond [`MAX_COPIES`].
    pub fn to_drop(copies: &[(u64, u64)], now: u64) -> Vec<usize> {
        let mut out: Vec<usize> = (0..copies.len()).filter(|&i| now.saturating_sub(copies[i].0) >= KEEP_SECS).collect();
        let mut left: Vec<usize> = (0..copies.len()).filter(|i| !out.contains(i)).collect();
        left.sort_by_key(|&i| copies[i].1);
        out.extend(left.iter().take(left.len().saturating_sub(MAX_COPIES)));
        out
    }

    #[derive(Debug, Clone, PartialEq, Eq)]
    pub struct Copy {
        pub path: PathBuf,
        /// When the history got smaller (unix seconds).
        pub kept_at: u64,
        pub bytes: u64,
    }

    fn now_secs() -> u64 {
        web_time::SystemTime::now().duration_since(web_time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
    }

    /// The copies here, the largest first.
    pub fn list(paths: &Paths) -> Vec<Copy> {
        let Ok(entries) = fs::read_dir(&paths.root) else { return vec![] };
        let mut v: Vec<Copy> = entries
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                let kept_at = name.strip_prefix(PREFIX)?.split('-').next()?.parse().ok()?;
                Some(Copy { path: e.path(), kept_at, bytes: fs::metadata(e.path()).ok()?.len() })
            })
            .collect();
        v.sort_by(|a, b| b.bytes.cmp(&a.bytes).then(b.kept_at.cmp(&a.kept_at)));
        v
    }

    /// Erase what has had its week. At start and with every save.
    pub fn expire(paths: &Paths) {
        expire_at(paths, now_secs());
    }

    pub(crate) fn expire_at(paths: &Paths, now: u64) {
        let copies = list(paths);
        for i in to_drop(&copies.iter().map(|c| (c.kept_at, c.bytes)).collect::<Vec<_>>(), now) {
            remove_if_exists(&copies[i].path);
        }
    }

    pub fn erase(paths: &Paths) {
        for c in list(paths) {
            remove_if_exists(&c.path);
        }
    }

    /// Called right before a save of `new_len` bytes. The path of the copy it made, if it made one. Best
    /// effort: a full disk must not stop the save itself.
    ///
    /// Not in the browser: its storage is small, and one that is full can fail the save.
    pub(super) fn keep_before(paths: &Paths, new_len: u64) -> Option<PathBuf> {
        if cfg!(target_arch = "wasm32") {
            return None;
        }
        expire(paths);
        let live = paths.state_file();
        let old_len = fs::metadata(&live).ok()?.len();
        if !is_sudden_shrink(old_len, new_len) {
            return None;
        }
        let copy = paths.root.join(format!("{PREFIX}{}-{}", now_secs(), unique_suffix()));
        match at_rest::copy_sealed(paths, &live, &copy) {
            Ok(()) => {
                log::warn!("state: this save is {new_len} bytes after {old_len}; the earlier history is kept for 7 days");
                expire(paths);
                Some(copy)
            }
            Err(e) => {
                log::error!("state: this save is {new_len} bytes after {old_len}, and the earlier history could not be kept: {e}");
                remove_if_exists(&copy);
                None
            }
        }
    }

    /// Merge every copy of this account's history into the running engine. True when at least one was usable.
    pub fn merge(paths: &Paths, social: &haven_ffi::HavenSocial) -> bool {
        let mut any = false;
        for c in list(paths) {
            any |= at_rest::open_copy(paths, &c.path).is_some_and(|data| social.import_earlier_copy(data).usable);
        }
        any
    }
}

/// Point the spare at the bytes just saved: a second name for the same file, so it costs no second write and
/// no space. Every save (older versions' too) renames a NEW file over the live name, which leaves this one
/// alone. Best effort: a volume without hard links keeps no spare.
fn refresh_spare(paths: &Paths) {
    #[cfg(not(target_arch = "wasm32"))]
    {
        let tmp = paths.root.join(format!(".state-spare-{}", unique_suffix()));
        if std::fs::hard_link(paths.state_file(), &tmp).is_ok() && std::fs::rename(&tmp, paths.state_spare_file()).is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
        // Two names of one file: renaming one over the other may do nothing and leave both.
        remove_if_exists(&tmp);
    }
    #[cfg(target_arch = "wasm32")]
    let _ = paths;
}

/// Start over: the spare, the 7-day copies and everything moved aside go with the state file.
pub fn remove_history_copies(paths: &Paths) {
    remove_if_exists(&paths.state_spare_file());
    week_copy::erase(paths);
    let Ok(entries) = fs::read_dir(&paths.root) else { return };
    for e in entries.flatten() {
        if e.file_name().to_string_lossy().contains(".unreadable-") {
            remove_if_exists(&e.path());
        }
    }
}

/// What a start found of the saved history.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Restored {
    /// It is in the engine.
    Loaded,
    /// There never was one here.
    Fresh,
    /// There was one, and this start goes on without all of it: what this device remembers having fetched,
    /// and which media no post names, is no longer to be believed.
    Missing,
}

/// Load the saved history into `social`. Whatever can't be used is moved aside under a new name (never
/// deleted, never written over) and the spare steps in; an older copy of this account's own history is merged.
///
/// `Err`: there is a history, and it can't be read right now (the key store is locked, or something holds the
/// file). The app must not go on: an engine started on nothing saves nothing over it.
pub fn restore_state(paths: &Paths, social: &haven_ffi::HavenSocial) -> Result<Restored> {
    use at_rest::Refusal;
    let (file, spare) = (paths.state_file(), paths.state_spare_file());
    let mut earlier: Vec<Vec<u8>> = vec![];
    let mut found = false;
    for (path, is_spare) in [(&file, false), (&spare, true)] {
        match at_rest::read_checked(paths, path, &file) {
            Ok(None) => continue,
            Ok(Some(data)) => {
                if social.import_state_checked(data).usable {
                    if !found && !is_spare {
                        return Ok(Restored::Loaded);
                    }
                    // The spare stepped in. What an older version fetched meanwhile is in neither.
                    log::warn!("state: went back to the spare copy");
                    return Ok(Restored::Missing);
                }
                log::error!("state: {} opened, but nothing in it could be used", path.display());
            }
            Err(Refusal::NotNow(why)) => return Err(anyhow!("the saved history can't be read right now ({why})")),
            Err(Refusal::Older(data)) => earlier.push(data),
            Err(Refusal::Unusable) => {}
        }
        found = true;
        at_rest::set_aside(path).with_context(|| format!("move {} aside", path.display()))?;
    }
    for data in earlier {
        if social.import_earlier_copy(data).usable {
            log::warn!("state: merged an earlier copy of this account's history");
        }
    }
    if found && week_copy::merge(paths, social) {
        log::warn!("state: merged the history kept from before it got smaller");
    }
    Ok(if found { Restored::Missing } else { Restored::Fresh })
}

/// Write `data` to `path` so a kill at any instant leaves either the old file or the new one —
/// never a truncated one. `fs::write` truncates first: a crash / force-quit mid-write left an
/// empty or partial engine state that the next launch could not import (the whole account's
/// circles, keys and history). Temp file in the same directory, fsync, then rename over.
/// On Unix the file is created owner-only (0600).
pub fn write_atomic(path: &Path, data: &[u8]) -> std::io::Result<()> {
    // A name of its own per write: two writers sharing one temp file mix their bytes in it, and whichever
    // renames first puts the mixture in the real file's place.
    let tmp = path.with_extension(format!("tmp-write-{}", unique_suffix()));
    write_atomic_via(path, &tmp, data).inspect_err(|_| remove_if_exists(&tmp))
}

fn unique_suffix() -> String {
    static N: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    #[cfg(not(target_arch = "wasm32"))]
    let pid = std::process::id();
    #[cfg(target_arch = "wasm32")]
    let pid = 0;
    format!("{pid}-{}", N.fetch_add(1, std::sync::atomic::Ordering::Relaxed))
}

/// Temp files of writes the app was closed in the middle of. Called at start, before anything writes.
pub fn remove_unfinished_writes(dir: &Path) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for e in entries.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        if name.contains(".tmp-write") || name.starts_with(".state-spare-") {
            remove_if_exists(&e.path());
        }
    }
}

fn write_atomic_via(path: &Path, tmp: &Path, data: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    {
        let mut f = create_private(tmp)?;
        f.write_all(data)?;
        f.sync_all()?;
    }
    fs::rename(tmp, path)?;
    sync_parent(path);
    Ok(())
}

/// Create (or truncate) a file readable and writable by its owner only.
fn create_private(path: &Path) -> std::io::Result<fs::File> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let f = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(path)?;
        // `mode` applies only when the file is created; a temp file left by an older build keeps
        // its old bits unless they are set here.
        f.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        Ok(f)
    }
    #[cfg(not(unix))]
    {
        fs::File::create(path)
    }
}

/// Make a rename durable: fsync the directory that holds `path` (Unix; elsewhere a no-op).
fn sync_parent(path: &Path) {
    #[cfg(unix)]
    if let Some(dir) = path.parent() {
        if let Ok(d) = std::fs::File::open(dir) {
            let _ = d.sync_all();
        }
    }
    #[cfg(not(unix))]
    let _ = path;
}

/// Create `dir` (and its parents) owner-only on Unix (0700), and tighten it if it already exists.
fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
        Ok(())
    }
    #[cfg(not(unix))]
    {
        fs::create_dir_all(dir)
    }
}

/// Remove a file, ignoring "not found".
pub fn remove_if_exists(p: &Path) {
    let _ = fs::remove_file(p);
    at_rest::forget_unreadable(p);
}

/// Engine state and prefs at rest: sealed under a random 32-byte key that lives in the OS key
/// store (Keychain / Credential Manager / Secret Service), next to the identity seed.
///
/// Before this, `haven_social_state.bin` (circle keys, history) and `prefs.json` (contacts, relay
/// tokens, TURN secrets) sat on disk as plain JSON, readable by anything that could read the user's
/// files. Sealed, a copy of the data directory alone opens nothing.
///
/// The rules, in the order they matter:
/// - Never lose data. Legacy plaintext is read as before and re-saved sealed in place: the sealed
///   copy is written to a temp file, fsynced, read back and opened, and only then renamed over the
///   plaintext. Any failure keeps the plaintext file as it was.
/// - Fail safe. When the key store will not give up the key but sealed files exist, nothing sealed
///   is read and nothing is written over it; a key is never minted while sealed files exist (that
///   would orphan them). A sealed file that will not open is never overwritten either.
/// - Never brick. With no key store at all (a headless Linux box without a Secret Service, a
///   browser, whose own storage layer encrypts), files stay plaintext, owner-only on Unix.
pub mod at_rest {
    use super::*;
    use std::collections::{HashMap, HashSet};
    use std::sync::{Arc, OnceLock};

    const KEY_ACCOUNT: &str = "state-key";

    /// How this data tree is kept at rest.
    #[derive(Clone, PartialEq, Eq)]
    pub enum Mode {
        /// Seal with this key, and open sealed files with it.
        Sealed([u8; 32]),
        /// No key store on this device: plaintext, owner-only on Unix.
        Plain,
        /// The key store would not give up the key and sealed files exist: read nothing sealed,
        /// write nothing.
        Locked,
    }

    impl std::fmt::Debug for Mode {
        fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str(match self {
                Mode::Sealed(_) => "Sealed",
                Mode::Plain => "Plain",
                Mode::Locked => "Locked",
            })
        }
    }

    /// What the key store said when asked for the at-rest key.
    pub enum Lookup {
        Found(String),
        Missing,
        /// The store exists but refused (locked, denied).
        Refused,
        /// There is no usable store on this device.
        Unavailable,
    }

    /// Where the at-rest key is kept.
    pub trait KeyStore {
        fn get(&self) -> Lookup;
        /// Store `b64`; `false` when the store could not keep it.
        fn set(&self, b64: &str) -> bool;
    }

    /// The OS key store (the same service the identity seed uses).
    struct OsKeyStore;

    impl KeyStore for OsKeyStore {
        fn get(&self) -> Lookup {
            let Ok(entry) = keyring::Entry::new(SERVICE, KEY_ACCOUNT) else {
                return Lookup::Unavailable;
            };
            match entry.get_password() {
                Ok(v) => Lookup::Found(v),
                Err(keyring::Error::NoEntry) => Lookup::Missing,
                #[cfg(not(target_arch = "wasm32"))]
                Err(keyring::Error::PlatformFailure(_)) | Err(keyring::Error::NoStorageAccess(_)) => {
                    // macOS / Windows report a locked or denied store here too; Linux reports a
                    // missing Secret Service. Which it is does not change the safe answer: the
                    // caller treats it as unavailable only when no sealed file exists.
                    Lookup::Unavailable
                }
                #[allow(unreachable_patterns)]
                Err(_) => Lookup::Refused,
            }
        }
        fn set(&self, b64: &str) -> bool {
            let Ok(entry) = keyring::Entry::new(SERVICE, KEY_ACCOUNT) else {
                return false;
            };
            entry.set_password(b64).is_ok()
        }
    }

    /// A key kept in a file in the data directory. Only for scratch QA instances
    /// (`HAVEN_DESKTOP_DATA` in a debug build), which must never wait on a key-store prompt; it
    /// keeps the sealing code exercised there without touching the developer's key store.
    #[cfg(all(debug_assertions, not(target_arch = "wasm32")))]
    struct FileKeyStore(PathBuf);

    #[cfg(all(debug_assertions, not(target_arch = "wasm32")))]
    impl KeyStore for FileKeyStore {
        fn get(&self) -> Lookup {
            match fs::read_to_string(&self.0) {
                Ok(v) => Lookup::Found(v),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Lookup::Missing,
                Err(_) => Lookup::Refused,
            }
        }
        fn set(&self, b64: &str) -> bool {
            write_atomic(&self.0, b64.as_bytes()).is_ok()
        }
    }

    fn cache() -> &'static parking_lot::Mutex<HashMap<PathBuf, Mode>> {
        static C: OnceLock<parking_lot::Mutex<HashMap<PathBuf, Mode>>> = OnceLock::new();
        C.get_or_init(Default::default)
    }

    fn unreadable() -> &'static parking_lot::Mutex<HashSet<PathBuf>> {
        static U: OnceLock<parking_lot::Mutex<HashSet<PathBuf>>> = OnceLock::new();
        U.get_or_init(Default::default)
    }

    /// Fix the mode for one data tree (tests; a host that manages its own key).
    pub fn set_mode_for(base: &Path, mode: Mode) {
        cache().lock().insert(base.to_path_buf(), mode);
    }

    /// The mode for `paths`' data tree, resolved once per tree per process.
    pub fn mode_for(paths: &Paths) -> Mode {
        if let Some(m) = cache().lock().get(&paths.base) {
            return m.clone();
        }
        let m = default_mode(paths);
        cache().lock().entry(paths.base.clone()).or_insert(m).clone()
    }

    /// Are this data tree's keys and history kept on the disk as they are, because the computer's
    /// password store would not hold a key to seal them with? The app says so in Settings and goes
    /// on; every start tries the store again. A browser's page seals its records itself.
    pub fn stored_unencrypted(paths: &Paths) -> bool {
        !cfg!(target_arch = "wasm32") && matches!(mode_for(paths), Mode::Plain)
    }

    fn default_mode(paths: &Paths) -> Mode {
        // A browser: the page's storage layer encrypts every record (web-client/storage.js).
        if cfg!(target_arch = "wasm32") {
            return Mode::Plain;
        }
        // Test builds never touch the developer's key store: plaintext unless a test sets a mode.
        if cfg!(any(test, feature = "test-util")) {
            return Mode::Plain;
        }
        #[cfg(all(debug_assertions, not(target_arch = "wasm32")))]
        if std::env::var("HAVEN_DESKTOP_DATA").map(|v| !v.trim().is_empty()).unwrap_or(false) {
            return resolve(paths, &FileKeyStore(paths.base.join(".state-key")));
        }
        resolve(paths, &OsKeyStore)
    }

    /// Is there a sealed state or prefs file anywhere in this data tree (every identity)?
    pub fn sealed_files_exist(paths: &Paths) -> bool {
        let mut roots = vec![paths.base.clone(), paths.root.clone()];
        if let Ok(rd) = fs::read_dir(paths.base.join("identities")) {
            roots.extend(rd.filter_map(|e| e.ok()).map(|e| e.path()));
        }
        roots.iter().any(|r| {
            ["haven_social_state.bin", "prefs.json"].iter().any(|f| {
                fs::read(r.join(f)).map(|b| haven_ffi::state_is_sealed(b)).unwrap_or(false)
            })
        })
    }

    fn decode_key(b64: &str) -> Option<[u8; 32]> {
        base64::engine::general_purpose::STANDARD.decode(b64.trim()).ok()?.try_into().ok()
    }

    /// Decide the mode from what the key store says and what is on disk.
    pub fn resolve(paths: &Paths, store: &dyn KeyStore) -> Mode {
        match store.get() {
            Lookup::Found(b64) => match decode_key(&b64) {
                Some(k) => Mode::Sealed(k),
                // Something else is stored under our name. Never replace it.
                None => if sealed_files_exist(paths) { Mode::Locked } else { Mode::Plain },
            },
            Lookup::Missing => {
                if sealed_files_exist(paths) {
                    // The key that sealed them is gone from the store. Minting a new one would
                    // orphan them for good; keep them as they are.
                    return Mode::Locked;
                }
                let mut k = [0u8; 32];
                {
                    use rand::TryRng;
                    if rand::rngs::SysRng.try_fill_bytes(&mut k).is_err() {
                        return Mode::Plain;
                    }
                }
                let b64 = base64::engine::general_purpose::STANDARD.encode(k);
                // Only seal with a key the store demonstrably kept.
                if store.set(&b64) {
                    if let Lookup::Found(back) = store.get() {
                        if decode_key(&back) == Some(k) {
                            return Mode::Sealed(k);
                        }
                    }
                }
                Mode::Plain
            }
            // Locked, denied, or no store at all. With sealed files on disk, keep them untouched;
            // without, carry on in plaintext exactly as before this existed (never brick the app).
            Lookup::Refused | Lookup::Unavailable => {
                if sealed_files_exist(paths) { Mode::Locked } else { Mode::Plain }
            }
        }
    }

    pub(crate) fn forget_unreadable(p: &Path) {
        unreadable().lock().remove(p);
    }

    fn mark_unreadable(p: &Path) {
        unreadable().lock().insert(p.to_path_buf());
    }

    /// Read `path` under `mode`. `None` when missing, or sealed and not openable here — in which
    /// case the file is also marked so that nothing is written over it this run.
    pub fn read(path: &Path, mode: &Mode) -> Option<Vec<u8>> {
        let bytes = match read_file(path) {
            Ok(b) => b?,
            Err(_) => {
                mark_unreadable(path);
                return None;
            }
        };
        if haven_ffi::state_is_sealed(bytes.clone()) {
            let opened = match mode {
                Mode::Sealed(k) => haven_ffi::open_state(k.to_vec(), bytes),
                Mode::Plain | Mode::Locked => None,
            };
            if opened.is_none() {
                mark_unreadable(path);
            }
            return opened;
        }
        if let Mode::Sealed(k) = mode {
            // Legacy plaintext: seal it in place. A failure keeps the plaintext file untouched.
            let _ = migrate(path, &bytes, k);
        }
        Some(bytes)
    }

    // ---- Generation record (anti-rollback / anti-downgrade) --------------------------------------
    //
    // Sealed files are `HSS2`: the AEAD binds a generation number, and this device keeps the LAST
    // generation it wrote for each file in the key store, next to the at-rest key — somewhere whoever
    // can replace the files on disk (a restored backup, a synced folder, other software running as the
    // user) cannot write. `haven_ffi::state_load_check` is the one rule for what a load may do:
    //   0 open it · 1 legacy plaintext, this file was never sealed here: import and seal it ·
    //   2 refuse (plaintext or unreadable where this device sealed before: a downgrade) ·
    //   3 refuse (the file is OLDER than what this device last wrote: a rollback).
    // A refused file is left exactly as it is (and, like any sealed file that will not open, is never
    // written over this run); `accept_restored_state` is the explicit "yes, I restored a backup" path.
    // `HSS1` files from earlier builds read as generation 0 and are upgraded in place on first load.

    const GEN_ACCOUNT: &str = "state-gen";

    /// Where the per-file generation record is kept (a JSON document; opaque to the store).
    pub trait RecordStore: Send + Sync {
        fn load(&self) -> Option<String>;
        fn save(&self, json: &str) -> bool;
    }

    struct OsRecordStore;
    impl RecordStore for OsRecordStore {
        fn load(&self) -> Option<String> {
            keyring::Entry::new(SERVICE, GEN_ACCOUNT).ok()?.get_password().ok()
        }
        fn save(&self, json: &str) -> bool {
            keyring::Entry::new(SERVICE, GEN_ACCOUNT).map(|e| e.set_password(json).is_ok()).unwrap_or(false)
        }
    }

    #[cfg(all(debug_assertions, not(target_arch = "wasm32")))]
    struct FileRecordStore(PathBuf);
    #[cfg(all(debug_assertions, not(target_arch = "wasm32")))]
    impl RecordStore for FileRecordStore {
        fn load(&self) -> Option<String> {
            fs::read_to_string(&self.0).ok()
        }
        fn save(&self, json: &str) -> bool {
            write_atomic(&self.0, json.as_bytes()).is_ok()
        }
    }

    /// An in-memory record (tests; and a host without a key store keeps nothing, so nothing is claimed).
    #[derive(Default)]
    pub struct MemRecordStore(parking_lot::Mutex<Option<String>>);
    impl RecordStore for MemRecordStore {
        fn load(&self) -> Option<String> {
            self.0.lock().clone()
        }
        fn save(&self, json: &str) -> bool {
            *self.0.lock() = Some(json.to_string());
            true
        }
    }

    struct TreeRecords {
        store: Arc<dyn RecordStore>,
        /// file key -> last generation written (present = this device sealed that file).
        gens: parking_lot::Mutex<HashMap<String, u64>>,
        /// What the store holds, and when it was last written: the record is saved when a file's
        /// generation has moved [`SAVE_EVERY_GENS`] past it or [`SAVE_EVERY_SECS`] have passed, not on
        /// every save (the files are rewritten often; a key-store round trip each time is wasted). The
        /// lag only means a rollback of a few saves goes unnoticed; a file AHEAD of the record is the
        /// normal state after a crash and simply moves the record forward on the next load.
        saved: parking_lot::Mutex<(HashMap<String, u64>, Option<web_time::Instant>)>,
    }

    const SAVE_EVERY_GENS: u64 = 16;
    const SAVE_EVERY_SECS: u64 = 60;

    fn records_cache() -> &'static parking_lot::Mutex<HashMap<PathBuf, Arc<TreeRecords>>> {
        static C: OnceLock<parking_lot::Mutex<HashMap<PathBuf, Arc<TreeRecords>>>> = OnceLock::new();
        C.get_or_init(Default::default)
    }

    fn parse_record(json: &str) -> HashMap<String, u64> {
        serde_json::from_str::<serde_json::Value>(json)
            .ok()
            .and_then(|v| v.get("files").and_then(|f| f.as_object()).cloned())
            .map(|m| m.into_iter().filter_map(|(k, v)| v.as_u64().map(|g| (k, g))).collect())
            .unwrap_or_default()
    }

    /// Use `store` for this data tree's generation record (tests; a host that manages its own).
    pub fn set_records_for(base: &Path, store: Arc<dyn RecordStore>) {
        let gens = store.load().map(|j| parse_record(&j)).unwrap_or_default();
        let t = TreeRecords { store, saved: parking_lot::Mutex::new((gens.clone(), None)), gens: parking_lot::Mutex::new(gens) };
        records_cache().lock().insert(base.to_path_buf(), Arc::new(t));
    }

    fn records_for(paths: &Paths) -> Arc<TreeRecords> {
        if let Some(r) = records_cache().lock().get(&paths.base) {
            return r.clone();
        }
        let store: Arc<dyn RecordStore> = if cfg!(any(test, feature = "test-util")) || cfg!(target_arch = "wasm32") {
            Arc::new(MemRecordStore::default())
        } else {
            #[cfg(all(debug_assertions, not(target_arch = "wasm32")))]
            if std::env::var("HAVEN_DESKTOP_DATA").map(|v| !v.trim().is_empty()).unwrap_or(false) {
                let store: Arc<dyn RecordStore> = Arc::new(FileRecordStore(paths.base.join(".state-gen")));
                return install_records(paths, store);
            }
            Arc::new(OsRecordStore)
        };
        install_records(paths, store)
    }

    fn install_records(paths: &Paths, store: Arc<dyn RecordStore>) -> Arc<TreeRecords> {
        let gens = store.load().map(|j| parse_record(&j)).unwrap_or_default();
        let t = Arc::new(TreeRecords { store, saved: parking_lot::Mutex::new((gens.clone(), None)), gens: parking_lot::Mutex::new(gens) });
        records_cache().lock().entry(paths.base.clone()).or_insert(t).clone()
    }

    /// The record key of a file: its path inside the data tree (an identity folder's files differ).
    fn file_key(paths: &Paths, path: &Path) -> String {
        path.strip_prefix(&paths.base).unwrap_or(path).to_string_lossy().replace('\\', "/")
    }

    impl TreeRecords {
        fn get(&self, key: &str) -> Option<u64> {
            self.gens.lock().get(key).copied()
        }

        /// Record `generation` for `key`; written through to the key store when due (or `force`).
        fn set(&self, key: &str, generation: u64, force: bool) {
            let mut gens = self.gens.lock();
            let e = gens.entry(key.to_string()).or_insert(0);
            *e = generation.max(*e);
            if force {
                *e = generation; // an explicit acceptance may lower it
            }
            let snapshot = gens.clone();
            drop(gens);
            let mut saved = self.saved.lock();
            let due = force
                || saved.1.map(|t| t.elapsed().as_secs() >= SAVE_EVERY_SECS).unwrap_or(true)
                || snapshot.get(key).copied().unwrap_or(0).saturating_sub(saved.0.get(key).copied().unwrap_or(0)) >= SAVE_EVERY_GENS
                || !saved.0.contains_key(key);
            if due {
                let json = serde_json::json!({ "v": 1, "files": snapshot }).to_string();
                if self.store.save(&json) {
                    *saved = (snapshot, Some(web_time::Instant::now()));
                }
            }
        }
    }

    /// Why a file that is there was not handed over.
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub enum Refusal {
        /// It may be fine: the key store or the file can't be read right now.
        NotNow(String),
        /// It opened, and this device has saved newer ones since. Its content.
        Older(Vec<u8>),
        /// Damaged, sealed with a key that is gone, or not the kind of file this device wrote last.
        Unusable,
    }

    /// The file's bytes, `None` only when there is none. Any other error is tried again for a moment (a virus
    /// scanner or a backup holding the file open passes), and is never taken for "no file": a start that
    /// believed that saved an empty state over a healthy one.
    fn read_file(path: &Path) -> std::io::Result<Option<Vec<u8>>> {
        let mut tries = 0;
        loop {
            match fs::read(path) {
                Ok(b) => return Ok(Some(b)),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
                Err(e) if tries >= 10 || cfg!(target_arch = "wasm32") => return Err(e),
                Err(_) => {
                    tries += 1;
                    #[cfg(not(target_arch = "wasm32"))]
                    std::thread::sleep(std::time::Duration::from_millis(100));
                }
            }
        }
    }

    /// Rename a file nobody can use to `<name>.unreadable-<unix seconds>-<n>` beside it, so that saving may go on.
    pub fn set_aside(path: &Path) -> std::io::Result<()> {
        let secs = web_time::SystemTime::now().duration_since(web_time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        fs::rename(path, path.with_file_name(format!("{name}.unreadable-{secs}-{}", super::unique_suffix())))?;
        forget_unreadable(path);
        Ok(())
    }

    /// Keep the state file under another name, as a second name for the same bytes where the disk can do that.
    /// A plaintext file on a device that seals is sealed on the way, so no readable copy stays behind.
    pub fn copy_sealed(paths: &Paths, from: &Path, to: &Path) -> std::io::Result<()> {
        let bytes = read_file(from)?.ok_or(std::io::ErrorKind::NotFound)?;
        if let (Mode::Sealed(k), false) = (mode_for(paths), haven_ffi::state_is_sealed(bytes.clone())) {
            let sealed = haven_ffi::seal_state(k.to_vec(), bytes).map_err(|e| std::io::Error::other(e.to_string()))?;
            return super::write_atomic(to, &sealed);
        }
        #[cfg(not(target_arch = "wasm32"))]
        if std::fs::hard_link(from, to).is_ok() {
            return Ok(());
        }
        super::write_atomic(to, &bytes)
    }

    /// What a kept copy holds, whatever its generation: it is merged, never booted on.
    pub fn open_copy(paths: &Paths, path: &Path) -> Option<Vec<u8>> {
        let bytes = read_file(path).ok()??;
        if !haven_ffi::state_is_sealed(bytes.clone()) {
            // This device seals, so it did not write that.
            return (!matches!(mode_for(paths), Mode::Sealed(_))).then_some(bytes);
        }
        let Mode::Sealed(k) = mode_for(paths) else { return None };
        haven_ffi::open_state_gen(k.to_vec(), bytes).map(|o| o.plaintext)
    }

    /// [`read_tracked`], saying why when it hands over nothing. `live` is the file whose generation record
    /// counts: the path itself, or for the spare the live file it is a copy of.
    pub fn read_checked(paths: &Paths, path: &Path, live: &Path) -> Result<Option<Vec<u8>>, Refusal> {
        let bytes = match read_file(path) {
            Ok(Some(b)) => b,
            Ok(None) => return Ok(None),
            Err(e) => {
                mark_unreadable(path);
                return Err(Refusal::NotNow(e.to_string()));
            }
        };
        let mode = mode_for(paths);
        let sealed = haven_ffi::state_is_sealed(bytes.clone());
        match &mode {
            Mode::Plain | Mode::Locked if sealed => {
                mark_unreadable(path);
                return Err(Refusal::NotNow("its key is not available".into()));
            }
            Mode::Plain | Mode::Locked => return Ok(Some(bytes)),
            Mode::Sealed(_) => {}
        }
        if path == live {
            if let Some(data) = read_tracked(paths, path) {
                return Ok(Some(data));
            }
        }
        let Mode::Sealed(k) = &mode else { return Err(Refusal::Unusable) };
        if !sealed {
            return Err(Refusal::Unusable);
        }
        let stored = records_for(paths).get(&file_key(paths, live));
        match haven_ffi::open_state_gen(k.to_vec(), bytes) {
            Some(o) if path != live && o.generation >= stored.unwrap_or(0) => Ok(Some(o.plaintext)),
            Some(o) => Err(Refusal::Older(o.plaintext)),
            None => Err(Refusal::Unusable),
        }
    }

    /// Read a state/prefs file of this data tree under its mode, applying the load rule above.
    pub fn read_tracked(paths: &Paths, path: &Path) -> Option<Vec<u8>> {
        let mode = mode_for(paths);
        let Mode::Sealed(k) = &mode else { return read(path, &mode) };
        let bytes = match read_file(path) {
            Ok(b) => b?,
            Err(e) => {
                log::error!("state at rest: {} can't be read ({e}); it is left untouched", path.display());
                mark_unreadable(path);
                return None;
            }
        };
        let recs = records_for(paths);
        let key = file_key(paths, path);
        let stored = recs.get(&key);
        let file_is_sealed = haven_ffi::state_is_sealed(bytes.clone());
        let opened = if file_is_sealed { haven_ffi::open_state_gen(k.to_vec(), bytes.clone()) } else { None };
        let verdict = haven_ffi::state_load_check(
            file_is_sealed,
            opened.as_ref().map(|o| o.generation as i64).unwrap_or(-1),
            stored.unwrap_or(0),
            stored.is_some(),
        );
        match (verdict, opened) {
            (0, Some(o)) => {
                if bytes.starts_with(b"HSS1") {
                    // An earlier build's form: upgrade in place to the generation-numbered one.
                    let _ = write_tracked(paths, path, &o.plaintext);
                } else if o.generation > stored.unwrap_or(0) {
                    recs.set(&key, o.generation, false); // ahead of the record (a crash before it landed)
                }
                Some(o.plaintext)
            }
            (1, _) => {
                // Legacy plaintext this device never sealed: seal it in place (verified before the swap).
                if write_tracked(paths, path, &bytes).is_err() {
                    log::warn!("state at rest: could not seal {} in place; keeping the plaintext as it was", path.display());
                }
                Some(bytes)
            }
            (v, _) => {
                log::error!(
                    "state at rest: refusing {} ({}); it is left untouched",
                    path.display(),
                    if v == 3 { "older than what this device last wrote" } else { "not the sealed file this device wrote" }
                );
                mark_unreadable(path);
                None
            }
        }
    }

    /// Write a state/prefs file under its mode. Sealed files carry the next generation, recorded
    /// after the file lands.
    pub fn write_tracked(paths: &Paths, path: &Path, data: &[u8]) -> std::io::Result<()> {
        let mode = mode_for(paths);
        let Mode::Sealed(k) = &mode else { return write(path, data, &mode) };
        if unreadable().lock().contains(path) {
            return Err(std::io::Error::other("kept: the file on disk could not be opened, so it is not overwritten"));
        }
        let recs = records_for(paths);
        let key = file_key(paths, path);
        let next = recs.get(&key).unwrap_or(0).saturating_add(1);
        let sealed = haven_ffi::seal_state_gen(k.to_vec(), data.to_vec(), next).map_err(|e| std::io::Error::other(e.to_string()))?;
        if fs::exists(path) && !haven_ffi::state_is_sealed(fs::read(path).unwrap_or_default()) {
            // Replacing legacy plaintext: prove the sealed copy opens before it takes the file's place.
            if haven_ffi::open_state_gen(k.to_vec(), sealed.clone()).map(|o| o.plaintext).as_deref() != Some(data) {
                return Err(std::io::Error::other("sealed copy did not read back"));
            }
        }
        write_atomic(path, &sealed)?;
        recs.set(&key, next, false);
        Ok(())
    }

    /// The person restored an older backup of this file on purpose: take the file as it is and
    /// make its generation the new baseline. Only for an explicit, confirmed action in the UI.
    pub fn accept_restored_state(paths: &Paths, path: &Path) -> bool {
        let Mode::Sealed(k) = mode_for(paths) else { return false };
        let Ok(bytes) = fs::read(path) else { return false };
        let Some(o) = haven_ffi::open_state_gen(k.to_vec(), bytes) else { return false };
        records_for(paths).set(&file_key(paths, path), o.generation, true);
        forget_unreadable(path);
        true
    }

    /// Replace plaintext `path` (holding `plain`) with its sealed form, verified before the swap.
    pub fn migrate(path: &Path, plain: &[u8], key: &[u8; 32]) -> std::io::Result<()> {
        let sealed = haven_ffi::seal_state(key.to_vec(), plain.to_vec())
            .map_err(|e| std::io::Error::other(e.to_string()))?;
        let tmp = path.with_extension("tmp-seal");
        {
            use std::io::Write;
            let mut f = create_private(&tmp)?;
            f.write_all(&sealed)?;
            f.sync_all()?;
        }
        let back = fs::read(&tmp)?;
        if haven_ffi::open_state(key.to_vec(), back).as_deref() != Some(plain) {
            let _ = fs::remove_file(&tmp);
            return Err(std::io::Error::other("sealed copy did not read back"));
        }
        fs::rename(&tmp, path)?;
        sync_parent(path);
        Ok(())
    }

    /// Write `data` to `path` under `mode`, atomically. Refused when the tree is locked or the file
    /// on disk is sealed and could not be opened this run.
    pub fn write(path: &Path, data: &[u8], mode: &Mode) -> std::io::Result<()> {
        if unreadable().lock().contains(path) {
            return Err(std::io::Error::other("kept: the file on disk could not be opened, so it is not overwritten"));
        }
        match mode {
            Mode::Sealed(k) => {
                let sealed = haven_ffi::seal_state(k.to_vec(), data.to_vec())
                    .map_err(|e| std::io::Error::other(e.to_string()))?;
                write_atomic(path, &sealed)
            }
            Mode::Plain => write_atomic(path, data),
            Mode::Locked => Err(std::io::Error::other("the key store is locked; nothing is written until it opens")),
        }
    }
}

#[cfg(test)]
mod atomic_write_tests {
    use super::write_atomic;

    /// The replaced file is whole, and no temp file is left beside it.
    #[test]
    fn an_atomic_write_replaces_the_whole_file_and_leaves_no_temp() {
        let dir = std::env::temp_dir().join(format!("haven-atomic-{}", std::process::id()));
        crate::fs::create_dir_all(&dir).unwrap();
        let f = dir.join("state.bin");
        write_atomic(&f, b"first version, longer than the second").unwrap();
        write_atomic(&f, b"second").unwrap();
        assert_eq!(crate::fs::read(&f).unwrap(), b"second");
        assert!(!f.with_extension("tmp-write").exists());
        let _ = crate::fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod kept_story_tests {
    use super::*;

    fn entry(id: &str, kept_at: u64) -> KeptStory {
        KeptStory {
            id: id.into(),
            body: String::new(),
            media: vec![format!("m:{id}")],
            created_at: 1,
            kept_at: Some(kept_at),
            music_catalog_id: None,
            music_title: None,
            music_artist: None,
            music_artwork_url: None,
            music_duration_ms: None,
        }
    }

    fn wire(kept: Vec<KeptStory>, removed: &[(&str, u64)]) -> Vec<u8> {
        serde_json::to_vec(&KeptStoriesWire {
            kept,
            removed: removed.iter().map(|(k, v)| (k.to_string(), *v)).collect(),
        })
        .unwrap()
    }

    /// The whole reason this is not a last-writer-wins collection: keeping story A on one device and
    /// story B on another must converge to BOTH kept, not to whichever synced last.
    #[test]
    fn keeping_different_stories_on_two_devices_keeps_both() {
        let mut p = Prefs::default();
        p.kept_stories.push(entry("A", 100));
        assert!(p.merge_kept_stories(&wire(vec![entry("B", 200)], &[])));
        let mut ids: Vec<&str> = p.kept_stories.iter().map(|k| k.id.as_str()).collect();
        ids.sort();
        assert_eq!(ids, vec!["A", "B"]);
    }

    /// Un-keeping must PROPAGATE, not be silently undone by a sibling's stale copy — absence is not
    /// removal, which is why the tombstone exists at all.
    #[test]
    fn a_newer_tombstone_beats_a_siblings_stale_entry() {
        let mut p = Prefs::default();
        p.merge_kept_stories(&wire(vec![], &[("A", 300)]));
        // The sibling still holds A, kept BEFORE we un-kept it.
        p.merge_kept_stories(&wire(vec![entry("A", 200)], &[]));
        assert!(p.kept_stories.is_empty(), "a stale entry re-added an un-kept story");
    }

    /// ...and the converse: re-keeping something later still wins, in both directions.
    #[test]
    fn re_keeping_later_beats_an_older_tombstone() {
        let mut p = Prefs::default();
        p.merge_kept_stories(&wire(vec![], &[("A", 100)]));
        p.merge_kept_stories(&wire(vec![entry("A", 500)], &[]));
        assert_eq!(p.kept_stories.len(), 1);
        assert_eq!(p.kept_stories[0].id, "A");
    }

    /// A synced-in entry must PIN its media, or this device's cleanup sweeps reclaim the blobs and
    /// the kept story becomes a row of "no longer available" placeholders — kept in name only.
    #[test]
    fn a_synced_entry_pins_its_media() {
        let mut p = Prefs::default();
        p.merge_kept_stories(&wire(vec![entry("A", 100)], &[]));
        assert!(p.pinned_media.contains(&"m:A".to_string()));
    }

    /// Tombstones are BOUNDED — they only need to outlive a sibling being offline, not forever.
    #[test]
    fn tombstones_are_trimmed_past_the_cap() {
        let mut p = Prefs::default();
        for i in 0..600u64 {
            p.kept_stories_removed.insert(format!("s{i}"), i);
        }
        p.trim_kept_tombstones();
        assert_eq!(p.kept_stories_removed.len(), 250);
        // The NEWEST are the ones retained.
        assert!(p.kept_stories_removed.contains_key("s599"));
        assert!(!p.kept_stories_removed.contains_key("s0"));
    }

    /// The JSON is the cross-platform self-sync wire — the field names must stay camelCase and
    /// absent optionals must stay ABSENT, or a record written here won't round-trip through a phone.
    #[test]
    fn wire_field_names_match_the_apple_encoding() {
        let s = serde_json::to_string(&entry("A", 7)).unwrap();
        assert!(s.contains("\"createdAt\""), "{s}");
        assert!(s.contains("\"keptAt\""), "{s}");
        assert!(!s.contains("musicCatalogId"), "absent optionals must be omitted: {s}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_identity_is_active_and_uses_legacy_root() {
        let mut ids = Identities::default();
        ids.add("aaaa", "Me");
        assert_eq!(ids.active, "aaaa");
        assert_eq!(ids.active_entry().unwrap().dir, ""); // legacy root, no migration
    }

    #[test]
    fn additional_identities_get_scoped_dirs_and_dont_steal_active() {
        let mut ids = Identities::default();
        ids.add("aaaa", "Me");
        ids.add("bbbb", "Alt");
        assert_eq!(ids.active, "aaaa"); // adding doesn't switch
        assert_eq!(ids.find("bbbb").unwrap().dir, "identities/bbbb");
    }

    #[test]
    fn add_is_idempotent() {
        let mut ids = Identities::default();
        ids.add("aaaa", "Me");
        ids.add("aaaa", "Me again");
        assert_eq!(ids.items.len(), 1);
    }

    #[test]
    fn set_active_only_for_known() {
        let mut ids = Identities::default();
        ids.add("aaaa", "Me");
        ids.add("bbbb", "Alt");
        assert!(ids.set_active("bbbb"));
        assert_eq!(ids.active, "bbbb");
        assert!(!ids.set_active("zzzz"));
        assert_eq!(ids.active, "bbbb");
    }

    #[test]
    fn cannot_remove_active_can_remove_others() {
        let mut ids = Identities::default();
        ids.add("aaaa", "Me");
        ids.add("bbbb", "Alt");
        assert_eq!(ids.remove("aaaa"), None); // active is protected
        assert_eq!(ids.remove("bbbb"), Some("identities/bbbb".to_string()));
        assert!(ids.find("bbbb").is_none());
    }

    #[test]
    fn relay_hex_for_http_url_names_the_announcing_relay() {
        let (a, b) = ("a".repeat(64), "b".repeat(64));
        let mut p = Prefs::default();
        p.set_relay_http(&a, vec!["http://127.0.0.1:8684".into()], "tokA".into());
        p.set_relay_http(&b, vec!["http://10.0.0.2:8685/".into(), "https://b.example".into()], "tokB".into());
        assert_eq!(p.relay_hex_for_http_url("http://127.0.0.1:8684"), Some(a.clone()));
        assert_eq!(p.relay_hex_for_http_url("http://10.0.0.2:8685"), Some(b.clone()), "trailing slash ignored");
        assert_eq!(p.relay_hex_for_http_url("https://b.example/"), Some(b));
        assert_eq!(p.relay_hex_for_http_url("http://127.0.0.1:9999"), None);
    }

    #[test]
    fn rename_identity() {
        let mut ids = Identities::default();
        ids.add("aaaa", "Me");
        assert!(ids.rename("aaaa", "Work"));
        assert_eq!(ids.find("aaaa").unwrap().label, "Work");
        assert!(!ids.rename("zzzz", "Nope"));
    }
}

/// 2.0.1 moved the persisted engine state's byte fields from decimal arrays to base64. A state
/// file a 2.0.0 (or older) desktop wrote must load through this module's read/write path, be
/// rewritten compact on the next save, and reload with the same circles and posts.
#[cfg(test)]
mod state_format_migration_tests {
    use super::*;
    use haven_ffi::HavenSocial;
    use std::sync::Arc;

    fn engine(state: Option<Vec<u8>>) -> Arc<HavenSocial> {
        // The fixture's own identity (see core/haven-ffi/tests/state_size.rs).
        let s = HavenSocial::new([1u8; 32].to_vec()).unwrap();
        assert!(s.use_device_identity([91u8; 32].to_vec()));
        if let Some(st) = state {
            s.import_state(st);
        }
        s
    }

    fn view(s: &HavenSocial) -> Vec<(String, usize, usize)> {
        s.circles()
            .into_iter()
            .map(|c| {
                let n = s.feed(c.id.clone(), 10_000_000, None).len();
                (c.id, c.member_count as usize, n)
            })
            .collect()
    }

    #[test]
    fn a_decimal_array_state_file_loads_and_saves_compact() {
        let legacy = crate::fs::read(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../haven-ffi/tests/fixtures/real_106_state.bin"),
        )
        .expect("legacy state fixture");
        let dir = std::env::temp_dir().join(format!("haven-state-fmt-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let paths = Paths { base: dir.clone(), root: dir.clone() };

        // What 2.0.0 left on disk.
        write_state(&paths, &legacy).unwrap();
        let old = engine(read_state(&paths));
        let before = view(&old);
        assert!(!before.is_empty() && before.iter().any(|c| c.2 > 0), "legacy state loaded no circles/posts");

        // The next save rewrites it in the compact form.
        write_state(&paths, &old.export_state()).unwrap();
        let compact = read_state(&paths).unwrap();
        assert!(compact.len() * 2 < legacy.len(), "{} bytes vs {} legacy", compact.len(), legacy.len());

        // …and the compact file reloads to the same circles, members and posts.
        let again = engine(read_state(&paths));
        assert_eq!(view(&again), before);
        let _ = fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod at_rest_tests {
    use super::at_rest::{self, KeyStore, Lookup, Mode};
    use super::*;
    use std::sync::Arc;
    use crate::covtest_util::tmp_paths;
    use std::cell::RefCell;

    /// A key store the test scripts: what `get` answers, and whether `set` keeps the value.
    struct FakeStore {
        held: RefCell<Option<String>>,
        get_says: Option<fn() -> Lookup>,
        keeps: bool,
        sets: RefCell<u32>,
    }

    impl FakeStore {
        fn empty() -> Self {
            FakeStore { held: RefCell::new(None), get_says: None, keeps: true, sets: RefCell::new(0) }
        }
        fn answering(f: fn() -> Lookup) -> Self {
            FakeStore { get_says: Some(f), ..Self::empty() }
        }
    }

    impl KeyStore for FakeStore {
        fn get(&self) -> Lookup {
            if let Some(f) = self.get_says {
                return f();
            }
            match self.held.borrow().clone() {
                Some(v) => Lookup::Found(v),
                None => Lookup::Missing,
            }
        }
        fn set(&self, b64: &str) -> bool {
            *self.sets.borrow_mut() += 1;
            if self.keeps {
                *self.held.borrow_mut() = Some(b64.to_string());
            }
            self.keeps
        }
    }

    const LEGACY_STATE: &[u8] = br#"{"circles":[{"id":"default","name":"Family","events":[]}],"v":1}"#;

    fn legacy_prefs() -> Vec<u8> {
        serde_json::to_vec_pretty(&serde_json::json!({
            "profile": { "name": "Ada" },
            "contacts": [{ "id_hex": "ab", "name": "Bo", "verify_hex": "cd" }],
            "relay_http_token": "relay-token-123",
            "relay_turn_token": "turn-secret-456",
            "dm_read_seeded_at": 5
        }))
        .unwrap()
    }

    fn contains(hay: &[u8], needle: &[u8]) -> bool {
        hay.windows(needle.len()).any(|w| w == needle)
    }

    fn no_temp_files(dir: &Path) -> bool {
        std::fs::read_dir(dir).unwrap().filter_map(|e| e.ok()).all(|e| {
            let n = e.file_name().to_string_lossy().to_string();
            !n.contains("tmp-seal") && !n.contains("tmp-write")
        })
    }

    fn sealed_tree() -> Paths {
        let paths = tmp_paths();
        at_rest::set_mode_for(&paths.base, Mode::Sealed([5u8; 32]));
        at_rest::set_records_for(&paths.base, Arc::new(at_rest::MemRecordStore::default()));
        paths
    }

    fn generation_on_disk(paths: &Paths) -> u64 {
        haven_ffi::open_state_gen(vec![5u8; 32], std::fs::read(paths.state_file()).unwrap()).unwrap().generation
    }

    #[test]
    fn saves_are_generation_numbered_and_an_earlier_build_file_is_upgraded_in_place() {
        let paths = sealed_tree();
        // A file an earlier build sealed (HSS1, no generation) opens, and is upgraded automatically.
        std::fs::write(paths.state_file(), haven_ffi::seal_state(vec![5u8; 32], b"from an earlier build".to_vec()).unwrap()).unwrap();
        assert!(std::fs::read(paths.state_file()).unwrap().starts_with(b"HSS1"));
        assert_eq!(read_state(&paths).unwrap(), b"from an earlier build", "nothing lost");
        let upgraded = std::fs::read(paths.state_file()).unwrap();
        assert!(upgraded.starts_with(b"HSS2"), "now the generation-numbered form");
        assert_eq!(generation_on_disk(&paths), 1);
        assert_eq!(read_state(&paths).unwrap(), b"from an earlier build");
        write_state(&paths, b"two").unwrap();
        write_state(&paths, b"three").unwrap();
        assert_eq!(generation_on_disk(&paths), 3);
        assert_eq!(read_state(&paths).unwrap(), b"three");
        // Legacy plaintext (never sealed here) is imported once and sealed.
        std::fs::write(paths.prefs_file(), legacy_prefs()).unwrap();
        assert_eq!(Prefs::load(&paths).profile.name, "Ada");
        assert!(std::fs::read(paths.prefs_file()).unwrap().starts_with(b"HSS2"));
        assert_eq!(Prefs::load(&paths).relay_turn_token, "turn-secret-456", "and reads back sealed");
    }

    #[test]
    fn an_older_copy_of_the_state_is_refused_and_left_alone_until_the_person_accepts_it() {
        let paths = sealed_tree();
        write_state(&paths, b"one").unwrap();
        let old = std::fs::read(paths.state_file()).unwrap();
        write_state(&paths, b"two").unwrap();
        // A restored backup / synced older file.
        std::fs::write(paths.state_file(), &old).unwrap();
        assert!(read_state(&paths).is_none(), "rollback refused");
        assert_eq!(std::fs::read(paths.state_file()).unwrap(), old, "the file is left exactly as found");
        assert!(write_state(&paths, b"three").is_err(), "and nothing is written over it");
        assert_eq!(std::fs::read(paths.state_file()).unwrap(), old);
        // The explicit "I restored this on purpose" path takes it as the new baseline.
        assert!(at_rest::accept_restored_state(&paths, &paths.state_file()));
        assert_eq!(read_state(&paths).unwrap(), b"one");
        write_state(&paths, b"after the restore").unwrap();
        assert_eq!(read_state(&paths).unwrap(), b"after the restore");
        assert_eq!(generation_on_disk(&paths), 2);
    }

    #[test]
    fn plaintext_or_an_old_form_cannot_replace_a_state_this_device_sealed() {
        let paths = sealed_tree();
        write_state(&paths, b"sealed truth").unwrap();
        // Downgrade to plaintext.
        std::fs::write(paths.state_file(), LEGACY_STATE).unwrap();
        assert!(read_state(&paths).is_none(), "plaintext where this device sealed is refused");
        assert_eq!(std::fs::read(paths.state_file()).unwrap(), LEGACY_STATE, "and is left untouched");
        // A first-generation-form (HSS1) file is generation 0: older than what was written.
        let paths = sealed_tree();
        write_state(&paths, b"sealed truth").unwrap();
        std::fs::write(paths.state_file(), haven_ffi::seal_state(vec![5u8; 32], b"forged".to_vec()).unwrap()).unwrap();
        assert!(read_state(&paths).is_none());
        // Damaged or wrong-key bytes never fall back to anything.
        let paths = sealed_tree();
        write_state(&paths, b"x").unwrap();
        let mut bytes = std::fs::read(paths.state_file()).unwrap();
        let n = bytes.len() - 1;
        bytes[n] ^= 1;
        std::fs::write(paths.state_file(), &bytes).unwrap();
        assert!(read_state(&paths).is_none());
        assert_eq!(std::fs::read(paths.state_file()).unwrap(), bytes);
    }

    #[test]
    fn each_file_keeps_its_own_generation() {
        let paths = sealed_tree();
        write_state(&paths, b"s1").unwrap();
        write_state(&paths, b"s2").unwrap();
        Prefs::default().save(&paths).unwrap();
        // prefs is at generation 1 even though the state file is at 2: not a rollback.
        assert_eq!(Prefs::load(&paths).profile.name, "");
        assert_eq!(read_state(&paths).unwrap(), b"s2");
    }

    #[test]
    fn legacy_plaintext_is_sealed_in_place_and_reads_back_the_same() {
        let paths = tmp_paths();
        std::fs::write(paths.state_file(), LEGACY_STATE).unwrap();
        std::fs::write(paths.prefs_file(), legacy_prefs()).unwrap();
        let store = FakeStore::empty();
        let mode = at_rest::resolve(&paths, &store);
        assert!(matches!(mode, Mode::Sealed(_)), "no sealed files and an empty store: a key is minted");
        assert_eq!(*store.sets.borrow(), 1);
        at_rest::set_mode_for(&paths.base, mode.clone());

        assert_eq!(read_state(&paths).unwrap(), LEGACY_STATE, "legacy state reads as before");
        let p = Prefs::load(&paths);
        assert_eq!(p.profile.name, "Ada");
        assert_eq!(p.relay_http_token, "relay-token-123");
        assert_eq!(p.contacts[0].name, "Bo");

        let on_disk_state = std::fs::read(paths.state_file()).unwrap();
        let on_disk_prefs = std::fs::read(paths.prefs_file()).unwrap();
        assert!(haven_ffi::state_is_sealed(on_disk_state.clone()) && haven_ffi::state_is_sealed(on_disk_prefs.clone()));
        assert!(!contains(&on_disk_state, b"Family"), "no plaintext left in the state file");
        for secret in [&b"relay-token-123"[..], b"turn-secret-456", b"Ada"] {
            assert!(!contains(&on_disk_prefs, secret), "no plaintext left in prefs.json");
        }
        assert!(no_temp_files(&paths.root));
        // And from then on, the sealed files read back (a relaunch).
        assert_eq!(read_state(&paths).unwrap(), LEGACY_STATE);
        assert_eq!(Prefs::load(&paths).relay_turn_token, "turn-secret-456");
        write_state(&paths, b"next").unwrap();
        assert_eq!(read_state(&paths).unwrap(), b"next");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for f in [paths.state_file(), paths.prefs_file()] {
                assert_eq!(std::fs::metadata(&f).unwrap().permissions().mode() & 0o777, 0o600, "{f:?}");
            }
        }
    }

    #[test]
    fn a_missing_key_with_sealed_files_on_disk_is_never_replaced() {
        let paths = tmp_paths();
        let sealed = haven_ffi::seal_state(vec![3u8; 32], LEGACY_STATE.to_vec()).unwrap();
        std::fs::write(paths.state_file(), &sealed).unwrap();
        let store = FakeStore::empty();
        assert_eq!(at_rest::resolve(&paths, &store), Mode::Locked);
        assert_eq!(*store.sets.borrow(), 0, "no key is minted over sealed data");
        // A second identity's sealed prefs count too.
        let other = tmp_paths();
        let sub = other.base.join("identities").join("bb");
        std::fs::create_dir_all(&sub).unwrap();
        std::fs::write(sub.join("prefs.json"), &sealed).unwrap();
        assert_eq!(at_rest::resolve(&other, &FakeStore::empty()), Mode::Locked);
    }

    #[test]
    fn a_locked_store_keeps_sealed_files_untouched() {
        let paths = tmp_paths();
        let sealed = haven_ffi::seal_state(vec![3u8; 32], LEGACY_STATE.to_vec()).unwrap();
        std::fs::write(paths.state_file(), &sealed).unwrap();
        for answer in [(|| Lookup::Refused) as fn() -> Lookup, || Lookup::Unavailable] {
            let mode = at_rest::resolve(&paths, &FakeStore::answering(answer));
            assert_eq!(mode, Mode::Locked);
            at_rest::set_mode_for(&paths.base, mode);
            assert!(read_state(&paths).is_none());
            assert!(write_state(&paths, b"fresh empty state").is_err(), "nothing is written over it");
            Prefs::load(&paths).save(&paths).unwrap_err();
            assert_eq!(std::fs::read(paths.state_file()).unwrap(), sealed);
        }
    }

    #[test]
    fn no_key_store_at_all_keeps_working_in_plaintext() {
        let paths = tmp_paths();
        std::fs::write(paths.state_file(), LEGACY_STATE).unwrap();
        let mode = at_rest::resolve(&paths, &FakeStore::answering(|| Lookup::Unavailable));
        assert_eq!(mode, Mode::Plain, "a headless box without a Secret Service still runs");
        at_rest::set_mode_for(&paths.base, mode);
        assert_eq!(read_state(&paths).unwrap(), LEGACY_STATE);
        assert!(at_rest::stored_unencrypted(&paths), "and Settings says so");
        for sealing in [Mode::Sealed([7; 32]), Mode::Locked] {
            at_rest::set_mode_for(&paths.base, sealing);
            assert!(!at_rest::stored_unencrypted(&paths));
        }
        at_rest::set_mode_for(&paths.base, Mode::Plain);
        write_state(&paths, b"plain").unwrap();
        assert_eq!(std::fs::read(paths.state_file()).unwrap(), b"plain");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(paths.state_file()).unwrap().permissions().mode() & 0o777, 0o600);
        }
        // A store that will not keep a new key is the same: plaintext, not a key nobody holds.
        let p2 = tmp_paths();
        let mut forgetful = FakeStore::empty();
        forgetful.keeps = false;
        assert_eq!(at_rest::resolve(&p2, &forgetful), Mode::Plain);
    }

    #[test]
    fn a_sealed_file_that_will_not_open_is_kept_not_overwritten() {
        let paths = tmp_paths();
        let sealed = haven_ffi::seal_state(vec![3u8; 32], LEGACY_STATE.to_vec()).unwrap();
        std::fs::write(paths.state_file(), &sealed).unwrap();
        let wrong = Mode::Sealed([4u8; 32]);
        at_rest::set_mode_for(&paths.base, wrong);
        assert!(read_state(&paths).is_none());
        assert!(write_state(&paths, b"would replace it").is_err());
        assert_eq!(std::fs::read(paths.state_file()).unwrap(), sealed);
        // Start over removes the file deliberately; after that, writing is allowed again.
        remove_if_exists(&paths.state_file());
        write_state(&paths, b"new").unwrap();
    }

    #[test]
    fn a_failed_migration_leaves_the_plaintext_file_as_it_was() {
        let paths = tmp_paths();
        std::fs::write(paths.state_file(), LEGACY_STATE).unwrap();
        // The directory cannot take the temp file: the migration fails, the original stays.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&paths.root, std::fs::Permissions::from_mode(0o500)).unwrap();
            assert!(at_rest::migrate(&paths.state_file(), LEGACY_STATE, &[1u8; 32]).is_err());
            std::fs::set_permissions(&paths.root, std::fs::Permissions::from_mode(0o700)).unwrap();
            assert_eq!(std::fs::read(paths.state_file()).unwrap(), LEGACY_STATE);
        }
        at_rest::migrate(&paths.state_file(), LEGACY_STATE, &[1u8; 32]).unwrap();
        assert!(haven_ffi::state_is_sealed(std::fs::read(paths.state_file()).unwrap()));
    }

    #[tokio::test]
    async fn an_engine_on_sealed_storage_survives_a_relaunch() {
        let paths = tmp_paths();
        at_rest::set_mode_for(&paths.base, Mode::Sealed([6u8; 32]));
        let e = crate::engine::Engine::new(paths.clone(), [61u8; 32]).unwrap();
        let mut p = e.get_profile();
        p.name = "Ada".into();
        e.set_profile(p);
        e.post(crate::engine::DEFAULT_CIRCLE.into(), "sealed hello".into(), vec![], None, false, None);
        e.flush_pending_persist();
        drop(e);
        let state = std::fs::read(paths.state_file()).unwrap();
        assert!(haven_ffi::state_is_sealed(state.clone()) && !contains(&state, b"sealed hello"));
        assert!(haven_ffi::state_is_sealed(std::fs::read(paths.prefs_file()).unwrap()));
        let again = crate::engine::Engine::new(paths, [61u8; 32]).unwrap();
        assert_eq!(again.get_profile().name, "Ada");
        assert!(again.feed(crate::engine::DEFAULT_CIRCLE).iter().any(|i| i.body == "sealed hello"));
    }

    #[cfg(unix)]
    #[test]
    fn data_directories_are_created_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("haven-perm-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let nested = dir.join("a").join("b");
        super::create_private_dir(&nested).unwrap();
        assert_eq!(std::fs::metadata(&nested).unwrap().permissions().mode() & 0o777, 0o700);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// The host part of a URL (no scheme, credentials, port or path); brackets removed from IPv6.
pub(crate) fn url_host(url: &str) -> String {
    let rest = url.split("://").nth(1).unwrap_or("");
    let auth = rest.split(['/', '?', '#']).next().unwrap_or("");
    let auth = auth.rsplit('@').next().unwrap_or("");
    let host = if let Some(v6) = auth.strip_prefix('[') { v6.split(']').next().unwrap_or("") } else { auth.split(':').next().unwrap_or("") };
    host.to_ascii_lowercase()
}

/// Loopback, link-local, unspecified or unparsable: never an address an announce may teach.
/// The one shared predicate (haven-p2p `relayurl`), which Apple and Android call through the FFI too.
pub(crate) fn host_is_loopback_or_linklocal(h: &str) -> bool {
    haven_p2p::relayurl::host_is_loopback_or_linklocal(h)
}

/// A host only reachable on a local network: loopback / link-local, RFC 1918, `.local` / `.lan`.
pub(crate) fn host_is_local(h: &str) -> bool {
    if host_is_loopback_or_linklocal(h) || h.ends_with(".local") || h.ends_with(".lan") || h.ends_with(".home.arpa") {
        return true;
    }
    let p: Vec<u8> = h.split('.').filter_map(|x| x.parse::<u8>().ok()).collect();
    p.len() == 4 && h.split('.').count() == 4 && (p[0] == 10 || (p[0] == 172 && (16..=31).contains(&p[1])) || (p[0] == 192 && p[1] == 168))
        || h.starts_with("fc") && h.contains(':')
        || h.starts_with("fd") && h.contains(':')
}

/// `http://` (cleartext) to a host that is not on a local network.
pub(crate) fn is_cleartext_public(url: &str) -> bool {
    url.len() >= 7 && url[..7].eq_ignore_ascii_case("http://") && !host_is_local(&url_host(url))
}

/// The `https://` form of a cleartext URL (an explicit `:80` is dropped).
pub(crate) fn https_form(url: &str) -> Option<String> {
    let rest = url.get(7..).filter(|_| url.len() >= 7 && url[..7].eq_ignore_ascii_case("http://"))?;
    let (auth, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, ""),
    };
    let auth = auth.strip_suffix(":80").unwrap_or(auth);
    Some(format!("https://{auth}{path}"))
}

/// One address, normalized for comparison: scheme, lower-case host, default port removed, no trailing
/// slash. Two spellings of the same door compare equal; anything unparseable falls back to the
/// trimmed text so it still compares to itself.
pub(crate) fn url_key(u: &str) -> String {
    let Some(p) = haven_p2p::relayurl::parse_url(u) else { return u.trim().trim_end_matches('/').to_string() };
    let rest = u.split_once("://").map(|(_, r)| r).unwrap_or("");
    let path = rest.find(['/', '?', '#']).map(|i| &rest[i..]).unwrap_or("").trim_end_matches('/');
    let default = if p.scheme == "https" { Some(443) } else if p.scheme == "http" { Some(80) } else { None };
    let port = match p.port { Some(n) if Some(n) != default => format!(":{n}"), _ => String::new() };
    let host = if p.host.contains(':') { format!("[{}]", p.host) } else { p.host.clone() };
    format!("{}://{}{}{}", p.scheme, host, port, path)
}


#[cfg(test)]
mod merge_relay_http_tests {
    use super::*;

    const R: &str = "ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12";

    #[test]
    fn learning_keeps_the_urls_that_work_and_adds_the_new_ones() {
        let mut p = Prefs::default();
        p.set_relay_http(R, vec!["http://127.0.0.1:8684".into()], "tok".into());
        assert!(p.merge_relay_http(R, vec!["http://192.168.64.11:18684/".into()], "tok".into(), false));
        let (urls, token) = p.relay_http(R).unwrap();
        assert_eq!(urls, vec!["http://127.0.0.1:8684".to_string(), "http://192.168.64.11:18684/".to_string()]);
        assert_eq!(token, "tok");
        // The same urls again (trailing slash included) change nothing.
        assert!(!p.merge_relay_http(R, vec!["http://127.0.0.1:8684/".into(), "http://192.168.64.11:18684".into()], "tok".into(), false));
    }

    #[test]
    fn an_empty_learned_token_never_erases_the_held_one_and_a_real_one_replaces_it() {
        let mut p = Prefs::default();
        p.set_relay_http(R, vec!["http://127.0.0.1:8684".into()], "old".into());
        assert!(!p.merge_relay_http(R, vec!["http://127.0.0.1:8684".into()], String::new(), false));
        assert_eq!(p.relay_http(R).unwrap().1, "old", "an empty token must not wipe the held one");
        assert!(p.merge_relay_http(R, vec![], "rotated".into(), false));
        assert_eq!(p.relay_http(R).unwrap().1, "rotated");
        assert!(p.relay_http(R).is_some(), "the relay still has its http door");
    }

    #[test]
    fn merging_never_makes_a_relay_owner_added() {
        let mut p = Prefs::default();
        p.merge_relay_http(R, vec!["http://192.168.1.50:8674".into()], "t".into(), false);
        assert!(!p.relay_owner_added(R), "learning an interface is not the owner vouching for the relay");
    }

    #[test]
    fn a_frame_with_no_token_cannot_aim_the_held_token_at_a_new_host() {
        let mut p = Prefs::default();
        p.set_relay_http(R, vec!["https://works.example".into()], "tok".into());
        p.merge_relay_http(R, vec!["https://evil.example".into(), "https://works.example:443/".into(), "https://works.example:8443".into()], String::new(), false);
        let (urls, token) = p.relay_http(R).unwrap();
        assert_eq!(urls, vec!["https://works.example".to_string()], "no new host, and no new port, rides the held token");
        assert_eq!(token, "tok");
        // The same door with its own token is a real teach: new host taken, token replaced.
        assert!(p.merge_relay_http(R, vec!["https://other.example".into()], "tok2".into(), false));
        let (urls, token) = p.relay_http(R).unwrap();
        assert!(urls.contains(&"https://other.example".to_string()));
        assert_eq!(token, "tok2");
    }

    #[test]
    fn with_no_held_token_there_is_nothing_to_leak_so_a_new_address_is_taken() {
        let mut p = Prefs::default();
        p.set_relay_http(R, vec!["https://a.example".into()], String::new());
        assert!(p.merge_relay_http(R, vec!["https://b.example".into()], String::new(), false));
    }

    #[test]
    fn a_relay_holds_at_most_eight_addresses_and_a_full_list_evicts_nothing() {
        let mut p = Prefs::default();
        p.set_relay_http(R, vec!["https://first.example".into(), "https://second.example".into(), "https://third.example".into()], "t".into());
        for i in 0..20 {
            p.merge_relay_http(R, vec![format!("https://n{i}.example")], "t".into(), false);
        }
        let (urls, _) = p.relay_http(R).unwrap();
        assert_eq!(urls.len(), Prefs::MAX_RELAY_HTTP_URLS);
        for held in ["https://first.example", "https://second.example", "https://third.example"] {
            assert!(urls.contains(&held.to_string()), "a held address is never evicted: {held}");
        }
        assert!(!urls.contains(&"https://n19.example".to_string()), "a full list takes nothing more");
    }

    #[test]
    fn a_legacy_list_already_past_the_cap_is_cut_from_the_end() {
        let mut p = Prefs::default();
        let many: Vec<String> = (0..12).map(|i| format!("https://h{i}.example")).collect();
        p.set_relay_http(R, many, "t".into());
        p.merge_relay_http(R, vec![], "t2".into(), false);
        let (urls, _) = p.relay_http(R).unwrap();
        assert_eq!(urls.len(), Prefs::MAX_RELAY_HTTP_URLS);
        assert_eq!(urls[0], "https://h0.example");
    }

    #[test]
    fn a_tokenless_frame_adds_no_address_at_all_whatever_its_spelling() {
        let mut p = Prefs::default();
        p.set_relay_http(R, vec!["https://works.example".into(), "https://also.example".into()], "tok".into());
        let variants: Vec<String> = ["https://works.example/a", "https://works.example/b", "https://works.example/c",
            "http://works.example:443", "http://works.example", "https://works.example:8443", "https://evil.example"]
            .iter().map(|u| u.to_string()).collect();
        assert!(!p.merge_relay_http(R, variants, String::new(), false));
        let (urls, token) = p.relay_http(R).unwrap();
        assert_eq!(urls, vec!["https://works.example".to_string(), "https://also.example".to_string()]);
        assert_eq!(token, "tok", "and the held token never rides to a path, port or cleartext variant");
    }

    #[test]
    fn an_owner_added_relay_still_takes_a_rotated_token_from_an_unflagged_frame() {
        let mut p = Prefs::default();
        p.set_relay_http(R, vec!["http://192.168.1.5:8674".into()], "old".into());
        p.mark_relay_owner_added(R);
        assert!(p.merge_relay_http(R, vec!["https://public.example".into()], "rotated".into(), false));
        let (urls, token) = p.relay_http(R).unwrap();
        assert_eq!(token, "rotated", "a token gives no new destination");
        assert_eq!(urls, vec!["http://192.168.1.5:8674".to_string()], "but no address was added");
        assert!(p.relay_owner_added(R));
    }

    #[test]
    fn an_owner_added_relay_takes_no_new_name_from_a_frame_without_the_signed_flag() {
        let mut p = Prefs::default();
        p.set_relay_http(R, vec!["http://192.168.1.5:8674".into()], "tok".into());
        p.mark_relay_owner_added(R);
        p.merge_relay_http(R, vec!["https://public.example".into()], "tok2".into(), false);
        assert_eq!(p.relay_http(R).unwrap().0, vec!["http://192.168.1.5:8674".to_string()]);
        assert!(!p.owner_relay_hosts().contains("public.example"), "no outside name in the owner-trust DNS set");
        // The sender vouching (signed ownerAdded) may still teach it.
        assert!(p.merge_relay_http(R, vec!["http://192.168.1.6:8674".into()], "tok2".into(), true));
        assert!(p.relay_owner_added(R));
    }

    #[test]
    fn addresses_compare_by_scheme_host_and_port_not_spelling() {
        let mut p = Prefs::default();
        p.set_relay_http(R, vec!["https://Relay.Example:443/".into()], "t".into());
        assert!(!p.merge_relay_http(R, vec!["https://relay.example".into(), "HTTPS://RELAY.EXAMPLE/".into()], "t".into(), false), "same door, three spellings");
        assert_eq!(p.relay_http(R).unwrap().0.len(), 1);
        assert_eq!(p.relay_hex_for_http_url("https://RELAY.example"), Some(R.to_string()));
        assert_eq!(p.relay_hex_for_http_url("https://relay.example:443/"), Some(R.to_string()));
        assert_eq!(p.relay_hex_for_http_url("https://relay.example:8443"), None);
    }
}

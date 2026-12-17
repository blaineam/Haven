# Architectural decisions

Each entry is a decision we've committed to, with the reasoning and the honest
trade-off. Newest concerns first.

## D1 — "No surveillance, near-zero cost" instead of "literally no servers"

**Decision:** Allow tiny, swappable, **federated relays** that only route opaque
encrypted blobs and hold zero plaintext / zero PII. They are never load-bearing
for trust, and anyone can run one.

**Why:** Pure zero-server is physically in tension with "reliable, including a web
client." Two phones behind home routers can't always reach each other directly
(~15–20% of connections need a relay due to symmetric/CGNAT). Peers also go
offline, so content needs somewhere to wait. Forcing "sender must stay online"
would wreck the experience for the non-technical family users this is *for*.

**Trade-off:** There is some always-on infrastructure. We make it cheap (a $5 box),
dumb (sees only ciphertext), and federated (no single one matters), and frame the
product promise as *no surveillance / no data collection* rather than *no servers*.

## D2 — Identity is a keypair; no PII

**Decision:** An account is an on-device keypair. The public key is the user id and
routable address. Contacts are added by QR (in person) or link (remote). Recovery
is via passphrase-encrypted escrow in the user's *own* iCloud Keychain / Secure
Enclave + an exportable recovery code.

**Why:** No phone/email means no PII to collect, leak, or subpoena. Public-key
identity is also exactly what the transport layer needs to dial a peer.

**Trade-off:** Losing the key = losing the identity, so recovery UX is a real
problem we own (not the user's email provider's).

## D3 — Group encryption via MLS (`mls-rs`), not pairwise Signal

> **Superseded in 1.0.7 — kept for the record.** The group layer that shipped is MLS-*shaped*, not
> RFC 9420: TreeKEM mechanisms (propose/commit/welcome, O(log n) path updates, a one-way epoch
> schedule) implemented over Haven's **own** hybrid post-quantum primitives in
> `core/haven-p2p/src/treekem.rs`. There is **no `mls-rs` dependency** in the workspace. The reason is
> D4 below: every ratified MLS ciphersuite is classical, so wire-interoperating with RFC 9420 would
> have regressed the post-quantum posture that is the point of the product. The "1:1 chats are just
> 2-member groups" framing survives. See `docs/TREEKEM-DESIGN.md`.

**Decision (as taken):** Use **MLS (RFC 9420)** for all E2E encryption, via AWS's **`mls-rs`**.
1:1 chats are just 2-member groups.

**Why:** The product is *groups* (family, friends), and MLS is built for efficient
group membership changes. `mls-rs` has a pluggable crypto-provider model, which is
what lets us register hybrid post-quantum ciphersuites (see D4) — OpenMLS is more
locked to its built-in suites.

## D4 — Hybrid post-quantum crypto everywhere

**Decision:** Derive every content key from a **hybrid** of classical + PQ:
- KEM: **X25519 + ML-KEM-768** (FIPS 203), mixed via HKDF-SHA256.
- Signatures/identity: **Ed25519 + ML-DSA** (FIPS 204). *(ML-DSA is the next crypto
  addition; the `sign`/`verify` seam is already isolated. Ed25519 ships first.)*
- Symmetric: **AES-256-GCM** (already quantum-resistant).

**Why:** Relays route ciphertext an adversary could store today and crack with a
future quantum computer ("harvest now, decrypt later"). Hybrid means an attacker
must break *both* primitives, so we're never weaker than classical even if young PQC
algorithms are later found flawed. Same approach as Signal PQXDH and Apple PQ3.

**Trade-off:** Slightly larger keys/signatures (ML-KEM ct ~1 KB, ML-DSA sig ~2–3 KB).
Negligible against media; only mildly relevant to tiny text messages.

**Status:** Hybrid PQ **KEM** is implemented and tested (`crypto.rs`). Hybrid PQ
**signatures** are staged next.

## D5 — Transport priority ladder: Bluetooth → local WiFi → relay

**Decision:** A path-selector races available transports and prefers the
cheapest/most-private reachable one: Bluetooth (presence + small payloads) → local
or peer-to-peer WiFi (bulk) → relay (last resort). Bulk transfers skip Bluetooth's
low-bandwidth pipe.

**Why:** Staying off the relay is better for privacy, latency, and cost. Bluetooth
is always-on and works with no network at all; local WiFi is the high-bandwidth lane
for big files.

**Trade-offs / honest limits:**
- Web/Android-web clients **cannot** do Bluetooth or WiFi-direct (no browser API),
  so they always use WebRTC/relay. The rich local mesh is a native superpower.
- Apple↔Android *local* transport is hard (AWDL vs Nearby/WiFi-Direct don't
  interoperate); cross-OS over relay always works. A custom BLE+socket protocol for
  cross-OS local is a later milestone.

## D6 — Rust core, native UIs (Swift + Kotlin via UniFFI)

> **Updated (2026-06-22):** the WASM path was dropped with the web client (see
> [`WEB-PARITY.md`](WEB-PARITY.md)). The core is now shared to **Swift** (Apple) and
> **Kotlin** (Android) via UniFFI; there is no wasm-bindgen client.

**Decision:** One Rust crate (`haven-p2p`) is the single source of truth for all
security-critical logic. It's exposed to Swift via **UniFFI** (XCFramework) and to the
Android client via **UniFFI Kotlin** bindings.

**Why:** `iroh` and `mls-rs` are Rust, and one core means every native client runs
*identical* crypto — no second implementation to audit or drift.

**Trade-off:** Requires a Rust toolchain in the build (the user already runs a
Rust-XCFramework pipeline for MLX, so this is a paved road). `rustup` + iOS targets
must be installed before the XCFramework step (the Homebrew Rust on this machine has
no `rustup` yet).

## D7 — Reach-me links carry only the id + a verification hash

**Decision:** A link is `haven://u/<id>#<verify>` or `https://<domain>/u/<id>#<verify>`.
It carries the 32-byte Ed25519 id (resolved to a live address via decentralized
discovery) and a 16-byte hash of the full hybrid key bundle, kept in the URL
**fragment** so no web server ever sees it. Using a link creates a *pending* request
the owner must approve. See [`LINK-SYSTEM.md`](LINK-SYSTEM.md).

**Why:** Permanent, server-free, works on a plain static website, and the fragment
keeps even the hosting page blind. The pending-approval step is the spam/abuse
defense for a publicly posted link.

## D8 — Apple Music = share references, not audio

**Decision:** Music sharing means attaching a track/playlist *reference*; each user
plays it through their own Apple Music subscription (MusicKit native, MusicKit JS on
web). Users' own audio files flow through the normal encrypted file path.

**Why:** MusicKit/DRM forbids transmitting the audio itself. This is the only legal
model — and it's clean: no piracy, no licensing exposure.

**Trade-off:** A friend without a subscription hears 30-second previews.

## D9 — Calls: WebRTC mesh now, E2E SFU later

**Decision:** Group audio/video via WebRTC mesh for small groups (≤~5), which stays
serverless. Larger calls later via an insertable-streams E2E SFU that relays frames
it can't decrypt.

**Why:** Mesh uplink dies beyond ~5 participants, but small family/friend calls fit
mesh and need no server.

## D10 — Safety is on-device and graph-bounded

**Decision:** Blocking is client-side refusal + group removal. Sensitive-content
guards use Apple's on-device `SensitiveContentAnalysis` (nothing leaves the device).
Distribution is friend-graph-only — **no global discovery feed, ever**.

**Why:** Aligns with the no-server / no-data ethos and is the defensible answer to
abuse (incl. CSAM): on-device analysis + invite-only, graph-bounded sharing. Also
structurally prevents the doomscroll the product exists to avoid.

## D11 — Edit & unsend as signed, ordered events (with timers + an "edited" badge)

**Decision:** Messages are immutable once sent. **Editing** posts a new signed
`Edit{target, new_ciphertext, ts}` event into the same MLS group; clients render the
latest version and show an **"Edited"** badge (keeping the original timestamp).
**Unsending** posts a signed `Retract{target, ts}` event; honoring clients remove the
content and show **"Message unsent."** Both are gated by client-enforced **timers**
(e.g. edit ≤ 15 min, unsend ≤ a few min); receivers reject edit/retract events whose
`ts` falls outside policy, so the window can't be abused later.

**Why:** With no central store, you can't mutate a row — but a signed, ordered event
*is* the edit history, and it's tamper-evident within the group (everyone sees the
same sequence). The badge/“unsent” marker are themselves part of that history.

**Honest limit:** unsend is **best-effort**, exactly like iMessage/Signal. We can't
force deletion on a recipient's *device*, a *modified* client, or a *screenshot*, and
a relay may have briefly held an encrypted copy. The timer + signed retract are the
strongest guarantees possible without a server policing everyone's device.

## D12 — License: PolyForm Noncommercial 1.0.0, copyright retained

**Decision:** The codebase is **source-available under PolyForm Noncommercial 1.0.0**
(`LICENSE`). Copyright is retained by Blaine Miller, who distributes the official
store binaries — permitted because the copyright holder isn't bound by the public
license. Outside contributions require a lightweight **CLA/DCO** granting relicensing
rights, so the official distribution stays unencumbered. _(Amended 2026-08-22 — D20: the
store binaries are free now; the licensing reasoning is unchanged.)_

**Why:** PolyForm Noncommercial cleanly does the one thing requested — anyone may
read, learn from, fork, and use it noncommercially, but **not** ship it commercially.
It's professionally drafted and plain-language.

**Terminology honesty:** this is **"source-available," not OSI-approved "open
source"** — the noncommercial restriction is exactly what disqualifies it from the
OSI definition. Fine to call it open *source* loosely, but not *open-source licensed*.

**Alternatives if you ever want *eventual* true-OSS:** FSL (Functional Source
License, converts to MIT/Apache after ~2 years) or BSL (Business Source License,
time-delayed). Swap-in is a one-file change.

## D13 — One Rust core → every platform

**Decision:** Because all security-critical logic lives in `haven-p2p` (Rust), new
clients are mostly UI:

> **Updated (2026-06-23):** the web (WASM) client was dropped — a browser can't be an
> iroh peer (see [`WEB-PARITY.md`](WEB-PARITY.md)). Android is now a *native* UniFFI →
> Kotlin client (in progress, `android/`), and macOS ships from a **native AppKit/SwiftUI
> target** (`HavenMac`) — **Mac Catalyst was dropped 2026-06-23** (see
> [`MACOS-NATIVE-PORT.md`](MACOS-NATIVE-PORT.md)).

| Platform | How | Effort |
|---|---|---|
| iOS / iPadOS / macOS | SwiftUI + UniFFI (XCFramework); macOS is a **native** AppKit-backed target (Catalyst dropped) | primary |
| **Android** | **native** Jetpack Compose + **UniFFI → Kotlin/JNI** over the *same* core | low–medium |
| ~~Web~~ | ~~wasm-bindgen → WASM~~ — **abandoned** (no browser iroh peer) | n/a |
| **Windows / Linux desktop** | native client reusing the Rust core | low–medium |
| **Apple Watch** | companion app, Rust core via `aarch64-apple-watchos` (tier-3) | scoped (see below) |

**Watch scope (honest):** messages, photos, reactions, notifications, quick replies,
and possibly audio messages/calls are feasible. **Bulk video / large-file transfer is
not** (watchOS media + bandwidth limits; cf. our watchOS video-wall findings). Ship
the Watch as a glanceable companion, not a full client.

**Why:** The Rust-core decision (D6) is what makes "someone can build an Android
client easily" actually true — they inherit identity, crypto, links, and transport
for free and only write UI.

> **D14 is partially superseded by [D15](#d15--zero-operator-cost-senders-own-storage-free-relays).**
> The two-role split and IP guarantees still hold; the *operator-funded quota'd
> bucket* and its quota machinery are dropped.

## D14 — Two relay roles; storage is BYO/federated; honest IP guarantees

**Decision:** Split "relay" into two roles (full detail in `RELAY-AND-DEPLOY.md`):
- **Connection relay** — stateless live packet forwarder for NAT traversal.
- **Storage relay ("mailbox")** — sealed blobs on the relay's own local disk (the
  in-app relay or `haven-relay` daemon), for offline delivery and large/lossless files.

Storage is a **Haven relay mailbox** or the user's **own S3-compatible bucket**
(AWS S3, Cloudflare R2, Backblaze B2, MinIO) — so there is no central service. A
**deployment tool**
(`haven-relay`, OpenTofu + CLI) lets any entity stand up a compliant relay on AWS/GCP/
Azure/Hetzner/Fly/DO/Cloudflare-R2/Oracle/bare-VPS in one command, with
privacy-hardened defaults that are hard to disable.

**IP privacy — the honest version (also in `THREAT-MODEL.md`):** a relay/storage node
*transiently handles* your IP because that's how bytes reach you; "no node ever sees
your IP" is false and we won't claim it. We **do** guarantee, by default config:
- **zero logging / zero persistence** (RAM-only, provider logs disabled),
- **no linkage to a real-world you** — but *not* "the relay can't see who's connecting":
  a relay authenticates the peer by its iroh node id, which **is** your Haven public key
  (`core/haven-net/src/blobstore.rs:537`), because that's what enforces circle-membership
  authorization and keeps a stranger from enumerating a mailbox. So `IP ↔ node id` is
  available to it in memory while it moves your bytes. It has no account, name, email or
  phone to attach that key to, and it holds no content key,
- **quota without identity** (blind-signed Privacy-Pass-style tokens),
- **your own path if you want IP *hiding*** — run behind your own VPN, or use a
  relay/discovery node you host yourself. An opt-in onion/proxy (Tor) mode was evaluated
  and **declined**: Tor is TCP-only and cannot carry iroh's QUIC/UDP data plane or WebRTC
  calls, and the only constructible variant deletes direct P2P and calling (see `TOR.md`).

Promise: the Haven relay software is built **not to log or persist, and to carry only ciphertext it cannot read**; Haven never sells data. Not "never seen" — a relay necessarily learns `IP ↔ node id` for as long as it is moving your bytes, and the software keeps none of it. A relay run by someone else is theirs to configure, so run your own if that matters.

**Why:** Removes you as a central operator, lets the network be genuinely federated,
and makes the strongest IP claim that is actually true rather than a comforting lie.

## D15 — Zero operator cost: relay-mailbox / BYO storage, free relays

**Decision:** The operator pays **nothing monthly** and runs nothing required:
- **Storage = a Haven relay mailbox** (sealed blobs on a user/community-run relay's
  own local disk — the in-app relay or `haven-relay` daemon) or the user's **own
  S3-compatible bucket** (AWS S3, Cloudflare R2, Backblaze B2, MinIO). No
  operator-funded bucket. "The user funds their own storage," literally.
- **Connection relay** = iroh/n0 **free public relays** + community-run relays;
  hole-punching via **public STUN**; discovery via the **mainline DHT**.
- **Hosting** = GitHub Pages (`blaineam.github.io`) for the invite-landing page, AASA,
  and marketing page. **Notifications** = a blind APNs relay on Cloudflare Workers
  (free tier; see [`NOTIFICATIONS.md`](NOTIFICATIONS.md)).
- App is a **one-time $9.99, no subscription**. _(Superseded 2026-08-22 by D20: free.)_

**This deletes** the 512MB quota, blind-signed tokens, App Attest gating, the storage
subscription, and the funded default bucket — they only existed to meter a bucket the
operator would have funded. `haven-relay` (D14) remains as an **optional** community /
self-host reliability layer, never required.

**Trade-offs (dependency, not dollars):**
- Connection relay depends on **best-effort free third-party relays** (no SLA);
  degradation hits hard-NAT links and live calls until community/self relays fill in.
- **Offline delivery needs a reachable mailbox.** With neither peer online, delivery
  needs a Haven relay mailbox or the sender's own S3-compatible bucket; either is
  cross-platform, so any client can read it.

**Why:** The user explicitly wants no monthly cost, not even $5/mo. Self-funded
storage + free infrastructure achieves that and simplifies the product. See
`OPERATING-COSTS.md`.

## D16 — Multi-device: one account, per-device keys (not a shared key)

**Decision:** A user is **one account identity** with multiple **authorized
devices**, each holding its *own* keypair. No private key is copied between devices.
The account identity key signs a **device credential** per device; each device is its
own **MLS leaf**, so messages are received on all of them. Full design in
`MULTI-DEVICE.md`.

> **Reality check (2026-07):** the *shipped* system diverges from this ideal, and the docs must
> not assert the ideal as fact. (1) A linked device today holds a **copy of the account master
> seed** (`haven-seed:` move-to-device transfers it) and runs under it — a private key **is**
> effectively copied, contra the sentence above. (2) There is **no MLS** in the tree; group
> keying is sender-keys + epochs (`GROUP-KEYING.md`), and multi-device is signed device bindings
> + a CRDT (`selfsync`), not MLS leaves. (3) Consequently device revocation is **advisory, not
> cryptographic** — a revoked-but-compromised device keeps decrypting and can re-add itself. The
> cryptographic fix (**seed-drop** re-key) is **designed and planned for 1.0.7**, not shipped —
> see [`SEED-DROP-DESIGN.md`](SEED-DROP-DESIGN.md). The "instant revocation" and "MLS leaf" phrasing
> below records the original intent; read it as target, not current behavior.

- **Linking:** new device shows a QR/code → an authorized device confirms a short
  verification phrase → issues a signed credential → adds the device as a leaf to all
  groups. No PII.
- **Always-on device** (esp. a Mac) acts as the user's **personal store-and-forward
  node**, caching encrypted traffic and forwarding it to other devices when they come
  online (advances the $0 goal — hardware the user already owns).
- **Revocation:** account key signs an updated device list excluding a lost device; an
  MLS Remove commit re-keys the groups. The user keeps their identity.
- **Recovery:** account key is escrowed (D2) so losing all devices is recoverable.

**Why (vs. copying one key everywhere):** a shared key can't be revoked — a stolen
device would force a brand-new identity and re-establishing every contact. Per-device
keys give instant revocation, least privilege, and fit MLS natively (each device = a
leaf, D3). This is the Signal/iMessage/Matrix approach.

**Trade-offs / honest limits:** more moving parts than copying a key; the account key
is the crown jewel (compromise = full-account compromise — mitigated by escrow +
Secure Enclave + not needing it for daily messaging); long-offline devices must replay
the **ordered** MLS commit backlog to catch up; a web client is a weak always-on node
(native desktop is the real forwarder).

## D17 — Scheduled "send later" fires from an awake device

**Decision:** Scheduled messages are queued as **plaintext-at-rest, synced across the
user's own devices**, and **sealed-and-sent at send time** by whichever authorized
device is awake — the **always-on device (D16) is the primary firer**. Not pre-sealed
(MLS epoch could go stale before T). Editable/cancelable until fired (D11). Two modes:
**send-time** (default, private — nothing transmitted until T) and **display-time**
(optional — pre-delivered, revealed at T; resilient but weaker secrecy, for non-secret
timed posts). Full design in `SCHEDULED-MESSAGES.md`.

**Why:** No server exists to hold a queue and fire it, so the send must originate from
one of the user's own devices; the always-on device makes exact-time sending possible.
Queueing plaintext (not ciphertext) avoids MLS epoch staleness.

**Trade-offs / honest limits:** without an always-on device, iOS background wake-ups
(`BGTaskScheduler`) are best-effort — a scheduled send may go out late (and is marked
"scheduled for X, sent Y") rather than exactly on time. Double-send is prevented by a
primary-firer designation plus recipient-side message-id dedup.

## D18 — Camera, Apple Music on posts, audio crossfade (security-audited)

**Decision:** Add an in-app camera (photos+video), the ability to attach an Apple
Music song that plays alongside a post (artist+title pill + playing animation), and a
clean audio crossfade (attached music plays; video muted by default; unmute fades
music out / video in). Full design + per-feature security audit in `MEDIA-AND-MUSIC.md`.

**Security posture (the point):**
- **Camera media is sealed E2E before it leaves the device**; sandbox-only, EXIF/GPS
  stripped by default, no analytics, temp files deleted after seal. No server path →
  nothing for the maker to be compelled to produce.
- **Apple Music = references only, never audio** (legal, no piracy); the `TrackRef`
  rides inside the already-sealed event; MusicKit auth is per-device; Haven sees no
  Apple ID / library / listening data and adds **no central component** — the
  maker-holds-no-keys property is preserved.
- **Crossfade has no security surface** (local playback); it only honors user control
  (muted by default, explicit unmute).

**Why:** These make Haven feel like iMessage+Photos+Music while keeping every byte on
the same E2E path and the maker out of the trust chain.

**Trade-off:** camera + MusicKit can't run in the Simulator, so implementation is
device-verified via TestFlight. The MusicKit capability/entitlement is **granted on the
App ID** — live Apple Music attach + playback is shipped.

## D19 — Post retention: auto-delete with sender override (shortest wins)

**Decision:** Posts can expire. A viewer sets a default ("Auto-delete old posts":
off / 1 week / 1 month / 3 months / 1 year) and a sender can attach a shorter
override per post ("Disappears after…": 1h / 1d / 1w). The **shorter of the two**
governs; absence of both = keep forever. Enforcement lives in the reducer
(`build_feed(events, now_ms, viewer_retention_secs)`): a post past
`created_at + min(sender, viewer)` is dropped from the feed (and thus from any
device that rebuilds it). `retention_secs` is carried inside the **already-sealed**
`EventKind::Post`, so the limit is integrity-protected like the rest of the post.

**Security posture:** retention is a property of signed content — a recipient can't
forge a *longer* life than the sender allowed (sender override is enforced for
everyone), and a recipient can always choose *shorter* (their own default). No
central component, no maker-held state. This is client-side expiry, not a DRM claim:
an honest client deletes; we don't pretend to defeat a malicious client that screenshots.

**Why:** ephemerality is table stakes for a private network; "shortest wins" gives
both sides control without either being able to weaken the other.

## D20 — Real P2P transport wired into the app (iroh, ticket-based)

**Decision:** Ship the live networking layer in the app, not just the core. `haven-net`
exposes a callback-based `Node` (accept loop → handler) with `ticket()` /
`send_ticket()`; `haven_ffi` wraps it as an async UniFFI `HavenNode` (+ `InboundListener`
foreign callback) driven on a tokio runtime. The Swift "Networking (beta)" screen goes
online, shows a dial ticket (QR + copy), and sends sealed bytes to a pasted peer ticket.
iroh cross-compiles cleanly to `aarch64-apple-ios`; the app links
`SystemConfiguration.framework` (netdev/hickory DNS need `SCDynamicStore*`).

**Security posture:** the transport only ever moves `SealedEnvelope` bytes — the
network never sees plaintext, and the node id is the Ed25519 routable key. No relay,
no server, no maker-held address book. Verified: `haven-net` round-trips a real sealed
post over QUIC; on-device UI test brings a node online and mints a ticket.

**Trade-off:** iroh+tokio grows the XCFramework to ~252 MB (App Store thinning applies
per-arch). Two-device sync (replacing the demo friend with a connected contact) and
relay-assisted reachability beyond the LAN are the next networking milestones.

## D20 — Haven is free (2026-08-22)

**Decision:** Haven is **free on every store** — App Store, Google Play, Microsoft Store, and
the GitHub Release for Linux — with no ads, no tracking, no subscription and no in-app
purchases. Development is funded directly: GitHub Sponsors, Ko-fi, and
[wemiller.com/support](https://wemiller.com/support/).

**Why:** two things lined up. (1) The EU Digital Services Act requires anyone *selling* apps in
the EU to publish a trader listing with personal contact details; an independent developer who
declines that must take paid apps out of the EU — and Haven, of all the apps, is the one that
should be everywhere. A free app with no in-app purchases needs no trader listing. (2) Haven's
architecture never billed the maker per user (D15/D16), so the one-time price was never
*covering* anything; it was the honesty signal ("you're the customer, not the product"). That
signal now comes from the funding model instead: nobody is monetised, and the people who want
Haven to exist pay for its development on purpose.

**Consequences:** price set to free in App Store Connect (`rocket price Haven`), the Play
Console (a one-way change — a free app can never be made paid again) and Partner Center;
France and mainland China stay excluded (`docs/EXPORT-COMPLIANCE.md`); the web, README and store
copy say free; the Microsoft Store submission can now be automated (`msstore publish` supports
free products over Actions — `MSSTORE_PUBLISH`). D12's licensing reasoning is unchanged: the
code stays PolyForm Noncommercial, the official binaries stay the copyright holder's.


## D21 — A web client, as a seedless relay-only device (2026-11-19)

**Decision:** Reverse the 2026-06-22 abandonment and build a full-featured web client. A browser
tab is a **seedless linked device** (D16) running the same Rust engine compiled to WebAssembly,
whose only network path is the circle's own relay front door (mailbox over HTTPS, iroh DERP over
WebSocket). It is enrolled from an existing device and revocable from it. There is no web sign-up,
and the master seed never enters a browser. Details and progress: [`WEB-PARITY.md`](WEB-PARITY.md).

**Why now:** the original objection was that a web client needs a public server every circle
depends on. Circle relays now expose exactly the HTTPS/WSS front door a tab needs, seedless
enrollment exists, and iroh runs relay-only in a browser — so the dependency is the circle's own
relay, which it already has.

**Security posture — the honest trade:** whoever delivers the page's code can change it: the relay
host, the tunnel provider that terminates TLS, or a TLS-inspecting network. No browser mechanism
fully closes that. The design therefore bounds it: a compromised web session acts as one device
until revoked — never the account, never the seed, no authority over other devices, cut off from
new content on revocation. The maker hosts nothing (D15, and the mandate that the maker is never a
bypass vector), so the bundle is served by the circle's relay. Web access is opt-in per circle by
its owner, and labelled as weaker than a native app. The relay still writes no logs.

**Consequences:** `haven_ffi` builds for `wasm32` with its native networking compiled out; the
request-signing transcript moved to `haven_p2p::httpauth` so relay, native clients and browser
share one implementation; a new `core/haven-web` crate holds the browser transport. Before any
release the web device class needs Tamarin coverage and CI guards (the security release bar).

## D22 — A circle decides whether browsers may read it (2026-11-19)

**Decision:** A web device (D21) receives a circle's keys only while that circle allows web
devices. A creator-bound circle follows its admins' newest signed position. A circle with no
provable owner — a legacy circle, a direct message — needs a signed yes from **every** member.
Positions are signed with the account key (`CircleWebPolicy`), so a linked device, and therefore
any browser, cannot state one. Silence is no. Spec and limits: [`WEB-PARITY.md`](WEB-PARITY.md).

**Why two rules:** the creator-bound circles already have a verifiable authority (admin grants,
`TREEKEM-DESIGN.md` §4.3) and people expect its admins to run it. The older circles and every conversation have
none, and inventing one would repeat the first-claim-wins problem that circle upgrades exist to
avoid. Where nobody can speak for a circle, nobody is spoken for.

**Why the class lives in the device name:** every shipped app verifies device credentials and
rosters over a fixed set of bytes. A new signed field would make them reject the roster of anyone
who linked a browser; an unsigned trailer could be stripped by the same relay that serves the
page (the model's `-DSTRIPPABLE` variant shows the result). The device name is already inside the
signed bytes, so a mark there is tamper-proof and an old app simply displays it.

**Consequences and limits:** the engine filters web devices out of key commits, the key trees,
the dial set and media wraps per circle, re-keys on a change of answer, and refuses a key offered
by a web device in a circle that has not agreed. An app that predates this ignores it; an
up-to-date browser refuses what such an app offers. The mark is applied at approval — always when
the browser linked by showing a code, by the browser itself otherwise. Circle names and member
lists still reach a browser through the account's own device sync.


### D22 withdrawn — a linked browser is a device like any other (2026-11-21)

**Decision:** Per-circle consent to web devices is removed. Linking a browser, and approving it
on a device that holds the account, is the only approval. A browser then reads every circle and
conversation its account is in, like any linked device. (An intermediate step the same day, My
Circle decided by its own account, is superseded by this.)

**Why:** tried on a real account, the rule left a linked browser empty. Every contact and every
conversation partner had to update and opt in before anything of theirs appeared, and under the
rule as first written even a person's own posts needed every contact's yes. The risk the rule
addressed is one each person already controls: whether to link a browser at all, and when to
remove it. Nobody is asked to consent to a contact's choice of phone either.

**What is kept:** a browser never holds the account key and cannot sign for the account; it is
marked as a browser in the account-signed device name, on the approval screen and in the device
list; removing it cuts it off from everything new and tells it so; the page says it is weaker
than the app before it is linked.

**Cost, said plainly:** whoever delivers the page's code (the site, a relay host, a tunnel, a
TLS-inspecting network) could change it, and a changed page reads everything that account's
devices read, in every circle, not only circles that had agreed, until the browser is removed.
Other members of a circle are no longer asked and are not told that a member has linked one.
The signed positions (`CircleWebPolicy`) are still stored and exchanged so the wire is unchanged
and an older app goes on applying the old rule to what it seals; this build ignores them. The
Tamarin model `docs/formal/haven_web_consent.spthy` describes the withdrawn rule and no longer
describes what ships.

## D25 — The devices of one account hand each other the keys they hold (2026-11-21)

**Decision:** A device asks the other devices of its own account for the content keys they hold
(frame 39), and they answer with those keys sealed to it and signed by the answering device
(frame 40). The primary also sends them, unasked, to a device it has just approved. Core:
`haven-ffi/src/key_handoff.rs`.

**Why:** every author seals their posts to the devices they know of. A device linked today is
known to nobody but its own account, so it showed its own account's posts and nothing else until
each contact's app happened to come online, learn the new roster and re-seal for it: hours or
days, and never from a contact whose app is not opened. The devices already on the account hold
the keys the whole time. Found with a browser, true of every new device.

**What makes it safe:** the blob is sealed to the receiving device's own bundle; it is signed by
the sending device and accepted only when that device is an authorized device of the SAME
account in the account-signed roster the receiver holds; and a device only exports to a target
that the same roster authorizes. A contact, a stranger, or a removed device can neither give nor
get one. It changes nothing about who may read a circle: a device the account approved receives
what the account's other devices can already read.

**Limits, said plainly:** it reaches no further back than the keys still held (old keys are
deleted on a schedule, four epochs per author); older history still arrives when its author
re-seals it, or through the Apple apps' own history hand-off, which the desktop engine and the
browser do not implement yet. Both devices have to be running for the exchange. A device that
has been compromised but not yet removed can obtain current keys this way, as it could already
read everything sealed to it.

## D23 — A browser is rung with a content-free doorbell, filed by its own device key (2026-11-20)

**Decision.** A linked browser can be notified while its tab is closed (Web Push). The push worker
sends it an empty request — no payload — and the browser's service worker shows a line that says
only that something is waiting. The browser registers its push endpoint under its account with its
DEVICE key and the credential the account signed for it; the worker verifies the account's
signature on the credential, the web mark in it, and that it names the key that signed.

**Why this shape.**
- *No payload.* Anything put in a push is handed to a third party's push service. With nothing in
  it there is nothing to encrypt, nothing to get wrong, and the service learns only timing — the
  same as the Android wake. The cost is that the notification cannot say who or what, or tell a
  call from a post.
- *The device key, not the account key.* A browser never holds the account key (D21). The two
  alternatives were to have a seed-holding device register on the browser's behalf (works only
  when that device is online, and needs new code in all three apps) or to let the worker take any
  key's word for its account (anyone could file their own endpoint under your account and learn
  when you are active — falsified in the model as `-DNO_CREDENTIAL`). The credential already
  exists, is account-signed, and names both the device key and the class.
- *Only where the person chose to stay linked.* A browser linked "just for this visit" must not
  keep a subscription after the tab closes.
- *A service worker with no `fetch` handler.* Web Push requires a service worker; ours does
  nothing but show the notification, so D21's "the page always runs what the relay serves now"
  still holds.

**Revocation.** The worker holds no device list, so revoking a browser does not by itself
remove its registration. The account says so: a device holding the account key sends the worker
`webpush-revoke-v1:<device>`, signed with the account key (queued until the worker answers). The
worker drops the endpoint and bars that device id, so the credential the browser kept files
nothing again. **What it does not give:** until an account device has been online once after the
revocation, the revoked browser can still be rung. It learns that something happened and nothing
else. A registration also lapses after 30 days unless that browser renews it.

**Proof and tests.** `docs/formal/haven_web_push.spthy` (R1–R4, the window as a trace, and the
looser rule falsified); a real push through Chrome and its push service (`web-client/smoke/push.mjs`); `push/worker.test.mjs`; a registration vector shared between the Rust core
and the worker (`push/webpush-vector.json`).

## D24 — The web client may also be served by a web site, the maker's included (2026-11-20)

**Decision:** The same web client (D21) can be served by an ordinary static web site, and the
project's own site may serve the build of the latest stable Release at `/app/`. This **amends
D21**, which said the maker hosts nothing and the bundle is served only by the circle's relay.
It was the owner's call, made knowing the cost below. The relay-served page stays, and stays the
one to prefer.

**Why:** a person on a borrowed or locked-down computer often cannot find or type their relay's
address (a tunnel's hostname is long and can change). One fixed address, a code on the screen
and a phone to scan it is the difference between using it and not.

**How it works without a new server:** such a page knows no relay. It comes up on a rendezvous
relay (the public ones every app already falls back to, or ones the site names), shows a code
naming it, and the phone answers through it exactly as it answers any code. Once linked, the
account tells the browser its relays (frame 37) and the phone is no longer needed. The relay's
mailbox answers pages from other origins; that grants nothing, because every request is
authorized by a member's signature and there is no cookie or session to lend.

**The cost, said plainly:** whoever serves the page can change its code. For a relay-served page
that is the circle's own host. For the project's site it is **the maker**, for every person who
links through it: a compromise of the site, or pressure on its owner, becomes a way to ship a
page that leaks what those browsers can read. That is the bypass the security mandate exists to
rule out, and this decision accepts a bounded piece of it. What bounds it is unchanged from D21
and D22: a browser is one seedless device, never the account; it reads only circles that allowed
browsers (off by default, and the members' decision, not the browser's); it is revoked from any
other device and loses new content when it is. The apps are not affected at all.

**What is done about it:**
- The page says on the link screen that it comes from a web site, names the site, and says the
  person is trusting it.
- The site serves a tagged Release's archive, not a build of its own. That Release is the newest of the full ones and the web-client-only ones (`web-vX.Y.Z-N`, `web-release.yml`), so a browser-only fix does not wait for new installers. `Scripts/verify-web-site.mjs`
  lets anyone compare what the site serves with that Release, byte for byte. It cannot detect a
  page served differently to one chosen visitor, and says so.
- Anyone can host the archive themselves, which keeps the maker out of it for their circle.

**Amended 2026-11-27: the project serves it at `wemiller.com/apps/haven/app/`, an origin shared
with the rest of the maker's site.** Until then it had an origin of its own (`haven.wemiller.com`),
because a browser keeps a site's stored data per origin: any other page or script served from the
same origin can reach what the client stores there, and act as that linked browser. The owner
chose the shared address after being told that, on the grounds that everything on the domain,
Cloudflare in front of it included, is trusted. What that adds to the cost above, for **every**
person who links through the project's page: a flaw or compromise in anything else on
wemiller.com (its own scripts, other tools and mirrored app pages hosted there, or the CDN that
fronts it) can reach their linked browser's posts and messages. A browser still never holds the
account key and is still revoked from any other device. A relay-served page, or the archive on an
origin of one's own, avoids all of it.

What limits it there: the portfolio's offline service worker leaves the client's folder alone, and
its page rewriting steps skip it, so the files served are the release's byte for byte
(`Scripts/verify-web-site.mjs`). Each build's code sits in a folder named after its bytes, since
that site caches scripts for a year. The old address only forwards.

**Proof and tests:** `web-client/smoke/site.mjs` (hermetic in CI; `SMOKE_RENDEZVOUS=public` over
the public rendezvous relays); `a_page_from_another_origin_may_ask_but_still_needs_a_members_signature`
on the relay. The linking protocol is unchanged, so `docs/formal/haven_pair.spthy` still covers
it: the relay named in a code is a locator, not a party to the proof.

## D26 — A linked browser takes its backlog from another device, not from the mailbox (2026-11-22)

**What happened.** A browser linked to a real account made 10,681 requests and pulled 634 MB
before showing anything but its owner's own posts, oldest and newest mixed. All of it was the relay
mailbox: sealed envelopes of 13 to 44 KB, named by their hash, most fetched twice (once before the
key hand-off of D25 and once after, because gaining keys forgot every "seen" mark of the circle).

**Why the mailbox cannot be read newest first.** A mailbox key is the hash of the sealed envelope.
The relay keeps no post time and no arrival order: the only time it has is a file's modification
time, which the daily liveness TOUCH moves. That is deliberate (a relay holds as little about a
circle as it can), and it means a listing is in hash order. And order alone would not be enough:
friends' older posts are sealed under epoch keys a new device never held (D25 hands over the
last four epochs per author, no more).

**Decision.** The engine implements the target half of the Apple apps' history hand-off
(`engine::historyhandoff`, wire-compatible with `HistoryHandoffWire.swift`): the browser puts a
request on the account lane, a device holding the history uploads pages newest first, one circle
at a time in turn, re-sealed under the current key and carrying the roster and key commit, and the
browser reads `FIRST_PAGES` of them and then `MORE_PAGES` more each time the reader reaches the end
of the feed. What is in a mailbox the first time the browser lists it (within ten minutes of the
ask) is marked seen unfetched; what arrives later is read as before. The engine also implements
the source half for a device that holds the account key, so a desktop can answer.

**What this costs.** Until a device of the account answers, a new browser shows only what is
posted from then on. A phone answers when Haven is next open on it. The feed says so, offers
"Load from relays instead" (the old behaviour, complete but unordered), and falls back to that
after fifteen minutes. An account whose only other device is an Android phone always took that
path until 2026-11-25 (Android served no hand-off).

**Added 2026-11-25: Android is a source** (`HistoryHandoff.kt`, wire in `HistoryHandoffWire.kt`).
It answers the same request as Apple, and only while it holds the account key: pages newest first
with each page's media named, media put on the relay when a phone asks (`history-need`), kept
stories as a last media page, direct own-device media for the device it is serving, a banner with
"Cancel transfer", and the screen kept on while sending. Like the desktop it serves only a device
the account's signed roster lists, after taking in the roster the request carries. It runs on the
mailbox poll, on frame 36 and in the 15-minute background sync; Android may stop a backgrounded
app, and the run resumes where it stopped. Android is not a TARGET: an Android phone newly linked
to an account still does not ask for the hand-off.

**Known gaps.** A post that reaches a mailbox between a source exporting that circle's first page
and the browser first listing that circle is skipped by both; the authors' periodic re-send is
the backstop, and "Load history from your relays" reads it on demand. Pages a browser never reads
stay on the account lane until the source drops the run (three days).

**Decided the same day: the relay lists newest first (`GET /n/<prefix>`).** The owner's call:
a relay should be able to give a new browser what is recent without another device awake. `/n/`
is a LIST in the order entries reached that relay, newest first. It is authorized exactly as a
LIST, shows exactly the keys a LIST shows and carries the same digest. The order is each file's
creation time, which the filesystem already keeps (read with `statx` on Linux and Android, where
the standard library does not): the relay records nothing new and writes no log. What changes is
that a circle member, who could already list every entry, can now also tell which arrived most
recently; the relay itself always could. A host whose filesystem keeps no creation time answers
501 and is listed the old way.

A browser asks every relay for `/n/` first. Where it gets one, the newest `RELAY_STRETCH` (150)
backlog entries of each mailbox are read at linking, and the next 150 each time the reader
reaches the end of the feed; the rest stays on the relay. A relay upgraded after the browser was
linked gets the same treatment once. Arrival order is not post order: an envelope uploaded again
(a re-seal after a key change, an imported archive) counts as new. And it does not change what
the browser can OPEN: friends' older posts still need keys from another device (D25) or the
hand-off pages above.

## D27 — A linked browser opens older media with per-item keys from the account (2026-11-24)

**What happened.** A browser linked to a real account showed old posts without their photos. A
blob is never re-sealed. The browser is on no old recipient list, and the circle keys that open old
blobs are pruned to the last four per sender on every device (about a month in a quiet circle). No
key the browser could be handed (D25) opens anything older.

**Decision.** A device that holds the account key sends the browser the content key of each older
blob its posts name. The key is wrapped to the account inside the blob's own recipient list, which
sits at the end of the blob, so the sender reads the last 64 KB of each blob from the relay (an
`HTTP Range` suffix; a relay without it sends the whole blob), not the file. The keys go in batches
of 40, newest blob first, on the account lane. The browser takes in every batch as it arrives and
then loads media from the relay as the reader scrolls, like any other device. Nothing is uploaded
again. This is a one-time job: a blob posted after the link is sealed to the browser's own device
key.

**What a grant is.** `"HVMK1" ‖ target device id ‖ n × (blob id ‖ content key)`, signed by the
account and sealed to that one device (`seal_item_key_grant`). The blob id is a hash of the blob's
last 256 bytes, which lie inside its sender's signature, so the sender (holding a tail) and the
browser (holding the whole blob) name it alike. The browser accepts a grant only under its pinned
account key and only when it names that browser. Only devices on the account's signed roster are
sealed to. Proofs: `docs/formal/haven_item_keys.spthy` (the relay learns no key; nobody but the
account can plant one; a grant opens nothing it does not name).

**Why not simply give the browser the account key.** Removing a browser would stop meaning
anything: it could read everything posted afterwards. With per-item keys a removed browser keeps
what it was given, which is the history it could already read, and gets nothing new.

**Why not put the keys in the history pages.** A page's container is not encrypted (only the
envelopes inside it are), so the relay would read them. And a separate job reaches browsers that
were linked before this existed, without a second history transfer; an app that predates it ignores
the request.

**What it costs and does not do.** The account's phone or computer has to run once with Haven
open. It sends about 64 bytes per blob, and downloads about 64 KB per blob through a relay that
honors ranges (whole blobs through one that does not). A blob on no reachable relay gets no key and
is counted as missing.

**Added 2026-11-25: Android sends too** (`MediaKeysSender.kt`, `ItemKeyLookup.kt`), so an account
whose only other device is an Android phone has a sender. It reads the relay's copy, never its
own (Android re-seals what it keeps, which names a different blob), asks for the end of each blob
and reads the whole one only when the key is not in it. A relay Haven is leaving alone for a while
after a refusal counts as not having answered. One limit of its own: a chunked blob too large for the phone's memory is never put
together whole, so if its end does not hold the key it is counted as missing.

**Changed 2026-11-26: one silent relay no longer holds the others back** (all three senders). As
first built, a batch with a blob some destination did not answer for was held back whole and tried
again, so a relay that stayed away could stop the keys for everything older. Retrying also counted
as progress on iPhone, which kept the screen on. And the desktop, iPhone and Mac counted a blob as
having no key, for good, when the relay that might hold it had no web address in use and could not
be reached directly. Now:

- A blob counts as having no key only when every relay that serves its circle has answered.
- One that cannot be settled is set aside; the rest of its batch goes. Set-aside blobs are asked
  about again after every other blob has had its turn.
- A blob still unanswered three days after it was first set aside is counted as missing, so the
  job ends. If its only copy is on a relay that later returns, that browser does not get its key;
  linking the browser again asks afresh.
- Only a batch that settles something counts as progress (screen, banner, running loop).
- A batch still looking after 45 seconds sends what it has.
- A job whose request is still open is no longer dropped, and started over, after three days.

## D28 — Haven stays free; an optional Haven Plus funds development (2026-12-11)

**Decision:** Messaging, calls, circles and receiving everything stay free on every platform. An
optional **Haven Plus** (monthly, yearly or lifetime, per store) unlocks the full emoji set, longer
videos and voice messages, and more themes. This amends D20 ("no in-app purchases"): the app is still
free and ad-free, but it now offers an in-app purchase. Spec and prices: `docs/PAID-TIER.md`,
`docs/paid-tier.json`.

**Why:** the maker maintains more than 24 apps alone and none of them covers their costs; a paid tier
that never touches receiving, circles or calls funds OS and device fixes without making anyone a
customer of a server. Entitlement is per store and on the device (StoreKit 2 on Apple, or an offline
signed license key on Android direct builds and desktop; Google Play Billing was dropped 2026-12-12); the relay and the Rust core never see it
(`Scripts/check-paid-tier.mjs` fails CI if they do).

**Consequences:** D20's EU reasoning no longer holds for builds with Plus: the trader declaration
applies (see `docs/EXPORT-COMPLIANCE.md`). Existing users are grandfathered where the platform can prove
it (Apple, from the original-install record); Android and desktop use a local marker, so a reinstall
falls back to the free tier (an open owner decision).

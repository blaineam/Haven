# Media pipeline (compression + privacy)

How a picked photo/video becomes the bytes a circle receives, per platform. The goals are the same
everywhere: **strip identifying metadata (GPS above all) always**, and **shrink media when
"optimize" is on** so a peer can't inflate everyone's storage or the transfer with a 4K original.

Media is content-addressed (`img_`/`vid_`/`aud_` + sha-256 of the **plaintext** bytes) and sealed at
rest. The ref is minted from the *final* encoded bytes we store and send, so all compression/strip
happens **before** the ref exists.

## What "optimize" means

`optimize` (a.k.a. auto-optimize) is **on by default**, resolved per circle (a circle override falls
back to the app-wide default). It controls **compression only** — metadata stripping is unconditional.

| Setting | Apple | Android | Desktop |
| --- | --- | --- | --- |
| App-wide default | `SettingsStore.autoOptimize` | `ProfileStore.autoOptimize` | (always on for images/videos) |
| Per-circle override | `CircleSettingsStore.autoOptimize(circle)` | `CircleSettings.optimize(circle)` | — |

Desktop has no user-facing optimize toggle today: images are always canvas-re-encoded and videos are
always transcoded (both strip metadata as a side effect).

## The targets, and where they live

Each platform keeps **one** constants block, so the three can be diffed at a glance:

| Platform | File |
| --- | --- |
| Apple | `apple/HavenApp/MediaOptimizationTarget.swift` + `apple/HavenApp/VideoEncoder.swift` |
| Android | `android/app/src/main/java/com/blaineam/haven/core/MediaTargets.kt` |
| Desktop | `MEDIA_TARGETS` in `desktop/ui/app.js` |

| Target | Value | Apple | Android | Desktop |
| --- | --- | --- | --- | --- |
| Video long edge | 1920 | ✅ | ✅ | ✅ |
| Video quality | **a steady look, within a size** (see below) | ✅ constant quality 0.47 (quantizer 34) | ✅ Android 12+, where the encoder takes a quantizer limit (34); else 2.5 Mbps | ❌ 2.5 Mbps |
| The same, high quality (Haven Plus, chosen per post) | 60 frames a second where the camera had them, finer picture; at most 7 Mbps overall, **15 min = 388 MB** (owner's figure 400) | ✅ 0.55 (quantizer 31) | ✅ up to a minute; after that its 60 MB limit leaves it as standard | ⚠️ 5.2 Mbps, 30 fps: it records in real time |
| Video size, overall, standard | at most 5.2 Mbps up to 5 min (**5 min = 195 MB**, owner's limit 200), then what keeps it at 195 MB, never under 2.65 Mbps (15 min = 298 MB, owner's limit 300) | ✅ | ✅ but at 57 MB, not 195: a finished video is held in memory there | ✅ |
| Video frame rate | the source's, at most 30 | ✅ | ✅ (`FrameGate`) | ✅ the canvas is captured at 30 |
| Dynamic range | **SDR, Rec. 709** (HDR sources are tone-mapped) | ✅ composition + tags | ✅ decoder request, Android 12+ | ✅ canvas is SDR |
| Size guarantee | measured after encoding; over the size for its length is encoded again, lower | ✅ clips over 16 s find out what they need on three 2-second samples first (`VideoEncoderTargets.sampleStarts`), so the whole clip is normally encoded once | ✅ up to two retries, the last at 720p (`transcodeVideoToTarget`) | ❌ aims only |
| Video codec | H.264 | ✅ | ✅ | ❌ VP8/9 (WebM) |
| Faststart (`moov` first) | required | ✅ | ✅ (muxer already does it) | ❌ n/a to WebM |
| Rotation | upright on arrival | ✅ baked into pixels | ✅ MP4 display matrix | decoder-handled |
| Audio-in-video | AAC 128 kbps | ✅ | ⚠️ copied through | ✅ |
| Stills | 1600px, JPEG q0.62 | ✅ | ✅ | ✅ |
| Standalone audio | AAC 96 kbps, channels preserved (≤2) | ✅ | n/a (no import path) | ✅ |
| Length cap | 15 min, refused at import | ✅ | ✅ | ✅ |

**Why an explicit bitrate at all.** Both the old Apple and old Android paths capped *dimensions* and
let the encoder choose its own rate — ~8 Mbps at 1080p. Apple got that from
`AVAssetExportSession` presets; Android computed "≈4 bits/pixel clamped to 2–8 Mbps", which at
1920×1080 is 8.3 Mbps and therefore pinned to its own 8 Mbps ceiling on every clip — adaptive in
appearance only. That is why a real device was holding 53 items / 1.3 GB with single videos at
320 MB. Dimensions alone do not target a size; a bitrate does.

**Why the rate depends on the length (Dec 30, 2026).** One rate for every clip, 2.4 Mbps, was chosen so 15 minutes stay
under 300 MB. It gave ten seconds of a thousand little lights as few bits as fifteen minutes of someone talking, and until
the cap at 30 frames a 120 fps clip had a quarter of that for each frame: blocks everywhere. Now:

- **Apple** encodes at a constant quality (`VideoEncoderTargets.quality`), so a calm clip stays small (ordinary
  scenes: 1.3 to 2.4 Mbps) and a busy one gets what it needs (a night walk through thousands of lights: 5). `kVTCompressionPropertyKey_Quality` works through `AVAssetWriter` on
  its own; next to `DataRateLimits` it is silently ignored, so an encode uses one or the other.
- A clip that would come out over the size for its length is encoded at a rate that fits (`Aim.within`), and in a smaller
  picture (1600, then 1280) when it needs about twice as much or more: too few bits for the pixels is what makes blocks.
- `DataRateLimits` is 1.5 × the rate in any second. The earlier 10% in three seconds left no room for a burst, and the
  encoder ended a fifth under what it was asked for.
- 5.2 Mbps overall stays below what an ordinary connection carries, so a video can play while it loads.

60 fps takes 30 to 65% more for the same picture, which is why only the high look has it.

Tried and left out: HEVC (30 to 50% smaller, but friends on Linux, some Windows computers and some browsers could not
play it), two-pass, look-ahead and longer key frame intervals (no gain).

Measured after the earlier rewrite, at 2.4 Mbps — Apple, real library videos: 305.7 MB → 37.7, 191.5 → 47.0, 179.9 → 22.4.
Android, `VideoTranscodeTargetTest` on a 1080p fixture: **5.80 MB / 12,170 kbps → 2.30 MB /
4,822 kbps (40%)**, H.264, duration and rotation intact.

### Known divergences (decisions, not oversights)

- **Android does not bake rotation into pixels.** Apple bakes it because its writer emits a
  transform tag some Android decode paths ignore, so a portrait iPhone clip arrived sideways. The
  reverse is not a problem: `MediaMuxer.setOrientationHint` writes the standard MP4 `tkhd` display
  matrix, honoured by AVFoundation, ExoPlayer and Chrome. Baking it would mean replacing the
  decoder→encoder-surface path with an EGL/SurfaceTexture pass (~250 lines) to fix a bug Android
  does not have. If it is ever needed, `Mp4Composer.rotation()` from the mp4compose dependency the
  app already ships for story filters is the cheap route.
- **Android copies the audio track through instead of re-encoding to 128 kbps.** The source is
  virtually always already AAC from the camera; re-encoding costs a second decode/encode pair and a
  class of interleaving bug for a few hundred KB.
- **Desktop cannot emit H.264/MP4.** `MediaRecorder` produces VP8/VP9 + Opus in WebM and there is no
  encoder on the Rust side. Desktop matches every dimension, bitrate and cap exactly, and diverges
  on container/codec only. Closing it means a real encoder in `src-tauri` and moving transcode out
  of the WebView — a project, not a patch.
- **Android has no audio-file import path**, so `STANDALONE_AUDIO_BITRATE` has no call site yet;
  every `aud_` ref comes from the in-app recorder, which writes mono AAC at 64 kbps (already below
  the 96 kbps ceiling, so it is deliberately *not* raised to "meet" the target).

### Never inflate

The rate is a target, not a ceiling on the source. A clip already leaner than that — a
screen recording, something re-shared, anything a sender already compressed — would otherwise be
re-encoded *up* to the target, paying bytes **and** a generation of quality. Android compares the
transcoded output against the source and falls through to the lossless strip-remux when the
"optimized" bytes are not actually smaller (`readVideoBytes`). Caught by measurement, not review: a
720p fixture went in at 0.48 MB and came out at 0.59 MB before the guard existed.

## Parameters in effect

### Images

| | optimize ON | optimize OFF |
| --- | --- | --- |
| **Apple** (`MediaStore.addImage`) | long edge ≤ 1600px, JPEG q0.62 | original size, JPEG q0.95 |
| **Android** (`loadAndDownscale`) | long edge ≤ 1600px, JPEG q62 | long edge ≤ 4096px, JPEG q95 |
| **Desktop** (`imageToJpegBase64`) | long edge ≤ 1600px, JPEG q0.62 | (same — no "off") |

All three re-encode from a decoded bitmap, which bakes in EXIF orientation and **drops all EXIF
(orientation, GPS, device)**. So images never leak location, on any platform, in any mode.

**Apple's Photos-picker path is off-main and incremental** (`MediaPicker` → `MediaStore.prepareImage`
→ `MediaStore.adopt`). The picker asks the item provider for a *file* (a rendered HEIC/JPEG over the
DNG when a ProRAW asset offers both) and ImageIO decodes it straight to the target size
(`kCGImageSourceThumbnailMaxPixelSize`, orientation baked by `…ThumbnailWithTransform`) on a serial
decode queue — a 48 MP frame never exists in memory as full pixels and the main thread only pays the
atomic write. The JPEG, its content address, the ≤32 KB thumb and the ≤8 KB AVIF preview are all
produced there; `adopt` lands them. The composer draws one placeholder tile per picked item the moment
Add is tapped and retires them in selection order as each lands; Post is disabled until the count is
zero. `addImage(_ image:)` remains the on-main path for callers that already hold a decoded picture
(camera, paste, drag-and-drop, Instagram import, re-optimize) and hits the same size/quality targets.

Avatars: 192px JPEG q0.70 (rides the signed profile card) — Apple `Profile.avatarBase64`, Android
`cropToAvatarB64`, desktop and web `avatarDataUrl`. It is the square chosen on the crop screen (`AvatarCrop`, the same rules on each).

### Video

| | optimize ON | optimize OFF |
| --- | --- | --- |
| **Apple** (`MediaStore.addVideo` → `VideoEncoder.encode`) | ≤1080p30 SDR H.264, constant quality within the size for its length, + AAC 128k, faststart, rotation baked | passthrough remux (same codec/quality), faststart |
| **Android** (`readVideoBytes` → `transcodeVideo`) | ≤1080p30 SDR H.264 at the rate for its length + copied audio, faststart, rotation as display matrix | passthrough remux (same codec/quality) |
| **Desktop** (`handleFiles` → `optimizeVideoStrippingMetadata`) | ≤1080p at the rate for its length via canvas+MediaRecorder (VP8/9 WebM) | (same — no "off") |

Apple prepares one video at a time (`PreparationTurn`): several at once share one hardware encoder and finish no sooner,
and each kept a decoder and its frames in memory.

Apple's ladder falls back preset-export → passthrough remux if the bitrate encode fails, so a clip
it cannot handle is still shareable rather than lost. Android's falls back to the strip-remux, which
is also where the never-inflate guard sends already-lean clips.

Metadata handling (GPS) is **always** applied, in every mode:

- **Apple** — every `AVAssetExportSession` calls `stripIdentifyingMetadata()`
  (`metadata = []` **and** `metadataItemFilter = .forSharing()`; the filter is the one that actually
  removes the QuickTime `loci` UserData box — `metadata = []` alone does not). The optimize path bakes
  camera rotation into pixels (Android ignores the rotation track tag). The OFF path is a
  `AVAssetExportPresetPassthrough` remux that still strips + faststarts.
- **Android** — `transcodeVideo` writes a **new** `MediaMuxer` container, which emits no `loci`/`udta`
  userdata unless `setLocation` is called (it never is), so GPS is gone. The OFF/fallback path
  (`stripVideoMetadata`) is an extractor→muxer passthrough remux with the same guarantee — no
  re-encode, samples copied verbatim. Rotation is preserved as a muxer **orientation hint** (display
  geometry, not identity), so nothing is baked and no OpenGL pass is needed. On any transcode
  failure/stall, it falls back to the strip remux; the raw bytes are the last resort only when BOTH
  fail (an unprocessable asset).
- **Desktop** — `optimizeVideoStrippingMetadata` re-encodes through a canvas + `MediaRecorder`, which
  produces an entirely new container so no source metadata survives. If `MediaRecorder` is
  unavailable in the webview, the attachment is **rejected with a user warning** — it never silently
  ships the located original. (Prior behavior: `fileToBase64` sent the raw file bytes with GPS intact —
  the desktop leak this closes.)

  **Drag-and-drop used to bypass all of that.** The drop handler called a Rust `add_media_path` that
  sealed the file straight from disk — no decode, no downscale, no strip — so a dragged photo or clip
  shipped its capture GPS at full resolution while the file picker beside it was clean. Drops now go
  through `read_media_file_b64` (extension allowlist + size cap enforced in Rust) into the same
  `sanitizeMediaFile` chokepoint every other import uses. Every desktop import path is now processed;
  there is no unprocessed route left.

#### Android transcode specifics (`transcodeVideo`)

- Pipeline: `MediaExtractor` → hardware `MediaCodec` decoder → **encoder's input Surface** → AVC
  encoder → `MediaMuxer`. Feeding the decoder straight into the encoder's input surface scales frames
  to the encoder's configured (downscaled) size via the BufferQueue — no GL. Audio track copied through
  verbatim.
- Target size: fit within 1920×1080 (long×short edge), preserve aspect, never upscale, even dims.
- Target bitrate: an **explicit** `MediaTargets.videoBitrate(seconds)`, never above the source's
  declared bitrate, and never producing output larger than the source (see "Never inflate" above).
- Faststart: `Mp4Faststart.relocate` moves `moov` ahead of `mdat` and fixes the `stco`/`co64` chunk
  offsets. Measured on API 35, `MediaMuxer` already emits `ftyp moov free mdat`, so this is a no-op
  on the ordinary path; it is kept because that reservation is best-effort and OEM muxers are not
  obliged to make it. It returns null (keep the muxer's bytes) for anything already correct or not
  fully understood — a slightly worse stream beats a corrupted one.
- Off-heap by construction (frames live in native codec buffers/surface), so it does not reintroduce
  the large-media OOM the sealed store avoids. A 20s no-progress stall guard converts a wedged codec
  into a fallback rather than a hang.
- 60 MB attachment cap is applied **after** transcode (a shrunk clip is checked at its final size).

Stories/trim/mute/filter video exports on Apple all go through `AVAssetExportSession` and call
`stripIdentifyingMetadata()` too, so derived clips carry no location either.

## Size caps

- **Length: 15 minutes, all three platforms, refused at import** before any ref is minted. A product
  limit, not a technical one: without it a person can hand their circle a feature film and every
  member's device pays to store and move it. Apple's `addVideo` returns `""` and every call site
  skips it; Android's `readVideoBytes` returns null, which every call site already treats as "skip";
  desktop refuses in `sanitizeMediaFile` with a toast. A refusal must never become a ref with no
  bytes behind it.
- Android picked video: 60 MB, applied after transcode/remux (`readVideoBytes`).
- Cross-device transfer: anything over 8 MB moves as 8 MB chunks (`HVCHUNK1` manifest); see the chunked-media
  notes.

## "Recover details" (Apple)

The other way round from re-optimizing: a post whose photo or video lost too much gets a better copy, made from the original.
`RecoverMatch.swift` has the rules (which library item is the original, and is the new copy better), `RecoverFlow.swift` the order of the
steps and what survives quitting, `RecoverDetails.swift` does the work, `RecoverPhotos.swift` reads frames and Photos.

- **Source**: Haven's own larger file first (`orig:` companion, `ReplacedMedia`, large videos no post names), then the photo library: the item
  noted when it was picked (`haven.media.photoSources`, on this device only), else length and shape, then the pictures.
- **Match**: seven moments as 48 by 48 grey pictures, compared whatever their brightness. Sure enough: swapped. Nearly: both are shown
  and the person decides. A colour difference (a filter) always asks. A trimmed clip is searched for inside longer videos.
- **Search**: `RecoverSearch.swift`. One search and one bar per post, over after 10 seconds of comparing (waiting for iCloud doesn't count): the same length
  first, those whose still in Photos looks like the post in front, then longer videos, the most alike and closest in date first. A longer one is only sampled
  (four to five pictures per posted length, wherever the decoder stops cheaply), placed against the post, and then compared exactly there. Nothing is copied
  or downloaded to look at it, except two at most that already look like the original. Without a match the search is noted with a signature of the library
  items it had to choose from (`ledger.searched`): "everything I shared" leaves the post out until those change; from the post's own menu it always looks again.
- **Worth it**: detail kept in 8 by 8 squares, old and new copy against the original. Nothing is sent unless a fifth of the loss is won back.
- **Where it is compared**: five to ten moments spread over the video, and up to four more in the seconds that got the most bits (they move the most).
  The mean counts, and so does the worst third. When a new copy isn't used, stills of the moment at which the posted one is at its worst are kept
  until Haven closes, for the Compare sheet; the copy itself is deleted, and made again for "Use the new one anyway" (`ledger.insisted`).
- **Progress**: `RecoverPace` takes the encoder's own reports (`MediaProcessing.follow`). Nothing for 30 seconds is said on the row; the encoder gives up
  after 45 without a frame and is tried again. `RecoverTally` counts what is done and weighs it.
- **Settings**: `MediaStore.prepareVideo` / `prepareImage`, the same as a new attachment. This feature has none of its own.
- **Swap**: `FeedStore.applyReoptimized`, the silent edit held until the new file is on a relay. The old file stays until then.
- **Size**: `RecoverMatch.isWithinLimit`, the ceiling of a new post plus 15 %, measured on the finished file and again before a copy made earlier
  goes into the post. Nothing above it goes out, whatever the encoder reports. `RecoverDetails.checkSizes` looks at copies this feature
  made before (`ledger.replaced`), makes a right-sized one from the large one, and swaps it the same way: the large file leaves the upload queue
  with the edit and is deleted once no friend waits for it. No other post is ever touched by itself.

## Shipped: "Re-optimize media I already shared" (Apple, Android)

Settings ▸ Storage. Everything above only ever applied to the *next* thing you post; this is the
lever for what is already out there. Apple `MediaReoptimize.swift` + `MediaOptimizationTarget.swift`;
Android `MediaReoptimizer.kt` + `MediaOptimizationTarget.kt`. Read Apple's header comment first — it
is the spec, including why the two obvious alternatives are wrong.

The constraint is the same one the deferred section below runs into: **a ref is `sha256(plaintext)`**,
so re-encoding produces a NEW address and there is no way to shrink a blob in place. The three
options were an alias table (rejected: whoever controls the table controls what a signed post shows),
keeping both copies (rejected: nothing can ever be swept, so the saving is imaginary), and **editing
the post** to name the new ref — which is what shipped. An Edit already carries a full media array,
keeps the item's id, author, thread position and original timestamp, and is author-signed.

Consequences that are load-bearing rather than incidental:

- **Only your own posts and comments are eligible.** An Edit is signed by the author; the reducer
  (`haven-p2p/src/social.rs`) drops one whose signer isn't the item's author. So this shrinks what
  you put *into* your circles. Media others sent you is the deferred feature below.
- **The old blob is not deleted here.** A member who is offline still holds the pre-edit post naming
  the old ref; deleting the bytes hands them a permanently broken post. The old copy retires through
  the weekly orphan sweep, which already skips anything a live event references.
- **Nothing notifies or reorders.** Apple broadcasts with a `silent` flag so no push banner is
  sealed. Android's author path sends no push at all, and the recipient's `notifyInbound` is gated on
  a <10-minute-old newest inbound item that hasn't already been notified under its (unchanged) event
  id — so a re-shared old post cannot raise a banner there either.
- **Never keep a re-encode that isn't smaller.** `requiredShrinkFactor` / `keepsNewEncode` (0.90)
  compares the real output against the real source. The bitrate target is not a ceiling on the
  source, so an already-lean clip inflates; the original is kept and the ref added to a persisted,
  bounded skip set so it is never offered again.
- **Bounded by construction.** No timer, no launch hook, no background scheduling — a button is the
  only caller. 25 items per tap, cancellable between items, one encode in flight, and a disk-headroom
  refusal before each item.
- **Convergence is the safety property.** The probe's ceilings carry headroom over the encoder's
  nominal rates so the encoder's *own* output re-probes as at-target; otherwise the scan re-offers
  what the last run produced, forever. Measured on device (`MediaReoptimizeInstrumentedTest`):
  12170 kbps in → 4822 kbps out against a 6016 kbps trigger; a 3000px q95 still, 5.4 MB → 259 KB.

Android-only divergences:

- **Probing costs a decrypt**, because Android keeps media sealed at rest while Apple keeps it
  plaintext. The interest floor is applied to the sealed file length first (free), videos decrypt
  off-heap via `openCircleMediaFile`, and a plaintext cache the scan *created* is deleted again.
- **A swap only applies in the circle its new blob was sealed to.** `LocalMedia.store` seals to one
  circle and there is one file per ref, so rewriting a second circle's post to the same new ref would
  leave that circle naming a blob the device cannot open. The other circle keeps the old ref.
- **Audio is never a candidate.** Android has no audio-file import path, so every `aud_` ref it
  authored came from the recorder at 64 kbps mono AAC — provably already at target.

## Posting goes on without you (iPhone, iPad)

Tapping Post is the last thing the author does. What happens after it, and where it lives:

1. A picked photo or video is copied to `haven-posting/<id>/` in Application Support (`PostingFiles`) and compressed from there. The Post
   button works at once. Until everything is ready the post is an `OutgoingPost` in `PostOutbox`, sealed on disk, and shows at the top of its
   author's feed as "Still sending". A ref is the hash of the finished bytes, so the post itself can only be written when the last file is done.
2. `createdAt` is fixed at the tap, once per circle. A post's id is made from its author and that time, and `FeedStore.postOnce` looks for it
   first, so a post taken up again after a quit is never written twice.
3. From there the usual lanes take over: `MediaBackupQueue` for the files (parts of 8 MB, resumable), `HeldPostStore` until friends can play them.

**Off screen** (`BackgroundPosting`, pure rules in `PostingPlan`):

| | iOS 26 and later | before iOS 26 |
| --- | --- | --- |
| How | `BGContinuedProcessingTask`, asked for at the tap on Post, with iOS's own progress display and Stop button | the half minute iOS gives (`beginBackgroundTask`), then `BGProcessingTask` / `BGAppRefreshTask` windows when iOS finds one |
| Until | everything is sent, nobody has answered for 90 seconds, or the person presses Stop | iOS ends it |
| Swiped away in the app switcher | iOS ends it; goes on when Haven is next opened | the same |

A circle without a relay does not keep Haven awake: nothing could be sent, and friends get the post when both have Haven open.

**Compressing off screen.** iOS keeps the graphics chip from an app that is not on screen, so `EncodingRoute.direct` scales, turns and brings
frames to SDR with VideoToolbox's transfer and rotation sessions (`FrameTurner`) instead of a video composition. "Background GPU Access"
(`com.apple.developer.background-tasks.continued-processing.gpu`) would allow the usual route; no iPhone offers it, some iPads do, and Haven asks
`BGTaskScheduler.supportedResources` first. It is not an entitlement for encoding video, and nothing depends on it. If iOS refuses to compress off
screen all the same (twice), Haven rests and goes on when it is opened; sending what is ready goes on.

**Pieces.** From 14 seconds on, a video is compressed in pieces of 10 seconds that are kept as they get done, then joined without encoding again,
with the sound of the original (`VideoEncoderPieces`). Whatever stops it costs at most one piece. If pieces don't fit together, the whole is
encoded in one go instead, with Haven open.

**Android** has the same outbox (`PostOutbox.kt`) and pieces (`transcodeInPieces`). From the tap on Post until the post is through,
`PostingService` keeps Haven going: a foreground service of type `dataSync` with a progress notification and a Pause button. That type covers
processing and uploading files someone just chose, and Haven already declares it on Google Play, so nothing new has to be declared. A
user-initiated data transfer job would cover the upload but not the compressing before it. Android 15 allows it six hours a day; what is left
goes on in `SyncWorker` or when Haven is opened. A video that can't be made smaller is asked about, never sent at full size without a word.

**Not used:** a background `URLSession`. Relay requests are signed for five minutes, uploads iOS runs by itself can start much later, and
relays reached over iroh or the local network could not use it.

## Deferred: "Optimize media from others" (recompress-on-receive)

Not yet shipped. The intent is an anti-abuse control (default ON) that recompresses media **received**
from other users to the local optimize target before storing/displaying it, with a per-item "Download
original" affordance to re-fetch the full-quality blob on demand.

This is deferred because it conflicts with the just-stabilized content-addressed store and must not be
half-landed:

- The ref is `sha256(plaintext)` and is **verified on every read/inbound store** (Apple
  `MediaStore.verify` / `store` / `adopt`; Android `LocalMedia.checked` / `verifiesRef` /
  `storeUnderRef` / `adoptSealedPart`). Recompressed bytes do **not** hash to the original ref, so they
  cannot be stored under it — the verifier would (correctly) reject them and the media would go blank.
- Doing it right therefore needs a **dual-key** model: keep the original sealed blob addressable by its
  content ref (so "Download original" via the existing missing-media fetch still works — engine
  `request_missing_media` / `HavenNet` media request), and store the recompressed copy under a
  **derived local key**, with the render/thumbnail entry points on all three platforms consulting the
  derived key first. That touches the inbound chokepoints and the whole render path and risks
  corrupting inbound media, so it wants its own pass.

### Concrete plan / code paths when picked up

1. **Setting** — add `optimizeOthers` (default true) next to the existing media prefs:
   Apple `SettingsStore` + `CircleSettingsStore` (mirror the `autoOptimize` plumbing) and the
   `CircleSettingsView` "Media in this circle" section; Android `ProfileStore` (`KEY_*`) +
   `CircleSettings` (`boolOverride`/resolved getter) and the settings UI; desktop settings + UI.
2. **Recompress-on-receive** — at each inbound chokepoint, when the sender ≠ me and `optimizeOthers` is
   on and the payload exceeds target: after verifying+storing the original under its content ref,
   produce a downscaled derived copy (reuse `optimizeVideo`/`transcodeVideo`/`imageToJpegBase64` and the
   still-image downscalers) and record `originalRef → derivedLocalKey`. Decode failure ⇒ keep original
   only (never corrupt).
   - Apple: `MediaStore.store(_:_:)` and `MediaStore.adopt(_:from:)`.
   - Android: `LocalMedia.storeUnderRef` and `LocalMedia.adoptSealedPart`.
   - Desktop: this lives in `desktop/src-tauri/src` (Rust; out of scope here) — the receive/store path
     there needs the same derived-key logic. **TODO (backend):** add a Rust-side downscale/derived-key
     store, or forward received blobs to the JS layer for canvas recompression before sealing.
3. **Render** — `item`/`thumbnail`/`imageBitmap`/`videoFile` prefer the derived key when present.
4. **Download original** — a per-item action that drops the derived copy and re-fetches the original ref
   through the existing missing-media path.

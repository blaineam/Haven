# GIFs, custom emoji, and calm animation — design (draft 2026-12-05)

Status: proposal, nothing built. Goal: GIF input, GIF reactions, Slack-style custom emoji
shared at the relay level, with **no third-party API, no per-use cost, and no new privacy
leak**, and animation that plays briefly and then rests.

## Principles

1. **No GIF vendor in the path by default.** (Amended 2026-12-11: an optional, off-until-accepted Klipy search exists, see `docs/KLIPY-GIFS.md`; the default stays vendor-free and nothing contacts Klipy before a one-time consent.)
   Original rule: **No GIF vendor in the path.** No Giphy/Tenor/etc. request ever leaves a device by default,
   so there is no API key, quota, bill, or tracking of what members search for.
2. **Everything is just sealed media.** A GIF or emoji image is an ordinary content-addressed
   media blob (chunking, relay-HTTP/S3/iroh transport, sealing, ledger all unchanged).
3. **Relays stay blind.** Relays keep moving opaque bytes; a relay pack is verified by
   signature, not trusted by position.
4. **Calm by default.** Motion is a brief, finite, user-controllable event.

## 1. Where GIFs come from (zero ongoing cost)

| Source | How | Cost/privacy |
|---|---|---|
| **System keyboard GIF search** | Composer accepts rich-content paste/insert: iOS paste of animated image data (`UIPasteboard`, `onPasteboardChange`/`PasteButton` + `UTType.gif`); Android `OnReceiveContentListener` / `commitContent` (Gboard, Samsung keyboard, etc.); macOS/desktop drag-drop and paste. This is literally "GIF keyboard input", and the keyboard vendor — the user's own choice — does the searching. | Free; Haven makes no network request; user already chose that keyboard. |
| **My GIFs** (personal library) | Long-press any GIF in a feed/message → "Save to My GIFs". Also import from Photos/Files. Stored locally, synced between the user's own devices via the existing multi-device channel. | Free, local. |
| **Relay / circle packs** | Operator- or member-curated GIF + emoji packs (below). | Free; hosted on infrastructure the circle already runs. |
| *(Later, opt-in)* BYO provider | Settings → add your own key for a provider with a free tier; requests proxied via the user's relay so the provider never sees an IP. Off by default; not in v1. | User's key, user's quota. |

Sent GIFs normalize on the way out, the same way on every platform (`core/haven-anim`; Apple `AnimatedMedia`, Android
`AnimatedPictures`, desktop and browser the command `animated_prepare`):

- Every frame, how long it stays, how often it repeats and what is see-through survive. An animated picture never becomes a
  still: one that can't be made smaller is sent as it is, and one that doesn't fit in 16 MB whatever is done is refused.
- The result is a GIF, which every version of Haven plays; a picture with soft, half see-through edges becomes a lossless
  animated WebP. An APNG always becomes one of the two (Android doesn't play APNG), and so does a HEIC sequence.
- Longest side 720 px and about 2 to 6 MB, or 1080 px and 4 to 12 MB with "Higher quality photos and videos". GIFs up to 200 KB
  and WebPs already that small stay as they are. Comments, camera and place data come out of all of them.
- A GIF made this way carries the application block `HAVENGIF1.0`, so that no later pass tries again.
- With Auto-optimize off only the metadata comes out. GIFs picked from Klipy are not touched.
- "Re-optimize" makes shared GIFs smaller the same way and never replaces one by a still. "Recover details" finds the
  original of a GIF that earlier versions had made a still, and the same post moves again.

## 2. GIF reactions

`EventKind::Reaction { target, emoji: String }` already takes any string and groups by it, so
no new event kind is required:

- Unicode emoji: unchanged.
- Custom emoji: `:name#ref8:` (name + first 8 hex of the content ref — the ref pins which
  image is meant, so two packs with a `:party:` can't collide and a renamed emoji doesn't
  silently change old reactions).
- GIF reaction: `gif:<contentref>` — grouped, counted, and listed in `ReactionDetail` exactly
  like an emoji; rendered as a small looping-then-resting sticker chip.

Older clients render unknown reaction strings as their literal text, so the feature degrades
rather than breaks (verify in the real-upgrade fixture tests). Core change is small: a
validator for the two new shapes in `core/haven-p2p/src/social.rs` plus a length cap.

## 3. Custom emoji, shared at relay level

**Pack = signed manifest + media refs.**

```
haven/emoji/<pack-id>        manifest (JSON): v, name, entries[{name, ref, animated, w, h, bytes}]
haven/media/<ref>            each image, as today (sealed, chunk-capable)
```

- The manifest is signed with the relay's existing signing key (`haven-relay-sign`); clients
  verify against the relay key they already pinned when they joined. A relay can't be
  impersonated, and a compromised transport can't inject emoji.
- **Discovery:** the sealed relay announce frame (19) gains `emoji_packs: [pack-id,…]`, so
  everyone who can use the relay learns the packs with no new endpoint and no public listing.
- **Curation:** `haven-relay emoji add <name> <file>` / `rm` / `pack new` on the CLI, and the
  same actions in the in-app relay host settings. Image limits: 256 KB static / 1 MB animated,
  ≤ 256×256 px, ≤ 500 entries per relay (tunable).
- **Circle packs (recommended alongside):** for circles with no operator-run relay, any member
  (or admins only — a circle setting) can add emoji to a circle-sealed pack, carried as a
  small new circle event (`EmojiPackSet`). Same entry format, same rendering. This is the
  closest match to Slack, works fully serverless, and keeps the emoji E2E-private to the circle.
- **Resolution order** when rendering `:name#ref8:`: circle pack → any joined relay's packs →
  fall back to literal text if the blob isn't fetchable yet (never a broken-image box).
- **Insertion:** `:` autocomplete in the composer, a "Custom" tab in `ReactionPicker`
  (`apple/HavenApp/Emoji.swift` today is Unicode-only), and recents tracked in `EmojiStore`.

Moderation: operator can delete an entry; deleting hides it everywhere that resolves through
that pack. Existing `docs/MODERATION.md` report flow covers abusive images (they're media).

## 4. Playback that never nags

One shared policy object per platform (`AnimationPolicy`) decides, for every animated image
(GIF, animated WebP, custom animated emoji, GIF reaction):

- **Play when it scrolls into view**, **at most one large GIF playing at a time** (the most
  visible one), emoji/reaction chips animate together because they're tiny.
- **Finite play:** loop for *max(2 loops, 3 s)*, cap 6 s, then **freeze on the poster frame**
  with a small ▶ badge. **Tap to replay.** It plays again each time it newly comes on screen
  after being off screen for > ~1 s ("animate for a bit after they show each time").
- **Settings → Motion:** *Play GIFs* — Automatically (default) / Tap to play / Never.
  Honour system **Reduce Motion** (→ Tap to play), **Low Power Mode**, and Low Data mode
  (don't even fetch animated frames over cellular: show the poster).
- Implementation: Apple — ImageIO `CGImageSource` frame stepping on a `CADisplayLink`/timer
  we own (so we can stop at a loop count; `UIImage.animatedImage` can't); Android —
  `ImageDecoder` → `AnimatedImageDrawable.setRepeatCount` + `registerAnimationCallback`;
  desktop/web — decode frames to a canvas/`<img>` swap with the same controller.
- **Animated custom emoji** (animated WebP/APNG/GIF, ≤ 2 MB, ≤ 256 px) follow the same policy with
  two refinements, since they are small and many can be on screen at once: inline in a message or
  as a reaction chip they play together when the message scrolls in, for the same finite run, then
  rest on their first frame (no ▶ badge at that size; tap the message's emoji to replay). In the
  picker and in pack browsing they stay static posters and animate only under the pointer / on
  long-press, so opening the picker never starts a hundred animations. Reduce Motion, Low Power and
  "Never" show the static poster everywhere. The poster is the first frame, decoded once and cached.
- Video-encoded GIFs reuse the existing inline-video path with `loop=N` and a poster.

## 5. Platform parity (per owner standard)

Apple (iOS/iPadOS/macOS/Catalyst), Android + Wear (reaction chips only), desktop
(Win/Linux), web client — same event shapes and same `AnimationPolicy` semantics. Watch/CarPlay
render the literal text of custom emoji and a static poster for GIFs.

## 6. Build order

1. Core: reaction string validators (`:name#ref8:`, `gif:<ref>`), `animated` media flag,
   pack manifest type + sign/verify, relay announce field, `haven-relay emoji` CLI. Rust tests.
2. `AnimationPolicy` + animated renderer on Apple, then Android, desktop, web.
3. Composer: system-keyboard paste/insert → send as media; My GIFs library + save action.
4. Custom emoji: picker tab, `:` autocomplete, inline rendering in bodies/comments, circle packs.
5. GIF reactions UI. 6. Settings → Motion. 7. Soren suites (new features need suites) +
   localization in the nine languages + CHANGELOG/docs.

## Decisions (owner, 2026-12-05)

1. **Anyone can add** circle/relay-pack emoji (no admin gate).
2. **No starter pack.**
3. **No API key, ever** — GIF input is the system keyboard only. Keyboards that hand over image
   data (iOS #images, Gboard `commitContent`) are sealed as media; keyboards that paste a *link*
   leave it a plain link and Haven never fetches it (that would contact the GIF vendor).
4. **Size caps:** 16 MB for a GIF in a comment/reply, 2 MB for reaction-sized GIFs and animated emoji.

## Client contract (all platforms build to this)

Wire / core (done, `core/haven-p2p/src/emoji.rs`, FFI `add_emoji` / `remove_emoji` / `circle_emoji`):
- Circle set = `EventKind::EmojiAdd/EmojiRemove`, reduced by `circle_emoji`; entry has `name`,
  `content_ref`, `animated`, `w`, `h`, `bytes`, `author`, `token` (`:name#ref8:`).
- **Inline token in text**: the user types `:name:`; on send the client rewrites each `:name:` that
  exists in the circle set to that entry's `token` (`:name#ref8:`) in post / comment / message
  bodies. Rendering replaces every `:name#ref8:` that resolves (by ref8 prefix of a set entry's
  `content_ref`, name as hint) with the inline image; unresolved tokens render as `:name:` text.
  A body that is only 1–3 tokens (plus whitespace) renders "jumbo" (≈ 2.4× text height).
- **Reactions**: emoji string is the token (`:name#ref8:`) or `gif:<contentref>`; chips render the
  image (custom emoji ≈ 20 pt; GIF ≈ 28 pt tall, rounded), otherwise literal text.
- **Custom emoji images** are ordinary sealed circle media (same store/upload/fetch as post
  attachments). Static images are downscaled to ≤ 256 px and ≤ 256 KB before add; animated
  (GIF / animated WebP / APNG) must be ≤ 256 px and ≤ 2 MB (resize if the platform can, else reject
  with a clear message). Name: `[a-z0-9_-]{1,32}` (auto-suggest from the file name), unique in the set.
- **GIFs** are ordinary media attachments; animation is detected by sniffing bytes
  (`GIF8`, `RIFF…WEBP` with an `ANIM` chunk, PNG with an `acTL` chunk). Caps: 16 MB for a GIF in a
  post / comment / reply / message, 2 MB for a GIF reaction. Never fetch URLs: a keyboard that
  pastes a link stays a plain link.
- **GIF input**: composers (post, comment, message) accept image paste / content insertion from the
  system keyboard (iOS pasteboard + keyboard image insertion, Android `commitContent` /
  `OnReceiveContentListener`, desktop/web paste + drag-drop) and stage it as an attachment.
- **My GIFs**: per-device library of saved animated images. "Save to My GIFs" on any animated
  image (long-press / context menu); a "GIF" tab in the reaction picker lists My GIFs ≤ 2 MB and
  reacting uploads the image as sealed media and sends `gif:<ref>`; composers get a "My GIFs"
  entry that stages one as an attachment. (Cross-device sync of the library is a later step.)
- **Picker**: reaction picker gets tabs `Emoji | Custom | GIF`; Custom lists the circle's set (+ an
  "Add emoji" cell and long-press-to-remove on your own); `:` autocomplete in composers.
- **AnimationPolicy** (one shared controller per platform): play when ≥ 50 % visible; at most one
  large GIF playing at a time (the most visible); finite run = max(2 loops, 3 s) capped at 6 s, then
  rest on the first frame (poster) with a ▶ badge on large images (none on emoji-sized ones); tap
  replays; replays on each re-entry to the viewport after ≥ 1 s off-screen; inline emoji/reaction
  chips animate together; picker/browse cells are static and animate only under hover / long-press.
  Settings → Motion: Play GIFs = Automatically (default) / Tap to play / Never; Reduce Motion, Low
  Power Mode, Low Data mode ⇒ behave as Tap to play (Low Data also skips fetching animated frames
  over cellular: poster only). The setting is per device, stored locally.
- Watch / CarPlay / notifications / Android Wear: text fallback `:name:`, `🖼 GIF`.
- All new user-visible strings need the nine shipped languages (see `loc-glossary.json`, the
  localization CI gate). Tests: unit tests for pure logic (token rewrite/parse, name validation,
  animation policy state machine, animated-image sniffing) on every platform + a Soren suite entry.

### Relay packs (client step 2 — after the circle set works)

Relay side is done (`haven-relay emoji init|add|rm|list`, [`core/haven-relay/src/emoji.rs`]). A
relay keeps, in its store (served read-only to anyone the relay serves — a request signed by a member's
device key, exactly like media; `PUT`/`LIST` are refused, see `blobstore::EMOJI_PREFIX`):
`haven/emoji/index` → `{"packs":["<id>"]}`; `haven/emoji/<id>` → signed manifest; image bytes at
`haven/emoji/<id>.img/<ref>` where `<ref>` is the BLAKE3 hex of the bytes (public, unsealed).
Client: for each relay the app already uses for media, fetch `haven/emoji/index` with the SAME signed
relay GET the media path uses (HTTP-signed or iroh blob GET — never a raw bearer token), then each manifest; verify with FFI `emoji_verify_relay_pack(json, id)` (signature + caps, entries
carry `token`), fetch images lazily and check `emoji_image_matches(bytes, ref)` before drawing; cache
on disk keyed by ref; re-poll the index at most every 15 min and on relay change. Pin each pack id
the first time a relay shows it (a different pack id for that relay later is shown, not silently
trusted). The Custom tab shows "This circle" and one section per relay pack; `:name:` autocomplete
and token resolution search circle set first, then relay packs. Reaction/inline tokens are the same
`:name#ref8:` strings (ref8 = first 8 hex of the BLAKE3 ref, which `custom_reaction` produces). Other
FFI helpers now available: `emoji_sniff_image(bytes)` (format/size/animated), `emoji_reaction_valid(s)`.
Relay packs are read-only for members (operator curates); circle sets stay anyone-adds.

## Soren QA coverage (required)

1. **Unit/logic tests live inside suites Soren already runs** — Rust in `core` (cargo workspace),
   Swift in `ios` / `macos` (HavenLogicTests, HavenMacUnitTests via the apple-unit lane),
   Kotlin in `android` (JVM unit tests), JS in `desktop` + `web` (node --test). New test files must be
   picked up by those suites (xcodegen globs, Gradle source sets, node test lists) and the coverage
   gates (`apple-unit-cov`, `android-cov`, `desktop-cov`) must not regress: new logic needs tests.
2. **Cross-device E2E step `emoji`** in `Scripts/qa-e2e-full.mjs` (decisions unit-tested in
   `Scripts/lib/e2e-steps.mjs` → suite `qa-harness`). Every client's QA driver implements these ops
   with the SAME code paths the UI uses (never a shortcut around sniffing, caps, sealing, rewrite):
   - `emoji_add {circle?, name, image_b64}` — sniff, enforce caps, seal as media, `add_emoji`. Fails
     with `error` in the dump's `last_op` when rejected.
   - `emoji_remove {circle?, name}`.
   - `post` / `comment` / `dm` with `body` containing `:name:` — the send path rewrites to the token.
   - `react {target_id, emoji}` with a token or `gif:<ref>`.
   - `gif_react {target_id, image_b64}` — upload a ≤ 2 MB animated image as sealed media, react `gif:<ref>`.
   - `gif_post {image_b64, body?}` — stage via the same code as keyboard paste/insert, 16 MB cap.
   - `motion {mode: "auto"|"tap"|"never"}` — sets Settings → Motion.
   - `relay_emoji_refresh {}` — fetch every adopted relay's pack NOW (bypass the 15-minute poll).
   - Dump section `emoji` (in `qa-dump.json` / the desktop equivalent), exact shape:
     `{ "circle_set": [{"name","ref","animated","bytes"}], "inline": {"resolved": n, "unresolved": n},
        "reaction_chips": {"emoji": n, "custom": n, "gif": n},
        "motion": {"mode": "auto|tap|never", "playing": n, "resting": n, "max_playing_large": n},
        "last_gif": {"animated": bool, "bytes": n, "attached": bool},
        "relay_packs": [{"relay": "<node hex>", "id": "<pack id>", "name", "rev": n,
                         "verified": bool,       // the LATEST fetched manifest passed signature + caps
                         "rejected": n,          // manifests refused (bad signature / wrong id) since launch
                         "entries": [{"name","ref","animated","image_ok": bool}]}] }`
     `relay_packs[].entries` always shows the LAST GOOD verified pack (a tampered manifest bumps
     `rejected` and changes nothing else); `image_ok` is true only once the fetched bytes hashed to
     `ref` (`emoji_image_matches`); an entry whose image fails is never drawn. `inline` /
     `reaction_chips` count relay-pack emoji exactly like circle ones.
     `resolved`/`unresolved` count `:name#ref8:` tokens in rendered text of posts/comments/messages in
     the current dump scope; `playing` / `resting` count animated images currently animating vs frozen
     on the poster; `max_playing_large` is the high-water mark of simultaneously playing large GIFs.
   - Harness asserts: device A adds an animated and a static emoji → B and C converge on the same
     `circle_set` (perf-budgeted like other steps); A posts `:name:` text → everyone's `inline.resolved`
     rises and `unresolved` doesn't; a token reaction and a GIF reaction land as chips everywhere;
     GIF post arrives `animated: true` within the cap; oversize / bad-name adds are rejected without
     changing anyone's set; `motion tap/never` ⇒ `playing == 0`; auto ⇒ finite run then `resting`
     (never more than 1 `max_playing_large`).
3. **Relay packs are proven end to end** in the `multirelay` step (section 3b of
   `Scripts/qa-e2e-full.mjs`) against the real `haven-relay` processes: `haven-relay emoji init/add`
   → store + member-signed GET 200 / member PUT+LIST 403 / unsigned 401 → every client fetches,
   verifies and resolves inline + reacts → a tampered manifest is refused (last good kept) → an
   image failing its hash is never drawn → operator removal reaches every client. Cargo covers the
   CLI, the access rule (`relay_emoji_pack_is_read_only…`) and the verification.

## Progress

- [x] Core `emoji.rs`: reaction grammar, caps, signed packs; feed drops malformed reactions.
- [x] Full Unicode emoji picker on Apple, Android, desktop/web (generated data, search, variants).
- [x] Circle emoji set (**v1 = circle-sealed, anyone adds**): `EventKind::EmojiAdd/EmojiRemove`,
  deterministic `emoji::circle_emoji` reducer, FFI `add_emoji` / `remove_emoji` / `circle_emoji`.
  Every platform already runs the core, so the set is identical everywhere once the UI lands.
- [ ] Per platform (Apple, Android, desktop/web): add-emoji flow (pick image → seal as media →
  `add_emoji`), `:` autocomplete, inline rendering in text, picker "Custom" tab, reactions as
  `:name#ref8:` chips, `AnimationPolicy` (finite play, poster, tap to replay), Settings → Motion.
- [ ] GIF input via system keyboard, My GIFs, GIF reactions (`gif:<ref>`).
- [x] Relay side of relay-level packs: signed manifest + public images in the relay store,
  `haven-relay emoji`, FFI verification helpers. [ ] Client consumption on each platform.
- [ ] Soren suites, nine-language strings, release.

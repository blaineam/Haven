# Haven Plus (optional paid tier)

Core Haven is free and stays free. Haven Plus is optional and pays for new features and the fixes each new OS
release needs. One person maintains it.

## What is gated (composing/sending only)
| Feature | Free | Plus |
|---|---|---|
| Emoji picker | "Smileys & Emotion" and "People & Body" groups, quick reactions, search within those | every Unicode group (relay packs and custom emoji stay free) |
| Video / voice-note length you attach or record | 3 minutes | 15 minutes (today's cap) |
| Colour palettes | Sunset (default) and Neutral | the other six |

Always free: messaging, receiving everything, calls, circles, file sharing, the default emoji, default media length,
default theme. Typing or pasting any emoji with the system keyboard is never gated.

## Receiving is never gated
Entitlement is read in exactly one place per client: the composer/picker/theme-chooser UI. Receive, decode,
display, relay and wire code never read it. A free user sees a 15-minute video, a themed post and every emoji
or signed pack. Receive-side duration/size/dimension caps are independent of tier and are above the paid sender
limit. Emoji packs and custom emoji are never gated and stay signed and verified; "Plus" only unlocks the Unicode groups.

## Entitlement (on device, per store, no Haven server)
- Apple/Mac: StoreKit 2 `Transaction.currentEntitlements` for the three product ids, plus Restore Purchases
  (`AppStore.sync`). Verified JWS only (`.verified`).
- Android: Play Billing `queryPurchasesAsync` (INAPP lifetime, SUBS monthly/yearly), acknowledge purchases.
- Microsoft Store builds: Store licensing (add-on) on the packaged build. (Not in this branch; needs the Partner Center add-ons.)
- Direct/Linux/Flatpak builds: no store, so Plus is a signed offline license (Ed25519, public key in the client,
  same `HVN1.<claims>.<sig>` scheme as Enter Space Light) purchased outside the app. The app only verifies.
- The result is cached in local storage only (Keychain on Apple, app-private prefs on Android, desktop app config). It is never
  in a frame, relay request, push call, signed profile, backup or sync.
- Product ids: `haven.plus.monthly`, `haven.plus.yearly` (one subscription group), `haven.plus.lifetime`.
  Machine-readable table: `docs/paid-tier.json` (every client has a test against it).

## Grandfathering
Anyone who installed a release before the first paid-tier release keeps everything they have today.
- Apple: `AppTransaction.shared` (verified) `originalAppVersion` below the first paid-tier build number. Survives
  reinstall and new devices. Haven's earlier $10 buyers are covered too.
- Android / desktop / Mac direct: a one-time local marker written on the first run of the paid-tier release when the
  install already holds a circle or identity. It is local only, so a wipe or reinstall loses it. Honest impact:
  a pre-existing Android user who reinstalls after the update falls back to the free tier.

## Surfaces
Every paywall surface shows the optional-support note (`paywall.support_note`), translated into the 9 locales:
paid features are optional, support funds new features and OS-update fixes, one person maintains 24+ apps in
spare time, the free app stays free. Store copy labels the paid features (guideline 2.3.2).

## Guard
`Scripts/check-paid-tier.mjs` (CI) fails if entitlement symbols appear in core/, relay/, push/ or any wire code,
checks `docs/paid-tier.json` against the platform tables, and checks the support note exists in all 9 locales.

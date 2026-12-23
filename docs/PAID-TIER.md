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
- Android: **two distributions, one codebase** (owner decision 2026-12-12). The **Play** build (default) has NO unlock path: no Play Billing, no licence code, claim client, signature library or activation strings are compiled in, so it keeps the fixed free limits (no grandfathering on Android: Haven was never sold there). `Scripts/check-play-artifact.mjs` scans the built bundle in CI and fails if any such code or string is present, and a unit test pins `DirectUnlock.AVAILABLE == false`. The **direct** (sideload / self-hosted) build, `./gradlew -PhavenDistribution=direct`, adds `src/direct`: Plus unlocks with a licence code from the shared Licensing service (`POST /v1/claim`, product `haven-android`, prefix `HVL1`, feature `plus`), the signed licence is stored on the device and verified OFFLINE against the keys pinned in `docs/licensing-endpoints.json` (`active` test|live, override `-PhavenLicensingEnv=live`), and refreshed in the background (7 day grace). The Play sheet never mentions sideloading. The Licensing catalog entry Haven needs is in the shared notes (`haven-licensing-catalog-request.md`).
- Microsoft Store builds: Store licensing (add-on) on the packaged build. (Not in this branch; needs the Partner Center add-ons.)
- Direct/Linux/Flatpak builds: no store, so Plus is a signed offline license (Ed25519, public key in the client,
  same `HVN1.<claims>.<sig>` scheme as Enter Space Light) purchased outside the app. The app only verifies.
- Apple also accepts the **Miller Suite** (owner decision 2026-12-18, Haven is in Suite and Ultimate): a Suite, Ultimate or one-time Ultimate Lifetime covers Haven Plus, bought in Haven (`com.blaineam.kith.suite.*`) or in another Suite app. It ORs with Haven's own Plus and the grandfather rule. Decided on the device by MillerSuite from Apple-signed records; the verified record sits in the shared keychain group `com.blainemiller.suite.entitlement` on this device only (Haven does not use iCloud/CloudKit for it, so a Suite bought in another app reaches Haven on the same device, and a Suite bought in Haven itself reaches every device through StoreKit). Nothing about it is sent anywhere.
- The result is cached in local storage only (Keychain on Apple, app-private prefs on Android, desktop app config). It is never
  in a frame, relay request, push call, signed profile, backup or sync.
- Product ids: `haven.plus.yearly` (auto-renewing subscription, $5.99/yr) and `haven.plus.lifetime` ($14.99 once). Same prices on every platform; there is no monthly plan.
  Machine-readable table: `docs/paid-tier.json` (every client has a test against it).

## Grandfathering
**Only Apple buyers.** Owner decision 2026-12-13: an Apple Account whose `AppTransaction.originalPurchaseDate` is before
2026-08-23 (it bought Haven while it cost $9.99) keeps Plus for life. There is no "installed before Plus" rule and no local
marker on any platform. Haven was never sold on Android, Windows or desktop, so there is nothing to grandfather there.
- Apple (iOS, iPadOS, tvOS, visionOS, Mac App Store): the purchase date in the verified App Store record. It survives
  reinstall and new devices (per Apple Account). Free-era installers (installed after the free switch) get the free tier.
- Android and desktop: free tier; Plus only with a licence code (direct build) or a desktop licence. Receiving is never gated.
What a non-buyer loses is only the ability to *send* the paid things (full emoji groups, clips over 3 minutes, six
palettes). They still receive everything, and a palette they had chosen keeps rendering.

## Surfaces
Every paywall surface shows the optional-support note (`paywall.support_note`), translated into the 9 locales:
paid features are optional, support funds new features and OS-update fixes, one person maintains 24+ apps in
spare time, the free app stays free. Store copy labels the paid features (guideline 2.3.2).

## Guard
`Scripts/check-paid-tier.mjs` (CI) fails if entitlement symbols appear in core/, relay/, push/ or any wire code,
checks `docs/paid-tier.json` against the platform tables, and checks the support note exists in all 9 locales.

## Test coverage and last results
| Layer | Where | Result (2026-12-11) |
|---|---|---|
| Limits, gates, grandfather rules, table vs `paid-tier.json` | `HavenLogicTests/PlusTierTests` (Apple), `PlusPolicyTest` (Android), `plus.rs`/`license.rs` tests (desktop) | 976 Apple logic tests, 13 desktop Rust tests, Android unit suite: all green |
| Guard | `Scripts/check-paid-tier.test.mjs`, Soren `paid-tier`, `dependency-audit.yml` | green |
| iOS UI | `HavenUITests/PlusUITests` (free, Plus and pre-Plus tiers pinned by the DEBUG-only `HAVEN_PLUS=free\|plus\|legacy`; unset under `-UITestMode` means `plus`) | 7 of 7 green in the Tart guest (with 2 older screen tests that rely on the default), simulator only inside the guest |
| Android UI | `PlusSheetInstrumentedTest` | compiled; runs with the Soren `android` suite on the emulator host (not yet run) |
| Desktop UI | `desktop/ui-test` Plus cases | green (317 of 317 UI tests) |

Not covered by a UI test: the 180 s voice cap and the over-limit video toast. A simulator cannot produce a real 3-minute
recording or clip; the limit logic is covered by the unit tests above. A real-device pass belongs with the first Plus build.

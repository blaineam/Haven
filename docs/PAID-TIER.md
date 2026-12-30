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
- Android: **two distributions, one codebase** (owner decisions 2026-12-12 and 2026-12-27). The limits are the same in both: no paid feature is given away on one store.
  - The **Play** build (default) is free, holds the free limits, and **never mentions a paid version, its limits or its features**, in the app or on the store page. It compiles in no unlock path (no Play Billing, licence code, claim client, signature library or activation text). A control that could not work is left off the screen (`Entitlement.showsLocked` is false); what a person can still run into gets one plain sentence that says what to do instead (`src/play/.../ui/LimitUi.kt`: too many photos in a post, a long recording, which is kept and can be sent, a long video, too many people in a call). What someone already posted, drafted or used (longer clips, larger posts, their own emoji and GIFs, a palette) stays. `PlayDistributionTest` reads every string in all nine languages, and `Scripts/check-play-artifact.mjs` scans the built bundle in CI.
  - The **direct** build (F-Droid style repository, GitHub Releases, sideload), `./gradlew -PhavenDistribution=direct`, adds `src/direct`: Haven Plus is bought on Stripe's page (Stripe Managed Payments) through the Licensing service (`POST /v1/checkout`, then `POST /v1/claim` with the session and this install's id) or unlocked with a licence code. The signed licence (app `haven-android`, prefix `HVL1`, feature `plus`) is stored on the device, verified OFFLINE against the keys pinned in `docs/licensing-endpoints.json`, and refreshed in the background (7 day grace). A started checkout is remembered until it is claimed, so closing the app does not lose a purchase.
- Windows (Microsoft Store and direct) and Linux: the same Licensing service and rules as the direct Android build, app `haven-desktop` (`desktop/src-tauri/src/plus.rs`, `license.rs`). Microsoft Store billing is not used, because its add-ons can't be submitted through the store's API from CI (owner decision 2026-12-27).
- The Plus screen on Apple is the shared graphic paywall (`SuiteShowcaseView` from MillerSuite): Haven's scene and words are in `apple/HavenApp/Suite/PaywallContent.swift`, `HavenShowcaseStore` hands it the purchases from `PlusStore` and MillerSuite. The other apps' icons in the bundle pictures (`Suite/SuiteIcons.xcassets`) are git-ignored, like the registry; a build without them shows the bundle pictures without those icons.
- Web client (`web-client/`, the desktop UI in a browser): the free limits, always (owner decision 2026-12-28: no paid feature is free on any platform). It has no licence host, so Plus can't be bought or unlocked there, and a purchase made in an app does not carry over to a linked browser. The Plus sheet says so (`plus_web_note`).
- Apple also accepts the **Miller Suite** (owner decision 2026-12-18, Haven is in Suite and Ultimate): a Suite, Ultimate or one-time Ultimate Lifetime covers Haven Plus, bought in Haven (`com.blaineam.kith.suite.*`) or in another Suite app. It ORs with Haven's own Plus and the grandfather rule. Decided on the device by MillerSuite from Apple-signed records; the verified record sits in the shared keychain groups `com.blainemiller.suite` and `com.blainemiller.suite.entitlement`, and in the user's own private iCloud database (container `iCloud.com.blainemiller.suite`, record type `SuiteEntitlement`), the places `SuiteSharing.stores()` picks for every Suite app. So a Suite bought in another app reaches Haven on the same device or another one. No Haven data is in it, and nothing about it goes to a Haven server, relay or another person. Haven's own keychain group stays first in the entitlement, so its keys do not move.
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
- Android and desktop: free tier; Plus only with a licence from the Licensing service (direct Android build, Windows, Linux). Receiving is never gated.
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
| Android UI (direct build) | `PlusSheetInstrumentedTest` | compiled; runs with the Soren `android` suite on the emulator host (not yet run) |
| Desktop UI | `desktop/ui-test/app.plus.test.mjs` and the Plus cases | green (360 of 360, 2026-12-27) |

Not covered by a UI test: the 180 s voice cap and the over-limit video toast. A simulator cannot produce a real 3-minute
recording or clip; the limit logic is covered by the unit tests above. A real-device pass belongs with the first Plus build.

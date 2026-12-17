# Haven Plus: grandfathering past buyers (design, 2026-12-11)

Status: **design only** (superseded by the OWNER DECISION below). Nothing here is implemented, pushed or submitted. Owner's requirement (relayed from the lead
chat): *anyone who bought Haven while it was paid is grandfathered into Haven Plus.*

## OWNER DECISION (2026-12-13): grandfathering is ONLY Apple buyers
The earlier-install fallback is removed on every platform. `PlusTier.grandfathered(originalPurchaseDate:)` is true only when the
Apple original purchase date is before `freeSwitchDate` (2026-08-23T00:00:00Z). The `firstPaidBuild`/`firstPaidMacVersion`
placeholders are gone (so the "first Plus build number" release-checklist item no longer matters for entitlement), as are the
Android and desktop local markers. Free-era installers get the free tier. Everything below that mentions the version rule,
the local marker or the placeholders is historical.

## CORRECTION (owner, 2026-12-12): paid buyers exist on Apple only
Haven was never sold on Android or Windows (those stores only ever had it free), so there are **no Play or Microsoft Store buyers**
and nothing to grandfather there beyond the existing-install marker. Only App Store buyers (iPhone, iPad, Mac) are founders; the
Apple rule in `PlusTier.swift` (original purchase date before 2026-08-23) covers them. Everything below about Play order numbers and
Microsoft receipts is superseded and not needed.

## Who the past buyers are (facts from the repo; the Play and Microsoft Store lines are superseded by the correction above)
- Haven was a **one-time $9.99** purchase (D-series decisions; CHANGELOG "Haven is free"). It went **free on 2026-08-22/23**:
  Google Play and the Microsoft Store were switched to Free on **2026-08-23** (Play's switch is one-way); the App Store
  "followed" (exact date: ask App Store Connect, see "Numbers needed").
- So buyers exist on exactly three stores: **App Store** (iPhone/iPad, and Mac), **Google Play**, **Microsoft Store**.
  Desktop Linux and any direct download were never sold, so those users are all free-era users.
- Releases around the switch: `v1.6.1` (2026-08-22), `v1.7.0` (2026-08-23). The committed `CURRENT_PROJECT_VERSION` is stale
  (473 from 1.6.1 through 1.8.0, 641 at 2.2.5); CI assigns real build numbers, so **the repo cannot tell us the first free
  build**. It must come from App Store Connect.
- Two cohorts, not one: **buyers** (installed before the switch) and **free-era installers** (after the switch, before Plus).
  The store copy told the second group "no in-app purchases", so the current rule grandfathers both (everyone who installed
  before the first Plus build). That is a superset of what the owner asked for and is the safe default; narrowing to buyers
  only is an owner decision (it is cheap on Apple, hard elsewhere).

## How a buyer is identified today, and where the rule misses them
| Platform | Rule today | Survives reinstall / new device | Gap |
|---|---|---|---|
| iPhone, iPad (also tvOS, visionOS) | `AppTransaction.originalAppVersion` (build number) below `firstPaidBuild` = **650 (placeholder)** | yes (Apple Account record) | 650 is a guess. Too high grandfathers every new user; too low drops real buyers. The right value is the build number of the first Plus build, known only at release. |
| Mac App Store | `originalAppVersion` (marketing version) below `firstPaidMacVersion` = **2.4.0 (placeholder)** | yes | Same placeholder problem. Mac direct (non-App Store) builds have no AppTransaction, so they fall to the local marker. |
| Google Play (Android) | one-time **local marker** written on first run of the Plus build when the install already has an identity | **no** (Auto Backup deliberately excludes it) | Reinstall, new phone or cleared data falls back to free. Play gives the app no purchase date or proof for a paid app. Anyone who bought and never updates in place is missed. |
| Microsoft Store / Windows | local marker (same) | **no** | Same. The Store licence API shows ownership, not "bought while paid" (unverified; see below). |
| Desktop Linux, direct | local marker | no | Never sold; all free-era. Grandfather by decision, not proof. |

Also missed everywhere: a buyer who bought on one platform and now uses another (an Apple buyer on Android).

## Proposed durable design
Principle: the proof is checked **once**, then becomes a signed licence the device keeps and can re-enter. Haven's relay and
core never see it (unchanged rule); only the shared Licensing service does, and it stores no identity.

1. **Apple, no server.** Replace the version guess with the purchase **date**: grandfathered if
   `AppTransaction.originalPurchaseDate < freeSwitchDate` (buyers) and, for the free-era cohort,
   `originalAppVersion < firstPlusBuild` set from the real build at release (a release-checklist item with a guard, not a
   constant someone must remember). Keeps working across reinstall and devices. Mac uses the date too.
2. **Founder licence from the shared Licensing service** (catalog product `haven`, plan `founder`, lifetime, price 0,
   features = Plus; issued as the same offline-verified Ed25519 licence as a paid one, so desktop's `license.rs` and
   Android's licence path need no new verification code). It is claimed once, shown as a licence code, and re-entered after
   a reinstall. Claim proofs, strongest first:
   - **Apple proof, cross-platform:** the app sends the signed `AppTransaction` JWS. Its signature chains to Apple's root and
     carries `bundleId`, `originalPurchaseDate` and `appTransactionId`, so the service verifies it offline with no Apple API
     call and no account. This also lets an Apple buyer unlock Android/desktop.
   - **Play proof:** the owner exports Play order numbers from Play Console earnings reports (to be confirmed that the export
     carries them); the service stores **hashes** of those order numbers; a buyer types the order number from their Play
     receipt email (`GPA.xxxx-…`), the service matches the hash, issues the licence and marks that hash used.
   - **Microsoft Store proof:** the Store collections/purchase history for the owner's product, if it exposes an acquired date
     (to be confirmed); otherwise the same receipt-number match as Play.
   - **In-place update claim (weak, time-boxed):** an existing install updating to Plus can claim a founder licence without
     proof for a limited window (suggest 90 days after Plus ships), one per install. It proves only "had Haven installed",
     which the free-era cohort is entitled to anyway. After the window only strong proofs work.
3. **Local marker stays as the offline fallback**, but the first run of the Plus build for an existing install now also
   offers "Save your Plus licence" (the code), so a later reinstall is a paste, not a loss.
4. Gates, prices and receiving are unchanged. A fall-back to free still only affects sending the paid things.

## Numbers needed from App Store Connect / Play Console / Partner Center (owner or Hopps)
1. Date the App Store price went free (and the first version released after it), per platform: iOS and Mac separately.
2. The lowest build number and marketing version released **after** that date (iOS build; Mac version).
3. Paid units ever sold per store: App Store Sales and Trends (iOS and Mac), Play paid installs/orders, Microsoft Store
   paid acquisitions. This sizes the cohort and the claim-service load.
4. Whether Play Console order exports carry order numbers and whether the Microsoft Store exposes an acquired date. I am
   not certain of either and have not guessed.
5. Whether any purchases came through promo codes, gifts, Family Sharing or education pricing (they still count as buyers).

## Tests to write when this is built (none exist yet)
- Apple: date and version cutoffs at, before and after each boundary, with a pinned fixture `AppTransaction`; Mac vs iOS.
- JWS verification: valid, wrong bundle id, tampered, expired certificate chain, old date vs new date.
- Licensing service: claim with each proof; replay of the same order number rejected; window expiry; hash-only storage.
- Android and desktop: reinstall flow with the saved code; the licence verifies offline; fall-back to free without it.
- Guard: release checklist fails if `firstPlusBuild` is not set to a real value in a release build.

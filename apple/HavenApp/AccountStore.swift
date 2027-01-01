import Foundation
#if canImport(UIKit)
import UIKit
#endif
import Security

/// Owns the user's Haven account. Persists only the 32-byte master seed in the
/// Keychain; the full identity (all hybrid-PQ keys) is derived from it on launch.
///
/// Moving devices: the seed rides a device backup (iCloud / encrypted Finder / Quick Start) through
/// the backup escrow, so restoring onto a new phone keeps the identity; it can also be moved to any
/// client (web/Android/another phone) with a one-time transfer code / QR. It never live-syncs through
/// iCloud Keychain and never touches a Haven server.
@MainActor
final class AccountStore: ObservableObject {
    /// The app's single instance (set at init). For non-View code that needs the account's link
    /// builders (the QA driver's invite_link op) — Views keep using the @StateObject.
    static private(set) var qaShared: AccountStore?
    @Published private(set) var account: Account
    /// True when the keychain was unreadable at init (e.g., launched before first unlock):
    /// we use a throwaway identity and DID NOT touch the real seed. `reloadIfTemporary()`
    /// swaps in the real one once the keychain is accessible.
    private(set) var usingTemporaryIdentity = false
    /// Seed-drop S4: this device runs SEEDLESS — it holds no account master seed, only the account
    /// public bundle + a granted self-sync key + its device credential. `account` is then an inert
    /// device-local placeholder (never used as the account identity — the engine runs under
    /// `HavenSocial.newSeedless`, and every seed-holder path is gated on `storedSeed() == nil`).
    @Published private(set) var seedless = false

    nonisolated private static let service = "com.blaineam.kith"
    nonisolated private static let seedKey = "account-master-seed"
    private static let syncDefaultsKey = "haven.icloud.identitySync"

    init() {
        defer { Self.qaShared = self }
        // Seedless devices (S4) hold no account seed. Branch BEFORE the seed-load switch so we never
        // read/generate/save a master seed for them — a seedless first launch must not mint a real
        // identity, and `storedSeed()` below is forced to nil so no seed-holder path ever fires.
        if SeedlessState.isEnabled, AccountPublicStore.load() != nil {
            account = Account.generate()   // inert placeholder; its keys are never the account identity
            seedless = true
            observeSeedlessAdoption()
            return
        }
        defer { observeSeedlessAdoption() }
        // A backup restored onto a NEW phone: forget the old device's per-device state before
        // anything reads it. The account seed itself comes back via the backup escrow (below).
        let restoredToNewDevice = RestoreDetector.wasRestoredToNewDevice
        if restoredToNewDevice { RestoreDetector.forgetPreviousDeviceState() }
        switch Self.loadSeedStatus() {
        case .found(let seed):
            if let restored = try? Account.fromSeed(seed: seed) {
                account = restored
                // STEADY STATE — the seed is already SE-wrapped, so there is nothing to migrate.
                // This init used to call saveSeed(seed) here anyway, on EVERY launch: delete +
                // Secure-Enclave wrap + SecItemAdd, a synchronous securityd XPC, inside a root
                // @StateObject init during SwiftUI view-graph construction. At a BACKGROUND
                // scene-create on a LOCKED phone that stalls past the 10s allowance, and did:
                //
                //   0x8BADF00D scene-create watchdog — main thread in SecItemAdd ←
                //   securityd_send_sync_and_do ← StateObject.Box.update
                //   ProcessVisibility: Background, isLocked: 1   (TF build 536, on a charger)
                //
                // A re-store that changes nothing is not worth a watchdog kill: the steady-state
                // launch now performs ZERO keychain writes.
                Self.archive(seed)
                SharedSeed.write(seed)   // mirror into the shared group for the NSE
                // Installs from before the backup escrow existed: plant it once, off the launch path.
                Self.ensureBackupEscrowWhenUnlocked(seed)
            } else {
                // Seed present but un-deriveable — NEVER overwrite it; use a temp identity.
                account = Account.generate(); usingTemporaryIdentity = true
            }
        case .foundLegacy(let seed):
            if let restored = try? Account.fromSeed(seed: seed) {
                account = restored
                Self.archive(seed)
                SharedSeed.write(seed)
                // The one-time legacy→SE migration still matters (a keychain dump must stay
                // useless) — but it is maintenance, not launch work. Off-main, after unlock.
                Self.migrateLegacySeedWhenUnlocked(seed)
            } else {
                account = Account.generate(); usingTemporaryIdentity = true
            }
        case .foundEscrow(let seed):
            // The device-local seed is gone but the backup escrow came across: this is the SAME
            // account on a restored (usually new) phone. Adopt it — the restored state file, profile
            // and roster all belong to it — and re-wrap it into this device's Secure Enclave.
            if let restored = try? Account.fromSeed(seed: seed) {
                account = restored
                SharedSeed.write(seed)
                HavenLog.net("AccountStore: identity recovered from the device-backup escrow")
                Self.migrateLegacySeedWhenUnlocked(seed)   // saveSeed re-wraps + re-plants the escrow
                // The backup is as old as the backup: whatever my other devices saw since, ask them.
                if restoredToNewDevice { HistoryHandoff.shared.requestHistory(reason: "restored onto a new device") }
            } else {
                account = Account.generate(); usingTemporaryIdentity = true
            }
        case .notFound:
            // Genuinely a new install → make + save the first identity. (Only here do we write.)
            let fresh = Account.generate()
            Self.saveSeed(fresh.secretSeed())
            Self.archive(fresh.secretSeed())
            SharedSeed.write(fresh.secretSeed())
            account = fresh
            if restoredToNewDevice {
                // Restored WITHOUT an escrowed seed (backup predates it, or the user opted out). The
                // restored feed/profile/roster belong to an identity this phone no longer holds.
                // Don't pretend to be logged in as it: park its feed under its own id (a later
                // restore of that identity via transfer code picks it back up), drop its roster,
                // and send the user to welcome, where Restore / Link are offered.
                FeedStore.parkRestoredState()
                DeviceRosterManager.shared.stepDown()
                ProfileStore.shared.onboarded = false
            }
        case .lockedOrError, .seError:
            // Keychain not accessible yet (locked / errSecInteractionNotAllowed), OR the seed is
            // SE-wrapped but the Enclave couldn't unwrap it right now (.seError — SE key locked,
            // ciphertext present but key unreadable, decrypt transiently failed). In EITHER case a
            // real seed almost certainly exists. Generating + saving here would DESTROY the real
            // identity — the bug that flipped your old content to "not me". Use a throwaway and
            // reload the real seed once unlocked. Do NOT save.
            account = Account.generate(); usingTemporaryIdentity = true
        }
    }

    /// Flip this live store into seedless once `FeedStore`'s enrollment grant handler has persisted the
    /// anchors (it can't reach this instance directly, so it posts a notification).
    private func observeSeedlessAdoption() {
        NotificationCenter.default.addObserver(forName: Self.didAdoptSeedlessNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.seedless = true }
        }
    }

    /// Re-attempt loading the real seed (call when the app becomes active / keychain unlocks).
    func reloadIfTemporary() {
        let status = Self.loadSeedStatus()
        let seedOpt: Data?
        switch status { case .found(let d), .foundLegacy(let d), .foundEscrow(let d): seedOpt = d; default: seedOpt = nil }
        guard usingTemporaryIdentity, let seed = seedOpt,
              let restored = try? Account.fromSeed(seed: seed) else { return }
        account = restored
        usingTemporaryIdentity = false
        SharedSeed.write(seed)
        FeedStore.shared.reconfigure(seed: account.secretSeed(), liveStateIsIncoming: true)
    }

    /// Wipe the identity and create a new one ("start over"). The old identity is archived to
    /// the history first, so it can still be rolled back to.
    func reset() {
        PushManager.shared.unregisterAll(account: account)   // the old identity's device tokens leave the push relay
        Self.archive(account.secretSeed())
        Self.deleteSeed()
        let fresh = Account.generate()
        Self.saveSeed(fresh.secretSeed())
        SharedSeed.write(fresh.secretSeed())
        account = fresh
        ProfileStore.shared.reloadForCurrentIdentity()   // a fresh identity starts with its own blank profile
        // Tear down the old engine + its on-disk social state so the new identity starts genuinely
        // clean — otherwise it inherits the previous identity's contacts, circles, DMs and posts.
        // (A user "starting over" to escape a compromise must not stay wired to the old social graph.)
        FeedStore.shared.reconfigure(seed: fresh.secretSeed())
        _ = SharedInbox.drain()          // discard the old identity's queued sealed push envelopes
        SharedLockedCircles.write([]); SharedPushSenders.clear(); SharedCircleMembers.clear(); PushReplayGuard.clear()
        SpotlightIndex.clearAll()     // old circle ids are meaningless (and leaky) to the new identity
    }

    // MARK: - Multi-device: iCloud Keychain sync

    static var iCloudSyncEnabled: Bool { UserDefaults.standard.bool(forKey: syncDefaultsKey) }

    /// The existing master seed if the user already has an identity — never creates one.
    /// Used by App Intents so they act as *this* account without spinning up a new one.
    /// A SEEDLESS device (S4) has none: returning nil here is what makes every seed-holder-only path
    /// (authoring a roster, authorizing a device, sealing self-sync from the seed) correctly no-op.
    static func storedSeed() -> Data? { SeedlessState.isEnabled ? nil : loadSeed() }

    /// The node-id hex of the currently stored identity (empty if none/locked). Used to namespace
    /// per-identity data (the profile) so each identity keeps its own name/photo. On a seedless
    /// device the identity is the account PUBLIC bundle, so read the hex from there.
    static func currentNodeHex() -> String {
        if SeedlessState.isEnabled {
            let hex = AccountPublicStore.hex()
            if !hex.isEmpty { return hex }
        }
        seedCacheLock.lock()
        if let cachedNodeHex {
            seedCacheLock.unlock()
            return cachedNodeHex
        }
        seedCacheLock.unlock()
        guard let seed = loadSeed(), let acct = try? Account.fromSeed(seed: seed) else { return "" }
        let hex = acct.nodeIdHex()
        seedCacheLock.lock()
        cachedNodeHex = hex
        seedCacheLock.unlock()
        return hex
    }

    /// Posted after `adoptSeedless` persists the seedless anchors, so any live `AccountStore` flips its
    /// `@Published seedless` (the enrollment grant runs in `FeedStore`, which can't reach the instance).
    static let didAdoptSeedlessNotification = Notification.Name("haven.didAdoptSeedless")

    /// Adopt SEEDLESS mode after a completed enrollment grant (plan §5). Persists the account public
    /// bundle, sets the seedless flag, and drops the throwaway first-run account seed. The granted
    /// self-sync key + credential + roster wire are persisted by the caller (SelfSyncKeyStore /
    /// DeviceCredentialStore / SeedlessRosterStore). Never writes SharedSeed — a seedless device must
    /// not mirror a seed to the NSE. Static so `FeedStore`'s grant handler can call it directly.
    static func adoptSeedless(accountBundle: Data) {
        AccountPublicStore.save(accountBundle)
        SeedlessState.enable()
        deleteSeed()   // remove the throwaway account seed minted at first run — it isn't the account
        NotificationCenter.default.post(name: didAdoptSeedlessNotification, object: nil)
    }

    /// Turn iCloud Keychain identity sync on/off and re-store the seed accordingly.
    func setICloudSync(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.syncDefaultsKey)
        let seed = account.secretSeed()
        // (The active seed never syncs through iCloud Keychain — see `saveSeed`. This toggle only
        // moves the identity HISTORY archive; the device-backup escrow is `setBackupEscrow`.)
        SharedSeed.write(seed)
        // Migrate the recovery archive to match the new mode right away (SE-wrapped device-local
        // ⇄ plaintext synchronizable) so the toggle takes effect now, not on the next identity
        // change. `previousIdentities()` reads either form, so re-storing the current list is safe.
        Self.storeHistory(Self.previousIdentities())
    }

    // MARK: - Multi-device: transfer code / QR

    /// A one-time transfer code that encodes the master seed. Anyone holding it can
    /// become this identity — show it only to your own other device.
    /// A transfer/link code. Carries the seed AND the device's relay list so a freshly-linked device
    /// has a transport to bootstrap SelfSync from — without it the new device has the identity but no
    /// way to reach the shared mailbox/slots, so content never syncs (the "macOS detached from iPhone"
    /// bug). Falls back to the legacy seed-only form when there are no relays to share.
    private struct TransferPayload: Codable { let s: String; let r: [String] }

    func transferCode() -> String {
        let seedB64 = Self.base64url(account.secretSeed())
        let relays = RelayMailboxStore.shared.allRelays()
        guard !relays.isEmpty,
              let json = try? JSONEncoder().encode(TransferPayload(s: seedB64, r: relays)) else {
            return "haven-seed:" + seedB64
        }
        return "haven-link:" + Self.base64url(json)
    }

    /// Adopt an identity from a scanned/pasted transfer code. Returns false if invalid. Understands
    /// both the rich `haven-link:` form (seed + relays) and the legacy `haven-seed:` (seed only).
    @discardableResult
    func restore(fromTransferCode code: String) -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let seed: Data
        var bootstrapRelays: [String] = []
        if trimmed.hasPrefix("haven-link:") {
            let body = String(trimmed.dropFirst("haven-link:".count))
            guard let json = Self.base64urlDecode(body),
                  let payload = try? JSONDecoder().decode(TransferPayload.self, from: json),
                  let s = Self.base64urlDecode(payload.s), s.count == 32 else { return false }
            seed = s
            bootstrapRelays = payload.r
        } else if trimmed.hasPrefix("haven-seed:") {
            let body = String(trimmed.dropFirst("haven-seed:".count))
            guard let s = Self.base64urlDecode(body), s.count == 32 else { return false }
            seed = s
        } else {
            return false
        }
        guard let restored = try? Account.fromSeed(seed: seed) else { return false }
        Self.archive(account.secretSeed())   // keep the currently-active identity rollback-able first
        Self.saveSeed(seed)   // replaces every representation, escrow included
        SharedSeed.write(seed)
        account = restored
        // Load THIS identity's world, not whatever the previous identity left in the engine/state file.
        FeedStore.shared.reconfigure(seed: seed)
        // Joined an existing account: its history lives on my other devices — ask for all of it.
        HistoryHandoff.shared.requestHistory(reason: "linked by transfer code")
        _ = SharedInbox.drain()
        SharedLockedCircles.write([]); SharedPushSenders.clear(); SharedCircleMembers.clear(); PushReplayGuard.clear()
        SpotlightIndex.clearAll()
        // Seed a transport so SelfSync can immediately bootstrap (pull slots + mailbox).
        if !bootstrapRelays.isEmpty { RelayMailboxStore.shared.adoptBootstrapRelays(bootstrapRelays) }
        return true
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    private static func base64urlDecode(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b)
    }

    // MARK: - Keychain (Secure-Enclave-wrapped seed)
    //
    // The 32-byte master seed is never stored as readable bytes on a device that has a Secure
    // Enclave. Instead:
    //   • A P-256 key is generated *inside* the Secure Enclave (the private key never leaves it).
    //   • The seed is encrypted to that key's public half (ECIES X9.63 SHA-256 AES-GCM) and only
    //     the ciphertext blob lives in the Keychain.
    //   • On load the ciphertext is handed to the Enclave to decrypt; an attacker with a raw
    //     Keychain dump but no Enclave gets nothing.
    // Devices without an Enclave (the Simulator, very old hardware) fall back to the previous
    // plaintext-keychain item, kept byte-for-byte compatible so existing users aren't disturbed.
    //
    // The seed is ALWAYS NON-synchronizable in every representation (the device-backup escrow below
    // is migratable, but only moves with a whole restored backup). iCloud Keychain SYNC must never
    // carry the identity — a syncable seed let a fresh install on one device
    // roll another device's identity. Cross-device is only ever via an explicit, user-confirmed
    // transfer code. (SE-wrapped blobs are inherently device-bound: the Enclave key can't sync.)

    nonisolated private static let wrappedSeedKey = "account-master-seed-se"            // ciphertext blob
    /// App-only Secure-Enclave key (default access group → unreachable by the NSE) that wraps the
    /// authoritative seed and the device-local recovery archive.
    nonisolated private static let seedBox = SecureEnclaveBox(tag: "com.blaineam.kith.seed-se-key")

    /// Generic-password blobs live in the **data-protection keychain** (entitlement-governed → a single
    /// implicit grant for the app, no repeated "X wants to use your keychain" prompts on macOS) rather
    /// than the legacy file keychain. Reads fall back to the legacy keychain and migrate forward, so a
    /// pre-migration seed is never mistaken for "no identity". (SE keys are token-backed and unaffected.)
    ///
    /// QA stub exception: the stub never touches the legacy keychain AT ALL — not even the fallback
    /// read probes or the both-domain deletes. Its binary is re-signed every QA build, so any legacy
    /// item access re-prompts, and its items are QA fixtures with nothing to migrate. See
    /// `SecureEnclaveBox.dataProtectionKeychainOnly`; `keychainDomains` below gates the delete loops.
    nonisolated private static var keychainDomains: [Bool] {
        SecureEnclaveBox.dataProtectionKeychainOnly ? [true] : [true, false]
    }

    nonisolated private static func baseQuery(dataProtection: Bool = true) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: seedKey,
        ]
        if dataProtection { q[kSecUseDataProtectionKeychain as String] = true }
        return q
    }

    /// Keychain query for the SE-wrapped ciphertext blob (a generic-password item, distinct
    /// account from the legacy plaintext seed so the two can coexist during migration).
    nonisolated private static func wrappedQuery(dataProtection: Bool = true) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: wrappedSeedKey,
        ]
        if dataProtection { q[kSecUseDataProtectionKeychain as String] = true }
        return q
    }

    /// Main-queue-only holder for a one-shot observer's token. A class, so the observer block can
    /// read what `addObserver` returned AFTER the block was created — assigning a captured local
    /// `var` after the capture is what Swift 6 rejects ("mutated after capture by sendable closure").
    private final class ObserverSlot: @unchecked Sendable { var token: NSObjectProtocol? }

    /// Persist the seed. Prefers Secure-Enclave wrapping; falls back to a device-local plaintext
    /// item only when no Enclave is available. Always clears the *other* representation first so a
    /// migrated user never leaves a stale plaintext copy behind.
    /// One-time legacy→Secure-Enclave migration, OFF the launch path. Utility queue; a locked
    /// launch waits for the protected-data notification instead of stalling securityd. Idempotent —
    /// saveSeed clears the other representations, and re-wrapping the same 32 bytes is harmless.
    /// Also clears the legacy NON-data-protection item, which the old inline hop handled.
    private static func migrateLegacySeedWhenUnlocked(_ seed: Data) {
        // saveSeed → deleteSeed clears BOTH keychain domains (DP + legacy) before wrapping, so a
        // single call retires every plaintext representation.
        whenUnlocked { saveSeed(seed) }
    }

    /// Plant the device-backup escrow for an install that predates it. A read, then (once) a write —
    /// both off the launch path, same discipline as the legacy migration.
    private static func ensureBackupEscrowWhenUnlocked(_ seed: Data) {
        guard backupEscrowEnabled else { return }
        whenUnlocked {
            if case .notFound = loadBackupEscrow() { storeBackupEscrow(seed) }
        }
    }

    /// Run keychain maintenance on a utility queue once protected data is available.
    private static func whenUnlocked(_ work: @escaping @Sendable () -> Void) {
        // A @Sendable closure, not a nested func: a nested func inherits this method's main-actor
        // isolation, which the protected-data observer below (a Sendable block) cannot call.
        let run: @Sendable () -> Void = { DispatchQueue.global(qos: .utility).async { work() } }
        #if canImport(UIKit)
        DispatchQueue.main.async {
            if UIApplication.shared.isProtectedDataAvailable {
                run()
            } else {
                let slot = ObserverSlot()
                slot.token = NotificationCenter.default.addObserver(
                    forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                    object: nil, queue: .main
                ) { _ in
                    if let token = slot.token { NotificationCenter.default.removeObserver(token) }
                    run()
                }
            }
        }
        #else
        run()
        #endif
    }

    // NONISOLATED on purpose (and everything it reaches): `migrateLegacySeedWhenUnlocked` runs this
    // on a utility queue — a keychain write on a locked device parks in securityd (see init) — and
    // the class-level @MainActor made that an isolation violation. These are pure keychain /
    // Secure-Enclave helpers plus the NSLock-guarded seed cache; none touch main-actor state.
    nonisolated private static func saveSeed(_ data: Data) {
        invalidateSeedCache()
        #if DEBUG
        if seedInDefaults {
            UserDefaults.standard.set(data.base64EncodedString(), forKey: ephemeralSeedKey)
            return
        }
        #endif
        // The escrow is replaced in place (never deleted first): on the restore path it is the ONLY
        // copy of the seed until the Enclave wrap below lands.
        if backupEscrowEnabled { storeBackupEscrow(data) } else { deleteBackupEscrow() }
        deleteSeed(includingEscrow: false)
        if wrapAndStore(data) { return }   // Secure-Enclave path (device hardware).
        // Fallback: no Secure Enclave (Simulator / unsupported) → plaintext, device-local only.
        var query = baseQuery()
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecAttrSynchronizable as String] = kCFBooleanFalse!
        SecItemAdd(query as CFDictionary, nil)
    }

    // Session cache for the unwrapped seed + derived node hex. Every load was a Secure-Enclave
    // ECIES unwrap — a synchronous XPC round-trip to the SEP — and hot paths call these
    // constantly (RelayClients' self-dial guard per relay per circle per poll, seed-holder
    // gates per sync tick): a b350 beachball sample had the MAIN thread spending 27% of its
    // time inside SecKeyECIES. The seed already lives in the engine's memory for the process
    // lifetime, so caching the successful load adds no new exposure class. Only `.found` is
    // cached — locked/SE-error keep retrying so a pre-first-unlock launch still heals — and
    // every seed mutation invalidates.
    nonisolated private static let seedCacheLock = NSLock()
    nonisolated(unsafe) private static var cachedSeed: Data?       // guarded by seedCacheLock
    nonisolated(unsafe) private static var cachedNodeHex: String?  // guarded by seedCacheLock
    nonisolated private static func invalidateSeedCache() {
        seedCacheLock.lock(); defer { seedCacheLock.unlock() }
        cachedSeed = nil
        cachedNodeHex = nil
    }

    /// The seed `FeedStore` boots from when the Keychain holds none.
    nonisolated static let ephemeralSeedKey = "haven.ephemeralSeed.v1"

    private static func loadSeed() -> Data? {
        seedCacheLock.lock()
        if let cachedSeed {
            seedCacheLock.unlock()
            return cachedSeed
        }
        seedCacheLock.unlock()
        let st = loadSeedStatus()
        if case .foundLegacy(let d) = st {
            seedCacheLock.lock(); cachedSeed = d; seedCacheLock.unlock()
            return d
        }
        if case .foundEscrow(let d) = st {
            seedCacheLock.lock(); cachedSeed = d; seedCacheLock.unlock()
            return d
        }
        if case .found(let d) = st {
            seedCacheLock.lock()
            cachedSeed = d
            seedCacheLock.unlock()
            return d
        }
        return nil
    }

    #if DEBUG
    /// The e2e driver sets this on the copy of the stub it re-signs ad hoc for the QA guest. That
    /// copy has no Keychain, and without one it made up two identities (this store's and the
    /// engine's), so its invite links and incoming friend requests silently did not work.
    nonisolated private static let seedInDefaults =
        Bundle.main.object(forInfoDictionaryKey: "HavenQASeedInDefaults") as? Bool == true
    #endif

    /// The load result must distinguish four cases so the init never wipes a real identity:
    ///   • `.found`        — seed is present and readable now.
    ///   • `.notFound`     — genuinely no seed (new install) → the only case allowed to generate.
    ///   • `.lockedOrError`— Keychain unreadable right now (locked / errSecInteractionNotAllowed).
    ///   • `.seError`      — an SE-wrapped seed exists but the Enclave couldn't unwrap it this
    ///                       launch (key locked, key missing, or decrypt failed). A real seed
    ///                       exists; treat exactly like `.lockedOrError` — temp identity, retry.
    private enum SeedStatus {
        /// From the Secure-Enclave-wrapped item — the steady state. Nothing to migrate; a launch in
        /// this state must perform ZERO keychain writes.
        case found(Data)
        /// From a LEGACY plaintext / synchronizable item. Needs the one-time SE migration — a
        /// keychain WRITE, which must never run inline on the launch path (see init for the crash).
        case foundLegacy(Data)
        /// Only the device-BACKUP escrow is present (a restore onto a new device dropped the
        /// device-local copies). Adopt it and re-wrap — a write, so off the launch path too.
        case foundEscrow(Data)
        case notFound, lockedOrError, seError
    }

    private static func loadSeedStatus() -> SeedStatus {
        #if DEBUG
        if seedInDefaults {
            let stored = UserDefaults.standard.string(forKey: ephemeralSeedKey).flatMap { Data(base64Encoded: $0) }
            if let stored, stored.count == 32 { return .found(stored) }
            return .notFound
        }
        #endif
        // 1. Secure-Enclave-wrapped seed takes precedence over any legacy plaintext copy.
        switch loadWrappedBlob() {
        case .found(let cipher):
            switch seedBox.open(cipher) {
            case .ok(let seed) where seed.count == 32:
                return .found(seed)
            case .ok:
                return .seError       // decrypted but wrong size — corrupt; never "new user".
            case .locked:
                return .lockedOrError // SE key present but locked — transient, retry on unlock.
            case .missingKey, .failed:
                // Ciphertext present but the Enclave key is gone or the decrypt failed. A real
                // identity exists; regenerating here would destroy it. The escrow holds the same
                // seed (every saveSeed writes both) — e.g. an encrypted backup restored to the SAME
                // phone brings the ciphertext back but not the Enclave key. Otherwise transient.
                if case .found(let seed) = loadBackupEscrow() { return .foundEscrow(seed) }
                return .seError
            }
        case .locked:
            return .lockedOrError
        case .notFound:
            break   // no wrapped seed → fall through to the legacy plaintext item.
        }

        // 2. Legacy / fallback plaintext seed (pre-migration users, or Simulator/no-SE devices).
        func readPlain(dataProtection: Bool) -> (OSStatus, Data?) {
            var query = baseQuery(dataProtection: dataProtection)
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            return (SecItemCopyMatching(query as CFDictionary, &item), item as? Data)
        }
        let (dpStatus, dpData) = readPlain(dataProtection: true)
        if dpStatus == errSecSuccess { return dpData.map { .foundLegacy($0) } ?? .lockedOrError }
        if dpStatus != errSecItemNotFound { return .lockedOrError }
        // QA stub: absent in the DP keychain IS absent — a legacy probe would prompt on rebuild.
        if SecureEnclaveBox.dataProtectionKeychainOnly { return escrowOrNotFound() }
        let (legStatus, legData) = readPlain(dataProtection: false)
        switch legStatus {
        case errSecSuccess:
            guard let d = legData else { return .lockedOrError }
            // Load only. This used to SecItemAdd the DP copy (and delete the legacy one) INLINE —
            // a keychain write on whatever thread asked for the seed, launch included. The deferred
            // migrator owns that hop now; a load must never write.
            return .foundLegacy(d)
        case errSecItemNotFound: return escrowOrNotFound()
        default: return .lockedOrError   // errSecInteractionNotAllowed, etc. — don't clobber
        }
    }

    /// Last stop before "genuinely new install": the device-backup escrow.
    private static func escrowOrNotFound() -> SeedStatus {
        switch loadBackupEscrow() {
        case .found(let seed): return .foundEscrow(seed)
        case .locked: return .lockedOrError
        case .notFound: return .notFound
        }
    }

    /// Deletes both seed representations (the SE-wrapped ciphertext and any plaintext copy). The
    /// Secure-Enclave private key itself is intentionally LEFT in place: it holds no identity (it
    /// only wraps the seed) and is reused for the next `saveSeed`, avoiding needless key churn.
    nonisolated private static func deleteSeed(includingEscrow: Bool = true) {
        invalidateSeedCache()
        // Clear both the data-protection AND legacy keychains so neither representation lingers
        // (stub: DP only — see keychainDomains).
        for dp in keychainDomains {
            var query = baseQuery(dataProtection: dp)
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny   // delete either variant
            SecItemDelete(query as CFDictionary)
            var wrapped = wrappedQuery(dataProtection: dp)
            wrapped[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
            SecItemDelete(wrapped as CFDictionary)
        }
        if includingEscrow { deleteBackupEscrow() }
    }

    // MARK: - Secure Enclave wrapping

    private enum BlobStatus { case found(Data), notFound, locked }

    /// Read the SE-wrapped ciphertext blob, distinguishing absent from locked (same discipline as
    /// the seed itself — a locked read must never look like "no blob").
    private static func loadWrappedBlob() -> BlobStatus {
        func read(dataProtection: Bool) -> (OSStatus, Data?) {
            var q = wrappedQuery(dataProtection: dataProtection)
            q[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            return (SecItemCopyMatching(q as CFDictionary, &item), item as? Data)
        }
        // Prefer the data-protection keychain.
        let (dpStatus, dpData) = read(dataProtection: true)
        if dpStatus == errSecSuccess { return dpData.map { .found($0) } ?? .locked }
        if dpStatus != errSecItemNotFound { return .locked }   // locked/error → never "absent"
        // QA stub: absent in the DP keychain IS absent — a legacy probe would prompt on rebuild.
        if SecureEnclaveBox.dataProtectionKeychainOnly { return .notFound }
        // Absent in the DP keychain → check the legacy keychain and migrate it forward if present.
        let (legStatus, legData) = read(dataProtection: false)
        switch legStatus {
        case errSecSuccess:
            guard let d = legData else { return .locked }
            var add = wrappedQuery(dataProtection: true)
            add[kSecValueData as String] = d
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrSynchronizable as String] = kCFBooleanFalse!
            let s = SecItemAdd(add as CFDictionary, nil)
            if s == errSecSuccess || s == errSecDuplicateItem {
                var del = wrappedQuery(dataProtection: false)   // only drop legacy AFTER the DP copy lands
                del[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
                SecItemDelete(del as CFDictionary)
            }
            return .found(d)
        case errSecItemNotFound: return .notFound
        default: return .locked
        }
    }

    /// Encrypt the seed to the Secure-Enclave key and persist the ciphertext blob (device-local,
    /// non-synchronizable). Returns false on any SE unavailability so `saveSeed` falls back to a
    /// plaintext item (Simulator / no-Enclave hardware only).
    nonisolated private static func wrapAndStore(_ seed: Data) -> Bool {
        guard let cipher = seedBox.seal(seed) else { return false }
        var add = wrappedQuery()
        add[kSecValueData as String] = cipher
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrSynchronizable as String] = kCFBooleanFalse!
        let status = SecItemAdd(add as CFDictionary, nil)
        return status == errSecSuccess || status == errSecDuplicateItem
    }

    // MARK: - Device-backup escrow (moving to a new phone)
    //
    // The authoritative seed above is Secure-Enclave-wrapped and `ThisDeviceOnly`, so it can never
    // leave this phone — which also meant an iCloud / Finder restore onto a NEW iPhone arrived with
    // no identity at all. The escrow is a second copy made for exactly that move:
    //
    //   • `kSecAttrAccessibleAfterFirstUnlock` (NOT ThisDeviceOnly) → it rides an iCloud backup, an
    //     ENCRYPTED Finder backup, and Quick Start device-to-device migration. An UNENCRYPTED Finder
    //     backup cannot restore it to another device (Apple wraps those items to this device's key).
    //   • NON-synchronizable → it never enters live iCloud Keychain sync, so it can't do what the old
    //     synced seed did (a fresh install on one device rolling another device's identity). It only
    //     moves when a whole backup is restored.
    //   • Plaintext inside the keychain item (an Enclave key can't travel). Its protection is the
    //     keychain's own data-protection class plus the backup's encryption — Advanced Data
    //     Protection makes the iCloud path end-to-end. The trade vs. SE-only: a forensic keychain
    //     extraction of an unlocked device now yields the seed. On by default; Settings can opt out.

    nonisolated private static let escrowKey = "account-master-seed-backup"
    nonisolated private static let escrowDisabledKey = "haven.identityBackupEscrow.disabled"
    nonisolated static var backupEscrowEnabled: Bool { !UserDefaults.standard.bool(forKey: escrowDisabledKey) }

    nonisolated private static func escrowQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: escrowKey, kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: kCFBooleanFalse!]
    }

    nonisolated private static func loadBackupEscrow() -> BlobStatus {
        var q = escrowQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &item) {
        case errSecSuccess:
            guard let d = item as? Data, d.count == 32 else { return .locked }   // present ≠ absent
            return .found(d)
        case errSecItemNotFound: return .notFound
        default: return .locked
        }
    }

    /// Update-or-add, so a failed write never leaves the escrow missing.
    nonisolated private static func storeBackupEscrow(_ seed: Data) {
        let attrs: [String: Any] = [kSecValueData as String: seed,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        let status = SecItemUpdate(escrowQuery() as CFDictionary, attrs as CFDictionary)
        guard status == errSecItemNotFound else { return }
        var add = escrowQuery()
        for (k, v) in attrs { add[k] = v }
        SecItemAdd(add as CFDictionary, nil)
    }

    nonisolated private static func deleteBackupEscrow() {
        SecItemDelete(escrowQuery() as CFDictionary)
    }

    /// Settings: keep (default) or drop the device-backup escrow of the ACTIVE identity.
    func setBackupEscrow(_ on: Bool) {
        UserDefaults.standard.set(!on, forKey: Self.escrowDisabledKey)
        let seed = account.secretSeed()
        guard !seedless, !usingTemporaryIdentity else { return }
        DispatchQueue.global(qos: .utility).async {
            if on { Self.storeBackupEscrow(seed) } else { Self.deleteBackupEscrow() }
            // The state + media backup exclusion and the state key's class follow the escrow.
            StateVault.applyBackupPolicy()
        }
    }

    // MARK: - Recoverable identity history (for rolling back a changed identity)

    private static let historyKey = "account-identity-history"
    private static func historyQuery(dataProtection: Bool = true) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service, kSecAttrAccount as String: historyKey]
        if dataProtection { q[kSecUseDataProtectionKeychain as String] = true }
        return q
    }

    /// Append a seed to the identity history (newest first, deduped, capped at 12). The history is
    /// a *recovery archive* of past identities, never the active one.
    ///
    /// At-rest protection mirrors the active seed: when the archive is device-local (the default)
    /// it is **Secure-Enclave-wrapped** so a Keychain dump reveals no past seeds either. The one
    /// case it can't be SE-wrapped is the opt-in iCloud-synced archive — an Enclave key is
    /// physically device-bound, so cross-device recovery requires the bytes to travel; there it
    /// stays synchronizable plaintext, protected by Apple's end-to-end iCloud Keychain. (The
    /// Simulator / no-Enclave hardware also takes the plaintext path.)
    static func archive(_ seed: Data) {
        let b64 = seed.base64EncodedString()
        var hist = previousIdentities()
        hist.removeAll { $0 == b64 }
        hist.insert(b64, at: 0)
        if hist.count > 12 { hist = Array(hist.prefix(12)) }
        storeHistory(hist)
    }

    /// Re-write the history list in whichever at-rest representation matches the *current*
    /// `iCloudSyncEnabled` setting: SE-wrapped device-local, or plaintext synchronizable. Used by
    /// `archive()` and by `setICloudSync` so a sync-toggle migrates the archive immediately rather
    /// than waiting for the next identity change.
    private static func storeHistory(_ hist: [String]) {
        guard let json = try? JSONEncoder().encode(hist) else { return }
        for dp in keychainDomains {   // clear both keychains so no stale legacy archive lingers (stub: DP only)
            var del = historyQuery(dataProtection: dp); del[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
            SecItemDelete(del as CFDictionary)
        }

        let synced = iCloudSyncEnabled
        var add = historyQuery()
        if !synced, let sealed = seedBox.seal(json) {
            // Device-local → Secure-Enclave-wrapped, same as the live seed.
            add[kSecValueData as String] = sealed
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrSynchronizable as String] = kCFBooleanFalse!
        } else {
            // iCloud-synced recovery archive (opt-in), or no Enclave → plaintext is unavoidable.
            add[kSecValueData as String] = json
            add[kSecAttrAccessible as String] = synced ? kSecAttrAccessibleAfterFirstUnlock
                                                       : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrSynchronizable as String] = synced ? kCFBooleanTrue! : kCFBooleanFalse!
        }
        SecItemAdd(add as CFDictionary, nil)
    }

    /// Past identities (base64 seeds), newest first. Transparently reads both representations: a
    /// SE-wrapped device-local archive (unwrapped via `seedBox`) and a plaintext/synced JSON
    /// archive. Legacy plaintext archives are upgraded to SE-wrapped by the next `archive()` call.
    static func previousIdentities() -> [String] {
        func read(dataProtection: Bool) -> Data? {
            var q = historyQuery(dataProtection: dataProtection)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            q[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
            var item: CFTypeRef?
            return SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess ? item as? Data : nil
        }
        // DP keychain (covers synced + migrated archives) first, then the legacy keychain — the next
        // archive()/storeHistory writes it back to DP, so this only needs to keep recovery working.
        // (Stub: DP only — a legacy probe prompts on every rebuilt binary.)
        guard let d = read(dataProtection: true)
            ?? (SecureEnclaveBox.dataProtectionKeychainOnly ? nil : read(dataProtection: false)) else { return [] }
        // Plaintext/synced JSON decodes directly; otherwise it's an SE-wrapped blob to open first.
        if let arr = try? JSONDecoder().decode([String].self, from: d) { return arr }
        if case .ok(let json) = seedBox.open(d),
           let arr = try? JSONDecoder().decode([String].self, from: json) { return arr }
        return []
    }

    // MARK: - Identity roster (switch between identities you've used)

    /// One entry in the identity switcher: the seed (base64), its node id, a friendly label, and
    /// whether it's the one currently in use.
    struct IdentitySummary: Identifiable {
        let seedB64: String
        let nodeHex: String
        let name: String
        let isCurrent: Bool
        var id: String { seedB64 }
    }

    /// Friendly labels for identities, keyed by node-id hex (the seed history only stores raw
    /// seeds). The current identity's label tracks the profile name; past ones keep what they were
    /// last called. Stored locally — the seeds themselves sync via iCloud Keychain when enabled.
    private static let labelsKey = "haven.identity.labels"
    static func identityLabels() -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: labelsKey) as? [String: String]) ?? [:]
    }
    static func setIdentityLabel(_ name: String, forNodeHex hex: String) {
        guard !hex.isEmpty, !name.isEmpty else { return }
        var m = identityLabels(); m[hex] = name
        UserDefaults.standard.set(m, forKey: labelsKey)
    }

    /// The full roster: the active identity first, then every past identity (deduped), each labeled.
    func roster() -> [IdentitySummary] {
        let labels = Self.identityLabels()
        func label(_ hex: String) -> String {
            if let n = labels[hex], !n.isEmpty { return n }
            return "Identity " + String(hex.prefix(6))
        }
        let currentB64 = account.secretSeed().base64EncodedString()
        let currentHex = account.nodeIdHex()
        let profileName = ProfileStore.shared.displayName
        let currentName = profileName.isEmpty ? label(currentHex) : profileName
        var out = [IdentitySummary(seedB64: currentB64, nodeHex: currentHex, name: currentName, isCurrent: true)]
        var seen: Set<String> = [currentB64]
        for b64 in Self.previousIdentities() where !seen.contains(b64) {
            seen.insert(b64)
            guard let seed = Data(base64Encoded: b64), seed.count == 32,
                  let acct = try? Account.fromSeed(seed: seed) else { continue }
            out.append(IdentitySummary(seedB64: b64, nodeHex: acct.nodeIdHex(),
                                       name: label(acct.nodeIdHex()), isCurrent: false))
        }
        return out
    }

    /// Remember the active identity's current display name so it stays labeled after switching away.
    func rememberCurrentLabel() {
        Self.setIdentityLabel(ProfileStore.shared.displayName, forNodeHex: account.nodeIdHex())
    }

    /// Switch to a roster identity by its seed. Archives the current one first so it stays in the
    /// roster to switch back to. Returns false on a bad seed.
    @discardableResult
    func switchToIdentity(seedB64: String) -> Bool {
        rememberCurrentLabel()
        return restoreIdentity(seedB64)
    }

    /// Roll back to a previous identity from the history (current one is archived first).
    @discardableResult
    func restoreIdentity(_ b64: String) -> Bool {
        guard let seed = Data(base64Encoded: b64), seed.count == 32,
              let restored = try? Account.fromSeed(seed: seed) else { return false }
        Self.archive(account.secretSeed())
        Self.saveSeed(seed)
        SharedSeed.write(seed)
        account = restored
        FeedStore.shared.reconfigure(seed: account.secretSeed())
        ProfileStore.shared.reloadForCurrentIdentity()   // load this identity's own name/photo/bio
        return true
    }

    /// Forget a stored (non-active) identity: drop its seed from the recovery archive and its label.
    /// The active identity can't be deleted here — switch away first, or use `factoryReset()`.
    @discardableResult
    func deleteIdentity(seedB64: String) -> Bool {
        guard seedB64 != account.secretSeed().base64EncodedString() else { return false }
        var hist = Self.previousIdentities()
        let before = hist.count
        hist.removeAll { $0 == seedB64 }
        guard hist.count != before else { return false }
        Self.storeHistory(hist)
        if let seed = Data(base64Encoded: seedB64), let acct = try? Account.fromSeed(seed: seed) {
            var m = Self.identityLabels(); m[acct.nodeIdHex()] = nil
            UserDefaults.standard.set(m, forKey: Self.labelsKey)
        }
        return true
    }

    /// Factory reset: erase EVERYTHING — the active identity, every archived/recoverable identity
    /// (local + iCloud-synced), all labels, locked circles, queued push, and all social state — then
    /// start fresh with a single blank identity. Unlike `reset()`, nothing here is recoverable.
    func factoryReset() {
        PushManager.shared.unregisterAll(account: account)   // sign with the key while it still exists
        Self.deleteSeed()
        var delHist = Self.historyQuery()
        delHist[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        SecItemDelete(delHist as CFDictionary)

        // Sweep EVERY persisted Haven preference so no screen keeps stale state (blocked list, circle
        // settings, hidden posts, contacts, relay/S3 config, photo-album links, last-heard, scheduled
        // posts, camera prefs, onboarding flags — all of it). A previous reset only cleared the seed +
        // a couple of keys, so half the app stayed populated.
        let d = UserDefaults.standard
        for key in d.dictionaryRepresentation().keys where key.hasPrefix("haven.") { d.removeObject(forKey: key) }
        SpilledDefaults.shared.removeAll()   // the per-media maps that moved out of UserDefaults
        PersonalStores.removeAll()           // and the lists that moved into sealed files
        SharedLockedCircles.write([]); SharedPushSenders.clear(); SharedCircleMembers.clear(); PushReplayGuard.clear()
        SpotlightIndex.clearAll()
        _ = SharedInbox.drain()
        #if os(iOS)
        // Conversation names we donated to the system's share-sheet suggestions live OUTSIDE the
        // UserDefaults sweep above — a reset that leaves them behind leaves the old account's
        // friends listed in every app's share sheet.
        ShareSuggestions.forgetAll()
        ShareSuggestions.forgetDestinations()
        CarPlayBridge.shared.wipe()
        #endif

        // Reset the in-memory singletons too, so the LIVE UI reverts now (not just after a relaunch).
        ConnectionsStore.shared.wipe()
        HeldPostStore.shared.wipe()
        PostOutbox.shared.wipe()
        RecoverDetails.shared.wipe()
        HeldAlertStore.shared.wipe()
        ScheduledStore.shared.wipe()
        ActivityStore.shared.wipe()
        ContactsStore.shared.wipe()
        CircleSettingsStore.shared.wipe()
        RelayNudgeStore.shared.wipe()
        PhotoNudgeStore.shared.wipe()
        HiddenStore.shared.wipe()
        DMReadStore.shared.wipe()
        EmojiStore.shared.wipe()
        CustomEmojiStore.shared.wipe()
        RelayEmojiPacks.shared.wipe()
        MyGifsStore.shared.wipe()
        AnimatedImageCache.shared.clear()
        MediaStore.shared.clearMemoryCache()
        DeviceRosterManager.shared.stepDown()
        DeviceCredentialStore.clear()
        // Seedless (S4) secrets + flag: clear them so a factory reset genuinely leaves nothing behind
        // and the fresh identity below is a real seeded account, not a stranded seedless shell.
        AccountPublicStore.clear()
        SelfSyncKeyStore.clear()
        SeedlessState.disable()
        seedless = false
        Self.deleteAllOnDiskMedia()

        // Back to a single blank identity AND the welcome/setup flow.
        let fresh = Account.generate()
        Self.saveSeed(fresh.secretSeed())
        SharedSeed.write(fresh.secretSeed())
        account = fresh
        ProfileStore.shared.reloadForCurrentIdentity()
        FeedStore.shared.reconfigure(seed: fresh.secretSeed())
        FeedStore.shared.discardRetiredEngineWrites()
        HistoryHandoff.shared.reset()
        LostHistory.forget()
        MediaSweepGuard.forget()   // no media left to protect
        FeedStore.deleteAllShelvedState()   // every identity's shelved feed, incl. the one just shelved
        ProfileStore.shared.onboarded = false   // ← drops the user back on the welcome screen, fresh-install style
    }

    /// Delete every on-disk media file + cached avatar so a factory reset leaves nothing behind.
    private static func deleteAllOnDiskMedia() {
        let fm = FileManager.default
        guard let appSup = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        try? fm.removeItem(at: appSup.appendingPathComponent("haven-media", isDirectory: true))
        HeldMediaIndex.shared.removeAll()   // nothing it remembers is on disk any more
        if let items = try? fm.contentsOfDirectory(at: appSup, includingPropertiesForKeys: nil) {
            for u in items where u.lastPathComponent.hasPrefix("haven-avatar") { try? fm.removeItem(at: u) }
        }
    }
}

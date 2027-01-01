import Foundation
import Security

/// The Keychain home of the engine-state sealing key (32 random bytes). App-only: no extension
/// reads the state file, so the key lives in the app's own access group, never the shared one.
/// Never synchronized. Its accessibility follows `BackupPolicy` (see there for why).
struct StateKeyKeychain: StateKeyStoring {
    private static let service = "com.blaineam.kith"
    private static let account = "haven.engine-state-key.v1"

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: kCFBooleanFalse!]
    }

    static func accessibilityForCurrentPolicy(escrowEnabled: Bool = AccountStore.backupEscrowEnabled) -> CFString {
        accessibility(migrates: BackupPolicy.stateKeyMigrates(escrowEnabled: escrowEnabled))
    }

    private static func accessibility(migrates: Bool) -> CFString {
        migrates ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    }

    func read() -> StateKeyRead {
        var q = Self.query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &item) {
        case errSecSuccess:
            guard let d = item as? Data, d.count == 32 else { return .unavailable }   // present ≠ absent
            return .found(d)
        case errSecItemNotFound: return .notFound
        #if DEBUG
        case errSecMissingEntitlement: return Self.debugUnsignedRead()
        #endif
        default: return .unavailable
        }
    }

    #if DEBUG
    // Unsigned developer / test-host builds have no Keychain at all (errSecMissingEntitlement). They
    // keep the key in their own defaults so the state still round-trips; release builds never do.
    private static let debugDefaultsKey = "haven.debug.unsignedStateKey"
    private static func debugUnsignedRead() -> StateKeyRead {
        guard let d = UserDefaults.standard.data(forKey: debugDefaultsKey) else { return .notFound }
        return d.count == 32 ? .found(d) : .unavailable
    }
    #endif

    func create(_ key: Data) -> Bool {
        #if DEBUG
        var probe = Self.query()
        probe[kSecMatchLimit as String] = kSecMatchLimitOne
        if SecItemCopyMatching(probe as CFDictionary, nil) == errSecMissingEntitlement {
            UserDefaults.standard.set(key, forKey: Self.debugDefaultsKey)
            return true
        }
        #endif
        var add = Self.query()
        add[kSecValueData as String] = key
        add[kSecAttrAccessible as String] = Self.accessibility(migrates: BackupPolicy.stateKeyMigrates(
            escrowEnabled: AccountStore.backupEscrowEnabled))
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    /// Re-class the existing key when the backup escrow setting changes (never re-keys).
    static func updateAccessibility(escrowEnabled: Bool) {
        let attrs = [kSecAttrAccessible as String: accessibility(migrates: BackupPolicy.stateKeyMigrates(escrowEnabled: escrowEnabled))]
        SecItemUpdate(query() as CFDictionary, attrs as CFDictionary)
    }

    /// Factory reset only: the state it sealed is deleted in the same breath.
    static func delete() { SecItemDelete(query() as CFDictionary) }
}

/// The {sealedOnce, generation} record next to the sealing key: the last generation this device wrote
/// into the live state file, so an older file (rollback) or a plaintext one (downgrade) is refused.
/// Same accessibility as the key, never synchronized.
struct StateGenerationKeychain: StateGenerationStoring {
    private static let service = "com.blaineam.kith"
    private static let account = "haven.engine-state-gen.v1"
    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: kCFBooleanFalse!]
    }
    private struct Record: Codable { var sealedOnce: Bool; var generation: UInt64 }

    func read() -> StateGenerationRead {
        var q = Self.query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &item) {
        case errSecSuccess:
            guard let d = item as? Data, let r = try? JSONDecoder().decode(Record.self, from: d) else { return .unavailable }
            return .found(sealedOnce: r.sealedOnce, generation: r.generation)
        case errSecItemNotFound: return .notFound
        #if DEBUG
        case errSecMissingEntitlement: return .notFound   // unsigned dev builds have no Keychain: no anti-rollback there
        #endif
        default: return .unavailable
        }
    }

    func write(sealedOnce: Bool, generation: UInt64) -> Bool {
        guard let data = try? JSONEncoder().encode(Record(sealedOnce: sealedOnce, generation: generation)) else { return false }
        let accessible = StateKeyKeychain.accessibilityForCurrentPolicy()
        let upd = SecItemUpdate(Self.query() as CFDictionary,
                                [kSecValueData as String: data, kSecAttrAccessible as String: accessible] as CFDictionary)
        if upd == errSecSuccess { return true }
        var add = Self.query()
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = accessible
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func updateAccessibility(escrowEnabled: Bool) {
        let attrs = [kSecAttrAccessible as String: StateKeyKeychain.accessibilityForCurrentPolicy(escrowEnabled: escrowEnabled)]
        SecItemUpdate(query() as CFDictionary, attrs as CFDictionary)
    }

    /// Factory reset: the state it guarded is deleted in the same breath.
    static func delete() { SecItemDelete(query() as CFDictionary) }
}

/// The app's single `StateAtRest`, wired to the core's sealing (`sealState` / `openState` /
/// `stateIsSealed`) and the Keychain key, re-applying the backup policy to every file it writes.
enum StateVault {
    static let shared: StateAtRest = {
        let vault = StateAtRest(
            sealer: StateSealer(
                seal: { key, plain in try sealState(key: key, plaintext: plain) },
                open: { key, sealed in openState(key: key, bytes: sealed) },
                isSealed: { stateIsSealed(bytes: $0) },
                sealGen: { key, plain, gen in try sealStateGen(key: key, plaintext: plain, generation: gen) },
                openGen: { key, sealed in openStateGen(key: key, bytes: sealed).map { ($0.generation, $0.plaintext) } },
                check: { sealed, opened, stored, once in
                    stateLoadCheck(fileIsSealed: sealed, openedGeneration: opened, storedGeneration: stored, sealedOnce: once)
                }),
            keys: StateKeyKeychain())
        vault.generations = StateGenerationKeychain()
        vault.afterWrite = { url in
            // Sealed by this very write, so the sealed-state rule applies (a plaintext file is re-checked on launch).
            BackupPolicy.setExcluded(url, BackupPolicy.excludes(.sealed, escrowEnabled: AccountStore.backupEscrowEnabled))
        }
        vault.afterSpare = { BackupPolicy.setExcluded($0, true) }
        return vault
    }()

    /// Does this file start like sealed state? Reads only the header, never the whole (possibly large) file.
    static func fileIsSealed(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let head = try? h.read(upToCount: 64), !head.isEmpty else { return false }
        return stateIsSealed(bytes: head)
    }

    /// Launch (and escrow toggle): (re)apply the backup policy to the state files and the media
    /// store, and re-class the sealing key to match. Existing installs get it on first launch.
    static func applyBackupPolicy() {
        let escrow = AccountStore.backupEscrowEnabled
        let fm = FileManager.default
        guard let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let plan = BackupPolicy.exclusionPlan(fileNames: (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [],
                                              escrowEnabled: escrow,
                                              isSealed: { Self.fileIsSealed(dir.appendingPathComponent($0)) })
        for (name, exclude) in plan { BackupPolicy.setExcluded(dir.appendingPathComponent(name), exclude) }
        BackupPolicy.setExcluded(MediaStore.storageDir, true)
        StateKeyKeychain.updateAccessibility(escrowEnabled: escrow)
        StateGenerationKeychain.updateAccessibility(escrowEnabled: escrow)
    }
}

extension SealedPrefs {
    static let people = appStore(.people)
    static let personal = appStore(.personal)

    private static func appStore(_ group: Group) -> SealedPrefs {
        SealedPrefs(group: group, directory: supportDirectory, legacy: .standard, vault: StateVault.shared,
                    mayMove: sealSelfSyncBase)
    }
    private static var supportDirectory: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }

    /// The self-sync base is sealed before the first list leaves `UserDefaults`. An older version of the app
    /// finds no block list there, and beside a base it can read that says "unblocked" to the account's other
    /// devices. A sealed base it can't read, and it starts from none, which says nothing about what is missing.
    private static func sealSelfSyncBase() -> Bool {
        let base = supportDirectory.appendingPathComponent(StateAtRest.selfSyncBaseName)
        guard FileManager.default.fileExists(atPath: base.path) else { return true }
        if StateVault.fileIsSealed(base) { return true }
        guard case .data(let plain) = SealedSidecar.read(base, vault: StateVault.shared) else { return false }
        return SealedSidecar.write(plain, to: base, vault: StateVault.shared) && StateVault.fileIsSealed(base)
    }
}

/// The stores that keep who a person knows in `SealedPrefs`.
@MainActor
enum PersonalStores {
    /// Before an engine runs, or anything is told to the account's other devices: can the lists be read? Those
    /// that couldn't be when their store was made (a launch before the first unlock) are read again.
    static func makeReadable() -> Bool {
        if SealedPrefs.people.retry() { ContactsStore.shared.reload() }
        if SealedPrefs.personal.retry() {
            ConnectionsStore.shared.reload()
            CircleSettingsStore.shared.reloadNicknames()
            FriendInviteStore.shared.reload()
            HavenFabric.shared.reload()
            ProfileStore.shared.reloadForCurrentIdentity()
        }
        return areReadable
    }
    static var areReadable: Bool { SealedPrefs.people.isReadable && SealedPrefs.personal.isReadable }

    static func flush() { SealedPrefs.people.flush(); SealedPrefs.personal.flush() }
    /// Factory reset.
    static func removeAll() { SealedPrefs.people.removeAll(); SealedPrefs.personal.removeAll() }
}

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

/// The app's single `StateAtRest`, wired to the core's sealing (`sealState` / `openState` /
/// `stateIsSealed`) and the Keychain key, re-applying the backup policy to every file it writes.
enum StateVault {
    static let shared: StateAtRest = {
        let vault = StateAtRest(
            sealer: StateSealer(seal: { key, plain in try sealState(key: key, plaintext: plain) },
                                open: { key, sealed in openState(key: key, bytes: sealed) },
                                isSealed: { stateIsSealed(bytes: $0) }),
            keys: StateKeyKeychain())
        vault.afterWrite = { url in
            BackupPolicy.setExcluded(url, BackupPolicy.excludeSensitiveFiles(escrowEnabled: AccountStore.backupEscrowEnabled))
        }
        return vault
    }()

    /// Launch (and escrow toggle): (re)apply the backup policy to the state files and the media
    /// store, and re-class the sealing key to match. Existing installs get it on first launch.
    static func applyBackupPolicy() {
        let escrow = AccountStore.backupEscrowEnabled
        let exclude = BackupPolicy.excludeSensitiveFiles(escrowEnabled: escrow)
        let fm = FileManager.default
        guard let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        where StateAtRest.isStateFileName(name) || StateAtRest.isSetAsideFileName(name) || StateAtRest.isSidecarFileName(name) {
            BackupPolicy.setExcluded(dir.appendingPathComponent(name), exclude)
        }
        BackupPolicy.setExcluded(MediaStore.storageDir, exclude)
        BackupPolicy.setExcluded(dir.appendingPathComponent("haven-prefs", isDirectory: true), exclude)
        StateKeyKeychain.updateAccessibility(escrowEnabled: escrow)
    }
}

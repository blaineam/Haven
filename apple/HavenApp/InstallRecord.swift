import Foundation
import Security

/// When this install first ran, recorded at the FIRST launch of the app (`HavenApp.init`), before any
/// account exists, so a new install is stamped with the day it really started.
///
/// It decides the dated default of the older request signature on the relay this device hosts (off for
/// an install first run on or after 2027-03-01). Where it lives and why:
/// - the keychain, accessibility `AfterFirstUnlockThisDeviceOnly`, not synchronized: it does not sync
///   through iCloud Keychain and no backup carries it to another device;
/// - a delete and reinstall on the same device keeps it (the keychain survives), so a reinstall cannot
///   make an old install look new;
/// - a restore onto a NEW device finds no item but does find the restored app data (onboarded flag), so
///   it is recorded as `0`, which keeps the older signature ON: restoring never moves an install to
///   "new". The failure mode is always "older signature stays on", never "turned off".
/// An unreadable (locked) keychain records nothing; the next launch decides.
@MainActor
enum InstallRecord {
    private static let service = "com.blaineam.kith"
    private static let account = "haven.install-first-run"

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true]
    }

    private enum Status { case found(UInt64), notFound, unreadable }

    private static func read() -> Status {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &item) {
        case errSecSuccess:
            if let data = item as? Data, let ms = HostedRelayLegacyAuth.decode(data) { return .found(ms) }
            return .unreadable
        case errSecItemNotFound: return .notFound
        default: return .unreadable
        }
    }

    /// Evidence that this install held Haven's own state before this build first ran.
    private static var hadPriorState: Bool {
        UserDefaults.standard.bool(forKey: "haven.onboarded") || AccountStore.storedSeed() != nil
    }

    /// Record the install date if it has not been recorded, and return it (`nil` when the keychain
    /// cannot be read or written right now). Idempotent and cheap after the first call.
    @discardableResult
    static func ensure(nowMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) -> UInt64? {
        switch read() {
        case .found(let ms): return ms
        case .unreadable: return nil
        case .notFound:
            let ms = HostedRelayLegacyAuth.installedMs(stored: nil, hadPriorState: hadPriorState, nowMs: nowMs)
            var add = query()
            add[kSecValueData as String] = HostedRelayLegacyAuth.encode(ms)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrSynchronizable as String] = kCFBooleanFalse!
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { return nil }
            return ms
        }
    }
}

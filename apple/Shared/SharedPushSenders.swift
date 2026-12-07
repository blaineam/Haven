import Foundation
import Security

/// Who may name themselves on this device's push banners and incoming-call screens.
///
/// A signed push proves which key sealed it (`openSignedNotificationWithSeed` → `senderHex`), but
/// not that the signer is someone we know: anyone holding our public key can sign as THEMSELVES
/// and put any name in the payload's `t`. So the receiver checks the proven signer against its own
/// contacts and blocklist, and takes the display name from those contacts, never from the payload.
///
/// The Notification Service Extension has no engine, so the app mirrors a small directory into the
/// shared Keychain group (same conventions as `SharedLockedCircles`): every NON-blocked contact's
/// account id and each device id its signed roster authorizes, mapped to the account id and the
/// name this user sees for them. Device-local (`AfterFirstUnlockThisDeviceOnly`), never synced.
enum SharedPushSenders {
    struct Entry: Codable, Equatable {
        /// The contact's account id (hex, lowercase).
        var a: String
        /// The name this user sees for them (nickname, else signed name).
        var n: String
    }

    private static let accessGroup = "8ZVSPZYSVF.com.blaineam.kith.shared"
    private static let service = "com.blaineam.kith"
    private static let account = "push-sender-directory"

    private static func base() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
        ]
    }

    /// Build the directory: each contact's account id and device ids → (account, name).
    /// `blocked` contacts are left out entirely, so a blocked sender reads as unknown.
    static func directory(contacts: [(account: String, name: String, devices: [String])],
                          blocked: Set<String>) -> [String: Entry] {
        let blockedLower = Set(blocked.map { $0.lowercased() })
        var out: [String: Entry] = [:]
        for c in contacts {
            let acct = c.account.lowercased()
            guard !acct.isEmpty, !blockedLower.contains(acct) else { continue }
            let entry = Entry(a: acct, n: c.name)
            out[acct] = entry
            for d in c.devices.map({ $0.lowercased() }) where !d.isEmpty && !blockedLower.contains(d) {
                // A device id claimed by two accounts is ambiguous: trust neither.
                if let existing = out[d], existing.a != acct { out[d] = Entry(a: "", n: ""); continue }
                out[d] = entry
            }
        }
        return out.filter { !$0.value.a.isEmpty }
    }

    /// The trusted sender for a verified push, or nil when it must be treated as unknown.
    ///
    /// * the PROVEN signer (account or device id) must be in the directory (a non-blocked contact);
    /// * when the payload also claims a peer (`h`, the caller on a call push), that claim must resolve
    ///   to the same account as the signer.
    static func trustedSender(signerHex: String, claimedPeerHex: String?,
                              directory: [String: Entry]) -> Entry? {
        guard let entry = directory[signerHex.lowercased()] else { return nil }
        if let claimed = claimedPeerHex?.lowercased(), !claimed.isEmpty {
            guard claimed == entry.a || directory[claimed]?.a == entry.a else { return nil }
        }
        return entry
    }

    /// App side: replace the stored directory. Skips the Keychain write when nothing changed.
    static func write(_ directory: [String: Entry]) {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        guard let data = try? enc.encode(directory) else { return }
        if readData() == data { return }
        SecItemDelete(base() as CFDictionary)
        var add = base()
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    /// App + NSE: the stored directory (empty when absent or unreadable — every sender is then unknown).
    static func read() -> [String: Entry] {
        guard let data = readData(),
              let dir = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return dir
    }

    static func clear() { SecItemDelete(base() as CFDictionary) }

    private static func readData() -> Data? {
        var q = base()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }
}

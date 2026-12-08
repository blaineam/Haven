import Foundation
import Security

/// The set of circle ids the user has put behind a biometric lock, mirrored where the Notification
/// Service Extension and the Siri extension can read it, so a push for a locked circle is
/// **redacted** ("New activity" instead of the real sender/text). Biometric lock is meant to gate
/// access; a lock-screen banner that spelled out the content would defeat it.
///
/// Stored as a small file in the App Group container (not the keychain group that also holds the
/// identity mirror, so the Siri extension needs no keychain access). The app rewrites it whenever the
/// set changes AND at every launch / unlock (`sync`), because the lock flags themselves live in
/// UserDefaults and ride device backups while this file does not: after a restore the file is missing
/// until the app has run once. A missing, unreadable or malformed file is "unknown", and every
/// consumer on a lock screen must treat unknown as "hide the preview" (`readState()` returns nil).
enum SharedLockedCircles {
    static let appGroup = "group.com.blaineam.kith"
    private static let fileName = "haven-locked-circles.json"

    /// Tests point this at a scratch directory instead of the App Group container.
    nonisolated(unsafe) static var directoryOverride: URL?

    private static func fileURL() -> URL? {
        let base = directoryOverride ?? FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup)
        return base?.appendingPathComponent(fileName)
    }

    private static func encode(_ ids: Set<String>) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["v": 1, "ids": ids.sorted()], options: [.sortedKeys])
    }

    /// App side: replace the stored set. Skips the write when the content is unchanged. Returns
    /// whether the file now holds exactly `ids` (false = could not be written; the extension then
    /// keeps hiding previews, which is the safe failure).
    @discardableResult
    static func write(_ ids: Set<String>) -> Bool {
        guard let url = fileURL(), let data = encode(ids) else { return false }
        if let existing = try? Data(contentsOf: url), existing == data { return true }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { return false }
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        var u = url; try? u.setResourceValues(v)
        return (try? Data(contentsOf: url)) == data
    }

    /// App side, at launch / unlock / every change: make the mirror match the app's own lock flags.
    @discardableResult
    static func sync(with biometric: [String: Bool]) -> Bool {
        write(Set(biometric.filter { $0.value }.map(\.key)))
    }

    /// The locked-circle ids, or nil when the mirror is missing or unreadable ("unknown").
    static func readState() -> Set<String>? {
        guard let url = fileURL(), let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["v"] as? Int == 1, let arr = obj["ids"] as? [String] else { return nil }
        return Set(arr)
    }

    /// Convenience for callers that only ever add strictness on top of another source (empty when unknown).
    static func read() -> Set<String> { readState() ?? [] }

    /// Remove the pre-file keychain mirror, which sat in the same keychain group as the identity mirror.
    static func removeLegacyKeychainItem() {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.blaineam.kith",
            kSecAttrAccount as String: "biometric-locked-circles",
            kSecAttrAccessGroup as String: "8ZVSPZYSVF.com.blaineam.kith.shared",
        ]
        SecItemDelete(q as CFDictionary)
    }
}

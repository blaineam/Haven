import Foundation

/// A stable per-device key seed kept OUTSIDE UserDefaults, for the launches where the Keychain
/// cannot answer yet (a locked background launch) or does not exist (unsigned builds).
///
/// It used to live in UserDefaults, whose plist rides every iCloud / Finder backup: a secret that
/// belongs to ONE device landed in the backup and came back, readable, on the restored phone. The
/// mirror is now a small file in Application Support that is excluded from backup, protected until
/// first unlock, and written atomically. A value still found in UserDefaults is moved here and
/// removed from the plist (`adopt`), so existing installs migrate on their next launch.
enum DeviceKeyMirror {
    static let fileName = "haven-device-key-mirror"

    /// Tests point this at a scratch directory.
    nonisolated(unsafe) static var directoryOverride: URL?

    private static func fileURL() -> URL? {
        let base = directoryOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return base?.appendingPathComponent(fileName)
    }

    /// The stored 32-byte seed, or nil when absent, unreadable or the wrong size.
    static func read() -> Data? {
        guard let url = fileURL(), let d = try? Data(contentsOf: url), d.count == 32 else { return nil }
        return d
    }

    @discardableResult
    static func write(_ seed: Data) -> Bool {
        guard seed.count == 32, let url = fileURL() else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try seed.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { return false }
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        var u = url; try? u.setResourceValues(v)
        return read() == seed
    }

    static func delete() { if let url = fileURL() { try? FileManager.default.removeItem(at: url) } }

    /// The seed to use: the file's, else the legacy UserDefaults copy (moved into the file, then
    /// removed from the plist only once the file reads back), else nil.
    static func adopt(defaults: UserDefaults, legacyKey: String) -> Data? {
        if let existing = read() {
            defaults.removeObject(forKey: legacyKey)   // never leave a second copy in the plist
            return existing
        }
        guard let b64 = defaults.string(forKey: legacyKey), let legacy = Data(base64Encoded: b64), legacy.count == 32 else { return nil }
        if write(legacy) { defaults.removeObject(forKey: legacyKey) }
        return legacy
    }
}

import Foundation

/// Whether Haven's sensitive local files ride the device backup (iCloud / Finder / Quick Start).
///
/// The files: the engine state (`haven-feed.json` + shelves — sealed at rest, see `StateAtRest`) and
/// the decrypted media store (`haven-media`). They are only useful in a backup together with the
/// account identity, which travels through the device-backup escrow (`AccountStore`, on by default,
/// Settings can turn it off). So the rule follows the escrow:
///   * escrow ON  → the files stay in the backup (that is how moving to a new iPhone keeps your
///     history), and the state-sealing key migrates with it under the same rules as the escrowed
///     seed (`kSecAttrAccessibleAfterFirstUnlock`, never synced): an unencrypted Finder backup
///     cannot bring it to another device, so there the state is unreadable ciphertext;
///   * escrow OFF → the identity cannot come back from a backup anyway, so the files are excluded
///     and the sealing key is this-device-only.
/// `excludeEvenWithEscrow` is the one switch that makes exclusion unconditional (the new-phone
/// restore would then bring the identity back with an empty feed, refilled from other devices and
/// relays only).
enum BackupPolicy {
    static let excludeEvenWithEscrow = false

    static func excludeSensitiveFiles(escrowEnabled: Bool) -> Bool { excludeEvenWithEscrow || !escrowEnabled }

    /// The state-sealing key may leave this device (inside a backup) only when the state does.
    static func stateKeyMigrates(escrowEnabled: Bool) -> Bool { !excludeSensitiveFiles(escrowEnabled: escrowEnabled) }

    /// Set (or clear) `isExcludedFromBackup` on a file or directory. A directory's flag covers its
    /// contents; a FILE's flag is lost when an atomic write replaces it, so writers re-apply it.
    @discardableResult
    static func setExcluded(_ url: URL, _ excluded: Bool) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        return (try? u.setResourceValues(values)) != nil
    }

    static func isExcluded(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
    }
}

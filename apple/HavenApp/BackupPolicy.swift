import Foundation

/// Whether Haven's sensitive local files ride the device backup (iCloud / Finder / Quick Start).
///
/// The files: the engine state (`haven-feed.json` + shelves, sealed at rest, see `StateAtRest`), the
/// side files (scheduled / held / activity), the media-and-reference maps and the decrypted media
/// store (`haven-media`). They never ride a backup, whatever the identity escrow is set to:
///   * the files are excluded from every device backup (iCloud, Finder, Quick Start);
///   * the state-sealing key is `ThisDeviceOnly`, so a backup could not open them anyway;
///   * the identity itself still comes back through the escrow (`AccountStore`, a setting the user
///     controls: "Include in device backups"), and a restore onto a new phone then starts from the
///     account seed with an empty feed, which refills from the user's other devices and relays
///     (`HistoryHandoff`, the mailbox) with one calm "Restoring your history" notice.
/// `excludeEvenWithEscrow` is the one switch for this rule. Turning it off again would put the
/// files (sealed, with a key that migrates under the escrow's own rules) back into backups.
enum BackupPolicy {
    static let excludeEvenWithEscrow = true

    static func excludeSensitiveFiles(escrowEnabled: Bool) -> Bool { excludeEvenWithEscrow || !escrowEnabled }

    /// First launch after a restore onto a new device whose backup carried no state file (it never
    /// does now): say once, calmly, that the history is coming back from the other devices and relays.
    static func shouldExplainEmptyRestore(stateAbsent: Bool, restoredToNewDevice: Bool, alreadyExplained: Bool) -> Bool {
        stateAbsent && restoredToNewDevice && !alreadyExplained
    }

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

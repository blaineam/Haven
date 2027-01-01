import Foundation

/// Whether Haven's local files ride a device backup (iCloud / Finder / Quick Start), by what is in them.
///
/// Two kinds of file, two rules:
///   * SEALED state (`haven-feed*.json` and the sealed side files, see `StateAtRest`) may ride a backup
///     only while the identity escrow is ON. The sealing key is then a non-`ThisDeviceOnly` keychain item
///     (`AfterFirstUnlock`, never synced), and keychain items only ever appear in ENCRYPTED local backups
///     and iCloud: an unencrypted Finder backup carries the sealed files without the key, so they are
///     useless there, and a restore from an encrypted backup or iCloud opens them again. With the escrow
///     OFF the files are excluded and the key is `ThisDeviceOnly`.
///   * PLAINTEXT at rest is never backed up, whatever the escrow says: the decrypted media store
///     (`haven-media`), the prefs directory (`haven-prefs`), a set-aside copy of an unreadable file, the
///     per-device key mirror, the push replay and membership files, and any state file that is still
///     plaintext (a pre-sealing install that has not been rewritten yet). The check is made on the file's
///     own bytes, not its name.
/// A restore that comes back without history (key lost, or a plaintext-only store) starts from the account
/// seed and refills from the user's other devices and relays (`HistoryHandoff`), with one calm
/// "Restoring your history" notice.
enum BackupPolicy {
    /// One switch: true would keep even sealed state out of every backup.
    static let excludeEvenWithEscrow = false

    enum Content { case sealed, plaintext }

    /// Should a file of this kind carry `isExcludedFromBackup`?
    static func excludes(_ content: Content, escrowEnabled: Bool) -> Bool {
        content == .plaintext || excludeSensitiveFiles(escrowEnabled: escrowEnabled)
    }

    /// The rule for SEALED state only (see `excludes` for the content-aware one).
    static func excludeSensitiveFiles(escrowEnabled: Bool) -> Bool { excludeEvenWithEscrow || !escrowEnabled }

    /// The full exclusion plan for the Application Support directory: a state file name is paired with the
    /// decision. `isSealed` answers for the file's own bytes. Pure over its inputs, so tests pin the matrix.
    static func exclusionPlan(fileNames: [String], escrowEnabled: Bool, isSealed: (String) -> Bool) -> [String: Bool] {
        var plan: [String: Bool] = [:]
        for name in fileNames {
            if StateAtRest.isSetAsideFileName(name) || HistoryCopy.isCopyName(name) || name.hasPrefix(StateAtRest.privateSetAsidePrefix) {
                plan[name] = true
            } else if StateAtRest.isStateFileName(name) || StateAtRest.isSidecarFileName(name) {
                plan[name] = excludes(isSealed(name) ? .sealed : .plaintext, escrowEnabled: escrowEnabled)
            }
        }
        // The spare is the live file's twin: one of them in a backup is enough.
        if fileNames.contains(StateAtRest.spareFileName) { plan[StateAtRest.spareFileName] = true }
        // Directories that hold plaintext: always out.
        plan["haven-media"] = true
        plan["haven-prefs"] = true
        return plan
    }

    /// First launch after a restore onto a new device whose backup carried no readable state: say once, calmly, that the history is coming back from the other devices and relays.
    static func shouldExplainEmptyRestore(stateAbsent: Bool, restoredToNewDevice: Bool, alreadyExplained: Bool) -> Bool {
        stateAbsent && restoredToNewDevice && !alreadyExplained
    }

    /// The state-sealing key may leave this device (inside an ENCRYPTED backup) only when the sealed state may too.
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
        // A URL keeps the resource values it has read, so a caller's URL can answer with the flag
        // as it was before `setExcluded` changed it. Ask through a URL that has no cache.
        var fresh = URL(fileURLWithPath: url.path)
        fresh.removeAllCachedResourceValues()
        return (try? fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
    }
}

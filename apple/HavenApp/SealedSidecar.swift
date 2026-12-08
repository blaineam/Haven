import Foundation

/// Small side files that hold message text (queued posts, held posts, the activity list) are sealed
/// at rest with the same vault as the engine state and kept out of backups under the same rule.
/// Foundation-only so the logic tests can drive it with a fixture vault.
enum SealedSidecar {
    enum Read: Equatable {
        /// No file: nothing stored yet.
        case absent
        /// The plaintext (opened from the sealed file, or a legacy plaintext file that the next write seals).
        case data(Data)
        /// The file exists but cannot be read now (device locked, key unavailable). The caller must
        /// not write over it: a write would replace content it never saw.
        case blocked
    }

    static func read(_ url: URL, vault: StateAtRest) -> Read {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        if let plain = vault.readPlaintext(url) { return .data(plain) }
        return .blocked
    }

    /// Seal and atomically replace. False = nothing written (the old file is untouched).
    @discardableResult
    static func write(_ plaintext: Data, to url: URL, vault: StateAtRest) -> Bool {
        vault.write(plaintext, to: url)
    }

    static func remove(_ url: URL) { try? FileManager.default.removeItem(at: url) }
}

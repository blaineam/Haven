import Foundation
import CryptoKit

/// Remembers which signed push blobs this device has already shown, per sender, so a relay (or anyone
/// on the path) that replays an old push cannot raise the same banner again.
///
/// A push blob is sealed fresh for every send, so a byte-identical blob is a replay, never a second
/// legitimate message. The guard keeps a bounded, persisted window of short fingerprints per sender:
/// the newest `perSenderCap` for each of the `senderCap` most recently active senders. It survives
/// restarts (a file in the App Group, shared by the app and the extension), is not backed up, and
/// is safe under two extension processes at once (an advisory file lock around read-modify-write).
///
/// The fingerprint is the one seam to the core: `fingerprint(of:)` is what a core-provided replay
/// id would replace, with the window, persistence and per-sender bounds unchanged.
struct PushSeenWindow: Codable, Equatable {
    static let perSenderCap = 128
    static let senderCap = 128

    /// sender id (lowercase hex) → fingerprints, oldest first.
    private(set) var seen: [String: [String]] = [:]
    /// Senders, least recently active first.
    private(set) var order: [String] = []

    /// Record `fingerprint` for `sender`. False when it is already in that sender's window (a replay).
    mutating func admit(sender: String, fingerprint: String) -> Bool {
        let s = sender.lowercased()
        var list = seen[s] ?? []
        if list.contains(fingerprint) {
            touch(s)
            return false
        }
        list.append(fingerprint)
        if list.count > Self.perSenderCap { list.removeFirst(list.count - Self.perSenderCap) }
        seen[s] = list
        touch(s)
        while order.count > Self.senderCap {
            let evicted = order.removeFirst()
            seen[evicted] = nil
        }
        return true
    }

    private mutating func touch(_ sender: String) {
        order.removeAll { $0 == sender }
        order.append(sender)
    }

    func contains(sender: String, fingerprint: String) -> Bool {
        seen[sender.lowercased()]?.contains(fingerprint) ?? false
    }
}

enum PushReplayGuard {
    static let appGroup = "group.com.blaineam.kith"
    private static let fileName = "haven-push-seen.json"
    private static let lockName = "haven-push-seen.lock"

    /// Tests point this at a scratch directory instead of the App Group container.
    nonisolated(unsafe) static var directoryOverride: URL?

    private static func directory() -> URL? {
        directoryOverride
            ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            // A build with no shared container (the Developer ID Mac app) keeps the window in its own support folder.
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    /// 96 bits of the blob's SHA-256: far more than a window this small can collide on.
    static func fingerprint(of blob: Data) -> String {
        SHA256.hash(data: blob).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// First sight of this blob from this sender? Records it and answers true. A replay answers false.
    /// When the store itself cannot be reached (no container, unreadable file) the push is admitted:
    /// refusing every banner because a bookkeeping file is missing would lose real messages, and the
    /// signature, sender and membership checks still apply.
    static func admit(senderHex: String, blob: Data) -> Bool {
        guard let dir = directory() else { return true }
        let fp = fingerprint(of: blob)
        return withLock(in: dir) {
            let url = dir.appendingPathComponent(fileName)
            var window = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(PushSeenWindow.self, from: $0) }
                ?? PushSeenWindow()
            guard window.admit(sender: senderHex, fingerprint: fp) else { return false }
            if let data = try? JSONEncoder().encode(window) {
                try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var v = URLResourceValues(); v.isExcludedFromBackup = true
                var u = url; try? u.setResourceValues(v)
            }
            return true
        } ?? true
    }

    /// Forget everything (factory reset, identity switch: the old identity's pushes mean nothing now).
    static func clear() {
        guard let dir = directory() else { return }
        _ = withLock(in: dir) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(fileName)) }
    }

    private static func withLock<T>(in dir: URL, _ body: () -> T) -> T? {
        let fd = open(dir.appendingPathComponent(lockName).path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return nil }
        defer { flock(fd, LOCK_UN) }
        return body()
    }
}

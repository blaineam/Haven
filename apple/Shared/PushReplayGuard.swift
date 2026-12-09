import Foundation

/// What the core's replay guard made of a push that already verified and passed the membership check.
enum PushFreshness: Equatable {
    case fresh, replay, stale
    init(code: UInt8) { self = code == 0 ? .fresh : (code == 1 ? .replay : .stale) }
    /// Only a fresh push may raise a banner; a replay or a stale one gets the quiet generic banner.
    var mayShow: Bool { self == .fresh }
}

/// Persists the core's notification replay guard (`NotificationReplayGuard`: byte-identical sealed blobs
/// are replays, optional signed `ts` freshness, bounded per sender and in senders, expiring) in the App
/// Group, shared by the app and the extension. The guard is reloaded from its state on every push, since
/// the extension is a new process each time; an advisory file lock makes two processes take turns.
/// The state file is excluded from backups and protected until first unlock.
enum PushReplayGuard {
    static let appGroup = "group.com.blaineam.kith"
    private static let fileName = "haven-push-guard.bin"
    private static let legacyFileName = "haven-push-seen.json"   // the earlier client-only window
    private static let lockName = "haven-push-seen.lock"

    /// Tests point this at a scratch directory instead of the App Group container.
    nonisolated(unsafe) static var directoryOverride: URL?

    private static func directory() -> URL? {
        directoryOverride
            ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            // A build with no shared container (the Developer ID Mac app) keeps the state in its own support folder.
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    /// Judge a push the core already opened: `blob` as delivered, `data` its opened plaintext.
    /// When the store cannot be reached (no container, unreadable file) the push counts as fresh:
    /// refusing every banner because a bookkeeping file is missing would lose real messages, and the
    /// signature, sender and membership checks still apply. A damaged file is an empty guard.
    ///
    /// `engine` is the check itself: given the stored guard state it answers the verdict code and the state
    /// to keep. The app and the extension pass the core's guard (`PushGuardCore.judge`); the host-less
    /// tests, which link no core, pass a stand-in. Persistence, locking and the file's protection are here.
    typealias Engine = (_ state: Data, _ senderHex: String, _ blob: Data, _ data: Data, _ nowMs: UInt64) -> (code: UInt8, state: Data)

    static func judge(senderHex: String, blob: Data, data: Data, nowMs: UInt64 = currentMs(), engine: Engine) -> PushFreshness {
        guard let dir = directory() else { return .fresh }
        return withLock(in: dir) {
            let url = dir.appendingPathComponent(fileName)
            let state = (try? Data(contentsOf: url)) ?? Data()
            let verdict = engine(state, senderHex.lowercased(), blob, data, nowMs)
            let code = verdict.code
            if code == 0 {
                try? verdict.state.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var v = URLResourceValues(); v.isExcludedFromBackup = true
                var u = url; try? u.setResourceValues(v)
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(legacyFileName))
            }
            return PushFreshness(code: code)
        } ?? .fresh
    }

    static func currentMs() -> UInt64 { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }

    /// Forget everything (factory reset, identity switch: the old identity's pushes mean nothing now).
    static func clear() {
        guard let dir = directory() else { return }
        _ = withLock(in: dir) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(fileName))
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(legacyFileName))
        }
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

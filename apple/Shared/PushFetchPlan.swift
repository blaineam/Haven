import Foundation
import CryptoKit

/// Sealed event envelopes the extension fetched, parked in the App Group container for the app to
/// ingest beside `SharedInbox`. That queue lives in the Keychain and is capped for what a push can carry;
/// a fetched envelope is often bigger (a post-quantum signature alone is over 3 KB, a key change is tens
/// of KB) and used to be refused there while its key was marked fetched, so the banner showed with
/// nothing behind it. Only envelopes named by a push from a known member get here; bounded all the same.
enum SharedPushEnvelopeScratch {
    static let maxItems = 32
    static let maxTotalBytes = 8 * 1024 * 1024

    /// Tests point this at a scratch directory instead of the App Group container.
    nonisolated(unsafe) static var directoryOverride: URL?
    private static var dir: URL? {
        directoryOverride ?? FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: SharedNotificationPrivacy.appGroup)?
            .appendingPathComponent("Library/Caches/haven-push-envelopes", isDirectory: true)
    }

    private static func files(_ dir: URL) -> [(url: URL, size: Int)] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { $0.pathExtension == "sealed" }
            .map { ($0, (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    /// Park one envelope under its mailbox key (hashed: a file name is never taken from a push).
    /// False when it did not fit or could not be written: it then waits for the app's own poll.
    static func save(key: String, env: Data) -> Bool {
        guard let dir, !env.isEmpty else { return false }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let held = files(dir)
        guard held.count < maxItems, held.reduce(0, { $0 + $1.size }) + env.count <= maxTotalBytes else { return false }
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return (try? env.write(to: dir.appendingPathComponent(name + ".sealed"),
                               options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
    }

    /// App side: take everything (files removed). The mailbox still holds what fails to open.
    static func drain() -> [Data] {
        guard let dir else { return [] }
        return files(dir).compactMap { f in
            defer { try? FileManager.default.removeItem(at: f.url) }
            return try? Data(contentsOf: f.url)
        }
    }
}

/// How the extension waits for an envelope its push named. Foundation only, so the logic tests cover it.
enum PushFetchPlan {
    /// What one round of asking every relay came to.
    enum Got: Equatable { case data(Data), notYet, unreachable }

    /// The longest the banner waits for the envelope. Senders now upload before they push, so this is for
    /// older senders and slow relays; it stays well inside the ~30 s iOS gives the extension.
    static let envelopeSeconds: TimeInterval = 16
    /// The whole prefetch, media included.
    static let totalSeconds: TimeInterval = 22

    /// Pause before asking again, or nil to stop: a relay that answered "not here" is asked until the
    /// time is spent; when none could be reached there is nothing to wait for.
    static func pause(after got: Got, attempt: Int, elapsed: TimeInterval) -> TimeInterval? {
        guard got == .notYet else { return nil }
        let next = min(0.5 * pow(2, Double(attempt)), 2)
        return elapsed + next < envelopeSeconds ? next : nil
    }

    /// Ask until it is there. nil = never came (or no relay to ask).
    static func fetch(now: () -> Date = Date.init,
                      sleep: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                      _ ask: () async -> Got) async -> Data? {
        let start = now()
        var attempt = 0
        while !Task.isCancelled {
            let got = await ask()
            if case .data(let d) = got { return d }
            guard let p = pause(after: got, attempt: attempt, elapsed: now().timeIntervalSince(start)) else { return nil }
            await sleep(p)
            attempt += 1
        }
        return nil
    }
}

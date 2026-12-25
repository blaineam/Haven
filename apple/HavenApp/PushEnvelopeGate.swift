import Foundation

/// The in-app push paths (iOS silent push, iOS foreground presentation, macOS) used to queue any
/// `ev` value straight into the shared inbox. They now apply the same checks the Notification
/// Service Extension does: the envelope must be a plausible size and, when the push also carries
/// a signed banner (`e`), that banner must be validly signed by a known, non-blocked contact.
enum PushEnvelopeGate {
    /// The envelope to queue for this push, or nil when it must be dropped.
    static func acceptedEnvelope(userInfo: [AnyHashable: Any]) -> Data? {
        guard let ev = userInfo["ev"] as? String,
              // Cap the base64 text first so a huge value is never decoded.
              ev.utf8.count <= SharedInbox.maxEnvelopeBytes * 2,
              let env = Data(base64Encoded: ev), SharedInbox.acceptable(env) else { return nil }
        // A push without a signed banner (silent self-sync) cannot be attributed; it is still
        // size-bounded, and ingestion is cryptographically verified by the engine.
        guard let e = userInfo["e"] as? String else { return env }
        guard let sealed = Data(base64Encoded: e),
              let seed = SharedSeed.read(),
              let opened = openSignedNotificationWithSeed(seed: seed, blob: sealed) else { return nil }
        let raw = (try? JSONSerialization.jsonObject(with: opened.data)) as? [String: Any]
        let sender = SharedPushSenders.trustedSender(signerHex: opened.senderHex,
                                                     claimedPeerHex: raw?["h"] as? String,
                                                     directory: SharedPushSenders.read())
        return sender == nil ? nil : env
    }

    /// Where the content a push announces is, read from its signed banner: only one sealed to this
    /// device by a known, non-blocked contact names anything.
    static func hint(userInfo: [AnyHashable: Any]) -> SharedPushHint? {
        guard let e = userInfo["e"] as? String, let sealed = Data(base64Encoded: e), let seed = SharedSeed.read(),
              let opened = openSignedNotificationWithSeed(seed: seed, blob: sealed),
              SharedPushSenders.trustedSender(signerHex: opened.senderHex, claimedPeerHex: nil,
                                              directory: SharedPushSenders.read()) != nil else { return nil }
        return try? JSONDecoder().decode(SharedPushHint.self, from: opened.data)
    }

    /// Queue the push's inline envelope if it passes. Returns whether anything was queued.
    @discardableResult
    static func queue(userInfo: [AnyHashable: Any]) -> Bool {
        guard let env = acceptedEnvelope(userInfo: userInfo) else { return false }
        SharedInbox.append(env: env)
        return true
    }
}

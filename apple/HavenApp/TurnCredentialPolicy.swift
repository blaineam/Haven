import Foundation

/// Rules for the relay's time-limited TURN credentials. The relay publishes `turnUser` as
/// `<expiry unix seconds>:<label>` (label `haven`) with a password derived from it, and refuses
/// anything else once the expiry has passed. Mirrors the core's `credential_expiry` /
/// `credentials_usable` (core/haven-net/src/turn.rs), which the Android and desktop clients follow too.
enum TurnCredentialPolicy {
    /// Refresh when less than this is left (seconds): a call may run longer than a few minutes.
    static let margin: UInt64 = 600

    /// The expiry a REST username carries, or nil for any other shape (including the retired static `haven`).
    static func expiry(of user: String) -> UInt64? {
        guard let colon = user.firstIndex(of: ":") else { return nil }
        let exp = user[..<colon], label = user[user.index(after: colon)...]
        guard !label.isEmpty, label.utf8.count <= 64,
              label.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }),
              !exp.isEmpty, exp.utf8.count <= 12, exp.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
        return UInt64(exp)
    }

    /// Good for at least `margin` more seconds.
    static func usable(_ user: String, now: UInt64, margin: UInt64 = TurnCredentialPolicy.margin) -> Bool {
        guard let e = expiry(of: user) else { return false }
        return e > now &+ margin
    }

    /// Fetch the relay's current interface before a call when this is true (expiring soon, expired, or not the REST shape).
    static func needsRefresh(_ user: String?, now: UInt64) -> Bool {
        !usable(user ?? "", now: now)
    }

    /// May these credentials be handed to ICE at all? Never past their expiry; a user name that is not the
    /// REST shape (an older relay that still serves the static pair) is passed through as before.
    static func mayUse(_ user: String, now: UInt64) -> Bool {
        guard let e = expiry(of: user) else { return true }
        return e > now
    }

    static func nowSeconds() -> UInt64 { UInt64(max(0, Date().timeIntervalSince1970)) }
}

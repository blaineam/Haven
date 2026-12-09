import Foundation

/// The pure rules for when this device registers with, renews at, and removes itself from the push
/// relay. Foundation only, so they are unit-tested on the host (HavenLogicTests) with no UIKit,
/// no UserNotifications and no network.
///
/// The privacy page says registrations are removed when you turn notifications off. These rules are
/// what makes that true: a denied OS permission, an invalidated PushKit token and an erased identity
/// all end in an `/unregister` call, and one that cannot be sent (offline) is kept and retried.
enum PushRegistrationPolicy {
    /// The OS notification permission, reduced to what the decision needs.
    enum Authorization: Equatable { case authorized, denied, notDetermined }

    enum Action: Equatable {
        /// Notifications are allowed: make sure the relay has this device.
        case register
        /// Notifications are off but the relay may still hold this device: remove it.
        case unregister
        /// Notifications are off and this device never stored a token (it was turned off before the
        /// update that keeps one): ask the OS for the current token once and remove it from the relay.
        case removeLegacy
        case nothing
    }

    /// A device that is registered but whose permission is now denied must unregister; one that never
    /// registered has nothing to remove; an undecided prompt changes nothing.
    static func action(for auth: Authorization, hasRegistration: Bool, legacyCleanupDone: Bool = true) -> Action {
        switch auth {
        case .authorized: return .register
        case .denied: return hasRegistration ? .unregister : (legacyCleanupDone ? .nothing : .removeLegacy)
        case .notDetermined: return .nothing
        }
    }

    /// What a device token the OS just handed over is for. While the one-time legacy cleanup is waiting
    /// for its token, the token is only there to be removed from the relay, and only while notifications
    /// are still off: if the permission has been turned on in the meantime the token is a wanted
    /// registration and is filed, never removed.
    enum TokenUse: Equatable { case register, removeLegacy }

    static func tokenUse(cleaningLegacy: Bool, auth: Authorization) -> TokenUse {
        cleaningLegacy && auth == .denied ? .removeLegacy : .register
    }

    /// The legacy cleanup asks the OS for a token once per launch. A request that fails (the OS gave no
    /// token) is not marked done, so the next launch asks again, but a foreground in the same launch does
    /// not ask a second time.
    static func mayStartLegacyCleanup(attemptedThisLaunch: Bool) -> Bool { !attemptedThisLaunch }

    /// A launch always re-registers (the OS hands back the token). This covers the app that stays in
    /// memory for days: on return to the foreground, re-register if the last success is a week old or
    /// there is none. The relay spends a write only once its copy is 30 days old, so this is cheap.
    static let renewInterval: TimeInterval = 7 * 24 * 3600

    static func renewalDue(lastRegisteredAt: Date?, now: Date, interval: TimeInterval = renewInterval) -> Bool {
        guard let last = lastRegisteredAt else { return true }
        return now.timeIntervalSince(last) >= interval || last > now.addingTimeInterval(interval)
    }

    /// Foreground with notifications on: register again when nothing is stored, when a removal was
    /// pending (the user turned notifications off and back on), or when the weekly renewal is due.
    static func reRegistrationDue(hasToken: Bool, hadPendingRemoval: Bool, lastRegisteredAt: Date?, now: Date) -> Bool {
        !hasToken || hadPendingRemoval || renewalDue(lastRegisteredAt: lastRegisteredAt, now: now)
    }

    /// One removal still owed to the relay. `voip` picks `/unregister-voip` over `/unregister`.
    struct Removal: Codable, Equatable, Hashable {
        var token: String
        var voip: Bool
        /// Sends that were not settled, and when the last one went (seconds since 1970). Not part of identity.
        var attempts: Int = 0
        var lastTryAt: Double = 0

        init(token: String, voip: Bool, attempts: Int = 0, lastTryAt: Double = 0) {
            self.token = token; self.voip = voip; self.attempts = attempts; self.lastTryAt = lastTryAt
        }
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            token = try c.decode(String.self, forKey: .token)
            voip = try c.decode(Bool.self, forKey: .voip)
            attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
            lastTryAt = try c.decodeIfPresent(Double.self, forKey: .lastTryAt) ?? 0
        }
        static func == (a: Removal, b: Removal) -> Bool { a.token == b.token && a.voip == b.voip }
        func hash(into h: inout Hasher) { h.combine(token); h.combine(voip) }

        var path: String { voip ? "/unregister-voip" : "/unregister" }
        /// What the identity signature covers (core's `sign_push_registration` takes it as the token).
        var material: String { (voip ? "unregister-voip-v1:" : "unregister-v1:") + token }
    }

    /// Queue a removal (no duplicates).
    static func queue(_ pending: [Removal], _ removal: Removal) -> [Removal] {
        pending.contains(removal) ? pending : pending + [removal]
    }

    /// A token that registers again is wanted again: drop any removal queued for it, or the retry on
    /// the next launch would unregister a device that has just turned notifications back on.
    static func cancelling(_ pending: [Removal], registered token: String, voip: Bool) -> [Removal] {
        pending.filter { !($0.token == token && $0.voip == voip) }
    }

    /// The removals to queue when notifications go off: the regular token, the VoIP token, if known.
    static func removals(token: String?, voipToken: String?) -> [Removal] {
        var out: [Removal] = []
        if let t = token, !t.isEmpty { out.append(Removal(token: t, voip: false)) }
        if let v = voipToken, !v.isEmpty { out.append(Removal(token: v, voip: true)) }
        return out
    }

    /// After a send: a removal is finished only on an explicit success (200, which the relay also answers
    /// for a token it no longer holds). A 404 or 401 can be a deploy in progress or a proxy, not "gone",
    /// and a 429, 5xx or network failure is temporary: all stay queued and are retried with backoff.
    static func isSettled(status: Int?) -> Bool { status == 200 }

    /// A removal is given up after this many unsettled sends; the relay's own expiry then removes the row.
    static let maxAttempts = 12

    /// Wait before the next send: 1 min, doubling, capped at 12 hours.
    static func retryDelay(afterAttempts n: Int) -> TimeInterval {
        n <= 0 ? 0 : min(60 * pow(2, Double(min(n - 1, 12))), 12 * 3600)
    }

    static func sendDue(_ r: Removal, now: Date) -> Bool {
        r.attempts < maxAttempts && now.timeIntervalSince1970 - r.lastTryAt >= retryDelay(afterAttempts: r.attempts)
    }

    /// Record an unsettled send; nil once the removal has used all its attempts.
    static func afterFailedSend(_ pending: [Removal], _ r: Removal, now: Date) -> [Removal] {
        pending.compactMap { x in
            guard x == r else { return x }
            let n = x.attempts + 1
            return n >= maxAttempts ? nil : Removal(token: x.token, voip: x.voip, attempts: n, lastTryAt: now.timeIntervalSince1970)
        }
    }
}

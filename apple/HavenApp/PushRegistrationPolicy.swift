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
        case nothing
    }

    /// A device that is registered but whose permission is now denied must unregister; one that never
    /// registered has nothing to remove; an undecided prompt changes nothing.
    static func action(for auth: Authorization, hasRegistration: Bool) -> Action {
        switch auth {
        case .authorized: return .register
        case .denied: return hasRegistration ? .unregister : .nothing
        case .notDetermined: return .nothing
        }
    }

    /// A launch always re-registers (the OS hands back the token). This covers the app that stays in
    /// memory for days: on return to the foreground, re-register if the last success is a week old or
    /// there is none. The relay spends a write only once its copy is 30 days old, so this is cheap.
    static let renewInterval: TimeInterval = 7 * 24 * 3600

    static func renewalDue(lastRegisteredAt: Date?, now: Date, interval: TimeInterval = renewInterval) -> Bool {
        guard let last = lastRegisteredAt else { return true }
        return now.timeIntervalSince(last) >= interval || last > now.addingTimeInterval(interval)
    }

    /// One removal still owed to the relay. `voip` picks `/unregister-voip` over `/unregister`.
    struct Removal: Codable, Equatable, Hashable {
        var token: String
        var voip: Bool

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

    /// After a send: a removal is finished on any answer that means the relay no longer holds the
    /// token (200) or never will accept this request (4xx other than 429); a network failure, a 5xx or
    /// a 429 keeps it queued for the next launch.
    static func isSettled(status: Int?) -> Bool {
        guard let s = status else { return false }
        return s == 200 || (400..<500).contains(s) && s != 429 && s != 408
    }
}

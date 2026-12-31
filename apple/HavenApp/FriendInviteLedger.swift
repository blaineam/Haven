import Foundation

/// The persisted bookkeeping behind offline friend invites (`FriendInviteStore`), split out of the
/// store so the lifecycle rules (when a ticket is still live, what pruning drops, which ticket an
/// approval belongs to, how the state round-trips through UserDefaults) are Foundation-only and run
/// in the host-less logic tests. The store keeps the FFI work (minting, relay I/O) and delegates here.

/// A ticket this device minted and shared as a `?t=` link.
struct FriendInviteIssued: Codable, Equatable {
    let ticket: String
    let issuedAt: UInt64
    /// Set when the link was replaced by hand (or, before slots, when its one request was approved).
    var consumedAt: UInt64?
    /// Written by versions whose links held ONE request; `prune` moves it into `guests`.
    var acceptorHex: String?
    /// Everybody who has answered this link. A link is not used up by an answer: it ends when it
    /// lapses or is replaced. Optional so state saved by an older version still decodes.
    var guests: [FriendInviteGuest]? = nil
}

/// One friend's answer to one of my links.
struct FriendInviteGuest: Codable, Equatable {
    /// Their slot, 64 hex; empty = the key a link's older-version friends share.
    let slot: String
    let acceptorHex: String
    let seenAt: UInt64
    /// When their approval was written to a relay (nil = not approved yet).
    var grantedAt: UInt64? = nil
}

/// A ticket this device accepted (scanned/pasted) from someone else's link.
struct FriendInviteAccepted: Codable, Equatable {
    let ticket: String
    let acceptedAt: UInt64
    var dropLanded: Bool
    var granted: Bool
    /// My own slot on their link, 64 hex (nil = a request sent before slots existed).
    var slot: String? = nil
    /// When the request last reached one of their relays.
    var landedAt: UInt64? = nil
    /// An earlier version also left my request at the link's shared key: an answer may come there.
    var shared: Bool? = nil
    /// What is parked can be opened by the link's owner only (nil = sent by an earlier version).
    var sealed: Bool? = nil
}

enum FriendInviteRules {
    /// "Never expire" sentinel (~a century). A real u64 timestamp, so the sealed blob's `expires`
    /// field and the relay's `expires > now` check both stay valid — the link simply never lapses.
    static let neverExpirySecs: UInt64 = 100 * 365 * 24 * 3600
    /// Outstanding (unconsumed) tickets are capped; the oldest unconsumed is pruned first.
    static let maxLive = 16
    /// Completed acceptances linger for a day instead of vanishing on the next tick: a re-scan of
    /// the same ticket then de-dups (the friendship is already made) instead of parking a fresh drop.
    static let grantedLinger: UInt64 = 24 * 3600

    private static let day: UInt64 = 24 * 3600
    /// How long an ignored request stays quiet — and how long after a link lapses its answers are
    /// still read: a friend may have answered on its last day, while I was away.
    static let ignoreSecs: UInt64 = 30 * day
    /// A waiting request is sent again after this: a relay keeps one for 30 days at most, and the
    /// person it is for may be away for longer.
    static let resendSecs: UInt64 = 7 * day
    /// How long I keep asking somebody who never answers.
    static let askSecs: UInt64 = 90 * day
    /// Requests one link has open at a time (a relay holds at most 64 blobs for one inviter).
    static let maxGuests = 64

    static let linkPrefix = "haven-friend:"

    static let issuedKey = "haven.friendInvites.issued"
    static let acceptedKey = "haven.friendInvites.accepted"
    static let expiryKey = "haven.friendInvites.expirySecs"

    /// Is a ticket minted at `issuedAt` still within the configured lifetime? "Never" is always live;
    /// a clock that moved backwards (issuedAt in the future) counts as just-minted, not as expired.
    static func isLive(_ issuedAt: UInt64, expirySecs: UInt64, now: UInt64) -> Bool {
        if expirySecs >= neverExpirySecs { return true }
        return now - min(issuedAt, now) <= expirySecs
    }

    /// The newest unconsumed, still-live ticket (what the invite screen reuses).
    static func newestLive(_ issued: [FriendInviteIssued], expirySecs: UInt64, now: UInt64) -> FriendInviteIssued? {
        issued.last(where: { $0.consumedAt == nil && isLive($0.issuedAt, expirySecs: expirySecs, now: now) })
    }

    /// When the current live link lapses (nil = none live, or Never).
    static func linkExpiry(_ issued: [FriendInviteIssued], expirySecs: UInt64, now: UInt64) -> Date? {
        guard expirySecs < neverExpirySecs,
              let live = newestLive(issued, expirySecs: expirySecs, now: now) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(live.issuedAt + expirySecs))
    }

    /// Drop lapsed unconsumed tickets, enforce the live cap (oldest unconsumed first), and age out
    /// acceptances. Returns true when the issued list changed (the caller persists then).
    @discardableResult
    static func prune(issued: inout [FriendInviteIssued], accepted: inout [FriendInviteAccepted],
                      expirySecs: UInt64, now: UInt64) -> Bool {
        let before = issued
        for i in issued.indices {
            // A link from before slots: its one unanswered request sits at the shared key.
            if issued[i].consumedAt == nil, issued[i].guests == nil, let hex = issued[i].acceptorHex, !hex.isEmpty {
                issued[i].guests = [FriendInviteGuest(slot: "", acceptorHex: hex.lowercased(), seenAt: now)]
                issued[i].acceptorHex = nil
            }
        }
        issued.removeAll { $0.consumedAt == nil && !keepsLink($0, expirySecs: expirySecs, now: now) }
        while issued.filter({ $0.consumedAt == nil }).count > maxLive,
              let idx = issued.firstIndex(where: { $0.consumedAt == nil }) {
            issued.remove(at: idx)
        }
        accepted.removeAll {
            ($0.granted && now - min($0.acceptedAt, now) > grantedLinger)
                || now - min($0.acceptedAt, now) > askSecs
        }
        return issued != before
    }

    /// Are answers to this link still read? For a month after it lapses. (Replacing it ends it at once.)
    static func isReadable(_ issuedAt: UInt64, expirySecs: UInt64, now: UInt64) -> Bool {
        isLive(issuedAt, expirySecs: expirySecs, now: now)
            || now - min(issuedAt, now) <= expirySecs + ignoreSecs
    }

    /// Approving a request needs its link's secret, so a link outlives its reading time while one waits.
    static func keepsLink(_ i: FriendInviteIssued, expirySecs: UInt64, now: UInt64) -> Bool {
        isReadable(i.issuedAt, expirySecs: expirySecs, now: now)
            || (i.guests ?? []).contains { $0.grantedAt == nil && now - min($0.seenAt, now) < ignoreSecs }
    }

    static func dueToSend(_ a: FriendInviteAccepted, now: UInt64) -> Bool {
        guard !a.granted else { return false }
        return !a.dropLanded || a.sealed != true || now - min(a.landedAt ?? 0, now) >= resendSecs
    }

    enum Recheck: Equatable { case no, now, every(UInt64) }

    /// May the blob at a key be downloaded now? `.no` while its request is on screen. An approved
    /// slot: daily (a friend who was away longer than a relay keeps the answer asks again). The shared
    /// key, once read: every ten minutes, because the next friend on an older Haven writes over the
    /// last one's request there. `sharedGuests` = the guests of the link whose shared key this is.
    static func recheck(sharedGuests: [FriendInviteGuest]?, known: FriendInviteGuest?,
                        onScreen: (String) -> Bool) -> Recheck {
        if let sharedGuests {
            return sharedGuests.contains { $0.slot.isEmpty && ($0.grantedAt != nil || onScreen($0.acceptorHex)) }
                ? .every(600) : .now
        }
        guard let known else { return .now }
        if known.grantedAt != nil { return .every(day) }
        return onScreen(known.acceptorHex) ? .no : .now
    }

    /// Retire every live, unconsumed ticket so the shared link changes on demand.
    static func retireAll(_ issued: inout [FriendInviteIssued], now: UInt64) {
        for i in issued.indices where issued[i].consumedAt == nil { issued[i].consumedAt = now }
    }

    /// Every answer `accountHex` gave to one of my links that still needs its approval written —
    /// `again`: also those written before. A replaced link's earlier answers count: they arrived
    /// while it was good.
    static func pendingAcceptances(_ issued: [FriendInviteIssued], accountHex: String, again: Bool = false)
        -> [(ticket: String, slot: String)] {
        let hex = accountHex.lowercased()
        return issued.flatMap { i in
            (i.guests ?? []).filter { $0.acceptorHex == hex && (again || $0.grantedAt == nil) }
                .map { (ticket: i.ticket, slot: $0.slot) }
        }
    }

    /// Record who answered a link. Nil when `maxGuests` are waiting for an answer already (a link can
    /// live for years: whoever was answered, or left unanswered for a month, makes room); otherwise the
    /// entry (new or known).
    static func noteGuest(_ issued: inout [FriendInviteIssued], ticket: String, slot: String,
                          acceptorHex: String, now: UInt64) -> FriendInviteGuest? {
        guard let i = issued.firstIndex(where: { $0.ticket == ticket }) else { return nil }
        let hex = acceptorHex.lowercased()
        var guests = issued[i].guests ?? []
        if let g = guests.first(where: { $0.slot == slot && $0.acceptorHex == hex }) { return g }
        if guests.count >= maxGuests {
            guard let old = guests.firstIndex(where: { $0.grantedAt != nil || now - min($0.seenAt, now) >= ignoreSecs })
            else { return nil }
            guests.remove(at: old)
        }
        let g = FriendInviteGuest(slot: slot, acceptorHex: hex, seenAt: now)
        issued[i].guests = guests + [g]
        return g
    }

    static func noteGranted(_ issued: inout [FriendInviteIssued], ticket: String, slot: String,
                            acceptorHex: String, now: UInt64) {
        guard let i = issued.firstIndex(where: { $0.ticket == ticket }),
              let g = issued[i].guests?.firstIndex(where: { $0.slot == slot && $0.acceptorHex == acceptorHex.lowercased() })
        else { return }
        issued[i].guests?[g].grantedAt = now
    }

    /// Record an acceptance. False when this exact ticket was already accepted (a re-scan).
    @discardableResult
    static func recordAccepted(_ accepted: inout [FriendInviteAccepted], ticket: String, slot: String? = nil, now: UInt64) -> Bool {
        guard !accepted.contains(where: { $0.ticket == ticket }) else { return false }
        accepted.append(FriendInviteAccepted(ticket: ticket, acceptedAt: now, dropLanded: false, granted: false, slot: slot))
        return true
    }

    /// `haven-friend:<value>` → `<value>` (the `?t=` payload); nil for anything else.
    static func linkValue(_ text: String) -> String? {
        text.hasPrefix(linkPrefix) ? String(text.dropFirst(linkPrefix.count)) : nil
    }

    static func hexString(_ d: Data) -> String {
        d.map { String(format: "%02x", $0) }.joined()
    }

    static func hexData(_ s: String) -> Data? {
        let chars = Array(s.lowercased())
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = chars[i].hexDigitValue, let lo = chars[i + 1].hexDigitValue else { return nil }
            out.append(UInt8(hi << 4 | lo))
            i += 2
        }
        return out
    }

    // MARK: Persistence

    struct Snapshot: Equatable {
        var issued: [FriendInviteIssued] = []
        var accepted: [FriendInviteAccepted] = []
        var expirySecs: UInt64
    }

    static func load(from d: UserDefaults, defaultExpirySecs: UInt64) -> Snapshot {
        var snap = Snapshot(expirySecs: defaultExpirySecs)
        if let s = d.string(forKey: expiryKey), let v = UInt64(s) { snap.expirySecs = v }
        if let raw = d.data(forKey: issuedKey), let v = try? JSONDecoder().decode([FriendInviteIssued].self, from: raw) { snap.issued = v }
        if let raw = d.data(forKey: acceptedKey), let v = try? JSONDecoder().decode([FriendInviteAccepted].self, from: raw) { snap.accepted = v }
        return snap
    }

    static func save(issued: [FriendInviteIssued], accepted: [FriendInviteAccepted], to d: UserDefaults) {
        if let raw = try? JSONEncoder().encode(issued) { d.set(raw, forKey: issuedKey) }
        if let raw = try? JSONEncoder().encode(accepted) { d.set(raw, forKey: acceptedKey) }
    }

    static func saveExpiry(_ secs: UInt64, to d: UserDefaults) {
        d.set(String(secs), forKey: expiryKey)
    }
}

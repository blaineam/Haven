import Foundation

/// The decisions behind `LostHistory`. Foundation only: covered by HavenLogicTests.
enum LostHistoryPlan {
    /// The relays an account used, as kept in the Keychain.
    struct Relays: Codable, Equatable {
        var account: String
        var relays: [String]
    }

    /// Times one copy may be tried. Reading a large one takes a lot of memory: if that is what closes the app,
    /// it must not close it at every launch.
    static let maxMergeTries = 2

    /// The relays to go back to: only for the account they were kept for, and only when this install knows
    /// none (one that has relays was not just installed, and its list is the newer truth).
    static func relaysToRestore(_ kept: Relays, account: String, known: [String]) -> [String]? {
        guard !account.isEmpty, kept.account == account, known.isEmpty else { return nil }
        let ids = kept.relays.filter { $0.count == 64 }
        return ids.isEmpty ? nil : ids
    }

    /// Relay entries read in one launch without being asked (about 14 KB each).
    static let entriesPerLaunch = 4000
    /// The same with the device on power.
    static let entriesPerLaunchOnPower = 16000
    /// Launches after which an unfinished reload is left to "Load history from your relays". Enough to walk a
    /// circle of 115,000 entries twice without power: what a friend wrote may come before the key to it.
    static let maxLaunches = 90

    /// Give the account's other devices a head start: five minutes to answer, half an hour once one is sending.
    static func waitForDevices(askedAt: TimeInterval, now: TimeInterval, receiving: Bool) -> Bool {
        guard askedAt > 0, now >= askedAt else { return false }
        return now - askedAt < (receiving ? 1800 : 300)
    }

    /// The entries of one circle to read now, in the order of their keys, from where the last pass stopped
    /// and around again. Not simply the first ones: entries that still wait for their key stay due and would
    /// take up the budget for good. Not a random part either, which this once was: an entry nobody can tell
    /// from the rest is the key to everything a friend wrote, and forty random parts of a circle with 115,000
    /// entries missed any given one 24 times in 100.
    static func take<T>(_ work: [T], key: (T) -> String, after cursor: String?, budget: Int) -> [T] {
        guard work.count > budget else { return work }
        let sorted = work.sorted { key($0) < key($1) }
        let start = cursor.flatMap { c in sorted.firstIndex { key($0) > c } } ?? 0
        return Array((sorted[start...] + sorted[..<start]).prefix(max(0, budget)))
    }

    /// DMs first (small, and what a person misses first), the default circle last (by far the largest).
    static func readingOrder(_ circles: [String]) -> [String] {
        func rank(_ id: String) -> Int { id.hasPrefix("dm:") ? 0 : id == "default" ? 2 : 1 }
        return circles.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    /// Who sent the handshake under this mailbox key (`…/__hello__/<to>/<from>/<digest>`). Nil for any other
    /// key, this device's own "sent" marks included.
    static func helloSender(_ key: String) -> String? {
        guard key.hasPrefix("haven/mailbox/") else { return nil }
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard let i = parts.firstIndex(of: "__hello__"), parts.count == i + 4 else { return nil }
        return parts[i + 2].lowercased()
    }

    /// The name a circle is remembered under once its relays were read to the end. It holds the number of
    /// members: what a friend wrote can only be opened once they are known, so a circle that gained somebody
    /// is due again.
    static func coverKey(_ circleId: String, members: Int) -> String { "\(circleId)|\(members)" }

    enum Step: Equatable { case load, wait, finish }

    /// Ticks without a new circle before the reload counts as finished.
    static let settleTicks = 18

    /// Ticks to wait while only the default circle is due: the DMs and other circles are still arriving, and
    /// it could use up the budget before them.
    static let defaultAloneTicks = 6

    /// `circles`: the ones with a relay now. `covered`: the ones whose relays were read to the end.
    static func nextStep(circles: Set<String>, covered: Set<String>, quietTicks: Int) -> Step {
        let due = circles.subtracting(covered)
        if due == ["default"], covered.isEmpty, quietTicks < defaultAloneTicks { return .wait }
        if !due.isEmpty { return .load }
        return !covered.isEmpty && quietTicks >= settleTicks ? .finish : .wait
    }
}

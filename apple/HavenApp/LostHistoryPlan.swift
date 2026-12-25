import Foundation

/// The decisions behind `LostHistory`. Foundation only: covered by HavenLogicTests.
enum LostHistoryPlan {
    /// The relays an account used, as kept in the Keychain.
    struct Relays: Codable, Equatable {
        var account: String
        var relays: [String]
    }

    /// The relays to go back to: only for the account they were kept for, and only when this install knows
    /// none (one that has relays was not just installed, and its list is the newer truth).
    static func relaysToRestore(_ kept: Relays, account: String, known: [String]) -> [String]? {
        guard !account.isEmpty, kept.account == account, known.isEmpty else { return nil }
        let ids = kept.relays.filter { $0.count == 64 }
        return ids.isEmpty ? nil : ids
    }

    enum Step: Equatable { case load, wait, finish }

    /// Ticks without a new circle before the reload counts as finished.
    static let settleTicks = 18

    /// `circles`: the ones with a relay now. `covered`: the ones whose relays were read to the end.
    static func nextStep(circles: Set<String>, covered: Set<String>, quietTicks: Int) -> Step {
        if !circles.subtracting(covered).isEmpty { return .load }
        return !covered.isEmpty && quietTicks >= settleTicks ? .finish : .wait
    }
}

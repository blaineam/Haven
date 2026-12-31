import Foundation

/// How far one compression has come, and whether it still moves: what the row of a video in "Recover details" shows.
///
/// A spinner alone said nothing for the minutes a long video takes, and a stuck one looked the same (Dec 30, 2026).
struct RecoverPace: Equatable, Sendable {
    /// 0…1 of the pass under way. nil: nothing has been measured yet.
    private(set) var fraction: Double?
    /// 2 and up: the result was still too large and is compressed again.
    private(set) var pass = 1
    /// Seconds on any clock that doesn't jump.
    private(set) var movedAt: Double
    private var passBegan: Double
    private var estimates: [Double] = []

    init(now: Double) { movedAt = now; passBegan = now }

    mutating func report(_ value: Double, pass p: Int, now: Double) {
        guard value.isFinite else { return }
        let v = min(1, max(0, value))
        // The encoder calls its very last word a later pass.
        let next = p > pass && v < 1
        // Started over after an interruption. (A last word of the pass before can come late, but never this low.)
        let again = v < 0.05 && (p < pass || (p == pass && (fraction ?? 0) > v + 0.02))
        if next || again { pass = p; fraction = nil; passBegan = now; estimates = [] }
        guard p >= pass else { return }
        guard v > (fraction ?? -1) else { return }
        fraction = v
        movedAt = now
        let spent = now - passBegan
        if v >= 0.05, spent >= 4 { estimates = (estimates + [spent / v * (1 - v)]).suffix(4) }
    }

    /// Seconds left, only when several measurements in a row agree.
    var left: Double? {
        guard estimates.count == 4, let low = estimates.min(), let high = estimates.max(), let last = estimates.last,
              last >= 10, high <= low * 1.35 else { return nil }
        return last
    }

    /// The encoder gives up on its own after 45 seconds without a frame, and it is tried again.
    static let quietAfter = 30.0
    func isQuiet(now: Double) -> Bool { now - movedAt >= Self.quietAfter }
}

/// All of them together: how many are through, and what they weigh.
struct RecoverTally: Equatable, Sendable {
    var done = 0, total = 0
    /// What the finished ones weighed before and weigh now. One that stays as it is counts the same twice.
    var before = 0, after = 0
    var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }

    init(order: [String], waiting: Set<String>, results: [String: RecoverFlow.Result], bytes: [String: Int]) {
        for ref in order {
            guard let r = results[ref] else { if waiting.contains(ref) { total += 1 }; continue }
            total += 1; done += 1
            switch r {
            case .better(let from, let to), .corrected(let from, let to): before += from; after += to
            default: before += bytes[ref] ?? 0; after += bytes[ref] ?? 0
            }
        }
    }
}

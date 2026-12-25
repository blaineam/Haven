import Foundation
import os

/// How soon a NETWORK-DRIVEN engine export may run, given what the last one cost.
///
/// Field report, 2026-10-02 (owner's iPhone 17 Pro Max, "gets really hot"): the engine state file
/// (`haven-feed.json`) had reached 55 MB, and every ingest burst ended in a whole-state export —
/// a serde encode of 55 MB plus a 55 MB atomic write — 2.5 s after the burst. A mailbox drain is
/// a stream of bursts, so the phone spent the whole sync re-encoding and re-writing the same
/// history. The 2.5 s debounce was sized for a small state; for a large one the gap now scales
/// with what an export actually costs (its size and how long it took), so a drain writes the
/// state a couple of times a minute instead of every few seconds. Nothing is lost by waiting:
/// the seen-marks that depend on the export still wait for it (`persist(then:)`), the keys stay
/// held in memory meanwhile (`awaitingPersist`), backgrounding flushes immediately, and user
/// actions (`persistUserAction`) and authored posts still export at once.
///
/// Small accounts (and the e2e fleet) keep the 2.5 s cadence exactly.
enum PersistCadence {
    /// The classic trailing debounce.
    static let baseDelay: TimeInterval = 2.5
    /// Never hold a network-driven export longer than this.
    static let maxGap: TimeInterval = 45
    /// The most a run of network-driven exports may write in an hour before they are spread out.
    ///
    /// Field report, 2026-12-25 (2.4.1, a new friend's posts arriving): 1.1 GB written in 55 minutes,
    /// four fifths of it whole-state exports. iOS allows an app about 1 GB a DAY. Spacing by cost alone
    /// still lets a sync that never pauses write its whole history once or twice a minute.
    static let freeBytesPerHour = 200 * 1_048_576
    /// Past `freeBytesPerHour`: how fast exports may go on writing, and the longest that makes one wait.
    static let sustainedBytesPerHour = 400 * 1_048_576
    static let maxSustainedGap: TimeInterval = 480
    /// Below this size the base cadence applies regardless of timing noise.
    static let smallStateBytes = 4 * 1_048_576

    /// Minimum spacing between the END of one export and the START of the next.
    static func minGap(lastBytes: Int, lastDuration: TimeInterval) -> TimeInterval {
        guard lastBytes > smallStateBytes else { return baseDelay }
        let bySize = Double(lastBytes) / 1_048_576 * 0.5          // 0.5 s per MB (55 MB → 27.5 s)
        let byCost = lastDuration * 20                           // keep exports ≤ ~5% duty cycle
        return min(maxGap, max(baseDelay, bySize, byCost))
    }

    /// The debounce to arm now. `bytesLastHour`: what exports wrote in the past hour. `within`: a
    /// caller that has something waiting on the export (envelopes to send) accepts at most this much
    /// time since the last one, whatever the state's size (four times as much past the hour's budget).
    static func delay(lastBytes: Int, lastDuration: TimeInterval, sinceLastEnd: TimeInterval,
                      bytesLastHour: Int = 0, within: TimeInterval? = nil) -> TimeInterval {
        var gap = minGap(lastBytes: lastBytes, lastDuration: lastDuration)
        var within = within
        if lastBytes > smallStateBytes, bytesLastHour > freeBytesPerHour {
            within = within.map { $0 * 4 }
            gap = max(gap, min(maxSustainedGap, Double(lastBytes) / Double(sustainedBytesPerHour) * 3600))
        }
        if let within { gap = min(gap, within) }
        return max(baseDelay, gap - max(0, sinceLastEnd))
    }

    /// What the last export cost (written by `StatePersister`, read when a debounce is armed).
    struct Stats: Sendable {
        var bytes = 0; var duration: TimeInterval = 0; var endedAt: TimeInterval = 0
        /// (when, bytes) of the exports of the past hour.
        var recent: [(at: TimeInterval, bytes: Int)] = []

        mutating func record(bytes: Int, duration: TimeInterval, endedAt: TimeInterval) {
            self.bytes = bytes; self.duration = duration; self.endedAt = endedAt
            recent.append((endedAt, bytes))
            recent.removeAll { $0.at <= endedAt - 3600 }
        }
        func bytesLastHour(now: TimeInterval) -> Int {
            recent.reduce(0) { $0 + ($1.at > now - 3600 ? $1.bytes : 0) }
        }
        func delay(now: TimeInterval, within: TimeInterval? = nil) -> TimeInterval {
            guard endedAt > 0 else { return PersistCadence.baseDelay }
            return PersistCadence.delay(lastBytes: bytes, lastDuration: duration, sinceLastEnd: now - endedAt,
                                        bytesLastHour: bytesLastHour(now: now), within: within)
        }
    }
    private static let stats = OSAllocatedUnfairLock(initialState: Stats())

    static func record(bytes: Int, duration: TimeInterval, endedAt: TimeInterval = Date().timeIntervalSince1970) {
        stats.withLock { $0.record(bytes: bytes, duration: duration, endedAt: endedAt) }
    }

    /// The debounce for a persist requested now.
    static func currentDelay(within: TimeInterval? = nil, now: TimeInterval = Date().timeIntervalSince1970) -> TimeInterval {
        stats.withLock { $0 }.delay(now: now, within: within)
    }
    /// Is the state small enough that nobody needs to wait for an export? (True until one has run.)
    static var stateIsSmall: Bool { stats.withLock { $0.bytes } <= smallStateBytes }
    /// Has the wait since the last export passed? For a long job that saves as it goes.
    static var due: Bool { currentDelay() <= baseDelay }
}

import Foundation

/// When the feed suggests adding a profile photo: only once there is a friend to see it, only while there is no photo,
/// and rarely. "Not now" hides it for a month, and the third one hides it for good.
struct PhotoNudge: Codable, Equatable {
    static let rest: TimeInterval = 30 * 24 * 3600
    static let maxDismissals = 3

    var dismissals = 0
    var lastDismissed: Date?

    func isDue(hasPhoto: Bool, friends: Int, now: Date = Date()) -> Bool {
        guard !hasPhoto, friends > 0, dismissals < Self.maxDismissals else { return false }
        guard let last = lastDismissed else { return true }
        return now.timeIntervalSince(last) >= Self.rest
    }

    mutating func dismiss(now: Date = Date()) {
        dismissals += 1
        lastDismissed = now
    }
}

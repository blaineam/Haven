import Foundation

/// Which accounts belong to which circle, mirrored where the Notification Service Extension can read
/// it. A signed push proves WHO sealed it (`SharedPushSenders`), not that they are in the circle the
/// payload names: any contact can sign a banner that claims another circle's id. So before a banner
/// shows a sender, a preview or a tap route for a circle, the signer must be a member of THAT circle.
///
/// Stored as a small file in the App Group container (same conventions as `SharedLockedCircles`: not
/// backed up, protected until first unlock). The app rewrites it whenever membership changes and at
/// launch. A missing, unreadable or malformed file is "unknown", and unknown fails closed: every
/// circle-bound push then reads as the generic "New activity" until Haven has run once.
enum SharedCircleMembers {
    static let appGroup = "group.com.blaineam.kith"
    private static let fileName = "haven-circle-members.json"

    /// Tests point this at a scratch directory instead of the App Group container.
    nonisolated(unsafe) static var directoryOverride: URL?

    private static func fileURL() -> URL? {
        let base = directoryOverride ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
        return base?.appendingPathComponent(fileName)
    }

    /// Lowercased, de-duplicated, sorted: the same input always encodes to the same bytes.
    static func normalized(_ circles: [String: [String]]) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for (cid, members) in circles where !cid.isEmpty {
            out[cid] = Array(Set(members.map { $0.lowercased() }.filter { !$0.isEmpty })).sorted()
        }
        return out
    }

    private static func encode(_ circles: [String: [String]]) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["v": 1, "circles": normalized(circles)], options: [.sortedKeys])
    }

    /// App side: replace the stored map. Skips the write when unchanged. Returns whether the file now
    /// holds exactly `circles` (false = could not be written; the extension keeps failing closed).
    @discardableResult
    static func write(_ circles: [String: [String]]) -> Bool {
        guard let url = fileURL(), let data = encode(circles) else { return false }
        if let existing = try? Data(contentsOf: url), existing == data { return true }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { return false }
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        var u = url; try? u.setResourceValues(v)
        return (try? Data(contentsOf: url)) == data
    }

    /// The membership map, or nil when the mirror is missing or unreadable ("unknown").
    static func readState() -> [String: Set<String>]? {
        guard let url = fileURL(), let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["v"] as? Int == 1, let raw = obj["circles"] as? [String: [String]] else { return nil }
        return raw.mapValues { Set($0) }
    }

    static func clear() { if let url = fileURL() { try? FileManager.default.removeItem(at: url) } }

    /// May this signer speak in this circle? Unknown state, unknown circle or a signer outside the
    /// member list all answer no.
    static func isMember(accountHex: String, circleId: String, state: [String: Set<String>]?) -> Bool {
        guard let state, let members = state[circleId] else { return false }
        return members.contains(accountHex.lowercased())
    }
}

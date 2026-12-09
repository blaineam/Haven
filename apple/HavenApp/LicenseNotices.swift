import Foundation

/// Pure helpers for the open-source notices screen, kept apart from SwiftUI so a logic test can pin them.
enum LicenseNotices {
    /// Cuts the notices text into pieces of at most `per` lines, so a lazy stack lays out only what is
    /// on screen. Joining the pieces with "\n" gives back the original text exactly.
    static func chunk(_ text: String, lines per: Int) -> [String] {
        precondition(per > 0)
        var out: [String] = []
        var cur: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            cur.append(line)
            if cur.count >= per { out.append(cur.joined(separator: "\n")); cur.removeAll(keepingCapacity: true) }
        }
        if !cur.isEmpty { out.append(cur.joined(separator: "\n")) }
        return out
    }
}

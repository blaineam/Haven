import Foundation

/// Who a DM is with, read from the DM's own id.
///
/// A `dm:` id is the sorted account ids of everyone in it, so it always names the people even while the engine
/// can't list them yet: a DM opened with a contact whose keys this device doesn't hold (their Haven hasn't
/// answered since a reinstall or a lost history) is a circle with no members. Titles and pictures used to come
/// from the members alone, so every such thread read "Direct message" and looked like every other one.
///
/// Pure rules, no engine and no stores.
enum DMParticipants {
    /// The account ids in a DM's id, lowercased. Empty when it isn't a well-formed `dm:` id (the old ids held
    /// shortened prefixes, which name nobody for certain).
    static func ids(_ circleId: String) -> [String] {
        guard circleId.hasPrefix("dm:") else { return [] }
        let parts = circleId.dropFirst(3).split(separator: "-", omittingEmptySubsequences: false).map { $0.lowercased() }
        guard parts.count >= 2, parts.allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) else { return [] }
        return parts
    }

    /// Everyone in the DM but me: the known members first, in their order, then the people only the id names.
    /// An id that says nothing about me (or a device that doesn't know its own id yet) falls back to the members.
    static func others(circleId: String, me: String, members: [String]) -> [String] {
        let mine = me.lowercased()
        let known = members.map { $0.lowercased() }.filter { $0 != mine }
        let named = ids(circleId)
        guard !mine.isEmpty, named.contains(mine) else { return known }
        var seen = Set<String>()
        return (known.filter(named.contains) + named.filter { $0 != mine }).filter { seen.insert($0).inserted }
    }

    /// The people a DM's id names who aren't members yet although the engine now holds their keys (`reachable`):
    /// they became known after the thread was opened, and nothing else would ever add them.
    static func joinable(circleId: String, me: String, members: [String], reachable: Set<String>) -> [String] {
        let known = Set(members.map { $0.lowercased() })
        let mine = me.lowercased()
        let named = ids(circleId)
        guard !mine.isEmpty, named.contains(mine) else { return [] }
        return named.filter { $0 != mine && !known.contains($0) && reachable.contains($0) }
    }

    /// "Alice", "Alice & Bob", "Alice, Bob & Carol".
    static func title(names: [String]) -> String {
        let names = names.sorted()
        switch names.count {
        case 0: return "Direct message"
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " & " + names[names.count - 1]
        }
    }
}

/// Finding a person by the start of their account id, which is all a post or message carries.
enum NodePrefix {
    /// An empty prefix matches nobody. Every id starts with "", so a lookup with no id used to answer with the
    /// first contact in the list, and showed that person's photo.
    static func matches(_ idHex: String, _ prefix: String) -> Bool {
        !prefix.isEmpty && idHex.hasPrefix(prefix)
    }
}

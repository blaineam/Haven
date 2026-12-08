import Foundation

/// Shape rules for the coordinates a push names (the sender chose them; the extension must not treat them as free input).
enum PushHintShape {
    /// A mailbox key named by a push must sit directly under the circle's own prefix and be made of
    /// plain key characters: no `..`, no empty segments, no query or fragment, bounded length.
    static func mailboxKeyAcceptable(_ mk: String, circleId: String) -> Bool {
        let prefix = "haven/mailbox/\(circleId)/"
        guard mk.count <= 512, mk.hasPrefix(prefix), !circleId.isEmpty, !circleId.contains("/"), !circleId.contains("..") else { return false }
        let rest = mk.dropFirst(prefix.count)
        guard !rest.isEmpty, rest.count <= 256, !rest.contains(".."), !rest.hasPrefix("/"), !rest.hasSuffix("/"),
              !rest.contains("//") else { return false }
        return rest.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 90)
                || ($0.value >= 97 && $0.value <= 122) || $0 == "_" || $0 == "-" || $0 == "/"
        }
    }
}

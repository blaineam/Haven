import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// What a circle member's relay announce (frame 19) may change on this device.
///
/// An announce is sealed to the circle, so any member can send one for any relay id. These rules keep
/// a member from re-pointing a relay we already use at a host of their choosing, or from planting
/// loopback / link-local / metadata addresses as fetch targets:
///   * a relay whose endpoints we already hold is updated only by its OWNER (the announced id is the
///     sender's own id or one of the sender's own authorized devices) or by one of MY devices;
///   * announced HTTP media URLs must be `https://` on a host that is not a private/loopback/link-local
///     IP literal; plain `http://` is accepted only for a relay the user added directly;
///   * DERP must be `https://` and TURN `turn:`/`turns:` on such a host.
/// A relay we have never held an interface for may be learned from any member (pooling), subject to
/// the URL rules. Pasting a relay by hand (the user's own action) is checked by `acceptableHttpUrl`
/// with `allowLoopback`, so a local relay on this machine still works.
enum RelayAnnounceTrust {
    /// True when `senderHex` may speak for `relayHex`: it is the relay itself or an account whose
    /// authorized devices include it. `deviceIds` maps an account id to its authorized device ids.
    static func senderOwnsRelay(senderHex: String, relayHex: String, deviceIds: [String: [String]]) -> Bool {
        let s = senderHex.lowercased(), r = relayHex.lowercased()
        guard !s.isEmpty, !r.isEmpty else { return false }
        if s == r { return true }
        // The sender may be an account (its devices include the relay) or one of an account's devices.
        for (account, devices) in deviceIds {
            let all = Set(devices.map { $0.lowercased() } + [account.lowercased()])
            if all.contains(s), all.contains(r) { return true }
        }
        return false
    }

    /// May this announce replace the endpoints of a relay we already hold an interface for?
    static func mayUpdateKnownRelay(senderHex: String, relayHex: String, myDeviceHexes: Set<String>,
                                    deviceIds: [String: [String]]) -> Bool {
        if myDeviceHexes.contains(senderHex.lowercased()) { return true }
        return senderOwnsRelay(senderHex: senderHex, relayHex: relayHex, deviceIds: deviceIds)
    }

    // MARK: URL rules

    private static func ipv4(_ host: String) -> in_addr? {
        var a = in_addr()
        return host.withCString { inet_pton(AF_INET, $0, &a) } == 1 ? a : nil
    }
    private static func ipv6(_ host: String) -> in6_addr? {
        var a = in6_addr()
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return bare.withCString { inet_pton(AF_INET6, $0, &a) } == 1 ? a : nil
    }
    private static func isPrivateLAN(_ a: in_addr) -> Bool {
        let n = UInt32(bigEndian: a.s_addr)
        let a0 = UInt8((n >> 24) & 0xFF), a1 = UInt8((n >> 16) & 0xFF)
        return a0 == 10 || (a0 == 172 && (16...31).contains(a1)) || (a0 == 192 && a1 == 168)
    }

    /// A host that is not an IP literal passes (names cannot be judged here); an IP literal must be public.
    private static func hostIsPublic(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".internal") { return false }
        if let a = ipv4(h) { return LinkSafety.isPubliclyRoutable(v4: a) }
        if let a = ipv6(h) { return LinkSafety.isPubliclyRoutable(v6: a) }
        // Dotted-number forms inet_pton refuses (0x7f.1, 2130706433) are not valid public names either.
        if h.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
        return true
    }

    /// Whether one HTTP media URL is acceptable. Announced URLs (another member's frame 19, a relay's
    /// own published interface) must be `https://` on a public host. Only a relay the USER added
    /// directly (`userAdded`, e.g. pasted in Settings) may also use plain `http://` on a private LAN
    /// address or loopback (a relay on this network or this machine).
    static func acceptableHttpUrl(_ s: String, userAdded: Bool = false) -> Bool {
        guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty,
              u.user == nil, u.password == nil else { return false }
        let h = host.lowercased()
        if scheme == "https" { return hostIsPublic(host) }
        guard scheme == "http", userAdded else { return false }
        if h == "localhost" || h == "::1" || h == "[::1]" { return true }
        guard let a = ipv4(h) else { return false }
        return UInt32(bigEndian: a.s_addr) >> 24 == 127 || isPrivateLAN(a)
    }

    // MARK: Migration of stored plain-http URLs

    /// The `https://` form of a stored `http://` URL on a PUBLIC host (same host and port), or nil when
    /// the URL is already https, is not http, or names a private/loopback/link-local host (those are
    /// left exactly as stored: they can only be a relay the user added directly).
    static func httpsCandidate(for s: String) -> String? {
        guard var c = URLComponents(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme?.lowercased() == "http", let host = c.host, !host.isEmpty, hostIsPublic(host) else { return nil }
        c.scheme = "https"
        if c.port == 80 { c.port = nil }
        return c.string
    }

    /// Upgrade stored URLs: each public `http://` URL is replaced by its `https://` form once
    /// `answersHttps` says that host answers, and the http entry is dropped. A URL that cannot be
    /// upgraded stays as it was (a relay is never lost), and duplicates are removed.
    static func migrateStoredUrls(_ urls: [String], answersHttps: (String) -> Bool) -> [String] {
        var out: [String] = []
        for u in urls {
            var use = u
            if let https = httpsCandidate(for: u), answersHttps(https) { use = https }
            if !out.contains(use) { out.append(use) }
        }
        return out
    }

    static func acceptableDerpUrl(_ s: String) -> Bool {
        guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              u.scheme?.lowercased() == "https", let host = u.host, !host.isEmpty,
              u.user == nil, u.password == nil else { return false }
        return hostIsPublic(host)
    }

    static func acceptableTurnUrl(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let r = t.range(of: ":"), ["turn", "turns"].contains(String(t[..<r.lowerBound]).lowercased()) else { return false }
        var rest = String(t[r.upperBound...])
        if let q = rest.firstIndex(of: "?") { rest = String(rest[..<q]) }
        var host = rest
        if rest.hasPrefix("[") , let end = rest.firstIndex(of: "]") { host = String(rest[rest.startIndex...end]) }
        else if let c = rest.lastIndex(of: ":"), rest.filter({ $0 == ":" }).count == 1 { host = String(rest[..<c]) }
        return !host.isEmpty && hostIsPublic(host)
    }
}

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
///   * announced HTTP media URLs must be `https://` on a PUBLIC host, judged by core's one shared
///     predicate (`relay_announce_url_ok`, haven-p2p `relayurl`: every numeric IPv4 form, mapped and
///     transition IPv6, RFC 1918, CGNAT, link-local, `.local` names, userinfo, ports); plain `http://`
///     is accepted only for a relay the user added directly;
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
    private static func isPrivateLAN(_ a: in_addr) -> Bool {
        let n = UInt32(bigEndian: a.s_addr)
        let a0 = UInt8((n >> 24) & 0xFF), a1 = UInt8((n >> 16) & 0xFF)
        return a0 == 10 || (a0 == 172 && (16...31).contains(a1)) || (a0 == 192 && a1 == 168)
    }

    /// The judge of an address a circle ANNOUNCEMENT may teach: core's shared predicate through the FFI.
    /// Remote data only; a relay the user typed in or scanned is not judged by it. The logic-test
    /// bundle has no FFI, so there it fails closed until a test installs a stand-in.
    protocol AnnouncePolicy {
        func urlOk(_ url: String, alreadyHeld: [String]) -> Bool
        func derpOk(_ url: String) -> Bool
        func turnOk(_ url: String) -> Bool
    }
    struct CorePolicy: AnnouncePolicy {
        #if HAVEN_LOGIC_TESTS
        func urlOk(_ url: String, alreadyHeld: [String]) -> Bool { false }
        func derpOk(_ url: String) -> Bool { false }
        func turnOk(_ url: String) -> Bool { false }
        #else
        func urlOk(_ url: String, alreadyHeld: [String]) -> Bool { relayAnnounceUrlOk(url: url, alreadyHeld: alreadyHeld) }
        func derpOk(_ url: String) -> Bool { relayAnnounceDerpOk(url: url) }
        func turnOk(_ url: String) -> Bool { relayAnnounceTurnOk(url: url) }
        #endif
    }
    nonisolated(unsafe) static var announcePolicy: AnnouncePolicy = CorePolicy()

    /// Whether one HTTP media URL is acceptable. Announced URLs (another member's frame 19, a relay's
    /// own published interface) must be `https://` on a public host (`alreadyHeld`: the URLs this
    /// device already stores for that same relay, which keep a private or CGNAT address the owner
    /// already uses). Only a relay the USER added directly (`userAdded`, e.g. pasted in Settings) is
    /// not judged by the announce rule: it may use https on a LAN or Tailscale address, and plain
    /// `http://` on a private LAN address or loopback (a relay on this network or this machine).
    static func acceptableHttpUrl(_ s: String, userAdded: Bool = false, alreadyHeld: [String] = []) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: t),
              let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty,
              u.user == nil, u.password == nil else { return false }
        let h = host.lowercased()
        if scheme == "https" {
            if userAdded { return true }
            return announcePolicy.urlOk(t, alreadyHeld: alreadyHeld)
        }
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
              c.scheme?.lowercased() == "http", let host = c.host, !host.isEmpty else { return nil }
        c.scheme = "https"
        if c.port == 80 { c.port = nil }
        // Only a PUBLIC host is upgraded (the shared predicate); private ones stay as stored.
        guard let https = c.string, announcePolicy.urlOk(https, alreadyHeld: []) else { return nil }
        return https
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
        announcePolicy.derpOk(s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func acceptableTurnUrl(_ s: String) -> Bool {
        announcePolicy.turnOk(s.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

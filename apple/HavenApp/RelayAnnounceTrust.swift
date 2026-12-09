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
        /// A relay's own interface document (remote data too): `ownerAdded` relays may name LAN /
        /// tailnet / `.local` addresses; every other relay is held to the public-https rule. Never
        /// loopback or metadata.
        func interfaceUrlOk(_ url: String, ownerAdded: Bool) -> Bool
        func interfaceDerpOk(_ url: String, ownerAdded: Bool) -> Bool
        func interfaceTurnOk(_ url: String, ownerAdded: Bool) -> Bool
        /// One-time upgrade rule for a relay saved before entries recorded who added them: keep owner
        /// trust only when a stored address fails the public-https rule or is a Tailscale name (an
        /// announcement could not have taught it).
        func legacyKeepsOwnerTrust(httpUrls: [String], derpUrl: String, turnUrls: [String]) -> Bool
        /// For an entry that lost owner trust in that upgrade: is its provenance really unknown (it is
        /// addressed by a public-looking DNS name)? It is then marked unsure, and the owner is asked once
        /// if a connection to it is later refused for a private answer.
        func legacyNeedsDecision(httpUrls: [String], derpUrl: String, turnUrls: [String]) -> Bool
        /// Is `ip` refused for an ordinary name only because it is a private or tailnet address?
        func dnsAnswerNeedsOwner(name: String, ip: String) -> Bool
        /// May a connection made for the NAME `name` go to the resolved address `ip`?
        func dnsAnswerOk(name: String, ip: String, ownerTrusted: Bool) -> Bool
    }
    struct CorePolicy: AnnouncePolicy {
        #if HAVEN_LOGIC_TESTS
        func urlOk(_ url: String, alreadyHeld: [String]) -> Bool { false }
        func derpOk(_ url: String) -> Bool { false }
        func turnOk(_ url: String) -> Bool { false }
        func interfaceUrlOk(_ url: String, ownerAdded: Bool) -> Bool { false }
        func interfaceDerpOk(_ url: String, ownerAdded: Bool) -> Bool { false }
        func interfaceTurnOk(_ url: String, ownerAdded: Bool) -> Bool { false }
        func legacyKeepsOwnerTrust(httpUrls: [String], derpUrl: String, turnUrls: [String]) -> Bool { false }
        func legacyNeedsDecision(httpUrls: [String], derpUrl: String, turnUrls: [String]) -> Bool { false }
        func dnsAnswerNeedsOwner(name: String, ip: String) -> Bool { false }
        func dnsAnswerOk(name: String, ip: String, ownerTrusted: Bool) -> Bool { false }
        #else
        func urlOk(_ url: String, alreadyHeld: [String]) -> Bool { relayAnnounceUrlOk(url: url, alreadyHeld: alreadyHeld) }
        func derpOk(_ url: String) -> Bool { relayAnnounceDerpOk(url: url) }
        func turnOk(_ url: String) -> Bool { relayAnnounceTurnOk(url: url) }
        func interfaceUrlOk(_ url: String, ownerAdded: Bool) -> Bool { relayInterfaceUrlOk(url: url, ownerAdded: ownerAdded) }
        func interfaceDerpOk(_ url: String, ownerAdded: Bool) -> Bool { relayInterfaceDerpOk(url: url, ownerAdded: ownerAdded) }
        func interfaceTurnOk(_ url: String, ownerAdded: Bool) -> Bool { relayInterfaceTurnOk(url: url, ownerAdded: ownerAdded) }
        func legacyKeepsOwnerTrust(httpUrls: [String], derpUrl: String, turnUrls: [String]) -> Bool {
            relayLegacyEntryKeepsOwnerTrust(httpUrls: httpUrls, derpUrl: derpUrl, turnUrls: turnUrls)
        }
        func legacyNeedsDecision(httpUrls: [String], derpUrl: String, turnUrls: [String]) -> Bool {
            relayLegacyEntryNeedsOwnerDecision(httpUrls: httpUrls, derpUrl: derpUrl, turnUrls: turnUrls)
        }
        func dnsAnswerNeedsOwner(name: String, ip: String) -> Bool { relayDnsAnswerNeedsOwner(name: name, ip: ip) }
        func dnsAnswerOk(name: String, ip: String, ownerTrusted: Bool) -> Bool { relayDnsAnswerOk(name: name, ip: ip, ownerTrusted: ownerTrusted) }
        #endif
    }
    nonisolated(unsafe) static var announcePolicy: AnnouncePolicy = CorePolicy()

    /// What a relay entry's owner flag becomes once provenance is recorded. An explicit flag stands. An
    /// entry saved before the flag existed (`stored == nil`) may have come from a circle announcement,
    /// so it keeps owner trust only when an address it stores could NOT have been taught by one (it
    /// fails the public-https rule: a LAN, tailnet, plain-http or bare-name address can only have been
    /// typed, scanned or hosted by the owner). A Tailscale name (`*.ts.net`) counts as typed too.
    /// Every other legacy entry becomes an announced relay; one addressed only by a public-looking DNS name
    /// is also marked unsure (see `settledOwnerTrustUnsure`), because it may be a home-network relay.
    static func settledOwnerAdded(stored: Bool?, httpUrls: [String], derpUrl: String, turnUrls: [String]) -> Bool {
        if let stored { return stored }
        return announcePolicy.legacyKeepsOwnerTrust(httpUrls: httpUrls, derpUrl: derpUrl, turnUrls: turnUrls)
    }

    /// Whether an entry the upgrade turned into an announced relay should be marked "unsure": its address
    /// is a public-looking DNS name, which an announcement and a split-horizon home network both explain.
    /// It does nothing unless a connection to it is later refused for a private answer.
    static func settledOwnerTrustUnsure(ownerAdded: Bool, httpUrls: [String], derpUrl: String, turnUrls: [String]) -> Bool {
        !ownerAdded && announcePolicy.legacyNeedsDecision(httpUrls: httpUrls, derpUrl: derpUrl, turnUrls: turnUrls)
    }

    /// The owner's one question: an entry an upgrade could not place (`unsure`), that is not the owner's, and
    /// whose name (any stored address) has since been refused for a private or tailnet answer.
    static func awaitsOwnerDecision(unsure: Bool, ownerAdded: Bool, active: Bool, urls: [String], refusedHosts: Set<String>) -> Bool {
        guard unsure, !ownerAdded, active else { return false }
        return urls.contains { u in
            guard let h = URL(string: u)?.host?.lowercased() else { return false }
            return refusedHosts.contains(h)
        }
    }

    /// True when some answer for `host` is refused only because it is a private or tailnet address.
    static func refusedForPrivateAnswer(host: String, answers: [String]) -> Bool {
        !isIpLiteral(host) && answers.contains { announcePolicy.dnsAnswerNeedsOwner(name: host.lowercased(), ip: $0) }
    }

    /// May this relay go in a frame 37 (the account's own devices)? Only a relay the owner added: one
    /// that a circle announcement introduced is never vouched for to my other devices. A flag that is
    /// not settled yet counts as not owner-added.
    static func mayTeachMyDevices(hex: String, isOwnerAdded: Bool) -> Bool {
        isOwnerAdded && hex.count == 64 && !hex.hasPrefix("s3:")
    }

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

    // MARK: A relay's own interface document

    /// The addresses a relay's self-published interface document may teach, each judged by core's shared
    /// predicate and by who added the relay (`ownerAdded`: only a relay the owner typed in, scanned or
    /// hosts themselves). An announced relay never gets more than a circle announcement could teach, so
    /// "already held" can no longer promote it.
    static func interfaceUrls(_ urls: [String], ownerAdded: Bool) -> [String] {
        var out: [String] = []
        for u in urls.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        where announcePolicy.interfaceUrlOk(u, ownerAdded: ownerAdded) && !out.contains(u) { out.append(u) }
        return out
    }

    static func interfaceDerp(_ s: String?, ownerAdded: Bool) -> String? {
        guard let s else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return !t.isEmpty && announcePolicy.interfaceDerpOk(t, ownerAdded: ownerAdded) ? t : nil
    }

    static func interfaceTurn(_ urls: [String], ownerAdded: Bool) -> [String] {
        urls.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { announcePolicy.interfaceTurnOk($0, ownerAdded: ownerAdded) }
    }

    // MARK: Connect-time check of a DNS name

    /// True for a host that is an IP literal: those never reach a resolver, and are judged by the URL rules.
    static func isIpLiteral(_ host: String) -> Bool {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return h.contains(":") || (!h.isEmpty && h.allSatisfy { $0.isNumber || $0 == "." })
    }

    /// The first resolved address of `host` that a relay may not use, or nil when every answer is fine.
    /// Loopback, link-local (metadata), unspecified, multicast and reserved answers are refused for
    /// every name; private and CGNAT answers unless the name belongs to a relay the owner added.
    static func refusedAnswer(host: String, ownerTrusted: Bool, resolve: (String) -> [String]) -> String? {
        let h = host.lowercased()
        if isIpLiteral(h) { return nil }
        return resolve(h).first { !announcePolicy.dnsAnswerOk(name: h, ip: $0, ownerTrusted: ownerTrusted) }
    }

    /// The system resolver's answers for `host` (numeric text), via getaddrinfo.
    static func systemResolve(_ host: String) -> [String] {
        var hints = addrinfo(); hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(res) }
        var out: [String] = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let cur = p {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(cur.pointee.ai_addr, cur.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(cString: buf).split(separator: "%").first.map(String.init) ?? "")
            }
            p = cur.pointee.ai_next
        }
        return out
    }
}


/// The legacy request-signature setting of a relay this device hosts, decided before it serves. Pure
/// rules here (unit-tested); `RelayHost` reads and writes the stored values and calls the core.
enum HostedRelayLegacyAuth {
    static let explicitKey = "haven.hostedRelay.legacyAuth"

    /// The owner's explicit choice, or nil when they never set the switch.
    static func explicit(stored: Any?) -> Bool? { stored as? Bool }

    /// When this install first ran, in ms. A value already recorded is never changed. Otherwise an
    /// install that already held Haven's own state when the record was first made predates it (`0`,
    /// so the dated default keeps the legacy form ON for it) and a new one is stamped with `now`.
    static func installedMs(stored: UInt64?, hadPriorState: Bool, nowMs: UInt64) -> UInt64 {
        if let stored { return stored }
        return hadPriorState ? 0 : nowMs
    }

    /// 8 bytes, big endian: how the install date is kept in the keychain.
    static func encode(_ ms: UInt64) -> Data { withUnsafeBytes(of: ms.bigEndian) { Data($0) } }
    static func decode(_ data: Data) -> UInt64? {
        guard data.count == 8 else { return nil }
        return data.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}

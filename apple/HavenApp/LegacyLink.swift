import Foundation
import CryptoKit

/// The legacy same-seed device enrollment rail (frames 24 / 25). Pure rules, shared contract with
/// the core (`legacy_link_*` in haven-client): a request is bound to the account seed by a MAC, only
/// queued while the person has a "link a device" session open, and never authorizes anything until
/// they confirm that specific device. A grant is stored only if this device asked recently.
enum LegacyLink {
    static let ttlSeconds: UInt64 = 600
    static let maxPending = 8
    static let maxNameBytes = 128
    static let futureSlackSeconds: UInt64 = 60

    struct Request: Equatable {
        let bundle: Data
        let name: String
        let nodeHex: String
        let ts: UInt64
        let mac: Data
    }

    // MARK: Wire (u16 little-endian length prefixes, like every other frame body)

    private static func lp(_ d: inout Data, _ field: Data) {
        let n = UInt16(truncatingIfNeeded: field.count)
        d.append(UInt8(n & 0xff)); d.append(UInt8(n >> 8)); d.append(field)
    }
    private static func lpRead(_ d: Data, _ off: inout Int) -> Data? {
        guard d.count >= off + 2 else { return nil }
        let s = d.startIndex
        let n = Int(UInt16(d[s + off]) | UInt16(d[s + off + 1]) << 8)
        off += 2
        guard d.count >= off + n else { return nil }
        let f = d.subdata(in: (s + off)..<(s + off + n))
        off += n
        return f
    }
    private static func be64(_ v: UInt64) -> Data {
        Data((0..<8).map { UInt8(truncatingIfNeeded: v >> UInt64(56 - 8 * $0)) })
    }

    /// MAC under a key derived from the account seed (HKDF-extract with a fixed salt, then HMAC-SHA256).
    static func mac(seed: Data, ts: UInt64, bundle: Data, name: Data, hex: Data) -> Data {
        let key = HMAC<SHA256>.authenticationCode(for: seed, using: SymmetricKey(data: Data("haven-legacy-link-v1".utf8)))
        var data = be64(ts)
        for part in [bundle, name, hex] {
            var n = UInt32(part.count).bigEndian
            data.append(Data(bytes: &n, count: 4))
            data.append(part)
        }
        let m = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: Data(key)))
        return Data(m)
    }

    static func encode(seed: Data, bundle: Data, name: String, nodeHex: String, now: UInt64) -> Data {
        let nameB = Data(name.utf8.prefix(maxNameBytes)), hexB = Data(nodeHex.utf8)
        var p = Data()
        lp(&p, bundle); lp(&p, nameB); lp(&p, hexB); lp(&p, be64(now))
        lp(&p, mac(seed: seed, ts: now, bundle: bundle, name: nameB, hex: hexB))
        return p
    }

    /// Parse and fully check a frame-24 body. Nil = drop silently (old 3-field shape, stale, forged,
    /// wrong id, oversized name, or my own device).
    static func verify(_ payload: Data, seed: Data, myDeviceHex: String, now: UInt64) -> Request? {
        var off = 0
        guard let bundle = lpRead(payload, &off), let nameB = lpRead(payload, &off),
              let hexB = lpRead(payload, &off), let tsB = lpRead(payload, &off),
              let macB = lpRead(payload, &off), tsB.count == 8 else { return nil }
        let ts = tsB.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let age = now > ts ? now - ts : 0
        guard age <= ttlSeconds, ts <= now + futureSlackSeconds else { return nil }
        let want = mac(seed: seed, ts: ts, bundle: bundle, name: nameB, hex: hexB)
        guard constantTimeEqual(want, macB), nameB.count <= maxNameBytes,
              let hex = String(data: hexB, encoding: .utf8), !hex.isEmpty,
              hex.lowercased() != myDeviceHex.lowercased(),
              nodeHex(ofBundle: bundle).caseInsensitiveCompare(hex) == .orderedSame else { return nil }
        return Request(bundle: bundle, name: String(decoding: nameB, as: UTF8.self), nodeHex: hex, ts: ts, mac: macB)
    }

    static func nodeHex(ofBundle bundle: Data) -> String {
        bundle.prefix(32).map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    // MARK: Session + pending queue (primary side)

    struct Session {
        private(set) var openUntil: UInt64 = 0
        private(set) var pending: [Request] = []

        func isOpen(now: UInt64) -> Bool { now < openUntil }

        mutating func open(now: UInt64) { openUntil = now + ttlSeconds; pending = [] }
        mutating func close() { openUntil = 0; pending = [] }

        /// Queue a verified request (deduped by device id, capped). Only while the session is open.
        @discardableResult
        mutating func queue(_ r: Request, now: UInt64) -> Bool {
            guard isOpen(now: now), pending.count < maxPending,
                  !pending.contains(where: { $0.nodeHex.lowercased() == r.nodeHex.lowercased() }) else { return false }
            pending.append(r)
            return true
        }

        /// Take one request out for approval (or rejection). Nil when it is not queued or the session ended.
        mutating func take(nodeHex: String, now: UInt64) -> Request? {
            guard isOpen(now: now),
                  let i = pending.firstIndex(where: { $0.nodeHex.lowercased() == nodeHex.lowercased() }) else { return nil }
            return pending.remove(at: i)
        }
    }

    // MARK: Requesting side

    /// A frame-25 grant is acted on only if this device asked within the window, names this device,
    /// and carries a credential the account really signed for it.
    static func grantAcceptable(askedAt: UInt64, now: UInt64, targetHex: String, myDeviceHex: String,
                                credentialDeviceHex: String?) -> Bool {
        guard askedAt != 0, now >= askedAt, now - askedAt <= ttlSeconds else { return false }
        guard targetHex.lowercased() == myDeviceHex.lowercased(),
              let cred = credentialDeviceHex, cred.lowercased() == myDeviceHex.lowercased() else { return false }
        return true
    }
}

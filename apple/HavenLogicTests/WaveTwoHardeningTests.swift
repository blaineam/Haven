import XCTest
import CryptoKit

/// Wave-2 hardening rules: sealed side files, the locked-circle mirror, the inbox size gate, the legacy
/// device-link contract, relay announce trust and push hint shapes.
final class SealedSidecarTests: XCTestCase {
    private var dir: URL!
    private final class Keys: StateKeyStoring {
        var stored: Data?; var locked = false
        func read() -> StateKeyRead { locked ? .unavailable : (stored.map { .found($0) } ?? .notFound) }
        func create(_ key: Data) -> Bool { stored = key; return true }
    }
    private static let magic = Data("HSS1".utf8)
    private static let sealer = StateSealer(
        seal: { key, plain in magic + Data(plain.enumerated().map { $0.element ^ key[$0.offset % key.count] }) + key.prefix(4) },
        open: { key, sealed in
            guard sealed.starts(with: magic), sealed.count >= 8, sealed.suffix(4) == key.prefix(4) else { return nil }
            return Data(sealed.dropFirst(4).dropLast(4).enumerated().map { $0.element ^ key[$0.offset % key.count] })
        },
        isSealed: { $0.starts(with: magic) })
    private func vault(_ k: Keys) -> StateAtRest {
        let v = StateAtRest(sealer: Self.sealer, keys: k)
        v.makeKey = { Data((0..<32).map { UInt8($0 &+ 3) }) }
        return v
    }
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("side-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testQueuedTextIsSealedOnDiskAndReadsBack() throws {
        let url = dir.appendingPathComponent("haven-scheduled.json")
        let v = vault(Keys())
        let plain = Data(#"[{"body":"meet at the park"}]"#.utf8)
        XCTAssertEqual(SealedSidecar.read(url, vault: v), .absent)
        XCTAssertTrue(SealedSidecar.write(plain, to: url, vault: v))
        XCTAssertNil(try Data(contentsOf: url).range(of: Data("park".utf8)), "no plaintext in the file")
        XCTAssertEqual(SealedSidecar.read(url, vault: v), .data(plain))
    }

    func testLegacyPlaintextFileStillLoadsAndTheNextWriteSealsIt() throws {
        let url = dir.appendingPathComponent("haven-held-posts.json")
        let legacy = Data("[]".utf8)
        try legacy.write(to: url)
        let v = vault(Keys())
        XCTAssertEqual(SealedSidecar.read(url, vault: v), .data(legacy))
        XCTAssertTrue(SealedSidecar.write(Data("[1]".utf8), to: url, vault: v))
        XCTAssertTrue(Self.sealer.isSealed(try Data(contentsOf: url)))
    }

    func testLockedKeyIsBlockedAndNeverOverwritten() throws {
        let url = dir.appendingPathComponent("haven-activity.json")
        let keys = Keys(); let v = vault(keys)
        XCTAssertTrue(SealedSidecar.write(Data("[\"a\"]".utf8), to: url, vault: v))
        let before = try Data(contentsOf: url)
        keys.locked = true
        XCTAssertEqual(SealedSidecar.read(url, vault: v), .blocked)
        XCTAssertFalse(SealedSidecar.write(Data("[]".utf8), to: url, vault: v))
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testSidecarNamesAreCoveredByTheBackupRule() {
        for n in ["haven-scheduled.json", "haven-held-posts.json", "haven-activity.json"] {
            XCTAssertTrue(StateAtRest.isSidecarFileName(n))
        }
        XCTAssertFalse(StateAtRest.isSidecarFileName("haven-feed.json"))
    }
}

final class LockedCircleMirrorTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SharedLockedCircles.directoryOverride = dir
    }
    override func tearDownWithError() throws {
        SharedLockedCircles.directoryOverride = nil
        try? FileManager.default.removeItem(at: dir)
    }

    func testMissingMirrorIsUnknownNotEmpty() {
        XCTAssertNil(SharedLockedCircles.readState())
        XCTAssertEqual(SharedLockedCircles.read(), [])
    }

    func testRestoredDefaultsWithAnEmptyMirrorRebuildTheLockedSet() {
        // A backup brings back the lock flags (UserDefaults) but not the mirror.
        let restoredFlags = ["vault": true, "family": false, "work": true]
        XCTAssertNil(SharedLockedCircles.readState())
        XCTAssertTrue(SharedLockedCircles.sync(with: restoredFlags))
        XCTAssertEqual(SharedLockedCircles.readState(), ["vault", "work"])
    }

    func testSyncIsIdempotentAndFollowsChanges() {
        XCTAssertTrue(SharedLockedCircles.sync(with: ["a": true]))
        XCTAssertTrue(SharedLockedCircles.sync(with: ["a": true]))
        XCTAssertEqual(SharedLockedCircles.readState(), ["a"])
        XCTAssertTrue(SharedLockedCircles.sync(with: ["a": false]))
        XCTAssertEqual(SharedLockedCircles.readState(), [])
    }

    func testDamagedMirrorReadsAsUnknown() throws {
        try Data("not json".utf8).write(to: dir.appendingPathComponent("haven-locked-circles.json"))
        XCTAssertNil(SharedLockedCircles.readState())
    }

    func testUnknownLockSetFailsClosedToHiddenPreview() throws {
        let payload = Data(#"{"t":"Mom","b":"secret text","c":"family","k":"post"}"#.utf8)
        let hidden = NotificationPayloadCodec.decode(payload, lockedCircles: nil)
        XCTAssertEqual(hidden?.redactedForLock, true)
        XCTAssertFalse(hidden?.fullBody.contains("secret") ?? true)
        // Known and not locked: normal banner. Known and locked: hidden.
        XCTAssertEqual(NotificationPayloadCodec.decode(payload, lockedCircles: [])?.redactedForLock, false)
        XCTAssertEqual(NotificationPayloadCodec.decode(payload, lockedCircles: ["family"])?.redactedForLock, true)
        // A payload that names no circle (call fallback) is unaffected by an unknown set.
        let call = Data(#"{"t":"Mom","h":"abcd"}"#.utf8)
        XCTAssertEqual(NotificationPayloadCodec.decode(call, lockedCircles: nil)?.kind, "call")
    }
}

final class InboxAndHintShapeTests: XCTestCase {
    func testInboxRefusesEmptyAndOversizedEnvelopes() {
        XCTAssertFalse(SharedInbox.acceptable(Data()))
        XCTAssertTrue(SharedInbox.acceptable(Data(repeating: 1, count: 4000)))
        XCTAssertFalse(SharedInbox.acceptable(Data(repeating: 1, count: SharedInbox.maxEnvelopeBytes + 1)))
        XCTAssertEqual(NotificationPayloadCodec.maxInlineEventBytes, SharedInbox.maxEnvelopeBytes)
    }

    func testMailboxKeyMustSitUnderTheCircleWithPlainCharacters() {
        let ok = "haven/mailbox/c1/0123abcdef"
        XCTAssertTrue(PushHintShape.mailboxKeyAcceptable(ok, circleId: "c1"))
        XCTAssertTrue(PushHintShape.mailboxKeyAcceptable("haven/mailbox/dm:ab/0123", circleId: "dm:ab"))
        for bad in ["haven/mailbox/c2/0123", "haven/mailbox/c1/", "haven/mailbox/c1/../c2/x", "haven/mailbox/c1//x",
                    "haven/mailbox/c1/x?y=1", "haven/mailbox/c1/x#f", "haven/mailbox/c1/a b",
                    "haven/mailbox/c1/" + String(repeating: "a", count: 300)] {
            XCTAssertFalse(PushHintShape.mailboxKeyAcceptable(bad, circleId: "c1"), bad)
        }
        XCTAssertFalse(PushHintShape.mailboxKeyAcceptable("haven/mailbox/../x/0123", circleId: ".."))
    }
}

final class LegacyLinkTests: XCTestCase {
    private let seed = Data((0..<32).map { UInt8($0) })
    private let bundle = Data((0..<96).map { UInt8(($0 &* 7) & 0xff) })
    private var hex: String { LegacyLink.nodeHex(ofBundle: bundle) }
    private let now: UInt64 = 1_800_000_000

    private func request(ts: UInt64? = nil, seed s: Data? = nil, name: String = "Laptop") -> Data {
        LegacyLink.encode(seed: s ?? seed, bundle: bundle, name: name, nodeHex: hex, now: ts ?? now)
    }

    /// Same vector as the core's `legacy_link_mac_cross_platform_vector` (and for Kotlin to match):
    /// seed 0..31, bundle[i] = (i*7)&0xff x96, name "Laptop", hex = lowercase hex of bundle[0..32], ts 1800000000.
    func testMacMatchesTheCoreVector() {
        let hexS = LegacyLink.nodeHex(ofBundle: bundle)
        let mac = LegacyLink.mac(seed: seed, ts: 1_800_000_000, bundle: bundle, name: Data("Laptop".utf8), hex: Data(hexS.utf8))
        XCTAssertEqual(mac.map { String(format: "%02x", $0) }.joined(),
                       "b5e04ddb1bc2eb1e0f996144efefb03dc7756c28fe0acbaedc5f47bb6ceb6388")
        // The wire body: u16-LE length-prefixed bundle, name, hex, 8-byte big-endian ts, mac.
        let body = LegacyLink.encode(seed: seed, bundle: bundle, name: "Laptop", nodeHex: hexS, now: 1_800_000_000)
        XCTAssertEqual(body.count, 2 + 96 + 2 + 6 + 2 + 64 + 2 + 8 + 2 + 32)
        XCTAssertEqual(body.suffix(32), mac)
    }

    func testAGenuineRequestVerifies() {
        let r = LegacyLink.verify(request(), seed: seed, myDeviceHex: "ff", now: now + 5)
        XCTAssertEqual(r?.nodeHex, hex)
        XCTAssertEqual(r?.name, "Laptop")
    }

    func testAStrangerWithoutTheSeedIsRefused() {
        let other = Data(repeating: 9, count: 32)
        XCTAssertNil(LegacyLink.verify(request(seed: other), seed: seed, myDeviceHex: "ff", now: now))
    }

    func testStaleFutureAndTamperedRequestsAreRefused() {
        XCTAssertNil(LegacyLink.verify(request(ts: now - 601), seed: seed, myDeviceHex: "ff", now: now))
        XCTAssertNotNil(LegacyLink.verify(request(ts: now - 600), seed: seed, myDeviceHex: "ff", now: now))
        XCTAssertNil(LegacyLink.verify(request(ts: now + 61), seed: seed, myDeviceHex: "ff", now: now))
        // A different name under the same MAC fails.
        var p = request()
        let nameOffset = 2 + bundle.count + 2
        p[p.startIndex + nameOffset] ^= 1
        XCTAssertNil(LegacyLink.verify(p, seed: seed, myDeviceHex: "ff", now: now))
    }

    func testTheOldThreeFieldShapeIsRefused() {
        var p = Data()
        for f in [bundle, Data("Laptop".utf8), Data(hex.utf8)] {
            p.append(UInt8(f.count & 0xff)); p.append(UInt8(f.count >> 8)); p.append(f)
        }
        XCTAssertNil(LegacyLink.verify(p, seed: seed, myDeviceHex: "ff", now: now))
    }

    func testTheIdMustBelongToTheBundleAndNotBeMyOwnDevice() {
        let wrongHex = LegacyLink.encode(seed: seed, bundle: bundle, name: "x", nodeHex: String(repeating: "ab", count: 32), now: now)
        XCTAssertNil(LegacyLink.verify(wrongHex, seed: seed, myDeviceHex: "ff", now: now))
        XCTAssertNil(LegacyLink.verify(request(), seed: seed, myDeviceHex: hex, now: now))
    }

    func testOversizedNameIsRefused() {
        let long = Data(repeating: 65, count: 129)
        var p = Data()
        func lp(_ f: Data) { p.append(UInt8(f.count & 0xff)); p.append(UInt8(f.count >> 8)); p.append(f) }
        var ts = Data(); for i in 0..<8 { ts.append(UInt8(truncatingIfNeeded: now >> UInt64(56 - 8 * i))) }
        lp(bundle); lp(long); lp(Data(hex.utf8)); lp(ts)
        lp(LegacyLink.mac(seed: seed, ts: now, bundle: bundle, name: long, hex: Data(hex.utf8)))
        XCTAssertNil(LegacyLink.verify(p, seed: seed, myDeviceHex: "ff", now: now))
    }

    func testNothingIsQueuedWithoutAnOpenSessionAndQueueIsBoundedAndDeduped() throws {
        let req = try XCTUnwrap(LegacyLink.verify(request(), seed: seed, myDeviceHex: "ff", now: now))
        var s = LegacyLink.Session()
        XCTAssertFalse(s.queue(req, now: now), "no session open")
        s.open(now: now)
        XCTAssertTrue(s.queue(req, now: now))
        XCTAssertFalse(s.queue(req, now: now), "deduped by device id")
        for i in 0..<20 {
            let r = LegacyLink.Request(bundle: bundle, name: "d", nodeHex: String(format: "%064x", i), ts: now, mac: Data())
            _ = s.queue(r, now: now)
        }
        XCTAssertEqual(s.pending.count, LegacyLink.maxPending)
        XCTAssertFalse(s.isOpen(now: now + LegacyLink.ttlSeconds))
        XCTAssertNil(s.take(nodeHex: hex, now: now + LegacyLink.ttlSeconds), "expired session approves nothing")
        s.close()
        XCTAssertTrue(s.pending.isEmpty)
    }

    func testAGrantIsAcceptedOnlyForARecentAskThatNamesThisDevice() {
        XCTAssertTrue(LegacyLink.grantAcceptable(askedAt: now, now: now + 30, targetHex: "aa", myDeviceHex: "aa", credentialDeviceHex: "aa"))
        XCTAssertFalse(LegacyLink.grantAcceptable(askedAt: 0, now: now, targetHex: "aa", myDeviceHex: "aa", credentialDeviceHex: "aa"), "never asked")
        XCTAssertFalse(LegacyLink.grantAcceptable(askedAt: now, now: now + 601, targetHex: "aa", myDeviceHex: "aa", credentialDeviceHex: "aa"), "stale ask")
        XCTAssertFalse(LegacyLink.grantAcceptable(askedAt: now, now: now, targetHex: "bb", myDeviceHex: "aa", credentialDeviceHex: "aa"), "not for me")
        XCTAssertFalse(LegacyLink.grantAcceptable(askedAt: now, now: now, targetHex: "aa", myDeviceHex: "aa", credentialDeviceHex: nil), "credential does not verify")
        XCTAssertFalse(LegacyLink.grantAcceptable(askedAt: now, now: now, targetHex: "aa", myDeviceHex: "aa", credentialDeviceHex: "cc"), "credential names another device")
    }
}

/// The logic-test bundle has no FFI, so the announce policy (core's shared predicate in the app) is a
/// stand-in here. It mirrors only the contract the Swift plumbing relies on; the real address rules
/// are pinned by the table tests in core (haven-p2p relayurl, haven_ffi relay_url).
struct StandInAnnouncePolicy: RelayAnnounceTrust.AnnouncePolicy {
    private func host(_ s: String) -> String? { URL(string: s)?.host?.lowercased() }
    private func isPublic(_ h: String) -> Bool {
        if h == "localhost" || h.hasSuffix(".internal") || h.hasSuffix(".local") || h.contains(":") || !h.contains(".") { return false }
        if h.allSatisfy({ $0.isNumber || $0 == "." }) {
            let p = h.split(separator: ".").compactMap { Int($0) }
            guard p.count == 4 else { return false }
            return !(p[0] == 10 || p[0] == 127 || p[0] == 0 || (p[0] == 169 && p[1] == 254) || (p[0] == 192 && p[1] == 168) || (p[0] == 100 && (64...127).contains(p[1])))
        }
        return true
    }
    func urlOk(_ url: String, alreadyHeld: [String]) -> Bool {
        guard url.hasPrefix("https://"), let u = URL(string: url), u.user == nil, let h = host(url) else { return false }
        if isPublic(h) { return true }
        return h.hasPrefix("192.168.") && alreadyHeld.contains(url)
    }
    func derpOk(_ url: String) -> Bool { urlOk(url, alreadyHeld: []) }
    func turnOk(_ url: String) -> Bool {
        guard url.hasPrefix("turn:") || url.hasPrefix("turns:"), let h = host("turn://" + url.drop(while: { $0 != ":" }).dropFirst().split(separator: "?")[0]) else { return false }
        return isPublic(h)
    }
    private func neverTaught(_ h: String) -> Bool {
        h == "localhost" || h.hasSuffix(".localhost") || h.hasPrefix("127.") || h.hasPrefix("169.254.") || h.hasPrefix("0.") || h == "::1" || h == "[::1]"
    }
    func interfaceUrlOk(_ url: String, ownerAdded: Bool) -> Bool {
        guard let u = URL(string: url), u.user == nil, let h = host(url), !neverTaught(h) else { return false }
        if url.hasPrefix("https://") { return ownerAdded || isPublic(h) }
        return ownerAdded && url.hasPrefix("http://")
    }
    func interfaceDerpOk(_ url: String, ownerAdded: Bool) -> Bool { interfaceUrlOk(url, ownerAdded: ownerAdded) }
    func interfaceTurnOk(_ url: String, ownerAdded: Bool) -> Bool {
        guard url.hasPrefix("turn:") || url.hasPrefix("turns:"),
              let h = host("turn://" + url.drop(while: { $0 != ":" }).dropFirst().split(separator: "?")[0]), !neverTaught(h) else { return false }
        return ownerAdded || isPublic(h)
    }
    private func isTailnetName(_ u: String) -> Bool {
        let h = (host(u) ?? host("turn://" + u.drop(while: { $0 != ":" }).dropFirst().split(separator: "?")[0]) ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return h.hasSuffix(".ts.net")
    }
    func legacyKeepsOwnerTrust(httpUrls: [String], derpUrl: String, turnUrls: [String]) -> Bool {
        httpUrls.contains { !urlOk($0, alreadyHeld: []) || isTailnetName($0) }
            || (!derpUrl.isEmpty && (!derpOk(derpUrl) || isTailnetName(derpUrl)))
            || turnUrls.contains { !turnOk($0) || isTailnetName($0) }
    }
    func legacyNeedsDecision(httpUrls: [String], derpUrl: String, turnUrls: [String]) -> Bool {
        if legacyKeepsOwnerTrust(httpUrls: httpUrls, derpUrl: derpUrl, turnUrls: turnUrls) { return false }
        return (httpUrls + [derpUrl]).compactMap { host($0) }.contains { h in !h.contains(":") && !h.allSatisfy { $0.isNumber || $0 == "." } }
    }
    func dnsAnswerNeedsOwner(name: String, ip: String) -> Bool {
        ip.hasPrefix("10.") || ip.hasPrefix("192.168.") || ip.hasPrefix("fd") || ip.hasPrefix("fc") || ip.hasPrefix("100.")
    }
    func dnsAnswerOk(name: String, ip: String, ownerTrusted: Bool) -> Bool {
        if ip.hasPrefix("127.") || ip == "::1" { return ownerTrusted || name == "localhost" }
        if ip.hasPrefix("169.254.") || ip.hasPrefix("0.") || ip.hasPrefix("fe80") { return false }
        let private4 = ip.hasPrefix("10.") || ip.hasPrefix("192.168.") || ip.hasPrefix("fd") || ip.hasPrefix("fc")
        return private4 ? ownerTrusted : true
    }
}

final class HostedRelayLegacyAuthTests: XCTestCase {
    func testTheOwnersChoiceIsReadOnlyWhenItIsABoolean() {
        XCTAssertNil(HostedRelayLegacyAuth.explicit(stored: nil))
        XCTAssertNil(HostedRelayLegacyAuth.explicit(stored: "off"))
        XCTAssertEqual(HostedRelayLegacyAuth.explicit(stored: false), false)
        XCTAssertEqual(HostedRelayLegacyAuth.explicit(stored: true), true)
    }

    func testAnInstallThatAlreadyHeldStatePredatesTheRecordAndANewOneDoesNot() {
        XCTAssertEqual(HostedRelayLegacyAuth.installedMs(stored: nil, hadPriorState: true, nowMs: 1_900_000_000_000), 0)
        XCTAssertEqual(HostedRelayLegacyAuth.installedMs(stored: nil, hadPriorState: false, nowMs: 1_900_000_000_000), 1_900_000_000_000)
        XCTAssertEqual(HostedRelayLegacyAuth.installedMs(stored: 5, hadPriorState: false, nowMs: 9), 5, "a recorded date never moves")
        XCTAssertEqual(HostedRelayLegacyAuth.installedMs(stored: 0, hadPriorState: false, nowMs: 9), 0)
    }

    /// The date kept in the keychain survives a round trip, and anything that is not 8 bytes is unreadable.
    func testTheInstallDateRoundTripsThroughItsKeychainEncoding() {
        for ms: UInt64 in [0, 1, 1_803_859_200_000, UInt64.max] {
            XCTAssertEqual(HostedRelayLegacyAuth.decode(HostedRelayLegacyAuth.encode(ms)), ms)
        }
        XCTAssertNil(HostedRelayLegacyAuth.decode(Data([1, 2, 3])))
        XCTAssertNil(HostedRelayLegacyAuth.decode(Data()))
    }

    /// A new install stamped at its first run lands on the right side of the 2027-03-01 cut-off; an
    /// upgrade (0) never does, so its relay keeps the older signature on.
    func testTheStampDecidesTheDefaultAcrossTheCutOff() {
        let cutOff: UInt64 = 1_803_859_200_000
        XCTAssertGreaterThanOrEqual(HostedRelayLegacyAuth.installedMs(stored: nil, hadPriorState: false, nowMs: cutOff + 1), cutOff)
        XCTAssertLessThan(HostedRelayLegacyAuth.installedMs(stored: nil, hadPriorState: true, nowMs: cutOff + 1), cutOff)
    }
}

final class RelayAnnounceTrustTests: XCTestCase {
    override func setUp() { RelayAnnounceTrust.announcePolicy = StandInAnnouncePolicy() }

    /// An announce (remote data) never teaches a private or CGNAT address unless this device already
    /// holds that URL for that relay; a relay the user typed in themselves is not judged by it.
    func testPrivateLiteralFromAnAnnounceNeedsAnExistingOwnerRelay() {
        let nas = "https://192.168.1.50:8443"
        XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl(nas))
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl(nas, alreadyHeld: [nas]))
        XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl("https://192.168.1.51:8443", alreadyHeld: [nas]))
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl(nas, userAdded: true), "typed in by the owner")
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl("https://100.101.102.103:8443", userAdded: true), "an owner's Tailscale relay")
        XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl("https://user@192.168.1.50:8443", userAdded: true), "credentials in the URL are never fine")
    }

    /// A relay's own interface document is remote data: an announced relay (never owner-added) may only
    /// teach public https urls, a public derp host and public turn hosts, whatever the document says.
    func testAnnouncedRelaysInterfaceDocumentCannotSmuggleUnsafeAddresses() {
        let evil = ["http://127.0.0.1:9/x?", "http://169.254.169.254/latest", "https://[::1]:8443", "https://192.168.1.5:8443", "https://localhost", "https://relay.example.org:8443"]
        XCTAssertEqual(RelayAnnounceTrust.interfaceUrls(evil, ownerAdded: false), ["https://relay.example.org:8443"])
        XCTAssertNil(RelayAnnounceTrust.interfaceDerp("https://10.0.0.1", ownerAdded: false))
        XCTAssertEqual(RelayAnnounceTrust.interfaceDerp("https://derp.example.org/", ownerAdded: false), "https://derp.example.org")
        XCTAssertEqual(RelayAnnounceTrust.interfaceTurn(["turn:127.0.0.1:3478", "turn:169.254.169.254", "turn:192.168.1.5:3478", "turn:turn.example.org:3478"], ownerAdded: false),
                       ["turn:turn.example.org:3478"])
    }

    func testAnOwnerAddedRelayMayDescribeItselfOnTheLanButNeverAtLoopbackOrMetadata() {
        XCTAssertEqual(RelayAnnounceTrust.interfaceUrls(["http://192.168.1.5:8674", "https://192.168.1.50:8443", "http://127.0.0.1:8674", "http://169.254.169.254/"], ownerAdded: true),
                       ["http://192.168.1.5:8674", "https://192.168.1.50:8443"])
        XCTAssertEqual(RelayAnnounceTrust.interfaceTurn(["turn:192.168.1.5:3478", "turn:127.0.0.1", "turn:169.254.169.254"], ownerAdded: true), ["turn:192.168.1.5:3478"])
    }

    /// A name that resolves to loopback, the LAN or a metadata address is refused unless the owner added the relay.
    func testANameThatResolvesToAnUnsafeAddressIsRefused() {
        func refused(_ host: String, _ trusted: Bool, _ answers: [String]) -> String? {
            RelayAnnounceTrust.refusedAnswer(host: host, ownerTrusted: trusted, resolve: { _ in answers })
        }
        XCTAssertEqual(refused("relay.example.org", false, ["8.8.8.8", "127.0.0.1"]), "127.0.0.1")
        XCTAssertEqual(refused("relay.example.org", false, ["10.0.0.5"]), "10.0.0.5")
        XCTAssertEqual(refused("relay.example.org", true, ["169.254.169.254"]), "169.254.169.254")
        XCTAssertNil(refused("relay.example.org", false, ["8.8.8.8"]))
        XCTAssertNil(refused("nas.example.org", true, ["192.168.1.9"]))
        XCTAssertNil(refused("localhost", false, ["127.0.0.1"]))
        XCTAssertNil(RelayAnnounceTrust.refusedAnswer(host: "127.0.0.1", ownerTrusted: false, resolve: { _ in XCTFail("resolved a literal"); return [] }))
        XCTAssertTrue(RelayAnnounceTrust.isIpLiteral("10.0.0.5")); XCTAssertTrue(RelayAnnounceTrust.isIpLiteral("[::1]")); XCTAssertFalse(RelayAnnounceTrust.isIpLiteral("relay.example.org"))
    }

    func testOnlyTheOwnerOrMyDevicesMayChangeAKnownRelay() {
        let devices = ["acct1": ["dev1", "dev2"], "acct2": ["dev3"]]
        XCTAssertTrue(RelayAnnounceTrust.senderOwnsRelay(senderHex: "dev1", relayHex: "dev2", deviceIds: devices), "owner's own device")
        XCTAssertTrue(RelayAnnounceTrust.senderOwnsRelay(senderHex: "acct1", relayHex: "dev2", deviceIds: devices))
        XCTAssertTrue(RelayAnnounceTrust.senderOwnsRelay(senderHex: "relay9", relayHex: "relay9", deviceIds: devices), "the relay itself")
        XCTAssertFalse(RelayAnnounceTrust.senderOwnsRelay(senderHex: "dev3", relayHex: "dev2", deviceIds: devices), "another member")
        XCTAssertFalse(RelayAnnounceTrust.senderOwnsRelay(senderHex: "", relayHex: "dev2", deviceIds: devices), "unattributed")
        XCTAssertTrue(RelayAnnounceTrust.mayUpdateKnownRelay(senderHex: "mine", relayHex: "dev2", myDeviceHexes: ["mine"], deviceIds: devices))
        XCTAssertFalse(RelayAnnounceTrust.mayUpdateKnownRelay(senderHex: "dev3", relayHex: "dev2", myDeviceHexes: ["mine"], deviceIds: devices))
    }

    func testAnnouncedHttpUrlsMustBeHttpsOnPublicHosts() {
        for ok in ["https://relay.example.com", "https://relay.example.com:8443/base", "https://93.184.216.34"] {
            XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl(ok), ok)
        }
        for bad in ["http://relay.example.com", "http://93.184.216.34", "http://192.168.4.20:8765", "http://10.0.0.10:8765",
                    "http://127.0.0.1:8765", "https://127.0.0.1", "https://localhost:8080",
                    "https://169.254.169.254/latest", "https://10.0.0.5", "https://192.168.1.2", "https://[::1]",
                    "https://[fe80::1]", "https://0.0.0.0", "https://2130706433", "file:///etc/passwd",
                    "ftp://example.com", "https://user:pw@example.com", "https://", "not a url", "https://printer.internal"] {
            XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl(bad), bad)
        }
    }

    func testPlainHttpIsOnlyForARelayTheUserAddedDirectly() {
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl("http://192.168.4.20:8765", userAdded: true))
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl("http://10.0.0.10:8765", userAdded: true))
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl("http://127.0.0.1:8765", userAdded: true))
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl("http://localhost:8765", userAdded: true))
        XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl("http://relay.example.com", userAdded: true), "a public host is https only")
        XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl("http://169.254.169.254", userAdded: true), "metadata is never a relay")
    }

    func testStoredPublicHttpUrlsUpgradeWhenHttpsAnswersAndNeverLoseTheRelay() {
        XCTAssertEqual(RelayAnnounceTrust.httpsCandidate(for: "http://relay.example.com:8443/x"), "https://relay.example.com:8443/x")
        XCTAssertEqual(RelayAnnounceTrust.httpsCandidate(for: "http://relay.example.com:80"), "https://relay.example.com")
        XCTAssertNil(RelayAnnounceTrust.httpsCandidate(for: "https://relay.example.com"))
        XCTAssertNil(RelayAnnounceTrust.httpsCandidate(for: "http://192.168.1.5:8765"), "private hosts are left alone")
        XCTAssertNil(RelayAnnounceTrust.httpsCandidate(for: "http://127.0.0.1:8765"))
        let stored = ["http://a.example.com", "http://b.example.com", "http://192.168.1.5:8765", "https://a.example.com"]
        let out = RelayAnnounceTrust.migrateStoredUrls(stored) { $0 == "https://a.example.com" }
        XCTAssertEqual(out, ["https://a.example.com", "http://b.example.com", "http://192.168.1.5:8765"],
                       "a.example upgraded and deduped; b stays http (does not answer https); LAN untouched")
        XCTAssertFalse(RelayAnnounceTrust.migrateStoredUrls(stored) { _ in false }.isEmpty, "never empties a relay")
    }

    func testDerpAndTurnNeedPublicHosts() {
        XCTAssertTrue(RelayAnnounceTrust.acceptableDerpUrl("https://derp.example.com"))
        XCTAssertFalse(RelayAnnounceTrust.acceptableDerpUrl("http://derp.example.com"))
        XCTAssertFalse(RelayAnnounceTrust.acceptableDerpUrl("https://127.0.0.1"))
        XCTAssertTrue(RelayAnnounceTrust.acceptableTurnUrl("turn:turn.example.com:3478"))
        XCTAssertTrue(RelayAnnounceTrust.acceptableTurnUrl("turns:turn.example.com:5349?transport=tcp"))
        XCTAssertFalse(RelayAnnounceTrust.acceptableTurnUrl("turn:10.0.0.4:3478"))
        XCTAssertFalse(RelayAnnounceTrust.acceptableTurnUrl("turn:127.0.0.1"))
        XCTAssertFalse(RelayAnnounceTrust.acceptableTurnUrl("stun:turn.example.com:3478"))
    }
}

/// Generation-numbered state (HSS2): rollback and downgrade are refused, old HSS1 files still migrate.
final class StateGenerationTests: XCTestCase {
    private var dir: URL!
    private final class Keys: StateKeyStoring {
        var stored: Data?; var locked = false
        func read() -> StateKeyRead { locked ? .unavailable : (stored.map { .found($0) } ?? .notFound) }
        func create(_ key: Data) -> Bool { stored = key; return true }
    }
    private final class Gens: StateGenerationStoring {
        var rec: StateGenerationRead = .notFound
        var unavailable = false
        func read() -> StateGenerationRead { unavailable ? .unavailable : rec }
        func write(sealedOnce: Bool, generation: UInt64) -> Bool { rec = .found(sealedOnce: sealedOnce, generation: generation); return true }
    }
    // HSS1: "H1" + xor; HSS2: "H2" + 8-byte gen + xor.
    private static func x(_ p: Data, _ k: Data) -> Data { Data(p.enumerated().map { $0.element ^ k[$0.offset % k.count] }) }
    private static let sealer = StateSealer(
        seal: { k, p in Data("H1".utf8) + x(p, k) },
        open: { k, s in s.starts(with: Data("H1".utf8)) ? x(s.dropFirst(2), k) : nil },
        isSealed: { $0.starts(with: Data("H1".utf8)) || $0.starts(with: Data("H2".utf8)) },
        sealGen: { k, p, g in Data("H2".utf8) + withUnsafeBytes(of: g.bigEndian) { Data($0) } + x(p, k) },
        openGen: { k, s in
            if s.starts(with: Data("H2".utf8)), s.count >= 10 {
                let g = s.dropFirst(2).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                return (g, x(s.dropFirst(10), k))
            }
            if s.starts(with: Data("H1".utf8)) { return (0, x(s.dropFirst(2), k)) }
            return nil
        },
        check: { sealed, opened, stored, once in
            if !sealed { return (once || stored > 0) ? 2 : 1 }
            if opened < 0 { return 2 }
            return UInt64(opened) < stored ? 3 : 0
        })
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("gen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }
    private var live: URL { dir.appendingPathComponent("haven-feed.json") }
    private func vault(_ k: Keys, _ g: Gens) -> StateAtRest {
        let v = StateAtRest(sealer: Self.sealer, keys: k)
        v.generations = g
        v.makeKey = { Data((0..<32).map { UInt8($0 &+ 1) }) }
        return v
    }
    private let plain = Data(#"{"v":3}"#.utf8)

    func testEachSaveAdvancesTheGenerationAndLoadsBack() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        XCTAssertTrue(v.write(plain, to: live))
        XCTAssertEqual(g.rec, .found(sealedOnce: true, generation: 1))
        XCTAssertTrue(v.write(plain, to: live))
        XCTAssertEqual(g.rec, .found(sealedOnce: true, generation: 2))
        XCTAssertEqual(v.load(live), .plaintext(plain, wasSealed: true))
    }

    func testOldHss1FileStillMigratesAndThenSealsAsHss2() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        XCTAssertTrue(v.write(plain, to: live))
        let key = try XCTUnwrap(k.stored)
        try Self.sealer.seal(key, plain).write(to: live)         // an HSS1 file from an older build
        g.rec = .notFound
        XCTAssertEqual(v.load(live), .plaintext(plain, wasSealed: true))
        XCTAssertTrue(v.write(plain, to: live))
        XCTAssertTrue(try Data(contentsOf: live).starts(with: Data("H2".utf8)))
    }

    func testLegacyPlaintextMigratesOnlyBeforeTheFirstSealing() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        try plain.write(to: live)
        XCTAssertEqual(v.load(live), .plaintext(plain, wasSealed: false))
        g.rec = .found(sealedOnce: true, generation: 3)
        guard case .setAside(let moved) = v.load(live) else { return XCTFail("a plaintext file after sealing is set aside, not imported") }
        XCTAssertEqual(try Data(contentsOf: moved), plain, "kept, never deleted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
    }

    func testRestoreWithEscrowOldFileNextToNewerRecordBootsFreshAndKeepsTheOldFile() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        XCTAssertTrue(v.write(plain, to: live))
        let old = try Data(contentsOf: live)                    // generation 1
        XCTAssertTrue(v.write(Data(#"{"v":4}"#.utf8), to: live)) // generation 2
        try old.write(to: live)                                 // a restore (or attacker) brings back the old file
        try FileManager.default.removeItem(at: spare)           // onto a device that has no spare
        guard case .setAside(let moved) = v.load(live) else { return XCTFail("a rolled-back file is set aside, not imported") }
        XCTAssertEqual(try Data(contentsOf: moved), old, "kept, never deleted")
        XCTAssertEqual(v.load(live), .absent, "the app boots fresh and re-syncs")
        XCTAssertTrue(v.write(plain, to: live), "and can save again")
        XCTAssertEqual(g.rec, .found(sealedOnce: true, generation: 3), "generation keeps rising")
        XCTAssertEqual(v.load(live), .plaintext(plain, wasSealed: true))
    }

    // MARK: The spare copy (an older version saved over the sealed file)

    private var spare: URL { StateAtRest.spareURL(in: dir) }
    private let newer = Data(#"{"v":4}"#.utf8)
    private func asides(_ kind: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("haven-feed.\(kind)-") }
    }

    func testAnOlderVersionSavingOverTheSealedFileLosesNothing() throws {
        let k = Keys(), g = Gens()
        XCTAssertTrue(vault(k, g).write(plain, to: live))
        XCTAssertTrue(vault(k, g).write(newer, to: live))
        let emptied = Data(#"{"v":1}"#.utf8)
        try emptied.write(to: live, options: .atomic)           // 2.3.0 and earlier: starts empty, saves plaintext
        let v = vault(k, g)
        XCTAssertEqual(v.load(live), .plaintext(newer, wasSealed: true), "the last sealed save, not the emptied one")
        XCTAssertTrue(v.lastLoadUsedSpare)
        let kept = try XCTUnwrap(try asides("superseded").first, "the emptied file is kept")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(kept)), emptied)
        XCTAssertTrue(try asides("unreadable").isEmpty, "nothing is missing, so nothing says so")
        XCTAssertTrue(v.write(plain, to: live))
        XCTAssertEqual(v.load(live), .plaintext(plain, wasSealed: true))
        XCTAssertFalse(v.lastLoadUsedSpare)
    }

    func testTheSpareAnswersWhenTheLiveFileIsGone() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        XCTAssertEqual(v.load(live), .absent)
        XCTAssertTrue(v.write(newer, to: live))
        try FileManager.default.removeItem(at: live)
        XCTAssertEqual(v.load(live), .plaintext(newer, wasSealed: true))
        XCTAssertTrue(v.lastLoadUsedSpare)
    }

    func testAnOldOrForeignSpareIsNeverUsed() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        XCTAssertTrue(v.write(plain, to: live))
        let old = try Data(contentsOf: spare)                   // generation 1
        XCTAssertTrue(v.write(newer, to: live))                 // generation 2
        try FileManager.default.removeItem(at: spare)
        try old.write(to: spare)
        try plain.write(to: live)
        guard case .setAside = v.load(live) else { return XCTFail("a spare older than the record is not used") }
        XCTAssertFalse(v.lastLoadUsedSpare)
        XCTAssertEqual(try asides("unreadable").count, 2, "both are kept, the old spare too")
        XCTAssertEqual(v.newestLeftover(in: dir)?.plaintext, plain, "and what it holds can be merged")
        XCTAssertTrue(v.write(newer, to: live))
        XCTAssertEqual(v.newestLeftover(in: dir)?.plaintext, plain, "the next save does not replace it")
        try FileManager.default.removeItem(at: live)
        try Data("not sealed".utf8).write(to: spare)
        guard case .setAside = v.load(live) else { return XCTFail("a foreign spare is no history") }
        XCTAssertEqual(v.load(live), .absent)
    }

    /// 723 keeps no spare: run after 724 it saves on, so the spare stays behind the record. Then 2.2.8 saves
    /// over the live file.
    func testASpareLeftBehindByAVersionThatKeepsNoneIsNotThrownAway() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        XCTAssertTrue(v.write(plain, to: live))
        let kept = try Data(contentsOf: spare)
        XCTAssertTrue(v.write(plain, to: live))
        try FileManager.default.removeItem(at: spare)
        try kept.write(to: spare)
        try Data("{}".utf8).write(to: live, options: .atomic)
        guard case .setAside = v.load(live) else { return XCTFail("starts without it") }
        XCTAssertTrue(v.write(Data(#"{"empty":1}"#.utf8), to: live), "the first save of an empty engine")
        XCTAssertEqual(v.newestLeftover(in: dir)?.plaintext, plain)
    }

    func testASpareThatCannotBeReadYetIsWaitedFor() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        XCTAssertTrue(v.write(plain, to: live))
        try Data("{}".utf8).write(to: live, options: .atomic)
        k.locked = true
        XCTAssertEqual(v.load(live), .unavailable)
        try FileManager.default.removeItem(at: live)
        XCTAssertEqual(v.load(live), .unavailable)
        k.locked = false
        XCTAssertEqual(v.load(live), .plaintext(plain, wasSealed: true))
    }

    /// Account A → B → A. A's file waited on its shelf while B saved: its generation is behind the record.
    func testSwitchingAccountsAndBackBringsTheFirstOnesHistoryBack() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        let shelf = dir.appendingPathComponent("haven-feed.id-aaaa.json")
        XCTAssertTrue(v.write(plain, to: live))
        try FileManager.default.removeItem(at: spare)
        try FileManager.default.moveItem(at: live, to: shelf)
        for i in 0..<3 { XCTAssertTrue(v.write(Data("B\(i)".utf8), to: live)) }
        try FileManager.default.removeItem(at: live)
        try FileManager.default.removeItem(at: spare)
        XCTAssertTrue(v.unshelve(shelf, to: live))
        XCTAssertEqual(v.load(live), .plaintext(plain, wasSealed: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shelf.path))
        XCTAssertTrue(try asides("unreadable").isEmpty)
        // Never over a history that is in use, and a shelf that can't be opened stays where it is.
        try newer.write(to: shelf)
        XCTAssertFalse(v.unshelve(shelf, to: live))
        XCTAssertEqual(v.load(live), .plaintext(plain, wasSealed: true))
        try FileManager.default.removeItem(at: live)
        try FileManager.default.removeItem(at: spare)
        try Data("H2cut".utf8).write(to: shelf)
        XCTAssertFalse(v.unshelve(shelf, to: live))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shelf.path))
        XCTAssertEqual(v.load(live), .absent)
    }

    func testAStateTheCoreCannotUseIsMovedAwayWithItsSpareBeforeAnythingIsSaved() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        XCTAssertTrue(v.setAsideUnusable(live), "nothing there, nothing to lose")
        XCTAssertTrue(v.write(plain, to: live))
        XCTAssertTrue(v.setAsideUnusable(live))
        XCTAssertEqual(v.load(live), .absent)
        XCTAssertEqual(try asides("unreadable").count, 2)
        XCTAssertTrue(v.write(newer, to: live))
        XCTAssertEqual(v.newestLeftover(in: dir)?.plaintext, plain)
        let name = try XCTUnwrap(v.newestLeftover(in: dir)).name
        XCTAssertNotEqual(v.newestLeftover(in: dir, skipping: [name])?.name, name)
    }

    // MARK: The 7-day copy

    func testWhatCountsAsASuddenShrinkAndWhichCopiesGo() {
        // The same cases as the core's and Android's tests.
        for (old, new, sudden) in [(100_000, 74_999, true), (100_000, 75_000, false), (100_000, 0, true), (100_000, 200_000, false),
                                   (5_000, 1_000, false), (5_096, 1_000, true), (0, 0, false)] as [(UInt64, UInt64, Bool)] {
            XCTAssertEqual(HistoryCopy.isSuddenShrink(old: old, new: new), sudden, "\(old) to \(new)")
        }
        let week = HistoryCopy.keepSeconds, now: UInt64 = 10_000_000
        XCTAssertEqual(HistoryCopy.toDrop([(now, 5), (now - week + 1, 5), (now - week, 5)], now: now), [2])
        XCTAssertEqual(HistoryCopy.toDrop([(now, 9), (now, 2), (now, 7), (now, 8)], now: now), [1], "beyond three, the smallest goes")
        XCTAssertTrue(HistoryCopy.toDrop([(now + 500, 5)], now: now).isEmpty, "a clock that was ahead costs nothing")
    }

    func testASuddenlySmallerSaveKeepsWhatWasThereForAWeek() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        v.historyOwner = HistoryCopy.tag("AABBCCDDEEFF00112233")
        var excluded: [String] = []
        v.afterSpare = { excluded.append($0.lastPathComponent) }
        let big = Data(repeating: 7, count: 40_000), small = Data(repeating: 8, count: 9_000)
        XCTAssertTrue(v.write(big, to: live))
        XCTAssertTrue(v.write(big + Data([1]), to: live))
        XCTAssertTrue(HistoryCopy.list(in: dir).isEmpty, "growing keeps nothing")
        XCTAssertTrue(v.write(small, to: live))
        let copy = try XCTUnwrap(HistoryCopy.list(in: dir).first)
        XCTAssertEqual(copy.owner, "aabbccddeeff0011")
        XCTAssertEqual(v.readPlaintext(copy.url), big + Data([1]))
        XCTAssertTrue(excluded.contains(copy.url.lastPathComponent), "it rides no backup")
        XCTAssertEqual(BackupPolicy.exclusionPlan(fileNames: [copy.url.lastPathComponent], escrowEnabled: true, isSealed: { _ in true })[copy.url.lastPathComponent], true)
        XCTAssertEqual(v.load(live), .plaintext(small, wasSealed: true), "nothing comes back by itself")
        XCTAssertTrue(v.write(small, to: live))
        XCTAssertEqual(HistoryCopy.list(in: dir).count, 1, "a normal save adds none")
        // A device whose history is missing takes it.
        XCTAssertEqual(v.newestLeftover(in: dir)?.plaintext, big + Data([1]))
        let kept = Date(timeIntervalSince1970: TimeInterval(copy.keptAt))
        HistoryCopy.expire(in: dir, now: kept.addingTimeInterval(7 * 86_400 - 1))
        XCTAssertEqual(HistoryCopy.list(in: dir).count, 1)
        HistoryCopy.expire(in: dir, now: kept.addingTimeInterval(7 * 86_400))
        XCTAssertTrue(HistoryCopy.list(in: dir).isEmpty)
    }

    func testTheCopyOfAHistoryFromBeforeSealingIsSealedAndErasingIsPerAccount() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        let big = Data(repeating: 7, count: 40_000), small = Data(repeating: 8, count: 9_000)
        XCTAssertTrue(v.write(small, to: dir.appendingPathComponent("haven-scheduled.json")))
        try big.write(to: live)
        v.historyOwner = HistoryCopy.tag("aa")
        XCTAssertTrue(v.write(small, to: live))
        let copy = try XCTUnwrap(HistoryCopy.list(in: dir).first)
        XCTAssertTrue(Self.sealer.isSealed(try Data(contentsOf: copy.url)))
        XCTAssertEqual(v.readPlaintext(copy.url), big)
        try big.write(to: dir.appendingPathComponent(HistoryCopy.name(owner: "bb", at: copy.keptAt)))
        HistoryCopy.erase(in: dir, owner: "aa")
        XCTAssertEqual(HistoryCopy.list(in: dir).map(\.owner), ["bb"])
    }

    func testNewestInterruptedSaveIsFoundAndNothingIsMoved() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        XCTAssertNil(v.newestLeftover(in: dir))
        XCTAssertTrue(v.write(plain, to: live))
        let one = try Data(contentsOf: live)
        XCTAssertTrue(v.write(newer, to: live))
        let two = try Data(contentsOf: live)
        try two.write(to: dir.appendingPathComponent(".haven-feed.json.sealing-A"))
        try one.write(to: dir.appendingPathComponent(".haven-feed.json.sealing-B"))
        try two.prefix(5).write(to: dir.appendingPathComponent(".haven-feed.json.sealing-C"))     // cut off
        try plain.write(to: dir.appendingPathComponent("haven-feed.unreadable-1-x-haven-feed.json"))
        try two.write(to: dir.appendingPathComponent(".haven-feed.id-abc.json.sealing-D"))       // another identity's
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let found = try XCTUnwrap(v.newestLeftover(in: dir))
        XCTAssertEqual(found.name, ".haven-feed.json.sealing-A", "the highest generation, not the newest date")
        XCTAssertEqual(found.plaintext, newer)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), before)
    }

    func testOnlyOldUnfinishedSavesAreRemoved() throws {
        let names = [".haven-feed.json.sealing-A", ".haven-state.spare-B", "haven-feed.json", "haven-state.spare",
                     "haven-feed.unreadable-1-x-haven-feed.json", "haven-feed.id-abc.json"]
        for n in names { try plain.write(to: dir.appendingPathComponent(n)) }
        XCTAssertEqual(StateAtRest.removeInterruptedSaves(in: dir), 0, "one may be in progress")
        XCTAssertEqual(StateAtRest.removeInterruptedSaves(in: dir, now: Date().addingTimeInterval(2 * 86_400)), 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), names.dropFirst(2).sorted())
    }

    func testUnknownGenerationRecordNeitherLoadsNorWrites() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        XCTAssertTrue(v.write(plain, to: live))
        let before = try Data(contentsOf: live)
        g.unavailable = true
        XCTAssertEqual(v.load(live), .unavailable)
        XCTAssertFalse(v.write(plain, to: live))
        XCTAssertEqual(try Data(contentsOf: live), before)
    }

    func testOtherFilesKeepTheOriginalFormAndNoGeneration() throws {
        let k = Keys(), g = Gens(), v = vault(k, g)
        let side = dir.appendingPathComponent("haven-scheduled.json")
        XCTAssertTrue(v.write(plain, to: side))
        XCTAssertEqual(g.rec, .notFound)
        XCTAssertTrue(try Data(contentsOf: side).starts(with: Data("H1".utf8)))
        XCTAssertEqual(v.readPlaintext(side), plain)
    }
}

/// Relay provenance: frame 37 sends only relays the owner added, and a relay saved before provenance
/// was recorded keeps owner trust only when an announcement could not have taught its addresses.
final class RelayProvenanceTests: XCTestCase {
    override func setUp() { RelayAnnounceTrust.announcePolicy = StandInAnnouncePolicy() }

    private func settled(_ stored: Bool?, _ urls: [String], derp: String = "", turn: [String] = []) -> Bool {
        RelayAnnounceTrust.settledOwnerAdded(stored: stored, httpUrls: urls, derpUrl: derp, turnUrls: turn)
    }

    func testFrame37CarriesOnlyOwnerAddedRelays() {
        let hex = String(repeating: "a", count: 64)
        XCTAssertTrue(RelayAnnounceTrust.mayTeachMyDevices(hex: hex, isOwnerAdded: true))
        XCTAssertFalse(RelayAnnounceTrust.mayTeachMyDevices(hex: hex, isOwnerAdded: false), "an announced relay is never sent")
        XCTAssertFalse(RelayAnnounceTrust.mayTeachMyDevices(hex: "s3:bucket", isOwnerAdded: true))
        XCTAssertFalse(RelayAnnounceTrust.mayTeachMyDevices(hex: "abc", isOwnerAdded: true))
    }

    func testLegacyEntriesAreSettledByTheirAddresses() {
        XCTAssertFalse(settled(nil, ["https://relay.example.org:8443"]), "a public https relay could have been announced")
        XCTAssertFalse(settled(nil, []), "nothing stored, nothing to trust")
        XCTAssertTrue(settled(nil, ["http://192.168.1.20:8674"]), "a typed LAN relay keeps working")
        XCTAssertTrue(settled(nil, ["https://100.101.102.103:8443"]), "a typed tailnet relay keeps working")
        XCTAssertTrue(settled(nil, ["https://relay.example.org:8443", "http://10.0.0.2:8674"]), "one private address is enough")
        XCTAssertTrue(settled(nil, [], derp: "http://192.168.1.20:3340"))
        XCTAssertTrue(settled(nil, [], turn: ["turn:192.168.1.20:3478"]))
        XCTAssertTrue(settled(true, ["https://relay.example.org:8443"]), "an explicit choice is never re-derived")
        XCTAssertFalse(settled(false, ["http://192.168.1.20:8674"]))
    }

    func testATypedTailnetNameKeepsOwnerTrustAndAPublicNameIsMarkedUnsureNotTrusted() {
        XCTAssertTrue(settled(nil, ["https://nas.tail1234.ts.net:8443"]), "a typed MagicDNS relay keeps working")
        XCTAssertTrue(settled(nil, [], derp: "https://nas.tail1234.ts.net"))
        XCTAssertFalse(settled(nil, ["https://nas.example.org:8443"]), "a public-looking name cannot be told from an announcement")
        let unsure = { (urls: [String]) in
            RelayAnnounceTrust.settledOwnerTrustUnsure(ownerAdded: self.settled(nil, urls), httpUrls: urls, derpUrl: "", turnUrls: [])
        }
        XCTAssertTrue(unsure(["https://nas.example.org:8443"]), "it is marked, so the owner can be asked if it matters")
        XCTAssertFalse(unsure(["https://nas.tail1234.ts.net:8443"]), "trust kept: nothing to ask")
        XCTAssertFalse(unsure(["http://192.168.1.20:8674"]))
        XCTAssertFalse(unsure([]))
    }

    func testTheOwnerIsAskedOnlyForAnUnsureRelayWhoseNameWasRefusedForAPrivateAnswer() {
        let url = ["https://nas.example.org:8443"]
        let refused: Set<String> = ["nas.example.org"]
        func asks(unsure: Bool = true, owner: Bool = false, active: Bool = true, refused: Set<String>) -> Bool {
            RelayAnnounceTrust.awaitsOwnerDecision(unsure: unsure, ownerAdded: owner, active: active, urls: url, refusedHosts: refused)
        }
        XCTAssertTrue(asks(refused: refused))
        XCTAssertFalse(asks(refused: []), "nothing refused yet: not asked")
        XCTAssertFalse(asks(refused: ["other.example.org"]))
        XCTAssertFalse(asks(unsure: false, refused: refused), "an announced relay with a known origin is never asked about")
        XCTAssertFalse(asks(owner: true, refused: refused), "already the owner's")
        XCTAssertFalse(asks(active: false, refused: refused))
        // The signal itself: only a private / tailnet answer counts, a public one does not, and an IP literal is not a name.
        XCTAssertTrue(RelayAnnounceTrust.refusedForPrivateAnswer(host: "nas.example.org", answers: ["8.8.8.8", "192.168.1.9"]))
        XCTAssertFalse(RelayAnnounceTrust.refusedForPrivateAnswer(host: "nas.example.org", answers: ["8.8.8.8"]))
        XCTAssertFalse(RelayAnnounceTrust.refusedForPrivateAnswer(host: "192.168.1.9", answers: ["192.168.1.9"]))
    }

    func testAnAnnouncedRelayNeverGainsPrivateAddressPrivileges() {
        let urls = RelayAnnounceTrust.interfaceUrls(["https://relay.example.org:8443", "http://192.168.1.5:8674"], ownerAdded: false)
        XCTAssertEqual(urls, ["https://relay.example.org:8443"])
    }
}

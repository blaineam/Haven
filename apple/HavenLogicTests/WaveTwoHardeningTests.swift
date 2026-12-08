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

final class RelayAnnounceTrustTests: XCTestCase {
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
            XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl(ok, fromOwner: false), ok)
        }
        for bad in ["http://relay.example.com", "http://93.184.216.34", "https://127.0.0.1", "https://localhost:8080",
                    "https://169.254.169.254/latest", "https://10.0.0.5", "https://192.168.1.2", "https://[::1]",
                    "https://[fe80::1]", "https://0.0.0.0", "https://2130706433", "file:///etc/passwd",
                    "ftp://example.com", "https://user:pw@example.com", "https://", "not a url", "https://printer.internal"] {
            XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl(bad, fromOwner: false), bad)
            XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl(bad, fromOwner: true) && !bad.hasPrefix("http://") , bad)
        }
    }

    func testTheOwnerMayAnnouncePlainHttpOnlyOnAPrivateLanAddress() {
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl("http://192.168.4.20:8765", fromOwner: true))
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl("http://10.0.0.10:8765", fromOwner: true))
        XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl("http://192.168.4.20:8765", fromOwner: false))
        XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl("http://relay.example.com", fromOwner: true), "names are https only")
        XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl("http://169.254.169.254", fromOwner: true), "metadata is never a LAN relay")
        XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl("http://127.0.0.1:8765", fromOwner: true))
    }

    func testAHandPastedLocalRelayMayUseLoopback() {
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl("http://127.0.0.1:8765", fromOwner: true, allowLoopback: true))
        XCTAssertTrue(RelayAnnounceTrust.acceptableHttpUrl("http://localhost:8765", fromOwner: true, allowLoopback: true))
        XCTAssertFalse(RelayAnnounceTrust.acceptableHttpUrl("http://169.254.169.254", fromOwner: true, allowLoopback: true))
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

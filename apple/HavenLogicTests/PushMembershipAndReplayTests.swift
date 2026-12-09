import XCTest

/// The Notification Service Extension's two newest gates: the signer must belong to the circle the push
/// names, and a byte-identical push is never shown twice.
final class PushMembershipAndReplayTests: XCTestCase {
    private typealias C = NotificationPayloadCodec
    private let alice = String(repeating: "a", count: 64)
    private let bob = String(repeating: "b", count: 64)
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("push-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SharedCircleMembers.directoryOverride = dir
        PushReplayGuard.directoryOverride = dir
    }
    override func tearDownWithError() throws {
        SharedCircleMembers.directoryOverride = nil
        PushReplayGuard.directoryOverride = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func payload(_ o: [String: Any], locked: Set<String> = []) -> NotificationPayload {
        C.decode(try! JSONSerialization.data(withJSONObject: o), lockedCircles: locked)!
    }
    private func directory() -> [String: SharedPushSenders.Entry] {
        SharedPushSenders.directory(contacts: [(account: alice, name: "Alice", devices: []),
                                               (account: bob, name: "Bob", devices: [])], blocked: [])
    }
    private func entry(_ hex: String) -> SharedPushSenders.Entry? {
        SharedPushSenders.trustedSender(signerHex: hex, claimedPeerHex: nil, directory: directory())
    }

    // MARK: membership

    func testMemberOfTheNamedCircleKeepsTheirName() {
        let p = payload(["t": "x", "b": "hello", "c": "family", "k": "post"])
        let state = ["family": Set([alice])]
        let sender = C.memberSender(p, sender: entry(alice), members: state)
        let out = C.authenticated(p, sender: sender)
        XCTAssertEqual(out.title, "Alice")
        XCTAssertEqual(out.fullBody, "hello")
        XCTAssertNotNil(out.deepLink)
    }

    func testContactWhoIsNotInTheCircleGetsTheGenericBanner() {
        let p = payload(["t": "Alice", "b": "secret plans", "c": "family", "k": "post", "mk": "haven/mailbox/family/k1"])
        let state = ["family": Set([alice]), "other": Set([bob])]
        let sender = C.memberSender(p, sender: entry(bob), members: state)
        XCTAssertNil(sender)
        let out = C.authenticated(p, sender: sender)
        XCTAssertEqual(out.title, "Haven")
        XCTAssertEqual(C.applyPrivacy(out, detail: .full).body, "New activity")
        XCTAssertNil(out.deepLink); XCTAssertNil(out.circleId)
        XCTAssertNil(C.prefetchPlan(out, hasInlineEvent: false))
        XCTAssertNil(C.communicationPlan(out, detail: .full))
    }

    func testMissingMirrorOrUnknownCircleFailsClosed() {
        let p = payload(["b": "hi", "c": "family", "k": "post"])
        XCTAssertNil(C.memberSender(p, sender: entry(alice), members: nil), "no mirror yet")
        XCTAssertNil(C.memberSender(p, sender: entry(alice), members: ["elsewhere": [alice]]), "circle not mirrored")
        XCTAssertNil(C.memberSender(p, sender: nil, members: ["family": [alice]]))
    }

    func testLockedCircleStillChecksMembershipOfTheClaimedCircle() {
        let p = payload(["b": "hi", "c": "family"], locked: ["family"])
        XCTAssertTrue(p.redactedForLock)
        XCTAssertEqual(p.claimedCircleId, "family")
        XCTAssertNil(C.memberSender(p, sender: entry(bob), members: ["family": [alice]]))
        XCTAssertNotNil(C.memberSender(p, sender: entry(alice), members: ["family": [alice]]))
    }

    func testCallsAreNotCircleBound() {
        let p = payload(["t": "Alice", "h": alice])
        XCTAssertNotNil(C.memberSender(p, sender: entry(alice), members: nil))
    }

    func testMirrorRoundTripNormalizesAndSkipsRedundantWrites() throws {
        XCTAssertNil(SharedCircleMembers.readState(), "no file = unknown")
        XCTAssertTrue(SharedCircleMembers.write(["family": [alice.uppercased(), bob, bob], "dm:x": [alice]]))
        let state = try XCTUnwrap(SharedCircleMembers.readState())
        XCTAssertEqual(state["family"], [alice, bob])
        XCTAssertTrue(SharedCircleMembers.isMember(accountHex: alice.uppercased(), circleId: "dm:x", state: state))
        XCTAssertFalse(SharedCircleMembers.isMember(accountHex: bob, circleId: "dm:x", state: state))
        let url = dir.appendingPathComponent("haven-circle-members.json")
        XCTAssertTrue(BackupPolicy.isExcluded(url))
        let before = try Data(contentsOf: url)
        XCTAssertTrue(SharedCircleMembers.write(["dm:x": [alice], "family": [bob, alice]]))
        XCTAssertEqual(try Data(contentsOf: url), before)
        try Data("not json".utf8).write(to: url)
        XCTAssertNil(SharedCircleMembers.readState(), "a damaged mirror is unknown, not empty")
        SharedCircleMembers.clear()
        XCTAssertNil(SharedCircleMembers.readState())
    }

    // MARK: replay window

    func testWindowRejectsARepeatPerSender() {
        var w = PushSeenWindow()
        XCTAssertTrue(w.admit(sender: alice, fingerprint: "f1"))
        XCTAssertFalse(w.admit(sender: alice, fingerprint: "f1"))
        XCTAssertTrue(w.admit(sender: bob, fingerprint: "f1"), "windows are per sender")
        XCTAssertTrue(w.admit(sender: alice, fingerprint: "f2"))
    }

    func testWindowIsBoundedPerSenderAndInSenders() {
        var w = PushSeenWindow()
        for i in 0..<(PushSeenWindow.perSenderCap + 10) { XCTAssertTrue(w.admit(sender: alice, fingerprint: "f\(i)")) }
        XCTAssertEqual(w.seen[alice]?.count, PushSeenWindow.perSenderCap)
        XCTAssertFalse(w.contains(sender: alice, fingerprint: "f0"), "oldest fell out")
        XCTAssertTrue(w.contains(sender: alice, fingerprint: "f\(PushSeenWindow.perSenderCap + 9)"))
        for i in 0..<(PushSeenWindow.senderCap + 5) { _ = w.admit(sender: String(format: "%064x", i + 1000), fingerprint: "x") }
        XCTAssertLessThanOrEqual(w.seen.count, PushSeenWindow.senderCap)
        XCTAssertLessThanOrEqual(w.order.count, PushSeenWindow.senderCap)
    }

    func testGuardPersistsAcrossProcessesAndDistinguishesBlobs() {
        let blob = Data("sealed-blob-1".utf8)
        XCTAssertTrue(PushReplayGuard.admit(senderHex: alice, blob: blob))
        XCTAssertFalse(PushReplayGuard.admit(senderHex: alice, blob: blob), "a replay is refused (state read back from disk)")
        XCTAssertTrue(PushReplayGuard.admit(senderHex: alice, blob: Data("sealed-blob-2".utf8)))
        XCTAssertTrue(BackupPolicy.isExcluded(dir.appendingPathComponent("haven-push-seen.json")))
        PushReplayGuard.clear()
        XCTAssertTrue(PushReplayGuard.admit(senderHex: alice, blob: blob), "an identity reset starts a clean window")
    }

    func testDamagedWindowFileStartsFreshInsteadOfBlockingEveryBanner() throws {
        try Data("garbage".utf8).write(to: dir.appendingPathComponent("haven-push-seen.json"))
        XCTAssertTrue(PushReplayGuard.admit(senderHex: alice, blob: Data([1, 2, 3])))
        XCTAssertFalse(PushReplayGuard.admit(senderHex: alice, blob: Data([1, 2, 3])))
    }

    func testFingerprintIsStableAndShort() {
        XCTAssertEqual(PushReplayGuard.fingerprint(of: Data("x".utf8)), PushReplayGuard.fingerprint(of: Data("x".utf8)))
        XCTAssertNotEqual(PushReplayGuard.fingerprint(of: Data("x".utf8)), PushReplayGuard.fingerprint(of: Data("y".utf8)))
        XCTAssertEqual(PushReplayGuard.fingerprint(of: Data()).count, 24)
    }

    func testConcurrentAdmitsAdmitExactlyOne() {
        let blob = Data("same".utf8)
        let results = NSLock(); var admitted = 0
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            if PushReplayGuard.admit(senderHex: alice, blob: blob) { results.lock(); admitted += 1; results.unlock() }
        }
        XCTAssertEqual(admitted, 1)
    }
}

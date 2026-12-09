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

    private func judge(_ sender: String, _ blob: Data, _ data: Data = Data("{}".utf8), now: UInt64 = 1_800_000_000_000) -> PushFreshness {
        PushReplayGuard.judge(senderHex: sender, blob: blob, data: data, nowMs: now, engine: Self.standIn)
    }

    /// Stands in for the core's guard (the host-less tests link no core; its rules are tested in Rust):
    /// state = newline list of "sender blob-hash"; a doorbell older than 10 minutes by its `ts` is stale.
    private static let standIn: PushReplayGuard.Engine = { state, sender, blob, data, now in
        var seen = String(decoding: state, as: UTF8.self).split(separator: "\n").map(String.init)
        if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], o["h"] != nil,
           let ts = o["ts"] as? UInt64, now > ts + 600_000 { return (2, state) }
        let key = sender + " " + blob.base64EncodedString()
        if seen.contains(key) { return (1, state) }
        seen.append(key)
        return (0, Data(seen.joined(separator: "\n").utf8))
    }

    func testGuardPersistsAcrossProcessesAndDistinguishesBlobs() {
        let blob = Data("sealed-blob-1".utf8)
        XCTAssertEqual(judge(alice, blob), .fresh)
        XCTAssertEqual(judge(alice, blob), .replay, "a replay is refused (state read back from disk)")
        XCTAssertEqual(judge(alice, Data("sealed-blob-2".utf8)), .fresh)
        XCTAssertTrue(BackupPolicy.isExcluded(dir.appendingPathComponent("haven-push-guard.bin")))
        PushReplayGuard.clear()
        XCTAssertEqual(judge(alice, blob), .fresh, "an identity reset starts a clean guard")
    }

    func testAStalePushIsNotShownAndIsNotRecorded() {
        let now: UInt64 = 1_800_000_000_000
        let old = Data("{\"h\":\"Alice\",\"ts\":\(now)}".utf8)
        XCTAssertEqual(judge(alice, Data("ring".utf8), old, now: now + 3_600_000), .stale, "a doorbell an hour late")
        XCTAssertFalse(judge(alice, Data("ring".utf8), old, now: now + 3_600_000).mayShow)
        XCTAssertTrue(judge(alice, Data("fresh".utf8), old, now: now + 1_000).mayShow)
    }

    func testDamagedGuardFileStartsFreshInsteadOfBlockingEveryBanner() throws {
        try Data("garbage".utf8).write(to: dir.appendingPathComponent("haven-push-guard.bin"))
        XCTAssertEqual(judge(alice, Data([1, 2, 3])), .fresh)
        XCTAssertEqual(judge(alice, Data([1, 2, 3])), .replay)
    }

    func testTheEarlierClientOnlyWindowFileIsRemovedOnceTheCoreGuardWrites() throws {
        let legacy = dir.appendingPathComponent("haven-push-seen.json")
        try Data("{}".utf8).write(to: legacy)
        XCTAssertEqual(judge(alice, Data([9])), .fresh)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testConcurrentJudgesAdmitExactlyOne() {
        let blob = Data("same".utf8)
        let results = NSLock(); var fresh = 0
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            if judge(alice, blob).mayShow { results.lock(); fresh += 1; results.unlock() }
        }
        XCTAssertEqual(fresh, 1)
    }
}

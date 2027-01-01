import XCTest
@testable import HavenUITestHost

/// The persisted authored-event queue, against the in-process relay: what lands, what waits, what the
/// composer's sync pill is told, and that a dead relay is retried rather than forgotten.
@MainActor
final class RelayBackgroundUploaderTests: XCTestCase {
    private let wire = FakeWire.shared
    private let relayHex = String(repeating: "d7", count: 32)
    /// Its own circle: other suites leave authored events for circles with no relay in the shared queue,
    /// and those never land, so nothing here may reason about the queue as a whole.
    private let circle = "bgup-test-circle"
    private var uploader: BackgroundUploader { BackgroundUploader.shared }

    override func setUp() async throws {
        _ = await Harness.feed()
        wire.install()
        SharedStore.clearAllHttpUrlBad()
        RelayHealth.shared.resetBackoffs()
        let r = RelayMailboxStore.shared
        r.add(circleId: circle, nodeHex: relayHex)
        r.setHttpInterface(relayHex, urls: [FakeWire.relayBase], token: "tok")
        RelayEnrollment.confirm(relayHex)
        await Harness.afterTheLastTest()
        await drain()
    }

    override func tearDown() async throws {
        wire.unreachable = false
        SharedStore.clearAllHttpUrlBad()
        await drain()
        let r = RelayMailboxStore.shared
        r.eraseNow(relayHex); r.dropErased(relayHex); r.unforget(relayHex)
        wire.uninstall()
    }

    /// Land whatever an earlier test left behind: every flush runs against a reachable wire.
    private func drain() async {
        wire.unreachable = false
        SharedStore.clearAllHttpUrlBad()
        RelayHealth.shared.resetBackoffs()
        for _ in 0..<50 {
            if !uploader.hasPending(circleId: circle) && !uploader.isFlushing { return }
            if uploader.isFlushing {
                await Harness.until(FeedStore.shared, timeout: 90, "the running pass ends") { !self.uploader.isFlushing }
            } else {
                await uploader.flush()
            }
        }
    }

    private func envelope(_ tag: String) -> Data { Data("authored-\(tag)-\(UUID().uuidString)".utf8) }
    private func key(_ env: Data) -> String { SharedStore.mailboxKeyHint(circleId: circle, env: env) }

    func testAnEnqueuedEventReachesTheRelayAndTheQueueEmpties() async {
        let env = envelope("lands")
        uploader.enqueue(circleId: circle, env: env)
        XCTAssertTrue(uploader.hasPending(circleId: circle) || wire.relayData(key(env)) != nil)
        await Harness.until(FeedStore.shared, "the event lands on the relay") { self.wire.relayData(self.key(env)) == env }
        await Harness.until(FeedStore.shared, "the circle's queue empties") { !self.uploader.hasPending(circleId: self.circle) && !self.uploader.isFlushing }
        XCTAssertEqual(uploader.progress.pending(circle), 0)
        XCTAssertTrue(wire.requests(method: "PUT", host: FakeWire.relayHost).allSatisfy(\.authorized), "every write is signed")
    }

    /// A full queue drops its oldest for each new event; the pass in flight must not drop the new one too.
    func testAnEventPostedDuringAPassOverAFullQueueIsKept() async {
        wire.unreachable = true
        for i in 0..<200 { uploader.enqueue(circleId: circle, env: envelope("full-\(i)")) }
        await Harness.until(FeedStore.shared, "a pass runs") { self.uploader.isFlushing }
        let new = envelope("new")
        uploader.enqueue(circleId: circle, env: new)
        await drain()
        XCTAssertEqual(wire.relayData(key(new)), new)
    }

    // MARK: how long a small post takes (Jan 1, 2027: two minutes)

    private func secondRelay() -> String {
        let second = String(repeating: "d8", count: 32)
        let r = RelayMailboxStore.shared
        r.add(circleId: circle, nodeHex: second)
        r.setHttpInterface(second, urls: [FakeWire.relay2Base], token: "tok")
        RelayEnrollment.confirm(second)
        return second
    }
    private func forget(_ hex: String) { let r = RelayMailboxStore.shared; r.eraseNow(hex); r.dropErased(hex); r.unforget(hex) }
    private func secondsUntilSent(_ env: Data) async -> Double {
        let t0 = Date()
        uploader.enqueue(circleId: circle, env: env)
        await Harness.until(FeedStore.shared, timeout: 90, "it counts as sent") { !self.uploader.hasPending(circleId: self.circle) }
        let took = Date().timeIntervalSince(t0)
        print("SHARE \(name) \(String(format: "%.1f", took)) s")
        return took
    }

    /// One relay takes every request and never answers. The other is there.
    func testASilentRelayDoesNotHoldUpAPost() async {
        let second = secondRelay()
        defer { forget(second) }
        let link = SlowLink(latency: 0.3, bytesPerSecond: 200_000)
        link.silent = [FakeWire.relayHost]
        link.install()
        let env = envelope("silent")
        let took = await secondsUntilSent(env)
        XCTAssertEqual(wire.relayData(key(env), host: FakeWire.relay2Host), env)
        XCTAssertLessThan(took, 5)
        link.hangUp()
    }

    /// The only relay says nothing for a while, then it is back: within seconds of that, not after a minute's pause.
    func testAPostIsOutSecondsAfterItsRelayIsBack() async {
        wire.unreachable = true
        let env = envelope("back")
        uploader.enqueue(circleId: circle, env: env)
        await Harness.until(FeedStore.shared, "it waits for its next try") {
            self.uploader.progress.retryingCircles.contains(self.circle) && !self.uploader.isFlushing
        }
        wire.unreachable = false      // and nobody clears the pauses of its address
        let t0 = Date()
        await Harness.until(FeedStore.shared, timeout: 90, "it goes out by itself") { self.wire.relayData(self.key(env)) != nil }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 15)
    }

    /// A circle whose relay is away, with a post waiting, is no reason for a post to another circle to wait.
    func testAnotherCirclesRelayDoesNotHoldUpAPost() async {
        let other = "bgup-other-circle", second = String(repeating: "d9", count: 32)
        let r = RelayMailboxStore.shared
        r.add(circleId: other, nodeHex: second)
        r.setHttpInterface(second, urls: [FakeWire.relay2Base], token: "tok")
        RelayEnrollment.confirm(second)
        defer { forget(second) }
        let link = SlowLink(latency: 0.3, bytesPerSecond: 200_000)
        link.silent = [FakeWire.relay2Host]
        link.install()
        for i in 0..<3 { uploader.enqueue(circleId: other, env: envelope("stuck-\(i)")) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let took = await secondsUntilSent(envelope("other"))
        XCTAssertLessThan(took, 5)
        link.hangUp()
        HavenHTTP.testPace = nil
        await Harness.until(FeedStore.shared, timeout: 60, "the other circle's are out too") { !self.uploader.hasPending(circleId: other) }
    }

    func testADeadRelayKeepsTheEventQueuedAndTheNextPassDeliversIt() async {
        wire.unreachable = true
        let env = envelope("dead")
        uploader.enqueue(circleId: circle, env: env)
        await Harness.until(FeedStore.shared, "the pass ends in backoff") {
            self.uploader.hasPending(circleId: self.circle) && self.uploader.progress.backingOff && !self.uploader.isFlushing
        }
        XCTAssertTrue(uploader.hasPending(circleId: circle))
        XCTAssertTrue(uploader.hasAnyPending)
        XCTAssertEqual(uploader.progress.pending(circle), 1)
        XCTAssertNil(wire.relayData(key(env)))
        // The relay comes back; the retry (here driven by hand — the timer is just a schedule) delivers it.
        wire.unreachable = false
        SharedStore.clearAllHttpUrlBad()
        RelayHealth.shared.resetBackoffs()
        await uploader.flush()
        XCTAssertEqual(wire.relayData(key(env)), env)
        XCTAssertFalse(uploader.hasPending(circleId: circle))
        XCTAssertEqual(uploader.progress.pending(circle), 0)
    }

    /// The backfill walks the same events and may put one on the relay first. With the circle's other relay down,
    /// it used to count as "retrying" for as long as that lasted, though friends had it.
    func testAnEventOneRelayAlreadyHasIsNotRetriedForTheOneThatIsDown() async {
        let second = String(repeating: "d8", count: 32)
        let r = RelayMailboxStore.shared
        r.add(circleId: circle, nodeHex: second)
        r.setHttpInterface(second, urls: [FakeWire.relay2Base], token: "tok")
        RelayEnrollment.confirm(second)
        wire.unreachable2 = true
        defer { wire.unreachable2 = false; r.eraseNow(second); r.dropErased(second); r.unforget(second) }
        let env = envelope("backfilled")
        let first = await SharedStore.uploadEvent(circleId: circle, env: env)
        XCTAssertTrue(first, "one relay took it")
        uploader.enqueue(circleId: circle, env: env)
        await Harness.until(FeedStore.shared, "nothing is left to retry") {
            !self.uploader.hasPending(circleId: self.circle) && !self.uploader.isFlushing
        }
        XCTAssertFalse(uploader.progress.retryingCircles.contains(circle))
        // The other relay still gets it once it is back.
        wire.unreachable2 = false
        SharedStore.clearAllHttpUrlBad(); RelayHealth.shared.resetBackoffs()
        _ = await SharedStore.uploadEvent(circleId: circle, env: env)
        XCTAssertEqual(wire.relayData(key(env), host: FakeWire.relay2Host), env)
    }

    func testTheSameEnvelopeWaitsOnce() async {
        wire.unreachable = true
        let head = envelope("head")
        for _ in 0..<3 { uploader.enqueue(circleId: circle, env: head) }
        XCTAssertEqual(uploader.progress.pending(circle), 1)
    }

    func testMaintenanceUploadsNeverShowInTheSyncPill() async {
        wire.unreachable = true
        uploader.enqueue(circleId: circle, env: envelope("head"), maintenance: true)
        await Harness.until(FeedStore.shared, "the maintenance pass has run and failed") {
            !self.uploader.isFlushing && self.uploader.hasPending(circleId: self.circle)
        }
        XCTAssertTrue(uploader.hasPending(circleId: circle), "it is still uploaded…")
        XCTAssertEqual(uploader.progress.pending(circle), 0, "…but is not something the user authored")
    }

    func testTheSyncPillCountsAuthoredMediaOnTopOfEvents() {
        uploader.setAuthoredMediaPending([circle: 3])
        XCTAssertEqual(uploader.progress.mediaPending(circle), 3)
        XCTAssertEqual(uploader.progress.totalPending(circle), 3 + uploader.progress.pending(circle))
        uploader.setAuthoredMediaPending([circle: 3])   // unchanged: no republish
        uploader.setAuthoredMediaPending([:])
        XCTAssertEqual(uploader.progress.mediaPending(circle), 0)
    }

    func testAQueueNeverGrowsPastItsCapAndTheOldestAreDropped() async {
        wire.unreachable = true
        var first: Data?
        for i in 0..<205 {
            let e = envelope("cap-\(i)")
            if i == 0 { first = e }
            uploader.enqueue(circleId: circle, env: e)
        }
        XCTAssertEqual(uploader.progress.pending(circle), 200, "205 queued, the cap keeps the newest 200")
        wire.unreachable = false
        SharedStore.clearAllHttpUrlBad()
        RelayHealth.shared.resetBackoffs()
        await drain()
        XCTAssertFalse(uploader.hasPending(circleId: circle))
        XCTAssertNil(wire.relayData(key(first!)), "the oldest was evicted, never uploaded")
        XCTAssertEqual(wire.relayKeys(prefix: "haven/mailbox/\(circle)/").count, 200)
    }

    func testFlushWithNothingQueuedDoesNothing() async {
        let before = wire.requests().count
        await uploader.flush()
        XCTAssertEqual(wire.requests().count, before)
        XCTAssertFalse(uploader.isFlushing)
    }
}

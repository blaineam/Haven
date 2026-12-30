import XCTest

/// Relay-first media serving + the call / thermal / Low Power heavy-I/O gate.
///
/// Field report: a phone got hot during a call because it streamed a video peer-to-peer to a friend
/// while that blob was (or was about to be) on the user's relay. These pin the decisions that stop it.
final class HeavyWorkPolicyTests: XCTestCase {
    typealias C = HeavyWorkPolicy.Conditions
    typealias R = HeavyWorkPolicy.ServeRequest

    private func friend(onRelay: Bool = false, pending: Bool = false, relay: Bool = true, hints: Int = 0) -> R {
        R(isOwnDevice: false, onRelay: onRelay, uploadPending: pending, circleHasRelay: relay, hintsAlreadySent: hints)
    }
    private func own(pending: Bool = false, handoff: Bool = false, hints: Int = 0) -> R {
        R(isOwnDevice: true, isHandoffTarget: handoff, onRelay: false, uploadPending: pending,
          circleHasRelay: true, hintsAlreadySent: hints)
    }

    // MARK: gate

    func testGateSuspendsForAnyCallLowPowerOrSeriousHeat() {
        XCTAssertFalse(C().suspendHeavyIO)
        XCTAssertTrue(C(havenCall: true).suspendHeavyIO)
        XCTAssertTrue(C(systemCall: true).suspendHeavyIO)
        XCTAssertTrue(C(lowPower: true).suspendHeavyIO)
        XCTAssertTrue(C(heat: .serious).suspendHeavyIO)
        XCTAssertTrue(C(heat: .critical).suspendHeavyIO)
        XCTAssertFalse(C(heat: .fair).suspendHeavyIO, ".fair halves budgets but is not a suspend")
    }

    func testFriendServingNeedsAFullyCoolIdleDevice() {
        XCTAssertTrue(C().peerServingAllowedForFriends)
        XCTAssertFalse(C(heat: .fair).peerServingAllowedForFriends, "warm → relay upload gets the budget, not peer serving")
        XCTAssertFalse(C(havenCall: true).peerServingAllowedForFriends)
        XCTAssertFalse(C(systemCall: true).peerServingAllowedForFriends)
        XCTAssertFalse(C(lowPower: true).peerServingAllowedForFriends)
    }

    // MARK: serving

    /// The reported bug: a friend asks during a call for a blob the relay holds.
    func testNeverStreamDuringACall() {
        let c = C(havenCall: true)
        XCTAssertNotEqual(HeavyWorkPolicy.decideServe(friend(onRelay: true), c), .stream)
        XCTAssertNotEqual(HeavyWorkPolicy.decideServe(friend(relay: false), c), .stream)
        XCTAssertNotEqual(HeavyWorkPolicy.decideServe(own(), c), .stream)
        XCTAssertNotEqual(HeavyWorkPolicy.decideServe(friend(relay: false), C(systemCall: true)), .stream)
    }

    func testRelayHeldBlobIsHintedNotStreamed() {
        XCTAssertEqual(HeavyWorkPolicy.decideServe(friend(onRelay: true), C()), .hintRelay)
    }

    func testPendingUploadIsFinishedFirst() {
        XCTAssertEqual(HeavyWorkPolicy.decideServe(friend(pending: true), C()), .hintWhenUploaded)
    }

    /// Reported Dec 25 2026: "the videos won't sync p2p or via relay". The author's upload kept
    /// failing, and everyone who asked for the video was told to wait for it.
    func testAStalledUploadIsNotSomethingToWaitFor() {
        for var r in [friend(pending: true), own(pending: true)] {
            XCTAssertEqual(HeavyWorkPolicy.decideServe(r, C()), .hintWhenUploaded)
            r.uploadStalled = true
            XCTAssertEqual(HeavyWorkPolicy.decideServe(r, C()), .stream)
            XCTAssertNotEqual(HeavyWorkPolicy.decideServe(r, C(havenCall: true)), .stream)
        }
        var held = friend(onRelay: true, pending: true)
        held.uploadStalled = true
        XCTAssertEqual(HeavyWorkPolicy.decideServe(held, C()), .hintRelay, "one relay holds it already")
        var stalled = friend(pending: true)
        stalled.uploadStalled = true
        XCTAssertEqual(HeavyWorkPolicy.streamReason(stalled, circleKnown: true), "upload-stalled")
    }

    func testNoRelayAtAllStreamsOnlyWhenCool() {
        XCTAssertEqual(HeavyWorkPolicy.decideServe(friend(relay: false), C()), .stream)
        if case .decline = HeavyWorkPolicy.decideServe(friend(relay: false), C(heat: .fair)) {} else {
            XCTFail("warm device must not stream to a friend")
        }
    }

    /// A requester that keeps asking after being pointed at the relay cannot read that copy — after
    /// the hint budget it gets the direct path (only if the gate allows).
    func testHintBudgetFallsBackToDirect() {
        let spent = HeavyWorkPolicy.maxRelayHints
        XCTAssertEqual(HeavyWorkPolicy.decideServe(friend(onRelay: true, hints: spent), C()), .stream)
        if case .decline = HeavyWorkPolicy.decideServe(friend(onRelay: true, hints: spent), C(lowPower: true)) {} else {
            XCTFail("Low Power Mode must not stream even after hints")
        }
    }

    /// Relay neither holds nor is receiving it (e.g. a friend's blob we merely hold) → normal serve.
    func testNotOnRelayNotPendingStreamsWhenCool() {
        XCTAssertEqual(HeavyWorkPolicy.decideServe(friend(), C()), .stream)
    }

    func testOwnDevicesAreServedUnlessSuspended() {
        XCTAssertEqual(HeavyWorkPolicy.decideServe(own(), C()), .stream)
        XCTAssertEqual(HeavyWorkPolicy.decideServe(own(), C(heat: .fair)), .stream, "own-device lane is cheap")
        XCTAssertEqual(HeavyWorkPolicy.decideServe(own(pending: true), C()), .hintWhenUploaded)
        XCTAssertEqual(HeavyWorkPolicy.decideServe(own(pending: true, handoff: true), C()), .stream)
    }

    func testCriticalDeclinesEverything() {
        if case .decline = HeavyWorkPolicy.decideServe(own(), C(heat: .critical)) {} else { XCTFail() }
    }

    // MARK: a friend who is right here

    /// Seen with two phones side by side: the video was only queued for the relay (no upload speed),
    /// so the friend was told to wait for it, and a phone warm from compressing refused outright.
    func testAFriendNearbyIsSentTheMediaAtOnce() {
        for var r in [friend(pending: true), friend(onRelay: true), friend(), friend(relay: false)] {
            r.requesterNearby = true
            XCTAssertEqual(HeavyWorkPolicy.decideServe(r, C()), .stream)
            XCTAssertEqual(HeavyWorkPolicy.decideServe(r, C(heat: .fair)), .stream, "warm from compressing it")
            for c in [C(havenCall: true), C(systemCall: true), C(lowPower: true), C(heat: .serious), C(heat: .critical)] {
                XCTAssertNotEqual(HeavyWorkPolicy.decideServe(r, c), .stream, "calls, heat and Low Power Mode still win")
            }
        }
        XCTAssertTrue(C(heat: .fair).nearbyServingAllowed)
        XCTAssertFalse(C(lowPower: true).nearbyServingAllowed)
    }

    func testNobodyWaitsForTheRelayWhenTheHolderIsNearby() {
        func ask(_ nearby: Bool, _ c: C = C()) -> Bool {
            HeavyWorkPolicy.mayDirectAskAfterRelayMiss(small: false, circleHasRelay: true, ageMs: 5_000,
                                                       userInitiated: false, holderNearby: nearby, c)
        }
        XCTAssertFalse(ask(false))
        XCTAssertTrue(ask(true))
        XCTAssertFalse(ask(true, C(lowPower: true)))
    }

    func testANearbyNameIsMatchedToItsAccount() {
        let account = String(repeating: "ab", count: 32), device = String(repeating: "cd", count: 32)
        let name = String(account.prefix(28)) + "-" + String(device.prefix(28))
        XCTAssertTrue(HeavyWorkPolicy.nearbyPeer(name, isAccount: account))
        XCTAssertFalse(HeavyWorkPolicy.nearbyPeer(name, isAccount: device))
        XCTAssertFalse(HeavyWorkPolicy.nearbyPeer(name, isAccount: String(account.prefix(8))), "a short id matches nobody")
    }

    func testOnlyAPeerThatCouldBeThemHoldsUpTheInternetCopy() {
        let friend = String(repeating: "ab", count: 32), mine = String(repeating: "cd", count: 32)
        let myMac = String(mine.prefix(28)) + "-" + String(repeating: "e", count: 28)
        XCTAssertFalse(HeavyWorkPolicy.nearbyMayReach([], account: friend))
        XCTAssertFalse(HeavyWorkPolicy.nearbyMayReach([myMac], account: friend), "my own Mac beside me is not my friend")
        XCTAssertTrue(HeavyWorkPolicy.nearbyMayReach([myMac], account: mine))
        XCTAssertTrue(HeavyWorkPolicy.nearbyMayReach([String(friend.prefix(60))], account: friend), "an older Haven's name")
        XCTAssertFalse(HeavyWorkPolicy.nearbyMayReach([friend], account: "ab"))
    }

    // MARK: streaming over the internet

    func testAStreamGoesToTheDevicesThatAnswer() {
        let t = DirectStreamTargets(["phone", "mac"])
        XCTAssertEqual(t.next(), .send(["phone", "mac"]), "the first piece finds out who is there")
        XCTAssertEqual(t.next(), .wait)
        t.note("phone", sent: true)
        XCTAssertEqual(t.next(), .send(["phone"]), "the Mac is still being dialed; the phone does not wait for it")
        t.note("mac", sent: false)
        XCTAssertEqual(t.next(), .send(["phone"]))
        t.note("phone", sent: false)
        t.note("phone", sent: false)
        t.note("phone", sent: true)
        t.note("phone", sent: false)
        t.note("phone", sent: false)
        XCTAssertEqual(t.next(), .send(["phone"]), "only failures in a row count")
        t.note("phone", sent: false)
        XCTAssertEqual(t.next(), .nobody)
    }

    func testAStreamToNobodyEnds() {
        XCTAssertEqual(DirectStreamTargets([]).next(), .nobody)
        let t = DirectStreamTargets(["asleep"])
        _ = t.next()
        t.note("asleep", sent: false)
        XCTAssertEqual(t.next(), .nobody)
    }

    func testAStreamIsPacedOnlyOnAFastLink() {
        XCTAssertEqual(DirectStreamPace.pause(sent: 1_000_000, elapsed: 10), 0)
        XCTAssertEqual(DirectStreamPace.pause(sent: 6 * 1024 * 1024, elapsed: 0.5), 1.5, accuracy: 0.001)
    }

    // MARK: telling friends only when they can watch

    func testAVideoIsAnnouncedOnlyOnceFriendsCanFetchIt() {
        let videos = ["vid_a", "vid_b"]
        XCTAssertFalse(HeavyWorkPolicy.watchable(videos: videos, circleHasRelay: true, onReadableRelay: { _ in false }))
        XCTAssertFalse(HeavyWorkPolicy.watchable(videos: videos, circleHasRelay: true, onReadableRelay: { $0 == "vid_a" }))
        XCTAssertTrue(HeavyWorkPolicy.watchable(videos: videos, circleHasRelay: true, onReadableRelay: { _ in true }))
        XCTAssertTrue(HeavyWorkPolicy.watchable(videos: videos, circleHasRelay: false, onReadableRelay: { _ in false }),
                      "with no relay there is nothing to wait for")
        XCTAssertTrue(HeavyWorkPolicy.watchable(videos: [], circleHasRelay: true, onReadableRelay: { _ in false }))
    }

    // MARK: requester patience

    func testFreshRefWaitsForTheRelay() {
        XCTAssertFalse(HeavyWorkPolicy.mayDirectAskAfterRelayMiss(small: false, circleHasRelay: true, ageMs: 30_000,
                                                                 userInitiated: false, C()))
        XCTAssertTrue(HeavyWorkPolicy.mayDirectAskAfterRelayMiss(small: false, circleHasRelay: true,
                                                                ageMs: HeavyWorkPolicy.freshRelayPatienceMs + 1,
                                                                userInitiated: false, C()))
        XCTAssertTrue(HeavyWorkPolicy.mayDirectAskAfterRelayMiss(small: false, circleHasRelay: false, ageMs: 1_000,
                                                                userInitiated: false, C()),
                      "no relay → peers are the only path")
    }

    func testThumbsAreNeverGated() {
        XCTAssertTrue(HeavyWorkPolicy.mayDirectAskAfterRelayMiss(small: true, circleHasRelay: true, ageMs: 1,
                                                                userInitiated: false, C(havenCall: true)))
        XCTAssertTrue(HeavyWorkPolicy.prefetchAllowed(small: true, C(lowPower: true)))
        XCTAssertFalse(HeavyWorkPolicy.prefetchAllowed(small: false, C(lowPower: true)))
    }

    func testSuspendBlocksDirectAsks() {
        XCTAssertFalse(HeavyWorkPolicy.mayDirectAskAfterRelayMiss(small: false, circleHasRelay: false, ageMs: nil,
                                                                 userInitiated: true, C(systemCall: true)))
    }

    // MARK: upload queue

    func testOwnFreshUploadsContinueThroughACall() {
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C()), .init(priority: 5, backfill: 5, mirror: 5))
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C(havenCall: true)), .init(priority: 1, backfill: 0, mirror: 0))
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C(heat: .fair)).priority, 5,
                       "warm → keep uploading your own media to the relay")
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C(heat: .fair)).backfill, 5)
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C(heat: .critical)), .init(priority: 0, backfill: 0, mirror: 0))
    }

    /// Dec 29, 2026: a post with several videos crept along at one file every two seconds because Low Power Mode was on,
    /// on the relay's own Wi-Fi. Turning it off sent nearly everything at once.
    func testLowPowerModeOnWiFiUploadsANewPostAtFullSpeed() {
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C(lowPower: true, onWiFi: true)),
                       .init(priority: 5, backfill: 0, mirror: 0), "older backups and mirroring still wait")
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C(lowPower: true, onWiFi: false)),
                       .init(priority: 1, backfill: 0, mirror: 0), "off Wi-Fi nothing changes")
        // A call or a hot phone keeps its limit, on Wi-Fi and in Low Power Mode too.
        for c in [C(havenCall: true, lowPower: true, onWiFi: true), C(systemCall: true, lowPower: true, onWiFi: true),
                  C(havenCall: true, onWiFi: true), C(heat: .serious, lowPower: true, onWiFi: true), C(heat: .serious, onWiFi: true)] {
            XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, c), .init(priority: 1, backfill: 0, mirror: 0))
        }
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C(heat: .critical, lowPower: true, onWiFi: true)),
                       .init(priority: 0, backfill: 0, mirror: 0))
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C(heat: .fair, lowPower: true, onWiFi: true)).priority, 5)
        // Everything else Low Power Mode holds back stays held back on Wi-Fi.
        let c = C(lowPower: true, onWiFi: true)
        XCTAssertTrue(c.suspendHeavyIO); XCTAssertFalse(c.peerServingAllowedForFriends)
        XCTAssertFalse(c.backgroundMirrorAllowed); XCTAssertFalse(HeavyWorkPolicy.prefetchAllowed(small: false, c))
        XCTAssertNotEqual(HeavyWorkPolicy.decideServe(friend(relay: false), c), .stream)
    }

    /// rc.3 field report: a warm iPhone kept mirroring a just-recovered history. Mirroring media this
    /// device is not the only holder of is background work — it stops at `.fair`, not `.serious`.
    func testMirroringStopsAlreadyWhenWarm() {
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C(heat: .fair)).mirror, 0)
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, phone: true, C(heat: .fair)).mirror, 0)
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C(lowPower: true)).mirror, 0)
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, C()).mirror, 5, "cool Mac: full mirror budget")
        XCTAssertEqual(HeavyWorkPolicy.uploadBudget(base: 5, phone: true, C()).mirror,
                       HeavyWorkPolicy.phoneMirrorPerPass, "cool phone: a small trickle per pass")
        XCTAssertFalse(C(heat: .fair).backgroundMirrorAllowed)
        XCTAssertTrue(C().backgroundMirrorAllowed)
    }

    /// The QA attribution of a direct friend serve names its cause (e2e `relayfirst`).
    func testStreamReasonNamesWhyNoHintAnsweredIt() {
        XCTAssertEqual(HeavyWorkPolicy.streamReason(friend(onRelay: true, relay: false), circleKnown: false), "circle-unresolved")
        XCTAssertEqual(HeavyWorkPolicy.streamReason(friend(relay: false), circleKnown: true), "circle-has-no-relay")
        XCTAssertEqual(HeavyWorkPolicy.streamReason(friend(onRelay: true, hints: HeavyWorkPolicy.maxRelayHints), circleKnown: true),
                       "hints-exhausted")
        XCTAssertEqual(HeavyWorkPolicy.streamReason(friend(), circleKnown: true), "not-on-relay-nor-queued")
    }

    /// On a satellite link only satellite-safe media may leave — by ANY path (a friend's media-wanted
    /// ask used to force the full original onto the relay mid-pass).
    func testUltraConstrainedLinkMovesOnlySatelliteSafeMedia() {
        XCTAssertTrue(HeavyWorkPolicy.mayMoveOverLink(ultraConstrained: false, satelliteSafe: false))
        XCTAssertTrue(HeavyWorkPolicy.mayMoveOverLink(ultraConstrained: false, satelliteSafe: true))
        XCTAssertTrue(HeavyWorkPolicy.mayMoveOverLink(ultraConstrained: true, satelliteSafe: true))
        XCTAssertFalse(HeavyWorkPolicy.mayMoveOverLink(ultraConstrained: true, satelliteSafe: false))
    }

    // MARK: fresh media lane

    /// Regression (multirelay "video completes after R_A died [stub]"): the fresh lane parked after its
    /// fifth round, so a video that landed on a relay after ~80 s was never asked for again in time.
    func testFreshLaneNeverParksAndKeepsTheSlowCadence() {
        XCTAssertEqual((0..<5).map { FreshMediaLane.gap(afterAttempt: $0) }, [5_000, 10_000, 20_000, 45_000, 90_000])
        for n in 5..<50 { XCTAssertEqual(FreshMediaLane.gap(afterAttempt: n), 90_000, "attempt \(n) must still be scheduled") }
        XCTAssertEqual(FreshMediaLane.gap(afterAttempt: -3), 5_000)
    }
}

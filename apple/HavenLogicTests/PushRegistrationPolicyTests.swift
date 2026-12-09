import XCTest

final class PushRegistrationPolicyTests: XCTestCase {
    typealias P = PushRegistrationPolicy

    func testPermissionDeniedUnregistersOnlyWhenRegistered() {
        XCTAssertEqual(P.action(for: .denied, hasRegistration: true), .unregister)
        XCTAssertEqual(P.action(for: .denied, hasRegistration: false), .nothing)
    }

    func testAuthorizedRegistersAndUndecidedDoesNothing() {
        XCTAssertEqual(P.action(for: .authorized, hasRegistration: false), .register)
        XCTAssertEqual(P.action(for: .authorized, hasRegistration: true), .register)
        XCTAssertEqual(P.action(for: .notDetermined, hasRegistration: true), .nothing)
    }

    func testRenewalIsDueWhenNeverRegisteredOrAWeekOld() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        XCTAssertTrue(P.renewalDue(lastRegisteredAt: nil, now: now))
        XCTAssertFalse(P.renewalDue(lastRegisteredAt: now.addingTimeInterval(-6 * 86400), now: now))
        XCTAssertTrue(P.renewalDue(lastRegisteredAt: now.addingTimeInterval(-7 * 86400), now: now))
        XCTAssertTrue(P.renewalDue(lastRegisteredAt: now.addingTimeInterval(-90 * 86400), now: now))
        // A clock set back (last success "in the future") must not suppress renewal forever.
        XCTAssertTrue(P.renewalDue(lastRegisteredAt: now.addingTimeInterval(30 * 86400), now: now))
    }

    func testRemovalsCoverBothTokensAndSignTheRightMaterial() {
        let r = P.removals(token: "aa", voipToken: "bb")
        XCTAssertEqual(r, [.init(token: "aa", voip: false), .init(token: "bb", voip: true)])
        XCTAssertEqual(r[0].path, "/unregister")
        XCTAssertEqual(r[0].material, "unregister-v1:aa")
        XCTAssertEqual(r[1].path, "/unregister-voip")
        XCTAssertEqual(r[1].material, "unregister-voip-v1:bb")
        XCTAssertEqual(P.removals(token: nil, voipToken: ""), [])
    }

    func testQueueDeduplicatesAndRegisteringAgainCancelsTheRemoval() {
        let a = P.Removal(token: "aa", voip: false)
        var q = P.queue([], a)
        q = P.queue(q, a)
        XCTAssertEqual(q, [a])
        XCTAssertEqual(P.cancelling(q, registered: "aa", voip: true), [a], "a VoIP registration does not cancel the regular removal")
        XCTAssertEqual(P.cancelling(q, registered: "aa", voip: false), [])
    }

    func testOnlyDefinitiveAnswersSettleARemoval() {
        XCTAssertTrue(P.isSettled(status: 200))
        XCTAssertFalse(P.isSettled(status: 401), "an unauthorised or missing answer is retried, not treated as removed")
        XCTAssertFalse(P.isSettled(status: 404), "a route mid-deploy is not proof the row is gone")
        XCTAssertFalse(P.isSettled(status: 400))
        XCTAssertFalse(P.isSettled(status: nil), "offline: retry next launch")
        XCTAssertFalse(P.isSettled(status: 503))
        XCTAssertFalse(P.isSettled(status: 429))
    }

    func testUnsettledRemovalsBackOffAndAreEventuallyGivenUp() {
        let r = P.Removal(token: "aa", voip: false)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(P.sendDue(r, now: t0), "a fresh removal goes at once")
        var q = P.afterFailedSend([r], r, now: t0)
        XCTAssertEqual(q.first?.attempts, 1)
        XCTAssertFalse(P.sendDue(q[0], now: t0.addingTimeInterval(30)))
        XCTAssertTrue(P.sendDue(q[0], now: t0.addingTimeInterval(61)))
        XCTAssertEqual(P.retryDelay(afterAttempts: 3), 240)
        XCTAssertEqual(P.retryDelay(afterAttempts: 40), 12 * 3600, "capped")
        for _ in 0..<(P.maxAttempts - 1) { q = P.afterFailedSend(q, r, now: t0) }
        XCTAssertTrue(q.isEmpty, "given up after the bounded number of tries; the relay's expiry covers the rest")
    }

    func testAttemptCountersDoNotChangeWhichRemovalIsWhich() {
        let a = P.Removal(token: "aa", voip: false)
        let b = P.Removal(token: "aa", voip: false, attempts: 5, lastTryAt: 9)
        XCTAssertEqual(a, b)
        XCTAssertEqual(P.queue([b], a), [b], "no duplicate")
        XCTAssertEqual(P.cancelling([b], registered: "aa", voip: false), [])
        let old = Data(#"[{"token":"aa","voip":true}]"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode([P.Removal].self, from: old).first?.attempts, 0, "a queue saved by an older version still loads")
    }

    func testTurningNotificationsOffAndBackOnCancelsTheQueuedRemovalAndRegistersAgain() {
        let q = P.removals(token: "aa", voipToken: "vv")
        XCTAssertEqual(P.cancelling(P.cancelling(q, registered: "aa", voip: false), registered: "vv", voip: true), [])
        XCTAssertTrue(P.reRegistrationDue(hasToken: false, hadPendingRemoval: true, lastRegisteredAt: Date(), now: Date()), "a pending removal means we were off: register again now")
        XCTAssertTrue(P.reRegistrationDue(hasToken: false, hadPendingRemoval: false, lastRegisteredAt: Date(), now: Date()))
        XCTAssertFalse(P.reRegistrationDue(hasToken: true, hadPendingRemoval: false, lastRegisteredAt: Date(), now: Date()))
    }

    func testADeviceThatWasOffBeforeTheUpdateRemovesItsOldTokenOnce() {
        XCTAssertEqual(P.action(for: .denied, hasRegistration: false, legacyCleanupDone: false), .removeLegacy)
        XCTAssertEqual(P.action(for: .denied, hasRegistration: false, legacyCleanupDone: true), .nothing)
        XCTAssertEqual(P.action(for: .denied, hasRegistration: true, legacyCleanupDone: false), .unregister)
        XCTAssertEqual(P.action(for: .notDetermined, hasRegistration: false, legacyCleanupDone: false), .nothing)
        XCTAssertEqual(P.action(for: .authorized, hasRegistration: false, legacyCleanupDone: false), .register)
    }

    func testALegacyCleanupTokenIsRemovedOnlyWhileNotificationsAreStillOff() {
        XCTAssertEqual(P.tokenUse(cleaningLegacy: true, auth: .denied), .removeLegacy)
        XCTAssertEqual(P.tokenUse(cleaningLegacy: true, auth: .authorized), .register, "turned on while the token was on its way: it is wanted")
        XCTAssertEqual(P.tokenUse(cleaningLegacy: true, auth: .notDetermined), .register)
        XCTAssertEqual(P.tokenUse(cleaningLegacy: false, auth: .denied), .register, "no cleanup waiting: an ordinary token")
        XCTAssertEqual(P.tokenUse(cleaningLegacy: false, auth: .authorized), .register)
    }

    func testALegacyCleanupAsksTheOSOncePerLaunch() {
        XCTAssertTrue(P.mayStartLegacyCleanup(attemptedThisLaunch: false))
        XCTAssertFalse(P.mayStartLegacyCleanup(attemptedThisLaunch: true), "a foreground in the same launch does not ask again")
    }
}

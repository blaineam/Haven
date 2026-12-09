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
        XCTAssertTrue(P.isSettled(status: 401), "a refused request will not get better by retrying")
        XCTAssertFalse(P.isSettled(status: nil), "offline: retry next launch")
        XCTAssertFalse(P.isSettled(status: 503))
        XCTAssertFalse(P.isSettled(status: 429))
    }
}

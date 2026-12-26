import XCTest

final class LostHistoryPlanTests: XCTestCase {
    private let relay = String(repeating: "5c", count: 32)

    func testAReinstallGoesBackToItsOwnAccountsRelaysOnly() {
        let kept = LostHistoryPlan.Relays(account: "me", relays: [relay, "short"])
        XCTAssertEqual(LostHistoryPlan.relaysToRestore(kept, account: "me", known: []), [relay])
        XCTAssertNil(LostHistoryPlan.relaysToRestore(kept, account: "someone else", known: []))
        XCTAssertNil(LostHistoryPlan.relaysToRestore(kept, account: "", known: []))
        XCTAssertNil(LostHistoryPlan.relaysToRestore(kept, account: "me", known: [String(repeating: "aa", count: 32)]))
        XCTAssertNil(LostHistoryPlan.relaysToRestore(.init(account: "me", relays: []), account: "me", known: []))
    }

    func testTheReloadGoesOnUntilNoNewCircleTurnsUp() {
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: [], covered: [], quietTicks: 99), .wait, "no relay yet is not done")
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: ["default"], covered: [], quietTicks: 0), .wait,
                       "the DMs are still arriving")
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: ["default"], covered: [], quietTicks: 6), .load)
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: ["default", "dm:a"], covered: [], quietTicks: 0), .load)
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: ["default"], covered: ["default"], quietTicks: 3), .wait)
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: ["default", "dm:a"], covered: ["default"], quietTicks: 40), .load)
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: ["default"], covered: ["default"], quietTicks: 18), .finish)
    }

    func testDirectMessagesAreReadFirstAndTheDefaultCircleLast() {
        XCTAssertEqual(LostHistoryPlan.readingOrder(["default", "c1", "dm:a", "c2", "dm:b"]), ["dm:a", "dm:b", "c1", "c2", "default"])
    }

    func testOtherDevicesGetAHeadStartAndNotForever() {
        XCTAssertFalse(LostHistoryPlan.waitForDevices(askedAt: 0, now: 1000, receiving: false), "none to ask")
        XCTAssertTrue(LostHistoryPlan.waitForDevices(askedAt: 1000, now: 1299, receiving: false))
        XCTAssertFalse(LostHistoryPlan.waitForDevices(askedAt: 1000, now: 1300, receiving: false))
        XCTAssertTrue(LostHistoryPlan.waitForDevices(askedAt: 1000, now: 1300, receiving: true))
        XCTAssertFalse(LostHistoryPlan.waitForDevices(askedAt: 1000, now: 2800, receiving: true))
    }

    func testOnlyAReceivedHandshakeNamesItsSender() {
        XCTAssertEqual(LostHistoryPlan.helloSender("haven/mailbox/default/__hello__/me/FRIEND/d1"), "friend")
        XCTAssertNil(LostHistoryPlan.helloSender("hello@node|haven/mailbox/default/__hello__/friend/me/d1"), "one I sent")
        XCTAssertNil(LostHistoryPlan.helloSender("haven/mailbox/default/d1"))
        XCTAssertNil(LostHistoryPlan.helloSender("haven/mailbox/default/__hello__/me"))
    }

    func testACircleThatGainedAMemberIsDueAgain() {
        XCTAssertNotEqual(LostHistoryPlan.coverKey("default", members: 1), LostHistoryPlan.coverKey("default", members: 2))
        XCTAssertNotEqual(LostHistoryPlan.coverKey("dm:a", members: 2), LostHistoryPlan.coverKey("dm:b", members: 2))
    }

    func testAHugeCircleIsReadInParts() {
        let work = Array(0..<100)
        XCTAssertEqual(LostHistoryPlan.take(work, budget: 100), work)
        XCTAssertEqual(LostHistoryPlan.take(work, budget: .max), work)
        let part = LostHistoryPlan.take(work, budget: 30)
        XCTAssertEqual(Set(part).count, 30)
        XCTAssertTrue(LostHistoryPlan.take(work, budget: 0).isEmpty)
        XCTAssertTrue(LostHistoryPlan.take(work, budget: -1).isEmpty)
    }
}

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
        let work = (0..<100).map { String(format: "%03d", $0) }.shuffled()
        func take(_ after: String?, _ budget: Int) -> [String] {
            LostHistoryPlan.take(work, key: { $0 }, after: after, budget: budget)
        }
        XCTAssertEqual(take(nil, 100), work)
        XCTAssertEqual(take("050", .max), work)
        XCTAssertEqual(take(nil, 3), ["000", "001", "002"])
        XCTAssertEqual(take("002", 3), ["003", "004", "005"])
        XCTAssertEqual(take("0025", 2), ["003", "004"], "the entry it stopped at is done with meanwhile")
        XCTAssertEqual(take("098", 3), ["099", "000", "001"], "around again")
        XCTAssertEqual(take("099", 2), ["000", "001"])
        XCTAssertTrue(take(nil, 0).isEmpty)
        XCTAssertTrue(take(nil, -1).isEmpty)
    }

    /// One entry in 115,413 is the key to what a friend wrote. Most others stay due, waiting for such a key.
    func testEveryEntryOfAHugeCircleIsReadOnceBeforeAnyIsReadAgain() {
        let work = (0..<115_413).map { String(format: "%06d", $0) }
        var seen = Set<String>(), cursor: String?, launches = 0
        while seen.count < work.count {
            let part = LostHistoryPlan.take(work, key: { $0 }, after: cursor, budget: LostHistoryPlan.entriesPerLaunch)
            let new = seen.union(part).count - seen.count
            XCTAssertTrue(new == part.count || new + seen.count == work.count, "nothing twice in one round")
            seen.formUnion(part)
            cursor = part.last
            launches += 1
            guard launches < 100 else { return XCTFail("not all read") }
        }
        XCTAssertEqual(launches, 29)
        XCTAssertLessThanOrEqual(2 * launches, LostHistoryPlan.maxLaunches, "a friend's posts may come before their key")
    }
}

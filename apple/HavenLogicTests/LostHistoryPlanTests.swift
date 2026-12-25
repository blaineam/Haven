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
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: ["default"], covered: [], quietTicks: 0), .load)
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: ["default"], covered: ["default"], quietTicks: 3), .wait)
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: ["default", "dm:a"], covered: ["default"], quietTicks: 40), .load)
        XCTAssertEqual(LostHistoryPlan.nextStep(circles: ["default"], covered: ["default"], quietTicks: 18), .finish)
    }
}

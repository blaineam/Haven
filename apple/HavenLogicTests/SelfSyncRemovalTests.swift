import XCTest

final class SelfSyncRemovalTests: XCTestCase {
    private func intended(_ key: String, deleted: Set<String> = [], removed: Set<String> = []) -> Bool {
        SelfSyncRemoval.intended(key: key, circleDeleted: { deleted.contains($0) }, contactRemoved: { removed.contains($0) })
    }

    /// A phone whose history was lost holds only the default circle the boot made.
    func testACircleThisDeviceMerelyDoesNotHoldIsNeverPublishedAsRemoved() {
        XCTAssertFalse(intended("circle:family"))
        XCTAssertFalse(intended("circle:dm:aa:bb"))
        XCTAssertFalse(intended("contact:ab"))
        XCTAssertTrue(intended("circle:family", deleted: ["family"]))
        XCTAssertFalse(intended("circle:family", deleted: ["friends"]))
        XCTAssertTrue(intended("contact:ab", removed: ["ab"]))
        XCTAssertTrue(intended("blocked:ab"), "unblocking still reaches the other devices")
    }

    func testTheBootsOwnEmptyCircleLosesToTheAccountsRecordOfIt() {
        let empty: Set<String> = ["circle:default"]
        XCTAssertEqual(SelfSyncRemoval.stamp(key: "circle:default", now: 900, startedEmpty: true, emptyCircleKeys: empty), 1)
        XCTAssertEqual(SelfSyncRemoval.stamp(key: "circle:default", now: 900, startedEmpty: false, emptyCircleKeys: empty), 900)
        XCTAssertEqual(SelfSyncRemoval.stamp(key: "circle:family", now: 900, startedEmpty: true, emptyCircleKeys: empty), 900)
        XCTAssertEqual(SelfSyncRemoval.stamp(key: "profile:name", now: 900, startedEmpty: true, emptyCircleKeys: empty), 900)
    }
}

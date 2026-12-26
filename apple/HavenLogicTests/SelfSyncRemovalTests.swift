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

final class SelfSyncRevivalTests: XCTestCase {
    private typealias Circle = SelfSyncRevival.Circle
    private func bundle(_ b: UInt8, tail: UInt8 = 0) -> Data { Data(repeating: b, count: 32) + Data([tail]) }

    func testACircleTheOtherDevicesListComesBackWhole() {
        let mac = Circle(name: "Family", bundles: [bundle(1), bundle(2)], relays: ["r1"], creator: Data([9]))
        XCTAssertEqual(SelfSyncRevival.merged(mine: nil, theirs: [mac], removed: { _ in false }), mac)
        XCTAssertNil(SelfSyncRevival.merged(mine: mac, theirs: [mac], removed: { _ in false }), "nothing to say again")
        XCTAssertNil(SelfSyncRevival.merged(mine: nil, theirs: [], removed: { _ in false }))
    }

    func testTheEmptyDefaultCircleGetsItsMembersBackAndLosesNothing() {
        let mine = Circle(name: "My Circle", bundles: [bundle(3)], relays: ["r2"], creator: nil)
        let mac = Circle(name: "Old name", bundles: [bundle(1), bundle(3, tail: 7)], relays: ["r1", "r2"], creator: nil)
        XCTAssertEqual(SelfSyncRevival.merged(mine: mine, theirs: [mac], removed: { _ in false }),
                       Circle(name: "My Circle", bundles: [bundle(3), bundle(1)], relays: ["r2", "r1"], creator: nil))
    }

    func testARemovedMemberStaysOut() {
        let mac = Circle(name: "c", bundles: [bundle(1), bundle(2), Data([1, 2])], relays: [], creator: nil)
        let r = SelfSyncRevival.merged(mine: nil, theirs: [mac], removed: { $0 == Data(repeating: 2, count: 32) })
        XCTAssertEqual(r?.bundles, [bundle(1)], "and a malformed bundle is not a member")
    }

    func testADMWithADeletedContactStaysGone() {
        XCTAssertTrue(SelfSyncRevival.namesRemovedContact("dm:aa-bb", { $0 == "bb" }))
        XCTAssertFalse(SelfSyncRevival.namesRemovedContact("dm:aa-bb", { $0 == "cc" }))
        XCTAssertFalse(SelfSyncRevival.namesRemovedContact("default", { _ in true }))
    }
}

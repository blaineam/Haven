import XCTest

final class SpotlightPolicyTests: XCTestCase {
    func testItemsLiveInANamedIndexThatIsUnreadableWhileLocked() {
        XCTAssertEqual(SpotlightPolicy.protection, .complete)
        XCTAssertFalse(SpotlightPolicy.indexName.isEmpty)
    }

    func testOnlyAnEnabledUnlockedCircleOnAnUnlockedDeviceIsIndexed() {
        XCTAssertTrue(SpotlightPolicy.mayIndex(enabled: true, locked: false, deviceUnlocked: true))
        XCTAssertFalse(SpotlightPolicy.mayIndex(enabled: false, locked: false, deviceUnlocked: true))
        XCTAssertFalse(SpotlightPolicy.mayIndex(enabled: true, locked: true, deviceUnlocked: true), "a biometric-locked circle is never indexed")
        XCTAssertFalse(SpotlightPolicy.mayIndex(enabled: true, locked: false, deviceUnlocked: false), "no writes while the device is locked")
    }

    func testUnsentEmptyAndStoryPostsAreNotIndexable() {
        XCTAssertTrue(SpotlightPolicy.isIndexable(unsent: false, body: "hello", story: false))
        XCTAssertFalse(SpotlightPolicy.isIndexable(unsent: true, body: "hello", story: false))
        XCTAssertFalse(SpotlightPolicy.isIndexable(unsent: false, body: "", story: false))
        XCTAssertFalse(SpotlightPolicy.isIndexable(unsent: false, body: "hello", story: true))
    }

    func testRemovedPostsAreReportedStale() {
        XCTAssertEqual(SpotlightPolicy.staleIds(previous: ["post:1", "post:2", "post:3"], current: ["post:2"]), ["post:1", "post:3"])
        XCTAssertEqual(SpotlightPolicy.staleIds(previous: [], current: ["post:2"]), [])
    }

    func testCirclesThatStopQualifyingAreOrphaned() {
        XCTAssertEqual(SpotlightPolicy.orphanedCircles(indexed: ["a", "b", "c"], eligible: ["b"]), ["a", "c"])
        XCTAssertEqual(SpotlightPolicy.orphanedCircles(indexed: [], eligible: ["b"]), [])
    }

    func testIdentifiersRoundTripAndDomainsAreCircleScoped() {
        XCTAssertEqual(SpotlightPolicy.postId(fromIdentifier: SpotlightPolicy.itemId(postId: "p9")), "p9")
        XCTAssertNil(SpotlightPolicy.postId(fromIdentifier: "other:p9"))
        XCTAssertNotEqual(SpotlightPolicy.domain("a"), SpotlightPolicy.domain("b"))
    }

    func testLegacyCleanupRunsOncePerInstall() {
        let d = UserDefaults(suiteName: "spot-\(UUID().uuidString)")!
        XCTAssertTrue(SpotlightPolicy.needsLegacyCleanup(d))
        SpotlightPolicy.markLegacyCleaned(d)
        XCTAssertFalse(SpotlightPolicy.needsLegacyCleanup(d))
    }
}

import XCTest

final class MediaSweepGuardTests: XCTestCase {
    private let aside = "haven-feed.unreadable-1798230000-ABCD1234-haven-feed.json"

    func testMissingHistoryBesideStoredMediaIsHeld() {
        XCTAssertTrue(MediaSweepGuard.historyMissing(.init(stateAbsent: true, storedMedia: 1)))
        XCTAssertTrue(MediaSweepGuard.historyMissing(.init(setAsideNow: true, storedMedia: 400)))
        XCTAssertFalse(MediaSweepGuard.historyMissing(.init(stateAbsent: true, storedMedia: 0)), "a new install has nothing to lose")
        XCTAssertFalse(MediaSweepGuard.historyMissing(.init(fileNames: ["haven-feed.json"], storedMedia: 400)), "an ordinary launch")
    }

    /// 2.4.1 / 2.4.2 already moved the file and started fresh: the next launch loads a healthy (nearly
    /// empty) file, and only the set-aside copy says what happened.
    func testAnEarlierSetAsideCopyStillCountsUntilTheUserCleansUp() {
        let names = ["haven-feed.json", aside]
        XCTAssertTrue(MediaSweepGuard.historyMissing(.init(fileNames: names, storedMedia: 400)))
        XCTAssertFalse(MediaSweepGuard.historyMissing(.init(fileNames: names, storedMedia: 400, clearedAt: 1_798_230_001)))
        XCTAssertTrue(MediaSweepGuard.historyMissing(.init(fileNames: names, storedMedia: 400, clearedAt: 1_798_229_999)))
        XCTAssertNil(MediaSweepGuard.setAsideStamp("haven-feed.json"))
        XCTAssertNil(MediaSweepGuard.setAsideStamp("haven-feed.id-12.json"))
    }

    func testAnUnaskedSweepNeverTakesMediaWhileHistoryIsMissing() {
        let orphans = ["img_a.jpg", "vid_b.mp4", "mint_c.mp4", "incoming_d.part", ".seal-img_e.tmp"]
        XCTAssertEqual(MediaSweepGuard.deletable(orphans: orphans, stored: 500, unasked: true, historyMissing: true),
                       ["mint_c.mp4", "incoming_d.part", ".seal-img_e.tmp"])
        XCTAssertEqual(MediaSweepGuard.deletable(orphans: orphans, stored: 500, unasked: true, historyMissing: false), orphans)
        XCTAssertEqual(MediaSweepGuard.deletable(orphans: orphans, stored: 500, unasked: false, historyMissing: true), orphans,
                       "the person asked, after the warning")
    }

    /// The backstop for a cause nobody thought of: a feed that lost most of its posts.
    func testAnUnaskedSweepNeverTakesALargeShareOfTheLibrary() {
        let most = (0..<300).map { "img_\($0).jpg" }
        XCTAssertEqual(MediaSweepGuard.deletable(orphans: most, stored: 310, unasked: true, historyMissing: false), [])
        let few = Array(most.prefix(20))
        XCTAssertEqual(MediaSweepGuard.deletable(orphans: few, stored: 310, unasked: true, historyMissing: false), few)
        let small = Array(most.prefix(3))
        XCTAssertEqual(MediaSweepGuard.deletable(orphans: small, stored: 4, unasked: true, historyMissing: false), small)
    }

    func testTheHoldLastsUntilItIsReleased() {
        let name = "media-sweep-guard-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        XCTAssertFalse(MediaSweepGuard.isHeld(d))
        MediaSweepGuard.hold(d)
        XCTAssertTrue(MediaSweepGuard.isHeld(d))
        MediaSweepGuard.release(d, now: Date(timeIntervalSince1970: 1_798_240_000))
        XCTAssertFalse(MediaSweepGuard.isHeld(d))
        XCTAssertEqual(MediaSweepGuard.clearedAt(d), 1_798_240_000)
    }
}

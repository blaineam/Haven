import XCTest

/// The profile photo suggestion: only with a friend and no photo, a month apart, three times at most.
final class PhotoNudgeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testWaitsForAFriendAndStopsWithAPhoto() {
        XCTAssertFalse(PhotoNudge().isDue(hasPhoto: false, friends: 0, now: now))
        XCTAssertTrue(PhotoNudge().isDue(hasPhoto: false, friends: 1, now: now))
        XCTAssertFalse(PhotoNudge().isDue(hasPhoto: true, friends: 9, now: now))
    }

    func testDismissingHidesItForAMonthAndTheThirdTimeForGood() {
        var nudge = PhotoNudge()
        var t = now
        for left in [true, true, false] {
            nudge.dismiss(now: t)
            XCTAssertFalse(nudge.isDue(hasPhoto: false, friends: 1, now: t.addingTimeInterval(PhotoNudge.rest - 1)))
            t += PhotoNudge.rest
            XCTAssertEqual(nudge.isDue(hasPhoto: false, friends: 1, now: t), left)
        }
        XCTAssertFalse(nudge.isDue(hasPhoto: false, friends: 1, now: t.addingTimeInterval(PhotoNudge.rest * 100)))
    }
}

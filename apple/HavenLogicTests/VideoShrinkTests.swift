import XCTest
@testable import HavenLogicTests

/// Dec 30, 2026: camera files went out as they were whenever compressing failed, and the post on screen waited behind
/// everything else in the feed, or for good during a call.
@MainActor
final class VideoShrinkTests: XCTestCase {

    // MARK: making it small

    func testLeavingTheAppMidwayStartsOverInsteadOfGivingUp() async {
        var left = 0, tries = 0, opened = 0
        let ok = await VideoShrink.untilSmall(interruptions: { left }, untilOpen: { opened += 1 }, rest: {}) {
            tries += 1
            if tries < 6 { left += 1; return false }   // five times in a row the encoder is taken away
            return true
        }
        XCTAssertTrue(ok)
        XCTAssertEqual(tries, 6)
        XCTAssertEqual(opened, 6, "each try waits for the app to be open")
    }

    func testAFileThatReallyFailsIsTriedTwiceAndThenSaidSo() async {
        var tries = 0
        let ok = await VideoShrink.untilSmall(interruptions: { 0 }, untilOpen: {}, rest: {}) { tries += 1; return false }
        XCTAssertFalse(ok)
        XCTAssertEqual(tries, 2)
    }

    func testItEndsEvenForSomeoneWhoKeepsLeaving() async {
        var left = 0
        let ok = await VideoShrink.untilSmall(interruptions: { left }, untilOpen: {}, rest: {}) { left += 1; return false }
        XCTAssertFalse(ok)
        XCTAssertEqual(left, VideoShrink.maxInterruptions)
    }

    func testOnlyASmallOrLeanCameraFileGoesAsItIs() {
        XCTAssertFalse(VideoShrink.fineAsItIs(bytes: 120_000_000, seconds: 20), "a 4K clip")
        XCTAssertTrue(VideoShrink.fineAsItIs(bytes: 5_000_000, seconds: 1))
        XCTAssertTrue(VideoShrink.fineAsItIs(bytes: 30_000_000, seconds: 100), "already as lean as ours")
        XCTAssertFalse(VideoShrink.fineAsItIs(bytes: 30_000_000, seconds: 0), "a length nobody knows says nothing")
        XCTAssertFalse(VideoShrink.fineAsItIs(bytes: 30_000_000, seconds: .nan))
    }

    // MARK: downloads

    func testWhatIsOnScreenComesFirstThenTheNewestAndPhotosBeforeVideos() {
        let got = DownloadOrder.sorted([
            .init(ref: "old-photo", createdAt: 1),
            .init(ref: "new-video", video: true, createdAt: 9),
            .init(ref: "seen-video", onScreen: true, video: true, createdAt: 2),
            .init(ref: "new-photo", createdAt: 9),
            .init(ref: "seen-newer", onScreen: true, video: true, createdAt: 3),
        ]).map(\.ref)
        XCTAssertEqual(got, ["seen-newer", "seen-video", "new-photo", "new-video", "old-photo"])
    }

    func testACallOrLowPowerModeStillLoadsWhatIsOnScreenButAHotPhoneWaits() {
        XCTAssertEqual(DownloadOrder.onScreenWhilePaused(.init(havenCall: true)), 2)
        XCTAssertEqual(DownloadOrder.onScreenWhilePaused(.init(systemCall: true)), 2)
        XCTAssertEqual(DownloadOrder.onScreenWhilePaused(.init(lowPower: true)), 2)
        XCTAssertEqual(DownloadOrder.onScreenWhilePaused(.init(heat: .serious)), 0)
        XCTAssertEqual(DownloadOrder.onScreenWhilePaused(.init(havenCall: true, heat: .critical)), 0)
        XCTAssertEqual(DownloadOrder.onScreenWhilePaused(.init(forced: "qa")), 0)
    }

    func testAFullLaneMakesRoomForOneThingOnScreen() {
        XCTAssertFalse(RestoreAdmission.admits(.video, running: 2))
        XCTAssertTrue(RestoreAdmission.admitsOnScreen(.video, running: 2, onScreen: 0))
        XCTAssertFalse(RestoreAdmission.admitsOnScreen(.video, running: 3, onScreen: 1))
        XCTAssertTrue(RestoreAdmission.admitsOnScreen(.video, running: 1, onScreen: 1))
    }
}

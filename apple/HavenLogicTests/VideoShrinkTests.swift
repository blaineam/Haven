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

    // MARK: videos already sent at full size

    func testOnlyAVideoThatSlippedThroughIsMadeSmallerByItself() {
        func slipped(_ ref: String = "vid_a", bytes: Int = 120_000_000, optimizes: Bool = true) -> Bool {
            VideoShrink.slippedThrough(ref: ref, bytes: bytes, seconds: 20, originals: ["vid_original"], kept: ["vid_chosen"], optimizes: optimizes)
        }
        XCTAssertTrue(slipped())
        XCTAssertFalse(slipped(bytes: 6_000_000), "small enough as it is")
        XCTAssertFalse(slipped("vid_original"), "sent along on purpose")
        XCTAssertFalse(slipped("vid_chosen"), "the person chose full size")
        XCTAssertFalse(slipped(optimizes: false), "a circle where optimizing is off")
    }

    func testNothingIsReplacedByLessThanTheWholeVideo() {
        func whole(_ new: Double, sound: Bool = true, hadSound: Bool = true) -> Bool {
            VideoShrink.isWhole(oldSeconds: 60, newSeconds: new, oldHasSound: hadSound, newHasSound: sound)
        }
        XCTAssertTrue(whole(60.03))
        XCTAssertFalse(whole(41), "cut off")
        XCTAssertFalse(whole(60, sound: false), "its sound is gone")
        XCTAssertTrue(whole(60, sound: false, hadSound: false))
        XCTAssertFalse(whole(0)); XCTAssertFalse(whole(.nan))
    }

    func testItWaitsForAMomentWhenNothingElseGoesOn() {
        let quiet = HeavyWorkPolicy.Conditions(onWiFi: true)
        XCTAssertTrue(VideoShrink.mayTidyNow(quiet, open: true, uploading: false, dataSaver: false))
        XCTAssertFalse(VideoShrink.mayTidyNow(quiet, open: false, uploading: false, dataSaver: false))
        XCTAssertFalse(VideoShrink.mayTidyNow(quiet, open: true, uploading: true, dataSaver: false))
        XCTAssertFalse(VideoShrink.mayTidyNow(quiet, open: true, uploading: false, dataSaver: true))
        XCTAssertFalse(VideoShrink.mayTidyNow(.init(), open: true, uploading: false, dataSaver: false), "mobile data")
        XCTAssertFalse(VideoShrink.mayTidyNow(.init(systemCall: true, onWiFi: true), open: true, uploading: false, dataSaver: false))
        XCTAssertFalse(VideoShrink.mayTidyNow(.init(lowPower: true, onWiFi: true), open: true, uploading: false, dataSaver: false))
        XCTAssertFalse(VideoShrink.mayTidyNow(.init(heat: .fair, onWiFi: true), open: true, uploading: false, dataSaver: false))
    }

    /// The weekly clean-up deleted the good copy two days after a smaller one had taken its place.
    func testTheReplacedCopyIsRememberedUntilThePersonCleansUp() throws {
        let name = "replaced-\(UUID().uuidString)", d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        ReplacedMedia.note(["vid_big": "vid_small"], d)
        ReplacedMedia.seedOnce(d) { ["vid_big", "vid_earlier"] }
        XCTAssertEqual(ReplacedMedia.all(d), ["vid_big": "vid_small", "vid_earlier": ""])
        ReplacedMedia.seedOnce(d) { ["vid_later"] }
        XCTAssertNil(ReplacedMedia.all(d)["vid_later"], "looked for once")
        ReplacedMedia.forget(d)
        XCTAssertTrue(ReplacedMedia.all(d).isEmpty)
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

    func testAFriendWhoWasAwayIsNotMadeToWaitBetweenPasses() {
        func on(_ ingested: Int = 200, backlog: Bool = true, open: Bool = true, hosting: Bool = false, hot: Bool = false, passes: Int = 0) -> Bool {
            MailboxIngest.goesOn(taken: ingested, backlog: backlog, open: open, hosting: hosting, hot: hot, passes: passes)
        }
        XCTAssertTrue(on())
        XCTAssertFalse(on(0), "nothing new came: no loop")
        XCTAssertFalse(on(backlog: false)); XCTAssertFalse(on(open: false)); XCTAssertFalse(on(hosting: true)); XCTAssertFalse(on(hot: true))
        XCTAssertFalse(on(passes: 50))
        XCTAssertEqual(MailboxIngest.fetchCap(open: true, hosting: false, hot: false), 2_000)
        for (o, h, t) in [(false, false, false), (true, true, false), (true, false, true)] {
            XCTAssertEqual(MailboxIngest.fetchCap(open: o, hosting: h, hot: t), 200)
        }
    }

    func testAFullLaneMakesRoomForOneThingOnScreen() {
        XCTAssertFalse(RestoreAdmission.admits(.video, running: 2))
        XCTAssertTrue(RestoreAdmission.admitsOnScreen(.video, running: 2, onScreen: 0))
        XCTAssertFalse(RestoreAdmission.admitsOnScreen(.video, running: 3, onScreen: 1))
        XCTAssertTrue(RestoreAdmission.admitsOnScreen(.video, running: 1, onScreen: 1))
    }
}

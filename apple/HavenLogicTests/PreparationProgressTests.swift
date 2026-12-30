import XCTest

/// "The compression progress for multiple videos glitched out until only one was left", and "the images didn't show
/// up in their squares until the videos finished" (Dec 29, 2026).
final class PreparationProgressTests: XCTestCase {
    func testSeveralVideosMakeOneBarThatNeverGoesBack() {
        var p = PreparationProgress()
        p.announce(4)
        XCTAssertTrue(p.busy); XCTAssertEqual(p.total, 4); XCTAssertEqual(p.position, 1)
        for _ in 0..<4 { p.begin() }   // they all arrive while the first is under way
        XCTAssertEqual(p.total, 4, "announced and arrived are the same four")
        var last = 0.0
        for v in 1...4 {
            XCTAssertEqual(p.position, v)
            for step in stride(from: 0.0, through: 1.0, by: 0.05) {
                p.report(step)
                XCTAssertGreaterThanOrEqual(p.fraction, last); last = p.fraction
                XCTAssertLessThanOrEqual(p.fraction, Double(v) / 4)
            }
            if v < 4 { p.end(); XCTAssertGreaterThanOrEqual(p.fraction, last); last = p.fraction }
        }
        XCTAssertGreaterThan(last, 0.95)
        p.end()
        XCTAssertFalse(p.busy); XCTAssertEqual(p, PreparationProgress(), "nothing of it is left for the next draft")
    }

    func testASecondPassGoesOnFromTheFirst() {
        var p = PreparationProgress()
        p.begin()
        p.report(1.0); let first = p.fraction
        p.report(0.0, pass: 2); XCTAssertGreaterThanOrEqual(p.fraction, first)
        p.report(1.0, pass: 2); XCTAssertGreaterThan(p.fraction, first); XCTAssertLessThan(p.fraction, 1)
    }

    func testOneThatWouldNotLoadOrIsTooLongDoesNotStallTheRest() {
        var p = PreparationProgress()
        p.announce(3)
        p.begin(); p.report(0.5)
        let half = p.fraction
        p.withdraw()                       // one would not load
        XCTAssertEqual(p.total, 2); XCTAssertGreaterThanOrEqual(p.fraction, half)
        p.begin(); p.end(wasCurrent: false)   // one was refused beside the one being worked on
        XCTAssertTrue(p.busy); XCTAssertEqual(p.total, 2)
        p.report(1); p.end()
        XCTAssertFalse(p.busy)
        p.end(); p.withdraw(); p.report(0.4)
        XCTAssertEqual(p, PreparationProgress(), "stray calls change nothing")
    }

    func testOneAtATimeInOrderAndTheDraftBeforeCleaningUp() async {
        let turn = PreparationTurn()
        actor Log { var a: [String] = []; func add(_ s: String) { a.append(s) } }
        let log = Log()
        await turn.take()
        let jobs = [("old", false), ("one", true), ("two", true)]
        var tasks: [Task<Void, Never>] = []
        for (name, first) in jobs {
            tasks.append(Task { await turn.take(first: first); await log.add(name + "+"); await Task.yield(); await log.add(name + "-"); await turn.give() })
            try? await Task.sleep(nanoseconds: 60_000_000)   // so they queue in this order
        }
        var now = await log.a
        XCTAssertEqual(now, [], "the one that has it keeps it")
        await turn.give()
        for t in tasks { await t.value }
        now = await log.a
        XCTAssertEqual(now, ["one+", "one-", "two+", "two-", "old+", "old-"])
        await turn.take()   // free again
    }

    // MARK: places in the draft

    func testPhotosAppearAtOnceInTheirPlacesWhileVideosAreStillCompressing() {
        var draft = ["img_before"]
        let t = PendingAttachment.reserve(4, in: &draft)   // video, photo, video, photo
        XCTAssertEqual(PendingAttachment.count(draft), 4)
        XCTAssertEqual(MediaVariants.displayRefs(draft).count, 5, "a square for each from the first moment")
        PendingAttachment.settle(t[3], with: ["img_2"], in: &draft)
        PendingAttachment.settle(t[1], with: ["img_1"], in: &draft)
        XCTAssertEqual(PendingAttachment.ready(draft), ["img_before", "img_1", "img_2"], "both videos are still going")
        XCTAssertEqual(MediaVariants.displayRefs(draft).map(PendingAttachment.isPending), [false, true, false, true, false])
        PendingAttachment.settle(t[2], with: MediaVariants.composeVideoMedia(poster: "img_s2", optimized: "vid_2", original: nil), in: &draft)
        PendingAttachment.settle(t[0], with: MediaVariants.composeVideoMedia(poster: "img_s1", optimized: "vid_1", original: nil), in: &draft)
        XCTAssertEqual(PendingAttachment.count(draft), 0)
        XCTAssertEqual(MediaVariants.displayRefs(draft), ["img_before", "vid_1", "img_1", "vid_2", "img_2"], "in the order picked")
    }

    func testOneThatFailedLeavesNoSquareAndOneFromAnOldDraftStaysOut() {
        var draft: [String] = []
        let t = PendingAttachment.reserve(2, in: &draft)
        PendingAttachment.settle(t[0], with: [], in: &draft)
        XCTAssertEqual(draft, [t[1]])
        draft = []   // the draft was given up
        PendingAttachment.settle(t[1], with: ["img_late"], in: &draft)
        XCTAssertEqual(draft, [])
        XCTAssertEqual(PendingAttachment.reserve(0, in: &draft), [])
    }

    // MARK: encoder plan

    func testSixtyFramesBecomeThirtyAndThirtyStays() {
        for f: Float in [59.94, 60, 120, 240, 50] { XCTAssertTrue(VideoEncoderTargets.capsFrameRate(f)) }
        for f: Float in [0, 15, 24, 25, 29.97, 30, 30.4, .nan] { XCTAssertFalse(VideoEncoderTargets.capsFrameRate(f)) }
    }

    func testALongClipIsTriedOnAFewShortStretches() {
        XCTAssertEqual(VideoEncoderTargets.sampleStarts(seconds: 10), [])
        for s in [16.0, 60, 185.3, 900] {
            let starts = VideoEncoderTargets.sampleStarts(seconds: s)
            XCTAssertEqual(starts.count, 3)
            XCTAssertLessThanOrEqual(starts.last! + VideoEncoderTargets.sampleLength, s)
            XCTAssertEqual(starts, starts.sorted())
        }
    }

    func testTheAimDropsByTheMissAndABusyClipGetsASmallerPicture() {
        let a = VideoEncoderTargets.Aim(bitrate: 2_400_000, maxDimension: 1920)
        let near = a.lowered(got: 3_000_000)
        XCTAssertEqual(near.bitrate, 1_728_000); XCTAssertEqual(near.maxDimension, 1920)
        let far = a.lowered(got: 9_900_000)
        XCTAssertEqual(far.maxDimension, 1280, "four times over: a smaller picture at once, not after two more encodes")
        XCTAssertGreaterThanOrEqual(far.bitrate, 300_000)
        XCTAssertEqual(near.lowered(got: 2_700_000).lowered(got: 2_700_000).maxDimension, 1280)
        XCTAssertEqual(a.lowered(got: 0), a)
        XCTAssertLessThan(VideoEncoderTargets.sampleCeiling, VideoEncoderTargets.overallCeiling)
    }
}

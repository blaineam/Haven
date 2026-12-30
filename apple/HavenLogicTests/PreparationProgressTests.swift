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
        for f: Float in [59.94, 60, 120, 240, 50] { XCTAssertTrue(VideoEncoderTargets.capsFrameRate(f, at: 30)) }
        for f: Float in [0, 15, 24, 25, 29.97, 30, 30.4, .nan] { XCTAssertFalse(VideoEncoderTargets.capsFrameRate(f, at: 30)) }
        for f: Float in [30, 50, 59.94, 60, 60.2] { XCTAssertFalse(VideoEncoderTargets.capsFrameRate(f, at: VideoEncoderTargets.maxFrameRate(.high))) }
        XCTAssertTrue(VideoEncoderTargets.capsFrameRate(120, at: VideoEncoderTargets.maxFrameRate(.high)))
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

    func testAShortClipMayUseMoreBitsAndALongOneStaysSmall() {
        typealias T = VideoEncoderTargets
        XCTAssertEqual(T.ceiling(seconds: 5), T.limits(.standard).short)
        XCTAssertEqual(T.ceiling(seconds: 900), T.limits(.standard).long)
        XCTAssertLessThan(Double(T.ceiling(seconds: 900, look: .high)) * 900 / 8, 400_000_000, "high quality: 15 minutes under 400 MB")
        XCTAssertLessThan(T.dataRateLimits(for: T.videoRoom(T.ceiling(seconds: 10, look: .high)))[0] * 8, 11_000_000)
        for s in 1...900 { XCTAssertGreaterThan(T.ceiling(seconds: Double(s), look: .high), T.ceiling(seconds: Double(s)), "always more than standard (\(s) s)") }
        XCTAssertGreaterThan(T.quality(.high), T.quality(.standard))
        XCTAssertLessThan(Double(T.ceiling(seconds: 900)) * 900 / 8, 300_000_000, "15 minutes stay under the owner's 300 MB")
        XCTAssertLessThan(Double(T.ceiling(seconds: 300)) * 300 / 8, 200_000_000, "and 5 minutes under 200 MB")
        var last = 0.0
        for s in 1...900 {
            let size = Double(T.ceiling(seconds: Double(s))) * Double(s) / 8
            XCTAssertGreaterThanOrEqual(size, last - 200, "a longer clip never gets less (\(s) s)"); last = size
        }
        for s in [0, -1, Double.nan, .infinity] { XCTAssertEqual(T.ceiling(seconds: s), T.limits(.standard).long) }
    }

    func testALeanClipIsNotBlownUp() {
        typealias T = VideoEncoderTargets
        XCTAssertEqual(T.ceiling(seconds: 10, sourceBytes: 100_000_000), T.limits(.standard).short, "a camera file")
        XCTAssertEqual(T.ceiling(seconds: 10, sourceBytes: 1_250_000), 1_250_000, "1 Mbps already")
        XCTAssertEqual(T.ceiling(seconds: 10, sourceBytes: 1000), 600_000)
        XCTAssertEqual(T.ceiling(seconds: 10, sourceBytes: 0), T.limits(.standard).short, "a size nobody could read says nothing")
    }

    func testABusyClipGetsWhatFitsAndASmallerPictureOnlyWhenFarOver() {
        typealias Aim = VideoEncoderTargets.Aim
        let c = 5_200_000, room = VideoEncoderTargets.videoRoom(c)
        XCTAssertLessThan(room + VideoEncoderTargets.audioBitrate, c)
        XCTAssertEqual(Aim.within(c, needs: 3_000_000, maxDimension: 1920), Aim(bitrate: nil, maxDimension: 1920), "a calm clip stays at our quality")
        XCTAssertEqual(Aim.within(c, needs: 5_500_000, maxDimension: 1920), Aim(bitrate: room, maxDimension: 1920))
        XCTAssertEqual(Aim.within(c, needs: 9_000_000, maxDimension: 1920), Aim(bitrate: room, maxDimension: 1600))
        XCTAssertEqual(Aim.within(c, needs: 40_000_000, maxDimension: 1920), Aim(bitrate: room, maxDimension: 1280))
        XCTAssertEqual(Aim.within(c, needs: 40_000_000, maxDimension: 640).maxDimension, 640, "never larger")
    }

    func testHighQualityKeepsSixtyFramesUnlessALongClipPaysForThem() {
        typealias T = VideoEncoderTargets
        let short = T.ceiling(seconds: 20, look: .high), long = T.ceiling(seconds: 900, look: .high)
        XCTAssertEqual(T.Aim.within(short, needs: 30_000_000, maxDimension: 1920, frameRate: 60).frameRate, 60, "a short clip always")
        XCTAssertEqual(T.Aim.within(short, needs: 13_000_000, maxDimension: 1920, frameRate: 60, look: .high).maxDimension, 1920, "a night walk stays sharp")
        XCTAssertEqual(T.Aim.within(short, needs: 40_000_000, maxDimension: 1920, frameRate: 60, look: .high).maxDimension, 1280)
        XCTAssertEqual(T.Aim.within(long, needs: 3_000_000, maxDimension: 1920, frameRate: 60), T.Aim(bitrate: nil, maxDimension: 1920, frameRate: 60))
        XCTAssertEqual(T.Aim.within(long, needs: 9_000_000, maxDimension: 1920, frameRate: 60).frameRate, 30)
        XCTAssertEqual(T.Aim.within(long, needs: 9_000_000, maxDimension: 1920, frameRate: 60).lowered(got: 5_000_000, ceiling: long).frameRate, 30)
    }

    func testAnEncodeThatCameOutTooLargeAlwaysLeadsToASmallerAim() {
        typealias Aim = VideoEncoderTargets.Aim
        let c = 8_000_000
        let atQuality = Aim(bitrate: nil, maxDimension: 1920)
        for got in [8_000_001, 9_000_000, 30_000_000] { XCTAssertNotNil(atQuality.lowered(got: got, ceiling: c).bitrate, "a rate now, not the same again") }
        let atRate = Aim(bitrate: 7_500_000, maxDimension: 1920), next = atRate.lowered(got: 10_000_000, ceiling: c)
        XCTAssertLessThan(next.bitrate!, 7_500_000); XCTAssertEqual(next.maxDimension, 1600)
        XCTAssertEqual(next.lowered(got: 9_000_000, ceiling: c).maxDimension, 1280)
        XCTAssertGreaterThanOrEqual(atRate.lowered(got: 900_000_000, ceiling: c).bitrate!, 300_000)
    }

    func testTheRateLimitLeavesRoomForABurst() {
        XCTAssertEqual(VideoEncoderTargets.dataRateLimits(for: 8_000_000), [1_500_000, 1])
    }
}

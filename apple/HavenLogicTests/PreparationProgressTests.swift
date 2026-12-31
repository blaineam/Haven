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

    func testHighQualityKeepsSixtyFramesUnlessThePicturePaysForThem() {
        typealias T = VideoEncoderTargets
        let short = T.ceiling(seconds: 20, look: .high), long = T.ceiling(seconds: 900, look: .high)
        XCTAssertEqual(T.Aim.within(short, needs: 8_500_000, maxDimension: 1920, frameRate: 60, look: .high).frameRate, 60)
        XCTAssertEqual(T.Aim.within(short, needs: 13_000_000, maxDimension: 1920, frameRate: 60, look: .high), T.Aim(bitrate: T.videoRoom(short), maxDimension: 1920, frameRate: 30), "a night walk stays sharp")
        XCTAssertEqual(T.Aim.within(long, needs: 3_000_000, maxDimension: 1920, frameRate: 60), T.Aim(bitrate: nil, maxDimension: 1920, frameRate: 60))
        XCTAssertEqual(T.Aim.within(long, needs: 9_000_000, maxDimension: 1920, frameRate: 60).frameRate, 30)
        XCTAssertEqual(T.Aim.within(long, needs: 9_000_000, maxDimension: 1920, frameRate: 60).lowered(got: 5_000_000, ceiling: long).frameRate, 30)
    }

    /// High quality looked softer than standard in short, very busy clips: twice the frames for a third more bits.
    func testHighQualityIsNeverTheSofterOne() {
        typealias T = VideoEncoderTargets
        for s in [5.0, 30, 120, 300, 900] {
            let plain = T.ceiling(seconds: s), fine = T.ceiling(seconds: s, look: .high)
            for needs in stride(from: 1_000_000, through: 40_000_000, by: 250_000) {
                // The same scene: a finer quality takes about 1.45 times as much, 60 frames 1.6 times.
                let a = T.Aim.within(plain, needs: needs, maxDimension: 1920), b = T.Aim.within(fine, needs: Int(Double(needs) * 1.45 * 1.6), maxDimension: 1920, frameRate: 60, look: .high)
                XCTAssertGreaterThanOrEqual(b.maxDimension, a.maxDimension, "\(s) s, \(needs)")
                guard let rate = b.bitrate else { continue }
                // What one frame gets, in terms of 30 frames a second.
                let frame = Double(rate) / (b.frameRate > 30 ? 1.6 : 1)
                XCTAssertGreaterThan(frame, Double(a.bitrate ?? needs) * 1.1, "\(s) s, \(needs)")
            }
        }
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

    // MARK: - The promise: nothing over the limit, however an encode goes wrong (Dec 30, 2026)

    private typealias T = VideoEncoderTargets
    /// Runs the ladder with an encoder of ours: nil, or the bits per second it gives.
    private func ladder(seconds: Double = 20, known: Bool = true, look: T.Look = .standard, sourceBytes: Int = 250_000_000,
                        first: T.Aim? = nil, stopped: Bool = false,
                        _ rate: @escaping (T.Aim, Bool, Int) -> Int?) async -> (got: VideoLadder.Go<Int>?, aims: [T.Aim], dropped: [Int]) {
        var aims: [T.Aim] = [], dropped: [Int] = []
        let got = await VideoLadder.run(first: first ?? .first(look, maxDimension: 1920), look: look, sourceBytes: sourceBytes,
                                        stopped: { stopped }, drop: { dropped.append($0) }) { aim, direct, pass -> VideoLadder.Go<Int>? in
            aims.append(aim)
            return rate(aim, direct, pass).map { .init(made: pass, bytes: Int(Double($0) * seconds / 8), seconds: known ? seconds : 0) }
        }
        return (got, aims, dropped)
    }

    func testWhateverTheEncoderDoesTheResultKeepsThePromiseOrThereIsNone() async {
        let kinds: [(String, (T.Aim, Bool, Int) -> Int?)] = [
            ("ignores everything", { _, _, _ in 45_000_000 }), ("nothing", { _, _, _ in nil }),
            ("ignores the quality", { a, _, _ in a.bitrate ?? 45_000_000 }),
            ("fails after the first", { _, _, p in p == 1 ? 45_000_000 : nil }),
            ("never smaller", { _, _, p in 30_000_000 + p * 1_000_000 }),
            ("twice the rate", { a, _, _ in (a.bitrate ?? 20_000_000) * 2 }),
            ("only without the graphics chip", { a, d, _ in d ? (a.bitrate ?? 4_000_000) : nil }),
            ("only small pictures", { a, _, _ in a.maxDimension > 1280 ? nil : a.bitrate }),
            ("goes with the picture", { a, _, _ in Int(12 * a.maxDimension * a.maxDimension / 2) }),
        ]
        for look in [T.Look.standard, .high] {
            for s in [0.4, 2.0, 12, 20, 185, 900] {
                for (name, rate) in kinds {
                    let r = await ladder(seconds: s, look: look, rate)
                    XCTAssertLessThanOrEqual(r.aims.count, T.maxPasses)
                    if let got = r.got { XCTAssertLessThanOrEqual(got.bytes, T.mostBytes(seconds: s, look: look), "\(name), \(s) s") }
                    XCTAssertFalse(r.got.map { r.dropped.contains($0.made) } ?? false, "the one that is used is kept")
                }
            }
        }
    }

    func testAnEncodeThatGivesNothingIsTriedAnotherWay() async {
        // The second go fails: the oversized first one used to be the result.
        var r = await ladder { a, _, p in p == 1 ? 45_000_000 : (p == 2 ? nil : a.bitrate) }
        XCTAssertEqual(r.got?.made, 3); XCTAssertEqual(r.dropped, [1])
        // Or came out no smaller.
        r = await ladder { a, _, p in p < 3 ? 45_000_000 + p : a.bitrate }
        XCTAssertEqual(r.got?.made, 3); XCTAssertEqual(Set(r.dropped), [1, 2])
        // Our quality fails altogether: a rate instead, without the graphics chip.
        var ways: [Bool] = []
        r = await ladder { a, d, _ in ways.append(d); return a.bitrate }
        XCTAssertEqual(r.got?.made, 2); XCTAssertEqual(ways, [false, true]); XCTAssertNotNil(r.aims[1].bitrate)
        // Nothing works: three goes, and no result.
        r = await ladder { _, _, _ in nil }
        XCTAssertNil(r.got); XCTAssertEqual(r.aims.count, 3)
        // Haven left the screen: no point in the others.
        r = await ladder(stopped: true) { _, _, _ in nil }
        XCTAssertEqual(r.aims.count, 1)
    }

    func testAnEncoderThatIgnoresOurQualityIsLimitedByRate() async {
        let r = await ladder { a, _, _ in a.bitrate ?? 45_000_000 }
        XCTAssertEqual(r.got?.made, 2)
        XCTAssertLessThan(try XCTUnwrap(r.got).bytes, 13_000_000, "20 seconds")
        XCTAssertTrue(T.implausible(45_000_000, look: .standard)); XCTAssertFalse(T.implausible(25_000_000, look: .standard), "grass in the wind")
        for look in [T.Look.standard, .high] {
            for s in [5.0, 60, 900] {
                let c = T.ceiling(seconds: s, look: look), a = T.Aim.steady(look, ceiling: c, maxDimension: 1920)
                XCTAssertLessThan(a.bitrate! + T.audioBitrate, c); XCTAssertEqual(a.frameRate, T.maxFrameRate(look))
            }
        }
    }

    func testAnEncoderThatKeepsMissingGetsSmallerPictures() async {
        let r = await ladder { a, _, _ in Int(12 * a.maxDimension * a.maxDimension / 2) }
        XCTAssertEqual(r.aims.map(\.maxDimension), r.aims.map(\.maxDimension).sorted(by: >)); XCTAssertEqual(r.aims.last?.maxDimension, 960)
        XCTAssertNotNil(r.got)
    }

    func testAClipOfUnknownLengthIsNeverLarge() async {
        let large = await ladder(seconds: 20, known: false) { _, _, _ in 45_000_000 }
        XCTAssertNil(large.got)
        let small = await ladder(seconds: 20, known: false) { a, _, _ in a.bitrate ?? 45_000_000 }
        XCTAssertLessThanOrEqual(try XCTUnwrap(small.got).bytes, 8_000_000)
        for s in [0, -1, Double.nan, .infinity] { XCTAssertEqual(T.mostBytes(seconds: s), 8_000_000) }
    }

    func testTheLimitForShortClips() {
        XCTAssertLessThan(T.mostBytes(seconds: 20), 15_000_000)
        XCTAssertLessThan(T.mostBytes(seconds: 10), 7_500_000)
        XCTAssertLessThan(T.mostBytes(seconds: 2), 1_800_000)
        for s in 1...900 {
            XCTAssertGreaterThan(Double(T.mostBytes(seconds: Double(s))) * 8 / Double(s), Double(T.ceiling(seconds: Double(s))))
            XCTAssertTrue(VideoShrink.fineAsItIs(bytes: T.mostBytes(seconds: Double(s), look: .high), seconds: Double(s)), "\(s) s: what we make never asks to be made smaller")
        }
    }

    func testTheRateLimitLeavesRoomForABurst() {
        XCTAssertEqual(VideoEncoderTargets.dataRateLimits(for: 8_000_000), [1_500_000, 1])
    }
}

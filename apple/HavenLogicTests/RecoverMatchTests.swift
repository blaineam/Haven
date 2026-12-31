import XCTest
@testable import HavenLogicTests

/// "Recover details": the right original, never a look-alike, and only a copy that is really better.
final class RecoverMatchTests: XCTestCase {
    private typealias Look = RecoverMatch.Look

    /// A scene with fixed shapes and one thing that moves. `noise` stands for what compression does to it.
    private func look(_ scene: Int, at t: Double, noise: Int = 0, gain: Double = 1, colour: Int = 90, still: Bool = false) -> Look {
        let n = Look.side
        var g = [UInt8](repeating: 0, count: n * n)
        let seed: Int = scene * 7919 + Int(t * 1000) + noise * 104_729 + 1
        var rng = UInt64(seed)
        for y in 0..<n { for x in 0..<n {
            let across: Double = sin(Double(x * (scene % 5 + 1)) * 0.17 + Double(scene))
            let down: Double = cos(Double(y) * (0.11 + Double(scene % 3) * 0.07))
            var v: Double = 70 + 55 * across * down
            let cx: Double = 24 + 16 * sin(t * 1.9 + Double(scene))
            let cy: Double = 24 + 12 * cos(t * 1.3)
            if !still, abs(Double(x) - cx) < 7, abs(Double(y) - cy) < 7 { v += 80 }
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            if noise > 0 { v += Double(Int(rng >> 33) % (2 * noise + 1) - noise) }
            g[y * n + x] = UInt8(max(0, min(255, v * gain)))
        } }
        return Look(grey: g, colour: [UInt8](repeating: UInt8(colour), count: Look.colourSide * Look.colourSide * 3))
    }
    private let times = RecoverMatch.moments(12)

    // MARK: the pictures

    func testTheOriginalIsRecognisedHoweverBlockyTheCopyIs() {
        let posted = times.map { look(3, at: $0, noise: 18, gain: 0.9) }, original = times.map { look(3, at: $0) }
        XCTAssertEqual(RecoverMatch.judge(posted: posted, found: original, video: true), .same)
    }

    func testAnotherVideoOfTheSameLengthIsNot() {
        let posted = times.map { look(3, at: $0, noise: 6) }
        for other in [1, 2, 4, 5, 8] {
            XCTAssertEqual(RecoverMatch.judge(posted: posted, found: times.map { look(other, at: $0) }, video: true), .different, "scene \(other)")
        }
    }

    /// Same tripod, same length, taken a moment later: everything but what moves is identical.
    func testASecondTakeOfTheSameViewIsNeverSwappedInWithoutAsking() {
        let posted = times.map { look(3, at: $0, noise: 6) }
        let take2 = times.map { look(3, at: $0 + 1.7) }
        XCTAssertNotEqual(RecoverMatch.judge(posted: posted, found: take2, video: true), .same)
    }

    func testAFilterPutOnInHavenIsNotTakenOffWithoutAsking() {
        let posted = times.map { look(3, at: $0, noise: 6, colour: 90) }
        XCTAssertEqual(RecoverMatch.judge(posted: posted, found: times.map { look(3, at: $0, colour: 140) }, video: true), .unsure)
        XCTAssertEqual(RecoverMatch.judge(posted: posted, found: times.map { look(3, at: $0, colour: 97) }, video: true), .same,
                       "HDR to SDR moves the colours a little")
    }

    func testBlackOrUnreadablePicturesProveNothing() {
        let black = Look(grey: [UInt8](repeating: 3, count: Look.side * Look.side))
        XCTAssertNotEqual(RecoverMatch.judge(posted: times.map { _ in black }, found: times.map { _ in black }, video: true), .same)
        XCTAssertEqual(RecoverMatch.judge(posted: times.map { _ in nil }, found: times.map { look(3, at: $0) }, video: true), .unsure)
        let two = times.enumerated().map { $0 < 2 ? look(3, at: $1) : nil }
        XCTAssertEqual(RecoverMatch.judge(posted: two, found: times.map { look(3, at: $0) }, video: true), .unsure, "two moments are too few")
    }

    func testOnePhotoOfABurstIsNotTakenForAnother() {
        XCTAssertEqual(RecoverMatch.judge(posted: [look(3, at: 1, noise: 5)], found: [look(3, at: 1)], video: false), .same)
        XCTAssertNotEqual(RecoverMatch.judge(posted: [look(3, at: 1, noise: 5)], found: [look(3, at: 1.4)], video: false), .same)
    }

    // MARK: a part of a longer video

    func testAFrameLyingOnItsSideIsTurned() {
        let up = look(4, at: 2)
        for q in 0..<4 { XCTAssertEqual(up.turned(q).turned(4 - q).grey, up.grey) }
        let n = Look.side
        XCTAssertEqual(up.turned(1).grey[n - 1], up.grey[0], "clockwise: the top left corner ends top right")
    }

    // MARK: narrowing down

    private func clip(_ seconds: Double, _ w: Int, _ h: Int, _ bitrate: Int = 0) -> RecoverMatch.Facts { .init(video: true, seconds: seconds, width: w, height: h, bitrate: bitrate) }

    func testLengthAndShape() {
        XCTAssertTrue(RecoverMatch.sameLength(12.0, 12.1))
        XCTAssertFalse(RecoverMatch.sameLength(12.0, 12.6))
        XCTAssertTrue(RecoverMatch.sameLength(600, 602), "a long one may differ by more")
        XCTAssertTrue(RecoverMatch.sameShape(clip(1, 1080, 1920), clip(1, 2160, 3840)))
        XCTAssertTrue(RecoverMatch.sameShape(clip(1, 1080, 1920), clip(1, 3840, 2160)), "the library may give it lying down")
        XCTAssertFalse(RecoverMatch.sameShape(clip(1, 1080, 1920), clip(1, 1080, 1440)))
        XCTAssertTrue(RecoverMatch.couldContain(30, 12))
        XCTAssertFalse(RecoverMatch.couldContain(12.1, 12))
    }

    func testTheCamerasFileComesBeforeACopyHavenSavedToPhotos() {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let posted = clip(12, 1080, 1920, 2_400_000)
        let all: [RecoverMatch.Candidate] = [
            .init(id: "saved by Haven", facts: clip(12, 1080, 1920), created: day),
            .init(id: "wrong shape", facts: clip(12, 1080, 1080), created: day),
            .init(id: "longer", facts: clip(50, 2160, 3840), created: day),
            .init(id: "camera, last year", facts: clip(12.05, 2160, 3840), created: day.addingTimeInterval(-300 * 86_400)),
            .init(id: "camera", facts: clip(12.05, 2160, 3840), created: day.addingTimeInterval(-600)),
            .init(id: "camera, later", facts: clip(12.05, 2160, 3840), created: day.addingTimeInterval(5 * 86_400)),
        ]
        XCTAssertEqual(RecoverMatch.order(all, for: posted, postedAt: day).map(\.id),
                       ["camera", "camera, last year", "camera, later", "saved by Haven", "longer"])
    }

    func testACopyAsSmallAsThePostedOneIsNoOriginal() {
        let posted = clip(12, 1080, 1920, 2_400_000)
        XCTAssertFalse(RecoverMatch.hasMore(clip(12, 1080, 1920, 2_500_000), than: posted))
        XCTAssertFalse(RecoverMatch.hasMore(clip(12, 720, 1280, 9_000_000), than: posted))
        XCTAssertTrue(RecoverMatch.hasMore(clip(12, 1080, 1920, 17_000_000), than: posted))
        XCTAssertTrue(RecoverMatch.hasMore(clip(12, 2160, 3840, 0), than: posted))
        XCTAssertTrue(RecoverMatch.better(clip(12, 1080, 1920, 17_000_000), than: clip(12, 720, 1280, 40_000_000)))
        XCTAssertTrue(RecoverMatch.isPlenty(clip(12, 2160, 3840, 50_000_000)))
        XCTAssertFalse(RecoverMatch.isPlenty(clip(12, 1080, 1920, 5_000_000)))
    }

    // MARK: is it better

    func testOnlyAClearlyBetterCopyGoesOut() throws {
        let w = 64, h = 64
        let original = (0..<w * h).map { (i: Int) -> UInt8 in let v = i * 37 + (i / w) * 91; return UInt8(v % 200 + 20) }
        func blurred(_ share: Double) -> [UInt8] { original.map { (p: UInt8) -> UInt8 in let v: Double = Double(p) * (1 - share); return UInt8(v + 119 * share) } }
        let same = try XCTUnwrap(RecoverMatch.detail(original: original, copy: original, width: w, height: h))
        let good = try XCTUnwrap(RecoverMatch.detail(original: original, copy: blurred(0.1), width: w, height: h))
        let bad = try XCTUnwrap(RecoverMatch.detail(original: original, copy: blurred(0.7), width: w, height: h))
        XCTAssertEqual(same, 1, accuracy: 0.0001)
        XCTAssertTrue(RecoverMatch.isFine(kept(good))); XCTAssertFalse(RecoverMatch.isFine(kept(bad)))
        XCTAssertNil(RecoverMatch.detail(original: original, copy: [], width: w, height: h))
        XCTAssertTrue(RecoverMatch.isWorthIt(old: kept(0.86), new: kept(0.97), oldBytes: 1, newBytes: 1))
        XCTAssertFalse(RecoverMatch.isWorthIt(old: kept(0.96), new: kept(0.965), oldBytes: 1, newBytes: 9), "larger, and nobody would see it")
        XCTAssertFalse(RecoverMatch.isWorthIt(old: kept(0.96), new: kept(0.90), oldBytes: 1, newBytes: 9), "worse")
        XCTAssertFalse(RecoverMatch.isWorthIt(old: nil, new: nil, oldBytes: 100, newBytes: 110))
    }

    private func kept(_ d: Double?) -> RecoverMatch.Kept? { d.map { .init(mean: $0, worst: $0) } }

    func testAVideoThatIsOnlyBlockyWhereItMovesFastIsWorthIt() throws {
        let old = try XCTUnwrap(RecoverMatch.Kept([0.99, 0.992, 0.991, 0.99, 0.993, 0.80, 0.82, 0.99, 0.99]))
        let new = try XCTUnwrap(RecoverMatch.Kept([0.99, 0.992, 0.991, 0.99, 0.993, 0.95, 0.96, 0.99, 0.99]))
        XCTAssertFalse(RecoverMatch.isFine(old))
        XCTAssertTrue(RecoverMatch.isWorthIt(old: old, new: new, oldBytes: 1, newBytes: 1))
        XCTAssertFalse(RecoverMatch.isWorthIt(old: new, new: old, oldBytes: 1, newBytes: 9))
        let calm = try XCTUnwrap(RecoverMatch.Kept([0.99, 0.991, 0.992, 0.99, 0.99])), blocky = try XCTUnwrap(RecoverMatch.Kept([0.985, 0.99, 0.95, 0.985, 0.985, 0.99]))
        XCTAssertTrue(RecoverMatch.isFine(calm))
        XCTAssertFalse(RecoverMatch.isFine(blocky))
        XCTAssertNil(RecoverMatch.Kept([]))
    }

    func testTheBusiestSecondsAreLookedAtToo() {
        var perSecond = [Int](repeating: 100, count: 60)
        perSecond[7] = 900; perSecond[8] = 890; perSecond[33] = 700; perSecond[50] = 600
        XCTAssertEqual(RecoverMatch.busiest(perSecond, count: 3), [7.5, 33.5, 50.5], "not the same place twice")
        XCTAssertEqual(RecoverMatch.busiest(perSecond, count: 2, taken: [7.2]), [33.5, 50.5])
        XCTAssertEqual(RecoverMatch.busiest([], count: 3), [])
        XCTAssertEqual(RecoverMatch.momentCount(10), 5); XCTAssertEqual(RecoverMatch.momentCount(900), 10)
    }

    func testNothingFarOverWhatANewPostMayWeighIsWithinTheLimit() {
        func video(_ s: Double) -> RecoverMatch.Facts { .init(video: true, seconds: s, width: 1080, height: 1920) }
        XCTAssertFalse(RecoverMatch.isWithinLimit(video(29), bytes: 122_200_000))
        XCTAssertFalse(RecoverMatch.isWithinLimit(video(24), bytes: 102_500_000))
        XCTAssertFalse(RecoverMatch.isWithinLimit(video(3), bytes: 11_100_000))
        for s in [2.0, 10, 29, 120, 300, 900] {
            let most = Int(Double(VideoEncoderTargets.ceiling(seconds: s)) * s / 8)
            XCTAssertTrue(RecoverMatch.isWithinLimit(video(s), bytes: most), "all that a new post may weigh, \(s) s")
            XCTAssertFalse(RecoverMatch.isWithinLimit(video(s), bytes: most * 3 / 2), "\(s) s")
        }
        XCTAssertFalse(RecoverMatch.isWithinLimit(video(0), bytes: 5), "a length that can't be read proves nothing")
        XCTAssertTrue(RecoverMatch.isWithinLimit(.init(video: false, width: 2048, height: 1536), bytes: 900_000))
    }

    func testAPictureThatMovesIsTheOriginalOfAStillAndNeverTheOtherWayRound() {
        let still = RecoverMatch.Facts(video: false, width: 480, height: 270, bitrate: 900_000), large = RecoverMatch.Facts(video: false, width: 4000, height: 2250, bitrate: 90_000_000)
        var gif = still; gif.moves = true
        XCTAssertTrue(RecoverMatch.hasMore(gif, than: still), "same size, but it moves")
        XCTAssertFalse(RecoverMatch.hasMore(large, than: gif), "however sharp, it stands still")
        XCTAssertTrue(RecoverMatch.isPlenty(gif))
        XCTAssertTrue(RecoverMatch.mayLackDetail(still, codec: ""))
        XCTAssertFalse(RecoverMatch.mayLackDetail(gif, codec: ""), "it moves already")
    }

    func testOnlyWhatEarlierVersionsMadeIsGoneThrough() {
        XCTAssertTrue(RecoverMatch.mayLackDetail(clip(12, 1080, 1920, 2_600_000), codec: "avc1"))
        XCTAssertFalse(RecoverMatch.mayLackDetail(clip(12, 1080, 1920, 7_000_000), codec: "avc1"), "made since at a higher rate")
        XCTAssertFalse(RecoverMatch.mayLackDetail(clip(12, 1080, 1920, 2_600_000), codec: "hvc1"), "not made by Haven")
        XCTAssertFalse(RecoverMatch.mayLackDetail(.init(video: false, width: 1600, height: 1200), codec: "jpeg"))
        XCTAssertTrue(RecoverMatch.mayLackDetail(.init(video: false, width: 1024, height: 768), codec: "jpeg"))
    }
}

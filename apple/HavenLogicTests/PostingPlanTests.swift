import XCTest

/// Posting ends for the person at the tap on Post (Dec 30, 2026): what goes on without them, and when it stops.
final class PostingPlanTests: XCTestCase {
    private let a = PendingAttachment.prefix + UUID().uuidString, b = PendingAttachment.prefix + UUID().uuidString
    private func post(_ media: [String], body: String = "hi") -> OutgoingPost {
        OutgoingPost(id: "1", body: body, media: media, targets: [.init(circleId: "c", createdAt: 5)])
    }

    // MARK: a post whose files are not ready

    func testItemsLandInTheOrderPickedWhateverOrderTheyGetReadyIn() {
        var p = post([a, "img_x", b])
        XCTAssertFalse(p.ready); XCTAssertEqual(p.waiting, 2)
        p.land(b, ["img_still", "vid_2"])
        p.land(a, ["vid_1"])
        XCTAssertEqual(p.media, ["vid_1", "img_x", "img_still", "vid_2"])
        XCTAssertTrue(p.ready)
    }
    func testSomethingThatCouldNotBeAddedIsAskedAboutNotLeftOutSilently() {
        var p = post([a, "img_x"])
        p.land(a, [])
        XCTAssertEqual(p.media, ["img_x"])
        XCTAssertEqual(p.hold, .missing)
        XCTAssertFalse(p.ready)
        p.land("pending:of-another-post", [])
        XCTAssertEqual(p.media, ["img_x"])
    }
    func testNothingLeftToPost() {
        var p = post([a], body: "  ")
        p.land(a, [])
        XCTAssertTrue(p.isEmpty)
        p.track = .init(title: "song")
        XCTAssertFalse(p.isEmpty)
    }
    func testItSurvivesARelaunchWithTheTimeThatMakesItsId() throws {
        var p = post([a]); p.flagged = ["img_x"]; p.retentionSecs = 60; p.targets[0].done = true
        let back = try JSONDecoder().decode(OutgoingPost.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back, p)
        XCTAssertEqual(back.targets[0].createdAt, 5)
    }

    // MARK: what may run

    func testWhatMayRunWhere() {
        func r(_ open: Bool, _ continued: Bool = false, graphics: Bool = false, extra: Bool = false, refused: Bool = false) -> PostingRights {
            .init(open: open, continued: continued, graphics: graphics, extraTime: extra, refused: refused)
        }
        XCTAssertEqual(r(true).encoding, .composed)
        XCTAssertEqual(r(true, refused: true).encoding, .composed, "on screen nothing was refused")
        XCTAssertEqual(r(false, true).encoding, .direct, "an iPhone keeps the graphics chip from us off screen")
        XCTAssertEqual(r(false, true, graphics: true).encoding, .composed)
        XCTAssertEqual(r(false, extra: true).encoding, .direct, "before iOS 26: the half minute")
        XCTAssertNil(r(false).encoding); XCTAssertFalse(r(false).mayWork)
        XCTAssertNil(r(false, true, refused: true).encoding)
        XCTAssertTrue(r(false, true, refused: true).mayWork, "sending goes on although compressing may not")
    }

    // MARK: the bar

    func testTheBarOnlyGoesUpKeepsMovingAndNeverClaimsToBeDone() {
        var m = PostingMeter(), last = -1.0
        for i in 0...60 {
            m.update(preparing: Double(i) / 60, hadVideos: true, sent: 0, next: 0, seconds: 1)
            XCTAssertGreaterThanOrEqual(m.shown, last); last = m.shown
        }
        XCTAssertEqual(m.shown, 0.5, accuracy: 0.02, "compressing is the first half")
        // One part of four takes minutes: iOS ends a job whose bar stands still.
        for _ in 0..<120 {
            m.update(preparing: nil, hadVideos: true, sent: 0.25, next: 0.5, seconds: 1)
            XCTAssertGreaterThan(m.shown, last); last = m.shown
        }
        XCTAssertLessThanOrEqual(m.shown, 0.75, "never past the part it waits for")
        m.update(preparing: nil, hadVideos: true, sent: 1, next: 1, seconds: 1)
        XCTAssertLessThan(m.completed, PostingMeter.units)
        // A second post joins in: the bar does not go back.
        let before = m.shown
        m.update(preparing: 0, hadVideos: true, sent: 0, next: 0, seconds: 1)
        XCTAssertEqual(m.shown, before, accuracy: 0.001)
    }
    /// iOS ended the job of Dec 30, 2026 because its count stood still while the parts of a video were put together.
    func testTheCountMovesEverySecondEvenWhenNothingCanBeMeasured() {
        var m = PostingMeter()
        for f in [0.0, 0.88, 0.94] {
            m.update(preparing: f, hadVideos: true, sent: 0, next: 0, seconds: 1)
            for _ in 0..<300 {
                let last = m.completed
                m.update(preparing: f, hadVideos: true, sent: 0, next: 0, seconds: 1)
                XCTAssertGreaterThan(m.completed, last)
            }
            XCTAssertLessThan(m.shown, f / 2 + 0.01, "without claiming anything")
        }
    }
    /// Dec 30, 2026, build 748 on a real iPhone: the ring was full while the video was still at half, and stood still all
    /// through the upload, until iOS called it failed.
    func testTheRingIsHalfFullWhenTheUploadBeginsAndGoesOnFromThere() {
        var m = PostingMeter()
        func ring(_ preparing: Double?, _ s: (sent: Double, next: Double)) { m.update(preparing: preparing, hadVideos: true, sent: s.sent, next: s.next, seconds: 1) }
        // Five minutes of compressing. Nothing is in line for the upload yet.
        for i in 0..<300 { ring(Double(i) / 300, PostingMeter.sending(left: 0, total: 0)) }
        XCTAssertEqual(m.shown, 0.5, accuracy: 0.01, "that is the first half")
        for _ in 0..<5 { ring(nil, PostingMeter.sending(left: 0, total: 0)) }
        XCTAssertEqual(m.shown, 0.5, accuracy: 0.01, "between the two nothing is claimed")
        // First its still, then the video: 60 MB in 8 parts over a bad connection, two minutes for each part.
        let still: Int64 = 400_000, video: Int64 = 60_000_000, all = still + video
        ring(nil, PostingMeter.sending(left: all, total: all, file: still, pulse: 0.95))
        XCTAssertLessThan(m.shown, 0.52, "the still is no half of it")
        var last = m.completed
        for part in 0..<8 {
            for second in 0..<120 {
                ring(nil, PostingMeter.sending(left: video, total: all, file: video, done: Double(part) / 8, part: 1 / 8, pulse: Double(second) / 120))
                XCTAssertGreaterThan(m.completed, last)
                last = m.completed
            }
            XCTAssertEqual(m.shown, 0.5 + 0.5 * Double(part + 1) / 8, accuracy: 0.03, "part \(part)")
        }
        XCTAssertLessThan(m.shown, 1)
    }
    /// The connection is gone for a quarter of an hour, wherever that falls: it goes on moving, and claims nothing.
    func testTheRingNeverStandsStillWhileThereIsNoConnection() {
        for done in [0, 3, 7, 8] {
            var m = PostingMeter()
            let s = PostingMeter.sending(left: 80, total: 80, file: 80, done: Double(done) / 8, part: 1 / 8)
            m.update(preparing: nil, hadVideos: true, sent: s.sent, next: s.next, seconds: 1)
            for i in 0..<900 {
                let last = m.completed
                m.update(preparing: nil, hadVideos: true, sent: s.sent, next: s.next, seconds: 1)
                XCTAssertGreaterThan(m.completed, last, "\(done) of 8, second \(i)")
            }
            XCTAssertLessThan(m.shown, min(0.999, 0.5 + Double(done + 1) / 16 + 0.01))
        }
    }
    func testWhatIsSentIsCountedInBytes() {
        func s(_ left: Int64, _ total: Int64, _ file: Int64, _ part: Double = 1, _ done: Double = 0, _ pulse: Double = 0) -> (sent: Double, next: Double) {
            PostingMeter.sending(left: left, total: total, file: file, done: done, part: part, pulse: pulse)
        }
        XCTAssertEqual(s(0, 0, 0).next, 0, "nothing in line is not the same as all of it through")
        XCTAssertEqual(s(100, 100, 100, 0.25, 0.25, 0.5).sent, 0.375); XCTAssertEqual(s(100, 100, 100, 0.25, 0.25, 0.5).next, 0.5)
        XCTAssertEqual(s(60, 100, 40).sent, 0.4); XCTAssertEqual(s(60, 100, 40).next, 0.8)
        XCTAssertEqual(s(0, 100, 0).sent, 1)
        XCTAssertEqual(s(100, 100, 900, 4, 9, .infinity).sent, 1); XCTAssertEqual(s(100, 100, -5, .nan, -3, -1).sent, 0)

        var b = UploadBytes(), asked = 0
        func size(_ k: String) -> Int64 { asked += 1; return k == "video" ? 900 : 100 }
        b.update(waiting: ["still", "video"], size: size)
        XCTAssertEqual(b.left, 1_000); XCTAssertEqual(b.total, 1_000)
        b.update(waiting: ["video"], size: size)
        XCTAssertEqual(b.left, 900); XCTAssertEqual(b.total, 1_000)
        b.update(waiting: ["video", "photo"], size: size)
        XCTAssertEqual(b.left, 1_000); XCTAssertEqual(b.total, 1_100, "something more was posted")
        XCTAssertEqual(asked, 3)
        b.update(waiting: [], size: size)
        XCTAssertEqual(b.total, 0)
    }
    func testWhenItSaysThatItWaitsForAConnection() {
        func waits(_ still: Double, retrying: Bool = false, preparing: Bool = false) -> Bool { PostingEnd.waitsForConnection(preparing: preparing, still: still, retrying: retrying) }
        XCTAssertFalse(waits(3, retrying: true), "bytes are moving again"); XCTAssertTrue(waits(5, retrying: true))
        XCTAssertFalse(waits(19)); XCTAssertTrue(waits(20), "a request that hangs says nothing by itself")
        XCTAssertFalse(waits(300, retrying: true, preparing: true), "compressing needs none")
    }
    func testWithoutVideosTheWholeBarIsSending() {
        var m = PostingMeter()
        m.update(preparing: nil, hadVideos: false, sent: 0.5, next: 0.5, seconds: 1)
        XCTAssertEqual(m.shown, 0.5, accuracy: 0.001)
        m.update(preparing: .nan, hadVideos: false, sent: .infinity, next: 0, seconds: -3)
        XCTAssertEqual(m.shown, 0.5, accuracy: 0.001)
    }

    // MARK: when it is over

    func testWhenItStops() {
        func end(_ l: PostingEnd.Left, open: Bool = false) -> PostingEnd { .now(l, open: open) }
        XCTAssertEqual(end(.init()), .done)
        XCTAssertEqual(end(.init(held: 1)), .needsAuthor)
        XCTAssertEqual(end(.init(preparing: 1, silentFor: 500)), .goOn, "compressing needs no relay")
        XCTAssertEqual(end(.init(files: 2, silentFor: 30)), .goOn, "a dropped connection comes back")
        XCTAssertEqual(end(.init(files: 2, silentFor: 600)), .goOn, "a bad connection is no failure")
        XCTAssertEqual(end(.init(files: 2, silentFor: 900)), .nobodyThere, "no relay: it goes out when there is one")
        XCTAssertEqual(end(.init(files: 2, silentFor: 900), open: true), .goOn)
        XCTAssertEqual(PostingEnd.now(.init(files: 2, silentFor: 90), open: false, patience: PostingEnd.patienceInWindow), .nobodyThere)
        XCTAssertEqual(end(.init(events: 1)), .goOn)
        XCTAssertEqual(end(.init(preparing: 1, stuck: true)), .needsAuthor, "it says that it waits for Haven to be opened")
        XCTAssertEqual(end(.init(preparing: 1, files: 1, stuck: true)), .goOn, "another post is still uploading")
    }

    // MARK: pieces of a long video

    private let aim = VideoEncoderTargets.Aim(bitrate: nil, maxDimension: 1920)

    func testPiecesCoverTheVideoWithoutGapOrOverlap() {
        for s in [0.4, 9.9, 10, 12.9, 13, 60, 61.5, 899.97] {
            let c = VideoPieces.cut(s)
            XCTAssertEqual(c.first?.start, 0)
            XCTAssertEqual(c.map(\.length).reduce(0, +), s, accuracy: 0.0001)
            for (x, y) in zip(c, c.dropFirst()) { XCTAssertEqual(x.start + x.length, y.start, accuracy: 0.0001) }
            XCTAssertTrue(c.allSatisfy { $0.length > 0 && $0.length < 13.001 })
        }
        XCTAssertTrue(VideoPieces.cut(0).isEmpty); XCTAssertTrue(VideoPieces.cut(.nan).isEmpty)
    }
    func testItGoesOnWithTheFirstPieceThatIsMissing() {
        var p = VideoPieces(sourceBytes: 9, seconds: 40, aim: aim)
        XCTAssertEqual(p.next, 0)
        p.finished = [0, 1, 3]
        XCTAssertEqual(p.next, 2)
        XCTAssertEqual(p.progress(0.5), 0.875, accuracy: 0.001)
        p.finished = [0, 1, 2, 3]
        XCTAssertNil(p.next); XCTAssertEqual(p.progress(0), 1)
    }
    func testPiecesOfAnotherFileAreNotUsed() {
        var p = VideoPieces(sourceBytes: 9, seconds: 40, aim: aim)
        XCTAssertTrue(p.fits(sourceBytes: 9, seconds: 40))
        XCTAssertFalse(p.fits(sourceBytes: 10, seconds: 40)); XCTAssertFalse(p.fits(sourceBytes: 9, seconds: 41))
        XCTAssertFalse(p.fits(sourceBytes: 9, seconds: 40, high: true), "nor those of the other quality")
        p.finished = [7]
        XCTAssertFalse(p.fits(sourceBytes: 9, seconds: 40))
    }
}

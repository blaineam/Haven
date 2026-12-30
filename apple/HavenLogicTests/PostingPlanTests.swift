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
        XCTAssertEqual(end(.init(files: 2, silentFor: 90)), .nobodyThere, "no relay: it goes out when there is one")
        XCTAssertEqual(end(.init(files: 2, silentFor: 90), open: true), .goOn)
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

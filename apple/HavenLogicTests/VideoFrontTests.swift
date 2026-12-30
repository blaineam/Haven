import XCTest
@testable import HavenLogicTests

final class VideoFrontTests: XCTestCase {
    private func manifest(_ json: String) -> Data { Data(json.utf8) }

    func testOnlyAManifestThatAddsUpIsUsed() {
        XCTAssertEqual(VideoFront.sizes(manifest: manifest(#"{"v":1,"chunks":3,"total":21,"sizes":[8,8,5]}"#)), [8, 8, 5])
        for bad in [#"{"v":1,"chunks":3,"total":21}"#, #"{"chunks":2,"sizes":[8,8,5]}"#, #"{"chunks":2,"sizes":[8,0]}"#,
                    #"{"chunks":2,"sizes":[8,-8]}"#, #"{"chunks":1,"sizes":[9000000000000000000]}"#, #"{"chunks":0,"sizes":[]}"#, "no"] {
            XCTAssertNil(VideoFront.sizes(manifest: manifest(bad)), bad)
        }
    }

    /// Windows are written as they arrive, so a download that stopped leaves part of one behind.
    func testAStoppedDownloadGoesOnAfterItsLastWholeWindow() {
        func resume(_ whole: Int, _ bytes: Int) -> [Int] { let r = VideoFront.resume(sizes: [8, 8, 5], whole: whole, fileBytes: bytes); return [r.windows, r.bytes] }
        XCTAssertEqual(resume(0, 0), [0, 0])
        XCTAssertEqual(resume(0, 6), [0, 0], "part of the first")
        XCTAssertEqual(resume(1, 8), [1, 8])
        XCTAssertEqual(resume(1, 15), [1, 8], "part of the second is dropped")
        XCTAssertEqual(resume(3, 21), [3, 21])
        XCTAssertEqual(resume(2, 15), [0, 0], "less than it says: start over")
    }

    private func box(_ name: String, _ size: Int, bytes: Int? = nil) -> Data {
        var d = Data([UInt8(size >> 24 & 255), UInt8(size >> 16 & 255), UInt8(size >> 8 & 255), UInt8(size & 255)]) + Data(name.utf8)
        d.append(Data(count: max(0, (bytes ?? size) - 8)))
        return d
    }

    func testAVideoStartsEarlyOnlyWhenItsIndexComesFirst() {
        let type = box("ftyp", 32)
        XCTAssertTrue(VideoFront.startsWithIndex(type + box("moov", 900_000, bytes: 4_000)), "the index may go on past what is here")
        XCTAssertTrue(VideoFront.startsWithIndex(type + box("free", 100) + box("moov", 5_000)))
        XCTAssertFalse(VideoFront.startsWithIndex(type + box("mdat", 900_000, bytes: 4_000) + box("moov", 500)))
        XCTAssertFalse(VideoFront.startsWithIndex(type + box("wide", 8) + box("mdat", 1, bytes: 40)))
        XCTAssertFalse(VideoFront.startsWithIndex(type + box("free", 3) + box("moov", 500)), "a size that makes no sense")
        XCTAssertFalse(VideoFront.startsWithIndex(type))
        XCTAssertFalse(VideoFront.startsWithIndex(Data()))
        XCTAssertFalse(VideoFront.startsWithIndex(Data((0..<5_000).map { UInt8($0 * 7 & 255) })), "not a video at all")
        XCTAssertTrue(VideoFront.startsWithIndex((Data([1, 2]) + type + box("moov", 500)).dropFirst(2)), "a slice")
    }

    func testThePlayerIsGivenOnlyWhatIsHere() {
        XCTAssertNil(VideoFront.ready(from: 100, length: 50, have: 100))
        XCTAssertNil(VideoFront.ready(from: 200, length: 50, have: 100), "past what is here, such as the end")
        XCTAssertEqual(VideoFront.ready(from: 100, length: 50, have: 120), 100..<120)
        XCTAssertEqual(VideoFront.ready(from: 100, length: 50, have: 999), 100..<150)
        XCTAssertEqual(VideoFront.ready(from: 0, length: 5_000, have: 5_000, most: 1_000), 0..<1_000)
        XCTAssertNil(VideoFront.ready(from: 0, length: 0, have: 10))
    }

    // MARK: The post's entry

    private let vid = "vid_" + String(repeating: "a", count: 64), still = "img_" + String(repeating: "b", count: 64)

    func testTheEntryAboutPiecesIsNeverShownFetchedOrTakenForAPoster() {
        let entry = "poster:\(vid),9000000,524288,AAAA:\(still)"
        let media = [still, "poster:\(vid):\(still)", vid, entry]
        XCTAssertEqual(MediaVariants.displayRefs(media), [vid])
        XCTAssertEqual(MediaVariants.displayRefs([still, vid, entry]), [still, vid], "alone it hides nothing")
        XCTAssertNil(MediaVariants.parsePoster(entry))
        XCTAssertEqual(MediaVariants.poster(for: vid, in: [entry] + media), still)
        XCTAssertEqual(MediaVariants.pieces(for: vid, in: media), entry)
        XCTAssertNil(MediaVariants.pieces(for: still, in: media))
        XCTAssertNil(MediaVariants.piecesVideo("poster:\(vid):\(still)"))
        XCTAssertNil(MediaVariants.piecesVideo("geo:1.0,2.0,Home"))
        XCTAssertFalse(MediaVariants.uploadOrder(media).contains(entry))
        XCTAssertEqual(MediaVariants.companionRefs(vid, in: media), Set(media), "it goes when the video is taken out")
    }

    func testAnotherFileDoesNotKeepTheOldOnesPieces() {
        let entry = "poster:\(vid),9000000,524288,AAAA:\(still)", new = "vid_" + String(repeating: "c", count: 64)
        let media = [still, "poster:\(vid):\(still)", vid, entry]
        XCTAssertFalse(MediaVariants.rewriteMedia(media, swap: [vid: new], posters: [:]).contains(entry))
        XCTAssertEqual(MediaVariants.rewriteMedia(media, swap: [:], posters: [:]), media)
    }
}

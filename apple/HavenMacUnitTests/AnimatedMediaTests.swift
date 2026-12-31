import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import HavenUITestHost

/// Real animated pictures (`core/haven-anim/tests/fixtures`) through every door that used to make a photo of them.
@MainActor
final class AnimatedMediaTests: XCTestCase {
    private var refs: [String] = [], scratch: [URL] = []
    override func tearDown() async throws {
        for r in refs { MediaStore.shared.delete(r) }
        for u in scratch { try? FileManager.default.removeItem(at: u) }
        refs = []; scratch = []
    }

    private func fixture(_ name: String) throws -> URL {
        let parts = name.split(separator: ".").map(String.init)
        return try XCTUnwrap(Bundle(for: Self.self).url(forResource: parts[0], withExtension: parts[1]), name)
    }
    private func file(_ data: Data, _ ext: String) throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("anim-\(UUID().uuidString).\(ext)")
        try data.write(to: u); scratch.append(u)
        return u
    }

    /// How long each frame stays, as the system reads it.
    private func delays(_ data: Data) -> [Double] {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
        let kinds: [(CFString, CFString)] = [(kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime),
                                             (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime),
                                             (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime)]
        return (0..<CGImageSourceGetCount(src)).map { i in
            let p = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any] ?? [:]
            return kinds.compactMap { (p[$0.0] as? [CFString: Any])?[$0.1] as? Double }.first ?? 0
        }
    }

    func testAPickedGifGetsSmallerAndGoesOnMoving() throws {
        let url = try fixture("photo.gif"), source = try Data(contentsOf: url)
        let made = try XCTUnwrap(MediaStore.prepareImage(fileURL: url, optimize: true))
        XCTAssertLessThan(Double(made.jpeg.count), Double(source.count) * 0.9)
        XCTAssertEqual(delays(made.jpeg), delays(source), "all its frames, each as long as before")
        XCTAssertGreaterThan(delays(source).count, 10)
        XCTAssertEqual(made.ref, MediaStore.contentRef(.image, made.jpeg))
        let ref = MediaStore.shared.adopt(made); refs.append(ref)
        XCTAssertEqual(MediaStore.shared.rawBytes(ref), made.jpeg)
        XCTAssertNotNil(MediaStore.shared.item(ref)?.image)
        // Made again it stays what it is.
        XCTAssertEqual(MediaStore.prepareImage(data: made.jpeg, optimize: true)?.ref, ref)
    }

    func testEveryKindGoesOnMovingWithOptimizingOnAndOff() throws {
        for name in ["sticker.gif", "photo.webp", "soft.png", "photo.gif"] {
            let source = try Data(contentsOf: fixture(name))
            for (optimize, fine) in [(true, false), (true, true), (false, false)] {
                let made = try XCTUnwrap(MediaStore.prepareImage(data: source, optimize: optimize, highQuality: fine), name)
                XCTAssertTrue(AnimatedMedia.moves(made.jpeg), "\(name) \(optimize) \(fine)")
                XCTAssertEqual(delays(made.jpeg).reduce(0, +), delays(source).reduce(0, +), accuracy: 0.03, "\(name): one loop takes as long")
                XCTAssertLessThanOrEqual(made.jpeg.count, EmojiLimits.attachmentBytes)
            }
        }
    }

    /// Only Apple's devices play these: it becomes one that all of them play.
    func testAHeicSequenceBecomesAGif() throws {
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(fixture("photo.gif") as CFURL, nil)), out = NSMutableData()
        let count = CGImageSourceGetCount(gif)
        guard let dest = CGImageDestinationCreateWithData(out, "public.heics" as CFString, count, nil) else { throw XCTSkip("this Mac writes no HEIC sequences") }
        for i in 0..<count {
            CGImageDestinationAddImage(dest, try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, i, nil)),
                                       [kCGImagePropertyHEICSDictionary: [kCGImagePropertyHEICSDelayTime: 0.2]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { throw XCTSkip("this Mac writes no HEIC sequences") }
        let made = try XCTUnwrap(MediaStore.prepareImage(data: out as Data, optimize: true))
        XCTAssertEqual(AnimatedImageSniffer.kind(of: made.jpeg), .gif)
        XCTAssertEqual(delays(made.jpeg).count, count)
    }

    func testAStillIsStillAPhoto() throws {
        let png = CustomEmojiTests.bigPNG(side: 300)
        XCTAssertEqual(AnimatedMedia.ready(png, smaller: true), .still)
        let made = try XCTUnwrap(MediaStore.prepareImage(data: png, optimize: true))
        XCTAssertEqual(made.jpeg.prefix(2), Data([0xFF, 0xD8]))
        XCTAssertNotNil(made.thumb ?? made.preview)
    }

    func testDroppedSharedAndImportedFilesGoOnMoving() async throws {
        _ = await Harness.feed()
        // As a file from the Mac's file browser.
        let copy = try file(Data(contentsOf: fixture("photo.gif")), "gif")
        let imported = await MediaImport.importURLs([copy])
        refs += imported
        let first = try XCTUnwrap(imported.first)
        let moves = await AnimatedRefIndex.shared.isAnimated(first)
        XCTAssertTrue(moves)
        // Through an item provider, which has a still made from it on offer too.
        let provider = NSItemProvider(), gif = try Data(contentsOf: copy)
        provider.registerDataRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { $0(Data([0xFF, 0xD8]), nil); return nil }
        provider.registerDataRepresentation(forTypeIdentifier: UTType.gif.identifier, visibility: .all) { $0(gif, nil); return nil }
        let got = await AnimatedMedia.data(from: provider)
        XCTAssertEqual(got, gif)
        let attached = await AnimatedMedia.attach(gif)
        XCTAssertEqual(attached, first, "the same picture, the same ref")
        // My GIFs, the keyboard and the pasteboard.
        guard case .success(let pasted) = await AnimatedAttachment.ingest(gif) else { return XCTFail() }
        XCTAssertEqual(pasted.ref, first)
        XCTAssertLessThan(pasted.bytes, gif.count)
        guard case .success(let klipy) = await AnimatedAttachment.ingest(gif, untouched: true) else { return XCTFail() }
        refs.append(klipy.ref)
        XCTAssertEqual(klipy.bytes, gif.count, "one from Klipy is not changed")
    }

    /// The pass that made stills of GIFs that were shared already.
    func testReoptimizingMakesASharedGifSmallerAndNotAStill() async throws {
        let store = await Harness.feed()
        store.setActiveCircle("default")
        let source = try Data(contentsOf: fixture("photo.gif"))
        let added = await MediaStore.shared.addAnimatedImage(data: source)
        let ref = try XCTUnwrap(added); refs.append(ref)
        let posted = await store.postNow("a moving puppy", media: [ref])
        let id = try XCTUnwrap(posted)
        await Harness.until(store, "the post is in my feed") { store.feedItems.contains { $0.id == id } }
        await MediaReoptimizer.shared.scan()
        XCTAssertTrue(MediaReoptimizer.shared.candidates.contains { $0.ref == ref })
        await MediaReoptimizer.shared.run()
        await Harness.until(store, timeout: 60, "the post shows the smaller one") { store.feedItems.first { $0.id == id }?.media.contains(ref) == false }
        let new = try XCTUnwrap(MediaVariants.displayRefs(try XCTUnwrap(store.feedItems.first { $0.id == id }).media).first)
        refs.append(new)
        let bytes = try XCTUnwrap(MediaStore.shared.rawBytes(new))
        XCTAssertLessThan(bytes.count, source.count)
        XCTAssertEqual(delays(bytes), delays(source))
        await MediaReoptimizer.shared.scan()
        XCTAssertFalse(MediaReoptimizer.shared.candidates.contains { $0.ref == new }, "nothing is left to win")
    }

    func testAGifIsSavedToPhotosAsAGif() throws {
        XCTAssertTrue(AnimatedMedia.isGIF(try file(Data(contentsOf: fixture("sticker.gif")), "jpg")))
        XCTAssertFalse(AnimatedMedia.isGIF(try file(Data(contentsOf: fixture("photo.webp")), "jpg")))
    }
}

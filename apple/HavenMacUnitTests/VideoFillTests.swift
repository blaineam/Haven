import XCTest
import SwiftUI
import AVFoundation
import AppKit
@testable import HavenUITestHost

/// The space around a video on its page is filled with its own picture, blurred, never plain black. It was black from build
/// 744 on for every video in a set: the page got a second view behind the player, and beside a sibling the backdrop, then
/// an empty Group until it had its picture, never ran the task that gets it one.
@MainActor
final class VideoFillTests: XCTestCase {
    private var scratch: [URL] = []
    private var stored: [String] = []

    override func tearDown() async throws {
        ViewBench.reset()
        for u in scratch { try? FileManager.default.removeItem(at: u) }
        for r in stored { MediaStore.shared.delete(r) }
        scratch.removeAll(); stored.removeAll()
    }

    // MARK: the backdrop itself

    private final class Asked { var refs: [String] = [] }

    /// A page as the player's is built: something in front, the backdrop behind it, and maybe a still beside the backdrop.
    private struct Page: View {
        let refs: [String]
        let load: @MainActor (String) async -> PlatformImage?
        let hasSibling: Bool
        let sibling: Bool
        var body: some View {
            if hasSibling {
                Color.clear.background {
                    BlurredMediaBackdrop(refs: refs, load: load)
                    if sibling { ProgressView() }
                }
            } else {
                Color.clear.background { BlurredMediaBackdrop(refs: refs, load: load) }
            }
        }
    }

    private func wait(_ seconds: Double = 10, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return done()
    }

    func testTheBackdropGetsItsPictureAloneAndBesideAnotherView() async {
        Harness.assertIsolatedHost()
        for (hasSibling, sibling) in [(false, false), (true, false), (true, true)] {
            let asked = Asked()
            let page = Page(refs: ["img_\(UUID().uuidString)"], load: { asked.refs.append($0); return NSImage(size: NSSize(width: 20, height: 10)) },
                            hasSibling: hasSibling, sibling: sibling)
            _ = await ViewBench.render(page, width: 300, height: 500)
            let got = await wait { !asked.refs.isEmpty }
            XCTAssertTrue(got, "sibling in the code: \(hasSibling), on screen: \(sibling): the backdrop never asked for its picture")
        }
    }

    func testAStillThatIsNotHereIsPassedOver() async {
        Harness.assertIsolatedHost()
        let asked = Asked()
        let refs = ["img_\(UUID().uuidString)", "vid_\(UUID().uuidString)"]
        let page = Page(refs: refs, load: { ref in
            asked.refs.append(ref)
            return ref.hasPrefix("vid_") ? NSImage(size: NSSize(width: 20, height: 10)) : nil
        }, hasSibling: true, sibling: false)
        _ = await ViewBench.render(page, width: 300, height: 500)
        _ = await wait { asked.refs.count >= 2 }
        XCTAssertEqual(asked.refs, refs, "the still first, then a frame of the video, and nothing more once there is a picture")
    }

    func testItLooksAgainAsSoonAsAStillLands() async {
        Harness.assertIsolatedHost()
        let asked = Asked()
        let ref = "img_\(UUID().uuidString)"
        _ = await ViewBench.render(Page(refs: [ref], load: { asked.refs.append($0); return nil }, hasSibling: true, sibling: false), width: 300, height: 500)
        let tried = await wait(20) { asked.refs.count >= 4 }   // 1, 2 and 3 seconds apart; the next one is 5 seconds away
        XCTAssertTrue(tried)
        let before = asked.refs.count
        MediaArrivals.shared.note(ref)
        let again = await wait(3) { asked.refs.count > before }
        XCTAssertTrue(again, "a still that lands is looked for at once")
    }

    // MARK: in a post

    private func clip(_ w: Int, _ h: Int) async throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fill-\(UUID().uuidString).mp4")
        scratch.append(url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h])
        input.expectsMediaDataInRealTime = false
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let shade = Int32.random(in: 0x50...0xD0)   // its own bytes each time, so nothing is left in a cache from before
        for i in 0..<10 {
            while !input.isReadyForMoreMediaData { await Task.yield() }
            var made: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32ARGB, nil, &made)
            let buffer = try XCTUnwrap(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) { memset(base, shade + Int32(i), CVPixelBufferGetDataSize(buffer)) }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            frames.append(buffer, withPresentationTime: CMTime(seconds: Double(i) * 0.1, preferredTimescale: 600))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        let data = try Data(contentsOf: url)
        let ref = MediaStore.contentRef(.video, data)
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        stored.append(ref)
        return ref
    }

    private func still() -> String {
        let p = ViewFixtures.jpeg("fill")
        XCTAssertTrue(MediaStore.shared.store(p.ref, p.data))
        stored.append(p.ref)
        return p.ref
    }

    private func post(_ media: [String]) -> some View {
        PostMediaView(item: ViewFixtures.item(media: media), onHeart: {}, onToggleMute: {}, zoomTarget: .constant(nil), isActive: true)
            .frame(width: 380)
    }

    /// The 200-pixel copy is made for the backdrop and nothing else, so it says whether the backdrop had its picture.
    private func filled(_ ref: String) -> Bool { MediaStore.shared.cachedThumbnail(ref, maxDimension: 200) != nil }

    func testAPlayingVideoHasItsPictureAroundItInASetAndAlone() async throws {
        _ = await Harness.feed()
        let shapes = [("wide", 160, 90), ("tall", 90, 160), ("square", 96, 96)]
        var clips: [String] = []
        for s in shapes { clips.append(try await clip(s.1, s.2)) }

        for first in shapes.indices {
            // The page on screen is the first one, so each shape has its turn there.
            let order = (0..<3).map { clips[(first + $0) % 3] }
            let stills = order.map { _ in still() }
            let set = zip(order, stills).flatMap { MediaVariants.composeVideoMedia(poster: $1, optimized: $0, original: nil) }
            let host = await ViewBench.render(post(set), width: 400, height: 800)
            let inASet = await wait { filled(stills[0]) }
            XCTAssertTrue(inASet, "a \(shapes[first].0) video playing in a set stands between plain bars")
            keep(host, "\(shapes[first].0) in a set")

            let own = still()
            let one = await ViewBench.render(post(MediaVariants.composeVideoMedia(poster: own, optimized: clips[first], original: nil)), width: 400, height: 800)
            let alone = await wait { filled(own) }
            XCTAssertTrue(alone, "a \(shapes[first].0) video on its own has nothing around it")
            keep(one, "\(shapes[first].0) alone")
        }
    }

    func testAVideoWhoseStillIsNotHereUsesAFrameOfItsOwn() async throws {
        _ = await Harness.feed()
        let wide = try await clip(160, 90), tall = try await clip(90, 160)
        let missing = "img_" + String(repeating: "d", count: 64)
        let set = MediaVariants.composeVideoMedia(poster: missing, optimized: wide, original: nil) + [tall, tall]
        _ = await ViewBench.render(post(set), width: 400, height: 800)
        let own = await wait(20) { filled(wide) }
        XCTAssertTrue(own, "the post names a still that never came, and the page stays plain")
    }

    /// A picture of the page for whoever reads the run. Not measured: an off-screen capture doesn't hold every layer.
    private func keep(_ host: NSView, _ name: String) {
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(rep)
        let a = XCTAttachment(image: image)
        a.name = "Video fill: \(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}

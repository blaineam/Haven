import XCTest
import ImageIO
import UniformTypeIdentifiers

/// The ImageIO decode / re-encode path for animated images and custom-emoji preparation.
final class AnimatedImageTests: XCTestCase {
    /// A real animated GIF: `frames` solid squares, each `delay` seconds.
    static func gif(frames: Int, size: Int = 64, delay: Double = 0.1) -> Data {
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, frames, nil)!
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for i in 0..<frames {
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: CGFloat(i) / CGFloat(max(frames, 1)), green: 0.4, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        precondition(CGImageDestinationFinalize(dest))
        return out as Data
    }

    static func png(size: Int) -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // Noise so it doesn't compress to nothing.
        for y in stride(from: 0, to: size, by: 2) { for x in stride(from: 0, to: size, by: 2) {
            ctx.setFillColor(CGColor(red: CGFloat((x * 7) % 255) / 255, green: CGFloat((y * 13) % 255) / 255, blue: 0.5, alpha: 1))
            ctx.fill(CGRect(x: x, y: y, width: 2, height: 2))
        } }
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(dest))
        return out as Data
    }

    func testDecodesFramesAndDelays() throws {
        let img = try XCTUnwrap(AnimatedImageDecoder.decode(Self.gif(frames: 5, delay: 0.2), maxPixel: 64))
        XCTAssertEqual(img.frames.count, 5)
        XCTAssertTrue(img.isAnimated)
        XCTAssertEqual(img.delays.count, 5)
        XCTAssertEqual(img.loopDuration, 1.0, accuracy: 0.01)
        XCTAssertEqual(img.runDuration, 3, accuracy: 0.01, "max(2 loops, 3 s) with a 1 s loop")
        XCTAssertNotNil(img.poster)
        XCTAssertEqual(img.sourceSize, CGSize(width: 64, height: 64))
        XCTAssertEqual(img.aspect, 1)
        XCTAssertGreaterThan(img.cost, 0)
    }

    func testDownscalesToTheRequestedEdge() throws {
        let img = try XCTUnwrap(AnimatedImageDecoder.decode(Self.gif(frames: 3, size: 200), maxPixel: 50))
        XCTAssertLessThanOrEqual(max(img.frames[0].width, img.frames[0].height), 50)
        XCTAssertEqual(img.sourceSize.width, 200, "the source size is reported before any downscale")
    }

    func testTinyDelaysAreClampedAndGarbageIsRejected() throws {
        let img = try XCTUnwrap(AnimatedImageDecoder.decode(Self.gif(frames: 2, delay: 0.0), maxPixel: 32))
        XCTAssertTrue(img.delays.allSatisfy { $0 >= AnimatedImageDecoder.minDelay }, "a 0 ms GIF delay plays at 100 ms")
        XCTAssertNil(AnimatedImageDecoder.decode(Data([1, 2, 3, 4]), maxPixel: 32))
        XCTAssertNil(AnimatedImageDecoder.decode(Data(), maxPixel: 32))
    }

    func testPixelSizeAndFrameCount() {
        let g = Self.gif(frames: 4, size: 40)
        XCTAssertEqual(AnimatedImageDecoder.pixelSize(g), CGSize(width: 40, height: 40))
        XCTAssertEqual(AnimatedImageDecoder.frameCount(g), 4)
        XCTAssertNil(AnimatedImageDecoder.pixelSize(Data([0, 1])))
        XCTAssertEqual(AnimatedImageDecoder.frameCount(Data()), 0)
    }

    func testRescaledGIFKeepsFramesAndShrinks() throws {
        let big = Self.gif(frames: 4, size: 400)
        let small = try XCTUnwrap(AnimatedImageDecoder.rescaledGIF(big, maxEdge: 100))
        XCTAssertEqual(AnimatedImageDecoder.frameCount(small), 4)
        let s = try XCTUnwrap(AnimatedImageDecoder.pixelSize(small))
        XCTAssertLessThanOrEqual(max(s.width, s.height), 100)
        XCTAssertTrue(AnimatedImageSniffer.isAnimated(small))
        XCTAssertNil(AnimatedImageDecoder.rescaledGIF(Data([9, 9]), maxEdge: 100))
    }

    // MARK: emoji preparation

    func testStaticEmojiIsFittedTo256pxAnd256KB() throws {
        let p = try EmojiImagePrep.prepare(Self.png(size: 900)).get()
        XCTAssertFalse(p.animated)
        XCTAssertLessThanOrEqual(max(p.width, p.height), EmojiLimits.emojiMaxEdge)
        XCTAssertLessThanOrEqual(p.data.count, EmojiLimits.emojiStaticBytes)
        XCTAssertEqual(AnimatedImageSniffer.kind(of: p.data), .staticImage)
    }

    func testAnimatedGIFEmojiIsRescaledAndStaysAnimated() throws {
        let p = try EmojiImagePrep.prepare(Self.gif(frames: 6, size: 600)).get()
        XCTAssertTrue(p.animated)
        XCTAssertLessThanOrEqual(max(p.width, p.height), EmojiLimits.emojiMaxEdge)
        XCTAssertLessThanOrEqual(p.data.count, EmojiLimits.emojiAnimatedBytes)
        XCTAssertGreaterThan(AnimatedImageDecoder.frameCount(p.data), 1)
    }

    func testSmallAnimatedGIFPassesThroughUnchanged() throws {
        let g = Self.gif(frames: 3, size: 64)
        let p = try EmojiImagePrep.prepare(g).get()
        XCTAssertEqual(p.data, g, "already within the caps: not re-encoded")
        XCTAssertEqual(p.width, 64)
    }

    func testNotAnImageIsRefused() {
        XCTAssertEqual(try? EmojiImagePrep.prepare(Data([1, 2, 3, 4, 5, 6, 7, 8])).get().data, nil)
        if case .failure(let f) = EmojiImagePrep.prepare(Data("not an image".utf8)) { XCTAssertEqual(f, .notAnImage) } else { XCTFail("must fail") }
    }
}

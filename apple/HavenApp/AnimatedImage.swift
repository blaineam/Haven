import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// A decoded animated image (GIF, animated WebP, APNG): every frame as a `CGImage` plus its delay.
/// Frames are downscaled at decode so a long GIF can't blow the memory budget; frame 0 is the
/// poster the image rests on.
final class AnimatedImage: @unchecked Sendable {
    let frames: [CGImage]
    let delays: [TimeInterval]
    /// The source's pixel size (before any downscale) — for aspect ratios and cap checks.
    let sourceSize: CGSize

    init(frames: [CGImage], delays: [TimeInterval], sourceSize: CGSize) {
        self.frames = frames; self.delays = delays; self.sourceSize = sourceSize
    }

    var poster: CGImage? { frames.first }
    var isAnimated: Bool { frames.count > 1 }
    var loopDuration: TimeInterval { AnimationPolicy.loopDuration(delays) }
    var runDuration: TimeInterval { AnimationPolicy.runDuration(loop: loopDuration) }
    var aspect: CGFloat { sourceSize.height > 0 ? sourceSize.width / sourceSize.height : 1 }
    /// Approximate decoded footprint, for cache accounting.
    var cost: Int { frames.reduce(0) { $0 + $1.bytesPerRow * $1.height } }
}

enum AnimatedImageDecoder {
    /// Total decoded-pixel budget for one image's frames (RGBA bytes). A 200-frame GIF at 480 px
    /// would otherwise be ~180 MB.
    static let byteBudget = 24 * 1024 * 1024
    static let maxFrames = 300
    /// Browsers treat sub-20 ms GIF delays as 100 ms; so do we.
    static let minDelay: TimeInterval = 0.02
    static let defaultDelay: TimeInterval = 0.1

    /// Decode `data`, longest edge ≤ `maxPixel`. Nil when it isn't an image ImageIO can read.
    static func decode(_ data: Data, maxPixel: Int) -> AnimatedImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let count = min(CGImageSourceGetCount(src), maxFrames)
        guard count > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let longest = max(w, h, 1)
        // Shrink further for long animations so the whole run stays under the byte budget.
        let perFrame = Double(byteBudget) / Double(count)
        let budgetEdge = (perFrame / 4).squareRoot()
        let target = Int(max(48, min(Double(maxPixel), budgetEdge, longest)))
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: target,
        ]
        var frames: [CGImage] = []
        var delays: [TimeInterval] = []
        for i in 0..<count {
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, i, opts as CFDictionary) else { continue }
            frames.append(cg)
            delays.append(delay(src, i))
        }
        guard !frames.isEmpty else { return nil }
        return AnimatedImage(frames: frames, delays: delays, sourceSize: CGSize(width: w, height: h))
    }

    /// Pixel size without decoding any frame.
    static func pixelSize(_ data: Data) -> CGSize? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue else { return nil }
        return CGSize(width: w, height: h)
    }

    static func frameCount(_ data: Data) -> Int {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return 0 }
        return CGImageSourceGetCount(src)
    }

    private static func delay(_ src: CGImageSource, _ index: Int) -> TimeInterval {
        guard let p = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any] else { return defaultDelay }
        func read(_ dict: CFString, _ unclamped: CFString, _ clamped: CFString) -> TimeInterval? {
            guard let d = p[dict] as? [CFString: Any] else { return nil }
            if let u = (d[unclamped] as? NSNumber)?.doubleValue, u > 0 { return u }
            if let c = (d[clamped] as? NSNumber)?.doubleValue, c > 0 { return c }
            return nil
        }
        let raw = read(kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime)
            ?? read(kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime)
            ?? read(kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime)
        guard let d = raw else { return defaultDelay }
        return d < minDelay ? defaultDelay : d
    }

    // MARK: - Re-encoding (custom emoji / GIF caps)

    /// Re-encode an animated GIF with every frame scaled so its longest edge ≤ `maxEdge`. Used to
    /// bring an oversize GIF under the custom-emoji caps. Returns nil when ImageIO can't write it.
    static func rescaledGIF(_ data: Data, maxEdge: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = min(CGImageSourceGetCount(src), maxFrames)
        guard count > 0 else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, count, nil) else { return nil }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        for i in 0..<count {
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, i, opts as CFDictionary) else { continue }
            let d = delay(src, i)
            CGImageDestinationAddImage(dest, cg, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: d]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// A static image re-encoded as PNG (keeps transparency), downscaled to `maxEdge`, then squeezed
    /// (smaller edge) until it is ≤ `maxBytes`. Nil if it can't be made to fit.
    static func staticEmojiPNG(_ data: Data, maxEdge: Int, maxBytes: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var edge = maxEdge
        while edge >= 32 {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                let out = NSMutableData()
                if let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, cg, nil)
                    if CGImageDestinationFinalize(dest), out.length <= maxBytes { return out as Data }
                }
            }
            edge = Int(Double(edge) * 0.8)
        }
        return nil
    }
}

// MARK: - Emoji image preparation (add flow, pure of UI)

enum EmojiImagePrep {
    enum Failure: Error, Equatable {
        case unreadable
        case tooLarge            // animated and still over the caps after rescaling
        case notAnImage
    }

    struct Prepared: Equatable {
        let data: Data
        let animated: Bool
        let width: Int
        let height: Int
    }

    /// Bring a picked image within the custom-emoji caps: static → PNG ≤ 256 px / 256 KB;
    /// animated GIF → rescale to ≤ 256 px, ≤ 2 MB; animated WebP / APNG must already fit.
    static func prepare(_ data: Data) -> Result<Prepared, Failure> {
        guard let size = AnimatedImageDecoder.pixelSize(data), size.width > 0 else { return .failure(.notAnImage) }
        let kind = AnimatedImageSniffer.kind(of: data)
        let longest = Int(max(size.width, size.height))
        let animated = AnimatedImageSniffer.isAnimated(data) && AnimatedImageDecoder.frameCount(data) > 1
        if animated {
            var out = data
            if kind == .gif, longest > EmojiLimits.emojiMaxEdge || data.count > EmojiLimits.emojiAnimatedBytes {
                guard let r = AnimatedImageDecoder.rescaledGIF(data, maxEdge: EmojiLimits.emojiMaxEdge) else { return .failure(.tooLarge) }
                out = r
            }
            guard out.count <= EmojiLimits.emojiAnimatedBytes,
                  let s = AnimatedImageDecoder.pixelSize(out), Int(max(s.width, s.height)) <= EmojiLimits.emojiMaxEdge
            else { return .failure(.tooLarge) }
            return .success(Prepared(data: out, animated: true, width: Int(s.width), height: Int(s.height)))
        }
        guard let png = AnimatedImageDecoder.staticEmojiPNG(data, maxEdge: EmojiLimits.emojiMaxEdge, maxBytes: EmojiLimits.emojiStaticBytes),
              let s = AnimatedImageDecoder.pixelSize(png) else { return .failure(.unreadable) }
        return .success(Prepared(data: png, animated: false, width: Int(s.width), height: Int(s.height)))
    }
}

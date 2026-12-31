import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Animated pictures (GIF, animated WebP, APNG, HEIC sequences) as they are shared: all their frames and their timing, with
/// fewer bytes, and never as a still. The shrinking is done by `core/haven-anim`, the same on every platform.
enum AnimatedMedia {
    enum Ready: Equatable, Sendable { case still, moving(Data), tooLarge }

    /// The most that is read to make a smaller one from.
    static let sourceBytes = 128 * 1024 * 1024

    /// Does it move? More than one picture is not enough: a HEIC can hold several photos.
    static func moves(_ src: CGImageSource, head: Data) -> Bool {
        CGImageSourceGetCount(src) > 1 && (AnimatedImageSniffer.isAnimated(head) || isSequence(src))
    }
    static func moves(_ data: Data) -> Bool { source(data).map { moves($0, head: data.prefix(64 * 1024)) } ?? false }
    static func moves(_ url: URL) -> Bool { (try? Data(contentsOf: url, options: .mappedIfSafe)).map(moves) ?? false }

    private static func source(_ data: Data) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    }
    private static func isSequence(_ src: CGImageSource) -> Bool { (CGImageSourceGetType(src) as String?) == "public.heics" }

    /// Takes seconds for a long one: off the main thread.
    static func ready(_ data: Data, smaller: Bool, highQuality: Bool = false, limit: Int = EmojiLimits.attachmentBytes) -> Ready {
        guard let src = source(data), moves(src, head: data.prefix(64 * 1024)) else { return .still }
        // Only Apple's devices play a HEIC sequence, so it always becomes one that all of them play.
        let sequence = isSequence(src)
        guard let picture = sequence ? movingPNG(src, longest: 1080) : data else { return .still }
        guard picture.count <= sourceBytes else { return .tooLarge }
        switch animatedImagePrepare(bytes: picture, smaller: smaller || sequence, highQuality: highQuality || sequence, most: UInt64(limit)) {
        case .kept(let made), .smaller(let made): return .moving(made)
        case .tooLarge: return .tooLarge
        case .still: return picture.count <= limit ? .moving(picture) : .tooLarge      // it can't be done: as it is
        }
    }

    /// For one that is shared already: nil when it wouldn't be clearly smaller.
    static func clearlySmaller(_ data: Data) -> Data? {
        guard case .moving(let made) = ready(data, smaller: true),
              Double(made.count) < Double(data.count) * MediaOptimizationTarget.requiredShrinkFactor else { return nil }
        return made
    }

    private static func movingPNG(_ src: CGImageSource, longest: Int) -> Data? {
        let count = CGImageSourceGetCount(src), out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, count, nil) else { return nil }
        func heics(_ p: CFDictionary?) -> [CFString: Any] { (p as? [CFString: Any])?[kCGImagePropertyHEICSDictionary] as? [CFString: Any] ?? [:] }
        let loops = heics(CGImageSourceCopyProperties(src, nil))[kCGImagePropertyHEICSLoopCount] as? Int ?? 0
        CGImageDestinationSetProperties(dest, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: loops]] as CFDictionary)
        for i in 0..<count {
            autoreleasepool {
                guard let frame = CGImageSourceCreateThumbnailAtIndex(src, i, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: longest,
                ] as CFDictionary) else { return }
                let p = heics(CGImageSourceCopyPropertiesAtIndex(src, i, nil))
                let delay = [kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime].compactMap { p[$0] as? Double }.first { $0 > 0 } ?? 0.1
                CGImageDestinationAddImage(dest, frame, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: delay]] as CFDictionary)
            }
        }
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    // MARK: getting hold of all the frames

    /// What an animated picture may come as. Asked for anything else, a provider hands over a still made from it.
    private static let types: [UTType] = [.gif, .webP, .png] + [UTType("public.heics")].compactMap { $0 }
    static func movingType(_ identifiers: [String]) -> String? {
        for t in types { if let id = identifiers.first(where: { UTType($0)?.conforms(to: t) ?? false }) { return id } }
        return nil
    }
    static func data(from provider: NSItemProvider) async -> Data? {
        guard let type = movingType(provider.registeredTypeIdentifiers) else { return nil }
        return await withCheckedContinuation { c in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { d, _ in c.resume(returning: d) }
        }
    }

    /// Store it as an attachment. nil: it doesn't move, so it is a photo like any other. `smaller` nil: as the circle has it.
    @MainActor
    static func attach(_ data: Data, smaller: Bool? = nil, highQuality: Bool = false) async -> String? {
        let optimize = smaller ?? CircleSettingsStore.shared.autoOptimize(FeedStore.shared.activeCircleId)
        let made = await Task.detached(priority: .userInitiated) {
            moves(data) ? MediaStore.prepareImage(data: data, optimize: optimize, highQuality: highQuality) : nil
        }.value
        return made.map { MediaStore.shared.adopt($0) }
    }

    // MARK: saving to Photos

    /// Photos plays a GIF, and only when it is told that this is one: Haven's files are all named .jpg.
    static func isGIF(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return AnimatedImageSniffer.kind(of: (try? h.read(upToCount: 64)) ?? Data()) == .gif
    }
    /// Inside a change block of the photo library.
    static func saveGIF(_ url: URL) -> PHAssetChangeRequest {
        let request = PHAssetCreationRequest.forAsset(), options = PHAssetResourceCreationOptions()
        options.uniformTypeIdentifier = UTType.gif.identifier
        request.addResource(with: .photo, fileURL: url, options: options)
        return request
    }
}

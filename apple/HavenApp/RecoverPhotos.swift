import AVFoundation
import CoreGraphics
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Reads the small pictures `RecoverMatch` compares, and the measures of a file.
enum RecoverFrames {
    /// Pixels of `image`, drawn into `width` by `height` grey points.
    static func grey(_ image: CGImage, _ width: Int, _ height: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height)
        out.withUnsafeMutableBytes { p in
            guard let c = CGContext(data: p.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            c.interpolationQuality = .high
            c.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return out
    }

    static func look(_ image: CGImage) -> RecoverMatch.Look {
        let n = RecoverMatch.Look.colourSide
        var rgba = [UInt8](repeating: 0, count: n * n * 4)
        rgba.withUnsafeMutableBytes { p in
            guard let c = CGContext(data: p.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            c.interpolationQuality = .high
            c.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
        }
        var colour: [UInt8] = []
        colour.reserveCapacity(n * n * 3)
        for i in 0..<(n * n) { colour += [rgba[i * 4], rgba[i * 4 + 1], rgba[i * 4 + 2]] }
        let side = RecoverMatch.Look.side
        return .init(grey: grey(image, side, side), colour: colour)
    }

    /// A photo file, upright and no larger than `longest`.
    static func photo(_ url: URL, longest: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: longest,
        ] as CFDictionary)
    }

    /// The pictures shown at exactly these moments, upright, nil where one can't be read.
    static func pictures(_ url: URL, at times: [Double], longest: CGFloat) async -> [CGImage?] {
        await pictures(of: AVURLAsset(url: url), at: times, longest: longest)
    }
    static func pictures(of asset: AVAsset, at times: [Double], longest: CGFloat) async -> [CGImage?] {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: longest, height: longest)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        // HDR is brought down to SDR the way the encoder does it, so that only compression tells the two apart.
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let kinds = try? await track.load(.mediaCharacteristics), kinds.contains(.containsHDRVideo),
           let comp = try? await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset) {
            comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            gen.videoComposition = comp
        }
        nonisolated(unsafe) let g = gen
        return await MediaStore.onPosterQueue {
            times.map { t in
                autoreleasepool { try? g.copyCGImage(at: CMTime(seconds: max(0, t), preferredTimescale: 60_000), actualTime: nil) }
            }
        }
    }

    static func looks(_ url: URL, video: Bool, at times: [Double]) async -> [RecoverMatch.Look?] {
        guard video else {
            return await Task.detached(priority: .utility) { [photo(url, longest: 1024).map(look)] }.value
        }
        let shots = await pictures(url, at: times, longest: 480)
        if shots.contains(where: { $0 != nil }) {
            return await Task.detached(priority: .utility) { shots.map { $0.map(look) } }.value
        }
        // The decoder is spoken for by the players in the feed: read the file through instead, as the encoder does.
        let fps = 15.0, all = await strip(url, fps: fps)
        return times.map { t in
            let i = Int((t * fps).rounded())
            return all.isEmpty || i >= all.count + 2 ? nil : all[min(i, all.count - 1)]
        }
    }

    /// The same for a video that Photos lends: read where it lies, without a copy of its own.
    static func looks(of asset: AVAsset, at times: [Double], until: Double) async -> [RecoverMatch.Look?] {
        let shots = await pictures(of: asset, at: times, longest: 480)
        if shots.contains(where: { $0 != nil }) {
            return await Task.detached(priority: .utility) { shots.map { $0.map(look) } }.value
        }
        let fps = 15.0, all = await strip(of: asset, fps: fps, until: until)
        return times.map { t in
            let i = Int((t * fps).rounded())
            return all.isEmpty || i >= all.count + 2 ? nil : all[min(i, all.count - 1)]
        }
    }

    private static let sampling = DispatchQueue(label: "haven.recover.samples", qos: .utility)

    /// Samples of a video about `step` seconds apart, after the ones already taken, until it ends or `until` (system uptime).
    /// Each is wherever the decoder can stop cheaply nearby, with its exact time: a long video is through in a fraction of
    /// what reading it takes. `whole`: got to the end.
    static func samples(of asset: AVAsset, seconds: Double, step: Double, after: [RecoverSearch.Key], until: Double)
        async -> (keys: [RecoverSearch.Key], whole: Bool) {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 200, height: 200)
        gen.requestedTimeToleranceBefore = CMTime(seconds: step * 0.45, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: step * 0.45, preferredTimescale: 600)
        nonisolated(unsafe) let g = gen
        let some: (keys: [RecoverSearch.Key], whole: Bool, refused: Bool) = await withCheckedContinuation { c in
            sampling.async {
                var keys = after, failed = 0
                // Taken in order, so where the last one is says how far it got.
                var t = after.last.map { (($0.at / step).rounded(.down) + 1.5) * step } ?? step / 2
                while t < seconds {
                    if ProcessInfo.processInfo.systemUptime >= until { c.resume(returning: (keys, false, false)); return }
                    autoreleasepool {
                        var at = CMTime.zero
                        if let cg = try? g.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: &at), at.isNumeric {
                            if at.seconds > (keys.last?.at ?? -1) + 0.01 { keys.append(.init(at: at.seconds, look: look(cg))) }
                        } else { failed += 1 }
                    }
                    if failed >= 3, keys.isEmpty { c.resume(returning: ([], false, true)); return }
                    t += step
                }
                c.resume(returning: (keys, true, false))
            }
        }
        guard some.refused else { return (some.keys, some.whole) }
        // The decoder is spoken for by the players in the feed: read on for as long as there is time.
        let fps = 4.0, all = await strip(of: asset, fps: fps, until: until)
        return (all.enumerated().map { .init(at: Double($0.offset) / fps, look: $0.element) }, Double(all.count) / fps >= seconds - 1)
    }

    /// The video, or `length` seconds of it from `from` on, as `fps` small grey pictures a second.
    static func strip(_ url: URL, fps: Double, from: Double? = nil, length: Double = 0) async -> [RecoverMatch.Look] {
        await strip(of: AVURLAsset(url: url), fps: fps, from: from, length: length)
    }
    static func strip(of asset: AVAsset, fps: Double, from: Double? = nil, length: Double = 0, until: Double = .infinity) async -> [RecoverMatch.Look] {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let turn = try? await track.load(.preferredTransform),
              let reader = try? AVAssetReader(asset: asset) else { return [] }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else { return [] }
        reader.add(out)
        if let from {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600), duration: CMTime(seconds: length, preferredTimescale: 600))
        }
        let quarters = Int((atan2(Double(turn.b), Double(turn.a)) / (.pi / 2)).rounded())
        nonisolated(unsafe) let r = reader, o = out
        return await Task.detached(priority: .utility) {
            guard r.startReading() else { return [] }
            var looks: [RecoverMatch.Look] = []
            var begin = from
            while !Task.isCancelled, ProcessInfo.processInfo.systemUptime < until {
                let more: Bool = autoreleasepool {
                    guard let buffer = o.copyNextSampleBuffer() else { return false }
                    let t = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                    let zero = begin ?? t
                    begin = zero
                    guard t.isFinite, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return true }
                    let slot = Int(((t - zero) * fps + 0.001).rounded(.down))
                    guard slot >= looks.count, let l = small(pixels) else { return true }
                    let upright = l.turned(quarters)
                    while looks.count <= slot { looks.append(upright) }
                    return true
                }
                if !more { break }
            }
            r.cancelReading()
            return looks
        }.value
    }

    /// How many bytes the video has in each second, without decoding any of it.
    static func bytesPerSecond(_ url: URL) async -> [Int] {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else { return [] }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else { return [] }
        reader.add(out)
        nonisolated(unsafe) let r = reader, o = out
        return await Task.detached(priority: .utility) {
            guard r.startReading() else { return [] }
            var all: [Int] = []
            while let b = o.copyNextSampleBuffer() {
                let t = CMSampleBufferGetPresentationTimeStamp(b).seconds
                guard t.isFinite, t >= 0, t < 36_000 else { continue }
                while all.count <= Int(t) { all.append(0) }
                all[Int(t)] += CMSampleBufferGetTotalSampleSize(b)
            }
            return all
        }.value
    }

    /// The brightness plane, averaged down.
    private static func small(_ pixels: CVPixelBuffer) -> RecoverMatch.Look? {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(pixels, 0), h = CVPixelBufferGetHeightOfPlane(pixels, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0), n = RecoverMatch.Look.side
        guard w >= n, h >= n else { return nil }
        let p = base.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: n * n)
        let sx = max(1, w / n / 8), sy = max(1, h / n / 8)
        for y in 0..<n {
            for x in 0..<n {
                var sum = 0, count = 0
                var yy = y * h / n
                while yy < (y + 1) * h / n {
                    var xx = x * w / n
                    while xx < (x + 1) * w / n { sum += Int(p[yy * row + xx]); count += 1; xx += sx }
                    yy += sy
                }
                out[y * n + x] = UInt8(sum / max(1, count))
            }
        }
        return .init(grey: out)
    }

    struct Measured: Sendable { var facts: RecoverMatch.Facts; var codec: String; var bytes: Int; var sound: Bool; var rate: Double }

    static func measure(_ url: URL, video: Bool) async -> Measured? {
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
        guard bytes > 0 else { return nil }
        guard video else {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  var w = p[kCGImagePropertyPixelWidth] as? Int, var h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
            if let o = p[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&w, &h) }
            return .init(facts: .init(video: false, width: w, height: h, bitrate: bytes * 8, moves: CGImageSourceGetCount(src) > 1 && AnimatedMedia.moves(url) ? true : nil), codec: "", bytes: bytes, sound: false, rate: 0)
        }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first, let size = try? await track.load(.naturalSize),
              let turn = try? await track.load(.preferredTransform), let length = try? await asset.load(.duration).seconds,
              length.isFinite, length > 0 else { return nil }
        let shown = size.applying(turn)
        let kind = (try? await track.load(.formatDescriptions))?.first.map { CMFormatDescriptionGetMediaSubType($0) }
        let rate = Double((try? await track.load(.nominalFrameRate)) ?? 30)
        let sound = !((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty
        return .init(facts: .init(video: true, seconds: length, width: Int(abs(shown.width).rounded()), height: Int(abs(shown.height).rounded()),
                                  bitrate: Int(Double(bytes) * 8 / length)),
                     codec: kind == kCMVideoCodecType_H264 ? "avc1" : "other", bytes: bytes, sound: sound, rate: rate)
    }

    /// Only this part of a video, at the best quality the system offers: an in-between step, compressed afterwards.
    static func cut(_ url: URL, from start: Double, seconds: Double) async -> URL? {
        await export(AVURLAsset(url: url), range: CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                                              duration: CMTime(seconds: seconds, preferredTimescale: 600)))
    }

    static func export(_ asset: AVAsset, range: CMTimeRange? = nil) async -> URL? {
        guard let e = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else { return nil }
        let to = scratch("mov")
        e.outputURL = to
        e.outputFileType = .mov
        e.stripIdentifyingMetadata()
        if let range { e.timeRange = range }
        nonisolated(unsafe) let session = e
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in session.exportAsynchronously { c.resume() } }
        if session.status == .completed { return to }
        try? FileManager.default.removeItem(at: to)
        return nil
    }

    static func scratch(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(RecoverFlow.scratch)\(UUID().uuidString).\(ext.isEmpty ? "dat" : ext)")
    }
}

/// What "Recover details" asks of a photo library. Replaced by a made-up one in tests.
@MainActor
protocol RecoverLibrary: AnyObject {
    /// `asking`: a person just tapped, so the system's question may be shown.
    func access(asking: Bool) async -> RecoverAccess
    func candidate(_ id: String) -> RecoverMatch.Candidate?
    func candidates(like posted: RecoverMatch.Facts, postedAt: Date) async -> [RecoverMatch.Candidate]
    /// A small picture that is already on the device: nothing is downloaded for it.
    func thumbnail(_ id: String) async -> CGImage?
    /// Those of many, small, by id: thousands of photos are looked through this way.
    func looks(_ ids: [String]) async -> [String: RecoverMatch.Look]
    /// The video itself, to look at and not to keep. Nothing is downloaded or copied for it.
    func lend(_ id: String, edited: Bool) async -> RecoverLent
    /// A copy of the file, for the caller to delete. `edited: false` = as it was before it was edited in Photos.
    func file(_ id: String, edited: Bool, mayDownload: Bool, progress: @escaping @MainActor (Double) -> Void) async -> RecoverFlow.File
    func wasEdited(_ id: String) -> Bool
}

enum RecoverAccess: Equatable { case all, partly, closed }
enum RecoverLent { case here(AVAsset), cloud, gone }

@MainActor
final class PhotosRecoverLibrary: RecoverLibrary {
    func access(asking: Bool) async -> RecoverAccess {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined, asking { status = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        switch status {
        case .authorized: return .all
        case .limited: return .partly
        default: return .closed
        }
    }

    private func asset(_ id: String) -> PHAsset? { PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject }

    private nonisolated static func candidate(_ a: PHAsset) -> RecoverMatch.Candidate {
        .init(id: a.localIdentifier, facts: .init(video: a.mediaType == .video, seconds: a.duration, width: a.pixelWidth, height: a.pixelHeight,
                                                 moves: a.playbackStyle == .imageAnimated ? true : nil),
              created: a.creationDate)
    }
    func candidate(_ id: String) -> RecoverMatch.Candidate? { asset(id).map(Self.candidate) }

    func wasEdited(_ id: String) -> Bool {
        guard let a = asset(id) else { return false }
        return PHAssetResource.assetResources(for: a).contains { $0.type == .adjustmentData }
    }

    func candidates(like posted: RecoverMatch.Facts, postedAt: Date) async -> [RecoverMatch.Candidate] {
        await Task.detached(priority: .utility) {
            func fetch(_ predicate: NSPredicate, _ limit: Int) -> [RecoverMatch.Candidate] {
                let o = PHFetchOptions()
                o.predicate = predicate
                o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                o.fetchLimit = limit
                o.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
                var out: [RecoverMatch.Candidate] = []
                PHAsset.fetchAssets(with: o).enumerateObjects { a, _, _ in out.append(Self.candidate(a)) }
                return out
            }
            let until = postedAt.addingTimeInterval(86_400) as NSDate
            guard posted.video else {
                // Taken in the half year before the post, newest first.
                let from = postedAt.addingTimeInterval(-183 * 86_400) as NSDate
                return fetch(NSPredicate(format: "mediaType == %d AND creationDate >= %@ AND creationDate <= %@",
                                         PHAssetMediaType.image.rawValue, from, until), 4000)
            }
            let slack = RecoverMatch.lengthSlack(posted.seconds)
            let equal = fetch(NSPredicate(format: "mediaType == %d AND duration >= %f AND duration <= %f", PHAssetMediaType.video.rawValue,
                                          posted.seconds - slack, posted.seconds + slack), 200)
            // It may have been trimmed: longer ones from the two months before.
            let from = postedAt.addingTimeInterval(-61 * 86_400) as NSDate
            let longer = fetch(NSPredicate(format: "mediaType == %d AND duration > %f AND duration <= %f AND creationDate >= %@ AND creationDate <= %@",
                                           PHAssetMediaType.video.rawValue, posted.seconds + slack, 1200.0, from, until), 60)
            return equal + longer
        }.value
    }

    func thumbnail(_ id: String) async -> CGImage? {
        guard let a = asset(id) else { return nil }
        let o = PHImageRequestOptions()
        o.isNetworkAccessAllowed = false
        o.deliveryMode = .fastFormat      // answers once
        o.resizeMode = .fast
        let image: PlatformImage? = await withCheckedContinuation { c in
            let once = Once()
            PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: 360, height: 360), contentMode: .aspectFit, options: o) { image, _ in
                once.run { c.resume(returning: image) }
            }
        }
        return image?.cgImage
    }

    func looks(_ ids: [String]) async -> [String: RecoverMatch.Look] {
        await Task.detached(priority: .userInitiated) {
            var assets: [PHAsset] = []
            PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in assets.append(a) }
            let o = PHImageRequestOptions()
            o.isNetworkAccessAllowed = false
            o.deliveryMode = .fastFormat
            o.resizeMode = .fast
            o.isSynchronous = true
            nonisolated(unsafe) let options = o, all = assets
            let found = Found()
            // Four at a time: Photos answers from its own small pictures, and waiting for one after the other was most of it.
            DispatchQueue.concurrentPerform(iterations: min(4, all.count)) { lane in
                for i in stride(from: lane, to: all.count, by: 4) {
                    autoreleasepool {
                        _ = PHImageManager.default().requestImage(for: all[i], targetSize: CGSize(width: 120, height: 120), contentMode: .aspectFit, options: options) { image, _ in
                            if let cg = image?.cgImage { found.add(all[i].localIdentifier, RecoverFrames.look(cg)) }
                        }
                    }
                }
            }
            return found.all
        }.value
    }
    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private var looks: [String: RecoverMatch.Look] = [:]
        func add(_ id: String, _ l: RecoverMatch.Look) { lock.lock(); looks[id] = l; lock.unlock() }
        var all: [String: RecoverMatch.Look] { lock.lock(); defer { lock.unlock() }; return looks }
    }

    func lend(_ id: String, edited: Bool) async -> RecoverLent {
        guard let a = asset(id) else { return .gone }
        let o = PHVideoRequestOptions()
        o.version = edited ? .current : .original
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = false
        return await withCheckedContinuation { c in
            let once = Once()
            PHImageManager.default().requestAVAsset(forVideo: a, options: o) { asset, _, _ in
                nonisolated(unsafe) let asset = asset
                once.run { c.resume(returning: asset.map { .here($0) } ?? .cloud) }
            }
        }
    }

    func file(_ id: String, edited: Bool, mayDownload: Bool, progress: @escaping @MainActor (Double) -> Void) async -> RecoverFlow.File {
        guard let a = asset(id) else { return .gone }
        if a.mediaType == .video { return await video(a, edited: edited, mayDownload: mayDownload, progress: progress) }
        let o = PHImageRequestOptions()
        o.version = edited ? .current : .unadjusted
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = mayDownload
        o.progressHandler = { p, _, _, _ in Task { @MainActor in progress(p) } }
        return await withCheckedContinuation { c in
            let once = Once()
            PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { data, type, _, info in
                let cloud = (info?[PHImageResultIsInCloudKey] as? NSNumber)?.boolValue ?? false
                once.run {
                    guard let data else { c.resume(returning: .later(cloud && !mayDownload ? .wifi : .cloud)); return }
                    let to = RecoverFrames.scratch(type.flatMap { UTType($0)?.preferredFilenameExtension } ?? "img")
                    c.resume(returning: (try? data.write(to: to)) == nil ? .later(.space) : .here(to))
                }
            }
        }
    }

    private func video(_ a: PHAsset, edited: Bool, mayDownload: Bool, progress: @escaping @MainActor (Double) -> Void) async -> RecoverFlow.File {
        let o = PHVideoRequestOptions()
        o.version = edited ? .current : .original
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = mayDownload
        o.progressHandler = { p, _, _, _ in Task { @MainActor in progress(p) } }
        let (found, cloud): (AVAsset?, Bool) = await withCheckedContinuation { c in
            let once = Once()
            PHImageManager.default().requestAVAsset(forVideo: a, options: o) { asset, _, info in
                nonisolated(unsafe) let asset = asset
                let cloud = (info?[PHImageResultIsInCloudKey] as? NSNumber)?.boolValue ?? false
                once.run { c.resume(returning: (asset, cloud)) }
            }
        }
        guard let found else { return .later(cloud && !mayDownload ? .wifi : .cloud) }
        if let file = found as? AVURLAsset {
            // Haven may read it only while Photos lends it: a copy (which takes no room on the same disk) is ours.
            let to = RecoverFrames.scratch(file.url.pathExtension)
            let from = file.url
            let copied = await Task.detached(priority: .utility) { (try? FileManager.default.copyItem(at: from, to: to)) != nil }.value
            withExtendedLifetime(file) {}
            return copied ? .here(to) : .later(.space)
        }
        // Slow motion comes as a list of pieces.
        if let made = await RecoverFrames.export(found) { return .here(made) }
        return .later(.interrupted)
    }

    /// Photos may call back more than once.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func run(_ body: () -> Void) {
            lock.lock(); let first = !done; done = true; lock.unlock()
            if first { body() }
        }
    }
}

import AVFoundation
import CoreImage
import ImageIO
import VideoToolbox

/// Asked to stop, from another thread.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
    func set(_ v: Bool) { lock.lock(); on = v; lock.unlock() }
}

/// Scales a frame, turns it upright and brings it to SDR without the graphics chip, which iOS keeps from an app that is
/// not on the screen. What the video composition in `VideoEncoder` does, one frame at a time.
final class FrameTurner {
    let sourceFormat: OSType
    private let scale: VTPixelTransferSession
    private let rotate: VTPixelRotationSession?
    private let scaled: CVPixelBufferPool
    private let upright: CVPixelBufferPool?
    private let cap: Int?
    private var lastSlot = Int64.min

    /// nil when the clip is turned in a way that is neither upright, on its side nor upside down.
    init?(transform t: CGAffineTransform, width: Int, height: Int, hdr: Bool, cap: Int?) {
        guard let turn = Self.turn(t) else { return nil }
        self.cap = cap
        // Ten bits as long as it is HDR; the step to eight is taken together with the one to SDR.
        sourceFormat = hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var s: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s) == noErr, let s else { return nil }
        for (k, v) in [
            (kVTPixelTransferPropertyKey_ScalingMode, kVTScalingMode_Normal),
            (kVTPixelTransferPropertyKey_DownsamplingMode, kVTDownsamplingMode_Average),
            (kVTPixelTransferPropertyKey_DestinationColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTPixelTransferPropertyKey_DestinationTransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] { VTSessionSetProperty(s, key: k, value: v) }
        scale = s
        let onSide = turn.degrees % 180 != 0
        guard let first = Self.pool(onSide ? height : width, onSide ? width : height) else { return nil }
        scaled = first
        guard turn.degrees != 0 || turn.mirrored else { rotate = nil; upright = nil; return }
        var r: VTPixelRotationSession?
        guard VTPixelRotationSessionCreate(nil, &r) == noErr, let r, let second = Self.pool(width, height) else { return nil }
        let how = [0: kVTRotation_0, 90: kVTRotation_CW90, 180: kVTRotation_180, 270: kVTRotation_CCW90][turn.degrees] ?? kVTRotation_0
        VTSessionSetProperty(r, key: kVTPixelRotationPropertyKey_Rotation, value: how)
        if turn.mirrored { VTSessionSetProperty(r, key: kVTPixelRotationPropertyKey_FlipHorizontalOrientation, value: kCFBooleanTrue) }
        rotate = r; upright = second
    }

    /// Clockwise degrees, and whether it is mirrored left to right afterwards.
    static func turn(_ t: CGAffineTransform) -> (degrees: Int, mirrored: Bool)? {
        func near(_ v: CGFloat, _ w: CGFloat) -> Bool { abs(v - w) < 0.01 }
        for (d, a, b, c, e) in [(0, 1, 0, 0, 1), (90, 0, 1, -1, 0), (180, -1, 0, 0, -1), (270, 0, -1, 1, 0)] as [(Int, CGFloat, CGFloat, CGFloat, CGFloat)] {
            if near(t.a, a), near(t.b, b), near(t.c, c), near(t.d, e) { return (d, false) }
            if near(t.a, -a), near(t.b, b), near(t.c, -c), near(t.d, e) { return (d, true) }
        }
        return nil
    }

    static func isHDR(_ f: CMFormatDescription) -> Bool {
        guard let v = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String else { return false }
        return v == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
            || v == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
    }

    /// At most `cap` a second: of two frames in the same thirtieth the first goes.
    func wants(_ at: CMTime) -> Bool {
        guard let cap else { return true }
        let slot = Int64((at.seconds * Double(cap) + 0.02).rounded(.down))
        guard slot > lastSlot else { return false }
        lastSlot = slot
        return true
    }

    /// nil: iOS would not do it (now).
    func turned(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let source = CMSampleBufferGetImageBuffer(sample), var out = Self.buffer(scaled),
              VTPixelTransferSessionTransferImage(scale, from: source, to: out) == noErr else { return nil }
        if let rotate, let upright {
            guard let up = Self.buffer(upright), VTPixelRotationSessionRotateImage(rotate, out, up) == noErr else { return nil }
            out = up
        }
        for (k, v) in [(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
                       (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
                       (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)] {
            CVBufferSetAttachment(out, k, v, .shouldPropagate)
        }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sample),
                                        presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample), decodeTimeStamp: .invalid)
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: out, formatDescriptionOut: &format)
        guard let format else { return nil }
        var made: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: out, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &made)
        return made
    }

    private static func pool(_ w: Int, _ h: Int) -> CVPixelBufferPool? {
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ] as [CFString: Any] as CFDictionary, &p)
        return p
    }
    private static func buffer(_ pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var b: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
        return b
    }
}

extension VideoEncoder {
    /// Set while nothing may be compressed off screen: a frame-by-frame encode under way gives up at its next frame.
    static let stopDirect = StopFlag()

    /// `encode`, for a video that must survive being interrupted. What is finished stays in `work`, and the next call with
    /// the same folder goes on from there. nil: not finished (yet).
    ///
    /// `route` is asked before every piece, because Haven can leave the screen or come back in the middle of a video.
    ///
    /// Parts are only good together when one encoder made them alike. Two routes in one video can differ in their headers
    /// (then they can't be joined) and in color (then one sees the seam), so what is posted uses `.direct` for all of them.
    static func encodeInPieces(_ src: URL, to dst: URL, work: URL, look: VideoEncoderTargets.Look = .standard, maxDimension: CGFloat = 1920,
                               stop: StopFlag? = nil,
                               route: @escaping @Sendable () async -> EncodingRoute?,
                               progress: @escaping @Sendable (Double, Int) -> Void = { _, _ in }) async -> Encoded? {
        let fm = FileManager.default
        guard stop?.isSet != true, let seconds = try? await AVURLAsset(url: src).load(.duration).seconds, seconds.isFinite, seconds > 0,
              let bytes = (try? fm.attributesOfItem(atPath: src.path)[.size]) as? Int else { return nil }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let plans = work.appendingPathComponent("pieces.json")
        func piece(_ i: Int) -> URL { work.appendingPathComponent("piece-\(i).mp4") }
        func save(_ p: VideoPieces) { if let d = try? JSONEncoder().encode(p) { try? d.write(to: plans, options: .atomic) } }
        let ceiling = VideoEncoderTargets.ceiling(seconds: seconds, sourceBytes: bytes, look: look)
        func start(_ aim: VideoEncoderTargets.Aim, pass: Int) -> VideoPieces {
            for f in (try? fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)) ?? []
            where f.lastPathComponent.hasPrefix("piece-") { try? fm.removeItem(at: f) }
            let p = VideoPieces(sourceBytes: bytes, seconds: seconds, aim: aim, high: look == .high, pass: pass)
            save(p)
            return p
        }

        var plan: VideoPieces
        if let d = try? Data(contentsOf: plans), var kept = try? JSONDecoder().decode(VideoPieces.self, from: d),
           kept.fits(sourceBytes: bytes, seconds: seconds, high: look == .high) {
            kept.finished = kept.finished.filter { fm.fileExists(atPath: piece($0).path) }
            plan = kept
        } else {
            guard let r = await route() else { return nil }
            var aim: VideoEncoderTargets.Aim? = .steady(look, ceiling: ceiling, maxDimension: Double(maxDimension))
            if QualitySetting.works {
                aim = await tryOut(src, near: dst, look: look, seconds: seconds, ceiling: ceiling, maxDimension: Double(maxDimension), route: r, stop: stop)
            }
            guard let aim else { return nil }
            plan = start(aim, pass: 1)
        }

        var mended = 0
        while true {
            let pass = plan.pass
            while let i = plan.next {
                let cut = plan.cuts[i], sofar = plan
                let raw = work.appendingPathComponent("making-\(UUID().uuidString).mp4")
                defer { try? fm.removeItem(at: raw) }
                // A part that stood still or was cut short is worth a second try right away: the rest of them are done.
                var part: Encoded?
                for _ in 0..<2 where part == nil {
                    guard stop?.isSet != true, let r = await route() else { return nil }
                    part = await encodeOnce(src, to: raw, aim: plan.aim, look: look, seconds: seconds, only: cut, still: i == 0, route: r, stop: stop,
                                            progress: { progress(sofar.progress($0) * partsShare, pass) })
                }
                guard let made = part, stop?.isSet != true else { return nil }
                try? fm.removeItem(at: piece(i))
                guard (try? fm.moveItem(at: raw, to: piece(i))) != nil else { return nil }
                if i == 0, let still = made.poster { saveStill(still, to: work) }
                plan.finished.insert(i)
                save(plan)
            }
            // Made on two versions of Haven, or by two encoders: the few that differ are made again, not all of them.
            let odd = await oddOnes(plan.cuts.indices.map(piece))
            if !odd.isEmpty, mended < 2 {
                mended += 1
                for i in odd { try? fm.removeItem(at: piece(i)) }
                plan.finished.subtract(odd)
                save(plan)
                continue
            }
            var joined = false
            for _ in 0..<2 where !joined && stop?.isSet != true {
                joined = await join(plan.cuts.indices.map { (piece($0), plan.cuts[$0].start) }, sound: src, to: dst, stop: stop,
                                    progress: { progress(partsShare + $0 * (0.99 - partsShare), pass) })
            }
            guard joined else {
                // The parts are kept: off screen iOS may only have withheld what joining needs. Parts that never go
                // together are no use.
                guard stop?.isSet != true else { return nil }
                plan.joinsFailed = (plan.joinsFailed ?? 0) + 1
                if plan.joinsFailed ?? 0 >= 3 { _ = start(plan.aim, pass: plan.pass) } else { save(plan) }
                return nil
            }
            let got = overall(dst, seconds: seconds), keeps = size(dst) <= VideoEncoderTargets.mostBytes(seconds: seconds, look: look)
            if got <= ceiling || (keeps && plan.pass >= VideoEncoderTargets.settleFrom) { break }
            guard plan.pass < VideoEncoderTargets.maxPasses else {
                // Over the promise is a failure, not a result. Next time from the start.
                note("video made: in pieces, NOTHING under the limit, last \(plan.aim.said) \(size(dst) / 1000) KB of \(Int(seconds)) s")
                try? fm.removeItem(at: dst)
                try? fm.removeItem(at: plans)
                return nil
            }
            plan = start(plan.aim.lowered(got: got, ceiling: ceiling, look: look), pass: plan.pass + 1)
        }
        progress(1, VideoEncoderTargets.maxPasses)
        let before = await about(src), after = await about(dst)
        note("video made: \(before) → \(after), \(look), in pieces, pass \(plan.pass), \(plan.aim.said)")
        return Encoded(poster: savedStill(in: work))
    }

    /// How much of the bar the parts take; the rest is putting them together.
    static let partsShare = 0.94

    /// The parts whose headers differ from what most of them have.
    static func oddOnes(_ files: [URL]) async -> Set<Int> {
        var kinds: [Data: [Int]] = [:]
        for (i, f) in files.enumerated() {
            guard let track = try? await AVURLAsset(url: f).loadTracks(withMediaType: .video).first,
                  let d = try? await track.load(.formatDescriptions).first, let h = header(d) else { return Set(files.indices) }
            kinds[h, default: []].append(i)
        }
        guard kinds.count > 1, let most = kinds.values.max(by: { ($0.count, -$0[0]) < ($1.count, -$1[0]) }) else { return [] }
        return Set(files.indices).subtracting(most)
    }
    /// Picture size and H.264 headers, as one value to compare.
    fileprivate static func header(_ f: CMFormatDescription) -> Data? {
        let atoms = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? NSDictionary
        guard let avcC = atoms?["avcC"] as? Data else { return nil }
        let size = CMVideoFormatDescriptionGetDimensions(f)
        return Data("\(size.width)x\(size.height)".utf8) + avcC
    }

    private static func saveStill(_ image: CGImage, to work: URL) {
        let url = work.appendingPathComponent("still.jpg") as CFURL
        guard let d = CGImageDestinationCreateWithURL(url, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        CGImageDestinationFinalize(d)
    }
    private static func savedStill(in work: URL) -> CGImage? {
        guard let s = CGImageSourceCreateWithURL(work.appendingPathComponent("still.jpg") as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(s, 0, nil)
    }

    /// Put finished pieces one behind the other, untouched, and add the sound of the original. Seconds of work for the
    /// longest clip, and nothing in it needs the graphics chip.
    static func join(_ pieces: [(file: URL, start: Double)], sound src: URL, to dst: URL, stop: StopFlag? = nil,
                     progress: @escaping @Sendable (Double) -> Void = { _ in }) async -> Bool {
        try? FileManager.default.removeItem(at: dst)
        guard let feed = await PieceFeed(pieces), let writer = try? AVAssetWriter(outputURL: dst, fileType: .mp4) else { return false }
        let into = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: feed.format)
        into.expectsMediaDataInRealTime = false
        guard writer.canAdd(into) else { return false }
        writer.add(into)
        let asset = AVURLAsset(url: src)
        var audio: (reader: AVAssetReader, out: AVAssetReaderTrackOutput, into: AVAssetWriterInput)?
        if let reader = try? AVAssetReader(asset: asset), let s = await sound(of: asset, from: reader, to: writer) {
            audio = (reader, s.out, s.into)
        }
        writer.shouldOptimizeForNetworkUse = true
        if let audio { guard audio.reader.startReading() else { return false } }
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        let watch = EncodeWatch("putting the parts together", stop: stop)
        #if DEBUG
        if let hangs = testJoinHangs, hangs() { feed.hang = true }
        #endif
        let watching = watch.start(reader: audio?.reader, writer: writer)
        defer { watching.cancel() }
        async let picture: Void = feed.pour(into, watch: watch, progress: progress)
        if let audio {
            async let voice: Void = pump(audio.into, audio.out, reader: audio.reader, label: "join.audio", watch: watch)
            _ = await (picture, voice)
        } else { await picture }
        guard await !gaveUp(watch, writer) else { return false }
        guard feed.whole, audio.map({ $0.reader.status == .completed }) ?? true else { writer.cancelWriting(); return false }
        await finish(writer, watch)
        return writer.status == .completed
    }
    #if DEBUG
    /// Hosted tests: the join stands still, as on a phone that took the encoder away from under it.
    nonisolated(unsafe) static var testJoinHangs: (@Sendable () -> Bool)?
    #endif

    /// The compressed frames of all pieces in a row, each moved to its place in the whole.
    private final class PieceFeed: @unchecked Sendable {
        let format: CMFormatDescription
        private var readers: [(reader: AVAssetReader, out: AVAssetReaderTrackOutput, offset: CMTime)]
        private var i = 0
        private var failed = false
        /// Tests: gives nothing and says nothing.
        var hang = false
        var whole: Bool { !failed && i >= readers.count }

        init?(_ pieces: [(file: URL, start: Double)]) async {
            var all: [(AVAssetReader, AVAssetReaderTrackOutput, CMTime)] = [], format: CMFormatDescription?
            for p in pieces {
                let asset = AVURLAsset(url: p.file)
                guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                      let f = try? await track.load(.formatDescriptions).first,
                      let reader = try? AVAssetReader(asset: asset) else { return nil }
                // One description for the whole file: a phone that meets a second one halfway may stop there.
                if let format, header(format) == nil || header(format) != header(f) { return nil }
                format = format ?? f
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                out.alwaysCopiesSampleData = false
                guard reader.canAdd(out) else { return nil }
                reader.add(out)
                // Compressed frames come with the file's own times, and those begin a little after zero (frames are stored
                // out of order). Left in, the whole video ran behind its sound, after a black frame.
                let lead = (try? await track.load(.segments))?.first { !$0.isEmpty }?.timeMapping.source.start ?? .zero
                all.append((reader, out, CMTime(seconds: p.start, preferredTimescale: 600) - lead))
            }
            guard let format, !all.isEmpty else { return nil }
            self.format = format; readers = all
        }

        private func next() -> CMSampleBuffer? {
            while i < readers.count {
                let (reader, out, offset) = readers[i]
                if reader.status == .unknown, !reader.startReading() { failed = true; return nil }
                while let b = out.copyNextSampleBuffer() {
                    guard CMSampleBufferGetNumSamples(b) > 0 else { continue }
                    guard let moved = Self.moved(b, by: offset) else { failed = true; return nil }
                    return moved
                }
                guard reader.status == .completed else { failed = true; return nil }
                i += 1
            }
            return nil
        }

        private static func moved(_ b: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
            var n: CMItemCount = 0
            CMSampleBufferGetSampleTimingInfoArray(b, entryCount: 0, arrayToFill: nil, entriesNeededOut: &n)
            guard n > 0 else { return nil }
            var times = [CMSampleTimingInfo](repeating: .init(), count: n)
            CMSampleBufferGetSampleTimingInfoArray(b, entryCount: n, arrayToFill: &times, entriesNeededOut: nil)
            for k in times.indices {
                times[k].presentationTimeStamp = times[k].presentationTimeStamp + offset
                if times[k].decodeTimeStamp.isValid { times[k].decodeTimeStamp = times[k].decodeTimeStamp + offset }
            }
            var out: CMSampleBuffer?
            CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: b, sampleTimingEntryCount: n,
                                                  sampleTimingArray: &times, sampleBufferOut: &out)
            return out
        }

        func pour(_ input: AVAssetWriterInput, watch: EncodeWatch, progress: @escaping @Sendable (Double) -> Void) async {
            nonisolated(unsafe) let into = input
            let latch = ResumeOnce()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                watch.onEnd { latch.fire { c.resume() } }
                into.requestMediaDataWhenReady(on: DispatchQueue(label: "haven.join.video")) {
                    while !latch.done, !self.hang, into.isReadyForMoreMediaData {
                        let part = self.i
                        let went = autoreleasepool { () -> Bool in
                            guard let b = self.next() else { return false }
                            watch.beat()
                            if into.append(b) { return true }
                            self.failed = true
                            return false
                        }
                        if self.i != part { progress(Double(self.i) / Double(self.readers.count)) }
                        if !went { into.markAsFinished(); latch.fire { c.resume() }; return }
                    }
                }
            }
        }
    }
}

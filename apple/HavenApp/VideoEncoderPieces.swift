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
            let odd = MP4Join.odd(plan.cuts.indices.map(piece))
            if !odd.isEmpty, mended < 2 {
                mended += 1
                for i in odd { try? fm.removeItem(at: piece(i)) }
                plan.finished.subtract(odd)
                save(plan)
                continue
            }
            // Made long ago, as a rule. If iOS would not let us have it, all parts are kept for the next go.
            var voice = Sound.failed
            for _ in 0..<2 where voice == .failed {
                guard stop?.isSet != true, await route() != nil else { return nil }
                voice = await sound(of: src, in: work, stop: stop)
            }
            guard voice != .failed else { return nil }
            var loud: URL?
            if case .file(let f) = voice { loud = f }
            let parts = plan.cuts.indices.map { (file: piece($0), start: plan.cuts[$0].start) }, with = loud
            let joined = await Task.detached {
                MP4Join.join(parts, sound: with, to: dst, stopped: { stop?.isSet == true },
                             progress: { progress(partsShare + $0 * (0.99 - partsShare), pass) })
            }.value
            guard joined else {
                // Parts that never go together are no use, and neither is a sound that can't be read.
                if let with { try? fm.removeItem(at: with) }
                note("video: the parts did not go together")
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
        // Said from what is known: asking AVFoundation about the file could make a post that is done wait for the log.
        note("video made: \(bytes / 1000) KB → \(size(dst) / 1000) KB, \(String(format: "%.1f", seconds)) s, \(look), in pieces, pass \(plan.pass), \(plan.aim.said)")
        return Encoded(poster: savedStill(in: work))
    }

    /// How much of the bar the parts take; the rest is putting them together.
    static let partsShare = 0.94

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

    // MARK: the sound

    enum Sound: Equatable, Sendable { case none, file(URL), failed }

    /// The whole clip's sound, as we send it, in a file of its own beside the parts: made once, kept like they are.
    ///
    /// It used to be made while the parts were put together, the very last step and so nearly always off screen. There
    /// the reader stopped giving sound, and the post stood at 88% (Dec 30, 2026). Now it is made at the very beginning,
    /// when whoever picked the video is still looking.
    static func sound(of src: URL, in work: URL, stop: StopFlag? = nil) async -> Sound { await SoundMaker.shared.sound(of: src, in: work, stop: stop) }

    /// One at a time for each video, and one video after the other: thirty picked together would be thirty readers.
    private actor SoundMaker {
        static let shared = SoundMaker()
        private static let turn = PreparationTurn()
        private var making: [String: Task<Sound, Never>] = [:]

        func sound(of src: URL, in work: URL, stop: StopFlag?) async -> Sound {
            if let t = making[work.path] { return await t.value }
            let t = Task.detached { () -> Sound in
                await Self.turn.take()
                let s = await VideoEncoder.makeSound(of: src, in: work, stop: stop)
                await Self.turn.give()
                return s
            }
            making[work.path] = t
            let s = await t.value
            making[work.path] = nil
            return s
        }
    }

    private static func makeSound(of src: URL, in work: URL, stop: StopFlag?) async -> Sound {
        let fm = FileManager.default, file = work.appendingPathComponent("sound.mp4")
        if fm.fileExists(atPath: file.path) { return .file(file) }
        guard stop?.isSet != true else { return .failed }
        let asset = AVURLAsset(url: src)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio) else { return .failed }
        if tracks.isEmpty { return .none }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let raw = work.appendingPathComponent("making-\(UUID().uuidString).mp4")
        defer { try? fm.removeItem(at: raw) }
        guard let reader = try? AVAssetReader(asset: asset), let writer = try? AVAssetWriter(outputURL: raw, fileType: .mp4),
              let s = await sound(of: asset, from: reader, to: writer),
              reader.startReading(), writer.startWriting() else { return .failed }
        writer.startSession(atSourceTime: .zero)
        let watch = EncodeWatch("the sound", reader: reader, writer: writer, stop: stop)
        let watching = watch.start()
        defer { watching.cancel() }
        await pump(s.into, s.out, label: "sound", watch: watch)
        guard !watch.over else { return .failed }
        guard reader.status == .completed else {
            note("video: its sound could not be read (\((reader.error as NSError?)?.code ?? 0))")
            watch.writes.close()
            return .failed
        }
        guard await finish(writer, watch), writer.status == .completed, stop?.isSet != true,
              (try? fm.moveItem(at: raw, to: file)) != nil else { return .failed }
        return .file(file)
    }
}

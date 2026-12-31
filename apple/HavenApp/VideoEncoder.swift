import AVFoundation
import CoreImage
import VideoToolbox

/// Re-encode a video to a network-friendly H.264 MP4: at a steady quality, within a size.
///
/// Lives in its own file, free of any MediaStore/app dependency, so it can be compiled and RUN
/// standalone against a real video before it goes anywhere near the posting path. The first version
/// of this shipped unrun and deadlocked on every clip with an audio track — see `pump` below.
///
/// Why not `AVAssetExportSession`: its presets cap DIMENSIONS and then choose their own bitrate,
/// roughly 8 Mbps at 1080p. That is an archival setting applied to something meant to cross a
/// network, and it is why "auto-optimize" produced 320 MB clips. There is no API to ask a preset for
/// a quality or a bitrate, so that means driving `AVAssetWriter` directly.
enum VideoEncoder {

    /// Transparent for speech, and usually far leaner than the camera's original track.
    static let audioBitrate = VideoEncoderTargets.audioBitrate

    /// A finished video. `poster`: a still from it, taken as it went by; nil when it had no picture.
    struct Encoded: @unchecked Sendable {
        let poster: CGImage?
    }

    /// Encode `src` to `dst`. Returns nil on any failure — callers must keep a fallback path, so a
    /// video this cannot handle is still shareable rather than lost.
    ///
    /// THE LOOK IS STEADY, THE SIZE HAS A LIMIT. A clip is encoded at `VideoEncoderTargets.quality`, so a calm one comes
    /// out small and a busy one gets the bits it needs. What a clip may weigh is a promise (`mostBytes`): the result is
    /// MEASURED, and one that is over its ceiling is encoded again from the original at a rate that fits, then with a
    /// smaller picture as well (`VideoLadder`). A longer clip is first tried on a few two-second stretches, so all of it is
    /// normally encoded once. What comes back keeps the promise; anything else is nil.
    ///
    /// `look`: what everyone sends, or the finer one of Haven Plus. `progress`: 0…1 through the encode under way, and which one it is.
    /// `stopped`: Haven left the screen meanwhile, so there is no point in trying another way.
    static func encode(_ src: URL, to dst: URL, look: VideoEncoderTargets.Look = .standard, maxDimension: CGFloat = 1920, stop: StopFlag? = nil,
                       progress: @escaping @Sendable (Double, Int) -> Void = { _, _ in },
                       stopped: @escaping @Sendable () async -> Bool = { false }) async -> Encoded? {
        typealias Targets = VideoEncoderTargets
        try? FileManager.default.removeItem(at: dst)
        let seconds = await length(src), bytes = size(src)
        let ceiling = Targets.ceiling(seconds: seconds, sourceBytes: bytes, look: look)
        var first = Targets.Aim.first(look, maxDimension: Double(maxDimension)), direct = false
        if !QualitySetting.works {
            first = .steady(look, ceiling: ceiling, maxDimension: Double(maxDimension))
        } else if let tried = await tryOut(src, near: dst, look: look, seconds: seconds, ceiling: ceiling, maxDimension: Double(maxDimension), stop: stop) {
            first = tried
        } else {
            direct = true       // the usual way just failed on two seconds of it
        }
        var way: [String] = []
        let made = await VideoLadder.run(first: first, look: look, sourceBytes: bytes, direct: direct,
                                         stopped: { if stop?.isSet == true { return true }; return await stopped() },
                                         drop: { (m: (Encoded, URL)) in try? FileManager.default.removeItem(at: m.1) }) { aim, direct, pass in
            let file = dst.deletingLastPathComponent().appendingPathComponent("go-\(UUID().uuidString).mp4")
            let done = await encodeOnce(src, to: file, aim: aim, look: look, seconds: seconds, route: direct ? .direct : .composed,
                                        stop: stop, progress: { progress($0, pass) })
            let got = size(file)
            way.append(aim.said + (direct ? " direct" : "") + (done == nil ? " failed" : " \(got / 1000) KB"))
            guard let done else { try? FileManager.default.removeItem(at: file); return nil }
            if aim.bitrate == nil { QualitySetting.doubt(overall(file, seconds: seconds), look: look, seconds: seconds) }
            var lasts = seconds
            if lasts <= 0 { lasts = await length(file) }
            return VideoLadder.Go(made: (done, file), bytes: got, seconds: lasts)
        }
        let before = await about(src)
        var after = "NOTHING"
        if let made { after = await about(made.made.1) }
        note("video made: \(before) → \(after), \(look), limit \(Targets.mostBytes(seconds: seconds, look: look) / 1000) KB: \(way.joined(separator: ", "))")
        guard let made else { return nil }
        do { try FileManager.default.moveItem(at: made.made.1, to: dst) } catch { try? FileManager.default.removeItem(at: made.made.1); return nil }
        return made.made.0
    }

    #if DEBUG
    /// Tests: an encoder that gives nothing for the settings this says false to.
    nonisolated(unsafe) static var testEncoder: ((VideoEncoderTargets.Aim, EncodingRoute) -> Bool)?
    #endif
    /// Where a line per video goes: sizes, lengths and settings, no names. The app sends it to its log.
    nonisolated(unsafe) static var note: @Sendable (String) -> Void = { _ in }
    /// "50000 KB 10.0 s 3840x2160@120 hvc1"
    static func about(_ url: URL) async -> String {
        let asset = AVURLAsset(url: url), seconds = await length(url)
        guard let t = try? await asset.loadTracks(withMediaType: .video).first, let n = try? await t.load(.naturalSize) else { return "\(size(url) / 1000) KB, no picture" }
        let fps = (try? await t.load(.nominalFrameRate)) ?? 0
        let code = ((try? await t.load(.formatDescriptions))?.first).map { CMFormatDescriptionGetMediaSubType($0) } ?? 0
        let kind = String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> UInt32($0)) }, as: UTF8.self)
        return "\(size(url) / 1000) KB \(String(format: "%.1f", seconds)) s \(Int(n.width))x\(Int(n.height))@\(Int(fps.rounded())) \(kind)"
    }
    /// 0 when nobody knows.
    static func length(_ url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        if let s = try? await asset.load(.duration).seconds, s.isFinite, s > 0 { return s }
        if let t = try? await asset.loadTracks(withMediaType: .video).first, let r = try? await t.load(.timeRange), r.end.seconds.isFinite, r.end.seconds > 0 { return r.end.seconds }
        return 0
    }

    /// Does this device's encoder act on the quality setting? It was measured on Macs. One result that no scene explains and
    /// this version of Haven goes by rates here from then on.
    enum QualitySetting {
        private static let key = "haven.video.qualityIgnoredIn"
        private static var version: String { (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?" }
        static var works: Bool { UserDefaults.standard.string(forKey: key) != version }
        static func doubt(_ rate: Int, look: VideoEncoderTargets.Look, seconds: Double) {
            // A second or less is mostly its first frame, which is large.
            guard works, seconds >= 2, VideoEncoderTargets.implausible(rate, look: look) else { return }
            UserDefaults.standard.set(version, forKey: key)
            note("video made: this encoder ignores the quality setting, rates from now on")
        }
        static func forget() { UserDefaults.standard.removeObject(forKey: key) }
    }

    static func size(_ url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }
    static func overall(_ url: URL, seconds: Double) -> Int {
        seconds > 0 ? Int(Double(size(url)) * 8 / seconds) : 0
    }

    /// What our quality takes on a few short stretches of the clip, and from that how to encode all of it. A few seconds
    /// of encoding, however long the clip. nil: it could not be tried.
    static func tryOut(_ src: URL, near dst: URL, look: VideoEncoderTargets.Look, seconds: Double, ceiling: Int,
                       maxDimension: Double, route: EncodingRoute = .composed, stop: StopFlag? = nil) async -> VideoEncoderTargets.Aim? {
        let first = VideoEncoderTargets.Aim.first(look, maxDimension: maxDimension)
        let starts = VideoEncoderTargets.sampleStarts(seconds: seconds)
        guard !starts.isEmpty else { return first }
        var bits = 0.0
        for start in starts {
            let piece = dst.deletingLastPathComponent().appendingPathComponent("sample-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: piece) }
            guard await encodeOnce(src, to: piece, aim: first, look: look, seconds: seconds,
                                   only: (start, VideoEncoderTargets.sampleLength), route: route, stop: stop) != nil else { return nil }
            bits += Double(size(piece)) * 8
        }
        // A tenth more, for the stretches that were not looked at.
        let needs = Int(bits / (Double(starts.count) * VideoEncoderTargets.sampleLength) * 1.1)
        QualitySetting.doubt(needs, look: look, seconds: VideoEncoderTargets.sampleLength)
        return .within(ceiling, needs: needs, maxDimension: maxDimension, frameRate: first.frameRate, look: look)
    }

    /// One encode of the whole clip, or (`only`) of one stretch of it, without sound.
    static func encodeOnce(_ src: URL, to dst: URL, aim: VideoEncoderTargets.Aim, look: VideoEncoderTargets.Look, seconds: Double,
                           only stretch: (start: Double, length: Double)? = nil, still: Bool? = nil,
                           route: EncodingRoute = .composed, stop: StopFlag? = nil,
                           progress: @escaping @Sendable (Double) -> Void = { _ in }) async -> Encoded? {
        guard stop?.isSet != true else { return nil }
        try? FileManager.default.removeItem(at: dst)
        #if DEBUG
        if let testEncoder, !testEncoder(aim, route) { return nil }
        #endif
        let asset = AVURLAsset(url: src)
        guard let vTrack = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await vTrack.load(.naturalSize),
              let xf = try? await vTrack.load(.preferredTransform),
              let picture = try? await vTrack.load(.timeRange),
              let nominal = try? await vTrack.load(.nominalFrameRate),
              let whole = try? await asset.load(.duration),
              let reader = try? AVAssetReader(asset: asset),
              let writer = try? AVAssetWriter(outputURL: dst, fileType: .mp4)
        else { return nil }

        // Display-oriented size, fitted in the box, even dimensions (H.264 requires even).
        let shown = CGRect(origin: .zero, size: natural).applying(xf)
        let dw = abs(shown.width), dh = abs(shown.height)
        guard dw > 0, dh > 0 else { return nil }
        let fit = min(1, CGFloat(aim.maxDimension) / max(dw, dh))
        func even(_ v: CGFloat) -> CGFloat {
            let n = (v * fit).rounded(.down)
            return max(2, n - n.truncatingRemainder(dividingBy: 2))
        }
        let outW = even(dw), outH = even(dh)

        // BAKE the rotation into the pixels. Android ignores the transform tag, so a portrait iPhone
        // clip would arrive sideways; the composition renders each frame already display-oriented.
        //
        // By a plain layer instruction, which AVFoundation runs on the GPU from the decoder's own frames. It was a
        // Core Image closure called for every frame, with a trip through 32-bit RGB and back.
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: vTrack)
        layer.setTransform(xf.concatenating(CGAffineTransform(translationX: -shown.minX, y: -shown.minY))
            .concatenating(CGAffineTransform(scaleX: outW / dw, y: outH / dh)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: CMTimeMaximum(whole, picture.end))
        instruction.layerInstructions = [layer]
        let comp = AVMutableVideoComposition()
        comp.instructions = [instruction]
        comp.renderSize = CGSize(width: outW, height: outH)
        let capped = VideoEncoderTargets.capsFrameRate(nominal, at: aim.frameRate)
        comp.frameDuration = CMTime(value: 1, timescale: CMTimeScale(aim.frameRate))
        // At or under the cap every frame keeps its own time, so a slow or uneven clip gains no frames.
        if !capped { comp.sourceTrackIDForFrameTiming = vTrack.trackID }
        // SDR, ALWAYS. An iPhone records HDR (HLG / Dolby Vision) by default. Left alone, the
        // composition keeps the source's colour space, and those values squeezed into 8-bit H.264
        // with no colour tags play washed out or blown out on Android and in a browser. Naming
        // Rec. 709 here makes AVFoundation tone-map every frame down to SDR before it is encoded;
        // an SDR source passes through unchanged.
        comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        // 420v is what the encoder takes and what the decoder gives: no colour conversion on the way.
        let vOut: AVAssetReaderOutput
        var turner: FrameTurner?
        switch route {
        case .composed:
            let o = AVAssetReaderVideoCompositionOutput(
                videoTracks: [vTrack],
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
            o.videoComposition = comp
            vOut = o
        case .direct:
            let hdr = ((try? await vTrack.load(.formatDescriptions)) ?? []).contains(where: FrameTurner.isHDR)
            guard let t = FrameTurner(transform: xf, width: Int(outW), height: Int(outH), hdr: hdr, cap: capped ? aim.frameRate : nil) else { return nil }
            turner = t
            vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: t.sourceFormat,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ])
        }
        vOut.alwaysCopiesSampleData = false
        guard reader.canAdd(vOut) else { return nil }
        reader.add(vOut)
        var from = CMTime.zero, until = CMTime.positiveInfinity
        if let stretch {
            from = CMTime(seconds: stretch.start, preferredTimescale: 600)
            until = CMTime(seconds: stretch.start + stretch.length, preferredTimescale: 600)
            // Never a hair past the clip's own end: rounded up to a six-hundredth it could be, and a composition that has
            // nothing to say for the last bit fails the whole read. That was the last part of about every second clip.
            reader.timeRange = CMTimeRange(start: from, end: CMTimeMinimum(until, instruction.timeRange.end))
        }

        func settings(quality: Double?) -> [String: Any] {
            var how: [String: Any] = [
                AVVideoMaxKeyFrameIntervalKey: 2 * aim.frameRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: true,
                AVVideoExpectedSourceFrameRateKey: capped || nominal < 1 ? aim.frameRate : Int(nominal.rounded()),
            ]
            if let quality {
                // Alone: next to a rate limit VideoToolbox quietly ignores it.
                how[kVTCompressionPropertyKey_Quality as String] = quality
            } else {
                let rate = aim.bitrate ?? VideoEncoderTargets.videoRoom(VideoEncoderTargets.ceiling(seconds: seconds, look: look))
                how[AVVideoAverageBitRateKey] = rate
                // A limit on what any one second may spend. The result is measured afterwards all the same.
                how[kVTCompressionPropertyKey_DataRateLimits as String] = VideoEncoderTargets.dataRateLimits(for: rate)
            }
            return [
                AVVideoCodecKey: AVVideoCodecType.h264,          // H.264, not HEVC: Android and browsers decode it
                AVVideoWidthKey: outW,
                AVVideoHeightKey: outH,
                // Say what the pixels are, so no player has to guess (see the composition above).
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                ],
                AVVideoCompressionPropertiesKey: how,
            ]
        }
        // An encoder without constant quality gets the clip's rate instead. Asked first: setting what it can't do is a crash.
        var encoding = settings(quality: aim.bitrate == nil ? VideoEncoderTargets.quality(look) : nil)
        if aim.bitrate == nil, !writer.canApply(outputSettings: encoding, forMediaType: .video) { encoding = settings(quality: nil) }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: encoding)
        vIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn) else { return nil }
        writer.add(vIn)

        var aOut: AVAssetReaderTrackOutput?
        var aIn: AVAssetWriterInput?
        if stretch == nil, let s = await sound(of: asset, from: reader, to: writer) { aOut = s.out; aIn = s.into }

        writer.shouldOptimizeForNetworkUse = true   // moov atom first → playback starts while streaming
        func why() -> String {
            func code(_ e: Error?) -> String { (e as NSError?).map { e in "\(e.code)" + ((e.userInfo[NSUnderlyingErrorKey] as? NSError).map { "/\($0.code)" } ?? "") } ?? "-" }
            return "\(aim.said)\(turner == nil ? "" : " direct")\(stretch == nil ? "" : " sample"): reader \(reader.status.rawValue) \(code(reader.error)), writer \(writer.status.rawValue) \(code(writer.error))"
        }
        guard reader.startReading(), writer.startWriting() else { note("video encode did not start, \(why())"); return nil }
        writer.startSession(atSourceTime: from)

        // BOTH tracks are pumped CONCURRENTLY, and that is not a nicety.
        //
        // AVAssetReader interleaves its outputs from one underlying read. Draining video to
        // completion while never touching audio blocks the reader as soon as its audio buffer fills —
        // the video pump then never finishes, its continuation never resumes, and the caller hangs
        // forever. Sequential pumping is exactly that bug, and it took out recording and attaching
        // entirely for any clip with sound, which is all of them.
        // Steal the FIRST decoded video frame on its way through.
        //
        // Everything downstream needs a still, and until now it got one by handing the finished file
        // back to AVAssetImageGenerator — a SECOND full decode of a video we had just decoded. On a
        // real device that second decode is what fails: the feed's players hold the app's video
        // decode sessions, so the generator gets AVFoundation -11800 / OSStatus -12433 for a file
        // that is provably readable, playable and intact, in every generator configuration. A frame
        // we already have in hand costs nothing and cannot be refused.
        let posterSink = FirstFrame()
        let clock = ProgressClock(from: stretch?.start ?? 0, seconds: stretch?.length ?? seconds, tell: progress)
        let wantsPoster = still ?? (stretch == nil)
        // A reader that stops giving frames without failing (the decoder was taken away), or a writer that stops asking
        // for them, would leave this video, and every one waiting its turn behind it, preparing for ever.
        let watch = EncodeWatch(stretch == nil ? "the encode" : "a part", stop: stop)
        let watching = watch.start(reader: reader, writer: writer)
        defer { watching.cancel() }
        nonisolated(unsafe) let turn = turner
        let ends = until, begins = from
        async let video: Void = pump(vIn, vOut, reader: reader, label: "video", watch: watch, keep: { buf in
            // At a fixed rate the composition also draws black where the clip has sound and no picture.
            let at = CMSampleBufferGetPresentationTimeStamp(buf)
            guard at >= picture.start && at < picture.end && at >= begins && at < ends else { return false }
            return turn?.wants(at) ?? true
        }, change: { buf in
            guard let turn else { return buf }
            // Asked to stop: a piece that is not finished is worth nothing, and iOS counts the seconds.
            return stopDirect.isSet ? nil : turn.turned(buf)
        }) { buf in
            if wantsPoster { posterSink.offer(buf, graphics: turn == nil) }
            clock.saw(CMSampleBufferGetPresentationTimeStamp(buf).seconds)
        }
        if let aIn, let aOut {
            async let audio: Void = pump(aIn, aOut, reader: reader, label: "audio", watch: watch)
            _ = await (video, audio)
        } else {
            await video
        }

        guard await !gaveUp(watch, writer) else { note("video encode stood still, \(why()), \(clock.frames) frames"); return nil }
        guard reader.status == .completed || (reader.status == .reading && writer.status == .writing) else {
            note("video encode stopped, \(why()), \(clock.frames) frames")
            writer.cancelWriting(); return nil
        }
        await finish(writer, watch)
        if writer.status != .completed { note("video encode did not finish, \(why()), \(clock.frames) frames") }
        // Handed back with ITS video. It was kept in one place for all encodes, so two at a time could swap stills.
        return writer.status == .completed ? Encoded(poster: posterSink.image) : nil
    }

    /// The clip's sound, on its way from `reader` to `writer`. nil: it has none.
    static func sound(of asset: AVURLAsset, from reader: AVAssetReader,
                      to writer: AVAssetWriter) async -> (out: AVAssetReaderTrackOutput, into: AVAssetWriterInput)? {
        guard let track = (try? await asset.loadTracks(withMediaType: .audio))?.first else { return nil }
        let o = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        o.alwaysCopiesSampleData = false
        let i = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 2,
            AVSampleRateKey: 44_100,
            AVEncoderBitRateKey: audioBitrate,
        ])
        i.expectsMediaDataInRealTime = false
        guard reader.canAdd(o), writer.canAdd(i) else { return nil }
        reader.add(o); writer.add(i)
        return (o, i)
    }

    /// Turns each frame's own time into "how far through", told to the screen once per whole percent.
    private final class ProgressClock: @unchecked Sendable {
        private let lock = NSLock()
        private var shown = -1
        private var counted = 0
        /// Pictures seen so far, for the log when an encode does not finish.
        var frames: Int { lock.lock(); defer { lock.unlock() }; return counted }
        private let from: Double, seconds: Double
        private let tell: @Sendable (Double) -> Void
        init(from: Double = 0, seconds: Double, tell: @escaping @Sendable (Double) -> Void) {
            self.from = from; self.seconds = seconds; self.tell = tell
        }

        func saw(_ time: Double) {
            lock.lock(); counted += 1; lock.unlock()
            guard seconds > 0, time.isFinite else { return }
            let done = min(1, max(0, (time - from) / seconds))
            lock.lock()
            let percent = Int(done * 100)
            let news = percent > shown
            if news { shown = percent }
            lock.unlock()
            guard news else { return }
            tell(done)
        }
    }

    /// Keeps the first frame that comes past, converted once. The pump calls this for every sample;
    /// all but the first are a single atomic check.
    private final class FirstFrame: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false
        private var _image: CGImage?
        var image: CGImage? { lock.lock(); defer { lock.unlock() }; return _image }

        func offer(_ buf: CMSampleBuffer, graphics: Bool = true) {
            lock.lock()
            if taken { lock.unlock(); return }
            taken = true
            lock.unlock()
            guard let px = CMSampleBufferGetImageBuffer(buf) else { return }
            if !graphics {
                var cg: CGImage?
                VTCreateCGImageFromCVPixelBuffer(px, options: nil, imageOut: &cg)
                lock.lock(); _image = cg; lock.unlock()
                return
            }
            let ci = CIImage(cvPixelBuffer: px)
            let ctx = CIContext(options: [.useSoftwareRenderer: false])
            guard let cg = ctx.createCGImage(ci, from: ci.extent) else { return }
            lock.lock(); _image = cg; lock.unlock()
        }
    }

    /// Target for audio-only files. Speech-friendly and a fraction of an uncompressed source.
    static let standaloneAudioBitrate = VideoEncoderTargets.standaloneAudioBitrate

    /// Re-encode an audio FILE to AAC in an .m4a.
    ///
    /// `addAudio` was a straight `copyItem` — whatever the recorder or the sender's file happened to
    /// be, shipped verbatim. Fine for an in-app voice note (already AAC) and terrible for anything
    /// shared in: WAV/AIFF/ALAC are uncompressed or losslessly compressed, so a few minutes is tens of
    /// megabytes for speech nobody needs at that fidelity.
    ///
    /// Single track, so unlike the video path there is no second output to interleave with and the
    /// deadlock that bug had cannot arise. Channel count is PRESERVED (capped at stereo) — forcing a
    /// mono voice note to stereo would double it for nothing.
    static func encodeAudio(_ src: URL, to dst: URL) async -> Bool {
        try? FileManager.default.removeItem(at: dst)
        let asset = AVURLAsset(url: src)
        guard let track = (try? await asset.loadTracks(withMediaType: .audio))?.first,
              let reader = try? AVAssetReader(asset: asset),
              let writer = try? AVAssetWriter(outputURL: dst, fileType: .m4a)
        else { return false }

        var channels = 2
        if let desc = (try? await track.load(.formatDescriptions))?.first,
           let basic = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
            channels = min(2, max(1, Int(basic.pointee.mChannelsPerFrame)))
        }

        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        out.alwaysCopiesSampleData = false
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: channels,
            AVSampleRateKey: 44_100,
            AVEncoderBitRateKey: standaloneAudioBitrate,
        ])
        input.expectsMediaDataInRealTime = false
        guard reader.canAdd(out), writer.canAdd(input) else { return false }
        reader.add(out); writer.add(input)

        writer.shouldOptimizeForNetworkUse = true
        guard reader.startReading(), writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        let watch = EncodeWatch("the sound")
        let watching = watch.start(reader: reader, writer: writer)
        defer { watching.cancel() }
        await pump(input, out, reader: reader, label: "audio-only", watch: watch)
        guard await !gaveUp(watch, writer) else { return false }
        guard reader.status != .failed else { writer.cancelWriting(); return false }
        await finish(writer, watch)
        return writer.status == .completed
    }

    /// Feed one writer input from one reader output until it runs dry.
    ///
    /// `requestMediaDataWhenReady` re-invokes its block whenever the input drains, so the block can
    /// run many times; the continuation must be resumed exactly ONCE or the task traps. Hence the
    /// lock-guarded latch rather than a bare `c.resume()`.
    /// `change`: what goes in instead of what came out; nil gives the whole encode up.
    /// `watch`: told of every sample, and what ends the wait when no more come or nobody asks for them.
    static func pump(_ input: AVAssetWriterInput,
                             _ output: AVAssetReaderOutput,
                             reader: AVAssetReader,
                             label: String,
                             watch: EncodeWatch,
                             keep: @escaping (CMSampleBuffer) -> Bool = { _ in true },
                             change: @escaping (CMSampleBuffer) -> CMSampleBuffer? = { $0 },
                             onSample: ((CMSampleBuffer) -> Void)? = nil) async {
        let latch = ResumeOnce()
        // AVFoundation writer/reader types are not Sendable; the pump queue is exclusive to this
        // call and the latch ensures a single resume — treat them as serialized ownership.
        nonisolated(unsafe) let inRef = input
        nonisolated(unsafe) let outRef = output
        nonisolated(unsafe) let readerRef = reader
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            watch.onEnd { latch.fire { c.resume() } }
            inRef.requestMediaDataWhenReady(on: DispatchQueue(label: "haven.encode.\(label)")) {
                while !latch.done, inRef.isReadyForMoreMediaData {
                    guard readerRef.status == .reading, let buf = outRef.copyNextSampleBuffer() else {
                        inRef.markAsFinished()
                        latch.fire { c.resume() }
                        return
                    }
                    watch.beat()
                    guard keep(buf), !latch.done else { continue }
                    let went = autoreleasepool { () -> Bool in
                        guard let out = change(buf) else { readerRef.cancelReading(); return false }
                        onSample?(out)
                        return inRef.append(out)
                    }
                    if !went {
                        inRef.markAsFinished()
                        latch.fire { c.resume() }
                        return
                    }
                }
                // Input full: return and wait to be called again. Deliberately no resume here.
            }
        }
    }

    /// The job was given up while its samples were on their way. What is on its way still lands: a writer must not be
    /// cancelled from under a sample.
    static func gaveUp(_ watch: EncodeWatch, _ writer: AVAssetWriter) async -> Bool {
        guard watch.over else { return false }
        try? await Task.sleep(nanoseconds: 200_000_000)
        if writer.status == .writing { writer.cancelWriting() }
        return true
    }
    /// `finishWriting`, which on a phone that took the encoder away may never come back either.
    static func finish(_ writer: AVAssetWriter, _ watch: EncodeWatch) async {
        watch.beat()
        nonisolated(unsafe) let writer = writer
        let latch = ResumeOnce()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            watch.onEnd { latch.fire { c.resume() } }
            writer.finishWriting { latch.fire { c.resume() } }
        }
        if writer.status == .writing { writer.cancelWriting() }
    }

    /// One-shot latch. `requestMediaDataWhenReady`'s block is re-entrant across queues, so a plain
    /// Bool would race and a double resume is a crash, not a warning.
    final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        var done: Bool { lock.lock(); defer { lock.unlock() }; return fired }
        func fire(_ body: () -> Void) {
            lock.lock()
            let first = !fired
            fired = true
            lock.unlock()
            if first { body() }
        }
    }
}

import AVFoundation
import CoreImage
import VideoToolbox

/// Re-encode a video to a network-friendly H.264 MP4 at an EXPLICIT bitrate.
///
/// Lives in its own file, free of any MediaStore/app dependency, so it can be compiled and RUN
/// standalone against a real video before it goes anywhere near the posting path. The first version
/// of this shipped unrun and deadlocked on every clip with an audio track — see `pump` below.
///
/// Why not `AVAssetExportSession`: its presets cap DIMENSIONS and then choose their own bitrate,
/// roughly 8 Mbps at 1080p. That is an archival setting applied to something meant to cross a
/// network, and it is why "auto-optimize" produced 320 MB clips. There is no API to ask a preset for
/// a bitrate, so targeting a size means driving `AVAssetWriter` directly.
enum VideoEncoder {

    /// See `VideoEncoderTargets.videoBitrate` for the size this buys.
    static let videoBitrate = VideoEncoderTargets.videoBitrate
    /// Transparent for speech, and usually far leaner than the camera's original track.
    static let audioBitrate = VideoEncoderTargets.audioBitrate

    /// Encode `src` to `dst`. Returns false on any failure — callers must keep a fallback path, so a
    /// video this cannot handle is still shareable rather than lost.
    ///
    /// THE SIZE IS A PROMISE, NOT A REQUEST. An encoder treats its bitrate as something to aim
    /// for, and on busy footage it misses by a wide margin (measured: 9.9 Mbps against 2.4 on six
    /// seconds of moving 4K HDR; 6.2 with the rate limit set). So the result is MEASURED, and a
    /// file over `VideoEncoderTargets.overallCeiling` is encoded again with the aim lowered by as
    /// much as it overshot, and at 720p if that is still not enough. What comes back is under the
    /// ceiling, or is the smallest of the attempts.
    static func encode(_ src: URL, to dst: URL, maxDimension: CGFloat = 1920) async -> Bool {
        let seconds = (try? await AVURLAsset(url: src).load(.duration).seconds) ?? 0
        func overall(_ url: URL) -> Int {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return seconds > 0 ? Int(Double(bytes) * 8 / seconds) : 0
        }
        defer { Task { @MainActor in MediaProcessing.shared.report(nil) } }
        guard await encodeOnce(src, to: dst, maxDimension: maxDimension, bitrate: videoBitrate, seconds: seconds, pass: 1) else { return false }
        var aim = videoBitrate
        var dimension = maxDimension
        for attempt in 1...3 {
            let got = overall(dst)
            guard got > VideoEncoderTargets.overallCeiling else { break }
            // Lower the aim in proportion to the miss, with a little to spare; the last attempt
            // also gives up resolution, which is what a clip this busy actually needs.
            aim = max(300_000, Int(Double(aim) * Double(videoBitrate) / Double(got) * 0.9))
            if attempt == 3 { dimension = min(dimension, 1280) }
            let retry = dst.deletingLastPathComponent().appendingPathComponent("retry-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: retry) }
            let poster = lastPoster
            guard await encodeOnce(src, to: retry, maxDimension: dimension, bitrate: aim, seconds: seconds, pass: attempt + 1),
                  overall(retry) < got else {
                lastPoster = poster
                break
            }
            try? FileManager.default.removeItem(at: dst)
            guard (try? FileManager.default.moveItem(at: retry, to: dst)) != nil else { return false }
        }
        return true
    }

    private static func encodeOnce(_ src: URL, to dst: URL, maxDimension: CGFloat, bitrate: Int,
                                   seconds: Double, pass: Int) async -> Bool {
        try? FileManager.default.removeItem(at: dst)
        let asset = AVURLAsset(url: src)
        guard let vTrack = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await vTrack.load(.naturalSize),
              let xf = try? await vTrack.load(.preferredTransform),
              let reader = try? AVAssetReader(asset: asset),
              let writer = try? AVAssetWriter(outputURL: dst, fileType: .mp4)
        else { return false }

        // Display-oriented size, fitted in the box, even dimensions (H.264 requires even).
        let disp = natural.applying(xf)
        let dw = abs(disp.width), dh = abs(disp.height)
        guard dw > 0, dh > 0 else { return false }
        let fit = min(1, maxDimension / max(dw, dh))
        func even(_ v: CGFloat) -> CGFloat {
            let n = (v * fit).rounded(.down)
            return max(2, n - n.truncatingRemainder(dividingBy: 2))
        }
        let outW = even(dw), outH = even(dh)

        // BAKE the rotation into the pixels. Android ignores the transform tag, so a portrait iPhone
        // clip would arrive sideways; the composition renders each frame already display-oriented.
        let comp = AVMutableVideoComposition(asset: asset) { request in
            let img = request.sourceImage
            let s = min(outW / img.extent.width, outH / img.extent.height)
            request.finish(with: img.transformed(by: CGAffineTransform(scaleX: s, y: s)), context: nil)
        }
        comp.renderSize = CGSize(width: outW, height: outH)
        // SDR, ALWAYS. An iPhone records HDR (HLG / Dolby Vision) by default. Left alone, the
        // composition keeps the source's colour space, and those values squeezed into 8-bit H.264
        // with no colour tags play washed out or blown out on Android and in a browser. Naming
        // Rec. 709 here makes AVFoundation tone-map every frame down to SDR before it is encoded;
        // an SDR source passes through unchanged.
        comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let vTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard !vTracks.isEmpty else { return false }
        let vOut = AVAssetReaderVideoCompositionOutput(
            videoTracks: vTracks,
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        vOut.videoComposition = comp
        vOut.alwaysCopiesSampleData = false
        guard reader.canAdd(vOut) else { return false }
        reader.add(vOut)

        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,          // H.264, not HEVC — Android decodes it
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            // Say what the pixels are, so no player has to guess (see the composition above).
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,            // the whole point: an explicit rate
                // A limit on what any few seconds may spend. It helps, and it is not enough by
                // itself (see `encode`): the result is measured afterwards.
                kVTCompressionPropertyKey_DataRateLimits as String: VideoEncoderTargets.dataRateLimits(for: bitrate),
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: true,
            ],
        ])
        vIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn) else { return false }
        writer.add(vIn)

        var aOut: AVAssetReaderTrackOutput?
        var aIn: AVAssetWriterInput?
        if let aTrack = (try? await asset.loadTracks(withMediaType: .audio))?.first {
            let o = AVAssetReaderTrackOutput(track: aTrack, outputSettings: [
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
            if reader.canAdd(o), writer.canAdd(i) { reader.add(o); writer.add(i); aOut = o; aIn = i }
        }

        writer.shouldOptimizeForNetworkUse = true   // moov atom first → playback starts while streaming
        guard reader.startReading(), writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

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
        let clock = ProgressClock(seconds: seconds, pass: pass)
        async let video: Void = pump(vIn, vOut, reader: reader, label: "video") { buf in
            posterSink.offer(buf)
            clock.saw(CMSampleBufferGetPresentationTimeStamp(buf).seconds)
        }
        if let aIn, let aOut {
            async let audio: Void = pump(aIn, aOut, reader: reader, label: "audio")
            _ = await (video, audio)
        } else {
            await video
        }

        guard reader.status != .failed else { writer.cancelWriting(); return false }
        await writer.finishWriting()
        lastPoster = posterSink.image
        return writer.status == .completed
    }

    /// The still captured from the most recent [encode] — read it immediately after, before another
    /// encode starts. Nil when the source had no decodable video frame at all.
    nonisolated(unsafe) private(set) static var lastPoster: PlatformImage?

    /// Turns each frame's own time into "how far through", told to the screen once per whole percent.
    private final class ProgressClock: @unchecked Sendable {
        private let lock = NSLock()
        private var shown = -1
        private let seconds: Double
        private let pass: Int
        init(seconds: Double, pass: Int) { self.seconds = seconds; self.pass = pass }

        func saw(_ time: Double) {
            guard seconds > 0, time.isFinite else { return }
            let done = min(1, max(0, time / seconds))
            lock.lock()
            let percent = Int(done * 100)
            let news = percent > shown
            if news { shown = percent }
            lock.unlock()
            guard news else { return }
            let pass = pass
            Task { @MainActor in MediaProcessing.shared.report(done, pass: pass) }
        }
    }

    /// Keeps the first frame that comes past, converted once. The pump calls this for every sample;
    /// all but the first are a single atomic check.
    private final class FirstFrame: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false
        private var _image: PlatformImage?
        var image: PlatformImage? { lock.lock(); defer { lock.unlock() }; return _image }

        func offer(_ buf: CMSampleBuffer) {
            lock.lock()
            if taken { lock.unlock(); return }
            taken = true
            lock.unlock()
            guard let px = CMSampleBufferGetImageBuffer(buf) else { return }
            let ci = CIImage(cvPixelBuffer: px)
            let ctx = CIContext(options: [.useSoftwareRenderer: false])
            guard let cg = ctx.createCGImage(ci, from: ci.extent) else { return }
            lock.lock(); _image = PlatformImage(cgImage: cg); lock.unlock()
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
        await pump(input, out, reader: reader, label: "audio-only")
        guard reader.status != .failed else { writer.cancelWriting(); return false }
        await writer.finishWriting()
        return writer.status == .completed
    }

    /// Feed one writer input from one reader output until it runs dry.
    ///
    /// `requestMediaDataWhenReady` re-invokes its block whenever the input drains, so the block can
    /// run many times; the continuation must be resumed exactly ONCE or the task traps. Hence the
    /// lock-guarded latch rather than a bare `c.resume()`.
    private static func pump(_ input: AVAssetWriterInput,
                             _ output: AVAssetReaderOutput,
                             reader: AVAssetReader,
                             label: String,
                             onSample: ((CMSampleBuffer) -> Void)? = nil) async {
        let latch = ResumeOnce()
        // AVFoundation writer/reader types are not Sendable; the pump queue is exclusive to this
        // call and the latch ensures a single resume — treat them as serialized ownership.
        nonisolated(unsafe) let inRef = input
        nonisolated(unsafe) let outRef = output
        nonisolated(unsafe) let readerRef = reader
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            inRef.requestMediaDataWhenReady(on: DispatchQueue(label: "haven.encode.\(label)")) {
                while inRef.isReadyForMoreMediaData {
                    guard readerRef.status == .reading, let buf = outRef.copyNextSampleBuffer() else {
                        inRef.markAsFinished()
                        latch.fire { c.resume() }
                        return
                    }
                    onSample?(buf)
                    if !inRef.append(buf) {
                        inRef.markAsFinished()
                        latch.fire { c.resume() }
                        return
                    }
                }
                // Input full: return and wait to be called again. Deliberately no resume here.
            }
        }
    }

    /// One-shot latch. `requestMediaDataWhenReady`'s block is re-entrant across queues, so a plain
    /// Bool would race and a double resume is a crash, not a warning.
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func fire(_ body: () -> Void) {
            lock.lock()
            let first = !fired
            fired = true
            lock.unlock()
            if first { body() }
        }
    }
}

import XCTest
import AVFoundation
import AppKit
@testable import HavenUITestHost

/// Video, audio and filter pipelines of MediaStore against small clips generated on the fly.
@MainActor
final class MediaVideoTests: XCTestCase {
    private var scratch: [URL] = []
    override func tearDown() async throws {
        for u in scratch { try? FileManager.default.removeItem(at: u) }
        scratch.removeAll()
    }

    /// An H.264 clip whose frames are `spacing` seconds apart (so a long duration costs few frames).
    private func makeClip(frames: Int = 12, spacing: Double = 0.1, size: CGSize = CGSize(width: 96, height: 64)) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clip-\(UUID().uuidString).mp4")
        scratch.append(url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)])
        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { await Task.yield() }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32ARGB, nil, &pb)
            let buf = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buf, [])
            if let base = CVPixelBufferGetBaseAddress(buf) { memset(base, Int32(0x30 + (i * 11) % 0xA0), CVPixelBufferGetDataSize(buf)) }
            CVPixelBufferUnlockBaseAddress(buf, [])
            adaptor.append(buf, withPresentationTime: CMTime(seconds: Double(i) * spacing, preferredTimescale: 600))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func makeAudio() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID().uuidString).wav")
        scratch.append(url)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 22_050, channels: 1, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050))
        buffer.frameLength = 22_050
        let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
        for i in 0..<22_050 { samples[i] = Int16(truncatingIfNeeded: Int(8_000 * sin(Double(i) * 0.05))) }
        try file.write(from: buffer)
        return url
    }

    func testAShortClipIsEncodedWithAPosterAndContentAddressed() async throws {
        let store = MediaStore.shared
        let clip = try await makeClip()
        let prepared = await store.prepareVideo(url: clip, alsoOriginal: false)
        XCTAssertFalse(prepared.isEmpty)
        XCTAssertTrue(prepared.videoRef.hasPrefix("vid_"))
        XCTAssertTrue(MediaStore.isVerifiable(prepared.videoRef))
        XCTAssertTrue(store.hasLocalFile(prepared.videoRef))
        let bytes = try XCTUnwrap(store.rawBytes(prepared.videoRef))
        XCTAssertTrue(MediaStore.verify(prepared.videoRef, bytes), "the ref is the digest of the shipped bytes")
        XCTAssertNotNil(prepared.posterRef, "a still rides with every video")
        XCTAssertTrue(prepared.mediaRefs.contains(prepared.videoRef))
        XCTAssertEqual(store.item(prepared.videoRef)?.kind, .video)
        XCTAssertNotNil(store.ensurePosterImage(for: prepared.videoRef))
        let hevc = await MediaStore.isHEVC(clip)
        XCTAssertFalse(hevc)
        XCTAssertNotNil(MediaStore.poster(for: clip))
        let again = await MediaStore.posterAsync(for: clip)
        XCTAssertNotNil(again)
        store.delete(prepared.videoRef)
        if let p = prepared.posterRef { store.delete(p) }
    }

    /// Dec 29, 2026: 60 frames a second were compressed as they came.
    func testAFastClipComesOutAtThirtyFramesTurnedUprightWithItsOwnStill() async throws {
        let fast = try await makeClip(frames: 90, spacing: 1.0 / 60, size: CGSize(width: 160, height: 96))
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("out-\(UUID().uuidString).mp4")
        scratch.append(out)
        let done = await VideoEncoder.encode(fast, to: out)
        XCTAssertNotNil(done?.poster)
        let asset = AVURLAsset(url: out)
        let track = try await asset.loadTracks(withMediaType: .video).first
        let rate = try await XCTUnwrap(track).load(.nominalFrameRate)
        XCTAssertEqual(rate, 30, accuracy: 1.5)
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(seconds, 1.5, accuracy: 0.1, "same length")
        let slow = try await makeClip(frames: 12, spacing: 0.1)
        let kept = await VideoEncoder.encode(slow, to: out)
        XCTAssertNotNil(kept)
        let again = try await AVURLAsset(url: out).loadTracks(withMediaType: .video).first
        let slowRate = try await XCTUnwrap(again).load(.nominalFrameRate)
        XCTAssertLessThan(slowRate, 12, "a slow clip gains no frames")
    }

    /// Several at once: one is compressed at a time, each keeps its own still, and the bar never goes back.
    func testSeveralVideosAtOnceShareOneSteadyBar() async throws {
        var clips: [URL] = []
        for i in 0..<3 { clips.append(try await makeClip(frames: 30 + i, spacing: 0.05)) }
        var seen: [Double] = []
        let watch = MediaProcessing.shared.$videos.sink { v in if v.busy { seen.append(v.fraction) } }
        defer { watch.cancel() }
        MediaProcessing.shared.announce(videos: clips.count)
        let done = await withTaskGroup(of: MediaStore.PreparedVideo.self) { g in
            for c in clips { g.addTask { await MediaStore.shared.prepareVideo(url: c, alsoOriginal: false) } }
            var out: [MediaStore.PreparedVideo] = []
            for await p in g { out.append(p) }
            return out
        }
        XCTAssertEqual(Set(done.map(\.videoRef)).count, 3)
        XCTAssertTrue(done.allSatisfy { !$0.isEmpty && $0.posterRef != nil })
        XCTAssertEqual(seen, seen.sorted(), "never jumps back")
        XCTAssertGreaterThan(seen.count, 3)
        XCTAssertFalse(MediaProcessing.shared.isBusy)
        for p in done { MediaStore.shared.delete(p.videoRef); if let s = p.posterRef { MediaStore.shared.delete(s) } }
    }

    /// Large enough to matter: over 8 MB, and far above our bitrate.
    private func largeClip() async throws -> URL {
        let clip = try await makeClip(frames: 10)
        let padding = try FileHandle(forWritingTo: clip)
        try padding.seekToEnd()
        let size = 12_000_000
        try padding.write(contentsOf: withUnsafeBytes(of: UInt32(size).bigEndian) { Data($0) } + Data("free".utf8) + Data(count: size - 8))
        try padding.close()
        return clip
    }

    /// Nobody should have to find "Re-optimize" in Settings: a video that went out at full size is made small by itself,
    /// its post keeps everything else, and the old file stays where it is.
    func testAVideoThatWentOutAtFullSizeIsMadeSmallByItself() async throws {
        let store = await Harness.feed(), media = MediaStore.shared
        store.setActiveCircle("default")
        let data = try Data(contentsOf: try await largeClip())
        let big = MediaStore.contentRef(.video, data)
        XCTAssertTrue(media.store(big, data))
        let body = "went out large \(UUID().uuidString.prefix(6))"
        let posted = await store.postNow(body, media: [big])
        let id = try XCTUnwrap(posted)
        let reopt = MediaReoptimizer.shared
        let found = await reopt.fullSizeByMistake()
        let candidate = try XCTUnwrap(found.first { $0.ref == big })
        await reopt.run(only: [candidate])
        await Harness.until(store, "the post has a smaller video") {
            store.feedItems.first { $0.id == id }.map { !$0.media.contains(big) } == true
        }
        let item = try XCTUnwrap(store.feedItems.first { $0.id == id })
        XCTAssertEqual(item.body, body)
        let small = try XCTUnwrap(MediaVariants.displayRefs(item.media).first)
        XCTAssertLessThan(try XCTUnwrap(media.rawBytes(small)).count, 1_000_000)
        XCTAssertNotNil(MediaVariants.poster(for: small, in: item.media), "with a still")
        XCTAssertEqual(media.rawBytes(big), data, "the old file is untouched")
        let after = await reopt.fullSizeByMistake()
        XCTAssertFalse(after.contains { $0.ref == big || $0.ref == small }, "done once")
        media.delete(small); media.delete(big)
    }

    /// Dec 30, 2026: when compressing failed, the camera file went out at twenty times the size and nobody was told.
    func testAVideoThatCannotBeMadeSmallerIsNotSentWithoutAsking() async throws {
        let store = MediaStore.shared
        let clip = try await largeClip()
        var tries = 0, answers: [VideoShrink.Answer] = [.leaveOut], sizes: [Int] = []
        MediaStore.testEncoder = { tries += 1; return false }
        let ask = MediaStore.askAboutFullSize
        MediaStore.askAboutFullSize = { sizes.append($0); return answers.removeFirst() }
        defer { MediaStore.testEncoder = nil; MediaStore.askAboutFullSize = ask }

        let left = await store.prepareVideo(url: clip, alsoOriginal: false)
        XCTAssertTrue(left.isEmpty, "left out when the person says so")
        XCTAssertEqual(tries, 2)
        XCTAssertGreaterThan(try XCTUnwrap(sizes.first), 12_000_000)

        answers = [.tryAgain, .fullSize]
        let full = await store.prepareVideo(url: clip, alsoOriginal: false)
        XCTAssertFalse(full.isEmpty, "sent at full size once they chose it")
        XCTAssertEqual(tries, 6)
        XCTAssertTrue(answers.isEmpty)
        store.delete(full.videoRef)

        // The encoder is back on the second go: nobody is asked.
        tries = 0
        MediaStore.testEncoder = { tries += 1; return tries > 1 }
        let small = await store.prepareVideo(url: clip, alsoOriginal: false)
        XCTAssertFalse(small.isEmpty)
        XCTAssertLessThan(try XCTUnwrap(store.rawBytes(small.videoRef)).count, 1_000_000)
        XCTAssertEqual(sizes.count, 3)
        store.delete(small.videoRef)
        for p in [full.posterRef, small.posterRef].compactMap({ $0 }) { store.delete(p) }
    }

    /// Grain at 120 frames a second, about as hard to compress as a clip can be.
    private func grain(seconds: Double = 2.5, size: CGSize = CGSize(width: 1280, height: 720)) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("grain-\(UUID().uuidString).mov")
        scratch.append(url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 90_000_000, AVVideoExpectedSourceFrameRateKey: 120]])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let stride = Int(size.width) * 4, noise = [UInt8](unsafeUninitializedCapacity: stride * (Int(size.height) + 997)) { b, n in
            arc4random_buf(b.baseAddress!, b.count); n = b.count
        }
        for i in 0..<Int(seconds * 120) {
            while !input.isReadyForMoreMediaData { await Task.yield() }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &pb)
            let buf = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buf, [])
            if let base = CVPixelBufferGetBaseAddress(buf) {
                let row = CVPixelBufferGetBytesPerRow(buf)
                noise.withUnsafeBytes { n in for y in 0..<Int(size.height) { memcpy(base + y * row, n.baseAddress! + (y + i * 131 % 997) * stride, stride) } }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            adaptor.append(buf, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 120))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    /// Dec 30, 2026: when our encoder gave nothing, the system's export was used however large it came out.
    func testNoVideoIsEverLargerThanItsLimit() async throws {
        typealias Targets = VideoEncoderTargets
        let store = MediaStore.shared, clip = try await grain()
        final class Lines: @unchecked Sendable { var all: [String] = []; let lock = NSLock(); func add(_ s: String) { lock.withLock { all.append(s) } } }
        let log = Lines()
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("out-\(UUID().uuidString).mp4")
        scratch.append(out)
        defer { VideoEncoder.testEncoder = nil; VideoEncoder.note = { _ in }; VideoEncoder.QualitySetting.forget() }
        let limit = Targets.mostBytes(seconds: 2.5)
        XCTAssertGreaterThan(VideoEncoder.size(clip), limit * 4)

        // Our encoder, with every setting working, with only a rate, only without the graphics chip, and by a rate from the start.
        let encoders: [((Targets.Aim, EncodingRoute) -> Bool)?] = [nil, { a, _ in a.bitrate != nil }, { _, r in r == .direct }]
        for (i, encoder) in encoders.enumerated() {
            VideoEncoder.testEncoder = encoder
            VideoEncoder.note = { log.add($0) }
            let done = await VideoEncoder.encode(clip, to: out)
            XCTAssertNotNil(done, "\(i)")
            XCTAssertLessThanOrEqual(VideoEncoder.size(out), limit, "\(i)"); XCTAssertGreaterThan(VideoEncoder.size(out), 100_000)
            let track = try await AVURLAsset(url: out).loadTracks(withMediaType: .video).first
            let rate = try await XCTUnwrap(track).load(.nominalFrameRate)
            XCTAssertEqual(rate, 30, accuracy: 2)
            VideoEncoder.QualitySetting.forget()
        }
        VideoEncoder.testEncoder = nil
        VideoEncoder.QualitySetting.doubt(90_000_000, look: .standard, seconds: 2)
        XCTAssertFalse(VideoEncoder.QualitySetting.works)
        let steady = await VideoEncoder.encode(clip, to: out)
        XCTAssertNotNil(steady); XCTAssertLessThanOrEqual(VideoEncoder.size(out), limit)
        let lines = log.all, made = lines.filter { $0.hasPrefix("video made: ") && $0.contains("→") }
        XCTAssertEqual(made.count, 4, "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains(clip.lastPathComponent) || $0.contains("/var") }, "no names")

        // Our encoder gives nothing: what the system's export makes keeps to the limit too, or it isn't used.
        VideoEncoder.testEncoder = { _, _ in false }
        for kept in [true, false] {
            let p = await store.prepareVideo(url: clip, forceOptimize: true, quiet: true, orNothing: kept)
            print("SIZE system export: \(p.isEmpty ? 0 : store.rawBytes(p.videoRef)?.count ?? 0) of \(limit)")
            if kept, !p.isEmpty { XCTAssertLessThanOrEqual(try XCTUnwrap(store.rawBytes(p.videoRef)).count, limit) }
            if !p.isEmpty { store.delete(p.videoRef); if let s = p.posterRef { store.delete(s) } }
        }
        print("SIZE lines: \(lines.joined(separator: " | "))")
    }

    /// Story slides and muted copies are the system's exports as well.
    func testASlideAndAMutedCopyKeepToTheLimit() async throws {
        let store = MediaStore.shared, clip = try await grain()
        let big = store.importTrimmed(clip)
        let muted = await store.muteVideo(big)
        let m = try XCTUnwrap(muted)
        print("SIZE muted: \(VideoEncoder.size(clip)) → \(store.rawBytes(m)?.count ?? 0)")
        XCTAssertLessThanOrEqual(try XCTUnwrap(store.rawBytes(m)).count, VideoEncoderTargets.mostBytes(seconds: 2.5, look: .high))
        VideoEncoder.testEncoder = { _, _ in false }
        defer { VideoEncoder.testEncoder = nil }
        let none = await store.muteVideo(big)
        XCTAssertNil(none, "a failure, not a large file")
        store.delete(big); store.delete(m)
    }

    func testTheOriginalRidesAlongWhenAskedFor() async throws {
        let store = MediaStore.shared
        let clip = try await makeClip(frames: 8)
        let withOriginal = await store.prepareVideo(url: clip, alsoOriginal: true)
        XCTAssertFalse(withOriginal.isEmpty)
        if let orig = withOriginal.originalRef {
            XCTAssertNotEqual(orig, withOriginal.videoRef)
            XCTAssertTrue(withOriginal.mediaRefs.contains(orig))
            store.delete(orig)
        }
        let viaShortcut = await store.addVideo(url: clip, forceOptimize: true)
        XCTAssertTrue(viaShortcut.hasPrefix("vid_"))
        store.delete(withOriginal.videoRef); store.delete(viaShortcut)
    }

    func testAClipLongerThanTheLimitIsRefused() async throws {
        let long = try await makeClip(frames: 2, spacing: MediaStore.maxVideoSeconds + 60)
        let refused = await MediaStore.shared.prepareVideo(url: long)
        XCTAssertTrue(refused.isEmpty, "no amount of encoding makes a feature film reasonable to hand a circle")
        XCTAssertEqual(refused.videoRef, "")
        let reoptimized = await MediaStore.shared.prepareVideo(url: long, forceOptimize: true)
        _ = reoptimized   // the limit governs what you newly share, not what you shrink
    }

    func testALongStoryClipSplitsIntoSlides() async throws {
        let store = MediaStore.shared
        let clip = try await makeClip(frames: 40, spacing: 1)   // ~39 s
        let ref = store.importTrimmed(clip)
        XCTAssertTrue(ref.hasPrefix("vid_"))
        let short = await store.splitStoryVideo(ref)
        XCTAssertGreaterThanOrEqual(short.count, 2, "a clip past 15 s becomes several slides")
        XCTAssertLessThanOrEqual(short.count, MediaStore.storyMaxSlides)
        for slide in short { XCTAssertTrue(store.hasLocalFile(slide)) }
        let image = store.addImage(NSImage(size: NSSize(width: 8, height: 8)), forceOptimize: true)
        let passthrough = await store.splitStoryVideo(image)
        XCTAssertEqual(passthrough, [image], "photos pass through unchanged")
        for s in short where s != ref { store.delete(s) }
        store.delete(ref); store.delete(image)
    }

    func testMutedAndFilteredCopiesGetTheirOwnAddress() async throws {
        let store = MediaStore.shared
        let clip = try await makeClip(frames: 10)
        let ref = store.importTrimmed(clip)
        let muted = await store.muteVideo(ref)
        XCTAssertNotNil(muted)
        XCTAssertNotEqual(muted, ref)
        let same = await store.applyFilter(.original, to: ref)
        XCTAssertEqual(same, ref, "the original filter is a no-op")
        let filtered = await store.applyFilter(.mono, to: ref)
        XCTAssertNotEqual(filtered, ref, "a filter changes the bytes, so it changes the address")
        XCTAssertTrue(MediaStore.verify(filtered, store.rawBytes(filtered) ?? Data()))
        let missing = await store.muteVideo("vid_" + String(repeating: "9", count: 64))
        XCTAssertNil(missing)

        // Stills: filtered under a NEW ref, never overwritten in place.
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let img = NSImage(size: NSSize(width: 64, height: 64)); img.addRepresentation(rep)
        let photo = store.addImage(img, forceOptimize: true)
        let tinted = await store.applyFilter(.kodakGold, to: photo)
        XCTAssertTrue(tinted.hasPrefix("img_"))
        for h in HavenFilter.allCases { XCTAssertFalse(h.title.isEmpty) }
        for r in [ref, muted ?? "", filtered, photo, tinted] where !r.isEmpty { store.delete(r) }
    }

    func testStrippingMetadataRemuxesWithoutReencoding() async throws {
        let clip = try await makeClip(frames: 6)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("stripped-\(UUID().uuidString).mp4")
        scratch.append(out)
        let ok = await MediaStore.stripVideoMetadata(clip, to: out)
        XCTAssertTrue(ok)
        XCTAssertGreaterThan((try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0, 0)
        let direct = FileManager.default.temporaryDirectory.appendingPathComponent("optimised-\(UUID().uuidString).mp4")
        scratch.append(direct)
        let optimised = await MediaStore.optimizeVideo(clip, to: direct)
        XCTAssertTrue(optimised)
        let small = FileManager.default.temporaryDirectory.appendingPathComponent("small-\(UUID().uuidString).mp4")
        scratch.append(small)
        let retried = await MediaStore.optimizeVideo(clip, to: small, preset: AVAssetExportPreset960x540)
        XCTAssertTrue(retried)
    }

    func testVoiceNotesAreReencodedAsAAC() async throws {
        let store = MediaStore.shared
        let wav = try makeAudio()
        let ref = await store.addAudio(url: wav)
        XCTAssertTrue(ref.hasPrefix("aud_"))
        XCTAssertTrue(MediaStore.isVerifiable(ref))
        let bytes = try XCTUnwrap(store.rawBytes(ref))
        XCTAssertLessThan(bytes.count, (try Data(contentsOf: wav)).count, "AAC is leaner than the PCM it came from")
        XCTAssertEqual(store.item(ref)?.kind, .audio)
        store.delete(ref)
    }
}

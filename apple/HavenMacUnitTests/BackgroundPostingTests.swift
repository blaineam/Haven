import XCTest
import AVFoundation
import AppKit
import SwiftUI
import VideoToolbox
@testable import HavenUITestHost

/// Dec 30, 2026: once someone has picked a video and tapped Post they are done, whether they stay, leave, lose the
/// connection or quit. Leaving the screen is played with `BackgroundPosting.testRights`.
@MainActor
final class BackgroundPostingTests: XCTestCase {
    private var scratch: [URL] = []
    private let away = PostingRights(open: false, continued: true)     // iOS 26 lets it go on
    private let asleep = PostingRights(open: false)                    // it does not
    private var relayUp = false

    override func setUp() async throws {
        let store = await Harness.feed()
        store.setActiveCircle("default")
        BackgroundPosting.shared.testRights = nil
        for p in PostOutbox.shared.posts { PostOutbox.shared.discard(p.id) }
    }
    override func tearDown() async throws {
        BackgroundPosting.shared.testRights = nil
        MediaStore.testEncoder = nil
        still?.letGo.set(true)      // whoever is still in the middle of a read comes back now, long after it was given up
        still = nil
        EncodeWatch.testReading = nil
        EncodeWatch.patience = 20
        for p in PostOutbox.shared.posts { PostOutbox.shared.discard(p.id) }
        // What a test left in line belongs to nobody any more; the next tests count uploads.
        MediaBackupQueue.shared.giveUpAuthored(before: .max) { _, _ in true }
        for u in scratch { try? FileManager.default.removeItem(at: u) }
        scratch.removeAll()
        if relayUp {
            let r = RelayMailboxStore.shared
            r.eraseNow(relay); r.dropErased(relay); r.unforget(relay); r.setDefault(nil)
            FakeWire.shared.uninstall()
            relayUp = false
        }
    }

    // MARK: standing still

    /// The video's sound stops coming, as on a phone off screen: whoever reads it is stuck in the middle of the read, and
    /// stays there until the test is over.
    private final class Standstill: @unchecked Sendable { let on = StopFlag(), letGo = StopFlag(), stuck = Counter() }
    private var still: Standstill?
    @discardableResult private func standStill() -> Standstill {
        let s = Standstill()
        s.on.set(true)
        EncodeWatch.testReading = { what in
            guard what == "the sound", s.on.isSet else { return }
            _ = s.stuck.next()
            while !s.letGo.isSet { usleep(10_000) }
        }
        still = s
        return s
    }

    // MARK: clips

    private func temp(_ name: String) -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        scratch.append(u)
        return u
    }
    private static let corners: [(CGFloat, CGFloat, CGFloat)] = [(0.85, 0.2, 0.15), (0.15, 0.7, 0.25), (0.2, 0.3, 0.85), (0.8, 0.8, 0.75)]

    /// Four colored corners with a bar that moves, and a tone. `turned`: as a phone held upright writes it.
    private func clip(seconds: Double, fps: Double = 30, size: CGSize = CGSize(width: 320, height: 192), hlg: Bool = false,
                      turned: CGAffineTransform = .identity, sound: Bool = true) async throws -> URL {
        let url = temp("clip").appendingPathExtension("mov")
        scratch.append(url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var video: [String: Any] = [AVVideoCodecKey: hlg ? AVVideoCodecType.hevc : .h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)]
        if hlg {
            video[AVVideoCompressionPropertiesKey] = [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String]
            video[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                                                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                                                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        }
        guard writer.canApply(outputSettings: video, forMediaType: .video) else { throw XCTSkip("this Mac cannot write such a clip") }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: video)
        vIn.transform = turned
        let format = hlg ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)])
        writer.add(vIn)
        var aIn: AVAssetWriterInput?
        if sound {
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
            writer.add(i); aIn = i
        }
        XCTAssertTrue(writer.startWriting(), "\(String(describing: writer.error))")
        writer.startSession(atSourceTime: .zero)
        let space = hlg ? CGColorSpace(name: CGColorSpace.itur_2100_HLG)! : CGColorSpace(name: CGColorSpace.itur_709)!
        let n = Int((seconds * fps).rounded()), w = size.width, h = size.height
        nonisolated(unsafe) let vi = vIn, ad = adaptor
        async let pictures: Void = {
            for k in 0..<n {
                while !vi.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 2_000_000) }
                autoreleasepool {
                    var pb: CVPixelBuffer?
                    CVPixelBufferCreate(nil, Int(w), Int(h), format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
                    guard let pb else { return }
                    CVPixelBufferLockBaseAddress(pb, [])
                    let info = hlg ? CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue | CGBitmapInfo.floatComponents.rawValue
                                   : CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                    if let c = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: Int(w), height: Int(h), bitsPerComponent: hlg ? 16 : 8,
                                         bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: space, bitmapInfo: info) {
                        for (q, col) in Self.corners.enumerated() {
                            c.setFillColor(CGColor(colorSpace: space, components: [col.0, col.1, col.2, 1])!)
                            c.fill(CGRect(x: CGFloat(q % 2) * w / 2, y: CGFloat(q / 2) * h / 2, width: w / 2, height: h / 2))
                        }
                        c.setFillColor(CGColor(colorSpace: space, components: [1, 1, 1, 1])!)
                        c.fill(CGRect(x: w * CGFloat(k % 60) / 60, y: h * 0.47, width: 10, height: h * 0.06))
                    }
                    CVPixelBufferUnlockBaseAddress(pb, [])
                    if hlg {
                        CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
                    }
                    ad.append(pb, withPresentationTime: CMTime(value: CMTimeValue(k), timescale: CMTimeScale(fps)))
                }
            }
            vi.markAsFinished()
        }()
        if let aIn { try await Self.tone(seconds, into: aIn) }
        await pictures
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }
    private static func tone(_ seconds: Double, into input: AVAssetWriterInput) async throws {
        var d = AudioStreamBasicDescription(mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var f: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &d, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &f)
        let total = Int(seconds * 44_100)
        var at = 0
        while at < total {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            let n = min(4_410, total - at)
            let pcm = (0..<n).map { Int16(6_000 * sin(Double(at + $0) * 0.06)) }
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n * 2, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n * 2, flags: 0, blockBufferOut: &block)
            pcm.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: n * 2) }
            var s: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: f!, sampleCount: n,
                                                                 presentationTimeStamp: CMTime(value: CMTimeValue(at), timescale: 44_100), packetDescriptions: nil, sampleBufferOut: &s)
            input.append(s!)
            at += n
        }
        input.markAsFinished()
    }

    private struct Seen { var times: [Double] = [], corners: [[Double]] = [], size = CGSize.zero, soundSeconds = 0.0, soundStarts = -1.0 }
    /// Decode it whole, as a player does: when each frame is shown, and the color of its corners in the middle frame.
    private func look(_ url: URL) async throws -> Seen {
        let asset = AVURLAsset(url: url)
        let loaded = try await asset.loadTracks(withMediaType: .video).first
        let track = try XCTUnwrap(loaded)
        var seen = Seen()
        let natural = try await track.load(.naturalSize), t = try await track.load(.preferredTransform)
        XCTAssertTrue(t.isIdentity, "the picture itself is upright")
        seen.size = natural
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(out)
        XCTAssertTrue(reader.startReading())
        while let b = out.copyNextSampleBuffer() {
            guard let px = CMSampleBufferGetImageBuffer(b) else { continue }
            seen.times.append(CMSampleBufferGetPresentationTimeStamp(b).seconds)
            guard seen.times.count == 8 else { continue }
            CVPixelBufferLockBaseAddress(px, .readOnly)
            let w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px), row = CVPixelBufferGetBytesPerRow(px)
            let p = CVPixelBufferGetBaseAddress(px)!.assumingMemoryBound(to: UInt8.self)
            for (x, y) in [(w / 4, h / 4), (3 * w / 4, h / 4), (w / 4, 3 * h / 4), (3 * w / 4, 3 * h / 4)] {
                let o = y * row + x * 4
                seen.corners.append([Double(p[o + 2]), Double(p[o + 1]), Double(p[o])])
            }
            CVPixelBufferUnlockBaseAddress(px, .readOnly)
        }
        XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
        if let a = try await asset.loadTracks(withMediaType: .audio).first {
            seen.soundSeconds = try await a.load(.timeRange).duration.seconds
            let ears = try AVAssetReader(asset: asset)
            let pcm = AVAssetReaderTrackOutput(track: a, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                                                                          AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: 44_100])
            ears.add(pcm)
            XCTAssertTrue(ears.startReading())
            while seen.soundStarts < 0, let b = pcm.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(b), let bytes = try? block.dataBytes() else { continue }
                let loud = bytes.withUnsafeBytes { $0.bindMemory(to: Int16.self).firstIndex { abs(Int($0)) > 1_500 } }
                if let loud { seen.soundStarts = CMSampleBufferGetPresentationTimeStamp(b).seconds + Double(loud) / 44_100 }
            }
            ears.cancelReading()
        }
        return seen
    }
    private func furthest(_ a: Seen, _ b: Seen) -> Double {
        zip(a.corners, b.corners).flatMap { zip($0, $1).map { abs($0 - $1) } }.max() ?? 255
    }

    // MARK: compressing in pieces, and without the graphics chip

    /// Stopped after two pieces, as by a quit: the next run does the rest only, and nobody can tell from the result.
    func testAVideoStoppedHalfwayGoesOnWhereItWasAndComesOutWhole() async throws {
        let src = try await clip(seconds: 34), dst = temp("whole").appendingPathExtension("mp4"), work = temp("work")
        let asked = Counter()
        let first = await VideoEncoder.encodeInPieces(src, to: dst, work: work, route: { asked.next() <= 3 ? .direct : nil })
        XCTAssertNil(first)
        let done = ["piece-0.mp4", "piece-1.mp4"].map { work.appendingPathComponent($0) }
        func made() -> [Date?] { done.map { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date } }
        let before = made()
        XCTAssertEqual(before.compactMap { $0 }.count, 2, "what was finished is kept")
        // Back on screen: the rest goes the usual way, and still fits.
        let told = Told()
        let second = await VideoEncoder.encodeInPieces(src, to: dst, work: work, route: { .composed }, progress: { f, _ in told.add(f) })
        XCTAssertNotNil(second?.poster)
        XCTAssertEqual(made(), before, "nothing was done twice")
        XCTAssertGreaterThan(try XCTUnwrap(told.all.first), 0.5)

        let whole = try await look(dst)
        XCTAssertEqual(whole.times.count, 34 * 30, "every frame, and no black one before them")
        let gaps = zip(whole.times.dropFirst(), whole.times).map { $0 - $1 }
        var pieces: [String] = []
        for i in 0..<VideoPieces.cut(34).count {
            let t = try await look(work.appendingPathComponent("piece-\(i).mp4")).times
            pieces.append("piece \(i): \(t.count) frames, \(t.first ?? -1) to \(t.last ?? -1)")
        }
        let holes = zip(whole.times, gaps).filter { $0.1 > 0.05 || $0.1 < 0.02 }
        XCTAssertLessThan(try XCTUnwrap(gaps.max()), 0.05, "no frame is missing where two pieces meet: \(holes) \(pieces)")
        XCTAssertGreaterThan(try XCTUnwrap(gaps.min()), 0.02, "and none is there twice")
        XCTAssertEqual(whole.soundSeconds, 34, accuracy: 0.2)
        XCTAssertEqual(whole.soundStarts, 0, accuracy: 0.01, "the sound is not behind the picture")
        let head = try FileHandle(forReadingFrom: dst).read(upToCount: 64 * 1024) ?? Data()
        XCTAssertNotNil(head.range(of: Data("moov".utf8)), "it still starts to play before it is all there")
    }

    func testWithoutTheGraphicsChipItLooksTheSame() async throws {
        let turns: [(String, CGAffineTransform)] = [
            ("as it is", .identity),
            ("upright", CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 192, ty: 0)),
            ("upside down", CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 320, ty: 192)),
            ("on its other side", CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 320)),
            ("front camera", CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)),
        ]
        for (name, t) in turns {
            let src = try await clip(seconds: 2, turned: t, sound: false)
            let a = temp("a").appendingPathExtension("mp4"), b = temp("b").appendingPathExtension("mp4")
            let one = await VideoEncoder.encodeInPieces(src, to: a, work: temp("wa"), route: { .composed })
            let two = await VideoEncoder.encodeInPieces(src, to: b, work: temp("wb"), route: { .direct })
            XCTAssertNotNil(one, name); XCTAssertNotNil(two?.poster, name)
            let x = try await look(a), y = try await look(b)
            XCTAssertEqual(x.size, y.size, name)
            XCTAssertEqual(x.times.count, y.times.count, accuracy: 1, name)
            XCTAssertLessThan(furthest(x, y), 10, "\(name): \(x.corners) \(y.corners)")
        }
    }
    func testAnHDRVideoLooksTheSameEitherWay() async throws {
        let src = try await clip(seconds: 2, hlg: true, sound: false)
        let a = temp("a").appendingPathExtension("mp4"), b = temp("b").appendingPathExtension("mp4")
        let one = await VideoEncoder.encodeInPieces(src, to: a, work: temp("wa"), route: { .composed })
        let two = await VideoEncoder.encodeInPieces(src, to: b, work: temp("wb"), route: { .direct })
        XCTAssertNotNil(one); XCTAssertNotNil(two)
        let x = try await look(a), y = try await look(b)
        print("HLG composed \(x.corners) direct \(y.corners)")
        XCTAssertLessThan(furthest(x, y), 24, "\(x.corners) \(y.corners)")
    }
    func testSixtyFramesASecondComeOutAsThirtyEitherWay() async throws {
        let src = try await clip(seconds: 3, fps: 60, sound: false), out = temp("o").appendingPathExtension("mp4")
        let made = await VideoEncoder.encodeInPieces(src, to: out, work: temp("w"), route: { .direct })
        XCTAssertNotNil(made)
        let seen = try await look(out)
        XCTAssertEqual(seen.times.count, 90, accuracy: 2)
    }

    // MARK: from Post to the feed

    /// What the picker does with one video; `ready` false: Haven is quit before it is compressed.
    private func pick(_ url: URL) throws -> String {
        var draft: [String] = []
        let token = DraftLanding.reserve(1, in: &draft)[0]
        XCTAssertNotNil(PostingFiles.place(url, for: token))
        return token
    }
    private func mine(_ body: String) -> [FeedItemFfi] { FeedStore.shared.feedItems.filter { $0.body == body } }
    private func until(_ what: String, timeout: TimeInterval = 90, _ c: @escaping @MainActor () -> Bool) async {
        await Harness.until(FeedStore.shared, timeout: timeout, what, c)
    }

    func testPostDoesNotWaitForTheVideoAndTheAuthorSeesItAtOnce() async throws {
        let box = PostOutbox.shared, body = "at once \(UUID().uuidString.prefix(6))"
        let token = try pick(try await clip(seconds: 4))
        DraftLanding.forgetAll()
        BackgroundPosting.shared.testRights = asleep   // nothing can be ready yet
        box.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
        XCTAssertEqual(box.posts.map(\.body), [body])
        await until("a picture of it") { box.stills[token] != nil }
        XCTAssertTrue(mine(body).isEmpty, "friends get it when it is ready, not before")
        _ = NSHostingView(rootView: OutgoingPostCards(circleId: "default").frame(width: 390)).fittingSize
        BackgroundPosting.shared.testRights = nil
        await until("it is out") { self.mine(body).count == 1 && box.posts.isEmpty }
        let media = try XCTUnwrap(mine(body).first).media
        XCTAssertTrue(media.contains { $0.hasPrefix("vid_") } && media.contains { $0.hasPrefix("img_") }, "with its still")
        XCTAssertNil(PostingFiles.source(token), "the camera file is not kept")
    }

    /// Left in the middle of compressing, with iOS 26 letting it go on: it is posted while nobody looks.
    func testLeavingWhileItIsCompressedPostsItAnyway() async throws {
        let box = PostOutbox.shared, body = "left early \(UUID().uuidString.prefix(6))"
        let token = try pick(try await clip(seconds: 25))
        DraftLanding.forgetAll()
        box.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
        await until("compressing") { MediaProcessing.shared.videos.fraction > 0.02 }
        BackgroundPosting.shared.testRights = away
        await until("it is out without the screen", timeout: 180) { self.mine(body).count == 1 && box.posts.isEmpty }
        XCTAssertFalse(BackgroundPosting.shared.rights.open)
    }

    /// iOS lets nothing go on (before iOS 26, or it took the encoder away): it rests, asks nobody, and goes on when opened.
    func testWithoutPermissionItWaitsAndGoesOnWhenOpened() async throws {
        let box = PostOutbox.shared, body = "waits \(UUID().uuidString.prefix(6))"
        let token = try pick(try await clip(seconds: 4))
        DraftLanding.forgetAll()
        var asked = 0, tries = 0
        let ask = MediaStore.askAboutFullSize
        MediaStore.askAboutFullSize = { _ in asked += 1; return .leaveOut }
        MediaStore.testEncoder = { tries += 1; if !BackgroundPosting.shared.rights.open { BackgroundPosting.shared.encodingRefused(); return false }; return true }
        defer { MediaStore.askAboutFullSize = ask }
        BackgroundPosting.shared.testRights = away
        box.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
        await until("iOS said no twice") { tries == 2 }
        try await Task.sleep(nanoseconds: 4_000_000_000)
        XCTAssertEqual(tries, 2, "not asked again and again")
        XCTAssertEqual(asked, 0, "it says nothing about the video")
        XCTAssertEqual(box.posts.count, 1)
        BackgroundPosting.shared.testRights = nil
        await until("it is out") { self.mine(body).count == 1 && box.posts.isEmpty }
        XCTAssertEqual(asked, 0)
    }

    /// Quit and opened again: from the file on disk, the same post, once.
    func testAfterAQuitItGoesOnAndIsPostedOnce() async throws {
        let body = "after a quit \(UUID().uuidString.prefix(6))", file = temp("outbox").appendingPathExtension("json")
        let token = try pick(try await clip(seconds: 18))
        BackgroundPosting.shared.testRights = asleep
        let before = PostOutbox(file: file)
        before.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"], now: 1_767_000_000_123)
        XCTAssertNotNil(PostingFiles.source(token))
        // Haven is quit here: whoever was filling that place is gone.
        DraftLanding.forgetAll()
        let after = PostOutbox(file: file)
        XCTAssertEqual(after.posts.map(\.body), [body])
        XCTAssertEqual(after.posts.first?.targets.first?.createdAt, 1_767_000_000_123)
        BackgroundPosting.shared.testRights = nil
        after.resume()
        await until("it is out") { after.posts.isEmpty && self.mine(body).count == 1 }

        // Quit between writing the post and noting that down: taken up again, it is still one post.
        let sent = try XCTUnwrap(mine(body).first)
        let again = await FeedStore.shared.postOnce(body, media: sent.media, music: nil, retentionSecs: nil, muteVideo: false,
                                                    circleId: "default", createdAt: 1_767_000_000_123)
        guard case .posted(let id) = again else { return XCTFail("\(again)") }
        XCTAssertEqual(id, sent.id)
        XCTAssertEqual(mine(body).count, 1)
    }

    func testACircleThatIsGoneIsSkippedAndAFileThatIsGoneIsAskedAbout() async throws {
        let box = PostOutbox.shared, body = "odd ends \(UUID().uuidString.prefix(6))"
        let gone = await FeedStore.shared.postOnce(body, media: [], music: nil, retentionSecs: nil, muteVideo: false, circleId: "no-such-circle", createdAt: 5)
        guard case .circleGone = gone else { return XCTFail("\(gone)") }
        // The place is reserved but its file never made it to disk.
        let token = PendingAttachment.prefix + UUID().uuidString
        box.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["no-such-circle", "default"])
        await until("asked") { box.posts.first?.hold == .missing }
        XCTAssertTrue(mine(body).isEmpty, "never a post with a hole in it unasked")
        box.goOn(try XCTUnwrap(box.posts.first).id)
        await until("sent without it") { self.mine(body).count == 1 && box.posts.isEmpty }
    }

    func testDiscardingTakesItsFilesAlong() async throws {
        let box = PostOutbox.shared, token = try pick(try await clip(seconds: 1))
        BackgroundPosting.shared.testRights = asleep
        box.send("no, wait", media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
        box.discard(try XCTUnwrap(box.posts.first).id)
        XCTAssertNil(PostingFiles.source(token))
        var late: [String] = []
        DraftLanding.settle(token, with: ["vid_late"], in: .init(get: { late }, set: { late = $0 }))
        XCTAssertTrue(late.isEmpty, "and what lands late goes nowhere")
    }

    // MARK: Dec 30, 2026, build 744 on a real iPhone: it stood at 88% off screen, and stayed there

    func testWhenItCountsAsStandingStill() {
        func s(_ now: Double, last: Double, opened: Double = -1, looked: Double? = nil) -> Bool {
            EncodeWatch.stalled(now: now, last: last, opened: opened, lookedAt: looked ?? now - 0.25)
        }
        XCTAssertFalse(s(110, last: 100)); XCTAssertTrue(s(120, last: 100))
        XCTAssertFalse(s(500, last: 100, looked: 101), "the phone slept, and so did the encoder: it gets its chance")
        XCTAssertFalse(s(501, last: 100, opened: 500)); XCTAssertTrue(s(502, last: 100, opened: 500), "back on screen it is quick")
        XCTAssertFalse(s(510, last: 509, opened: 500), "it moves again")
    }

    /// Putting the finished parts together stands still with Haven off screen. Opening Haven takes it up within seconds,
    /// from where it was: no part is made again, nobody is asked, no force quit.
    func testAStandstillAfterTheLastPartIsOverAsSoonAsHavenIsOpened() async throws {
        let box = PostOutbox.shared, body = "stood still \(UUID().uuidString.prefix(6))"
        let token = try pick(try await clip(seconds: 25))
        DraftLanding.forgetAll()
        let asked = watchQuestions()
        defer { asked.stop() }
        let hangs = standStill()
        box.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
        await until("compressing") { MediaProcessing.shared.videos.fraction > 0.02 }
        BackgroundPosting.shared.testRights = away
        let work = try XCTUnwrap(PostingFiles.work(token))
        func there() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? []).filter { $0.hasPrefix("piece-") }.sorted() }
        await until("all parts are there, and it is stuck") { there().count == VideoPieces.cut(25).count && hangs.stuck.count > 0 }
        let parts = there()
        func made() -> [Date?] { parts.map { (try? FileManager.default.attributesOfItem(atPath: work.appendingPathComponent($0).path))?[.modificationDate] as? Date } }
        let before = made()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(made() == before, "it does not begin again meanwhile")
        hangs.on.set(false)
        BackgroundPosting.shared.testRights = nil
        BackgroundPosting.shared.opened()
        let from = Date()
        await until("it is out", timeout: 20) { self.mine(body).count == 1 && box.posts.isEmpty }
        XCTAssertLessThan(Date().timeIntervalSince(from), 10, "no part was made twice")
        // The read that stood still comes back now. On the phone Haven crashed here.
        hangs.letGo.set(true)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(mine(body).count, 1, "and it is one post")
        XCTAssertEqual(asked.count, 0)
    }

    /// Nobody opens Haven: the try is given up by itself, iOS is told that the post waits for its author, and when Haven is
    /// opened it goes on.
    func testAStandstillOffScreenEndsByItselfAndSaysWhatItWaitsFor() async throws {
        let box = PostOutbox.shared, body = "given up \(UUID().uuidString.prefix(6))"
        let token = try pick(try await clip(seconds: 4))
        DraftLanding.forgetAll()
        let asked = watchQuestions()
        defer { asked.stop() }
        EncodeWatch.patience = 3
        let hangs = standStill()
        BackgroundPosting.shared.testRights = away
        box.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
        await until("it says so") { PostingEnd.now(BackgroundPosting.shared.left(), open: false) == .needsAuthor }
        XCTAssertEqual(asked.count, 0, "it says nothing about the video")
        XCTAssertEqual(box.posts.count, 1)
        hangs.on.set(false)
        EncodeWatch.patience = 20
        BackgroundPosting.shared.testRights = nil
        BackgroundPosting.shared.opened()
        await until("it is out") { self.mine(body).count == 1 && box.posts.isEmpty }
        XCTAssertEqual(asked.count, 0)
    }

    /// Build 746 on a real iPhone: stuck, given up, crashed, opened again. The post is still there, goes on from its parts,
    /// and friends get it once.
    func testAfterACrashAtTheLastStepItIsPostedOnce() async throws {
        let body = "crashed \(UUID().uuidString.prefix(6))", file = temp("outbox").appendingPathExtension("json")
        let token = try pick(try await clip(seconds: 12))
        let source = try XCTUnwrap(PostingFiles.source(token)), work = try XCTUnwrap(PostingFiles.work(token)), piece = work.appendingPathComponent("piece-0.mp4").path
        func made() -> Date? { (try? FileManager.default.attributesOfItem(atPath: piece))?[.modificationDate] as? Date }
        EncodeWatch.patience = 2
        let hangs = standStill()
        let nothing = await VideoEncoder.encodeInPieces(source, to: temp("o").appendingPathExtension("mp4"), work: work, route: { .direct })
        XCTAssertNil(nothing)
        let was = try XCTUnwrap(made(), "its parts are kept")
        hangs.on.set(false)
        BackgroundPosting.shared.testRights = asleep
        PostOutbox(file: file).send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"], now: 1_767_000_000_456)
        // Haven is gone here, and is opened again.
        DraftLanding.forgetAll()
        let after = PostOutbox(file: file)
        XCTAssertEqual(after.posts.map(\.body), [body], "the post outlives the crash")
        XCTAssertEqual(made(), was, "and so do its parts")
        BackgroundPosting.shared.testRights = nil
        BackgroundPosting.shared.opened()
        after.resume()
        await until("it is out") { after.posts.isEmpty && self.mine(body).count >= 1 }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(mine(body).count, 1, "once")
    }

    /// Given up at any moment, many times over, with real reads and writes going on. Never a crash, and the one after it works.
    func testGivingUpAtAnyMomentIsHarmless() async throws {
        let src = try await clip(seconds: 6)
        for i in 0..<60 {
            let stop = StopFlag(), work = temp("w"), out = temp("o").appendingPathExtension("mp4")
            let after = UInt64.random(in: 0...90) * 1_000_000
            Task.detached { try? await Task.sleep(nanoseconds: after); EncodeWatch.testLast?.give(up: .stalled); stop.set(true) }
            if i % 2 == 0 {
                _ = await VideoEncoder.sound(of: src, in: work, stop: stop)
            } else {
                _ = await VideoEncoder.encodeOnce(src, to: out, aim: .first(.standard, maxDimension: 320), look: .standard, seconds: 6,
                                                  route: i % 4 == 1 ? .direct : .composed, stop: stop)
            }
        }
        let out = temp("o").appendingPathExtension("mp4")
        let made = await VideoEncoder.encodeInPieces(src, to: out, work: temp("w"), route: { .direct })
        XCTAssertNotNil(made)
        let seen = try await look(out)
        XCTAssertEqual(seen.times.count, 180)
        XCTAssertEqual(seen.soundSeconds, 6, accuracy: 0.2)
    }

    /// The sound is made while whoever picked the video is still there, not as the last step off screen.
    func testTheSoundIsThereBeforeTheFirstPart() async throws {
        let src = try await clip(seconds: 34), work = temp("work")
        async let ready = MediaStore.shared.prepareVideo(url: src, work: work)
        let sound = work.appendingPathComponent("sound.mp4").path
        await until("the sound") { FileManager.default.fileExists(atPath: sound) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("piece-2.mp4").path))
        let refs = await ready.mediaRefs
        XCTAssertFalse(refs.isEmpty)
        for r in refs { MediaStore.shared.delete(r) }
    }

    /// Every time Haven is left with a post under way iOS is asked to keep it going, also after a relaunch, and not when
    /// there is nothing to send.
    func testEveryTimeHavenIsLeftIOSIsAskedAgain() async throws {
        let box = PostOutbox.shared, me = BackgroundPosting.shared, body = "twice \(UUID().uuidString.prefix(6))"
        var n = me.testAsked
        me.askAgain()
        XCTAssertEqual(me.testAsked, n, "nothing is on its way")
        let token = try pick(try await clip(seconds: 2))
        DraftLanding.forgetAll()   // as after a relaunch: whoever was preparing it is gone
        let hangs = standStill()
        box.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
        n = me.testAsked
        for i in 1...3 {
            me.testRights = nil; me.opened(); me.askAgain()
            XCTAssertEqual(me.testAsked, n + i, "each time")
            me.testRights = asleep
            me.askAgain()
            XCTAssertEqual(me.testAsked, n + i, "iOS takes no request from an app off screen")
        }
        hangs.on.set(false)
        me.testRights = nil; me.opened()
        await until("it is out") { self.mine(body).count == 1 && box.posts.isEmpty }
        n = me.testAsked
        me.askAgain()
        XCTAssertEqual(me.testAsked, n)
    }

    /// Parts left by build 744, some made on screen and some off, may not go together: only the odd ones are made again.
    func testPartsThatDoNotGoTogetherAreMadeAgainAndOnlyThose() async throws {
        let src = try await clip(seconds: 34), dst = temp("mixed").appendingPathExtension("mp4"), work = temp("work")
        let asked = Counter()
        let n = VideoPieces.cut(34).count
        let first = await VideoEncoder.encodeInPieces(src, to: dst, work: work, route: { asked.next() <= n ? .direct : nil })
        XCTAssertNil(first, "all but one")
        let small = temp("small").appendingPathExtension("mp4"), other = try await clip(seconds: 10, size: CGSize(width: 192, height: 320))
        let odd = await VideoEncoder.encodeInPieces(other, to: small, work: temp("w"), route: { .direct })
        XCTAssertNotNil(odd)
        let one = work.appendingPathComponent("piece-1.mp4"), zero = work.appendingPathComponent("piece-0.mp4")
        try FileManager.default.removeItem(at: one)
        try FileManager.default.copyItem(at: small, to: one)
        func date(_ u: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date }
        let kept = date(zero)
        let done = await VideoEncoder.encodeInPieces(src, to: dst, work: work, route: { .direct })
        XCTAssertNotNil(done)
        XCTAssertEqual(date(zero), kept)
        let seen = try await look(dst)
        XCTAssertEqual(seen.times.count, 34 * 30)
        XCTAssertEqual(seen.size, CGSize(width: 320, height: 192))
    }

    /// A clip rarely ends on a round number, and its last part must not be asked for more than there is.
    func testClipsOfAnyLengthComeOutWhole() async throws {
        for (seconds, fps) in [(13.37, 30.0), (10.0333, 30), (14.0143, 29.97)] {
            let src = try await clip(seconds: seconds, fps: fps, sound: false)
            for route in [EncodingRoute.direct, .composed] {
                let out = temp("o").appendingPathExtension("mp4")
                let made = await VideoEncoder.encodeInPieces(src, to: out, work: temp("w"), route: { route })
                XCTAssertNotNil(made, "\(seconds) s, \(route)")
                guard made != nil else { continue }
                let seen = try await look(out)
                XCTAssertEqual(Double(seen.times.count), seconds * fps, accuracy: 2, "\(seconds) s, \(route)")
            }
        }
    }

    // MARK: taking it back

    private final class Questions { var count = 0; var stop: () -> Void = {} }
    private func watchQuestions() -> Questions {
        let q = Questions(), was = MediaStore.askAboutFullSize
        MediaStore.askAboutFullSize = { _ in q.count += 1; return .leaveOut }
        q.stop = { MediaStore.askAboutFullSize = was }
        return q
    }
    /// Discarded at `moment`: nothing goes on, nothing is asked, nothing is left, and the next post is not in its way.
    private func discard(_ name: String, seconds: Double = 25, rights: PostingRights? = nil, at moment: @escaping @MainActor () -> Bool) async throws {
        let box = PostOutbox.shared, body = "\(name) \(UUID().uuidString.prefix(6))"
        let token = try pick(try await clip(seconds: seconds))
        DraftLanding.forgetAll()
        let asked = watchQuestions()
        defer { asked.stop() }
        BackgroundPosting.shared.testRights = rights
        box.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
        await until("\(name): the moment") { moment() }
        box.discard(try XCTUnwrap(box.posts.first, name).id)
        XCTAssertTrue(box.posts.isEmpty && box.stills[token] == nil, "\(name): gone at once")
        await until("\(name): nothing goes on", timeout: 5) { rights == PostingRights(open: false) || !MediaProcessing.shared.isBusy }
        XCTAssertNil(PostingFiles.source(token), name)
        XCTAssertFalse(FileManager.default.fileExists(atPath: PostingFiles.work(token)?.deletingLastPathComponent().path ?? "?"), "\(name): its files are gone")
        XCTAssertEqual(PostingEnd.now(BackgroundPosting.shared.left(), open: false), .done, name)
        BackgroundPosting.shared.testRights = nil
        BackgroundPosting.shared.opened()
        await until("\(name): the encoder is free again", timeout: 5) { !MediaProcessing.shared.isBusy }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(asked.count, 0, "\(name): \"couldn't be made smaller\" is no answer to taking it back")
        XCTAssertTrue(mine(body).isEmpty, name)
        XCTAssertNil(PostingFiles.place(URL(fileURLWithPath: "/dev/null"), for: token), "\(name): a picker that is late brings nothing back")
    }
    func testDiscardedBeforeItWasTouched() async throws {
        try await discard("untouched", seconds: 2, rights: asleep) { true }
    }
    func testDiscardedWhileItIsMadeSmaller() async throws {
        try await discard("on screen") { MediaProcessing.shared.videos.fraction > 0.05 }
        try await discard("off screen", rights: away) { MediaProcessing.shared.videos.fraction > 0.05 }
    }
    func testDiscardedWhileItStandsStill() async throws {
        let hangs = standStill()
        try await discard("standing still", seconds: 2, rights: away) { hangs.stuck.count > 0 }
        // The next one has the encoder to itself.
        hangs.on.set(false)
        let box = PostOutbox.shared, body = "the next \(UUID().uuidString.prefix(6))", token = try pick(try await clip(seconds: 1))
        DraftLanding.forgetAll()
        box.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
        await until("it is out") { self.mine(body).count == 1 && box.posts.isEmpty }
    }
    /// In the moment it is sealed, whichever way that falls: afterwards it is in nobody's feed. Also just after it went out,
    /// when the outbox has let go of it and the feed doesn't show it yet.
    func testDiscardedWhileItIsSealed() async throws {
        let box = PostOutbox.shared, engine = try XCTUnwrap(FeedStore.shared.demoEngine)
        let photo = MediaStore.shared.addImage(NSImage(size: CGSize(width: 64, height: 48), flipped: false) { NSColor.systemOrange.setFill(); $0.fill(); return true })
        defer { MediaStore.shared.delete(photo) }
        for pause in [0, 5, 20, 60, nil] as [UInt64?] {
            let body = "sealing \(UUID().uuidString.prefix(6))", token = try pick(try await clip(seconds: 1))
            box.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
            let id = try XCTUnwrap(box.posts.first).id
            // The picker is done with it, and in the same moment it is sealed.
            DraftLanding.settle(token, with: [photo], in: .constant([]))
            let moment = pause.map { "after \($0) ms" } ?? "just out"
            if let pause { try await Task.sleep(nanoseconds: pause * 1_000_000) } else {
                for _ in 0..<20_000 where !box.posts.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
            }
            box.discard(id)
            XCTAssertTrue(box.posts.isEmpty, moment)
            // Not only on screen, which is a moment behind: in the history that friends get.
            var there = ["?"]
            for _ in 0..<20 where !there.isEmpty {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                there = await engine.run(readOnly: true) { s in
                    s.feed(circleId: "default", nowMs: UInt64(Date().timeIntervalSince1970 * 1000), viewerRetentionSecs: nil)
                        .filter { $0.body == body && !$0.unsent }.map(\.id)
                }
            }
            XCTAssertEqual(there, [], moment)
            await until("\(moment): off the screen") { self.mine(body).isEmpty }
        }
    }
    func testTakenBackWhileItUploads() async throws {
        startRelay()
        let wire = FakeWire.shared
        var data = Data(count: 9 * 1024 * 1024)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        let ref = MediaStore.contentRef(.video, data), body = "uploading \(UUID().uuidString.prefix(6))"
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        defer { MediaStore.shared.delete(ref) }
        wire.unreachable = true
        BackgroundPosting.shared.testRights = away
        let id = await FeedStore.shared.postNow(body, media: [ref])
        await until("on its way") { BackgroundPosting.shared.left().files > 0 }
        FeedStore.shared.unsend(try XCTUnwrap(id))
        await until("nothing of it is left to upload", timeout: 10) { BackgroundPosting.shared.left().files == 0 }
        XCTAssertFalse(HeldPostStore.shared.isHeld(id ?? ""))
        wire.unreachable = false
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertNil(wire.relayData("haven/media/\(ref)"))
        XCTAssertTrue(mine(body).allSatisfy(\.unsent))
    }
    /// What build 744 left behind when a post was taken back goes at the next launch; a post that is still waiting keeps its files.
    func testLeftoversGoAtLaunchAndWaitingPostsKeepTheirs() async throws {
        let left = try pick(try await clip(seconds: 1, sound: false)), waiting = try pick(try await clip(seconds: 1, sound: false))
        DraftLanding.forgetAll()
        PostingFiles.sweep(keeping: [waiting])
        XCTAssertNil(PostingFiles.source(left))
        XCTAssertNotNil(PostingFiles.source(waiting))
        PostingFiles.drop(waiting)
    }

    // MARK: the card

    /// One picture fills the width in its own shape, several are pages as in the feed: nothing jumps when it is out.
    func testTheCardHasTheShapeOfThePostItBecomes() {
        XCTAssertEqual(OutgoingMedia.height(width: 360, aspect: 1.5, tallest: 680), 240)
        XCTAssertEqual(OutgoingMedia.height(width: 360, aspect: 0.4, tallest: 680), 680)
        XCTAssertEqual(OutgoingMedia.aspect([0.56, 0.56, 1.78]), 0.56, "the median, as the feed")
        XCTAssertEqual(OutgoingMedia.aspect([]), 4.0 / 3.0)
        func tall(_ size: CGSize, _ n: Int, width: CGFloat = 358) -> CGFloat {
            let refs = (0..<n).map { _ in PendingAttachment.prefix + UUID().uuidString }
            let image = NSImage(size: size, flipped: false) { NSColor.systemTeal.setFill(); $0.fill(); return true }
            let v = NSHostingView(rootView: OutgoingMedia(media: refs, stills: Dictionary(uniqueKeysWithValues: refs.map { ($0, image) }),
                                                          progress: ("Making your video smaller", 0.4)).frame(width: width))
            for _ in 0..<5 { v.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            return v.fittingSize.height
        }
        XCTAssertEqual(tall(CGSize(width: 400, height: 300), 1), 268.5, accuracy: 1)
        XCTAssertEqual(tall(CGSize(width: 300, height: 400), 3), 358 * 4 / 3, accuracy: 1)
        XCTAssertEqual(tall(CGSize(width: 400, height: 300), 12), 306, accuracy: 1)
        XCTAssertEqual(tall(CGSize(width: 300, height: 600), 1, width: 900), 820, accuracy: 1, "a Mac window")
    }

    // MARK: sending

    private let relay = String(repeating: "e7", count: 32)
    private func startRelay() {
        FakeWire.shared.install()
        SharedStore.clearAllHttpUrlBad(); RelayHealth.shared.resetBackoffs()
        SharedStore.clearRefusals()   // and what earlier tests asked of the relay counts no more
        RelayMailboxStore.shared.add(circleId: "default", nodeHex: relay)
        RelayMailboxStore.shared.setHttpInterface(relay, urls: [FakeWire.relayBase], token: "tok")
        RelayEnrollment.confirm(relay)
        relayUp = true
    }

    /// Left while it uploads, and the connection drops for a while: it waits for the connection and finishes, nothing is
    /// sent twice, and only then is iOS told that the work is over.
    func testLeavingWhileItUploadsAndLosingTheConnectionStillGetsItThere() async throws {
        startRelay()
        let wire = FakeWire.shared
        var data = Data(count: 20 * 1024 * 1024)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        let ref = MediaStore.contentRef(.video, data)
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        defer { MediaStore.shared.delete(ref) }
        wire.unreachable = true
        BackgroundPosting.shared.testRights = away
        let id = await FeedStore.shared.postNow("on the way \(UUID().uuidString.prefix(6))", media: [ref])
        await until("no answer") { BackgroundUploader.shared.progress.retryingCircles.contains("default") }
        XCTAssertGreaterThan(BackgroundPosting.shared.left().files, 0)
        XCTAssertEqual(PostingEnd.now(BackgroundPosting.shared.left(), open: false), .goOn)
        wire.unreachable = false
        await until("it is there, with nobody touching anything", timeout: 60) { wire.relayData("haven/media/\(ref)") != nil }
        await until("friends are told") { !HeldPostStore.shared.isHeld(id ?? "") && !BackgroundUploader.shared.hasAnyPending }
        XCTAssertEqual(PostingEnd.now(BackgroundPosting.shared.left(), open: false), .done)
        let parts = wire.requests(method: "PUT").map(\.path).filter { $0.contains("\(ref).p/") }
        XCTAssertEqual(parts.count, Set(parts).count, "no part went twice")
    }

    /// Build 748 on a real iPhone: left a second time at half of the compressing, the ring was full and stayed that way.
    /// Here with the real queue: half full when the upload begins, further with each part, waiting said when it waits.
    func testTheRingFollowsThePostFromTheFirstFrameToTheLastByte() async throws {
        startRelay()
        let me = BackgroundPosting.shared, wire = FakeWire.shared, body = "ring \(UUID().uuidString.prefix(6))"
        wire.unreachable = true
        let token = try pick(try await clip(seconds: 25))
        DraftLanding.forgetAll()
        PostOutbox.shared.send(body, media: [token], track: nil, retentionSecs: nil, muteVideo: false, to: ["default"])
        await until("compressing") { MediaProcessing.shared.videos.fraction > 0.3 }
        me.testRights = away
        var look = me.testLook(after: 1, new: true)
        for _ in 0..<200 { look = me.testLook(after: 1) }
        XCTAssertLessThan(look.shown, 0.5 * MediaProcessing.shared.videos.fraction + 0.05, "no further than the compressing is")
        XCTAssertFalse(look.waits)
        await until("nothing answers", timeout: 120) { PostOutbox.shared.posts.isEmpty && BackgroundUploader.shared.progress.backingOff }
        look = me.testLook(after: 1)
        XCTAssertGreaterThan(MediaBackupQueue.shared.freshBytes().total, 1_000)
        XCTAssertEqual(look.shown, 0.5, accuracy: 0.08, "the upload is all still to come")
        try await Task.sleep(nanoseconds: 6_000_000_000)
        look = me.testLook(after: 1)
        XCTAssertTrue(look.waits, "and it says what it waits for")
        XCTAssertEqual(PostingEnd.now(me.left(), open: false), .goOn, "which is no failure")
        wire.unreachable = false
        await until("it is through", timeout: 90) { PostingEnd.now(me.left(), open: false) == .done }
        XCTAssertEqual(MediaBackupQueue.shared.freshBytes().left, 0)
        XCTAssertEqual(mine(body).count, 1)
    }

    /// Two bars of 5G, Dec 30, 2026: the video had been "uploading" for half an hour and not one part of it was on the relay.
    /// A part of 8 MB took longer than the relay waits for one, and every try began it again. Off screen, over 60 KB/s with
    /// one part in seven breaking off, all of it gets there now, once, and the ring moves with it.
    func testAVideoGetsThereOffScreenOverTwoBarsOnceAndTheRingMoves() async throws {
        startRelay()
        SharedStore.testParts(clockSpeed: 40)
        defer { SharedStore.testParts(); FakeWire.shared.uplink = nil }
        let wire = FakeWire.shared, me = BackgroundPosting.shared, body = "two bars \(UUID().uuidString.prefix(6))"
        var data = Data(count: 24 * 1024 * 1024)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        let ref = MediaStore.contentRef(.video, data)
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        defer { MediaStore.shared.delete(ref) }
        wire.uplink = .init(rate: 60_000, speedup: 40, breaks: 7)
        me.testRights = away
        let id = await FeedStore.shared.postNow(body, media: [ref])
        var look = me.testLook(after: 1, new: true), looks: [Double] = []
        let began = Date()
        while wire.relayData("haven/media/\(ref)") == nil, Date().timeIntervalSince(began) < 120 {
            try await Task.sleep(nanoseconds: 250_000_000)
            look = me.testLook(after: 0.25)
            if let last = looks.last { XCTAssertGreaterThan(look.shown, last, "it never stands still, or iOS ends it") }
            looks.append(look.shown)
            XCTAssertNotEqual(PostingEnd.now(me.left(), open: false), .nobodyThere, "which iOS would call failed")
        }
        let manifest = try XCTUnwrap(wire.relayData("haven/media/\(ref)"), "it got there")
        XCTAssertGreaterThan(wire.lost, 1, "parts were lost on the way")
        // Between the first and the last bit it says how far it is, not "nearly done" all the time.
        XCTAssertGreaterThan(looks.filter { $0 > 0.2 && $0 < 0.8 }.count, looks.count / 4, "\(looks)")
        // Every part of the manifest is there, as long as it says, and they are the sealed file.
        let sizes = try XCTUnwrap(VideoFront.sizes(manifest: manifest.dropFirst(SharedStore.manifestMagic.count)))
        for (i, n) in sizes.enumerated() { XCTAssertEqual(wire.relayData("haven/media/\(ref).p/\(i)")?.count, n, "part \(i)") }
        XCTAssertGreaterThan(sizes.reduce(0, +), data.count)
        XCTAssertEqual(wire.requests(method: "PUT").filter { $0.path.contains("\(ref).p/") }.count, sizes.count + wire.lost, "only what was lost went again")
        // Someone who gets it can open it.
        wire.uplink = nil
        MediaStore.shared.delete(ref)
        let back = await SharedStore.restore(ref: ref, circleIds: ["default"], engine: try XCTUnwrap(FeedStore.shared.demoEngine))
        XCTAssertNotNil(back)
        XCTAssertEqual(MediaStore.shared.storagePath(for: ref).flatMap { try? Data(contentsOf: $0) }?.count, data.count)
        await until("friends are told") { !HeldPostStore.shared.isHeld(id ?? "") && !BackgroundUploader.shared.hasAnyPending }
        XCTAssertEqual(mine(body).count, 1)
    }

    /// A video just sent and asked for by a friend is uploaded by two at once, and each cuts it by the speed it saw last.
    /// Over the same keys that left a relay with parts of both.
    func testAVideoAskedForWhileItIsSentIsCutOnce() async throws {
        startRelay()
        SharedStore.testParts(clockSpeed: 40)
        defer { SharedStore.testParts(); FakeWire.shared.uplink = nil }
        let wire = FakeWire.shared, engine = try XCTUnwrap(FeedStore.shared.demoEngine)
        var data = Data(count: 24 * 1024 * 1024)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        let ref = MediaStore.contentRef(.video, data)
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        defer { MediaStore.shared.delete(ref) }
        wire.uplink = .init(rate: 300_000, speedup: 40, breaks: 1_000)
        async let first = SharedStore.backup(ref: ref, circleId: "default", engine: engine)
        await until("it is on its way") { !wire.relayKeys(prefix: "haven/media/\(ref).p/").isEmpty }
        async let second = SharedStore.backup(ref: ref, circleId: "default", engine: engine)
        let both = await (first, second)
        XCTAssertTrue(both.0 && both.1)
        let sizes = try XCTUnwrap(VideoFront.sizes(manifest: XCTUnwrap(wire.relayData("haven/media/\(ref)")).dropFirst(SharedStore.manifestMagic.count)))
        for (i, n) in sizes.enumerated() { XCTAssertEqual(wire.relayData("haven/media/\(ref).p/\(i)")?.count, n, "part \(i)") }
        XCTAssertEqual(wire.requests(method: "PUT").filter { $0.path.contains("\(ref).p/") }.count, sizes.count, "no part twice")
    }

    /// A photo too large for the connection to carry in one go gets there as well.
    func testAPhotoThatIsTooMuchAtOnceGoesInParts() async throws {
        startRelay()
        SharedStore.testParts(clockSpeed: 40)
        defer { SharedStore.testParts(); FakeWire.shared.uplink = nil }
        let wire = FakeWire.shared
        var data = Data(count: 3 * 1024 * 1024)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        let ref = MediaStore.contentRef(.file, data)
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        defer { MediaStore.shared.delete(ref) }
        wire.uplink = .init(rate: 25_000, speedup: 40, breaks: 1_000)
        _ = await FeedStore.shared.postNow("photo \(UUID().uuidString.prefix(6))", media: [ref])
        await until("it is there") { wire.relayData("haven/media/\(ref)") != nil }
        XCTAssertFalse(wire.relayKeys(prefix: "haven/media/\(ref).p/").isEmpty)
    }

    /// In the half minute older versions give there is no time to sit out an outage: it stops, and nothing is lost.
    func testWithoutPermissionToStayAnOutageEndsTheTryAndOpeningHavenGoesOn() async throws {
        startRelay()
        let wire = FakeWire.shared
        var data = Data(count: 200_000)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        let ref = MediaStore.contentRef(.video, data)
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        defer { MediaStore.shared.delete(ref) }
        wire.unreachable = true
        BackgroundPosting.shared.testRights = PostingRights(open: false, extraTime: true)
        _ = await FeedStore.shared.postNow("later \(UUID().uuidString.prefix(6))", media: [ref])
        await until("the try is over") { MediaBackupQueue.shared.hasFreshPending && !MediaBackupQueue.shared.freshBusy }
        wire.unreachable = false
        BackgroundPosting.shared.testRights = nil
        MediaBackupQueue.shared.tryAgainNow(engine: try XCTUnwrap(FeedStore.shared.engineForUploads))
        await until("it is there") { wire.relayData("haven/media/\(ref)") != nil }
    }

    /// Nobody can take it: iOS is not kept waiting, and the post stays in line.
    func testACircleWithoutARelayDoesNotKeepHavenAwake() async throws {
        let left = BackgroundPosting.shared.left()
        XCTAssertEqual(left.files, 0)
        XCTAssertEqual(PostingEnd.now(left, open: false), .done)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
    var count: Int { lock.withLock { n } }
}
private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [Double] = []
    func add(_ d: Double) { lock.withLock { v.append(d) } }
    var all: [Double] { lock.withLock { v } }
}

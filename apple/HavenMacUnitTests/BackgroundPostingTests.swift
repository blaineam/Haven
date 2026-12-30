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

    private struct Seen { var times: [Double] = [], corners: [[Double]] = [], size = CGSize.zero, soundSeconds = 0.0 }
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
        if let a = try await asset.loadTracks(withMediaType: .audio).first { seen.soundSeconds = try await a.load(.timeRange).duration.seconds }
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

    // MARK: sending

    private let relay = String(repeating: "e7", count: 32)
    private func startRelay() {
        FakeWire.shared.install()
        SharedStore.clearAllHttpUrlBad(); RelayHealth.shared.resetBackoffs()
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
}
private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [Double] = []
    func add(_ d: Double) { lock.withLock { v.append(d) } }
    var all: [Double] { lock.withLock { v } }
}

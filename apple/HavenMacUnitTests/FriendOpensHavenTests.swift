import XCTest
import AppKit
import AVFoundation
import Security
@testable import HavenUITestHost

/// Dec 30, 2026: "My friends gave up on Haven because nothing ever loads." What a friend sees after opening Haven, over a
/// slow link and with one of the circle's two relays away.
///
/// The limits are the ones Haven promises (Dec 30, 2026): a post shows within `showsWithin` seconds and a video plays within
/// `playsWithin`. They are measured on `link`, 8 Mbit/s down with 120 ms to the relay, which is a phone on an ordinary
/// mobile connection; on half of that a video still starts in time, and a post's text always does. Without a relay the
/// author's own device sends the files, and then only while it is awake: no test can promise a time for that.
@MainActor
final class FriendOpensHavenTests: XCTestCase {
    private let wire = FakeWire.shared
    private let near = String(repeating: "e1", count: 32), away = String(repeating: "e2", count: 32)
    /// 8 Mbit/s and 120 ms: a phone on an ordinary mobile connection.
    private let link = SlowLink(latency: 0.12, bytesPerSecond: 1_000_000)
    private let showsWithin = 5.0, playsWithin = 30.0
    private var made: [String] = []

    override func setUp() async throws {
        _ = await Harness.feed()
        wire.install()
        SharedStore.clearAllHttpUrlBad()
        SharedStore.clearRefusals()   // and what earlier tests asked of the relay counts no more
        RelayHealth.shared.resetBackoffs()
        let r = RelayMailboxStore.shared
        for (hex, base) in [(near, FakeWire.relayBase), (away, FakeWire.relay2Base)] {
            r.add(circleId: "default", nodeHex: hex)
            r.setHttpInterface(hex, urls: [base], token: "tok-\(hex.prefix(2))")
            RelayEnrollment.confirm(hex)
        }
        FeedStore.shared.setActiveCircle("default")
        FeedStore.shared.debugAssumeTransport = true
        await Harness.afterTheLastTest()
    }
    override func tearDown() async throws {
        FeedStore.shared.debugAssumeTransport = false
        let r = RelayMailboxStore.shared
        for hex in [near, away] { r.eraseNow(hex); r.dropErased(hex); r.unforget(hex) }
        r.setDefault(nil)
        wire.uninstall()
        for ref in made { MediaStore.shared.delete(ref) }
    }

    private func blob(_ bytes: Int, _ kind: MediaKind) -> (ref: String, data: Data) {
        var d = Data()
        if kind == .image {   // opens as a picture, the way every still does
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            d = rep.representation(using: .jpeg, properties: [:])!
        }
        var rest = Data(count: max(16, bytes - d.count))
        rest.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        d += rest
        return (MediaStore.contentRef(kind, d), d)
    }
    /// `keysLast`: a relay lists by name, and names say nothing about what is a key, so the one that opens everything else
    /// can stand anywhere in the list. At its end is the worst a new friend can meet.
    private func park(_ peer: Peer, keysLast: Bool? = nil) {
        for env in peer.engine.syncEnvelopes(circleId: "default") {
            var name = SharedStore.mailboxKeyHint(circleId: "default", env: env)
            if let keysLast, env.first == 0x03 || env.first == 0x04 {
                let hash = name.split(separator: "/").last!
                name = "haven/mailbox/default/" + (keysLast ? "ffff" : "0000") + hash.dropFirst(4)
            }
            wire.putRelay(name, env)
        }
    }
    private func onRelay(_ peer: Peer, _ f: (ref: String, data: Data)) throws -> String {
        wire.putRelay("haven/media/\(f.ref)", try peer.engine.sealCircleMedia(circleId: "default", data: f.data))
        made.append(f.ref)
        return f.ref
    }
    private func write(_ peer: Peer, _ body: String, _ media: [String] = [], ago: UInt64 = 0) throws {
        _ = try peer.engine.post(circleId: "default", body: body, media: media, music: nil, retentionSecs: nil, story: false,
                                 muteVideo: false, createdAt: UInt64(Date().timeIntervalSince1970 * 1000) - ago)
    }
    /// Seconds until `cond`, or nil after `limit`.
    private func seconds(_ limit: Double, from t0: Date, _ cond: () -> Bool) async -> Double? {
        while !cond() {
            if Date().timeIntervalSince(t0) > limit { return nil }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return Date().timeIntervalSince(t0)
    }
    private func here(_ refs: [String]) -> Bool { refs.allSatisfy { MediaStore.shared.hasLocalFile($0) } }

    func testAPostWithEighteenPhotosAndVideosLoadsOnASlowLinkWithOneRelayAway() async throws {
        let store = FeedStore.shared, tag = UUID().uuidString.prefix(6)
        let ann = Peer(byte: 0xC1, name: "Ann")
        await ann.befriend(store)
        // An older post with one video: the one the friend is looking at.
        let lookedAt = try onRelay(ann, blob(1_500_000, .video)), itsStill = try onRelay(ann, blob(30_000, .image))
        try write(ann, "looked at \(tag)", [itsStill, MediaVariants.posterMarker(video: lookedAt, poster: itsStill), lookedAt], ago: 3_600_000)
        // The newest: 12 photos and 6 videos, each with its small still.
        var media: [String] = [], stills = [itsStill], videos: [String] = [], photos: [String] = []
        for i in 0..<18 {
            if i % 3 == 0 {
                let v = try onRelay(ann, blob(2_500_000, .video)), p = try onRelay(ann, blob(30_000, .image))
                media += [p, MediaVariants.posterMarker(video: v, poster: p), v]
                stills.append(p); videos.append(v)
            } else {
                let ph = try onRelay(ann, blob(250_000, .image)), t = try onRelay(ann, blob(12_000, .image))
                media += [ph, MediaVariants.thumbMarker(content: ph, thumb: t)]
                stills.append(t); photos.append(ph)
            }
        }
        try write(ann, "eighteen \(tag)", media)
        park(ann)
        link.silent = [FakeWire.relay2Host]
        link.stuck = [videos[0]]   // one file that never comes
        link.install()
        SharedStore.clearAllHttpUrlBad()   // what an earlier test left behind

        let t0 = Date()
        let pull = Task { await store.pullMailbox(circleIds: ["default"]) }
        let text = await seconds(60, from: t0) { ["looked at", "eighteen"].allSatisfy { b in store.items.contains { $0.body == "\(b) \(tag)" && !$0.isMe } } }
        // The friend has scrolled to it: the window of the test shows the newest post's grid, and all of that is on screen too.
        for ref in photos + videos { store.setOnScreen(ref, false) }
        store.setOnScreen(lookedAt, true)
        defer { store.setOnScreen(lookedAt, false) }
        let allStills = await seconds(90, from: t0) { self.here(stills) }
        let onScreen = await seconds(90, from: t0) { self.here([lookedAt]) }
        let videosBefore = videos.filter { MediaStore.shared.hasLocalFile($0) }.count
        let rest = await seconds(150, from: t0) { self.here(photos + videos.dropFirst()) }
        print("LOADS text=\(text ?? -1) stills=\(allStills ?? -1) onScreen=\(onScreen ?? -1) rest=\(rest ?? -1) videosBeforeOnScreen=\(videosBefore)")
        XCTAssertLessThan(try XCTUnwrap(text, "the text never came"), showsWithin, "text and people")
        XCTAssertLessThan(try XCTUnwrap(allStills, "the stills never came"), 20, "a still for every photo and video")   // 3 to 5; once 17 on a starved test Mac
        XCTAssertLessThan(try XCTUnwrap(onScreen, "the video on screen never came"), playsWithin, "the post on screen")
        XCTAssertLessThanOrEqual(videosBefore, 2, "what is on screen does not wait for the rest of the feed")
        XCTAssertLessThan(try XCTUnwrap(rest, "one stuck file held up the others"), 60, "everything else, 16 MB of it")
        XCTAssertFalse(here([videos[0]]))
        _ = await pull.value
    }

    /// A playable two-second clip with its index first, made `bytes` long by padding at its end.
    private func clip(_ bytes: Int) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("long-\(UUID().uuidString).mp4")
        let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
        w.shouldOptimizeForNetworkUse = true
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 96, AVVideoHeightKey: 64])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: 96, kCVPixelBufferHeightKey as String: 64])
        w.add(input)
        XCTAssertTrue(w.startWriting())
        w.startSession(atSourceTime: .zero)
        for i in 0..<20 {
            while !input.isReadyForMoreMediaData { await Task.yield() }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 96, 64, kCVPixelFormatType_32ARGB, nil, &pb)
            frames.append(try XCTUnwrap(pb), withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 10))
        }
        input.markAsFinished()
        await w.finishWriting()
        XCTAssertEqual(w.status, .completed)
        let size = try XCTUnwrap(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd()
        let pad = bytes - size
        var box = Data([UInt8(pad >> 24 & 255), UInt8(pad >> 16 & 255), UInt8(pad >> 8 & 255), UInt8(pad & 255)]) + Data("free".utf8)
        var rest = Data(count: pad - 8)
        rest.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        box += rest
        try h.write(contentsOf: box)
        try h.close()
        return url
    }
    /// `peer`'s post with one long video, stored the way an upload leaves it: 8 MB windows and their manifest.
    private func postLongVideo(_ peer: Peer, _ body: String, bytes: Int, sayPieces: Bool = true,
                               damage: Int? = nil) async throws -> (video: String, media: [String]) {
        let url = try await clip(bytes)
        defer { try? FileManager.default.removeItem(at: url) }
        let plain = try Data(contentsOf: url)
        let video = MediaStore.contentRef(.video, plain), still = try onRelay(peer, blob(30_000, .image))
        var sealed = try peer.engine.sealCircleMedia(circleId: "default", data: plain)
        if let damage { sealed[sealed.startIndex + damage] ^= 1 }
        var sizes: [Int] = [], at = sealed.startIndex
        while at < sealed.endIndex {
            let end = min(at + SharedStore.mediaChunkBytes, sealed.endIndex)
            wire.putRelay("haven/media/\(video).p/\(sizes.count)", Data(sealed[at..<end]))
            sizes.append(end - at); at = end
        }
        let manifest: [String: Any] = ["v": 1, "chunks": sizes.count, "total": sealed.count, "sizes": sizes]
        wire.putRelay("haven/media/\(video)", SharedStore.manifestMagic + (try JSONSerialization.data(withJSONObject: manifest)))
        made.append(video)
        var media = [still, MediaVariants.posterMarker(video: video, poster: still), video]
        if sayPieces { media.append(try XCTUnwrap(mediaPiecesEntry(video: video, poster: still, path: url.path))) }
        try write(peer, body, media)
        return (video, media)
    }

    /// 36 MB, about two minutes as Haven compresses: all of it takes 36 seconds here. It plays long before that, and it
    /// goes on playing when the file lands.
    func testALongVideoPlaysWhileTheRestOfItLoads() async throws {
        let store = FeedStore.shared, tag = UUID().uuidString.prefix(6)
        let eve = Peer(byte: 0xC3, name: "Eve")
        await eve.befriend(store)
        let (video, media) = try await postLongVideo(eve, "long \(tag)", bytes: 36_000_000)
        XCTAssertEqual(MediaVariants.displayRefs(media), [video])
        park(eve)
        link.silent = [FakeWire.relay2Host]
        link.install()
        let t0 = Date()
        let pull = Task { await store.pullMailbox(circleIds: ["default"]) }
        let text = await seconds(60, from: t0) { store.items.contains { $0.body == "long \(tag)" } }
        let post = try XCTUnwrap(store.items.first { $0.body == "long \(tag)" }, "the post never came")
        XCTAssertEqual(post.media, media, "the post still says how to play it")
        // What its placeholder does when it is on screen.
        store.setOnScreen(video, true)
        VideoStreams.shared.watch(video, in: post.media)
        defer { store.setOnScreen(video, false) }
        _ = await seconds(90, from: t0) { VideoStreams.shared.video(video) != nil || self.here([video]) }
        let early = VideoStreams.shared.video(video)
        let player = early.map { AVPlayer(playerItem: AVPlayerItem(asset: $0.asset(video))) }
        player?.isMuted = true
        player?.actionAtItemEnd = .pause
        player?.play()
        if let player { StreamedVideo.startSoon(player) }
        let plays = await seconds(60, from: t0) { (player?.currentTime().seconds ?? 0) > 0.2 }
        let playedBeforeItWasHere = !here([video])
        let whole = await seconds(120, from: t0) { self.here([video]) }
        print("LOADS long text=\(text ?? -1) plays=\(plays ?? -1) whole=\(whole ?? -1)")
        XCTAssertLessThan(try XCTUnwrap(text), showsWithin)
        XCTAssertNotNil(early, "it was only there once all of it was")
        XCTAssertLessThan(try XCTUnwrap(plays, "it never played: \(String(describing: player?.currentItem?.error))"), playsWithin)
        XCTAssertTrue(playedBeforeItWasHere)
        XCTAssertNotNil(whole, "the download still ends with the whole, checked file")
        XCTAssertTrue(MediaStore.verify(video, try XCTUnwrap(MediaStore.shared.rawBytes(video))))
        let rest = await seconds(200, from: t0) { early?.here == early?.total }
        XCTAssertNotNil(rest, "whoever is watching gets the rest too")
        XCTAssertNil(player?.currentItem?.error)
        _ = await pull.value
    }

    /// Bytes the author did not sign are not shown for a moment, however early.
    func testADamagedBeginningIsNeverPlayed() async throws {
        let store = FeedStore.shared, tag = UUID().uuidString.prefix(6)
        let mal = Peer(byte: 0xC4, name: "Mal")
        await mal.befriend(store)
        let (video, media) = try await postLongVideo(mal, "bad \(tag)", bytes: 12_000_000, damage: 300_000)
        park(mal)
        await store.pullMailbox(circleIds: ["default"])
        store.setOnScreen(video, true)
        VideoStreams.shared.watch(video, in: media)
        defer { store.setOnScreen(video, false) }
        let shown = await seconds(12, from: Date()) { VideoStreams.shared.video(video) != nil || self.here([video]) }
        XCTAssertNil(shown)
        XCTAssertGreaterThan(wire.requests(method: "GET").filter { $0.path.contains("\(video).p/") }.count, 1, "it was downloaded")
    }

    /// Away for a while: more is waiting than one pass takes. It used to come 200 files at a time, 45 seconds apart.
    func testAFriendWhoWasAwayGetsEverythingInOneGo() async throws {
        try await comesBack(to: Peer(byte: 0xC2, name: "Ben"), keysLast: false, first: showsWithin)
    }
    /// Someone new to the circle, whose key comes after everything it opens. With 200 files a pass nothing opened, so
    /// Haven took it for an idle relay and stopped there.
    func testANewFriendWhoseKeyComesLastStillGetsEverything() async throws {
        try await comesBack(to: Peer(byte: 0xC4, name: "Cleo"), keysLast: true, first: 20)
    }
    private func comesBack(to friend: Peer, keysLast: Bool, first within: Double) async throws {
        let store = FeedStore.shared, tag = UUID().uuidString.prefix(6)
        await friend.befriend(store)
        let posts = 450
        for i in 0..<posts { try write(friend, "day \(tag) \(i)", ago: UInt64(posts - i) * 60_000) }
        park(friend, keysLast: keysLast)
        link.silent = [FakeWire.relay2Host]
        link.install()
        store.setForeground(true)
        SharedStore.clearAllHttpUrlBad()   // what an earlier test left behind
        let t0 = Date()
        let pull = Task { await store.pullMailbox(circleIds: ["default"]) }
        func count() -> Int { store.items.filter { $0.body.hasPrefix("day \(tag)") }.count }
        let first = await seconds(60, from: t0) { count() > 0 }
        let all = await seconds(120, from: t0) { count() == posts }
        print("LOADS away keysLast=\(keysLast) first=\(first ?? -1) all=\(all ?? -1) have=\(count())")
        XCTAssertLessThan(try XCTUnwrap(first, "nothing came"), within, "the first posts show while the rest still comes")
        XCTAssertLessThan(try XCTUnwrap(all, "only \(count()) of \(posts) came"), 30)
        _ = await pull.value
    }

    /// Leaving the Wi-Fi: what was still under way there fails after the switch, and must not close the relay on the new way.
    func testAFailureFromBeforeTheSwitchDoesNotCloseTheRelay() async throws {
        wire.unreachable = true
        SlowLink(latency: 1, bytesPerSecond: 1_000_000).install()
        let late = Task { await SharedStore.uploadEvent(circleId: "default", env: Data(UUID().uuidString.utf8)) }
        try await Task.sleep(nanoseconds: 300_000_000)
        wire.unreachable = false
        SharedStore.clearAllHttpUrlBad()   // what the switch does
        _ = await late.value
        XCTAssertFalse(SharedStore.httpUrlBad(FakeWire.relayBase))
    }

    /// The card is drawn anew when its still arrives, and the old view goes after the new one has come.
    func testAFileStaysOnScreenUntilTheLastViewOfItIsGone() {
        let store = FeedStore.shared, ref = blob(100, .video).ref, old = UUID(), new = UUID()
        store.setOnScreen(ref, true, by: old)
        store.setOnScreen(ref, true, by: new)
        store.setOnScreen(ref, false, by: old)
        XCTAssertTrue(store.mediaOnScreen.contains(ref))
        store.setOnScreen(ref, false, by: new)
        XCTAssertFalse(store.mediaOnScreen.contains(ref))
    }
}

import XCTest
import AppKit
import Security
@testable import HavenUITestHost

/// Dec 30, 2026: "My friends gave up on Haven because nothing ever loads." What a friend sees after opening Haven, over a
/// slow link and with one of the circle's two relays away. The limits are the point of these tests: they hold with room
/// to spare here, and the version before them misses every one.
extension FeedStore { func setOnScreen(_ ref: String, _ on: Bool) {} }

@MainActor
final class FriendOpensHavenTests: XCTestCase {
    private let wire = FakeWire.shared
    private let near = String(repeating: "e1", count: 32), away = String(repeating: "e2", count: 32)
    /// 8 Mbit/s and 120 ms: a phone on an ordinary mobile connection.
    private let link = SlowLink(latency: 0.12, bytesPerSecond: 1_000_000)
    private var made: [String] = []

    override func setUp() async throws {
        _ = await Harness.feed()
        wire.install()
        SharedStore.clearAllHttpUrlBad()
        RelayHealth.shared.resetBackoffs()
        let r = RelayMailboxStore.shared
        for (hex, base) in [(near, FakeWire.relayBase), (away, FakeWire.relay2Base)] {
            r.add(circleId: "default", nodeHex: hex)
            r.setHttpInterface(hex, urls: [base], token: "tok-\(hex.prefix(2))")
            RelayEnrollment.confirm(hex)
        }
        FeedStore.shared.setActiveCircle("default")
        FeedStore.shared.debugAssumeTransport = true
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
    private func park(_ peer: Peer) {
        for env in peer.engine.syncEnvelopes(circleId: "default") { wire.putRelay(SharedStore.mailboxKeyHint(circleId: "default", env: env), env) }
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

        let t0 = Date()
        let pull = Task { await store.pullMailbox(circleIds: ["default"]) }
        let text = await seconds(60, from: t0) { ["looked at", "eighteen"].allSatisfy { b in store.items.contains { $0.body == "\(b) \(tag)" && !$0.isMe } } }
        store.setOnScreen(lookedAt, true)
        defer { store.setOnScreen(lookedAt, false) }
        let allStills = await seconds(90, from: t0) { self.here(stills) }
        let onScreen = await seconds(90, from: t0) { self.here([lookedAt]) }
        let videosBefore = videos.filter { MediaStore.shared.hasLocalFile($0) }.count
        let rest = await seconds(150, from: t0) { self.here(photos + videos.dropFirst()) }
        print("LOADS text=\(text ?? -1) stills=\(allStills ?? -1) onScreen=\(onScreen ?? -1) rest=\(rest ?? -1) videosBeforeOnScreen=\(videosBefore)")
        XCTAssertLessThan(try XCTUnwrap(text, "the text never came"), 4, "text and people")
        XCTAssertLessThan(try XCTUnwrap(allStills, "the stills never came"), 12, "a still for every photo and video")
        XCTAssertLessThan(try XCTUnwrap(onScreen, "the video on screen never came"), 20, "the post on screen")
        XCTAssertLessThanOrEqual(videosBefore, 2, "what is on screen does not wait for the rest of the feed")
        XCTAssertLessThan(try XCTUnwrap(rest, "one stuck file held up the others"), 60, "everything else, 16 MB of it")
        XCTAssertFalse(here([videos[0]]))
        _ = await pull.value
    }

    /// Away for a while: more is waiting than one pass takes. It used to come 200 files at a time, 45 seconds apart.
    func testAFriendWhoWasAwayGetsEverythingInOneGo() async throws {
        let store = FeedStore.shared, tag = UUID().uuidString.prefix(6)
        let ben = Peer(byte: 0xC2, name: "Ben")
        await ben.befriend(store)
        let posts = 450
        for i in 0..<posts { try write(ben, "day \(tag) \(i)", ago: UInt64(posts - i) * 60_000) }
        park(ben)
        link.silent = [FakeWire.relay2Host]
        link.install()
        store.setForeground(true)
        let t0 = Date()
        let pull = Task { await store.pullMailbox(circleIds: ["default"]) }
        func count() -> Int { store.items.filter { $0.body.hasPrefix("day \(tag)") }.count }
        let first = await seconds(60, from: t0) { count() > 0 }
        let all = await seconds(120, from: t0) { count() == posts }
        print("LOADS away first=\(first ?? -1) all=\(all ?? -1) have=\(count())")
        XCTAssertLessThan(try XCTUnwrap(first), 6, "the first posts show while the rest still comes")
        XCTAssertLessThan(try XCTUnwrap(all, "only \(count()) of \(posts) came"), 60)
        _ = await pull.value
    }
}

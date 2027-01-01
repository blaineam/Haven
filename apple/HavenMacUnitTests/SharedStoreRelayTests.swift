import XCTest
import AppKit
import Security
@testable import HavenUITestHost

/// A circle served by TWO relays over the in-process wire: media reaches both, a relay that lost a
/// blob gets a ciphertext copy from the one that holds it, and one relay's refusal or outage never
/// takes the other down with it.
@MainActor
final class SharedStoreRelayTests: XCTestCase {
    private let wire = FakeWire.shared
    private let relayA = String(repeating: "e1", count: 32)
    private let relayB = String(repeating: "e2", count: 32)
    /// Its own circle, with nobody else in it: a file is sealed to every member, so in the shared circle the classes
    /// before this one fill, a small photo grows past what the nearly-full relay here still takes.
    private var circle = ""

    override func setUp() async throws {
        _ = await Harness.feed()
        wire.install()
        SharedStore.clearAllHttpUrlBad()
        RelayHealth.shared.resetBackoffs()
        let made = await FeedStore.shared.createCircleNow(name: "Relay tests")
        circle = try XCTUnwrap(made)
        // Earlier classes leave uploads queued; these tests count the queue.
        MediaBackupQueue.shared.giveUpAuthored(before: .max) { _, _ in true }
        SharedStore.clearRefusals()
        let r = RelayMailboxStore.shared
        for (hex, base) in [(relayA, FakeWire.relayBase), (relayB, FakeWire.relay2Base)] {
            r.add(circleId: self.circle, nodeHex: hex)
            r.setHttpInterface(hex, urls: [base], token: "tok-\(hex.prefix(2))")
            RelayEnrollment.confirm(hex)
        }
        await Harness.afterTheLastTest()
    }
    override func tearDown() async throws {
        let r = RelayMailboxStore.shared
        for hex in [relayA, relayB] { r.eraseNow(hex); r.dropErased(hex); r.unforget(hex) }
        r.setDefault(nil)
        wire.uninstall()
    }

    private func jpeg(_ tag: String) -> (ref: String, data: Data) {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        var d = rep.representation(using: .jpeg, properties: [:])!
        d.append(contentsOf: (tag + UUID().uuidString).utf8)
        return (MediaStore.contentRef(.image, d), d)
    }
    private func until(_ what: String, timeout: TimeInterval = 60, _ cond: @escaping @MainActor () -> Bool) async {
        await Harness.until(FeedStore.shared, timeout: timeout, what, cond)
    }
    private func anyEngine() throws -> Engine {
        Engine(try HavenSocial(accountSeed: try XCTUnwrap(AccountStore.storedSeed())))
    }
    private func hold(_ ref: String, host: String) -> Bool { wire.relayData("haven/media/\(ref)", host: host) != nil }

    /// Post a blob so BOTH relays hold it, then drop the plaintext and relay B's copy.
    private func strand(_ ref: String, _ data: Data) async {
        let store = FeedStore.shared
        store.setActiveCircle(self.circle)
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        _ = await store.postNow("two relays \(ref.prefix(6))", media: [ref])
        await until("both relays hold the blob") { self.hold(ref, host: FakeWire.relayHost) && self.hold(ref, host: FakeWire.relay2Host) }
        await until("the upload queue drains") { !MediaBackupQueue.shared.hasPending(ref) }
        wire.removeRelay(prefix: "haven/media/\(ref)", host: FakeWire.relay2Host)
        MediaBackupLedger.forget(ref)
        MediaBackupBackoff.recordLanded(ref)
        MediaStore.shared.delete(ref)
    }

    func testARelayThatLostABlobGetsACiphertextCopyFromTheOneThatHasIt() async throws {
        let (ref, data) = jpeg("mirror")
        await strand(ref, data)
        XCTAssertFalse(MediaStore.shared.hasLocalFile(ref), "the plaintext is gone: nothing can be re-sealed")
        XCTAssertFalse(hold(ref, host: FakeWire.relay2Host))

        let ok = await SharedStore.backup(ref: ref, circleId: self.circle, engine: try anyEngine())
        XCTAssertTrue(ok)
        XCTAssertEqual(wire.relayData("haven/media/\(ref)", host: FakeWire.relay2Host), wire.relayData("haven/media/\(ref)"),
                       "the very same sealed bytes were copied across")
        XCTAssertTrue(MediaBackupLedger.has(relayB, ref))
        XCTAssertNotEqual(wire.relayData("haven/media/\(ref)", host: FakeWire.relay2Host), data, "relays only ever hold ciphertext")

        // Everyone holds it now: a second pass is a no-op that asks nobody.
        // (The post itself may still be on its way to the relays: such a request in between says nothing, so look again.)
        var asked = 1
        for _ in 0..<20 where asked > 0 {
            let before = wire.requests().count
            let again = await SharedStore.backup(ref: ref, circleId: self.circle, engine: try anyEngine())
            XCTAssertTrue(again)
            asked = wire.requests().count - before
            if asked > 0 { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertEqual(asked, 0, "a fully-confirmed blob costs no traffic")
    }

    func testNothingToCopyFromIsAStallNotASuccess() async throws {
        let (ref, data) = jpeg("stall")
        await strand(ref, data)
        wire.removeRelay(prefix: "haven/media/\(ref)", host: FakeWire.relayHost)   // now NOBODY holds it
        MediaBackupLedger.forget(ref)
        let ok = await SharedStore.backup(ref: ref, circleId: self.circle, engine: try anyEngine())
        XCTAssertFalse(ok, "no relay holds it and it can't be re-sealed")
        XCTAssertTrue(MediaBackupBackoff.shouldSkip(ref), "…so the sweep backs off instead of re-probing every pass")
        MediaBackupBackoff.recordLanded(ref)
    }

    func testAnUnreachableOrRefusingSecondRelayDoesNotBlockTheFirst() async throws {
        let (ref, data) = jpeg("down")
        await strand(ref, data)
        // B is down: A already holds it, so the pass succeeds and B is marked bad for a while.
        wire.unreachable2 = true
        let ok = await SharedStore.backup(ref: ref, circleId: self.circle, engine: try anyEngine())
        XCTAssertTrue(ok)
        XCTAssertTrue(SharedStore.httpUrlBad(FakeWire.relay2Base), "a dead relay is skipped for a while")
        XCTAssertFalse(SharedStore.httpUrlBad(FakeWire.relayBase))
        XCTAssertFalse(hold(ref, host: FakeWire.relay2Host))

        // B answers but refuses us: reachable, not an outage.
        wire.unreachable2 = false
        SharedStore.clearAllHttpUrlBad()
        wire.refuse2 = true
        let refused = await SharedStore.backup(ref: ref, circleId: self.circle, engine: try anyEngine())
        XCTAssertTrue(refused, "the blob is safe on A either way")
        XCTAssertFalse(SharedStore.httpUrlBad(FakeWire.relay2Base), "a refusal is not an outage")
        XCTAssertFalse(hold(ref, host: FakeWire.relay2Host))

        // And once B takes us again the copy lands.
        wire.refuse2 = false
        RelayHealth.shared.resetBackoffs()
        SharedStore.clearAllHttpUrlBad()
        MediaBackupLedger.forget(ref)
        let healed = await SharedStore.backup(ref: ref, circleId: self.circle, engine: try anyEngine())
        XCTAssertTrue(healed)
        await until("relay B receives the mirror") { self.hold(ref, host: FakeWire.relay2Host) }
        MediaBackupBackoff.recordLanded(ref)
    }

    func testAChunkedBlobIsMirroredWindowByWindowManifestLast() async throws {
        // 17 MB seals into three 8 MB windows plus a manifest.
        var big = Data(count: 17 * 1024 * 1024)
        big.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        let ref = MediaStore.contentRef(.file, big)
        await strand(ref, big)
        XCTAssertFalse(wire.relayKeys(prefix: "haven/media/\(ref).p/").isEmpty, "the original upload was chunked")
        XCTAssertTrue(wire.relayKeys(prefix: "haven/media/\(ref)", host: FakeWire.relay2Host).isEmpty)

        let ok = await SharedStore.backup(ref: ref, circleId: self.circle, engine: try anyEngine())
        XCTAssertTrue(ok)
        let windows = wire.relayKeys(prefix: "haven/media/\(ref).p/")
        XCTAssertEqual(wire.relayKeys(prefix: "haven/media/\(ref).p/", host: FakeWire.relay2Host), windows, "every window was copied")
        XCTAssertEqual(wire.relayData("haven/media/\(ref)", host: FakeWire.relay2Host), wire.relayData("haven/media/\(ref)"), "…and the manifest")
        for k in windows { XCTAssertEqual(wire.relayData(k, host: FakeWire.relay2Host), wire.relayData(k)) }
        XCTAssertTrue(MediaBackupLedger.has(relayB, ref))
    }

    // MARK: a post with several videos (Dec 29, 2026)

    private func blob(_ bytes: Int, _ kind: MediaKind) -> (ref: String, data: Data) {
        var d = Data(count: bytes)
        d.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        return (MediaStore.contentRef(kind, d), d)
    }
    /// Three videos (one in several parts) picked before two photos.
    private func severalVideos() -> (media: [String], videos: [String], photos: [String]) {
        let videos = [blob(9 * 1024 * 1024, .video), blob(300_000, .video), blob(200_000, .video)]
        let photos = [jpeg("p1"), jpeg("p2")]
        for f in videos + photos { XCTAssertTrue(MediaStore.shared.store(f.ref, f.data)) }
        return ((videos + photos).map(\.ref), videos.map(\.ref), photos.map(\.ref))
    }
    private func holds(_ refs: [String], _ host: String = FakeWire.relayHost) -> Bool { refs.allSatisfy { hold($0, host: host) } }
    private func post(_ media: [String]) async throws -> String {
        FeedStore.shared.setActiveCircle(self.circle)
        let id = await FeedStore.shared.postNow("several videos \(UUID().uuidString.prefix(6))", media: media)
        return try XCTUnwrap(id)
    }

    /// One relay is dead. It used to be asked for every file before the next could start, and each file it failed took
    /// a wait of its own. The post is through as soon as ONE relay has it, photos first, and all counts agree on the way.
    func testAPostWithSeveralVideosIsThroughOnceOneRelayHasItAndTheCountsAgree() async throws {
        // The pill counts all that is on its way, and other tests' posts may still be.
        MediaBackupQueue.shared.giveUpAuthored(before: .max) { _, _ in true }
        let (media, videos, photos) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        wire.unreachable2 = true
        var seen: [Int] = [], disagreed: [String] = []
        let watch = BackgroundUploader.shared.$progress.sink { p in
            MainActor.assumeIsolated {
                guard let pill = p.mediaUploaded(self.circle), pill.total == media.count else { return }
                seen.append(pill.done)
                let waiting = MediaBackupQueue.shared.freshPending(media, circleId: self.circle)
                let page = BackupDetailView.have(media, waiting: waiting) { MediaBackupLedger.destinations(for: $0).contains(self.relayA) }
                let notice = HeldPostNotice.progress(media, waiting: waiting, uploading: nil, part: 0)
                // The page counts the file in hand the moment the relay has it, the pill right after.
                let inHand = MediaBackupQueue.shared.freshUploading.map { MediaBackupLedger.destinations(for: $0).contains(self.relayA) } ?? false
                if page != pill.done + (inHand ? 1 : 0) || notice.done != pill.done || notice.total != pill.total {
                    disagreed.append("pill \(pill) page \(page) notice \(notice)")
                }
            }
        }
        defer { watch.cancel() }
        let id = try await post(media)
        await until("one relay has all of it") { self.holds(media) && MediaBackupQueue.shared.freshPending(media, circleId: self.circle).isEmpty }
        await until("friends are told") { !HeldPostStore.shared.isHeld(id) }
        XCTAssertNil(BackgroundUploader.shared.progress.mediaUploaded(self.circle), "nothing of it is waiting any more")
        XCTAssertEqual(disagreed, [])
        XCTAssertGreaterThanOrEqual(seen.count, 2)
        XCTAssertEqual(seen, seen.sorted(), "the count only goes up")

        let puts = wire.requests(method: "PUT", host: FakeWire.relayHost).map(\.path)
        func at(_ ref: String) -> Int { puts.firstIndex { $0 == "/k/haven/media/\(ref)" } ?? .max }
        XCTAssertLessThan(photos.map(at).max()!, videos.map(at).min()!, "a photo doesn't stand behind the videos")

        // The other relay comes back: it still gets its copies, without the post waiting for them.
        XCTAssertFalse(holds([videos[0]], FakeWire.relay2Host))
        wire.unreachable2 = false
        // A try from before it was back may still fail now, and close its address once more.
        for _ in 0..<3 where !holds(media, FakeWire.relay2Host) {
            SharedStore.clearAllHttpUrlBad(); RelayHealth.shared.resetBackoffs()
            for r in media {
                _ = await SharedStore.backup(ref: r, circleId: self.circle, engine: try XCTUnwrap(FeedStore.shared.engineForUploads))
            }
        }
        XCTAssertTrue(holds(media, FakeWire.relay2Host))
    }

    /// Jan 1, 2027: a small post waited two minutes. One relay takes every request and never answers; the photo is with the
    /// other one in seconds all the same.
    func testASmallPhotoIsNotHeldUpByARelayThatNeverAnswers() async throws {
        let (ref, data) = jpeg("quick")
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        defer { MediaStore.shared.delete(ref) }
        let link = SlowLink(latency: 0.3, bytesPerSecond: 200_000)
        link.silent = [FakeWire.relayHost]
        link.install()
        defer { link.hangUp(); HavenHTTP.testPace = nil }
        let t0 = Date()
        _ = try await post([ref])
        await until("it is there", timeout: 60) { self.hold(ref, host: FakeWire.relay2Host) }
        let took = Date().timeIntervalSince(t0)
        print("SHARE photo \(String(format: "%.1f", took)) s")
        XCTAssertLessThan(took, 10)
    }

    /// The same file is uploaded twice at once: it was just posted, and a friend asks for it. The first to finish clears the
    /// sealed copy away. The other read that as the relay being away, and asked it for nothing for a minute.
    func testTwoTriesAtOneFileAtOnceDoNotCloseTheRelay() async throws {
        let engine = try XCTUnwrap(FeedStore.shared.engineForUploads)
        for _ in 0..<4 {
            let f = blob(17 * 1024 * 1024, .video)
            XCTAssertTrue(MediaStore.shared.store(f.ref, f.data))
            defer { MediaStore.shared.delete(f.ref) }
            let tries = (0..<4).map { _ in
                Task { @MainActor in await SharedStore.backup(ref: f.ref, circleId: self.circle, engine: engine) }
            }
            for t in tries { _ = await t.value }
            XCTAssertTrue(holds([f.ref]) && holds([f.ref], FakeWire.relay2Host))
            XCTAssertFalse(SharedStore.httpUrlBad(FakeWire.relayBase))
            XCTAssertFalse(SharedStore.httpUrlBad(FakeWire.relay2Base))
        }
    }

    /// A hiccup in the middle of a video sends that part again. It used to close the relay's address for a minute and
    /// fail every file behind it.
    func testAHiccupInsideAVideoFailsNothing() async throws {
        let (media, _, _) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        wire.unreachable2 = true
        wire.stumble = 2
        _ = try await post(media)
        await until("all of it is there") { self.holds(media) }
        XCTAssertEqual(wire.stumble, 0)
        XCTAssertFalse(SharedStore.httpUrlBad(FakeWire.relayBase), "the address stays open")
        for r in media { XCTAssertFalse(MediaBackupBackoff.isStalled(r)) }
    }

    /// No relay at all for a while: the files wait together, none is marked down, the pill says so, and they
    /// go as soon as there is a reason to try.
    func testWhileNoRelayAnswersNoFileIsMarkedDownAndAllGoWhenItIsBack() async throws {
        let (media, _, _) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        wire.unreachable = true; wire.unreachable2 = true
        let id = try await post(media)
        await until("the pill says it is trying again") { BackgroundUploader.shared.progress.retryingCircles.contains(self.circle) }
        XCTAssertEqual(MediaBackupQueue.shared.freshPending(media, circleId: self.circle).count, media.count)
        for r in media { XCTAssertFalse(MediaBackupBackoff.shouldSkip(r), "a relay that is away is not this file's fault") }
        XCTAssertTrue(HeldPostStore.shared.isHeld(id), "friends are not told about a video they can't play")
        wire.unreachable = false
        MediaBackupQueue.shared.tryAgainNow(engine: try XCTUnwrap(FeedStore.shared.engineForUploads))
        await until("all of it is there", timeout: 20) { self.holds(media) }
        await until("friends are told") { !HeldPostStore.shared.isHeld(id) }
        XCTAssertFalse(BackgroundUploader.shared.progress.retryingCircles.contains(self.circle))
    }

    /// Haven opens and the relay does not answer in the first seconds. That used to be the only try there was for
    /// minutes, and it counted against every file: quitting and opening again just repeated it. Nobody has to do
    /// anything now.
    func testARelayThatAnswersLateAfterOpeningGetsEverythingWithNobodyTouchingAnything() async throws {
        let (media, _, _) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        RelayMailboxStore.shared.eraseNow(relayB); RelayMailboxStore.shared.dropErased(relayB)
        wire.unreachable = true
        let id = try await post(media)
        await until("the first tries failed") { BackgroundUploader.shared.progress.retryingCircles.contains(self.circle) }
        try? await Task.sleep(nanoseconds: 9_000_000_000)   // two or three more fail as well
        for r in media { XCTAssertFalse(MediaBackupBackoff.isStalled(r)) }
        wire.unreachable = false
        await until("all of it is there within one more wait", timeout: 40) { self.holds(media) }
        await until("friends are told") { !HeldPostStore.shared.isHeld(id) }
    }

    /// Dec 30, 2026: videos made smaller after posting waited in the lane for spare copies, which stands still during a
    /// call or in Low Power Mode and is in no count, while friends had already been pointed at them.
    func testSmallerCopiesOfAPostGoUpAtOnceAreCountedAndOnlyThenReplaceTheOldOnes() async throws {
        let (media, videos, _) = severalVideos()
        let smaller = [blob(90_000, .video), blob(80_000, .video)]
        for f in smaller { XCTAssertTrue(MediaStore.shared.store(f.ref, f.data)) }
        let new = smaller.map(\.ref)
        defer { for r in media + new { MediaStore.shared.delete(r) } }
        RelayMailboxStore.shared.eraseNow(relayB); RelayMailboxStore.shared.dropErased(relayB)
        let store = FeedStore.shared
        let id = try await post(media)
        await until("the post is out") { self.holds(media) && !HeldPostStore.shared.isHeld(id) }

        HeavyWorkMonitor.shared.qaCall(true)
        defer { HeavyWorkMonitor.shared.qaCall(false) }
        wire.unreachable = true
        let targets = await store.reoptimizeTargets()
        let target = try XCTUnwrap(targets.first { $0.eventId == id })
        let swapped = MediaVariants.rewriteMedia(target.media, swap: [videos[0]: new[0], videos[1]: new[1]], posters: [:])
        let applied = await store.applyReoptimized(target, media: swapped)
        XCTAssertTrue(applied)
        let edit = try XCTUnwrap(HeldPostStore.shared.items.first { $0.isSwap }, "friends keep the old copies for now")
        XCTAssertEqual(Set(try XCTUnwrap(edit.needs)), Set(new))
        await until("the pill counts them, and says it is trying again") {
            BackgroundUploader.shared.progress.mediaUploaded(self.circle)?.total == 2
                && BackgroundUploader.shared.progress.retryingCircles.contains(self.circle)
        }
        XCTAssertEqual(MediaBackupQueue.shared.freshPending(swapped, circleId: self.circle), Set(new), "what is there already isn't sent again")

        // Made smaller once more meanwhile: only the newest swap waits.
        let again = blob(70_000, .video)
        XCTAssertTrue(MediaStore.shared.store(again.ref, again.data))
        defer { MediaStore.shared.delete(again.ref) }
        let once = await store.reoptimizeTargets()
        let current = try XCTUnwrap(once.first { $0.eventId == id })
        _ = await store.applyReoptimized(current, media: MediaVariants.rewriteMedia(current.media, swap: [new[1]: again.ref], posters: [:]))
        XCTAssertEqual(HeldPostStore.shared.items.filter(\.isSwap).count, 1)

        wire.unreachable = false
        await until("they go up, call or not, with nobody touching anything", timeout: 60) { self.holds([new[0], again.ref]) }
        await until("now friends get the smaller ones") { !HeldPostStore.shared.items.contains { $0.isSwap } }
        XCTAssertTrue(holds(videos), "nothing old was taken off the relay")
        XCTAssertNil(BackgroundUploader.shared.progress.mediaUploaded(circle))
    }

    /// A copy left in that lane by an earlier version moves up once it is known that someone waits for it.
    func testAFileQueuedAsASpareCopyMovesUpWhenSomeoneWaitsForIt() async throws {
        let f = blob(50_000, .video)
        XCTAssertTrue(MediaStore.shared.store(f.ref, f.data))
        defer { MediaStore.shared.delete(f.ref) }
        let engine = try XCTUnwrap(FeedStore.shared.engineForUploads), queue = MediaBackupQueue.shared
        HeavyWorkMonitor.shared.qaCall(true)
        defer { HeavyWorkMonitor.shared.qaCall(false) }
        wire.unreachable = true; wire.unreachable2 = true
        for _ in 0..<8 { MediaBackupBackoff.recordStalled(f.ref) }
        queue.enqueue(f.ref, circleId: "default", engine: engine, mine: true)
        XCTAssertTrue(queue.freshPending([f.ref], circleId: "default").isEmpty)
        queue.enqueue(f.ref, circleId: "default", engine: engine, priority: true, media: [f.ref])
        XCTAssertEqual(queue.freshPending([f.ref], circleId: "default"), [f.ref])
        wire.unreachable = false; wire.unreachable2 = false
        queue.tryAgainNow(engine: engine)
        await until("it goes up during the call") { self.hold(f.ref, host: FakeWire.relayHost) || self.hold(f.ref, host: FakeWire.relay2Host) }
    }

    /// Two files failed earlier, over and over, and wait an hour. As soon as another one lands they go too: before,
    /// they stayed behind until the app was quit and opened again.
    func testFilesThatFailedEarlierGoAsSoonAsAnotherLands() async throws {
        let (media, videos, _) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        wire.unreachable2 = true
        for r in videos.prefix(2) { for _ in 0..<8 { MediaBackupBackoff.recordStalled(r) } }
        let hour = try XCTUnwrap(MediaBackupBackoff.earliestDue(Array(videos.prefix(2))))
        XCTAssertGreaterThan(hour, UInt64(Date().timeIntervalSince1970 * 1000) + 30 * 60_000, "the wait that held them")
        let id = try await post(media)
        await until("all of it is there, with nobody touching anything", timeout: 40) { self.holds(media) }
        await until("friends are told") { !HeldPostStore.shared.isHeld(id) }
        XCTAssertTrue(MediaBackupQueue.shared.freshPending(media, circleId: self.circle).isEmpty)
    }

    /// What was just posted never sits out a long wait, however often it failed.
    func testAFreshFileNeverWaitsLongerThanAMinute() {
        let ref = "img_" + String(repeating: "f", count: 64)
        defer { MediaBackupBackoff.recordLanded(ref) }
        for _ in 0..<12 {
            MediaBackupBackoff.recordStalled(ref, fresh: true)
            let due = MediaBackupBackoff.earliestDue([ref]) ?? 0
            XCTAssertLessThanOrEqual(due, UInt64(Date().timeIntervalSince1970 * 1000) + 60_000)
        }
    }

    /// One failed try is one strike. It was two, so the short waits were skipped: 20 s, 4 min, 16 min, an hour.
    func testAFailedTryCountsOnce() async throws {
        let (ref, data) = jpeg("once")
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        defer { MediaStore.shared.delete(ref); MediaBackupBackoff.recordLanded(ref) }
        wire.unreachable = true; wire.unreachable2 = true
        let ok = await SharedStore.backup(ref: ref, circleId: self.circle, engine: try XCTUnwrap(FeedStore.shared.engineForUploads))
        XCTAssertFalse(ok)
        let due = try XCTUnwrap(MediaBackupBackoff.earliestDue([ref]))
        XCTAssertLessThanOrEqual(due, UInt64(Date().timeIntervalSince1970 * 1000) + 5_000)
        MediaBackupBackoff.forgive([ref])
        XCTAssertFalse(MediaBackupBackoff.shouldSkip(ref))
    }

    /// The relay's disk is nearly full: it takes the photos and turns the videos down. The author is told so, the
    /// address stays open for everything else, and the videos go once there is room.
    func testARelayWithNoRoomSaysSoAndTheRestStillGoes() async throws {
        let (media, videos, photos) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        wire.unreachable2 = true
        wire.full = true
        let id = try await post(media)
        await until("the photos are there") { self.holds(photos) }
        await until("the author is told why") { BackgroundUploader.shared.progress.troubles[self.circle] == .relayFull }
        XCTAssertEqual(MediaBackupQueue.shared.trouble(media, circleId: self.circle), .relayFull)
        XCTAssertFalse(SharedStore.httpUrlBad(FakeWire.relayBase), "a full disk is not an outage")
        XCTAssertFalse(BackgroundUploader.shared.progress.retryingCircles.contains(self.circle))
        XCTAssertTrue(HeldPostStore.shared.isHeld(id))
        XCTAssertTrue(MediaBackupQueue.shared.onlyHereStems.isSuperset(of: videos), "no storage limit may delete these")
        XCTAssertTrue(MediaBackupQueue.shared.onlyHereStems.isDisjoint(with: photos), "…while the photos are safe elsewhere")
        wire.full = false
        MediaBackupQueue.shared.tryAgainNow(engine: try XCTUnwrap(FeedStore.shared.engineForUploads))
        await until("all of it is there") { self.holds(media) }
        await until("friends are told") { !HeldPostStore.shared.isHeld(id) }
        XCTAssertNil(BackgroundUploader.shared.progress.troubles[self.circle])
        for r in media { XCTAssertNil(MediaBackupBackoff.trouble(r)) }
    }

    /// Every reason for a stuck upload the author was shown while `work` ran.
    private func troublesShown(_ work: () async throws -> Void) async rethrows -> [UploadTrouble] {
        var shown: [UploadTrouble] = []
        let watch = BackgroundUploader.shared.$progress.sink { p in
            MainActor.assumeIsolated { if let t = p.troubles[self.circle] { shown.append(t) } }
        }
        try await work()
        watch.cancel()
        return shown
    }

    /// Whether the relay has a file already is asked before each upload. When the connection drops, the system asks again with
    /// the same signature, which a relay takes only once: its answer read as "I don't know you".
    func testAQuestionTheSystemSentTwiceIsSignedAgainAndNobodyHearsOfIt() async throws {
        let (media, _, _) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        wire.unreachable2 = true
        wire.sentTwice = 3
        let shown = try await troublesShown {
            _ = try await post(media)
            await until("all of it is there", timeout: 20) { self.holds(media) }
        }
        XCTAssertEqual(wire.sentTwice, 0)
        XCTAssertEqual(shown, [])
        for r in media { XCTAssertFalse(MediaBackupBackoff.isStalled(r)) }
    }

    /// Too much at once: the relay says it is busy. It is asked again a moment later, and its address stays open.
    func testABusyRelayIsAskedAgainAMomentLater() async throws {
        let (media, _, _) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        wire.unreachable2 = true
        wire.busy = 2
        let shown = try await troublesShown {
            _ = try await post(media)
            await until("all of it is there", timeout: 20) { self.holds(media) }
        }
        XCTAssertEqual(wire.busy, 0)
        XCTAssertEqual(shown, [])
        XCTAssertFalse(SharedStore.httpUrlBad(FakeWire.relayBase))
        for r in media { XCTAssertFalse(MediaBackupBackoff.isStalled(r)) }
    }

    /// The relay has lost track of the account's devices, moments after they were last sent to it. It gets them again
    /// at once and takes the files, without a word to the author.
    func testMyRelayThatForgotThisDeviceTakesItsFilesWithinSeconds() async throws {
        let (media, _, _) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        wire.unreachable2 = true
        wire.forgotten = true
        let shown = try await troublesShown {
            _ = try await post(media)
            await until("all of it is there", timeout: 20) { self.holds(media) }
        }
        XCTAssertFalse(wire.forgotten)
        XCTAssertEqual(shown, [])
    }

    /// My own relay is away, and a friend's, which doesn't serve this circle, says no. That is not my relay refusing me.
    func testAFriendsRelayThatDoesNotServeTheCircleIsSkippedInSilence() async throws {
        let (media, _, _) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        let r = RelayMailboxStore.shared
        r.eraseNow(relayB); r.dropErased(relayB); r.unforget(relayB)
        r.add(circleId: "a-friends-circle", nodeHex: relayB)
        r.setHttpInterface(relayB, urls: [FakeWire.relay2Base], token: "tok-e2")
        XCTAssertFalse(r.relays(forCircle: self.circle).contains(relayB))
        XCTAssertTrue(r.allRelays().contains(relayB))
        wire.refuse2 = true
        wire.unreachable = true
        let shown = try await troublesShown {
            _ = try await post(media)
            await until("the pill says it is trying again") { BackgroundUploader.shared.progress.retryingCircles.contains(self.circle) }
            XCTAssertFalse(wire.requests(method: "PUT", host: FakeWire.relay2Host).isEmpty, "the friend's relay was asked")
            XCTAssertNil(MediaBackupQueue.shared.trouble(media, circleId: self.circle))
            wire.unreachable = false
            MediaBackupQueue.shared.tryAgainNow(engine: try XCTUnwrap(FeedStore.shared.engineForUploads))
            await until("all of it is there", timeout: 20) { self.holds(media) }
        }
        XCTAssertEqual(shown, [])
    }

    /// Refused again and again for more than a minute: now the author is told, and by which relay. The first file it
    /// takes ends that for all of them.
    func testOnlyARefusalThatGoesOnIsShownAndItNamesTheRelay() async throws {
        let (media, _, _) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        wire.unreachable2 = true
        wire.refuse = true
        let engine = try XCTUnwrap(FeedStore.shared.engineForUploads)
        let early = try await troublesShown {
            _ = try await post(media)
            await until("every file was turned down") { media.allSatisfy { MediaBackupBackoff.isStalled($0) } }
        }
        XCTAssertEqual(early, [])
        SharedStore.ageRefusals(by: RefusalStreak.seconds)
        MediaBackupQueue.shared.tryAgainNow(engine: engine)
        await until("the author is told") { BackgroundUploader.shared.progress.troubles[self.circle] == .refused }
        XCTAssertEqual(MediaBackupBackoff.refusingRelay, relayA)
        wire.refuse = false
        MediaBackupQueue.shared.tryAgainNow(engine: engine)
        await until("all of it is there", timeout: 20) { self.holds(media) }
        await until("nothing is said any more") { BackgroundUploader.shared.progress.troubles[self.circle] == nil }
        for r in media { XCTAssertNil(MediaBackupBackoff.trouble(r)) }
    }

    /// One video's file is gone from this device and no relay has it. That used to hold the post, and the pill, for good.
    func testAVideoThatIsNowhereDoesNotHoldBackThePost() async throws {
        let (media, videos, _) = severalVideos()
        defer { for r in media { MediaStore.shared.delete(r) } }
        RelayMailboxStore.shared.eraseNow(relayB); RelayMailboxStore.shared.dropErased(relayB)
        wire.unreachable = true
        let id = try await post(media)
        MediaStore.shared.delete(videos[1])
        wire.unreachable = false
        let engine = try XCTUnwrap(FeedStore.shared.engineForUploads)
        for _ in 0..<UploadTrouble.triesBeforeLost + 1 {
            MediaBackupQueue.shared.tryAgainNow(engine: engine)
            await until("everything that exists is there") { self.holds([videos[0], videos[2]]) }
            await until("this try is over") { MediaBackupQueue.shared.freshUploading == nil }
        }
        await until("the post goes without it", timeout: 90) { !HeldPostStore.shared.isHeld(id) }
        XCTAssertTrue(MediaBackupBackoff.isLost(videos[1]))
        XCTAssertNil(BackgroundUploader.shared.progress.mediaUploaded(self.circle), "nothing left to wait for")
        MediaBackupBackoff.recordLanded(videos[1])
    }

    /// Its file is gone from this device, but the circle's only relay has had it all along: done, not failed.
    func testTheOnlyRelayIsAskedBeforeAFileCountsAsLost() async throws {
        let (ref, data) = jpeg("had it")
        await strand(ref, data)
        let r = RelayMailboxStore.shared
        r.eraseNow(relayB); r.dropErased(relayB)
        let ok = await SharedStore.backup(ref: ref, circleId: self.circle, engine: try XCTUnwrap(FeedStore.shared.engineForUploads))
        XCTAssertTrue(ok)
        XCTAssertTrue(MediaBackupLedger.has(relayA, ref))
        XCTAssertNil(MediaBackupBackoff.trouble(ref))
    }

    /// A relay that is away says nothing about whether it has the file.
    func testAFileIsNotCalledLostWhileARelayIsAway() async throws {
        let (ref, data) = jpeg("away")
        await strand(ref, data)
        wire.unreachable = true
        MediaBackupLedger.forget(ref)
        let ok = await SharedStore.backup(ref: ref, circleId: self.circle, engine: try XCTUnwrap(FeedStore.shared.engineForUploads))
        XCTAssertFalse(ok)
        XCTAssertNil(MediaBackupBackoff.trouble(ref))
        MediaBackupBackoff.recordLanded(ref)
    }

    func testAChunkedBlobIsReassembledFromTheRelayBitForBit() async throws {
        var big = Data(count: 17 * 1024 * 1024)
        big.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        let ref = MediaStore.contentRef(.file, big)
        await strand(ref, big)
        defer { MediaStore.shared.delete(ref) }
        XCTAssertFalse(MediaStore.shared.hasLocalFile(ref))
        FeedStore.shared.requestMedia(ref, circleId: self.circle)
        await until("the chunked blob is restored", timeout: 180) { MediaStore.shared.hasLocalFile(ref) }
        XCTAssertEqual(MediaStore.shared.rawBytes(ref), big, "…every window, in order")
        let windowGets = wire.requests(method: "GET", host: FakeWire.relayHost).filter { $0.path.contains(".p/") }.count
        XCTAssertGreaterThanOrEqual(windowGets, 3, "three 8 MB windows were fetched one at a time")
    }
}

import XCTest
import AppKit
@testable import HavenUITestHost

/// What a push wake does with the relay: fetch the exact mailbox key a push named, or sweep the
/// mailboxes in the slim background pass, and land the friend's post in the feed.
@MainActor
final class FeedStorePushWakeTests: XCTestCase {
    private let wire = FakeWire.shared
    private let relayHex = String(repeating: "e4", count: 32)

    override func setUp() async throws {
        _ = await Harness.feed()
        wire.install()
        SharedStore.clearAllHttpUrlBad()
        SharedStore.clearRefusals()   // and what earlier tests asked of the relay counts no more
        RelayHealth.shared.resetBackoffs()
        let r = RelayMailboxStore.shared
        r.add(circleId: "default", nodeHex: relayHex)
        r.setHttpInterface(relayHex, urls: [FakeWire.relayBase], token: "tok")
        RelayEnrollment.confirm(relayHex)
        await Harness.afterTheLastTest()
    }
    override func tearDown() async throws {
        let r = RelayMailboxStore.shared
        r.eraseNow(relayHex); r.dropErased(relayHex); r.unforget(relayHex)
        wire.uninstall()
    }

    /// The friend's whole history for the circle, key commit first, parked where a relay would hold it.
    private func park(_ friend: Peer) -> [String] {
        let envs = friend.engine.syncEnvelopes(circleId: "default").sorted { a, b in
            func rank(_ d: Data) -> Int { d.first == 0x04 ? 0 : d.first == 0x03 ? 1 : 2 }
            return rank(a) < rank(b)
        }
        return envs.map { env in
            let key = SharedStore.mailboxKeyHint(circleId: "default", env: env)
            wire.putRelay(key, env)
            return key
        }
    }

    func testAPushNamingAMailboxKeyIsFetchedAndIngestedBeforeTheBanner() async throws {
        let store = await Harness.feed()
        let ann = Peer(byte: 0x37, name: "Ann")
        await ann.befriend(store)
        store.setActiveCircle("default")
        let body = "pushed \(UUID().uuidString.prefix(6))"
        _ = try ann.engine.post(circleId: "default", body: body, media: [], music: nil, retentionSecs: nil, story: false,
                                muteVideo: false, createdAt: UInt64(Date().timeIntervalSince1970 * 1000))
        let keys = park(ann)
        XCTAssertGreaterThan(keys.count, 1, "a key commit and the post")
        for key in keys { await store.prefetchPush(circleId: "default", mailboxKey: key, mediaRefs: []) }
        await Harness.until(store, "the pushed post is in the feed") { store.items.contains { !$0.isMe && $0.body == body } }
        XCTAssertTrue(wire.requests(method: "GET").contains { $0.path.hasPrefix("/k/haven/mailbox/default/") }, "targeted GETs, no LIST needed")

        // Unknown circle, empty key: nothing to do and nothing fetched.
        let gets = wire.requests(method: "GET").count
        await store.prefetchPush(circleId: "not-a-circle", mailboxKey: keys[0], mediaRefs: [])
        await store.prefetchPush(circleId: "default", mailboxKey: "", mediaRefs: [])
        XCTAssertEqual(wire.requests(method: "GET").count, gets)
    }

    func testAPushThatNamesMediaStartsItsFetchRightAway() async throws {
        let store = await Harness.feed()
        store.debugAssumeTransport = true
        defer { store.debugAssumeTransport = false }
        let bo = Peer(byte: 0x38, name: "Bo")
        await bo.befriend(store)
        store.setActiveCircle("default")
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        var data = rep.representation(using: .jpeg, properties: [:])!
        data.append(contentsOf: UUID().uuidString.utf8)
        let ref = MediaStore.contentRef(.image, data)
        defer { MediaStore.shared.delete(ref) }
        wire.putRelay("haven/media/\(ref)", try bo.engine.sealCircleMedia(circleId: "default", data: data))
        await bo.post("pic \(UUID().uuidString.prefix(6))", into: store, media: [ref])
        await store.prefetchPush(circleId: "default", mailboxKey: nil, mediaRefs: [ref])
        await Harness.until(store, timeout: 60, "the named media is fetched") { MediaStore.shared.hasLocalFile(ref) }
        XCTAssertEqual(MediaStore.shared.rawBytes(ref), data)
    }

    func testTheSlimBackgroundPassSweepsTheMailboxAndSaysWhetherAnythingArrived() async throws {
        let store = await Harness.feed()
        let cy = Peer(byte: 0x39, name: "Cy")
        await cy.befriend(store)
        store.setActiveCircle("default")
        let quiet = await store.slimBackgroundSync(allowMailboxPull: true)
        XCTAssertFalse(quiet, "an empty sweep ends the wake early")

        let body = "woke for \(UUID().uuidString.prefix(6))"
        _ = try cy.engine.post(circleId: "default", body: body, media: [], music: nil, retentionSecs: nil, story: false,
                               muteVideo: false, createdAt: UInt64(Date().timeIntervalSince1970 * 1000))
        _ = park(cy)
        let noPull = await store.slimBackgroundSync(allowMailboxPull: false)
        XCTAssertFalse(noPull, "a refresh wake without a backlog never LISTs the mailboxes")
        XCTAssertFalse(store.items.contains { $0.body == body })
        let got = await store.slimBackgroundSync(allowMailboxPull: true)
        XCTAssertTrue(got, "something new arrived")
        await Harness.until(store, "the post lands") { store.items.contains { !$0.isMe && $0.body == body } }
    }

    func testPushHintsLeftByThePushHandlerDriveTheSlimWakeWithoutAMailboxList() async throws {
        let store = await Harness.feed()
        let dee = Peer(byte: 0x3A, name: "Dee")
        await dee.befriend(store)
        store.setActiveCircle("default")
        let body = "hinted \(UUID().uuidString.prefix(6))"
        _ = try dee.engine.post(circleId: "default", body: body, media: [], music: nil, retentionSecs: nil, story: false,
                                muteVideo: false, createdAt: UInt64(Date().timeIntervalSince1970 * 1000))
        func mailboxLists() -> Int { wire.requests(method: "GET").filter { $0.path.hasPrefix("/l/haven/mailbox/") }.count }
        await Harness.quiet(mailboxLists)
        // The push handler appends one hint per key it was told about; the wake drains them.
        for key in park(dee) { SharedPushHintWriter.append(c: "default", mk: key, mr: nil, p: nil) }
        SharedPushHintWriter.append(c: "", mk: "ignored-without-a-circle", mr: nil, p: nil)
        let lists = mailboxLists()
        let got = await store.slimBackgroundSync(allowMailboxPull: false)
        XCTAssertTrue(got, "the hinted envelopes were fetched and ingested")
        XCTAssertEqual(mailboxLists(), lists, "targeted GETs, not a LIST of the mailbox")
        await Harness.until(store, "the hinted post lands") { store.items.contains { !$0.isMe && $0.body == body } }
        let again = await store.slimBackgroundSync(allowMailboxPull: false)
        XCTAssertFalse(again, "hints are consumed once")
    }

    // MARK: An alert waits for its content

    func testThePushHandlerWaitsForContentThatIsStillUploading() async throws {
        let store = await Harness.feed()
        let eve = Peer(byte: 0x3B, name: "Eve")
        await eve.befriend(store)
        store.setActiveCircle("default")
        let body = "late \(UUID().uuidString.prefix(6))"
        _ = try eve.engine.post(circleId: "default", body: body, media: [], music: nil, retentionSecs: nil, story: false,
                                muteVideo: false, createdAt: UInt64(Date().timeIntervalSince1970 * 1000))
        let keys = park(eve)
        let last = try XCTUnwrap(keys.last)
        let env = try XCTUnwrap(wire.relayData(last))
        wire.removeRelay(prefix: last)   // pushed before its upload finished
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            FakeWire.shared.putRelay(last, env)
        }
        let start = Date()
        await store.prefetchPush(circleId: "default", mailboxKey: last, mediaRefs: [], waitUpTo: 15)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 1, "it was not there yet, and it was asked for again")
        XCTAssertLessThan(Date().timeIntervalSince(start), 14, "and the wait ended when it came")
        await Harness.until(store, "the post is in the feed") { store.items.contains { !$0.isMe && $0.body == body } }

        // Content that never comes: the wait ends by itself, so the banner is only late.
        let never = "haven/mailbox/default/" + String(repeating: "0", count: 64)
        let t = Date()
        await store.prefetchPush(circleId: "default", mailboxKey: never, mediaRefs: [], waitUpTo: 2)
        XCTAssertLessThan(Date().timeIntervalSince(t), 6)
    }

    // MARK: A tapped notification opens its post before the content is in

    /// "Tapping a notification on someone reacting to my post loads the post but not the reaction until I
    /// close and re-navigate to the post": the post is open already when the reaction arrives.
    func testAReactionThatArrivesAfterTheTapShowsOnTheOpenPost() async throws {
        let (store, fay, id) = try await openable("reacted", byte: 0x6A)
        let open = OpenPost()
        let sheet = Task { @MainActor in
            await PostLinkView.follow(id, in: "default", store: store, show: { open.shown = $0 }, missing: { XCTFail("it is here") })
        }
        defer { sheet.cancel() }
        await Harness.until(store, "the post is open at once") { open.shown != nil }
        XCTAssertEqual(open.shown?.reactions.count, 0)

        // Tapped while its upload is still under way, as over two bars: it is asked for until it is there.
        let env = try fay.engine.react(circleId: "default", target: id, emoji: "🔥", createdAt: ViewFixtures.nowMs())
        let key = SharedStore.mailboxKeyHint(circleId: "default", env: env)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            FakeWire.shared.putRelay(key, env)
        }
        await store.landTapped(SharedPushHint(c: "default", mk: key, mr: nil, p: id))
        await Harness.until(store, "the reaction is on the open post") { open.shown?.reactions.contains { $0.emoji == "🔥" } == true }
    }

    /// The same for a comment and for a reaction on that comment, which the push names by the comment.
    func testACommentAndAReactionOnItShowOnTheOpenPost() async throws {
        let (store, fay, id) = try await openable("commented", byte: 0x6B)
        let open = OpenPost()
        let sheet = Task { @MainActor in
            await PostLinkView.follow(id, in: "default", store: store, show: { open.shown = $0 }, missing: {})
        }
        defer { sheet.cancel() }
        await Harness.until(store, "the post is open") { open.shown != nil }
        await store.commentMessageNow(in: "default", id, "mine")
        await Harness.until(store, "my own comment shows without reopening") { open.shown?.comments.contains { $0.body == "mine" } == true }

        _ = try fay.engine.comment(circleId: "default", target: id, body: "theirs", media: [], createdAt: ViewFixtures.nowMs())
        await fay.replay(into: store)
        await Harness.until(store, "their comment shows") { open.shown?.comments.contains { $0.body == "theirs" } == true }

        let comment = try XCTUnwrap(open.shown?.comments.first { $0.body == "theirs" })
        _ = try fay.engine.react(circleId: "default", target: comment.id, emoji: "👏", createdAt: ViewFixtures.nowMs())
        await fay.replay(into: store)
        await Harness.until(store, "the reaction on the comment shows") {
            open.shown?.comments.first { $0.id == comment.id }?.reactions.contains { $0.emoji == "👏" } == true
        }
    }

    /// A tap that names nothing to fetch, or a circle that isn't here, asks no relay for it.
    func testATapWithNothingToFetchEndsAtOnce() async throws {
        let store = await Harness.feed()
        let t = Date()
        await store.landTapped(nil)
        await store.landTapped(SharedPushHint(c: "default", mk: nil, mr: nil, p: nil))
        await store.landTapped(SharedPushHint(c: "not-a-circle", mk: "haven/mailbox/not-a-circle/x", mr: nil, p: nil))
        XCTAssertLessThan(Date().timeIntervalSince(t), 2)
        XCTAssertFalse(wire.requests(method: "GET").contains { $0.path.contains("not-a-circle") })
    }

    @MainActor private final class OpenPost { var shown: FeedItemFfi? }

    /// A friend's post that is in the feed, and that friend.
    private func openable(_ word: String, byte: UInt8) async throws -> (FeedStore, Peer, String) {
        let store = await Harness.feed()
        let friend = Peer(byte: byte, name: "Fay")
        await friend.befriend(store)
        store.setActiveCircle("default")
        let body = "\(word) \(UUID().uuidString.prefix(6))"
        await friend.post(body, into: store)
        await Harness.until(store, "the post is in the feed") { store.items.contains { $0.body == body } }
        return (store, friend, try XCTUnwrap(store.items.first { $0.body == body }).id)
    }

    /// Taking a comment back is silent, takes the comment's own waiting alert with it, and leaves nothing uploading.
    func testAnUnsentCommentAlertsNobodyAndLeavesNothingWaiting() async throws {
        let store = await Harness.feed()
        let gus = Peer(byte: 0x3D, name: "Gus")
        await gus.befriend(store)
        store.setActiveCircle("default")
        let body = "comment here \(UUID().uuidString.prefix(6))"
        await gus.post(body, into: store)
        await Harness.until(store, "the post is in the feed") { store.items.contains { $0.body == body } }
        let post = try XCTUnwrap(store.items.first { $0.body == body })
        func comments() -> [FeedCommentFfi] { store.items.first { $0.id == post.id }?.comments ?? [] }

        // The upload queue is shared by the whole suite: count against what earlier tests left in it.
        let waitingBefore = BackgroundUploader.shared.progress.mediaPending("default")
        wire.unreachable = true
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        var data = rep.representation(using: .jpeg, properties: [:])!
        data.append(contentsOf: UUID().uuidString.utf8)
        let ref = MediaStore.contentRef(.image, data)
        defer { MediaStore.shared.delete(ref) }
        XCTAssertTrue(MediaStore.shared.store(ref, data))
        await store.commentMessageNow(in: "default", post.id, "", [ref])
        await Harness.until(store, "the comment shows") { comments().contains { $0.media.contains(ref) } }
        let mine = try XCTUnwrap(comments().first { $0.media.contains(ref) })
        await Harness.until(store, "its alert waits for the upload") { HeldAlertStore.shared.items.contains { $0.eventId == mine.id } }
        XCTAssertTrue(MediaBackupQueue.shared.hasPending(ref))
        XCTAssertGreaterThan(BackgroundUploader.shared.progress.mediaPending("default"), waitingBefore)

        store.unsend(mine.id)
        await Harness.until(store, "the comment is gone") { !comments().contains { $0.id == mine.id } }
        await Harness.until(store, "its picture stops uploading") { !MediaBackupQueue.shared.hasPending(ref) }
        XCTAssertEqual(BackgroundUploader.shared.progress.mediaPending("default"), waitingBefore, "the taken-back picture is no longer counted")
        XCTAssertFalse(HeldAlertStore.shared.items.contains { $0.eventId == mine.id }, "nobody is told about it any more")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(HeldAlertStore.shared.items.isEmpty, "the unsend itself announces nothing")

        wire.unreachable = false
        SharedStore.clearAllHttpUrlBad()
        RelayHealth.shared.resetBackoffs()
        await BackgroundUploader.shared.flush()
        await Harness.until(store, timeout: 30, "nothing is waiting") {
            HeldAlertStore.shared.items.isEmpty && !BackgroundUploader.shared.hasPending(circleId: "default")
        }
    }

    func testMyReactionAlertsFriendsOnlyOnceItIsOnTheRelay() async throws {
        let store = await Harness.feed()
        let flo = Peer(byte: 0x3C, name: "Flo")
        await flo.befriend(store)
        store.setActiveCircle("default")
        let body = "react here \(UUID().uuidString.prefix(6))"
        await flo.post(body, into: store)
        await Harness.until(store, "the post is in the feed") { store.items.contains { $0.body == body } }
        let post = try XCTUnwrap(store.items.first { $0.body == body })

        wire.unreachable = true
        await store.reactMessageNow(in: "default", post.id, "\u{2764}\u{FE0F}")
        await Harness.until(store, "the alert is held") { !HeldAlertStore.shared.items.isEmpty }
        let held = try XCTUnwrap(HeldAlertStore.shared.items.last)
        let banner = try XCTUnwrap(JSONSerialization.jsonObject(with: held.banner) as? [String: Any])
        XCTAssertEqual(banner["k"] as? String, "react")
        XCTAssertEqual(banner["p"] as? String, post.id)
        XCTAssertEqual(banner["mk"] as? String, held.key)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(HeldAlertStore.shared.items.contains { $0.key == held.key }, "the relay does not have the reaction: nobody's phone sounds")

        wire.unreachable = false
        SharedStore.clearAllHttpUrlBad()
        RelayHealth.shared.resetBackoffs()
        await BackgroundUploader.shared.flush()
        await Harness.until(store, timeout: 15, "the alert goes out") { !HeldAlertStore.shared.items.contains { $0.key == held.key } }
        XCTAssertNotNil(wire.relayData(held.key), "and the reaction is there to be seen")
    }
}

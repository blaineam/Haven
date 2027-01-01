import XCTest

/// Dec 29, 2026: a post with several videos sat at "Uploading" for 43 minutes on the relay's own Wi-Fi while a photo
/// post went through at once, and every number on screen disagreed with the next.
final class UploadLaneTests: XCTestCase {
    typealias Relay = UploadDestinations.Relay

    // MARK: where the first copy goes

    func testTheRelayOnThisNetworkComesBeforeOneOnTheInternet() {
        let order = UploadDestinations.order([
            Relay(id: "far", servesCircle: true, publicAddress: true),
            Relay(id: "dialOnly", servesCircle: true),
            Relay(id: "home", servesCircle: true, near: true, publicAddress: true),
        ])
        XCTAssertEqual(order, ["home", "far", "dialOnly"])
    }

    func testARelayThatJustFailedIsAskedLastAndStrangersOnlyAfterTheCirclesOwn() {
        let order = UploadDestinations.order([
            Relay(id: "someoneElses", servesCircle: false, near: true),
            Relay(id: "failedNow", servesCircle: true, near: true, pausing: true),
            Relay(id: "far", servesCircle: true, publicAddress: true),
        ])
        XCTAssertEqual(order, ["far", "failedNow", "someoneElses"])
    }

    func testTheFirstCopyThatLandsEndsTheUpload() async {
        var asked: [String] = []
        let r = await UploadDestinations.firstCopy(to: ["a", "b", "c"]) { d in
            asked.append(d)
            return (d == "b", d == "b")
        }
        XCTAssertEqual(r.at, "b")
        XCTAssertEqual(asked, ["a", "b"], "nobody waits for a third copy")
    }

    func testNoCopySaysWhetherAnyoneAnswered() async {
        let silent = await UploadDestinations.firstCopy(to: ["a", "b"]) { _ in (false, false) }
        XCTAssertNil(silent.at); XCTAssertFalse(silent.answered)
        let refused = await UploadDestinations.firstCopy(to: ["a", "b"]) { d in (false, d == "a") }
        XCTAssertNil(refused.at); XCTAssertTrue(refused.answered)
    }

    // MARK: why a file does not get across

    func testARelayWithNoRoomIsNotAnOutage() {
        XCTAssertEqual(UploadTrouble.answer(status: 507), .relayFull)
        XCTAssertEqual(UploadTrouble.answer(status: 413), .fileTrouble)
        for status in [0, 400, 500, 502, 503] { XCTAssertNil(UploadTrouble.answer(status: status)) }
        XCTAssertFalse(UploadPatience.worthAnotherTry(UploadRefused(trouble: .relayFull)), "it said no: sending it again at once changes nothing")
    }

    func testTheReasonSomeoneCanDoSomethingAboutIsTheOneShown() {
        XCTAssertNil(UploadTrouble.worst([]))
        XCTAssertEqual(UploadTrouble.allCases.filter(\.isRefusal), [.refused, .unverified])
        XCTAssertEqual(UploadTrouble.worst([.fileTrouble, .relayFull, .refused]), .relayFull)
        XCTAssertEqual(UploadTrouble.worst([.fileMissing, .deviceFull]), .deviceFull)
    }

    // MARK: a try that never comes back

    @MainActor func testATryThatNeverComesBackLetsGoOfTheSlot() async {
        let hung = Task { () -> String in while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }; return "late" }
        let r = await UploadPatience.unlessSilent(for: 60, every: 10, work: hung, silent: "let go") { 0 }
        XCTAssertEqual(r, "let go")
        XCTAssertTrue(hung.isCancelled)
    }

    @MainActor func testASlowTryThatMovesIsLeftAlone() async {
        @MainActor final class Parts { var there = 0 }
        let parts = Parts()
        let slow = Task { @MainActor () -> String in
            for _ in 0..<15 { try? await Task.sleep(nanoseconds: 20_000_000); parts.there += 1 }
            return "there"
        }
        let r = await UploadPatience.unlessSilent(for: 150, every: 10, work: slow, silent: "let go") { parts.there }
        XCTAssertEqual(r, "there", "300 ms of work, never 150 ms without a part")
    }

    // MARK: while no relay answers

    func testAnOutageWaitsBrieflyAndNeverLongerThanHalfAMinute() {
        var o = UploadOutage()
        XCTAssertFalse(o.active); XCTAssertEqual(o.wait(nowMs: 0), 0)
        var now: UInt64 = 1_000_000, waits: [UInt64] = []
        for _ in 0..<12 { waits.append(o.noAnswer(nowMs: now)); XCTAssertEqual(o.wait(nowMs: now), waits.last); now += waits.last! }
        XCTAssertEqual(waits.prefix(5), [3_000, 5_000, 10_000, 20_000, 30_000])
        XCTAssertEqual(waits.max(), 30_000, "it used to grow to an hour, for every file")
        XCTAssertEqual(o.wait(nowMs: now), 0)
        XCTAssertLessThanOrEqual(o.wait(nowMs: 5), 30_000, "a clock set back doesn't strand it")
        o.clear()
        XCTAssertFalse(o.active); XCTAssertEqual(o.wait(nowMs: 0), 0)
    }

    func testASmallUploadGivesUpSoonAndAVideoPartGetsItsTime() {
        XCTAssertLessThanOrEqual(UploadPatience.seconds(bytes: 1), 10.1, "a one-byte marker held the queue for two minutes")
        XCTAssertEqual(UploadPatience.seconds(bytes: 8 * 1024 * 1024), 120)
        XCTAssertGreaterThan(UploadPatience.seconds(bytes: 1_000_000), 20)
    }

    func testOnlyADroppedConnectionIsWorthSendingThePartAgain() {
        XCTAssertTrue(UploadPatience.worthAnotherTry(URLError(.networkConnectionLost)))
        XCTAssertTrue(UploadPatience.worthAnotherTry(URLError(.badServerResponse)))
        for c in [URLError.Code.timedOut, .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .cancelled] {
            XCTAssertFalse(UploadPatience.worthAnotherTry(URLError(c)))
        }
        struct Refused: Error {}
        XCTAssertFalse(UploadPatience.worthAnotherTry(Refused()))
    }

    // MARK: pace (Low Power Mode on Wi-Fi: Blaine, Dec 29)

    func testLowPowerModeOnWiFiDoesNotSlowAPostYouJustMade() {
        typealias C = HeavyWorkPolicy.Conditions
        XCTAssertLessThan(UploadPatience.restMs(C()), 100)
        XCTAssertLessThan(UploadPatience.restMs(C(lowPower: true, onWiFi: true)), 100)
        XCTAssertEqual(UploadPatience.restMs(C(lowPower: true)), 2_000)
        XCTAssertEqual(UploadPatience.restMs(C(havenCall: true, lowPower: true, onWiFi: true)), 2_000)
        XCTAssertEqual(UploadPatience.restMs(C(systemCall: true, onWiFi: true)), 2_000)
        XCTAssertEqual(UploadPatience.restMs(C(heat: .serious, lowPower: true, onWiFi: true)), 2_000)
    }

    // MARK: counting

    /// Five videos (still, clip, camera original for one) and three photos (each with thumb and preview).
    private let post: [String] = {
        var m: [String] = []
        for i in 1...5 {
            m += MediaVariants.composeVideoMedia(poster: "img_still\(i)", optimized: "vid_\(i)", original: i == 1 ? "vid_orig1" : nil)
        }
        for i in 1...3 {
            m.append("img_\(i)")
            m.append(MediaVariants.thumbMarker(content: "img_\(i)", thumb: "img_thumb\(i)"))
            m.append(MediaVariants.previewMarker(content: "img_\(i)", preview: "img_prev\(i)"))
        }
        m.append("geo:1.0,2.0,Home")
        return m
    }()

    func testAPostIsCountedInPhotosAndVideosNotInFiles() {
        XCTAssertEqual(UploadTally.items(in: post).count, 8)
        XCTAssertEqual(UploadTally.blobs(in: post).count, 5 * 2 + 1 + 3 * 3, "what the pill used to say")
        XCTAssertEqual(UploadTally.item(of: "img_still3", in: post), "vid_3")
        XCTAssertEqual(UploadTally.item(of: "vid_orig1", in: post), "vid_1")
        XCTAssertEqual(UploadTally.item(of: "img_thumb2", in: post), "img_2")
        XCTAssertEqual(UploadTally.item(of: "img_prev2", in: post), "img_2")
        XCTAssertEqual(UploadTally.item(of: "vid_4", in: post), "vid_4")
        XCTAssertEqual(UploadTally.item(of: "unknown", in: post), "unknown")
    }

    func testPhotosGoBeforeVideosAndOriginalsLast() {
        let order = UploadTally.blobs(in: post).enumerated()
            .sorted { (UploadTally.rank(of: $0.element, in: post), $0.offset) < (UploadTally.rank(of: $1.element, in: post), $1.offset) }
            .map(\.element)
        XCTAssertEqual(order.last, "vid_orig1")
        let firstVideo = order.firstIndex(of: "vid_1")!
        for i in 1...3 { XCTAssertLessThan(order.firstIndex(of: "img_\(i)")!, firstVideo) }
        for i in 1...5 { XCTAssertLessThan(order.firstIndex(of: "img_still\(i)")!, order.firstIndex(of: "img_1")!) }
    }

    /// The pill, the page behind it, the notice under the post and the relay page, file by file through the whole upload.
    func testEveryNumberOnScreenAgreesAtEveryStep() {
        let c = "circle"
        var waiting = UploadTally.blobs(in: post)
        waiting.sort { UploadTally.rank(of: $0, in: post) < UploadTally.rank(of: $1, in: post) }
        var onRelay = Set<String>()
        var batch = UploadBatch()
        var last = -1
        while true {
            let left = Set(waiting.map { UploadTally.item(of: $0, in: post) })
            batch.update(waiting: [c: left])
            var p = UploadProgress()
            p.mediaPendingByCircle = left.isEmpty ? [:] : [c: left.count]
            p.mediaTotalByCircle = batch.totals
            let badge = SyncBadgeState.derive(progress: p, circleId: c, hostsRelay: false, hasRelay: true, nearbyConnected: false, online: true)
            let items = Set(UploadTally.items(in: post))
            let page = UploadTally.count(post) { items.contains($0) ? onRelay.contains($0) : !waiting.contains($0) }
            let notice = UploadTally.count(post) { !waiting.contains($0) }
            XCTAssertEqual(page.done, notice.done); XCTAssertEqual(page.total, 8); XCTAssertEqual(notice.total, 8)
            XCTAssertGreaterThanOrEqual(page.done, last, "never goes back"); last = page.done
            if waiting.isEmpty {
                XCTAssertEqual(badge, .synced); XCTAssertNil(p.mediaUploaded(c)); XCTAssertEqual(page.done, 8)
                break
            }
            XCTAssertEqual(badge, .sending(done: page.done, total: 8))
            let detail = p.mediaUploaded(c)
            XCTAssertEqual(detail?.done, page.done); XCTAssertEqual(detail?.total, 8)
            onRelay.insert(waiting.removeFirst())
        }
    }

    func testABatchKeepsItsTotalUntilItIsThroughAndANewPostAddsToIt() {
        var b = UploadBatch()
        b.update(waiting: ["c": ["1", "2", "3"]])
        b.update(waiting: ["c": ["3"]])
        XCTAssertEqual(b.total("c"), 3)
        b.update(waiting: ["c": ["3", "4"], "d": ["9"]])
        XCTAssertEqual(b.total("c"), 4); XCTAssertEqual(b.total("d"), 1)
        b.update(waiting: ["d": ["9"]])
        XCTAssertEqual(b.total("c"), 0, "through: the next post starts at zero")
        XCTAssertEqual(b.totals, ["d": 1])
    }

    func testUploadsWithNoRelayAnsweringSayRetryingWithTheSameCount() {
        var p = UploadProgress()
        p.mediaPendingByCircle = ["c": 4]; p.mediaTotalByCircle = ["c": 8]; p.retryingCircles = ["c"]
        XCTAssertEqual(SyncBadgeState.derive(progress: p, circleId: "c", hostsRelay: false, hasRelay: true, nearbyConnected: false, online: true),
                       .retrying(pending: 4))
        XCTAssertEqual(p.mediaUploaded("c")?.done, 4)
    }

    func testARefusalIsOnlyWorthAWordWhenItGoesOn() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var s = RefusalStreak()
        XCTAssertFalse(s.note(at: t0))
        for i in 1...40 { XCTAssertFalse(s.note(at: t0.addingTimeInterval(Double(i))), "many files at once are still one moment") }
        XCTAssertTrue(s.note(at: t0.addingTimeInterval(61)))
        XCTAssertFalse(s.note(at: t0.addingTimeInterval(61 + 601)), "long over: this is a new one")
        var two = RefusalStreak()
        XCTAssertFalse(two.note(at: t0))
        XCTAssertFalse(two.note(at: t0.addingTimeInterval(300)), "twice is not again and again")
    }

    /// Fifteen minutes of catching up on an endless history as fast as passes go, with someone scrolling through
    /// photos and posting meanwhile.
    func testRequestsNeverReachTheRelaysCeilingAndWhatIsLookedAtNeverWaits() {
        for ceiling in [4_096, 32_768] {
            var pace = RequestPace(); pace.allows(ceiling)
            let t0 = Date(timeIntervalSince1970: 1_000_000)
            var perSecond: [Int] = [], posts = 0
            for second in 0..<900 {
                let now = t0.addingTimeInterval(Double(second))
                var sent = 0
                // A pass a second while there is room, one every 45 seconds when there is none.
                if !pace.spent(at: now) || second % 45 == 0 {
                    let n = pace.take(2_000, at: now); posts += n; sent += n
                }
                // Two photos or videos a second, and a list or a part of a file every other second.
                for _ in 0..<2 {
                    XCTAssertTrue(pace.mayLook(at: now), "second \(second)")
                    pace.sent(at: now); sent += 1
                }
                if second % 2 == 0 { pace.sent(at: now); sent += 1 }
                perSecond.append(sent)
            }
            let most = perSecond.indices.map { perSecond[$0...].prefix(301).reduce(0, +) }.max() ?? 0
            XCTAssertLessThan(most, ceiling, "the relay never has to refuse")
            XCTAssertGreaterThan(posts, ceiling, "and the history gets on")
        }
        var pace = RequestPace()
        let now = Date()
        XCTAssertEqual(pace.take(2_000, at: now), 2_000, "a few weeks away come at once")
        for _ in 0..<3_000 { pace.sent(at: now) }
        XCTAssertFalse(pace.mayLook(at: now))
        XCTAssertEqual(pace.take(500, at: now), RequestPace.always, "news still gets through")
        XCTAssertTrue(pace.mayLook(at: now.addingTimeInterval(320)))
        pace = RequestPace(); pace.usedUp(at: now)
        XCTAssertFalse(pace.mayLook(at: now)); XCTAssertTrue(pace.spent(at: now))
        XCTAssertTrue(pace.mayLook(at: now.addingTimeInterval(16)))
    }

    // MARK: something small, at once (Jan 1, 2027: a small post waited two minutes for a relay)

    private func answer(_ word: String, after ms: UInt64) -> @MainActor () async -> String {
        { (try? await Task.sleep(nanoseconds: ms * 1_000_000)) == nil ? "cancelled" : word }
    }
    @MainActor private func timed(_ tries: [@MainActor () async -> String], gapMs: UInt64, capMs: UInt64, graceMs: UInt64 = 0)
        async -> (got: [Int: String], seconds: Double) {
        let t0 = Date()
        let got = await QuickSend.race(tries, gapMs: gapMs, capMs: capMs, graceMs: graceMs) { $0.values.contains("ok") }
        return (got, Date().timeIntervalSince(t0))
    }

    @MainActor func testAWayThatHangsIsNotWaitedOut() async {
        let r = await timed([answer("late", after: 30_000), answer("ok", after: 50)], gapMs: 200, capMs: 20_000)
        XCTAssertEqual(r.got, [1: "ok"])
        XCTAssertLessThan(r.seconds, 5)
    }

    @MainActor func testAWayThatFailsMakesRoomAtOnceAndAGoodOneIsTheOnlyOne() async {
        let failed = await timed([answer("no", after: 0), answer("no", after: 0), answer("ok", after: 0)], gapMs: 30_000, capMs: 60_000)
        XCTAssertEqual(failed.got, [0: "no", 1: "no", 2: "ok"])
        XCTAssertLessThan(failed.seconds, 5)
        let good = await timed([answer("ok", after: 20), answer("ok", after: 0)], gapMs: 30_000, capMs: 60_000)
        XCTAssertEqual(good.got, [0: "ok"], "nothing is sent twice while the first way works")
    }

    @MainActor func testNobodyThereIsKnownInTime() async {
        let silent = await timed([answer("late", after: 60_000), answer("late", after: 60_000)], gapMs: 50, capMs: 300)
        XCTAssertEqual(silent.got, [:])
        XCTAssertLessThan(silent.seconds, 5)
        let none = await timed([], gapMs: 50, capMs: 30_000)
        XCTAssertEqual(none.got, [:])
        XCTAssertLessThan(none.seconds, 1)
    }

    @MainActor func testTheOtherRelaysGetAMomentAndNoMore() async {
        let both = await timed([answer("ok", after: 0), answer("ok", after: 50)], gapMs: 0, capMs: 60_000, graceMs: 30_000)
        XCTAssertEqual(both.got.count, 2, "both have it, and nobody waited for the rest of the moment")
        XCTAssertLessThan(both.seconds, 5)
        let one = await timed([answer("ok", after: 0), answer("ok", after: 30_000)], gapMs: 0, capMs: 60_000, graceMs: 100)
        XCTAssertEqual(one.got, [0: "ok"])
        XCTAssertLessThan(one.seconds, 5)
    }

    func testAnAddressThatFailedAMomentAgoIsAskedLastButIsAsked() {
        XCTAssertEqual(QuickSend.ways(["a", "b"], resting: []), [.address("a"), .again("a"), .address("b"), .direct])
        XCTAssertEqual(QuickSend.ways(["a", "b"], resting: ["a"]), [.address("b"), .again("b"), .direct, .address("a")])
        XCTAssertEqual(QuickSend.ways(["a"], resting: ["a"]), [.direct, .address("a")])
        XCTAssertEqual(QuickSend.ways([], resting: []), [.direct])
    }

    func testAPoorConnectionIsNotMadeToCarryItTwice() {
        let tiny = QuickSend.time(bytes: 1), post = QuickSend.time(bytes: 30_000)
        XCTAssertEqual(tiny.nextWayMs, 2_500); XCTAssertEqual(tiny.giveUpMs, 12_000)
        // 30 KB on two bars (8 KB a second) is there before a second copy of it goes out.
        XCTAssertGreaterThan(Double(post.nextWayMs), 30_000.0 / 8_192 * 1_000)
        XCTAssertGreaterThan(Double(post.giveUpMs), 3 * 30_000.0 / 8_192 * 1_000)
        XCTAssertNil(QuickSend.secondTryMs(bytes: 20_000, rate: nil)); XCTAssertNil(QuickSend.secondTryMs(bytes: 4_000_000, rate: nil))
        let photo = QuickSend.secondTryMs(bytes: 300_000, rate: nil) ?? 0
        XCTAssertLessThan(photo, 16_000); XCTAssertGreaterThan(photo, 9_000)
        XCTAssertGreaterThan(QuickSend.secondTryMs(bytes: 300_000, rate: 10_000) ?? 0, 90_000, "known to be slow: it gets the time it takes")
    }
}

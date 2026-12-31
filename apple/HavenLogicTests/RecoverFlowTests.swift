import XCTest
@testable import HavenLogicTests

/// "Recover details", step by step: whatever is missing, unclear or cut short, the post never loses the copy it has.
@MainActor
final class RecoverFlowTests: XCTestCase {
    private typealias Facts = RecoverMatch.Facts
    private struct Stop: Error {}

    /// A phone: its files, its photo library, its posts, and the ledger as it stands on disk.
    private final class Phone {
        var files: Set<String> = ["vid_small"]
        var posts: [String: [String]] = ["post": ["vid_small", "img_other"]]
        var ledger = RecoverLedger()
        var own: RecoverSource?
        var photos: RecoverFlow.Lookup = .nothing
        var opens: RecoverFlow.File = .here(URL(fileURLWithPath: "/original.mov"))
        var details: [String: Double] = ["vid_small": 0.82, "vid_new": 0.97]
        var makes: RecoverFlow.Encoded = .made(.init(ref: "vid_new", poster: "img_still", bytes: 9_000_000))
        /// What the second and later encodes make, if not the same.
        var makesNext: RecoverFlow.Encoded?
        var applies = true
        /// Bytes per file, where it matters. All are 12 seconds long.
        var bytes: [String: Int] = [:]
        var log: [String] = []
        /// Haven is closed right after this step: nothing later happens, and what is on disk stays as it was then.
        var closesAfter: String?
        var closed = false
        func did(_ step: String) { if !closed { log.append(step) }; if closesAfter == step { closed = true } }

        @MainActor func flow() -> RecoverFlow {
            RecoverFlow(
                posted: { ref in self.files.contains(ref) ? .init(facts: Facts(video: true, seconds: 12, width: 1080, height: 1920, bitrate: 2_400_000), bytes: self.bytes[ref] ?? 3_600_000) : nil },
                own: { _, _ in self.own },
                photos: { _, _ in self.did("photos"); return self.photos },
                open: { _, _ in self.opens },
                detail: { ref, _ in self.details[ref].map { .init(mean: $0, worst: $0) } },
                encode: { _, _, _ in
                    if case .made(let m) = self.makes, !self.closed { self.files.insert(m.ref) }
                    self.did("encode")
                    let out = self.makes
                    if let next = self.makesNext { self.makes = next }
                    return out
                },
                discard: { m in self.files.remove(m.ref); self.did("discard") },
                has: { self.files.contains($0) },
                apply: { old, made in
                    guard self.applies, !self.closed else { return nil }
                    for (id, media) in self.posts where media.contains(old) { self.posts[id] = media.map { $0 == old ? made.ref : $0 } }
                    self.did("apply")
                    return self.posts.values.filter { $0.contains(made.ref) }.count
                },
                load: { self.ledger },
                change: { edit in if !self.closed { edit(&self.ledger) } })
        }
    }
    private let camera = RecoverSource(place: .photos(id: "A", edited: true), facts: .init(video: true, seconds: 12, width: 2160, height: 3840, bitrate: 50_000_000))

    func testAnExactMatchIsMadeAgainAndTakesThePlaceInTheSamePost() async {
        let p = Phone(); p.photos = .found(camera)
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .better(from: 3_600_000, to: 9_000_000))
        XCTAssertEqual(p.posts, ["post": ["vid_new", "img_other"]], "the same post, in the same place")
        XCTAssertTrue(p.files.contains("vid_small"), "friends may still need the small copy")
        XCTAssertEqual(p.ledger.neededFiles(waiting: ["vid_new"]), ["vid_small"], "kept while friends can't fetch the new one")
        XCTAssertEqual(p.ledger.neededFiles(waiting: []), [], "then an ordinary unused file")
        XCTAssertEqual(p.ledger.settled["vid_new"], .recovered, "the new one isn't offered again")
    }

    func testANearMatchIsNeverSwappedInWithoutThePersonSayingSo() async {
        let p = Phone(); p.photos = .maybe(camera)
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .ask(camera))
        XCTAssertEqual(p.posts["post"], ["vid_small", "img_other"])
        XCTAssertFalse(p.log.contains("encode"))
        XCTAssertEqual(p.ledger.asking["vid_small"], camera, "asked again after quitting Haven")

        let yes = await p.flow().recover("vid_small", approved: camera)
        XCTAssertEqual(yes, .better(from: 3_600_000, to: 9_000_000))
        XCTAssertNil(p.ledger.asking["vid_small"])
    }

    func testAMissingOriginalLeavesThePostAsItIs() async {
        let p = Phone()
        let gone = await p.flow().recover("vid_small")
        XCTAssertEqual(gone, .gone)
        p.photos = .noAccess
        let closed = await p.flow().recover("vid_small")
        XCTAssertEqual(closed, .noAccess)
        p.photos = .found(camera); p.opens = .gone          // deleted between finding it and opening it
        let deleted = await p.flow().recover("vid_small")
        XCTAssertEqual(deleted, .gone)
        p.opens = .later(.cloud)
        let cloud = await p.flow().recover("vid_small")
        XCTAssertEqual(cloud, .later(.cloud), "iCloud didn't answer: that isn't gone")
        XCTAssertEqual(p.posts["post"], ["vid_small", "img_other"])
        XCTAssertTrue(p.ledger.settled.isEmpty, "it can be tried again")
        let nothing = await p.flow().recover("vid_never")
        XCTAssertEqual(nothing, .notHere)
    }

    func testClosingHavenAtAnyStepEndsWithTheBetterCopyInThePost() async {
        for step in ["photos", "encode", "apply"] {
            let p = Phone(); p.photos = .found(camera); p.closesAfter = step
            _ = await p.flow().recover("vid_small")
            XCTAssertTrue(p.files.contains("vid_small"), step)
            let shown = p.posts["post"]![0]
            XCTAssertTrue(p.files.contains(shown), "\(step): the post never names a file that isn't there")

            p.closed = false; p.closesAfter = nil                              // opened again
            let again = await p.flow().recover("vid_small")
            XCTAssertEqual(again, .better(from: 3_600_000, to: 9_000_000), step)
            XCTAssertEqual(p.posts["post"], ["vid_new", "img_other"], step)
            XCTAssertTrue(p.ledger.made.isEmpty, step)
            XCTAssertEqual(p.ledger.replaced["vid_small"], "vid_new", "\(step): the small one stays until friends have the new one")
        }
    }

    func testWhatIsMadeIsNotMadeTwiceWhenThePostCouldNotBeChangedYet() async {
        let p = Phone(); p.photos = .found(camera); p.applies = false
        let first = await p.flow().recover("vid_small")
        XCTAssertEqual(first, .later(.interrupted))
        XCTAssertEqual(p.ledger.neededFiles(waiting: []), ["vid_new", "img_still"], "no clean-up takes it meanwhile")
        p.applies = true
        let second = await p.flow().recover("vid_small")
        XCTAssertEqual(second, .better(from: 3_600_000, to: 9_000_000))
        XCTAssertEqual(p.log.filter { $0 == "encode" }.count, 1)
    }

    func testAPostTakenBackMeanwhileIsLeftAlone() async {
        let p = Phone(); p.photos = .found(camera); p.applies = false
        _ = await p.flow().recover("vid_small")
        p.posts = [:]; p.applies = true
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .unused)
        XCTAssertTrue(p.ledger.made.isEmpty)
        XCTAssertNil(p.ledger.replaced["vid_small"])
    }

    func testANewCopyThatIsNoBetterIsThrownAway() async {
        let p = Phone(); p.photos = .found(camera); p.details["vid_new"] = 0.83
        let r = await p.flow().recover("vid_small")
        let old = RecoverMatch.Kept(mean: 0.82, worst: 0.82), new = RecoverMatch.Kept(mean: 0.83, worst: 0.83)
        XCTAssertEqual(r, .noGain(.init(old: old, new: new, oldBytes: 3_600_000, newBytes: 9_000_000, source: camera)))
        XCTAssertFalse(p.files.contains("vid_new"))
        XCTAssertEqual(p.posts["post"], ["vid_small", "img_other"])
        XCTAssertEqual(p.ledger.settled["vid_small"], .noGain)
    }

    // MARK: a new copy that isn't used

    func testUseTheNewOneAnywayPutsItInThePost() async {
        let p = Phone(); p.details["vid_new"] = 0.83       // no longer found by itself: the source is remembered
        p.ledger.insisted = ["vid_small": camera]
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .better(from: 3_600_000, to: 9_000_000))
        XCTAssertEqual(p.posts["post"], ["vid_new", "img_other"])
        XCTAssertEqual(p.log, ["encode", "apply"])
        XCTAssertEqual(p.ledger.insisted, [:])
    }

    func testEvenThenItMayNotBeFarTooLarge() async {
        let p = Phone(); p.bytes["vid_new"] = 50_000_000
        p.ledger.insisted = ["vid_small": camera]
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .tooLarge)
        XCTAssertEqual(p.posts["post"], ["vid_small", "img_other"])
    }

    func testTheSameFileAgainIsSaidToBeThat() async {
        let p = Phone(); p.photos = .found(camera)
        p.makes = .made(.init(ref: "vid_small", poster: nil, bytes: 3_600_000))
        guard case .noGain(let why) = await p.flow().recover("vid_small") else { return XCTFail() }
        XCTAssertTrue(why.identical)
        XCTAssertTrue(p.files.contains("vid_small"), "it is the one in the post")
    }

    func testWhatCouldNotBeComparedIsNotSaidToBeCompared() async {
        let p = Phone(); p.photos = .found(camera); p.details = [:]; p.bytes["vid_new"] = 3_700_000
        p.makes = .made(.init(ref: "vid_new", poster: nil, bytes: 3_700_000))
        guard case .noGain(let why) = await p.flow().recover("vid_small") else { return XCTFail() }
        XCTAssertFalse(why.compared)
        XCTAssertNil(p.ledger.settled["vid_small"], "it is tried again another time")
    }

    // MARK: progress

    func testABarOnlyMovesOnWhatWasMeasured() {
        var p = RecoverPace(now: 100)
        XCTAssertNil(p.fraction)
        p.report(0.1, pass: 1, now: 104); p.report(0.08, pass: 1, now: 105)
        XCTAssertEqual(p.fraction, 0.1)
        XCTAssertFalse(p.isQuiet(now: 120)); XCTAssertTrue(p.isQuiet(now: 135))
        p.report(0.2, pass: 1, now: 136)
        XCTAssertFalse(p.isQuiet(now: 137))
        // Too large: once more from the start.
        p.report(1, pass: 1, now: 150); p.report(0.01, pass: 2, now: 152)
        XCTAssertEqual(p.pass, 2); XCTAssertEqual(p.fraction, 0.01)
        p.report(0.99, pass: 1, now: 152)
        XCTAssertEqual(p.fraction, 0.01, "a last word of the first round")
        p.report(1, pass: 3, now: 170)
        XCTAssertEqual(p.pass, 2); XCTAssertEqual(p.fraction, 1)
        // Haven was left and it started over.
        p.report(0, pass: 1, now: 200)
        XCTAssertEqual(p.pass, 1); XCTAssertEqual(p.fraction, 0)
    }

    func testTimeLeftIsOnlySaidWhenItIsSteady() {
        var p = RecoverPace(now: 0)
        p.report(0.05, pass: 1, now: 10); XCTAssertNil(p.left)
        for i in 2...6 { p.report(Double(i) * 0.05, pass: 1, now: Double(i) * 10) }
        XCTAssertEqual(try XCTUnwrap(p.left), 140, accuracy: 1)
        p.report(0.31, pass: 1, now: 160)
        XCTAssertNil(p.left, "it slowed down: nobody knows")
    }

    func testTheTallyCountsWhatIsThroughAndWhatItWeighs() {
        let t = RecoverTally(order: ["a", "b", "c", "d", "e"], waiting: ["d", "e"],
                             results: ["a": .better(from: 10, to: 25), "b": .gone, "c": .corrected(from: 900, to: 90)], bytes: ["b": 7, "d": 1])
        XCTAssertEqual(t.done, 3); XCTAssertEqual(t.total, 5)
        XCTAssertEqual(t.before, 917); XCTAssertEqual(t.after, 122)
    }

    // MARK: copies that come out far too large (seen on a phone, Dec 30, 2026: 122 MB for half a minute)

    func testACopyFarOverTheLimitForItsLengthNeverGoesOut() async {
        let p = Phone(); p.photos = .found(camera)
        p.makes = .made(.init(ref: "vid_new", poster: nil, bytes: 50_000_000)); p.bytes["vid_new"] = 50_000_000
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .tooLarge)
        XCTAssertEqual(p.posts, ["post": ["vid_small", "img_other"]])
        XCTAssertFalse(p.files.contains("vid_new"), "thrown away")
        XCTAssertTrue(p.ledger.made.isEmpty)
        XCTAssertNil(p.ledger.settled["vid_small"], "it may be tried again")
    }

    func testACopyThatCameOutTooLargeIsCompressedOnceMore() async {
        let p = Phone(); p.photos = .found(camera)
        p.makes = .made(.init(ref: "vid_huge", poster: "img_still", bytes: 50_000_000, asset: "photo")); p.bytes["vid_huge"] = 50_000_000
        p.makesNext = .made(.init(ref: "vid_new", poster: "img_still", bytes: 9_000_000))
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .better(from: 3_600_000, to: 9_000_000))
        XCTAssertEqual(p.posts["post"], ["vid_new", "img_other"])
        XCTAssertEqual(p.log, ["photos", "encode", "encode", "discard", "apply"])
        XCTAssertFalse(p.files.contains("vid_huge"))
    }

    func testWhatTheEncoderSaysAboutTheSizeIsNotBelieved() async {
        let p = Phone(); p.photos = .found(camera)
        p.bytes["vid_new"] = 50_000_000         // it says 9 MB
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .tooLarge)
        XCTAssertEqual(p.posts["post"], ["vid_small", "img_other"])
    }

    func testATooLargeCopyFromBeforeAnUpdateIsMadeAgainInsteadOfGoingOut() async {
        let p = Phone(); p.photos = .found(camera)
        p.files.insert("vid_huge"); p.bytes["vid_huge"] = 50_000_000
        p.ledger.made["vid_small"] = .init(ref: "vid_huge", poster: nil, bytes: 50_000_000)
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .better(from: 3_600_000, to: 9_000_000))
        XCTAssertEqual(p.posts["post"], ["vid_new", "img_other"])
        XCTAssertFalse(p.files.contains("vid_huge"))
    }

    /// vid_small was replaced by vid_huge, which is in the post now.
    private func withAHugeOneInThePost() -> Phone {
        let p = Phone()
        p.files.insert("vid_huge"); p.bytes["vid_huge"] = 50_000_000
        p.posts = ["post": ["vid_huge", "img_other"]]
        p.ledger.replaced = ["vid_small": "vid_huge"]
        p.ledger.settled = ["vid_small": .recovered, "vid_huge": .recovered]
        return p
    }

    func testAHugeCopyThatWentOutIsReplacedInTheSamePost() async {
        let p = withAHugeOneInThePost()
        let r = await p.flow().recover("vid_huge")
        XCTAssertEqual(r, .corrected(from: 50_000_000, to: 9_000_000))
        XCTAssertEqual(p.posts, ["post": ["vid_new", "img_other"]])
        XCTAssertEqual(p.log, ["encode", "apply"], "nothing is looked for or downloaded")
        XCTAssertEqual(p.ledger.replaced, ["vid_small": "vid_new", "vid_huge": "vid_new"])
        XCTAssertEqual(p.ledger.settled["vid_new"], .recovered)
        XCTAssertEqual(p.ledger.spent, ["vid_huge"], "deleted once nobody waits for it")
        XCTAssertEqual(p.ledger.neededFiles(waiting: ["vid_new"]), ["vid_small", "vid_huge"], "friends show one of these until then")
    }

    func testClosingHavenWhileAHugeOneIsReplacedEndsWithTheRightOne() async {
        for step in ["encode", "apply"] {
            let p = withAHugeOneInThePost(); p.closesAfter = step
            _ = await p.flow().recover("vid_huge")
            p.closesAfter = nil; p.closed = false
            _ = await p.flow().recover("vid_huge")
            XCTAssertEqual(p.posts["post"], ["vid_new", "img_other"], step)
            XCTAssertEqual(p.ledger.replaced["vid_small"], "vid_new", step)
            XCTAssertTrue(p.ledger.made.isEmpty, step)
        }
    }

    func testIfItCantBeMadeSmallerThePostIsLeftAlone() async {
        let p = withAHugeOneInThePost(); p.bytes["vid_new"] = 48_000_000
        p.makes = .made(.init(ref: "vid_new", poster: nil, bytes: 48_000_000))
        let r = await p.flow().recover("vid_huge")
        XCTAssertEqual(r, .tooLarge)
        XCTAssertEqual(p.posts["post"], ["vid_huge", "img_other"])
        XCTAssertNil(p.ledger.spent)
    }

    func testALedgerFromAnEarlierVersionIsStillRead() throws {
        let old = #"{"queue":[],"made":{"a":{"ref":"b","bytes":3}},"settled":{"a":"recovered"},"asking":{},"replaced":{"a":"b"},"settings":"x"}"#
        let l = try JSONDecoder().decode(RecoverLedger.self, from: Data(old.utf8))
        XCTAssertEqual(l.replaced, ["a": "b"])
        XCTAssertEqual(l.made["a"]?.ref, "b")
    }

    func testOneThatAlreadyLooksLikeTheOriginalIsNotTouched() async {
        let p = Phone(); p.photos = .found(camera); p.details["vid_small"] = 0.991
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .fine)
        XCTAssertFalse(p.log.contains("encode"))
    }

    // MARK: animated pictures that had become stills

    private func moving(_ p: Phone, makes: Bool) -> RecoverFlow {
        p.files.insert("img_still"); p.posts["gif"] = ["img_still"]
        p.details["img_still"] = 0.999; p.details["img_new"] = 0.9
        p.makes = .made(.init(ref: "img_new", poster: nil, bytes: 3_000_000))
        var flow = p.flow()
        flow.posted = { ref in p.files.contains(ref) ? .init(facts: .init(video: false, width: 480, height: 270, moves: ref == "img_new" && makes ? true : nil), bytes: 60_000) : nil }
        return flow
    }
    private let gif = RecoverSource(place: .photos(id: "G", edited: true), facts: .init(video: false, width: 480, height: 270, moves: true))

    /// Its first frame is as good as it was, and it takes far more bytes: neither counts.
    func testAGifThatHadBecomeAStillMovesAgain() async {
        let p = Phone(); p.photos = .found(gif)
        let r = await moving(p, makes: true).recover("img_still")
        XCTAssertEqual(r, .better(from: 60_000, to: 3_000_000))
        XCTAssertEqual(p.posts["gif"], ["img_new"])
    }

    func testIfTheNewOneDoesntMoveEitherThePostIsLeftAlone() async {
        let p = Phone(); p.photos = .found(gif)
        _ = await moving(p, makes: false).recover("img_still")
        XCTAssertEqual(p.posts["gif"], ["img_still"])
    }

    func testStillsThatWereSettledBeforeGifsKeptMovingAreLookedAtOnceMore() {
        var l = RecoverLedger()
        l.use(settings: "8")
        l.settled = ["img_a": .fine, "vid_b": .fine, "img_c": .recovered]
        l.use(settings: "8 \(RecoverLedger.moving)")
        XCTAssertEqual(l.settled, ["vid_b": .fine, "img_c": .recovered])
        l.settled["img_a"] = .fine
        l.use(settings: "9 \(RecoverLedger.moving)")
        XCTAssertEqual(l.settled["img_a"], .fine, "once")
    }

    // MARK: Haven's own larger copies

    private func mine(_ longest: Int, _ bitrate: Int) -> RecoverSource {
        .init(place: .haven("vid_large"), facts: .init(video: true, seconds: 12, width: longest * 9 / 16, height: longest, bitrate: bitrate))
    }

    func testHavensOwnGoodCopyComesFirstAndPhotosIsNotEvenAsked() async {
        let p = Phone(); p.own = mine(3840, 45_000_000); p.photos = .noAccess
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .better(from: 3_600_000, to: 9_000_000))
        XCTAssertFalse(p.log.contains("photos"))
    }

    func testTheBetterOfTheTwoIsUsed() async {
        for (own, wins) in [(mine(1920, 8_000_000), camera), (mine(1920, 60_000_000), camera)] {
            let p = Phone(); p.own = own; p.photos = .found(wins)
            var used: RecoverSource?
            var flow = p.flow()
            let open = flow.open
            flow.open = { s, posted in used = s; return await open(s, posted) }
            _ = await flow.recover("vid_small")
            XCTAssertEqual(used, RecoverMatch.isPlenty(own.facts) ? own : wins)
        }
        let p = Phone(); p.own = mine(1920, 8_000_000); p.photos = .maybe(camera)
        let r = await p.flow().recover("vid_small")
        XCTAssertEqual(r, .better(from: 3_600_000, to: 9_000_000), "nobody is asked while there is a sure one")
    }

    // MARK: the ledger

    func testAfterTheSettingsImproveWhatGainedNothingIsOfferedAgain() {
        var l = RecoverLedger()
        l.use(settings: "2.4")
        l.settled = ["a": .noGain, "b": .fine, "c": .recovered, "d": .left]
        l.use(settings: "2.4")
        XCTAssertEqual(l.settled.count, 4)
        l.use(settings: "8")
        XCTAssertEqual(l.settled, ["b": .fine, "c": .recovered, "d": .left])
    }

    func testTheLedgerSurvivesQuitting() throws {
        var l = RecoverLedger()
        l.queue = ["a", "b"]; l.asking["a"] = camera; l.made["b"] = .init(ref: "c", poster: nil, bytes: 1, from: "d")
        l.settled["x"] = .noGain; l.replaced["y"] = "z"
        XCTAssertEqual(try JSONDecoder().decode(RecoverLedger.self, from: JSONEncoder().encode(l)), l)
        for i in 0..<3000 { l.settled["\(i)"] = .fine }
        l.trim()
        XCTAssertLessThanOrEqual(l.settled.count, RecoverLedger.limit)
    }
}

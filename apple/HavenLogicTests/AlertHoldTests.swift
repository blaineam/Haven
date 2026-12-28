import XCTest

/// An alert waits for its content, and every wait ends.
@MainActor
final class AlertHoldTests: XCTestCase {
    private let media = ["img_a", "thumb:img_a:img_t", "preview:img_a:img_p", "aud_b", "geo:1,2", "vid_c", "poster:vid_c:img_s", "img_s"]

    func testOneLookAtEachPictureIsEnough() {
        XCTAssertEqual(AlertHold.firstLooks(media), [["img_a", "img_p", "img_t"], ["aud_b"]])
        XCTAssertEqual(AlertHold.firstLooks(media, videoStills: true).last, ["vid_c", "img_s"], "receiving: a video counts by its still")
        XCTAssertTrue(AlertHold.firstLooks(["vid_x"], videoStills: true).isEmpty, "no still: never wait for a whole video")
        XCTAssertTrue(AlertHold.firstLooks([]).isEmpty, "a reaction, a comment, a text")
        XCTAssertEqual(AlertHold.reactionMedia("gif:img_g"), ["img_g"])
        XCTAssertTrue(AlertHold.reactionMedia("❤️").isEmpty)
        let looks = AlertHold.firstLooks(media)
        XCTAssertFalse(AlertHold.ready(looks) { $0 == "img_t" })
        XCTAssertTrue(AlertHold.ready(looks) { $0 == "img_t" || $0 == "aud_b" })
    }

    func testWhatWasTakenBackIsNeverTheNews() {
        typealias Item = (id: String, at: UInt64, gone: Bool)
        func newest(_ items: [Item], announced: Set<String> = []) -> String? {
            AlertHold.newest(items, at: \.at, takenBack: \.gone) { announced.contains($0.id) }?.id
        }
        XCTAssertEqual(newest([("a", 1, false), ("b", 2, false)]), "b")
        XCTAssertEqual(newest([("a", 1, false), ("b", 2, true)]), "a", "b came and went unseen: a is still news")
        XCTAssertNil(newest([("a", 1, false), ("b", 2, true)], announced: ["b"]), "b was announced, then taken back: a is not news now")
        XCTAssertNil(newest([("b", 2, true)]))
        XCTAssertNil(newest([]))
    }

    func testTheWaitEndsWhenTheContentIsThereOrTheTimeIsSpent() async {
        var looks = 0
        let there = await AlertHold.wait(5, every: 0.01) { looks += 1; return looks == 4 }
        XCTAssertTrue(there)
        XCTAssertEqual(looks, 4)
        let start = Date()
        let never = await AlertHold.wait(0.2, every: 0.01) { false }
        XCTAssertFalse(never, "it goes out anyway")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.19)
        XCTAssertLessThan(AlertHold.seconds, 30, "iOS gives a closing app about 30 s")
    }
}

/// The notification extension asks again until the content is there.
final class PushFetchPlanTests: XCTestCase {
    /// A clock that only moves when the fetch sleeps.
    private final class Clock: @unchecked Sendable { var t: TimeInterval = 0 }

    private func run(_ answers: [PushFetchPlan.Got]) async -> (data: Data?, asked: Int, waited: TimeInterval) {
        let clock = Clock()
        var asked = 0
        let data = await PushFetchPlan.fetch(now: { Date(timeIntervalSince1970: clock.t) }, sleep: { clock.t += $0 }) {
            defer { asked += 1 }
            return answers[min(asked, answers.count - 1)]
        }
        return (data, asked, clock.t)
    }

    func testAnUploadStillOnItsWayIsAskedForAgain() async {
        let env = Data("reaction".utf8)
        let r = await run([.notYet, .notYet, .notYet, .data(env)])
        XCTAssertEqual(r.data, env, "the first 404 used to end it, and the banner showed with nothing behind it")
        XCTAssertEqual(r.asked, 4)
        XCTAssertEqual(r.waited, 3.5, accuracy: 0.01)
        let first = await run([.data(env)])
        XCTAssertEqual(first.waited, 0, "already there: no delay at all")
    }

    func testContentThatNeverComesEndsInsideTheExtensionsTime() async {
        let r = await run([.notYet])
        XCTAssertNil(r.data)
        XCTAssertLessThanOrEqual(r.waited, PushFetchPlan.envelopeSeconds)
        XCTAssertGreaterThan(r.asked, 5)
        XCTAssertLessThan(PushFetchPlan.envelopeSeconds, PushFetchPlan.totalSeconds)
        XCTAssertLessThanOrEqual(PushFetchPlan.totalSeconds, 24, "iOS ends the extension at about 30 s")
    }

    func testNoReachableRelayIsNothingToWaitFor() async {
        let r = await run([.unreachable])
        XCTAssertNil(r.data)
        XCTAssertEqual(r.asked, 1)
        XCTAssertEqual(r.waited, 0)
    }
}

final class PushEnvelopeScratchTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("push-env-\(UUID().uuidString)", isDirectory: true)
        SharedPushEnvelopeScratch.directoryOverride = dir
    }
    override func tearDown() {
        SharedPushEnvelopeScratch.directoryOverride = nil
        try? FileManager.default.removeItem(at: dir)
    }

    func testAnEnvelopeTooBigForThePushInboxIsKeptForTheApp() {
        let big = Data(repeating: 7, count: 40_000)
        XCTAssertFalse(SharedInbox.acceptable(big), "the inbox is for what a push can carry")
        XCTAssertTrue(SharedPushEnvelopeScratch.save(key: "haven/mailbox/c/../../x", env: big))
        XCTAssertTrue(SharedPushEnvelopeScratch.save(key: "haven/mailbox/c/../../x", env: big), "the same one again is one file")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 1, "and the key never names a path")
        XCTAssertEqual(SharedPushEnvelopeScratch.drain(), [big])
        XCTAssertTrue(SharedPushEnvelopeScratch.drain().isEmpty, "taken once")
    }

    func testItIsBounded() {
        XCTAssertFalse(SharedPushEnvelopeScratch.save(key: "k", env: Data()))
        XCTAssertFalse(SharedPushEnvelopeScratch.save(key: "k", env: Data(count: SharedPushEnvelopeScratch.maxTotalBytes + 1)))
        for i in 0..<SharedPushEnvelopeScratch.maxItems { XCTAssertTrue(SharedPushEnvelopeScratch.save(key: "k\(i)", env: Data([1]))) }
        XCTAssertFalse(SharedPushEnvelopeScratch.save(key: "one more", env: Data([1])))
    }
}

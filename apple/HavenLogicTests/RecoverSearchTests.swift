import XCTest
@testable import HavenLogicTests

/// Looking for an original: found as before when it is there, and soon over when it isn't.
final class RecoverSearchTests: XCTestCase {
    private typealias Look = RecoverMatch.Look

    private func look(_ scene: Int, at t: Double, noise: Int = 0) -> Look {
        let n = Look.side
        var g = [UInt8](repeating: 0, count: n * n)
        let seed: Int = scene * 7919 + Int(t * 1000) + noise * 104_729 + 1
        var rng = UInt64(seed)
        let cx: Double = 24 + 16 * sin(t * 1.9 + Double(scene)), cy: Double = 24 + 12 * cos(t * 1.3)
        for y in 0..<n { for x in 0..<n {
            let across: Double = sin(Double(x * (scene % 5 + 1)) * 0.17 + Double(scene) + t * 0.031)
            let down: Double = cos(Double(y) * (0.11 + Double(scene % 3) * 0.07))
            var v: Double = 70 + 55 * across * down
            if abs(Double(x) - cx) < 7, abs(Double(y) - cy) < 7 { v += 80 }
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            if noise > 0 { v += Double(Int(rng >> 33) % (2 * noise + 1) - noise) }
            g[y * n + x] = UInt8(max(0, min(255, v)))
        } }
        return Look(grey: g)
    }
    /// The part of a post that is looked for. `cut`: where in the longer video the post begins.
    private func window(_ scene: Int, _ seconds: Double, cut: Double) -> (looks: [Look], from: Double) {
        let w = RecoverSearch.window(seconds)
        return ((0..<Int(w.length * 15)).map { look(scene, at: cut + w.from + Double($0) / 15, noise: 12) }, w.from)
    }
    /// Samples as a decoder gives them: near where they were asked for, never exactly there.
    private func keys(_ scene: Int, _ whole: Double, for seconds: Double) -> [RecoverSearch.Key] {
        let step = RecoverSearch.step(RecoverSearch.window(seconds).length)
        return stride(from: step / 2, to: whole, by: step).enumerated().map { i, t in
            let at = max(0, min(whole - 0.1, t + step * 0.4 * sin(Double(i) * 2.3)))
            return .init(at: at, look: look(scene, at: at))
        }
    }

    func testATrimmedPostIsFoundInsideTheWholeVideo() throws {
        for (seconds, whole, cut) in [(8.0, 40.0, 21.4), (3, 10, 4), (30, 180, 77.7), (2, 60, 0), (8, 40, 32)] {
            let w = window(3, seconds, cut: cut)
            let start = RecoverSearch.places(window: w.looks, fps: 15, from: w.from, seconds: seconds, keys: keys(3, whole, for: seconds), whole: whole)
            XCTAssertEqual(try XCTUnwrap(start.first, "\(seconds) s at \(cut)"), cut, accuracy: 0.12)
            XCTAssertEqual(RecoverSearch.places(window: w.looks, fps: 15, from: w.from, seconds: seconds, keys: keys(5, whole, for: seconds), whole: whole), [], "another video")
        }
        let w = window(3, 60, cut: 0)
        XCTAssertEqual(RecoverSearch.places(window: w.looks, fps: 15, from: w.from, seconds: 60, keys: keys(3, 40, for: 60), whole: 40), [], "longer than the whole")
        XCTAssertEqual(RecoverSearch.places(window: w.looks, fps: 15, from: w.from, seconds: 60, keys: [], whole: 100), [])
    }

    /// A tripod and hardly anything that moves: the other places are looked at as well.
    func testOtherPlacesAreKeptWhenTheViewHardlyChanges() {
        let w = RecoverSearch.window(6), still = (0..<Int(w.length * 15)).map { _ in look(3, at: 1) }
        let all = RecoverSearch.places(window: still, fps: 15, from: w.from, seconds: 6, keys: (0..<60).map { .init(at: Double($0), look: look(3, at: 1, noise: 3)) }, whole: 60)
        XCTAssertEqual(all.count, 3)
        for a in all { for b in all where a != b { XCTAssertGreaterThan(abs(a - b), 1) } }
    }

    /// It is the number of pictures that takes the time: a few minutes used to be thousands.
    func testALongVideoIsOnlySampled() {
        XCTAssertLessThan(keys(1, 180, for: 20).count, 80)
        XCTAssertLessThan(keys(1, 60, for: 8).count, 40)
        for seconds in [0.8, 2, 5, 12, 60, 600] {
            XCTAssertGreaterThanOrEqual(RecoverSearch.window(seconds).length / RecoverSearch.step(RecoverSearch.window(seconds).length), 3, "\(seconds)")
        }
    }

    func testTheClockStandsStillWhileICloudIsWaitedFor() {
        var c = RecoverSearch.Clock(limit: 10, now: 100)
        XCTAssertEqual(c.fraction(now: 104), 0.4, accuracy: 0.001)
        c.pause(now: 104); c.pause(now: 110)
        XCTAssertEqual(c.fraction(now: 500), 0.4, accuracy: 0.001)
        c.goOn(now: 500); c.goOn(now: 503)
        XCTAssertFalse(c.isOver(now: 505))
        XCTAssertEqual(c.end(now: 505), 506, accuracy: 0.001)
        XCTAssertTrue(c.isOver(now: 506))
        XCTAssertEqual(c.fraction(now: 900), 1)
        XCTAssertEqual(RecoverSearch.Clock(limit: .infinity, now: 0).fraction(now: 50), 0)
        XCTAssertLessThanOrEqual(RecoverSearch.limit, 10)
    }

    private func item(_ id: String, _ seconds: Double, _ longest: Int = 3840, _ created: Double? = 0) -> RecoverMatch.Candidate {
        .init(id: id, facts: .init(video: true, seconds: seconds, width: longest, height: longest * 9 / 16), created: created.map { Date(timeIntervalSince1970: $0) })
    }

    func testTheLikeliestComeFirst() {
        let posted = RecoverMatch.Facts(video: true, seconds: 10, width: 1280, height: 720), day = 86_400.0
        let all = [item("a", 10), item("unlike", 10), item("alike", 10), item("smaller", 10, 640), item("long", 30)]
        let same = RecoverSearch.sameLength(all, posted: posted, stills: ["alike": 0.95, "unlike": 0.1])
        XCTAssertEqual(same.likely.map(\.id), ["alike", "a"], "a still that can't be read rules nothing out")
        XCTAssertEqual(same.unlikely.map(\.id), ["unlike"])
        let longer = [item("month", 20, 3840, 70 * day), item("huge", 900, 3840, 99.5 * day), item("same day", 15, 1920, 99.6 * day), item("after", 15, 3840, 103 * day),
                      item("looks like it", 600, 1920, 50 * day), item("shorter", 5), item("same length", 10)]
        XCTAssertEqual(RecoverSearch.longer(longer, posted: posted, postedAt: Date(timeIntervalSince1970: 100 * day), stills: ["looks like it": 0.9]).map(\.id),
                       ["looks like it", "same day", "huge", "month", "after"])
    }

    func testItIsOnlyLookedForAgainWhenThePhotosHaveChanged() throws {
        let all = [item("a", 10), item("b", 20.04)]
        let one = RecoverSearch.signature(all)
        XCTAssertEqual(one, RecoverSearch.signature(all.reversed()), "the order says nothing")
        XCTAssertEqual(one, "1-2-\(one.split(separator: "-").last ?? "")")
        XCTAssertNotEqual(one, RecoverSearch.signature(all + [item("c", 10)]))
        XCTAssertNotEqual(one, RecoverSearch.signature([item("a", 10), item("b", 12)]), "trimmed in Photos")
        XCTAssertNotEqual(one, RecoverSearch.signature([item("a", 10), item("c", 20.04)]))
        // An older ledger has none, and what is noted survives quitting.
        var ledger = try JSONDecoder().decode(RecoverLedger.self, from: JSONEncoder().encode(RecoverLedger()))
        XCTAssertNil(ledger.searched)
        ledger.searched = ["x": one]
        XCTAssertEqual(try JSONDecoder().decode(RecoverLedger.self, from: JSONEncoder().encode(ledger)).searched, ["x": one])
    }
}

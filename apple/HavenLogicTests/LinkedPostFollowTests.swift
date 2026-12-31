import XCTest

/// The post a tapped notification opens: on screen at once, and never the copy from before the tap.
@MainActor
final class LinkedPostFollowTests: XCTestCase {
    /// A circle on a clock of its own. `plan` says what happens when.
    @MainActor private final class Circle {
        var time: TimeInterval = 0
        var changes: UInt64 = 0
        var post: [String]?            // its reactions; nil = not on this device
        var engineUpAt: TimeInterval = 0
        var readTakes: TimeInterval = 0
        var plan: [(at: TimeInterval, does: @MainActor (Circle) -> Void)] = []
        private(set) var reads = 0
        private(set) var shown: [(at: TimeInterval, post: [String])] = []
        private(set) var missingAt: TimeInterval?

        func arrives(_ reaction: String, at: TimeInterval) {
            plan.append((at, { $0.post = ($0.post ?? []) + [reaction]; $0.changes += 1 }))
        }
        private func pass(_ s: TimeInterval) {
            let end = time + s
            for p in plan.filter({ $0.at <= end }).sorted(by: { $0.at < $1.at }) { time = max(time, p.at); p.does(self) }
            plan.removeAll { $0.at <= end }
            time = end
        }
        func open(for seconds: TimeInterval) async {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    await LinkedPostFollow.run(
                        ready: { self.time >= self.engineUpAt }, changes: { self.changes },
                        read: { self.reads += 1; let now = self.post; self.pass(self.readTakes); return now },
                        show: { self.shown.append((self.time, $0)) }, missing: { self.missingAt = self.time },
                        now: { self.time },
                        sleep: {
                            self.pass($0)
                            if self.time >= seconds { withUnsafeCurrentTask { $0?.cancel() } }
                        })
                }
            }
        }
    }

    func testAReactionThatLandsAfterTheTapAppearsWithoutReopening() async {
        let c = Circle()
        c.post = []
        c.arrives("❤️", at: 1.1)
        await c.open(for: 5)
        XCTAssertEqual(c.shown.map(\.post), [[], ["❤️"]])
        XCTAssertEqual(c.shown.first?.at, 0, "the post itself waits for nothing")
        XCTAssertLessThan(c.shown.last?.at ?? 99, 1.1 + 0.5)
        XCTAssertNil(c.missingAt)
    }

    func testItGoesOnForAsLongAsThePostIsOpen() async {
        let c = Circle()
        c.post = []
        for (i, t) in [2.0, 30, 600].enumerated() { c.arrives("\(i)", at: t) }
        await c.open(for: 700)
        XCTAssertEqual(c.shown.last?.post, ["0", "1", "2"])
        XCTAssertEqual(c.reads, 4, "one read to open it and one per change, not one per look")
    }

    func testWhatArrivesDuringAReadIsReadAgain() async {
        let c = Circle()
        c.post = []
        c.readTakes = 0.4
        c.arrives("❤️", at: 0.2)       // the engine answers with the post as it was at 0
        await c.open(for: 6)
        XCTAssertEqual(c.shown.map(\.post), [[], ["❤️"]])
    }

    func testAnUnchangedPostIsNotShownAgain() async {
        let c = Circle()
        c.post = ["❤️"]
        c.plan = [(1, { $0.changes += 1 }), (2, { $0.changes += 1 })]   // something else in the circle
        await c.open(for: 4)
        XCTAssertEqual(c.reads, 3)
        XCTAssertEqual(c.shown.count, 1)
    }

    /// Tapped with Haven closed: the engine opens, the post is there, then what the push brought.
    func testFromAClosedAppTheEngineMayTakeItsTime() async {
        let c = Circle()
        c.engineUpAt = 12
        c.post = []
        c.arrives("❤️", at: 12.6)
        await c.open(for: 20)
        XCTAssertNil(c.missingAt, "starting up is not 'unavailable'")
        XCTAssertEqual(c.shown.map(\.post), [[], ["❤️"]])
        XCTAssertEqual(c.shown.first?.at ?? 0, 12, accuracy: 0.3)
    }

    func testAPostStillOnItsWayIsCalledMissingAndThenShown() async {
        let c = Circle()
        c.arrives("❤️", at: 15)        // the post comes with it
        await c.open(for: 20)
        XCTAssertEqual(c.missingAt ?? 0, LinkedPostFollow.grace, accuracy: 0.5)
        XCTAssertEqual(c.shown.map(\.post), [["❤️"]], "it takes the place of 'unavailable' by itself")
        XCTAssertLessThan(c.reads, 30, "after that only a change is a reason to look")
    }

    func testAnEngineThatNeverOpensEndsTheSpinner() async {
        let c = Circle()
        c.engineUpAt = .infinity
        await c.open(for: 60)
        XCTAssertEqual(c.missingAt ?? 0, LinkedPostFollow.graceWithoutEngine, accuracy: 0.5)
        XCTAssertEqual(c.reads, 0)
    }

    func testAPostThatGoesAwayStaysOnScreen() async {
        let c = Circle()
        c.post = ["❤️"]
        c.plan = [(1, { $0.post = nil; $0.changes += 1 })]
        await c.open(for: 10)
        XCTAssertEqual(c.shown.map(\.post), [["❤️"]])
        XCTAssertNil(c.missingAt)
    }

    func testABacklogTakesAFifthOfTheEngineAtMost() async {
        let c = Circle()
        c.post = []
        c.readTakes = 0.5
        for i in 0..<400 { c.arrives("\(i)", at: Double(i) * 0.05) }    // 20 seconds of it
        await c.open(for: 20)
        XCTAssertLessThanOrEqual(Double(c.reads) * c.readTakes, 20 / 5 + 0.5)
    }

    func testAReadThatHadToWaitItsTurnDoesNotHoldUpTheNextOne() async {
        let c = Circle()
        c.post = []
        c.readTakes = 8                 // starting up, behind everything that came in meanwhile
        c.arrives("❤️", at: 3)
        c.plan.append((8, { $0.readTakes = 0.05 }))
        await c.open(for: 30)
        XCTAssertEqual(c.shown.map(\.post), [[], ["❤️"]])
        XCTAssertLessThan(c.shown.last?.at ?? 99, 8 + LinkedPostFollow.longest + 0.5)
    }
}

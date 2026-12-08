import XCTest

final class WatchedReloadTests: XCTestCase {
    func testActiveCircleAlwaysReloads() {
        XCTAssertEqual(WatchedReload.circlesToReload(stale: ["a", "b"], watchedAt: [:], activeCircleId: "a", nowMs: 1_000_000), ["a"])
    }
    func testRecentlyReadThreadReloads() {
        let r = WatchedReload.circlesToReload(stale: ["dm:x"], watchedAt: ["dm:x": 950_000], activeCircleId: "a", nowMs: 1_000_000)
        XCTAssertEqual(r, ["dm:x"])
    }
    func testLongUnreadThreadStaysLazy() {
        let r = WatchedReload.circlesToReload(stale: ["dm:x"], watchedAt: ["dm:x": 1_000], activeCircleId: "a", nowMs: 1_000_000)
        XCTAssertEqual(r, [])
    }
    func testNonStaleNeverReloads() {
        XCTAssertEqual(WatchedReload.circlesToReload(stale: [], watchedAt: ["a": 1], activeCircleId: "a", nowMs: 2), [])
    }
}

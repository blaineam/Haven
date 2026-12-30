import XCTest
@testable import HavenUITestHost

/// The photo suggestion's memory on this device: a dismissal is kept, and a reset forgets it.
@MainActor
final class PhotoNudgeStoreTests: XCTestCase {
    override func setUp() async throws { PhotoNudgeStore.shared.wipe() }
    override func tearDown() async throws { PhotoNudgeStore.shared.wipe() }

    func testADismissalIsWrittenDownAndAResetForgetsIt() throws {
        let store = PhotoNudgeStore.shared
        XCTAssertTrue(store.state.isDue(hasPhoto: false, friends: 1))
        store.dismiss()
        XCTAssertFalse(store.state.isDue(hasPhoto: false, friends: 1))
        let kept = try XCTUnwrap(UserDefaults.standard.data(forKey: "haven.photoNudge"))
        XCTAssertEqual(try JSONDecoder().decode(PhotoNudge.self, from: kept).dismissals, 1)
        store.wipe()
        XCTAssertEqual(store.state, PhotoNudge())
        XCTAssertNil(UserDefaults.standard.data(forKey: "haven.photoNudge"))
    }
}

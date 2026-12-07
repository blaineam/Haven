import XCTest

final class StoryStillTests: XCTestCase {
    private let viewfinder = CGSize(width: 1080, height: 1920)

    func testAPortraitStillIsUsedWhateverItsResolution() {
        XCTAssertTrue(StoryStill.matchesViewfinder(photo: CGSize(width: 1080, height: 1920), viewfinder: viewfinder))
        XCTAssertTrue(StoryStill.matchesViewfinder(photo: CGSize(width: 3024, height: 4032), viewfinder: viewfinder))
    }

    func testAStillTurnedSidewaysIsNot() {
        XCTAssertFalse(StoryStill.matchesViewfinder(photo: CGSize(width: 1920, height: 1080), viewfinder: viewfinder))
        XCTAssertFalse(StoryStill.matchesViewfinder(photo: CGSize(width: 4032, height: 3024), viewfinder: viewfinder))
    }

    func testWithoutAViewfinderFrameTheStillIsUsed() {
        XCTAssertTrue(StoryStill.matchesViewfinder(photo: CGSize(width: 1920, height: 1080), viewfinder: .zero))
    }
}

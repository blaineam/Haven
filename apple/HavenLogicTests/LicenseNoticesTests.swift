import XCTest

final class LicenseNoticesTests: XCTestCase {
    func testChunksRoundTripExactly() {
        let text = (1...103).map { "line \($0)" }.joined(separator: "\n")
        let chunks = LicenseNotices.chunk(text, lines: 40)
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks.joined(separator: "\n"), text)
    }

    func testEmptyTextHasNoChunks() {
        XCTAssertEqual(LicenseNotices.chunk("", lines: 40), [""])
    }

    func testBlankLinesSurvive() {
        let text = "a\n\n\nb"
        XCTAssertEqual(LicenseNotices.chunk(text, lines: 2).joined(separator: "\n"), text)
    }
}

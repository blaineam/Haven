import XCTest

/// The profile photo's crop: what it covers, that it never leaves the picture, and that a pinch holds its point.
final class AvatarCropTests: XCTestCase {
    private let wide = CGSize(width: 4000, height: 3000)
    private let tall = CGSize(width: 1080, height: 1920)

    private func assertInside(_ c: AvatarCrop, _ picture: CGSize, line: UInt = #line) {
        let r = c.rect(in: picture)
        XCTAssertGreaterThanOrEqual(r.minX, -0.001, line: line)
        XCTAssertGreaterThanOrEqual(r.minY, -0.001, line: line)
        XCTAssertLessThanOrEqual(r.maxX, picture.width + 0.001, line: line)
        XCTAssertLessThanOrEqual(r.maxY, picture.height + 0.001, line: line)
        XCTAssertEqual(r.width, r.height, accuracy: 0.001, line: line)
    }

    func testStartsAsTheMiddleSquareHavenAlwaysShowed() {
        XCTAssertEqual(AvatarCrop().rect(in: wide), CGRect(x: 500, y: 0, width: 3000, height: 3000))
        XCTAssertEqual(AvatarCrop().rect(in: tall), CGRect(x: 0, y: 420, width: 1080, height: 1080))
        XCTAssertEqual(AvatarCrop().clamped(to: wide), AvatarCrop())
    }

    func testDraggingFollowsTheFingerAndStopsAtTheEdge() {
        // A 300-point view shows 3000 pixels: 30 points to the right uncovers 300 pixels on the left.
        let c = AvatarCrop().dragged(dx: 30, dy: 0, viewSide: 300, picture: wide)
        XCTAssertEqual(c.rect(in: wide).minX, 200, accuracy: 0.001)
        let far = c.dragged(dx: 5000, dy: 5000, viewSide: 300, picture: wide)
        XCTAssertEqual(far.rect(in: wide).minX, 0, accuracy: 0.001)
        assertInside(far, wide)
        let other = c.dragged(dx: -5000, dy: -5000, viewSide: 300, picture: wide)
        XCTAssertEqual(other.rect(in: wide).maxX, 4000, accuracy: 0.001)
        XCTAssertEqual(AvatarCrop().dragged(dx: 5, dy: 5, viewSide: 0, picture: wide), AvatarCrop(), "no view yet, no move")
    }

    func testZoomKeepsThePointUnderTheFingers() {
        let start = AvatarCrop(centerX: 0.4, centerY: 0.5, zoom: 2)
        let before = start.rect(in: wide)
        let c = start.zoomed(to: 4, anchorX: 0.25, anchorY: 0.75, picture: wide)
        let after = c.rect(in: wide)
        XCTAssertEqual(before.minX + 0.25 * before.width, after.minX + 0.25 * after.width, accuracy: 0.001)
        XCTAssertEqual(before.minY + 0.75 * before.height, after.minY + 0.75 * after.height, accuracy: 0.001)
        // All the way out again is the whole middle square in height, still inside.
        let out = c.zoomed(to: 0.2, picture: wide)
        XCTAssertEqual(out.zoom, 1)
        assertInside(out, wide)
    }

    func testZoomStopsWhereThePhotoFriendsSeeWouldBlur() {
        XCTAssertEqual(AvatarCrop.maxZoom(for: wide), 8)
        XCTAssertEqual(AvatarCrop.maxZoom(for: tall), 1080.0 / 192, accuracy: 0.001)
        XCTAssertEqual(AvatarCrop.maxZoom(for: CGSize(width: 200, height: 100)), 3, "a small picture still zooms")
        let c = AvatarCrop().zoomed(to: 100, picture: tall)
        XCTAssertEqual(c.rect(in: tall).width, 192, accuracy: 0.001)
    }

    func testStepsForKeysAndVoiceOver() {
        let c = AvatarCrop().zoomed(to: 2, picture: wide)
        let left = c.nudged(x: -1, y: 0, picture: wide)
        XCTAssertEqual(left.rect(in: wide).minX - c.rect(in: wide).minX, 1500 * AvatarCrop.nudge, accuracy: 0.001,
                       "moving the picture left shows more of its right side")
        XCTAssertEqual(left.nudged(x: 1, y: 0, picture: wide).centerX, c.centerX, accuracy: 0.000_001)
        var edge = c
        for _ in 0..<100 { edge = edge.nudged(x: 1, y: -1, picture: wide) }
        assertInside(edge, wide)
    }

    func testThePictureIsDrawnSoTheSquareFillsTheView() {
        let c = AvatarCrop(centerX: 0.5, centerY: 0.5, zoom: 2)
        XCTAssertEqual(c.pictureFrame(viewSide: 300, picture: wide), CGRect(x: -250, y: -150, width: 800, height: 600))
    }

    func testSliderCoversTheWholeRange() {
        XCTAssertEqual(AvatarCrop().sliderValue(for: wide), 0)
        XCTAssertEqual(AvatarCrop.zoom(atSlider: 0, for: wide), 1)
        XCTAssertEqual(AvatarCrop.zoom(atSlider: 1, for: wide), 8, accuracy: 0.000_001)
        let mid = AvatarCrop().zoomed(to: AvatarCrop.zoom(atSlider: 0.5, for: wide), picture: wide)
        XCTAssertEqual(mid.sliderValue(for: wide), 0.5, accuracy: 0.000_001)
    }

    func testBadValuesFromDiskFallBackToTheMiddle() {
        let c = AvatarCrop(centerX: .nan, centerY: 9, zoom: .infinity).clamped(to: wide)
        XCTAssertEqual(c.zoom, 1)
        XCTAssertEqual(c.centerX, 0.5)
        assertInside(c, wide)
    }
}

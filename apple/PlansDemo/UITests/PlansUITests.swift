import XCTest

final class PlansUITests: XCTestCase {
    private func shot(_ n: String) { let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = n; a.lifetime = .keepAlways; add(a) }
    private func open(_ args: [String]) -> (XCUIApplication, XCUIElement) {
        continueAfterFailure = true
        let app = XCUIApplication(); app.launchArguments = args; app.launch()
        let card = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'See the difference'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 20)); return (app, card)
    }
    /// Bring the whole card into view by pulling the page from the top of the screen.
    private func reveal(_ app: XCUIApplication, _ card: XCUIElement) {
        for _ in 0..<6 where card.frame.maxY > app.frame.height * 0.72 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.55)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.35))); sleep(1)
        }
    }
    func testSlider() {
        let (app, card) = open(["-light"]); shot("1-first"); reveal(app, card); sleep(9); shot("2-playing")
        let art = card.frame.minY + 120, w = app.frame.width
        func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate { app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)) }
        // Sideways over the picture: the handle moves, the page doesn't.
        let y0 = card.frame.minY; at(w * 0.5, art).press(forDuration: 0.05, thenDragTo: at(w * 0.8, art + 6)); sleep(1); shot("3-right")
        XCTAssertEqual(card.frame.minY, y0, accuracy: 2, "a sideways drag must not scroll")
        at(w * 0.8, art).press(forDuration: 0.05, thenDragTo: at(w * 0.2, art)); sleep(1); shot("4-left"); XCTAssertEqual(card.frame.minY, y0, accuracy: 2)
        at(w * 0.5, art).tap(); sleep(1); shot("5-tap")
        // Up over the picture: the page scrolls, as much as beside it.
        func pull(_ name: String, _ x: CGFloat, _ from: CGFloat) -> CGFloat {
            let y = card.frame.minY; at(x, from).press(forDuration: 0.05, thenDragTo: at(x, from - 150)); sleep(2); let d = y - card.frame.minY
            print("PULL \(name) at \(Int(x)),\(Int(from)) card \(card.frame) before \(y) moved \(d)"); shot("6-\(name)"); return d
        }
        let onPicture = pull("picture", w * 0.35, card.frame.minY + 150), beside = pull("text", w * 0.35, card.frame.maxY - 25)
        let back = card.frame.minY; at(w * 0.35, 200).press(forDuration: 0.05, thenDragTo: at(w * 0.35, 420)); sleep(1); print("BACK \(card.frame.minY - back)")
        XCTAssertGreaterThan(onPicture, 60, "the card must not hold up scrolling (beside the picture: \(beside))")
    }
    func testStill() { let (app, card) = open(["-still", "-dark"]); reveal(app, card); sleep(2); shot("7-still-dark"); XCUIDevice.shared.orientation = .landscapeLeft; sleep(2); shot("8-landscape") }
    func testLarge() { let (app, card) = open(["-light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]); reveal(app, card); sleep(8); shot("9-large") }
    func testGerman() {
        let app = XCUIApplication(); app.launchArguments = ["-light", "-AppleLanguages", "(de)"]; app.launch()
        let card = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Sieh den Unterschied'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 20)); reveal(app, card); sleep(8); shot("10-german")
    }
}

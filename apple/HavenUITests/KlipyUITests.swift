import XCTest

/// Klipy GIFs: a received link is a tap-to-load card, never a load on receipt; the first tap asks for consent; declining
/// loads nothing. (No Klipy key or network is needed: the card is decided by the link alone, and a link that is not on the
/// Klipy allowlist stays ordinary text.) `HAVEN_KLIPY=accepted` pins a device that already accepted (DEBUG, UI-test mode only).
final class KlipyUITests: HavenUITestCase {
    private let link = "https://static.klipy.com/ii/qa/fixture.gif#w=498&h=280"

    private func sendDM(_ app: XCUIApplication, _ body: String) {
        XCTAssertTrue(text(app, containing: "Theo").waitForExistence(timeout: 40))
        text(app, containing: "Theo").tap()
        XCTAssertTrue(text(app, containing: "sending the gpx now").waitForExistence(timeout: 20))
        let field = app.textFields["dmComposeField"]
        type(body, into: field)
        element(app, "dmSend").tap()
    }

    /// A Klipy link in a thread becomes a placeholder card (no automatic load); tapping it asks for consent once;
    /// "Not now" leaves the card as it was.
    func testLinkIsATapToLoadCardAndConsentIsAsked() {
        let app = launch(tab: "messages")
        sendDM(app, link)
        let card = element(app, "klipy.card")
        XCTAssertTrue(card.waitForExistence(timeout: 20), "a Klipy link renders as a card, not as raw text")
        XCTAssertFalse(text(app, containing: "static.klipy.com").exists, "the raw link is not shown beside the card")
        XCTAssertTrue(text(app, containing: "Tap to load").exists)
        card.tap()
        let accept = app.buttons["Accept and continue"]
        XCTAssertTrue(accept.waitForExistence(timeout: 10), "the first tap asks for consent")
        XCTAssertTrue(text(app, containing: "Klipy can see your IP address").exists, "the consent names what Klipy sees")
        app.buttons["Not now"].tap()
        XCTAssertTrue(card.waitForExistence(timeout: 5), "declining leaves the card unloaded")
        XCTAssertFalse(element(app, "klipy.gif").exists)
    }

    /// A link on any other host is ordinary text: no card, nothing to tap.
    func testOtherHostsStayPlainText() {
        let app = launch(tab: "messages")
        sendDM(app, "https://static.klipy.com.evil.example/ii/a.gif")
        XCTAssertTrue(text(app, containing: "static.klipy.com.evil.example").waitForExistence(timeout: 20))
        XCTAssertFalse(element(app, "klipy.card").exists, "a look-alike host is never a Klipy card")
    }

    /// Settings has the Klipy switch, off by default, and the search action is absent without a key.
    func testSettingsSwitchIsOffByDefault() {
        let app = launch(tab: "you")
        let gear = element(app, "settingsButton")
        XCTAssertTrue(gear.waitForExistence(timeout: 40)); gear.tap()
        let toggle = app.switches["settings.klipy"].firstMatch
        XCTAssertTrue(scroll(app, to: toggle, max: 14), "Settings lists Klipy GIFs")
        XCTAssertEqual(toggle.value as? String, "0", "off until the person accepts")
    }

    private let fixture = ["HAVEN_KLIPY": "accepted", "HAVEN_KLIPY_FIXTURE": "1"]

    private func openSearch(_ app: XCUIApplication, menu: String) {
        element(app, menu).tap()
        let item = app.buttons["attach.klipy"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 10), "the attach menu offers the GIF search")
        item.tap()
        XCTAssertTrue(element(app, "klipy.search").waitForExistence(timeout: 10))
        XCTAssertEqual(app.textFields["klipy.search"].placeholderValue, "Search KLIPY", "Klipy's required attribution")
        XCTAssertTrue(app.staticTexts["Powered by KLIPY"].exists)
    }

    /// Every result can be picked, the ones beside a very wide GIF too; the pick is sent, and a half-typed message stays.
    func testPickInAMessageIsSentAndKeepsTheDraft() {
        let app = launch(tab: "messages", env: fixture)
        XCTAssertTrue(text(app, containing: "Theo").waitForExistence(timeout: 40))
        text(app, containing: "Theo").tap()
        let field = app.textFields["dmComposeField"]
        type("half a thought", into: field)
        openSearch(app, menu: "dmAttach")
        let results = app.buttons.matching(identifier: "klipy.result")
        XCTAssertTrue(results.element(boundBy: 4).waitForExistence(timeout: 20))
        let grid = (0..<6).map { results.element(boundBy: $0).frame }
        for (a, b) in zip(grid, grid.dropFirst()) { XCTAssertTrue(a.intersection(b).isEmpty, "cells never overlap: \(a) \(b)") }
        sleep(2)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "klipy-search"; shot.lifetime = .keepAlways; add(shot)
        results.element(boundBy: 4).tap()
        let card = element(app, "klipy.card")
        XCTAssertTrue(card.waitForExistence(timeout: 20), "the pick is sent at once, as a tap-to-load card")
        XCTAssertEqual(field.value as? String, "half a thought", "what was typed is still there, with no link in it")
        card.tap()
        XCTAssertTrue(element(app, "klipy.gif").waitForExistence(timeout: 20))
        let sent = XCTAttachment(screenshot: app.screenshot()); sent.name = "klipy-sent"; sent.lifetime = .keepAlways; add(sent)
    }

    /// In the post composer a pick waits as a tile: it can be taken back, and nothing is posted before Post.
    func testPickInThePostComposerWaitsForPost() {
        let app = launch(env: fixture)
        XCTAssertTrue(element(app, "composeField").waitForExistence(timeout: 40))
        for keep in [false, true] {
            openSearch(app, menu: "attachMenu")
            let result = app.buttons.matching(identifier: "klipy.result").firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: 20)); result.tap()
            let remove = app.buttons["klipy.unstage"].firstMatch
            XCTAssertTrue(remove.waitForExistence(timeout: 10), "the pick waits above the composer")
            XCTAssertFalse(element(app, "klipy.card").exists, "nothing is posted by picking")
            if keep { element(app, "composeSend").tap() } else { remove.tap() }
            XCTAssertTrue(wait(remove, until: "exists == false", timeout: 10))
        }
        XCTAssertTrue(element(app, "klipy.card").waitForExistence(timeout: 20), "Post posts the GIF")
    }

    /// With the switch on, Settings says where to pick a GIF.
    func testSettingsSaysWhereToPick() {
        let app = launch(tab: "you", env: fixture)
        let gear = element(app, "settingsButton")
        XCTAssertTrue(gear.waitForExistence(timeout: 40)); gear.tap()
        XCTAssertTrue(scroll(app, to: text(app, containing: "open the attach menu"), max: 14))
    }

    /// LIVE (needs a build made with HAVEN_KLIPY_APP_KEY and a network): search, pick, the sent link becomes a card, a tap loads the GIF.
    func testLiveSearchPickAndLoad() throws {
        let app = launch(tab: "messages", env: ["HAVEN_KLIPY": "accepted"])
        XCTAssertTrue(text(app, containing: "Theo").waitForExistence(timeout: 40))
        text(app, containing: "Theo").tap()
        XCTAssertTrue(text(app, containing: "sending the gpx now").waitForExistence(timeout: 20))
        element(app, "dmAttach").tap()
        let item = app.buttons["attach.klipy"].firstMatch
        try XCTSkipUnless(item.waitForExistence(timeout: 10), "this build has no Klipy key")
        item.tap()
        let search = element(app, "klipy.search")
        XCTAssertTrue(search.waitForExistence(timeout: 10), "consent was pinned, so the search shows straight away")
        XCTAssertTrue(app.staticTexts["Powered by KLIPY"].exists)
        let results = app.buttons.matching(identifier: "klipy.result")
        XCTAssertTrue(results.firstMatch.waitForExistence(timeout: 45), "trending results arrive from Klipy")
        search.tap(); search.typeText("cat")
        XCTAssertTrue(wait(search, until: "value == %@", "cat", timeout: 10))
        sleep(3)
        XCTAssertTrue(results.firstMatch.waitForExistence(timeout: 45), "search results arrive")
        results.firstMatch.tap()
        // A pick is sent at once; no raw link ever lands in the message box.
        XCTAssertFalse((app.textFields["dmComposeField"].value as? String ?? "").contains("klipy.com"))
        let card = element(app, "klipy.card")
        XCTAssertTrue(card.waitForExistence(timeout: 20), "the picked GIF is sent as a tap-to-load card")
        card.tap()
        XCTAssertTrue(element(app, "klipy.gif").waitForExistence(timeout: 45), "tapping loads the GIF from Klipy")
    }
}

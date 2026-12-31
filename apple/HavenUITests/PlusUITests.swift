import XCTest

/// Haven Plus (the optional paid tier): what a free user, a Plus user and a pre-Plus install see.
///
/// StoreKit has no sandbox account in the simulator, so the tier is pinned by `HAVEN_PLUS=free|plus|legacy`
/// (a DEBUG-only switch in `PlusStore`; unset under `-UITestMode` means `plus`, so every older screen test
/// keeps seeing every emoji group and palette open). Receiving is never gated, so nothing here asserts a
/// receive path; the 180 s / 900 s media limits are exercised by `PlusTierTests` (the clips themselves are not
/// reproducible in a simulator).
///
/// QA only runs these in the Hank/Tart guest (see soren.config.mjs `ui-ipad` / `ios`); never on the owner's Mac.
final class PlusUITests: HavenUITestCase {

    private func openSettings(_ app: XCUIApplication) {
        let gear = element(app, "settingsButton")
        XCTAssertTrue(gear.waitForExistence(timeout: 40), "Settings should be reachable from You")
        gear.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
    }

    /// Failure diagnosis: a screenshot and the accessibility tree, kept in the result bundle.
    private func snap(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + "-tree"; tree.lifetime = .keepAlways; add(tree)
    }

    /// Scrolls the reaction picker's list. On iPad the picker is a half-height sheet, and the shared `scroll(to:)` starts its
    /// drag at 60% of the window, which is the sheet's header: that drags the sheet, not the list. Drag from the lower part
    /// of the window, well inside the list.
    private func scrollPicker(_ app: XCUIApplication, to target: XCUIElement, max: Int = 24) -> Bool {
        let window = app.windows.firstMatch
        let height = window.frame.height
        var n = 0
        while n < max {
            if target.exists, target.isHittable, target.frame.maxY < height * 0.95 { return true }
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0.2)
            n += 1
        }
        return target.exists && target.isHittable
    }

    private func openPicker(_ app: XCUIApplication) {
        waitForFeed(app)
        let add = element(app, "reactionAdd")
        XCTAssertTrue(scroll(app, to: add), "a post should offer Add reaction")
        add.tap()
        XCTAssertTrue(app.navigationBars["React"].waitForExistence(timeout: 10), "the reaction picker should open")
    }

    /// Every paywall surface carries the optional-support note, a Restore button and a way out.
    private func assertPaywall(_ app: XCUIApplication, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element(app, "SuiteShowcaseHeadline").waitForExistence(timeout: 10), "\(why): the paywall should open", file: file, line: line)
        XCTAssertTrue(element(app, "SuiteSupportNote").exists, "\(why): the optional-support note must be on the paywall", file: file, line: line)
        XCTAssertTrue(element(app, "SuiteShowcaseRestore").exists, "\(why): Restore Purchases must be offered", file: file, line: line)
        XCTAssertTrue(element(app, "SuiteShowcaseTerms").exists, "\(why): the Terms of Use link must be offered", file: file, line: line)
        XCTAssertTrue(element(app, "SuiteShowcasePrivacy").exists, "\(why): the Privacy Policy link must be offered", file: file, line: line)
        let note = element(app, "SuiteSupportNote").label
        XCTAssertTrue(note.contains("optional"), "\(why): the note says Haven Plus is optional, got \(note)", file: file, line: line)
    }

    private func dismissPaywall(_ app: XCUIApplication) {
        let close = element(app, "SuiteShowcaseClose")
        XCTAssertTrue(close.waitForExistence(timeout: 10), "the paywall offers Close")
        close.tap()
        XCTAssertTrue(element(app, "SuiteShowcaseHeadline").waitForNonExistence(timeout: 10), "Close closes the paywall")
    }

    // MARK: free tier

    /// A group outside Smileys and People is shown dimmed with a lock; tapping it opens the paywall, and the
    /// picker (and the free groups) keep working afterwards.
    func testFreeUserSeesLockedEmojiGroupAndPaywall() {
        let app = launch(env: ["HAVEN_PLUS": "free"])
        openPicker(app)
        XCTAssertTrue(element(app, "reaction.😀").waitForExistence(timeout: 10), "the free Smileys group is open")
        let locked = element(app, "reaction.locked.Food & Drink")
        snap(app, "01-picker-open")
        let found = scrollPicker(app, to: locked)
        snap(app, "02-after-scroll")
        XCTAssertTrue(found, "a paid group should show as locked, not vanish")
        locked.tap()
        assertPaywall(app, "locked emoji group")
        // The store may answer late or never. The paywall gives it 12 seconds, then says "Prices haven't loaded from the App
        // Store"; a store that answers with nothing gets "Prices are not available right now".
        let offer = element(app, "SuiteOffer.haven.plus.lifetime")
        let unavailable = app.staticTexts.matching(identifier: "SuiteShowcaseMessage")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Prices ")).firstMatch
        let answered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in offer.exists || unavailable.exists }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [answered], timeout: 45), .completed,
                       "the paywall shows the products, or says prices are unavailable")
        dismissPaywall(app)
        XCTAssertTrue(app.navigationBars["React"].exists, "closing the paywall returns to the picker")
    }

    /// Sending custom emoji is Plus. A fresh free install taps the add button and gets the paywall, not the editor.
    func testFreeUserCustomEmojiAddOpensPaywall() {
        let app = launch(env: ["HAVEN_PLUS": "free"])
        openPicker(app)
        app.segmentedControls["reaction.tabs"].buttons["Custom"].tap()
        let add = element(app, "reaction.addEmoji")
        XCTAssertTrue(add.waitForExistence(timeout: 10), "the Custom tab offers the add button")
        add.tap()
        assertPaywall(app, "custom emoji")
        dismissPaywall(app)
    }

    /// Search never lists a paid glyph for a free user; it says how many more Plus has, and that button opens the paywall.
    func testFreeUserSearchOffersLockedCount() {
        let app = launch(env: ["HAVEN_PLUS": "free"])
        openPicker(app)
        let search = element(app, "reaction.search")
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        app.typeText("pizza")
        let more = element(app, "reaction.searchLocked")
        XCTAssertTrue(more.waitForExistence(timeout: 10), "a search that only paid glyphs match offers 'more in Haven Plus'")
        XCTAssertFalse(element(app, "reaction.🍕").exists, "a paid glyph is not selectable by a free user")
        more.tap()
        assertPaywall(app, "emoji search")
        dismissPaywall(app)
    }

    /// Sunset and Neutral stay free; the six paid palettes open the paywall instead of selecting.
    func testFreeUserPaletteLockAndFreePalettes() {
        let app = launch(tab: "you", env: ["HAVEN_PLUS": "free"])
        openSettings(app)
        let ocean = element(app, "settings.palette.ocean")
        XCTAssertTrue(scroll(app, to: ocean, up: false, max: 6) || ocean.waitForExistence(timeout: 5), "Appearance lists Ocean")
        ocean.tap()
        assertPaywall(app, "locked palette")
        XCTAssertFalse(ocean.isSelected, "a paid palette is not applied by a free user")
        dismissPaywall(app)
        let neutral = element(app, "settings.palette.neutral")
        neutral.tap()
        XCTAssertTrue(wait(neutral, until: "isSelected == true"), "a free palette still selects")
        element(app, "settings.palette.sunset").tap()   // leave the simulator on the default
    }

    /// The Settings row opens the same sheet, and Restore with nothing to restore says so (never a dead end).
    func testSettingsRowAndRestoreWithNothingToRestore() {
        let app = launch(tab: "you", env: ["HAVEN_PLUS": "free"])
        openSettings(app)
        let row = element(app, "settings.plus")
        XCTAssertTrue(scroll(app, to: row, up: false, max: 8) || row.waitForExistence(timeout: 5), "Appearance has a Haven Plus row")
        row.tap()
        assertPaywall(app, "settings row")
        element(app, "SuiteShowcaseRestore").tap()
        XCTAssertTrue(text(app, containing: "Nothing to restore").waitForExistence(timeout: 10),
                      "Restore with no purchase says there is nothing to restore")
        XCTAssertFalse(text(app, containing: "Haven Plus is unlocked").exists)
        dismissPaywall(app)
    }

    /// Opens the paywall from Settings with pinned prices: the simulator has no StoreKit products (DEBUG only, see HavenShowcaseStore).
    /// The bundle prices are stand-ins; a screenshot run passes the real ones as `TEST_RUNNER_HAVEN_SUITE_SHOT_PRICES`.
    private func openPricedPaywall(_ why: String) -> XCUIApplication {
        let suite = ProcessInfo.processInfo.environment["HAVEN_SUITE_SHOT_PRICES"]
            ?? "suite.monthly=$1.00;suite.yearly=$2.00;ultimate.monthly=$3.00;ultimate.yearly=$4.00;ultimate.lifetime=$5.00"
        let app = launch(tab: "you", env: ["HAVEN_PLUS": "free", "HAVEN_PLUS_SHOT_PRICES": "1", "HAVEN_SUITE_SHOT_PRICES": suite])
        openSettings(app)
        let row = element(app, "settings.plus")
        XCTAssertTrue(scroll(app, to: row, up: false, max: 8) || row.waitForExistence(timeout: 5))
        row.tap()
        assertPaywall(app, why)
        XCTAssertTrue(element(app, "SuiteOffer.haven.plus.lifetime").waitForExistence(timeout: 10))
        return app
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        sleep(1)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name; shot.lifetime = .keepAlways
        add(shot)
    }

    /// Picks the offer with this id in the buy panel, checks it is the selected one and that the button is ready, then keeps a picture.
    private func captureOffer(_ app: XCUIApplication, _ id: String, _ name: String) {
        let tile = element(app, "SuiteOffer.\(id)")
        XCTAssertTrue(tile.waitForExistence(timeout: 10), "\(id) is on the paywall")
        tile.tap()
        XCTAssertTrue(wait(tile, until: "isSelected == true"), "\(id) is selected")
        XCTAssertTrue(element(app, "SuiteShowcaseBuy").isEnabled, "\(id) can be bought")
        XCTAssertTrue(element(app, "SuiteRenewalLine").exists, "\(id) says how it is billed")
        attach(app, name)
    }

    /// App Review screenshots, one for each purchase. Attaches PNGs named `review-…`.
    func testCaptureReviewScreenshots() {
        let app = openPricedPaywall("review screenshot")
        captureOffer(app, "haven.plus.yearly", "review-plus-yearly")
        captureOffer(app, "haven.plus.lifetime", "review-plus-lifetime")
        for (tier, periods) in [("suite", ["monthly", "yearly"]), ("ultimate", ["monthly", "yearly", "lifetime"])] {
            let card = element(app, "SuiteBundle.\(tier)")
            XCTAssertTrue(scrollPaywall(app, to: card), "the \(tier) bundle is on the page")
            card.tap()
            for period in periods {
                captureOffer(app, "com.blaineam.kith.suite.\(tier).\(period)", "review-\(tier)-\(period)")
            }
            element(app, "SuiteShowcaseBack").tap()
        }
        dismissPaywall(app)
    }

    /// Scrolls the paywall's page until `target` is above the pinned buy panel.
    private func scrollPaywall(_ app: XCUIApplication, to target: XCUIElement, max: Int = 14) -> Bool {
        let window = app.windows.firstMatch
        for _ in 0..<max {
            if target.exists, target.isHittable, target.frame.midY < window.frame.height * 0.55 { return true }
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        return target.exists && target.isHittable
    }

    /// Design-review contact sheet: the paywall's page from top to bottom. Attaches `paywall-page-N`.
    func testCapturePaywallScenes() {
        let app = openPricedPaywall("paywall scenes")
        let window = app.windows.firstMatch
        for i in 0..<4 {
            attach(app, "paywall-page-\(i)")
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
    }

    // MARK: Plus and legacy tiers

    /// A Plus user has every palette and emoji group open, and the sheet says so.
    func testPlusUserHasEverythingUnlocked() {
        let app = launch(tab: "you", env: ["HAVEN_PLUS": "plus"])
        openSettings(app)
        let ocean = element(app, "settings.palette.ocean")
        XCTAssertTrue(scroll(app, to: ocean, up: false, max: 6) || ocean.waitForExistence(timeout: 5))
        ocean.tap()
        SpringboardHygiene.dismissIconChangedAlert()
        XCTAssertTrue(wait(ocean, until: "isSelected == true"), "a Plus user applies a paid palette directly")
        XCTAssertFalse(element(app, "SuiteShowcaseHeadline").exists, "no paywall for a Plus user")
        element(app, "settings.palette.sunset").tap()
        SpringboardHygiene.dismissIconChangedAlert()
        let row = element(app, "settings.plus")
        XCTAssertTrue(scroll(app, to: row, up: false, max: 8) || row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(text(app, containing: "Haven Plus is unlocked").waitForExistence(timeout: 10), "the sheet says Haven Plus is unlocked")
        XCTAssertTrue(element(app, "SuiteSupportNote").exists)
        XCTAssertFalse(element(app, "SuiteOffer.haven.plus.yearly").exists, "an entitled user is not offered Plus again")
        XCTAssertFalse(element(app, "SuiteOffer.haven.plus.lifetime").exists, "an entitled user is not offered Plus again")
        dismissPaywall(app)
    }

    func testPlusUserSeesNoLockedEmojiGroups() {
        let app = launch(env: ["HAVEN_PLUS": "plus"])
        openPicker(app)
        XCTAssertTrue(element(app, "reaction.😀").waitForExistence(timeout: 10))
        XCTAssertFalse(element(app, "reaction.locked.Food & Drink").exists, "no group is locked for a Plus user")
    }

    /// An install that predates Plus keeps everything (grandfathered) and the sheet explains why.
    func testPreExistingInstallKeepsEverything() {
        let app = launch(tab: "you", env: ["HAVEN_PLUS": "legacy"])
        openSettings(app)
        let ocean = element(app, "settings.palette.ocean")
        XCTAssertTrue(scroll(app, to: ocean, up: false, max: 6) || ocean.waitForExistence(timeout: 5))
        ocean.tap()
        SpringboardHygiene.dismissIconChangedAlert()
        XCTAssertTrue(wait(ocean, until: "isSelected == true"), "a grandfathered install applies a paid palette")
        element(app, "settings.palette.sunset").tap()
        SpringboardHygiene.dismissIconChangedAlert()
        let row = element(app, "settings.plus")
        XCTAssertTrue(scroll(app, to: row, up: false, max: 8) || row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(text(app, containing: "while it was paid").waitForExistence(timeout: 10), "the sheet explains the install predates Plus")
        XCTAssertFalse(element(app, "SuiteOffer.haven.plus.lifetime").exists, "an earlier buyer is not offered Plus")
        XCTAssertTrue(element(app, "SuiteSupportNote").exists)
        dismissPaywall(app)
    }
}

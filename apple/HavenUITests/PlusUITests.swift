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
        XCTAssertTrue(element(app, "PlusTitle").waitForExistence(timeout: 10), "\(why): the paywall should open", file: file, line: line)
        XCTAssertTrue(element(app, "PlusSupportNote").exists, "\(why): the optional-support note must be on the paywall", file: file, line: line)
        XCTAssertTrue(element(app, "PlusRestore").exists, "\(why): Restore Purchases must be offered", file: file, line: line)
        let note = element(app, "PlusSupportNote").label
        XCTAssertTrue(note.contains("optional"), "\(why): the note says Haven Plus is optional, got \(note)", file: file, line: line)
    }

    private func dismissPaywall(_ app: XCUIApplication) {
        // On iPad the picker's own sheet is still up under the paywall, so more than one "Done" exists; the paywall's is
        // the topmost, which is the last one in the tree.
        let dones = app.buttons.matching(NSPredicate(format: "label == %@", "Done"))
        XCTAssertTrue(dones.firstMatch.waitForExistence(timeout: 10), "the paywall offers Done")
        dones.element(boundBy: dones.count - 1).tap()
        XCTAssertTrue(element(app, "PlusTitle").waitForNonExistence(timeout: 10), "Done closes the paywall")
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
        XCTAssertTrue(element(app, "PlusBuy.haven.plus.lifetime").exists || text(app, containing: "Prices are not available").exists,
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
        element(app, "PlusRestore").tap()
        XCTAssertTrue(text(app, containing: "Nothing to restore").waitForExistence(timeout: 10),
                      "Restore with no purchase says there is nothing to restore")
        XCTAssertFalse(element(app, "PlusUnlocked").exists)
        dismissPaywall(app)
    }

    /// App Review screenshot of the purchase sheet (DEBUG price rows, see PlusSheet). Attaches a PNG named `review-plus-sheet`.
    func testCaptureReviewScreenshots() {
        let app = launch(tab: "you", env: ["HAVEN_PLUS": "free", "HAVEN_PLUS_SHOT_PRICES": "1"])
        openSettings(app)
        let row = element(app, "settings.plus")
        XCTAssertTrue(scroll(app, to: row, up: false, max: 8) || row.waitForExistence(timeout: 5))
        row.tap()
        assertPaywall(app, "review screenshot")
        XCTAssertTrue(element(app, "PlusBuy.haven.plus.lifetime").waitForExistence(timeout: 10))
        sleep(1)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "review-plus-sheet"; shot.lifetime = .keepAlways
        add(shot)
    }

    /// Design-review contact sheet: the paywall's hero in each of its three scenes (it cycles every ~4 s). Attaches `paywall-scene-N`.
    func testCapturePaywallScenes() {
        let app = launch(tab: "you", env: ["HAVEN_PLUS": "free", "HAVEN_PLUS_SHOT_PRICES": "1"])
        openSettings(app)
        let row = element(app, "settings.plus")
        XCTAssertTrue(scroll(app, to: row, up: false, max: 8) || row.waitForExistence(timeout: 5))
        row.tap()
        assertPaywall(app, "paywall scenes")
        XCTAssertTrue(element(app, "PlusBuy.haven.plus.lifetime").waitForExistence(timeout: 10))
        for i in 0..<3 {
            sleep(i == 0 ? 1 : 4)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "paywall-scene-\(i)"; shot.lifetime = .keepAlways
            add(shot)
        }
        element(app, "PlusBuy.haven.plus.lifetime").tap()
        sleep(1)
        let sel = XCTAttachment(screenshot: app.screenshot())
        sel.name = "paywall-lifetime-selected"; sel.lifetime = .keepAlways
        add(sel)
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
        XCTAssertFalse(element(app, "PlusTitle").exists, "no paywall for a Plus user")
        element(app, "settings.palette.sunset").tap()
        SpringboardHygiene.dismissIconChangedAlert()
        let row = element(app, "settings.plus")
        XCTAssertTrue(scroll(app, to: row, up: false, max: 8) || row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(element(app, "PlusUnlocked").waitForExistence(timeout: 10), "the sheet says Haven Plus is unlocked")
        XCTAssertTrue(element(app, "PlusSupportNote").exists)
        XCTAssertFalse(element(app, "PlusBuy.haven.plus.lifetime").exists, "an entitled user is not shown a buy button")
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
        XCTAssertTrue(element(app, "PlusLegacy").waitForExistence(timeout: 10), "the sheet explains the install predates Plus")
        XCTAssertTrue(element(app, "PlusSupportNote").exists)
        dismissPaywall(app)
    }
}

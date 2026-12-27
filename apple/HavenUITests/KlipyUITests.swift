import XCTest

/// Klipy GIFs: before consent a link is a card that loads nothing, and the first tap asks; declining loads nothing. Once
/// accepted, a GIF loads by itself when Play GIFs is automatic, and otherwise on a tap. (No Klipy key or network is needed: the card is decided by the link alone, and a link that is not on the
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

    /// Every result can be picked, the ones beside a very wide GIF too. The pick is attached to the message being written
    /// as the GIF itself, like one from My GIFs: no link, and what was typed stays.
    func testPickInAMessageIsAttachedAsTheGifItself() {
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
        shoot(app, "klipy-search")
        results.element(boundBy: 4).tap()
        let staged = app.buttons["composer.removeAttachment"].firstMatch
        XCTAssertTrue(staged.waitForExistence(timeout: 20), "the pick is attached")
        XCTAssertEqual(field.value as? String, "half a thought", "what was typed is still there, with no link in it")
        shoot(app, "klipy-attached")
        element(app, "dmSend").tap()
        XCTAssertTrue(wait(staged, until: "exists == false", timeout: 10))
        let gif = element(app, "gif.play").waitForExistence(timeout: 30)
        shoot(app, "klipy-sent")
        XCTAssertTrue(gif, "the message holds an animated GIF, at rest after playing")
        XCTAssertTrue(text(app, containing: "half a thought").exists)
        XCTAssertFalse(element(app, "klipy.card").exists || element(app, "klipy.gif").exists, "not a link to Klipy")
    }

    /// In the post composer a pick waits as a tile: it can be taken back, and nothing is posted before Post.
    func testPickInThePostComposerWaitsForPost() {
        let app = launch(env: fixture)
        XCTAssertTrue(element(app, "composeField").waitForExistence(timeout: 40))
        for keep in [false, true] {
            openSearch(app, menu: "attachMenu")
            let result = app.buttons.matching(identifier: "klipy.result").firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: 20)); result.tap()
            let remove = app.buttons["composer.removeAttachment"].firstMatch
            XCTAssertTrue(remove.waitForExistence(timeout: 20), "the pick waits above the composer")
            XCTAssertFalse(element(app, "gif.play").exists, "nothing is posted by picking")
            if keep { element(app, "composeSend").tap() } else { remove.tap() }
            XCTAssertTrue(wait(remove, until: "exists == false", timeout: 10))
        }
        let posted = element(app, "gif.play").waitForExistence(timeout: 30)
        shoot(app, "klipy-posted")
        XCTAssertTrue(posted, "Post posts the GIF")
        XCTAssertFalse(element(app, "klipy.card").exists || element(app, "klipy.gif").exists, "not a link to Klipy")
    }

    private func shoot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }

    /// Set to tap, received and sent GIFs of every shape are cards with their words inside them. Turning Play GIFs to
    /// Automatically loads the ones already in the conversation.
    func testCardsInAConversationFollowPlayGifs() {
        let app = launch(tab: "messages", env: fixture.merging(["HAVEN_KLIPY_SEED": "1", "HAVEN_MOTION": "tap"]) { $1 })
        XCTAssertTrue(text(app, containing: "Theo").waitForExistence(timeout: 40))
        text(app, containing: "Theo").tap()
        let cards = app.buttons.matching(identifier: "klipy.card")
        XCTAssertTrue(cards.element(boundBy: 2).waitForExistence(timeout: 20))
        sleep(1)
        XCTAssertEqual(cards.count, 3)
        XCTAssertFalse(element(app, "klipy.gif").exists, "nothing loads before a tap")
        for i in 0..<3 {
            let f = cards.element(boundBy: i).frame
            XCTAssertTrue((72...321).contains(f.height) && (149...321).contains(f.width), "\(f)")
        }
        shoot(app, "klipy-cards")
        app.buttons["BackButton"].firstMatch.exists ? app.buttons["BackButton"].firstMatch.tap() : app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons["You"].firstMatch.exists ? app.tabBars.buttons["You"].firstMatch.tap() : app.buttons["You"].firstMatch.tap()
        let gear = element(app, "settingsButton")
        XCTAssertTrue(gear.waitForExistence(timeout: 20)); gear.tap()
        let play = element(app, "settings.motion.playGifs")
        XCTAssertTrue(scroll(app, to: play, max: 14)); play.tap()
        let auto = app.buttons["Automatically"].firstMatch
        XCTAssertTrue(auto.waitForExistence(timeout: 10)); auto.tap()
        if button(app, labeled: "Done").exists { button(app, labeled: "Done").tap() }
        app.tabBars.buttons["Messages"].firstMatch.exists ? app.tabBars.buttons["Messages"].firstMatch.tap() : app.buttons["Messages"].firstMatch.tap()
        text(app, containing: "Theo").tap()
        XCTAssertTrue(element(app, "klipy.gif").waitForExistence(timeout: 20), "the GIFs already there load by themselves")
        sleep(2)
        XCTAssertEqual(cards.count, 0, "all of them")
        shoot(app, "klipy-loaded")
    }

    /// In the feed: one card per post and comment (it was once drawn twice), and a friend's too-new emoji is a stand-in.
    func testPostsAndCommentsDrawOneCard() {
        let app = launch(env: fixture.merging(["HAVEN_KLIPY_SEED": "1", "HAVEN_MOTION": "tap"]) { $1 })
        waitForFeed(app)
        let cards = app.buttons.matching(identifier: "klipy.card")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 20))
        sleep(2)
        shoot(app, "klipy-feed")
        let frames = cards.allElementsBoundByIndex.map(\.frame)
        for (i, a) in frames.enumerated() { for b in frames.dropFirst(i + 1) { XCTAssertTrue(a.intersection(b).isEmpty, "\(a) \(b)") } }
        XCTAssertLessThanOrEqual(frames.count, 3, "a post, a post and its comment")
        // A friend's emoji no device can draw (nothing is assigned to it): the chip is there, and the picture shows the
        // stand-in; `CustomEmojiTests` checks that what would be a box is never drawn.
        let chip = element(app, "reactionChip.\u{1FAFD}")
        let shown = scroll(app, to: chip)
        shoot(app, "klipy-undrawable")
        XCTAssertTrue(shown, "the friend's reaction is shown")
    }

    /// "Frequently used" shows a custom emoji as its picture, in a cell like the others; never its code.
    func testFrequentlyUsedShowsACustomEmojiAsItsPicture() {
        let app = launch(env: fixture.merging(["HAVEN_KLIPY_SEED": "1"]) { $1 })
        waitForFeed(app)
        let add = element(app, "reactionAdd")
        XCTAssertTrue(scroll(app, to: add)); add.tap()
        XCTAssertTrue(app.navigationBars["React"].waitForExistence(timeout: 10))
        let charm = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'reaction.:charm#'")).firstMatch
        XCTAssertTrue(charm.waitForExistence(timeout: 10), "the custom emoji is among the most used")
        let heart = app.buttons["reaction.❤️"].firstMatch
        sleep(1)
        shoot(app, "klipy-emoji-picker")
        XCTAssertEqual(charm.frame.midY, heart.frame.midY, accuracy: 3, "in line with the others"); XCTAssertLessThanOrEqual(charm.frame.height, 41)
        XCTAssertFalse(text(app, containing: "#").exists, "no code anywhere")
        XCTAssertFalse(app.buttons["reaction.:gone#00000000:"].exists)
    }

    /// My comment can be taken back whatever is in it. A GIF alone: a long press on the picture offers Unsend beside
    /// "Save to My GIFs" (it used to offer only that). Words: the ⋯ under them does.
    func testMyCommentCanBeUnsentAGifToo() {
        let app = launch(env: fixture)
        waitForFeed(app)
        let reply = element(app, "replyField")
        XCTAssertTrue(scroll(app, to: reply))
        openSearch(app, menu: "replyAttach")
        let result = app.buttons.matching(identifier: "klipy.result").firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 20)); result.tap()
        XCTAssertTrue(element(app, "reply.attachment").waitForExistence(timeout: 20), "the pick waits in the reply")
        element(app, "replySend").tap()
        let gif = element(app, "gif.play")
        XCTAssertTrue(gif.waitForExistence(timeout: 30), "the comment is a GIF, at rest after playing")
        XCTAssertTrue(app.buttons["comment.options"].firstMatch.exists, "my own comment has its ⋯")
        shoot(app, "klipy-comment-gif")
        // Beside the play button, on the picture itself.
        gif.coordinate(withNormalizedOffset: CGVector(dx: -1.5, dy: -1.5)).press(forDuration: 1.2)
        let unsend = app.buttons["Unsend"].firstMatch
        let offered = unsend.waitForExistence(timeout: 10)
        shoot(app, "klipy-comment-menu")
        XCTAssertTrue(offered, "a long press on the GIF offers Unsend")
        XCTAssertTrue(app.buttons["Save to My GIFs"].exists, "and still Save to My GIFs")
        unsend.tap()
        XCTAssertTrue(wait(gif, until: "exists == false", timeout: 20), "the GIF is gone")
        // An unsent comment leaves the feed whole. Looked at after the menu has closed, which hides the feed for a moment.
        sleep(2)
        XCTAssertFalse(gif.exists, "and stays gone")
        XCTAssertFalse(app.buttons["comment.options"].firstMatch.exists, "with its comment: nothing left to take back")
        shoot(app, "klipy-comment-unsent")

        type("words to take back", into: element(app, "replyField"))
        element(app, "replySend").tap()
        let words = text(app, containing: "words to take back")
        XCTAssertTrue(words.waitForExistence(timeout: 15))
        app.buttons["comment.options"].firstMatch.tap()
        XCTAssertTrue(unsend.waitForExistence(timeout: 10)); unsend.tap()
        XCTAssertTrue(words.waitForNonExistence(timeout: 20), "the ⋯ takes back a comment of words")
    }

    /// With an image on the clipboard, the Paste button sits under a post only while its reply is being written, and pastes.
    func testPasteButtonShowsOnlyWhileReplying() {
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { UIColor.red.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 40, height: 40)) }
        defer { UIPasteboard.general.items = [] }
        let app = launch()
        waitForFeed(app)
        let reply = element(app, "replyField")
        XCTAssertTrue(scroll(app, to: reply))
        let paste = app.descendants(matching: .any).matching(identifier: "composer.pasteImage")
        sleep(1)
        shoot(app, "klipy-paste-idle")
        // The post composer's own button stays as it was; under the posts there is none.
        XCTAssertLessThanOrEqual(paste.count, 1)
        let before = paste.count
        XCTAssertFalse((0..<before).contains { abs(paste.element(boundBy: $0).frame.midY - reply.frame.midY) < 70 }, "none beside a reply field")
        reply.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 5) { reply.tap() }   // the first tap can land while the feed settles
        let mine = { (0..<paste.count).map { paste.element(boundBy: $0) }.first { abs($0.frame.midY - reply.frame.midY) < 90 } }
        for _ in 0..<20 where mine() == nil { usleep(500_000) }
        shoot(app, "klipy-paste-replying")
        XCTAssertNotNil(mine(), "Paste sits by the reply while it is being written")
        mine()?.tap()
        XCTAssertTrue(element(app, "reply.attachment").waitForExistence(timeout: 15), "the image is attached to the reply")
    }

    /// With the switch on, Settings says where to pick a GIF.
    func testSettingsSaysWhereToPick() {
        let app = launch(tab: "you", env: fixture)
        let gear = element(app, "settingsButton")
        XCTAssertTrue(gear.waitForExistence(timeout: 40)); gear.tap()
        XCTAssertTrue(scroll(app, to: text(app, containing: "open the attach menu"), max: 14))
    }

    /// LIVE (needs a build made with HAVEN_KLIPY_APP_KEY and a network): search, pick, and the GIF is attached and sent.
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
        // The pick is attached; no raw link ever lands in the message box.
        XCTAssertTrue(app.buttons["composer.removeAttachment"].firstMatch.waitForExistence(timeout: 45))
        XCTAssertFalse((app.textFields["dmComposeField"].value as? String ?? "").contains("klipy.com"))
        element(app, "dmSend").tap()
        XCTAssertTrue(element(app, "gif.play").waitForExistence(timeout: 45), "the picked GIF is sent as a GIF")
    }
}

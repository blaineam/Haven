import XCTest

final class WatchPrivacyTests: XCTestCase {
    private let msg = MessagingMessage(id: "m1", isMe: false, unsent: false, createdAt: 2_000,
                                       body: "meet at the park", hasAttachment: false, author: "Tracy")
    private let thumb = WatchMedia(thumbnail: Data([1, 2, 3]), w: 10, h: 10, isVideo: false)

    func testLockedThreadRowCarriesNoText() {
        for detail in SharedNotificationPrivacy.Detail.allCases {
            let row = WatchPrivacy.threadRow(id: "c", title: "Family", isDM: false, latest: msg,
                                             locked: true, unread: true, detail: detail)
            XCTAssertEqual(row.subtitle, MessagingText.locked)
            XCTAssertFalse(row.subtitle.contains("park"))
            // The circle's name and last-activity time are hidden by the lock too.
            XCTAssertFalse(row.title.contains("Family"))
            XCTAssertEqual(row.timestamp, 0)
        }
        XCTAssertFalse(WatchPrivacy.threadAccessible(locked: true))
        XCTAssertTrue(WatchPrivacy.threadAccessible(locked: false))
    }

    func testThreadRowFollowsNotificationPrivacy() {
        func row(_ d: SharedNotificationPrivacy.Detail, unread: Bool = true) -> String {
            WatchPrivacy.threadRow(id: "dm:x", title: "Tracy", isDM: true, latest: msg,
                                   locked: false, unread: unread, detail: d).subtitle
        }
        XCTAssertEqual(row(.full), "meet at the park")
        XCTAssertEqual(row(.privateDetail), MessagingText.sentAMessage)
        XCTAssertEqual(row(.minimal), MessagingText.newActivity)
        XCTAssertEqual(row(.minimal, unread: false), "")
    }

    func testMessagesAreCutToThePrivacyLevel() {
        let full = WatchPrivacy.message(msg, reactions: "❤️2", media: [thumb], hasMedia: true, isStory: false, detail: .full)
        XCTAssertEqual(full.body, "meet at the park"); XCTAssertEqual(full.media.count, 1)
        XCTAssertEqual(full.reactions, "❤️2"); XCTAssertEqual(full.author, "Tracy")

        let priv = WatchPrivacy.message(msg, reactions: "❤️2", media: [thumb], hasMedia: true, isStory: false, detail: .privateDetail)
        XCTAssertEqual(priv.body, MessagingText.sentAMessage)
        XCTAssertTrue(priv.media.isEmpty); XCTAssertEqual(priv.reactions, ""); XCTAssertFalse(priv.hasMedia)
        XCTAssertEqual(priv.author, "Tracy")

        let min = WatchPrivacy.message(msg, reactions: "❤️2", media: [thumb], hasMedia: true, isStory: false, detail: .minimal)
        XCTAssertEqual(min.body, MessagingText.newActivity)
        XCTAssertTrue(min.media.isEmpty); XCTAssertEqual(min.reactions, ""); XCTAssertEqual(min.author, "")
    }

    func testLocalBanner() {
        let locked = LocalBannerPrivacy.banner(name: "Tracy", isDM: true, isStory: false, body: "secret",
                                               locked: true, detail: .full)
        XCTAssertEqual(locked.title, "Haven"); XCTAssertEqual(locked.body, MessagingText.newActivity)
        let minimal = LocalBannerPrivacy.banner(name: "Tracy", isDM: true, isStory: false, body: "secret",
                                                locked: false, detail: .minimal)
        XCTAssertEqual(minimal.title, "Haven"); XCTAssertFalse(minimal.body.contains("secret"))
        let priv = LocalBannerPrivacy.banner(name: "Tracy", isDM: true, isStory: false, body: "secret",
                                             locked: false, detail: .privateDetail)
        XCTAssertEqual(priv.title, "Tracy"); XCTAssertEqual(priv.body, MessagingText.sentAMessage)
        let full = LocalBannerPrivacy.banner(name: "Tracy", isDM: false, isStory: false, body: "hello",
                                             locked: false, detail: .full)
        XCTAssertEqual(full.title, "Tracy in your circle"); XCTAssertEqual(full.body, "hello")
    }
}

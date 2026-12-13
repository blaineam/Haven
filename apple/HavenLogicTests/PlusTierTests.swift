import XCTest
@testable import HavenLogicTests

/// Haven Plus gate rules. The JSON table at docs/paid-tier.json is the cross-platform source of truth:
/// every client has a test that fails when its constants drift from it.
final class PlusTierTests: XCTestCase {
    private func spec() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/paid-tier.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testTableMatchesSpec() throws {
        let s = try spec()
        let limits = try XCTUnwrap(s["limits"] as? [String: Double])
        XCTAssertEqual(PlusTier.freeMediaSeconds, limits["freeVideoSeconds"])
        XCTAssertEqual(PlusTier.freeMediaSeconds, limits["freeVoiceSeconds"])
        XCTAssertEqual(PlusTier.paidMediaSeconds, limits["paidVideoSeconds"])
        XCTAssertEqual(PlusTier.paidMediaSeconds, limits["paidVoiceSeconds"])
        XCTAssertEqual(PlusTier.freeEmojiGroups, Set(try XCTUnwrap(s["freeEmojiGroups"] as? [String])))
        XCTAssertEqual(PlusTier.freePalettes, Set(try XCTUnwrap(s["freePalettes"] as? [String])))
        let products = try XCTUnwrap(s["products"] as? [String: [String: String]])
        XCTAssertEqual(Set(products.values.compactMap { $0["id"] }), Set(PlusProduct.allCases.map(\.rawValue)))
    }

    func testPaidPalettesAreExactlyTheRest() throws {
        let s = try spec()
        let paid = Set(try XCTUnwrap(s["paidPalettes"] as? [String]))
        let all = Set(HavenPalette.all.map(\.id))
        XCTAssertEqual(all.subtracting(PlusTier.freePalettes), paid, "free + paid must cover every palette, no overlap")
        XCTAssertTrue(PlusTier.freePalettes.contains(HavenPalette.default.id), "the default theme is always free")
    }

    func testFreeUserGates() {
        XCTAssertEqual(PlusTier.mediaLimit(entitled: false), 180)
        XCTAssertEqual(PlusTier.mediaLimit(entitled: true), 900)
        XCTAssertFalse(PlusTier.emojiGroupLocked("Smileys & Emotion", entitled: false))
        XCTAssertTrue(PlusTier.emojiGroupLocked("Flags", entitled: false))
        XCTAssertFalse(PlusTier.emojiGroupLocked("Flags", entitled: true))
        XCTAssertFalse(PlusTier.paletteLocked("sunset", entitled: false))
        XCTAssertTrue(PlusTier.paletteLocked("ocean", entitled: false))
        XCTAssertFalse(PlusTier.paletteLocked("ocean", entitled: true))
    }

    /// Paid cap must equal today's cap, so nothing a paid user could send before is now refused.
    func testPaidLimitNeverExceedsTodaysHardCap() {
        XCTAssertEqual(PlusTier.paidMediaSeconds, 15 * 60)
    }

    func testGrandfatherByOriginalBuild() {
        XCTAssertTrue(PlusTier.grandfathered(originalAppVersion: "1", isMac: false), "a first-ever build is older than Plus")
        XCTAssertTrue(PlusTier.grandfathered(originalAppVersion: "641", isMac: false))
        XCTAssertFalse(PlusTier.grandfathered(originalAppVersion: String(PlusTier.firstPaidBuild), isMac: false))
        XCTAssertFalse(PlusTier.grandfathered(originalAppVersion: "9999", isMac: false))
        XCTAssertFalse(PlusTier.grandfathered(originalAppVersion: "garbage", isMac: false), "unparseable is not a free pass")
    }

    func testBoughtWhilePaidByOriginalPurchaseDate() {
        let day: TimeInterval = 86_400
        XCTAssertEqual(PlusTier.freeSwitchDate, ISO8601DateFormatter().date(from: "2026-08-23T00:00:00Z"))
        XCTAssertTrue(PlusTier.boughtWhilePaid(originalPurchaseDate: PlusTier.freeSwitchDate.addingTimeInterval(-1)))
        XCTAssertTrue(PlusTier.boughtWhilePaid(originalPurchaseDate: PlusTier.freeSwitchDate.addingTimeInterval(-40 * day)))
        XCTAssertFalse(PlusTier.boughtWhilePaid(originalPurchaseDate: PlusTier.freeSwitchDate), "the switch instant is free")
        XCTAssertFalse(PlusTier.boughtWhilePaid(originalPurchaseDate: PlusTier.freeSwitchDate.addingTimeInterval(day)))
        // A buyer who reinstalled long after the switch still has the old ORIGINAL date, whatever build they run now.
        let bought = PlusTier.freeSwitchDate.addingTimeInterval(-10 * day), fresh = PlusTier.freeSwitchDate.addingTimeInterval(120 * day)
        XCTAssertTrue(PlusTier.grandfathered(originalPurchaseDate: bought, originalAppVersion: "9999", isMac: false))
        XCTAssertTrue(PlusTier.grandfathered(originalPurchaseDate: bought, originalAppVersion: "2.9.0", isMac: true))
        // A free-era installer is still covered by the version rule; a post-Plus install is not.
        XCTAssertTrue(PlusTier.grandfathered(originalPurchaseDate: fresh, originalAppVersion: "641", isMac: false))
        XCTAssertFalse(PlusTier.grandfathered(originalPurchaseDate: fresh, originalAppVersion: "9999", isMac: false))
    }

    func testGrandfatherByMacVersion() {
        XCTAssertTrue(PlusTier.grandfathered(originalAppVersion: "2.3.2", isMac: true))
        XCTAssertTrue(PlusTier.grandfathered(originalAppVersion: "1.9.12", isMac: true))
        XCTAssertFalse(PlusTier.grandfathered(originalAppVersion: "2.4.0", isMac: true))
        XCTAssertFalse(PlusTier.grandfathered(originalAppVersion: "2.10.0", isMac: true), "numeric, not lexical, compare")
    }
}

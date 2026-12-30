import XCTest
@testable import HavenLogicTests

/// Haven Plus gate rules. The JSON table at docs/paid-tier.json is the cross-platform source of truth:
/// every client has a test that fails when its constants drift from it.
final class PlusTierTests: XCTestCase {
    private func spec() throws -> [String: Any] {
        // From the test bundle (the QA VM has no checkout), else from the repo next to this file.
        let url = Bundle(for: Self.self).url(forResource: "paid-tier", withExtension: "json")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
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
        XCTAssertEqual(PlusTier.freeMediaPerPost, Int(try XCTUnwrap(limits["freeMediaPerPost"])))
        XCTAssertEqual(PlusTier.paidMediaPerPost, Int(try XCTUnwrap(limits["paidMediaPerPost"])))
        XCTAssertEqual(PlusTier.freeCallParticipants, Int(try XCTUnwrap(limits["freeCallParticipants"])))
        XCTAssertEqual(Double(PlusTier.highQualityImageMaxDimension), limits["highQualityImageMaxDimension"])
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

    func testBoughtWhilePaidByOriginalPurchaseDate() {
        let day: TimeInterval = 86_400
        XCTAssertEqual(PlusTier.freeSwitchDate, ISO8601DateFormatter().date(from: "2026-08-23T00:00:00Z"))
        XCTAssertTrue(PlusTier.boughtWhilePaid(originalPurchaseDate: PlusTier.freeSwitchDate.addingTimeInterval(-1)))
        XCTAssertTrue(PlusTier.boughtWhilePaid(originalPurchaseDate: PlusTier.freeSwitchDate.addingTimeInterval(-40 * day)))
        XCTAssertFalse(PlusTier.boughtWhilePaid(originalPurchaseDate: PlusTier.freeSwitchDate), "the switch instant is free")
        XCTAssertFalse(PlusTier.boughtWhilePaid(originalPurchaseDate: PlusTier.freeSwitchDate.addingTimeInterval(day)))
        // A buyer who reinstalled long after the switch still has the old ORIGINAL date, whatever build they run now.
        let bought = PlusTier.freeSwitchDate.addingTimeInterval(-10 * day), fresh = PlusTier.freeSwitchDate.addingTimeInterval(120 * day)
        XCTAssertTrue(PlusTier.grandfathered(originalPurchaseDate: bought))
        // Owner decision 2026-12-13: no "installed before Plus" rule. A free-era installer is NOT grandfathered.
        XCTAssertFalse(PlusTier.grandfathered(originalPurchaseDate: fresh))
        XCTAssertFalse(PlusTier.grandfathered(originalPurchaseDate: PlusTier.freeSwitchDate))
    }

    // MARK: owner decisions 2026-12-13

    func testMediaPerPostLimits() {
        XCTAssertEqual(PlusTier.mediaPerPostLimit(entitled: false), 10)
        XCTAssertEqual(PlusTier.mediaPerPostLimit(entitled: true), 30)
        XCTAssertEqual(PlusTier.mediaSlotsLeft(current: 4, pending: 2, entitled: false), 4)
        XCTAssertEqual(PlusTier.mediaSlotsLeft(current: 10, pending: 0, entitled: false), 0)
        XCTAssertEqual(PlusTier.mediaSlotsLeft(current: 29, pending: 0, entitled: true), 1)
    }

    /// A free draft already over the cap (made before the rule, or while Plus was on) gets no more slots but still sends.
    func testFreeOverCapDraftStillSends() {
        XCTAssertEqual(PlusTier.mediaSlotsLeft(current: 14, pending: 0, entitled: false), 0)
        XCTAssertFalse(PlusTier.mediaCountBlocksSend(count: 14, entitled: false))
        XCTAssertFalse(PlusTier.mediaCountBlocksSend(count: 30, entitled: false))
    }

    func testCustomEmojiAndGifGrandfatherByLocalUse() {
        XCTAssertFalse(PlusTier.customEmojiSendAllowed(entitled: false, usedBefore: false))
        XCTAssertTrue(PlusTier.customEmojiSendAllowed(entitled: false, usedBefore: true))
        XCTAssertTrue(PlusTier.customEmojiSendAllowed(entitled: true, usedBefore: false))
        XCTAssertFalse(PlusTier.gifSendAllowed(entitled: false, usedBefore: false))
        XCTAssertTrue(PlusTier.gifSendAllowed(entitled: false, usedBefore: true))
        XCTAssertTrue(PlusTier.gifSendAllowed(entitled: true, usedBefore: false))
        let fresh = PlusTier.usedBeforeDecision(hasOwnCustomEmoji: false, hasGifLibrary: false, klipyAccepted: false)
        XCTAssertFalse(fresh.customEmoji); XCTAssertFalse(fresh.gif)
        let emojiUser = PlusTier.usedBeforeDecision(hasOwnCustomEmoji: true, hasGifLibrary: false, klipyAccepted: false)
        XCTAssertTrue(emojiUser.customEmoji); XCTAssertFalse(emojiUser.gif)
        let gifUser = PlusTier.usedBeforeDecision(hasOwnCustomEmoji: false, hasGifLibrary: false, klipyAccepted: true)
        XCTAssertFalse(gifUser.customEmoji); XCTAssertTrue(gifUser.gif)
    }

    func testQualityAndOriginalArePlusOnly() {
        XCTAssertFalse(PlusTier.highQualityAllowed(entitled: false))
        XCTAssertTrue(PlusTier.highQualityAllowed(entitled: true))
        XCTAssertFalse(PlusTier.sendOriginalAllowed(entitled: false))
        XCTAssertTrue(PlusTier.sendOriginalAllowed(entitled: true))
        XCTAssertGreaterThan(PlusTier.highQualityImageMaxDimension, MediaOptimizationTarget.imageMaxDimension)
        XCTAssertGreaterThan(PlusTier.highQualityImageQuality, MediaOptimizationTarget.imageQuality)
    }

    /// Local-only: the cap depends on the participant count and MY tier; nothing about anyone's tier is an input.
    func testCallCapIsLocalOnly() {
        XCTAssertTrue(PlusTier.callSizeAllowed(participants: 3, entitled: false))
        XCTAssertFalse(PlusTier.callSizeAllowed(participants: 4, entitled: false))
        XCTAssertTrue(PlusTier.callSizeAllowed(participants: 12, entitled: true))
    }
}

import Foundation

/// Haven Plus: the optional paid tier. PURE RULES ONLY — no StoreKit, no UI — so they are unit-tested on
/// their own and mirrored by `docs/paid-tier.json` (a test compares the two).
///
/// Hard rules (docs/PAID-TIER.md): these helpers are called from composer / picker / theme-chooser UI
/// ONLY. Nothing that receives, decodes, displays, relays or signs may import this file's gates. The CI
/// guard `Scripts/check-paid-tier.mjs` fails if an entitlement symbol appears in wire code.
enum PlusProduct: String, CaseIterable {
    case yearly = "haven.plus.yearly"
    case lifetime = "haven.plus.lifetime"
}

/// Why the paywall is up (drives the one-line headline, nothing else).
enum PlusReason: String, Identifiable {
    case general, emoji, mediaLength, theme, customEmoji, gif, mediaCount, quality, callSize
    var id: String { rawValue }
}

enum PlusTier {
    /// Unicode emoji groups every user can pick from. Custom emoji and relay packs are never gated.
    static let freeEmojiGroups: Set<String> = ["Smileys & Emotion", "People & Body"]
    static let freePalettes: Set<String> = ["sunset", "neutral"]
    static let freeMediaSeconds: Double = 180
    static let paidMediaSeconds: Double = 900

    /// Longest video / voice note the composer accepts.
    static func mediaLimit(entitled: Bool) -> Double { entitled ? paidMediaSeconds : freeMediaSeconds }
    static func emojiGroupLocked(_ name: String, entitled: Bool) -> Bool { !entitled && !freeEmojiGroups.contains(name) }
    static func paletteLocked(_ id: String, entitled: Bool) -> Bool { !entitled && !freePalettes.contains(id) }

    /// Haven stopped being a paid download on 2026-08-22 (App Store, per CHANGELOG/D20) and 2026-08-23 (Play, Microsoft
    /// Store). Anyone whose ORIGINAL purchase predates this bought it while it cost $9.99 and gets Plus for life. The cutoff is
    /// the later date, so it can only include more people. docs/PAID-TIER-GRANDFATHER.md.
    static let freeSwitchDate = Date(timeIntervalSince1970: 1_787_443_200)   // 2026-08-23T00:00:00Z

    /// `AppTransaction.originalPurchaseDate` before the free switch: a paying customer. Survives reinstall and a later
    /// free re-download, because the original purchase date never changes.
    static func boughtWhilePaid(originalPurchaseDate: Date) -> Bool { originalPurchaseDate < freeSwitchDate }

    /// Grandfathered ONLY if the Apple Account's original purchase predates the free switch. There is deliberately no
    /// "installed before Plus" rule (owner decision 2026-12-13): a free-era installer gets the free tier like anyone else.
    static func grandfathered(originalPurchaseDate: Date) -> Bool { boughtWhilePaid(originalPurchaseDate: originalPurchaseDate) }

    // MARK: per-post media count, quality, custom emoji, GIFs, call size (owner decisions 2026-12-13)

    static let freeMediaPerPost = 10
    static let paidMediaPerPost = 30
    /// Participants a free user may have in a call ON THEIR OWN DEVICE, counting themself. Nothing about Plus is sent to peers.
    static let freeCallParticipants = 3

    static func mediaPerPostLimit(entitled: Bool) -> Int { entitled ? paidMediaPerPost : freeMediaPerPost }

    /// How many more photos/videos may be ADDED to a post. Applies only to adding: a draft already over the limit
    /// (made before this rule, or while Plus was on) gets 0 more slots but is never blocked from sending.
    static func mediaSlotsLeft(current: Int, pending: Int, entitled: Bool) -> Int {
        max(0, mediaPerPostLimit(entitled: entitled) - current - pending)
    }
    /// Sending is never refused for being over the media count.
    static func mediaCountBlocksSend(count: Int, entitled: Bool) -> Bool { false }

    /// Custom emoji and GIF sending: Plus, or an install that had already used it when this rule shipped.
    static func customEmojiSendAllowed(entitled: Bool, usedBefore: Bool) -> Bool { entitled || usedBefore }
    static func gifSendAllowed(entitled: Bool, usedBefore: Bool) -> Bool { entitled || usedBefore }

    /// What a first launch of this rule records, from LOCAL data only (never server data).
    static func usedBeforeDecision(hasOwnCustomEmoji: Bool, hasGifLibrary: Bool, klipyAccepted: Bool) -> (customEmoji: Bool, gif: Bool) {
        (hasOwnCustomEmoji, hasGifLibrary || klipyAccepted)
    }

    /// The per-post higher-quality compression mode and "Also send original" are Plus only. Free keeps working media
    /// sending at the standard optimized quality; anything already sent is untouched.
    static func highQualityAllowed(entitled: Bool) -> Bool { entitled }
    static func sendOriginalAllowed(entitled: Bool) -> Bool { entitled }

    static func callSizeAllowed(participants: Int, entitled: Bool) -> Bool { entitled || participants <= freeCallParticipants }

    /// Higher-quality still targets (standard is 1600 px at 0.62; see MediaOptimizationTarget).
    static let highQualityImageMaxDimension: CGFloat = 3072
    static let highQualityImageQuality: CGFloat = 0.85

    /// Numeric dotted-version compare (`2.3.2` < `2.4.0`); missing parts count as 0, junk as 0.
    static func compareVersions(_ a: String, _ b: String) -> Int {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }
        return 0
    }
}

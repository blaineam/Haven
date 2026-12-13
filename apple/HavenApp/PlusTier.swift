import Foundation

/// Haven Plus: the optional paid tier. PURE RULES ONLY — no StoreKit, no UI — so they are unit-tested on
/// their own and mirrored by `docs/paid-tier.json` (a test compares the two).
///
/// Hard rules (docs/PAID-TIER.md): these helpers are called from composer / picker / theme-chooser UI
/// ONLY. Nothing that receives, decodes, displays, relays or signs may import this file's gates. The CI
/// guard `Scripts/check-paid-tier.mjs` fails if an entitlement symbol appears in wire code.
enum PlusProduct: String, CaseIterable {
    case monthly = "haven.plus.monthly"
    case yearly = "haven.plus.yearly"
    case lifetime = "haven.plus.lifetime"
}

/// Why the paywall is up (drives the one-line headline, nothing else).
enum PlusReason: String, Identifiable {
    case general, emoji, mediaLength, theme
    var id: String { rawValue }
}

enum PlusTier {
    /// Unicode emoji groups every user can pick from. Custom emoji and relay packs are never gated.
    static let freeEmojiGroups: Set<String> = ["Smileys & Emotion", "People & Body"]
    static let freePalettes: Set<String> = ["sunset", "neutral"]
    static let freeMediaSeconds: Double = 180
    static let paidMediaSeconds: Double = 900

    /// The first App Store build that ships Plus. An install whose ORIGINAL build is below this existed
    /// before Plus and keeps everything it has today. MUST equal the build number of the first Plus
    /// release (release checklist in docs/PAID-TIER.md) — too high grandfathers new users, too low
    /// pays out nothing but never takes anything away.
    static let firstPaidBuild = 650
    static let firstPaidMacVersion = "2.4.0"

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

    /// Grandfathered if they bought while paid, or (the first free-era installers) installed before the first Plus build.
    static func grandfathered(originalPurchaseDate: Date, originalAppVersion: String, isMac: Bool) -> Bool {
        boughtWhilePaid(originalPurchaseDate: originalPurchaseDate)
            || grandfathered(originalAppVersion: originalAppVersion, isMac: isMac)
    }

    /// `AppTransaction.originalAppVersion`: the build number on iOS/tvOS/visionOS, the marketing version on macOS.
    static func grandfathered(originalAppVersion: String, isMac: Bool) -> Bool {
        if isMac { return compareVersions(originalAppVersion, firstPaidMacVersion) < 0 }
        guard let build = Int(originalAppVersion) else { return false }
        return build < firstPaidBuild
    }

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

import Foundation

/// The rules behind Haven's Spotlight index, free of CoreSpotlight so they can be tested: which index
/// the items live in, when a circle may be indexed at all, which posts are indexable, and what has to
/// be removed.
///
/// Items live in a NAMED index with the `.complete` data-protection class, so the system's index
/// copy of a post's text cannot be read while the device is locked (the default index uses the
/// weaker "until first unlock" class). Items an earlier build put in the default index are removed
/// once, then reindexed into the protected one.
enum SpotlightPolicy {
    static let indexName = "haven.posts.protected"
    static let protection: FileProtectionType = .complete
    static let legacyCleanupKey = "haven.spotlight.defaultIndexCleared.v1"

    static func domain(_ circleId: String) -> String { "haven.posts.\(circleId)" }
    static func itemId(postId: String) -> String { "post:\(postId)" }
    static func postId(fromIdentifier id: String) -> String? { id.hasPrefix("post:") ? String(id.dropFirst(5)) : nil }

    /// A circle is indexed only when the user turned it on, it is not behind the biometric lock, and
    /// the device is unlocked (the protected index cannot be written to while locked; the next pass
    /// after unlock catches up).
    static func mayIndex(enabled: Bool, locked: Bool, deviceUnlocked: Bool) -> Bool {
        enabled && !locked && deviceUnlocked
    }

    /// Unsent, empty and story posts are never searchable.
    static func isIndexable(unsent: Bool, body: String, story: Bool) -> Bool {
        !unsent && !body.isEmpty && !story
    }

    /// Ids indexed earlier that are no longer wanted (unsent, emptied, deleted).
    static func staleIds(previous: Set<String>, current: Set<String>) -> [String] {
        Array(previous.subtracting(current)).sorted()
    }

    /// Circles that still hold indexed items although they are no longer eligible (switched off,
    /// locked, left): their whole domain goes.
    static func orphanedCircles(indexed: Set<String>, eligible: Set<String>) -> [String] {
        Array(indexed.subtracting(eligible)).sorted()
    }

    static func needsLegacyCleanup(_ defaults: UserDefaults = .standard) -> Bool { !defaults.bool(forKey: legacyCleanupKey) }
    static func markLegacyCleaned(_ defaults: UserDefaults = .standard) { defaults.set(true, forKey: legacyCleanupKey) }
}

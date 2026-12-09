import Foundation
import CoreSpotlight
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Opt-in Spotlight indexing of a circle's posts (on-device search only — CoreSpotlight items
/// live in the device index, never uploaded). This is now a **per-circle** choice
/// (`CircleSettingsStore.spotlightEnabled(circleId)`, default off); a biometric-locked circle
/// is never indexed. Each circle is its own Spotlight domain (`haven.posts.<circleId>`) so it
/// can be re-indexed or cleared independently. Item ids are `post:<id>` so a tap routes back.
///
/// Items live in a named index with the `.complete` protection class (`SpotlightPolicy`), never in the
/// default index, so the system's copy of a post is unreadable while the device is locked. Anything
/// that stops being eligible (unsent, deleted, circle left / locked / switched off, identity reset)
/// is removed from it.
@MainActor
enum SpotlightIndex {
    private static func domain(_ circleId: String) -> String { SpotlightPolicy.domain(circleId) }

    /// The protected index. The first use per install also removes whatever an earlier build left in
    /// the default index.
    private static let protectedIndex: CSSearchableIndex = {
        let idx = CSSearchableIndex(name: SpotlightPolicy.indexName, protectionClass: SpotlightPolicy.protection)
        if SpotlightPolicy.needsLegacyCleanup() {
            CSSearchableIndex.default().deleteAllSearchableItems { error in
                if error == nil { DispatchQueue.main.async { SpotlightPolicy.markLegacyCleaned() } }
            }
        }
        return idx
    }()

    /// The protected index cannot be written while the device is locked; a pass then waits for the next.
    private static var deviceUnlocked: Bool {
        #if canImport(UIKit) && !os(watchOS)
        return UIApplication.shared.isProtectedDataAvailable
        #else
        return true
        #endif
    }

    /// Re-index every circle that currently opts in (called at launch / on feed refresh).
    static func reindexAll() {
        let eligible = Set(CircleSettingsStore.shared.spotlightCircleIds)
        // A circle that was indexed this launch and no longer qualifies loses its whole domain.
        for circleId in SpotlightPolicy.orphanedCircles(indexed: Set(indexed.keys), eligible: eligible) {
            clearCircle(circleId)
        }
        for circleId in eligible { reindexCircle(circleId) }
    }

    /// Ids this process has indexed per circle (nil = not yet reconciled this launch).
    private static var indexed: [String: Set<String>] = [:]

    /// Re-index one circle's posts, removing anything that is no longer indexable (unsent, emptied,
    /// deleted). The first pass of a launch clears the circle's whole domain first so items left by an
    /// earlier run cannot survive.
    static func reindexCircle(_ circleId: String) {
        let settings = CircleSettingsStore.shared
        guard SpotlightPolicy.mayIndex(enabled: settings.spotlightEnabled(circleId),
                                       locked: settings.biometricRequired(circleId),
                                       deviceUnlocked: deviceUnlocked) else { return }
        let items = FeedStore.shared.messages(in: circleId)
            .filter { SpotlightPolicy.isIndexable(unsent: $0.unsent, body: $0.body, story: $0.story) }
            .map { searchable($0, circleId: circleId) }
        let ids = Set(items.map(\.uniqueIdentifier))
        nonisolated(unsafe) let index = protectedIndex
        nonisolated(unsafe) let pending = items
        let put: @Sendable () -> Void = { if !pending.isEmpty { index.indexSearchableItems(pending) } }
        if let before = indexed[circleId] {
            let stale = SpotlightPolicy.staleIds(previous: before, current: ids)
            if stale.isEmpty { put() } else { index.deleteSearchableItems(withIdentifiers: stale) { _ in put() } }
        } else {
            index.deleteSearchableItems(withDomainIdentifiers: [domain(circleId)]) { _ in put() }
        }
        indexed[circleId] = ids
    }

    /// Index a single post in a circle as it's created/edited.
    static func index(_ item: FeedItemFfi, circleId: String) {
        let settings = CircleSettingsStore.shared
        guard SpotlightPolicy.mayIndex(enabled: settings.spotlightEnabled(circleId),
                                       locked: settings.biometricRequired(circleId),
                                       deviceUnlocked: deviceUnlocked),
              SpotlightPolicy.isIndexable(unsent: item.unsent, body: item.body, story: item.story) else { return }
        protectedIndex.indexSearchableItems([searchable(item, circleId: circleId)])
    }

    /// Remove one circle's index (toggle off, or it just became biometric-locked).
    static func clearCircle(_ circleId: String) {
        indexed[circleId] = nil
        protectedIndex.deleteSearchableItems(withDomainIdentifiers: [domain(circleId)]) { _ in }
    }

    /// Drop one post from the index (it was unsent or removed).
    static func remove(postId: String) {
        let id = SpotlightPolicy.itemId(postId: postId)
        protectedIndex.deleteSearchableItems(withIdentifiers: [id]) { _ in }
        for k in indexed.keys { indexed[k]?.remove(id) }
    }

    /// Wipe everything Haven ever put in the system index (factory reset, identity change, lock).
    static func clearAll() {
        indexed = [:]
        protectedIndex.deleteAllSearchableItems { _ in }
        CSSearchableIndex.default().deleteAllSearchableItems { _ in }   // anything an older build left behind
    }

    /// The post id encoded in a Spotlight result's identifier, if it's one of ours.
    static func postId(fromIdentifier id: String) -> String? {
        SpotlightPolicy.postId(fromIdentifier: id)
    }

    private static func searchable(_ item: FeedItemFfi, circleId: String) -> CSSearchableItem {
        let attrs = CSSearchableItemAttributeSet(contentType: .text)
        let author = item.isMe ? "You" : (ContactsStore.shared.name(forNodePrefix: item.authorShort) ?? "Someone")
        attrs.title = "Haven · \(author)"
        attrs.contentDescription = item.body
        return CSSearchableItem(uniqueIdentifier: SpotlightPolicy.itemId(postId: item.id),
                                domainIdentifier: domain(circleId), attributeSet: attrs)
    }
}

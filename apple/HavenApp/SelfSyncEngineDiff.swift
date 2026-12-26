import Foundation

/// What a self-sync apply can move in the ENGINE: circles (id → name) and each circle's members.
///
/// `SelfSyncCoordinator.applyLocal` re-applies the whole converged self-sync state on every pass —
/// idempotent create / rename / member adds that are no-ops almost always. Comparing this shape
/// before and after the pass is how it knows whether the engine really changed, so an unchanged pass
/// neither dirties the engine nor asks for a whole-engine export (e2e `responsive` idle window).
/// Members compare as a set: the engine's listing order is not a change. Pure for HavenLogicTests.
enum SelfSyncEngineDiff {
    struct Shape: Equatable, Sendable {
        var circles: [String: String] = [:]
        var members: [String: Set<String>] = [:]
    }
}

/// What this device may say to the account's other devices about circles and contacts it doesn't have.
///
/// NOT HAVING one is no removal. An engine that starts empty (its state file unreadable, moved aside, or
/// overwritten by an older version) holds nothing but the default circle the boot just made, and the old
/// test, "the engine lists some circle, so what else is missing was removed", took that circle as proof:
/// the first pass published every other circle of the account as removed. Deliberate removals have had
/// records of their own for a long time (`circle-deleted:`, `contact-removed:`, both stamped when the
/// person did it), so only those are believed.
enum SelfSyncRemoval {
    static func intended(key: String, circleDeleted: (String) -> Bool, contactRemoved: (String) -> Bool) -> Bool {
        if key.hasPrefix("circle:") { return circleDeleted(String(key.dropFirst("circle:".count))) }
        if key.hasPrefix("contact:") { return contactRemoved(String(key.dropFirst("contact:".count))) }
        return true   // `blocked:` lives in its own store: missing there does mean unblocked
    }

    /// The stamp for a changed local record. A circle nobody else is in, on a device that just started
    /// empty, is the boot's own placeholder: stamped "now" it beat the account's real record of that circle
    /// (members and relays included) on the very pass that fetched it. 1 seeds an absent record and loses
    /// to any real one.
    static func stamp(key: String, now: UInt64, startedEmpty: Bool, emptyCircleKeys: Set<String>) -> UInt64 {
        startedEmpty && emptyCircleKeys.contains(key) ? 1 : now
    }
}

/// Bringing back the circles and DMs this device wrongly published as removed.
///
/// Builds before `SelfSyncRemoval` did that when their engine started empty: a removal for every circle and
/// DM, and the empty default circle as the newest record. Merged, those beat every older record, so nothing
/// that only merges can undo them (owner's iPhone, Dec 25 2026: own posts came back, friends' posts and DMs
/// did not, because the phone no longer knew the DMs or who was in its circle). The account's other devices
/// still say what they hold, each in a slot of its own. While a lost history is being reloaded, those slots
/// are read by themselves, and what they list is said again.
enum SelfSyncRevival {
    struct Circle: Equatable {
        var name: String
        var bundles: [Data]
        var relays: [String]
        var creator: Data?
    }

    /// The record to publish for one circle, or nil when `mine` already holds all of it. Only ever adds.
    /// `removed`: a member the person took out of this circle, or a contact they deleted.
    static func merged(mine: Circle?, theirs: [Circle], removed: (Data) -> Bool) -> Circle? {
        guard var out = mine ?? theirs.first.map({ Circle(name: $0.name, bundles: [], relays: [], creator: $0.creator) })
        else { return nil }
        var ids = Set(out.bundles.map { Data($0.prefix(32)) })
        for t in theirs {
            for b in t.bundles where b.count >= 32 && !removed(Data(b.prefix(32))) && ids.insert(Data(b.prefix(32))).inserted {
                out.bundles.append(b)
            }
            for r in t.relays where !out.relays.contains(r) { out.relays.append(r) }
            if out.creator == nil { out.creator = t.creator }
        }
        return out == mine ? nil : out
    }

    /// `dm:<id>-<id>…`: is one of the people in it a contact the person deleted?
    static func namesRemovedContact(_ circleId: String, _ isRemoved: (String) -> Bool) -> Bool {
        guard circleId.hasPrefix("dm:") else { return false }
        return circleId.dropFirst(3).split(separator: "-").contains { isRemoved(String($0)) }
    }
}

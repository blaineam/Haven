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

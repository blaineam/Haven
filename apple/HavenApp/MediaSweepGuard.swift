import Foundation

/// When Haven may delete photos and videos that nobody asked it to delete.
///
/// Field report, 2026-12-25 (owner's iPhone, 2.4.x with an App Store 2.2.8 installed over it): the older
/// version could not read the sealed post history, started empty and saved its empty state over it. The
/// photos and videos were all still on the phone, but with no posts naming them every one counted as
/// "unused", and the unasked weekly sweep deletes unused media after 48 hours. Losing the posts, which can
/// be fetched again, would have cost the media too, and the media folder is in no device backup.
///
/// So "no post names it" is only believed while the history itself is believable:
///   * a boot that finds no usable history next to stored media puts a HOLD on every unasked deletion;
///   * the hold ends only when the person cleans up themselves, after being told posts may be missing;
///   * whatever the reason, an unasked sweep never takes a large share of the library at once.
/// Scratch files (half-made uploads, half-received downloads) are never a post's only copy and still go.
///
/// Foundation only: covered by HavenLogicTests.
enum MediaSweepGuard {
    /// What a boot saw, before the engine could write anything over it.
    struct Boot: Equatable {
        /// No state file at all.
        var stateAbsent = false
        /// This boot moved the state file aside.
        var setAsideNow = false
        /// Names in the state directory (earlier set-aside copies are evidence too: a build before this
        /// guard may have moved the file and carried on).
        var fileNames: [String] = []
        /// Files in the media store, scratch excluded.
        var storedMedia = 0
        /// When the person last cleaned up past the warning (unix seconds, 0 = never).
        var clearedAt: TimeInterval = 0
    }

    /// Is the history on this device missing while media that may belong to it is still here?
    static func historyMissing(_ b: Boot) -> Bool {
        guard b.storedMedia > 0 else { return false }
        if b.stateAbsent || b.setAsideNow { return true }
        return b.fileNames.contains { (setAsideStamp($0) ?? -1) > b.clearedAt }
    }

    /// `haven-feed.unreadable-<unix seconds>-…` → the seconds. Nil for any other name.
    static func setAsideStamp(_ name: String) -> TimeInterval? {
        let prefix = "haven-feed.unreadable-"
        guard name.hasPrefix(prefix) else { return nil }
        return TimeInterval(name.dropFirst(prefix.count).prefix { $0.isNumber })
    }

    /// Working files of an upload or download, never a post's stored media.
    static func isScratch(_ name: String) -> Bool {
        name.hasPrefix("mint_") || name.hasPrefix("incoming_") || name.hasPrefix(".")
    }

    /// Below this many files a sweep is ordinary housekeeping, whatever share of a small library it is.
    static let massFloor = 10

    /// Would an unasked sweep take so much that the likelier explanation is missing posts?
    static func isMassDeletion(orphans: Int, stored: Int) -> Bool {
        orphans >= massFloor && orphans * 4 > stored
    }

    /// Which of a sweep's candidates may go. `orphans` are file names past the grace window that no post
    /// names; `stored` counts every non-scratch file in the store.
    static func deletable(orphans: [String], stored: Int, unasked: Bool, historyMissing: Bool) -> [String] {
        guard unasked else { return orphans }
        let media = orphans.filter { !isScratch($0) }
        if historyMissing || isMassDeletion(orphans: media.count, stored: stored) {
            return orphans.filter(isScratch)
        }
        return orphans
    }

    // MARK: The hold (persisted: it must outlive the launch that found the history missing)

    private static let holdKey = "haven.mediagc.historyMissingSince"
    private static let clearedKey = "haven.mediagc.holdClearedAt"

    static func isHeld(_ d: UserDefaults = .standard) -> Bool { d.double(forKey: holdKey) > 0 }
    /// When the hold began (0 = none): one loss, one value.
    static func heldSince(_ d: UserDefaults = .standard) -> TimeInterval { d.double(forKey: holdKey) }
    static func clearedAt(_ d: UserDefaults = .standard) -> TimeInterval { d.double(forKey: clearedKey) }
    static func hold(_ d: UserDefaults = .standard, now: Date = Date()) {
        if !isHeld(d) { d.set(now.timeIntervalSince1970, forKey: holdKey) }
    }
    /// Factory reset.
    static func forget(_ d: UserDefaults = .standard) { d.removeObject(forKey: holdKey); d.removeObject(forKey: clearedKey) }
    /// The person cleaned up after the warning: housekeeping is theirs again.
    static func release(_ d: UserDefaults = .standard, now: Date = Date()) {
        d.removeObject(forKey: holdKey)
        d.set(now.timeIntervalSince1970, forKey: clearedKey)
    }
}

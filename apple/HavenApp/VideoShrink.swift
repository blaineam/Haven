import Foundation

/// Making a video small before it is posted, and what happens when that does not work.
///
/// Compressing fails for ordinary reasons: iOS takes the video encoder away when Haven leaves the screen, and hands
/// out only a few at a time. Every step after the first failed for the same reason, and the last step was the
/// camera file as it is, twenty times the size, with nothing said (Dec 30, 2026). Friends waited minutes for a clip
/// that should take seconds.
enum VideoShrink {
    /// Failures with Haven open all the while before the person is asked.
    static let failuresBeforeAsking = 2
    /// Leaving the app again and again is nobody's fault, but it can't go on for ever either.
    static let maxInterruptions = 20
    static let restMs: UInt64 = 2_000

    /// Run `attempt` until it works. One that was cut short by leaving the app says nothing about the video: it waits
    /// for the app to be open and starts over. `interruptions` only grows.
    @MainActor
    static func untilSmall(interruptions: () -> Int, untilOpen: () async -> Void, stopped: () -> Bool = { false },
                           rest: () async -> Void = { try? await Task.sleep(nanoseconds: restMs * 1_000_000) },
                           attempt: () async -> Bool) async -> Bool {
        var failures = 0, cutShort = 0
        while failures < failuresBeforeAsking, cutShort < maxInterruptions {
            await untilOpen()
            // Taken back by its author: that is no failure, and nothing to ask about.
            if stopped() { return false }
            let before = interruptions()
            if await attempt() { return true }
            if stopped() { return false }
            // Cut short: go on at once, the author may be looking at it again.
            if interruptions() != before { cutShort += 1; continue }
            failures += 1
            if failures < failuresBeforeAsking { await rest() }
        }
        return false
    }

    /// May the camera file go as it is without a word? A few megabytes load at once anywhere, and a file that is
    /// already as lean as ours has nothing to lose. (As ours at its finest: a high quality video is no camera file.)
    static func fineAsItIs(bytes: Int, seconds: Double) -> Bool {
        if bytes <= 8 * 1_048_576 { return true }
        guard seconds.isFinite, seconds > 0 else { return false }
        return Double(bytes) * 8 / seconds <= Double(VideoEncoderTargets.ceiling(seconds: seconds, look: .high)) * 1.3
    }

    // MARK: videos that already went out at full size

    /// Refs the person chose to send at full size: Haven leaves those alone.
    private static let keptKey = "haven.video.fullSizeOnPurpose"
    static var keptFullSize: Set<String> { Set(UserDefaults.standard.stringArray(forKey: keptKey) ?? []) }
    static func keepFullSize(_ ref: String) {
        UserDefaults.standard.set(Array((UserDefaults.standard.stringArray(forKey: keptKey) ?? []).suffix(499)) + [ref], forKey: keptKey)
    }

    /// Is this one of my videos that went out at full size though it should have been made small? `originals`: camera
    /// files sent along on purpose. `optimizes`: every circle it is in has "optimize" on.
    static func slippedThrough(ref: String, bytes: Int, seconds: Double, originals: Set<String>, kept: Set<String>, optimizes: Bool) -> Bool {
        optimizes && !originals.contains(ref) && !kept.contains(ref) && !fineAsItIs(bytes: bytes, seconds: seconds)
    }

    /// A smaller copy may take the place of the old one only when it is the whole video: as long, and with its sound.
    static func isWhole(oldSeconds: Double, newSeconds: Double, oldHasSound: Bool, newHasSound: Bool) -> Bool {
        guard oldSeconds.isFinite, newSeconds.isFinite, oldSeconds > 0, newSeconds > 0 else { return false }
        return abs(oldSeconds - newSeconds) <= max(0.5, oldSeconds * 0.01) && (newHasSound || !oldHasSound)
    }

    /// Only when it costs nobody anything: Haven is open, on Wi-Fi, with nothing else going on.
    static func mayTidyNow(_ c: HeavyWorkPolicy.Conditions, open: Bool, uploading: Bool, dataSaver: Bool) -> Bool {
        open && c.onWiFi && !c.suspendHeavyIO && c.heat == .nominal && !uploading && !dataSaver
    }

    enum Answer: Sendable { case tryAgain, fullSize, leaveOut }
}

/// Which missing photos and videos to download first, and how many at a time when the phone is busy.
enum DownloadOrder {
    struct Want: Equatable {
        let ref: String
        var onScreen = false
        var video = false
        var createdAt: UInt64 = 0
    }
    /// What the person is looking at, then the newest post, and in it photos before videos. They came in no order at
    /// all, so a large video far down the feed could take the place of the post on screen.
    static func sorted(_ wants: [Want]) -> [Want] {
        wants.sorted {
            if $0.onScreen != $1.onScreen { return $0.onScreen }
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            if $0.video != $1.video { return !$0.video }
            return $0.ref < $1.ref
        }
    }

    /// While loading ahead is paused: how many photos and videos ON SCREEN may load at once. During a call and in Low
    /// Power Mode the post someone was looking at never loaded at all, with a spinner that said it was. A hot
    /// phone still waits; a tap loads one regardless.
    static func onScreenWhilePaused(_ c: HeavyWorkPolicy.Conditions) -> Int {
        c.heat >= .serious || !c.forced.isEmpty ? 0 : 2
    }
}

/// Files that re-optimizing took the place of. The larger copy is the only good one there is: the post no longer names it,
/// so the weekly clean-up deleted it two days later, and what was lost by compressing could never be got back.
/// Kept until the person cleans up unused media themselves.
enum ReplacedMedia {
    private static let key = "haven.replacedMedia", seededKey = "haven.replacedMedia.seeded"
    /// Larger file → what replaced it ("" when an earlier version replaced it without a note).
    static func all(_ d: UserDefaults = .standard) -> [String: String] { d.dictionary(forKey: key) as? [String: String] ?? [:] }
    static func note(_ swaps: [String: String], _ d: UserDefaults = .standard) {
        guard !swaps.isEmpty else { return }
        d.set(all(d).merging(swaps) { _, new in new }, forKey: key)
    }
    /// Once: large videos no post names any more may have been replaced before there was a note.
    static func seedOnce(_ d: UserDefaults = .standard, unnamed: () -> [String]) {
        guard !d.bool(forKey: seededKey) else { return }
        let have = all(d)
        note(Dictionary(unnamed().filter { have[$0] == nil }.map { ($0, "") }, uniquingKeysWith: { a, _ in a }), d)
        d.set(true, forKey: seededKey)
    }
    static func forget(_ d: UserDefaults = .standard) { d.removeObject(forKey: key) }
}

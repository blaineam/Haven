import Foundation

/// An alert follows its content, never the other way round.
///
/// Sending: the push that makes a friend's phone sound used to leave while the reaction, comment or
/// post itself was still uploading, so opening it showed a post without it. Friends are now woken once
/// the event is in the circle's mailbox and, for photos and voice notes, once there is something of
/// each to look at. (A video holds the whole post: `HeldPosts.swift`.)
///
/// Receiving: the Mac's banner, and the banner over an open app, wait until the content is in.
///
/// Every wait is bounded: after `seconds` the alert goes out anyway, because an alert that came a
/// little early beats one that never comes. Android `AlertHold.kt` / desktop `alerthold.rs` parity.
/// Foundation only, so HavenLogicTests covers it.
enum AlertHold {
    /// The longest an alert waits for its content.
    static let seconds: TimeInterval = 20
    /// The longest a banner over the open app waits.
    static let foregroundSeconds: TimeInterval = 8

    /// For each thing an item shows, the refs that would let someone see it: itself or any small
    /// companion of it. What carries no bytes (a location) is left out. A video counts only on the
    /// receiving side (`videoStills`) and only by its still: the video itself plays on demand.
    static func firstLooks(_ media: [String], videoStills: Bool = false) -> [[String]] {
        MediaVariants.displayRefs(media).compactMap { ref in
            if let i = ref.firstIndex(of: ":"), ref.distance(from: ref.startIndex, to: i) > 1 { return nil }   // synthetic
            let small = [MediaVariants.preview(for: ref, in: media), MediaVariants.thumb(for: ref, in: media),
                         MediaVariants.poster(for: ref, in: media)].compactMap { $0 }
            let isVideo = ref.hasPrefix("vid_") || ref.hasPrefix("v:")
            if !isVideo { return [ref] + small }
            return videoStills && !small.isEmpty ? [ref] + small : nil
        }
    }

    /// The image a GIF reaction (`gif:<ref>`) shows.
    static func reactionMedia(_ emoji: String) -> [String] {
        emoji.hasPrefix("gif:") && emoji.count > 4 ? [String(emoji.dropFirst(4))] : []
    }

    /// The item of a circle to alert about: the newest one from someone else. One that was taken back is never
    /// it, and when the newest was announced and then taken back, neither is the older one behind it.
    static func newest<T>(_ inbound: [T], at: (T) -> UInt64, takenBack: (T) -> Bool, announced: (T) -> Bool) -> T? {
        guard let last = inbound.max(by: { at($0) < at($1) }) else { return nil }
        if !takenBack(last) { return last }
        return announced(last) ? nil : inbound.filter { !takenBack($0) }.max(by: { at($0) < at($1) })
    }

    static func ready(_ looks: [[String]], _ there: (String) -> Bool) -> Bool {
        looks.allSatisfy { $0.contains(where: there) }
    }

    /// Look every `every` seconds until `ready`, for at most `seconds`. False when the time ran out.
    @MainActor
    static func wait(_ seconds: TimeInterval = AlertHold.seconds, every: TimeInterval = 0.25,
                     until ready: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !ready() {
            if Task.isCancelled || Date() >= end { return false }
            try? await Task.sleep(nanoseconds: UInt64(every * 1_000_000_000))
        }
        return true
    }
}

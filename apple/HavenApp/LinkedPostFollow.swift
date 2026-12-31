import Foundation

/// How a post opened from a notification, the activity list or a link keeps up with its circle.
///
/// The sheet used to read its post once and keep that copy. A tap on "reacted to your post" opens the
/// post in the same moment as Haven starts taking in what the push brought, so the copy was nearly
/// always the one from just BEFORE the reaction, and it stayed that way until the post was closed and
/// opened again. Comments, edits and one's own reactions made in the sheet were missed the same way.
///
/// Now the post is shown as soon as it is known and read again whenever something in its circle
/// changed, for as long as it is open. Foundation only, so HavenLogicTests covers it.
enum LinkedPostFollow {
    /// How often to look whether something changed. Looking compares two numbers; only a change reads.
    static let every: TimeInterval = 0.25
    /// How long the post may be missing, with the engine up, before that is said. It is still followed.
    static let grace: TimeInterval = 6
    /// The same while the engine isn't up: a dead one can't leave the spinner turning forever.
    static let graceWithoutEngine: TimeInterval = 40

    /// The pause after a look. A read decodes the whole circle, so while a backlog comes in it leaves the
    /// engine to that for four times as long as it took. Never longer than `longest`: most of a slow read
    /// is waiting for its turn, and what was tapped shouldn't wait for that a second time.
    static func pause(afterReadOf seconds: TimeInterval) -> TimeInterval { min(max(every, seconds * 4), longest) }
    static let longest: TimeInterval = 2

    /// Runs until its task is cancelled (the sheet closed).
    /// `changes` moves whenever anything in the circle may have changed; `read` is the engine's answer.
    @MainActor
    static func run<Item: Equatable>(ready: @MainActor () -> Bool,
                                     changes: @MainActor () -> UInt64,
                                     read: @MainActor () async -> Item?,
                                     show: @MainActor (Item) -> Void,
                                     missing: @MainActor () -> Void,
                                     now: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                                     sleep: @MainActor (TimeInterval) async -> Void = {
                                         try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
                                     }) async {
        var shown: Item?
        var readAt: UInt64?          // the change count the last read began at
        var waited: TimeInterval = 0, waitedForEngine: TimeInterval = 0
        var saidMissing = false
        while !Task.isCancelled {
            var took: TimeInterval = 0
            let up = ready()
            // Until the post is there it is asked for at every look: a circle still being loaded doesn't
            // count as a change. Once "unavailable" is on screen only a change asks again.
            if up, readAt != changes() || (shown == nil && !saidMissing) {
                readAt = changes()   // before the read: what comes in during it is read again
                let start = now()
                let found = await read()
                let end = now()
                took = end - start   // uptime in seconds: never steps back, never below zero
                if Task.isCancelled { return }
                // Gone meanwhile (its circle was left, it expired): what is on screen stays.
                if let found, found != shown {
                    shown = found
                    show(found)
                }
            }
            let rest = pause(afterReadOf: took)
            await sleep(rest)
            guard shown == nil, !saidMissing else { continue }
            if up { waited += rest } else { waitedForEngine += rest }
            if waited >= grace || waitedForEngine >= graceWithoutEngine {
                saidMissing = true
                missing()
            }
        }
    }
}

import Foundation

/// How far the videos being compressed for one post have come, as ONE number that only grows.
///
/// Every video used to write its own percentage into the same place, several at a time, so the card
/// jumped between them until one was left. Videos are now compressed one after another
/// (`PreparationTurn`), and this folds them into "video 2 of 5" and one bar.
struct PreparationProgress: Equatable, Sendable {
    private(set) var total = 0
    private(set) var finished = 0
    /// Announced by the picker and not begun yet, so "of 5" is right from the start.
    private var announced = 0
    private var current = 0.0
    private var shown = 0.0
    private(set) var measured = false

    var busy: Bool { total > finished }
    /// Which one is being worked on, 1-based.
    var position: Int { min(finished + 1, max(total, 1)) }
    var fraction: Double { shown }

    mutating func announce(_ n: Int) {
        guard n > 0 else { return }
        total += n; announced += n
    }
    mutating func begin() {
        if announced > 0 { announced -= 1 } else { total += 1 }
        refresh()
    }
    /// `value` 0…1 of one pass. A second pass (the first came out too large) goes on from where the first
    /// ended, instead of starting over.
    mutating func report(_ value: Double, pass: Int = 1) {
        guard busy, value.isFinite else { return }
        measured = true
        let left = pow(0.1, Double(max(1, pass) - 1))
        let done = 1 - left + min(1, max(0, value)) * left * 0.9
        current = max(current, done)
        refresh()
    }
    /// The video under way has to begin again. Said as it is: a bar that stood still at nine tenths until the second go had
    /// caught up looked like a post that would never go out.
    mutating func startOver() {
        current = 0; shown = 0
        refresh()
    }
    /// `wasCurrent`: false for one that ended without its turn (too long to attach), beside the one being worked on.
    mutating func end(wasCurrent: Bool = true) {
        guard busy else { return }
        finished += 1
        settle(keeping: !wasCurrent)
    }
    /// An announced one that never came (it would not load, or was refused).
    mutating func withdraw() {
        guard announced > 0 else { return }
        announced -= 1; total -= 1
        settle(keeping: true)
    }
    private mutating func settle(keeping: Bool) {
        if !keeping { current = 0 }
        if finished >= total { self = PreparationProgress() } else { refresh() }
    }
    private mutating func refresh() {
        guard total > 0 else { return }
        shown = max(shown, min(1, (Double(finished) + current) / Double(total)))
    }
}

/// One at a time, in the order asked. A phone has one video encoder: five videos at once took as long as five in a
/// row, held five times the memory, and none was ready until nearly all were.
actor PreparationTurn {
    static let video = PreparationTurn()
    private var taken = false
    private var ahead: [CheckedContinuation<Void, Never>] = []
    private var behind: [CheckedContinuation<Void, Never>] = []

    /// `first`: someone is looking at the draft this belongs to. Everything else (making old posts smaller,
    /// an import) lets those by.
    func take(first: Bool = true) async {
        if !taken { taken = true; return }
        await withCheckedContinuation { if first { ahead.append($0) } else { behind.append($0) } }
    }
    func give() {
        if !ahead.isEmpty { ahead.removeFirst().resume() }
        else if !behind.isEmpty { behind.removeFirst().resume() }
        else { taken = false }
    }
}

/// A picked photo or video that is still being prepared holds its place in the draft with a token, and is swapped
/// for the real thing when it lands. Photos used to wait for every video picked before them, because that
/// was the only way to keep the order.
enum PendingAttachment {
    static let prefix = "pending:"
    static func isPending(_ ref: String) -> Bool { ref.hasPrefix(prefix) }
    static func count(_ media: [String]) -> Int { media.reduce(0) { $0 + (isPending($1) ? 1 : 0) } }
    static func ready(_ media: [String]) -> [String] { media.filter { !isPending($0) } }

    /// Reserve `n` places at the end.
    static func reserve(_ n: Int, in media: inout [String]) -> [String] {
        let tokens = (0..<max(0, n)).map { _ in prefix + UUID().uuidString }
        media.append(contentsOf: tokens)
        return tokens
    }
    /// The item landed (no refs: it could not be read). A place that is gone was given up with its draft, and what
    /// lands for it stays out of the next one.
    static func settle(_ token: String, with refs: [String], in media: inout [String]) {
        guard let i = media.firstIndex(of: token) else { return }
        media.replaceSubrange(i...i, with: refs)
    }
}

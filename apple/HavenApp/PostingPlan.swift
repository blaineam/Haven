import Foundation

// Pure decisions behind a post that goes on without its author: tapping Post is the last thing they do, whether or not
// its videos are small yet, and whether or not Haven stays on screen. Foundation only, so HavenLogicTests covers it.

/// A post someone has sent whose photos or videos are still being made ready. Its files are named after their final
/// bytes, so the post itself can only be sealed once the last of them is done; until then this stands in its place.
struct OutgoingPost: Codable, Equatable, Identifiable, Sendable {
    struct Target: Codable, Equatable, Sendable {
        let circleId: String
        /// Fixed when Post was tapped. A post's id is made from its author and this time, so however often sending it
        /// is taken up again, it is the same post.
        let createdAt: UInt64
        var done = false
        var eventId: String?
    }
    struct Track: Codable, Equatable, Sendable {
        var catalogId = "", title = "", artist = "", artworkUrl = "", durationMs: UInt64 = 0
    }
    /// It needs its author before it can go on.
    enum Hold: String, Codable, Sendable {
        /// Something picked could not be read or was refused.
        case missing
        /// This device's own check says a picture may be sensitive; they decide, as they do in the composer.
        case sensitive
    }

    let id: String
    var body: String
    /// What goes out, in the order picked. One still being prepared holds its place with its `PendingAttachment` token.
    var media: [String]
    var targets: [Target]
    var track: Track?
    var retentionSecs: UInt64?
    var muteVideo = false
    var wantsLocation = false
    var highQuality = false
    var scanned = false
    var flagged: [String] = []
    var hold: Hold?

    var waiting: Int { PendingAttachment.count(media) }
    var ready: Bool { waiting == 0 && hold == nil }
    var tokens: [String] { media.filter(PendingAttachment.isPending) }

    /// The item behind `token` is there (`refs`), or there is none (empty): then the author is asked, never surprised by
    /// a post with a hole in it.
    mutating func land(_ token: String, _ refs: [String]) {
        guard media.contains(token) else { return }
        PendingAttachment.settle(token, with: refs, in: &media)
        if refs.isEmpty { hold = .missing }
    }
    /// Nothing left to say or show.
    var isEmpty: Bool { media.isEmpty && track == nil && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// What may go on when Haven is not on the screen.
struct PostingRights: Equatable, Sendable {
    /// Haven is on screen.
    var open = true
    /// iOS 26 and later: iOS is letting the job someone started here run to its end.
    var continued = false
    /// ...and it may use the graphics chip meanwhile. No iPhone offers that; some iPads do.
    var graphics = false
    /// The half minute iOS gives an app that is being left, or a window it opens later by itself.
    var extraTime = false
    /// iOS turned down compressing off screen since Haven was last open. Asking again would only burn the battery.
    var refused = false

    var mayWork: Bool { open || continued || extraTime }

    /// How a video is made smaller now; nil = not now.
    var encoding: EncodingRoute? {
        if open || (continued && graphics) { return .composed }
        return (continued || extraTime) && !refused ? .direct : nil
    }
}

enum EncodingRoute: String, Sendable {
    /// Frames are scaled, turned and brought to SDR by a video composition, on the graphics chip. iOS stops that the
    /// moment an app leaves the screen.
    case composed
    /// The same, frame by frame without the graphics chip.
    case direct
}

/// The ring iOS shows while Haven is away. It ends a job whose ring stands still, so this one moves with every bit of
/// news and in between creeps towards the next piece it is waiting for, never past it.
///
/// Compressing is its first half and uploading the second. On Dec 30, 2026 the upload counted as good as done as long as
/// nothing was in line for it, which is all the while a video is compressed: the ring was full before the upload began,
/// and stood still from there on.
struct PostingMeter: Equatable, Sendable {
    /// Many, so that creeping always shows: iOS ends a job whose count stood still for about half a minute.
    static let units: Int64 = 1_000_000
    private(set) var shown = 0.0
    /// As far as it goes before everything is through. Beyond it only the last bit of creeping.
    static let most = 0.98

    /// How much of what is to upload is through, in bytes, and how much will be once the piece under way is.
    /// `left` of `total` bytes are still to go, among them a file of `file` bytes: `done` (0…1) of it is there, and
    /// `pulse` (0…1) of the next `part` (0…1 of the file) sent. Nothing in line: nothing sent, and nothing to expect.
    static func sending(left: Int64, total: Int64, file: Int64 = 0, done: Double = 0, part: Double = 1, pulse: Double = 0) -> (sent: Double, next: Double) {
        guard total > 0 else { return (0, 0) }
        func unit(_ v: Double) -> Double { v.isNaN ? 0 : min(1, max(0, v)) }
        let through = Double(max(0, total - left)), size = Double(max(0, min(file, left)))
        func share(_ p: Double) -> Double { min(1, (through + size * unit(p)) / Double(total)) }
        return (share(unit(done) + unit(part) * unit(pulse)), share(unit(done) + unit(part)))
    }

    /// `preparing`: 0…1 through what is being compressed, nil when nothing is (any more). `hadVideos`: something was, so
    /// compressing is the first half of the bar. `sent`: 0…1 of what is to upload. `next`: where `sent` will be once the
    /// piece under way has landed. `seconds`: since the last call.
    mutating func update(preparing: Double?, hadVideos: Bool, sent: Double, next: Double, seconds: Double) {
        func overall(_ s: Double) -> Double {
            guard hadVideos || preparing != nil else { return clamp(s) }
            let small = clamp(preparing ?? 1)
            return 0.5 * small + 0.5 * small * clamp(s)
        }
        let known = min(Self.most, overall(sent)), goal = min(Self.most, max(known, overall(max(sent, next))))
        if known > shown { shown = known }
        // A hundredth of the way that is left, every second: over a bad connection a piece takes minutes.
        if goal > shown { shown += (goal - shown) * min(1, max(0, seconds) * 0.01) }
        // ...and never quite still, at the very end either. Whether the work itself stands still is watched where it is
        // done (`EncodeWatch`).
        shown += min(1, max(0, seconds)) * min(0.000_01, max(0, 0.999 - shown) * 0.001)
    }
    /// Something more was posted meanwhile: the bar goes on from where it is.
    var completed: Int64 { Int64((shown * Double(Self.units)).rounded(.down)) }
    private func clamp(_ v: Double) -> Double { v.isFinite ? min(1, max(0, v)) : 0 }
}

/// When the job iOS keeps alive for us is over.
enum PostingEnd: Equatable, Sendable {
    case goOn, done
    /// Nobody can take it now: no relay answers and no friend is there. Holding on would only drain the battery; it goes
    /// out when one is.
    case nobodyThere
    /// It waits for its author.
    case needsAuthor

    /// How long to stay off screen with nothing answering, as long as iOS lets us. Between two tries Haven sleeps, and a
    /// connection that is gone for a tunnel or a parking garage is no reason to give up: iOS then says that it failed.
    static let patienceSeconds = 900.0
    /// The same in a window iOS opens by itself, of which there is another one later.
    static let patienceInWindow = 90.0

    struct Left: Equatable, Sendable {
        /// Posts still being prepared, and those that wait for their author.
        var preparing = 0, held = 0
        /// Photos and videos, and posts, still to upload.
        var files = 0, events = 0
        /// What is being prepared can't go on before its author opens Haven.
        var stuck = false
        /// Seconds since anything was sent or prepared, while there is something to send and nobody answers.
        var silentFor = 0.0
    }
    static func now(_ l: Left, open: Bool, patience: Double = patienceSeconds) -> PostingEnd {
        if l.preparing == 0 || l.stuck, l.files == 0, l.events == 0 { return l.held > 0 || l.stuck ? .needsAuthor : .done }
        if l.preparing == 0 || l.stuck, !open, l.silentFor >= patience { return .nobodyThere }
        return .goOn
    }

    /// Is it the connection that everything waits for? `still`: seconds since any of it got through. `retrying`: the last
    /// try got no answer. While bytes move it is uploading, however often it had to be tried.
    static func waitsForConnection(preparing: Bool, still: Double, retrying: Bool) -> Bool {
        !preparing && still >= (retrying ? 5 : 20)
    }
}

/// A long video is made smaller in pieces, each kept when it is done. iOS can stop the work at any moment, and a video
/// that had to begin again each time never got finished by someone who does not sit and wait.
struct VideoPieces: Codable, Equatable, Sendable {
    static let pieceSeconds = 10.0

    var sourceBytes: Int
    var seconds: Double
    /// nil: at the steady quality.
    var bitrate: Int?
    var maxDimension: Double
    var frameRate: Int
    var high: Bool
    var pass: Int
    var finished: Set<Int> = []
    /// Times putting them together did not work.
    var joinsFailed: Int?

    init(sourceBytes: Int, seconds: Double, aim: VideoEncoderTargets.Aim, high: Bool = false, pass: Int = 1) {
        self.sourceBytes = sourceBytes; self.seconds = seconds
        bitrate = aim.bitrate; maxDimension = aim.maxDimension; frameRate = aim.frameRate
        self.high = high; self.pass = pass
    }
    var aim: VideoEncoderTargets.Aim { .init(bitrate: bitrate, maxDimension: maxDimension, frameRate: frameRate) }

    /// Start and length of each. A short rest joins the one before it.
    static func cut(_ seconds: Double) -> [(start: Double, length: Double)] {
        guard seconds.isFinite, seconds > 0 else { return [] }
        let n = max(1, Int((seconds / pieceSeconds).rounded(.down)) + (seconds.truncatingRemainder(dividingBy: pieceSeconds) >= 3 ? 1 : 0))
        return (0..<n).map { i in
            let start = Double(i) * pieceSeconds
            return (start, i == n - 1 ? seconds - start : pieceSeconds)
        }
    }
    var cuts: [(start: Double, length: Double)] { Self.cut(seconds) }
    var next: Int? { cuts.indices.first { !finished.contains($0) } }
    /// 0…1, with `part` of the piece under way.
    func progress(_ part: Double) -> Double {
        let all = cuts
        guard seconds > 0 else { return 0 }
        let done = finished.reduce(0.0) { $0 + (all.indices.contains($1) ? all[$1].length : 0) }
        let now = next.map { all[$0].length * min(1, max(0, part)) } ?? 0
        return min(1, (done + now) / seconds)
    }
    /// Pieces made from another file, or by a version that cut or aimed differently, are no use.
    func fits(sourceBytes: Int, seconds: Double, high: Bool = false) -> Bool {
        self.sourceBytes == sourceBytes && abs(self.seconds - seconds) < 0.01 && self.high == high && (bitrate ?? 1) > 0 && finished.allSatisfy { $0 >= 0 && $0 < cuts.count }
    }
}

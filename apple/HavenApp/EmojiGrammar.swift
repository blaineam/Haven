import Foundation

// Pure logic for custom emoji, GIF reactions and animation playback — Foundation only, so the
// HavenLogicTests target compiles it host-less. Everything here mirrors docs/GIFS-AND-CUSTOM-EMOJI.md
// ("Client contract") and `core/haven-p2p/src/emoji.rs`; the Rust file is the wire authority.

// MARK: - Limits

enum EmojiLimits {
    /// A GIF attached to a post / comment / reply / message.
    static let attachmentBytes = 16 * 1024 * 1024
    /// A GIF used as a reaction, and an animated custom emoji.
    static let reactionBytes = 2 * 1024 * 1024
    static let emojiAnimatedBytes = 2 * 1024 * 1024
    static let emojiStaticBytes = 256 * 1024
    static let emojiMaxEdge = 256
    static let maxEntries = 500
    static let maxReactionBytes = 96
}

// MARK: - Animated image sniffing

enum AnimatedImageKind: Equatable {
    case gif, animatedWebP, apng
    case staticImage
}

/// Detect an animated image from its bytes — never from a file name or type the sender claims.
/// `GIF8…`; `RIFF…WEBP` with the VP8X animation flag (or an ANIM chunk); a PNG whose `acTL` chunk
/// precedes its first `IDAT`.
enum AnimatedImageSniffer {
    static func kind(of data: Data) -> AnimatedImageKind? {
        let b = [UInt8](data.prefix(64 * 1024))
        guard b.count >= 12 else { return nil }
        if b[0] == 0x47, b[1] == 0x49, b[2] == 0x46, b[3] == 0x38 { return .gif }              // "GIF8"
        if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,                              // "RIFF"
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 {                           // "WEBP"
            return webPIsAnimated(b) ? .animatedWebP : .staticImage
        }
        if b.count >= 8, b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 {              // PNG
            return pngIsAnimated(b) ? .apng : .staticImage
        }
        if b[0] == 0xFF, b[1] == 0xD8 { return .staticImage }                                   // JPEG
        return .staticImage
    }

    static func isAnimated(_ data: Data) -> Bool {
        switch kind(of: data) {
        case .gif?, .animatedWebP?, .apng?: return true
        default: return false
        }
    }

    private static func webPIsAnimated(_ b: [UInt8]) -> Bool {
        var i = 12
        while i + 8 <= b.count {
            let tag = String(bytes: b[i..<i + 4], encoding: .ascii) ?? ""
            let size = Int(b[i + 4]) | Int(b[i + 5]) << 8 | Int(b[i + 6]) << 16 | Int(b[i + 7]) << 24
            if tag == "VP8X", i + 9 <= b.count { return b[i + 8] & 0x02 != 0 }
            if tag == "ANIM" { return true }
            if tag == "VP8 " || tag == "VP8L" { return false }
            i += 8 + size + (size & 1)
        }
        return false
    }

    private static func pngIsAnimated(_ b: [UInt8]) -> Bool {
        var i = 8
        while i + 8 <= b.count {
            let size = Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
            let tag = String(bytes: b[i + 4..<i + 8], encoding: .ascii) ?? ""
            if tag == "acTL" { return true }
            if tag == "IDAT" { return false }
            i += 12 + size
        }
        return false
    }
}

// MARK: - Names

enum EmojiName {
    /// `[a-z0-9_-]{1,32}` — the exact rule `haven_p2p::emoji::valid_name` enforces.
    static func isValid(_ name: String) -> Bool {
        let u = Array(name.utf8)
        guard (1...32).contains(u.count) else { return false }
        return u.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F || $0 == 0x2D }
    }

    /// A valid name guessed from a file name ("Party Parrot.GIF" → "party_parrot").
    static func suggested(fromFilename file: String) -> String {
        let stem = (file as NSString).deletingPathExtension.lowercased()
        var out = ""
        for ch in stem.unicodeScalars {
            if (ch.value >= 0x61 && ch.value <= 0x7A) || (ch.value >= 0x30 && ch.value <= 0x39) || ch == "_" || ch == "-" {
                out.unicodeScalars.append(ch)
            } else if !out.hasSuffix("_") { out.append("_") }
        }
        while out.hasPrefix("_") { out.removeFirst() }
        while out.hasSuffix("_") { out.removeLast() }
        return String(out.prefix(32))
    }

    /// Why a name cannot be used, or nil when it can.
    enum Problem: Equatable { case empty, invalid, taken }
    static func problem(_ name: String, existing: [String]) -> Problem? {
        if name.isEmpty { return .empty }
        if !isValid(name) { return .invalid }
        if existing.contains(name) { return .taken }
        return nil
    }
}

// MARK: - The circle's set

/// One custom emoji, as the core's reducer reports it (`CircleEmojiFfi`).
struct EmojiSetEntry: Equatable, Hashable, Sendable {
    let name: String
    let ref: String            // sealed media ref of the image (`img_<sha256>`)
    let animated: Bool
    let width: Int
    let height: Int
    let bytes: Int
    let author: String
    let token: String          // `:name#ref8:`
    /// nil = this circle's own set; otherwise the id of the relay pack it came from.
    var packId: String? = nil

    var isRelay: Bool { packId != nil }

    /// The first 8 hex digits of the content hash — what pins "which image" inside a token.
    var ref8: String { EmojiToken.ref8(of: ref) ?? "" }
}

// MARK: - Tokens

/// `:name#ref8:` — a custom emoji inside text or as a reaction.
enum EmojiToken {
    /// First 8 hex digits of a ref (`img_ab12…` → `ab12…`), lowercased. Matches Rust's
    /// `custom_reaction`, which takes the first 8 ASCII hex digits of the whole ref string.
    static func ref8(of ref: String) -> String? {
        var out = ""
        for u in ref.unicodeScalars {
            let v = u.value
            let isHex = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x46) || (v >= 0x61 && v <= 0x66)
            if isHex { out.unicodeScalars.append(u); if out.count == 8 { break } }
        }
        return out.count == 8 ? out.lowercased() : nil
    }

    static func make(name: String, ref: String) -> String? {
        guard EmojiName.isValid(name), let r = ref8(of: ref) else { return nil }
        return ":\(name)#\(r):"
    }

    enum Segment: Equatable {
        case text(String)
        case emoji(name: String, ref8: String)
    }

    /// Split text into plain runs and `:name#ref8:` tokens. Anything that isn't a well-formed token
    /// stays text, so a stray colon never eats a message.
    static func segments(_ s: String) -> [Segment] {
        guard s.contains("#") else { return s.isEmpty ? [] : [.text(s)] }
        let chars = Array(s)
        var out: [Segment] = []
        var run = ""
        var i = 0
        while i < chars.count {
            if chars[i] == ":", let (name, r8, end) = token(in: chars, at: i) {
                if !run.isEmpty { out.append(.text(run)); run = "" }
                out.append(.emoji(name: name, ref8: r8))
                i = end
            } else {
                run.append(chars[i]); i += 1
            }
        }
        if !run.isEmpty { out.append(.text(run)) }
        return out
    }

    private static func token(in c: [Character], at start: Int) -> (String, String, Int)? {
        var i = start + 1
        var name = ""
        while i < c.count, name.count <= 32, isNameChar(c[i]) { name.append(c[i]); i += 1 }
        guard (1...32).contains(name.count), i < c.count, c[i] == "#" else { return nil }
        i += 1
        var r8 = ""
        while i < c.count, r8.count < 8, c[i].isHexDigit, c[i].isASCII { r8.append(c[i]); i += 1 }
        guard r8.count == 8, i < c.count, c[i] == ":" else { return nil }
        return (name, r8.lowercased(), i + 1)
    }

    private static func isNameChar(_ ch: Character) -> Bool {
        guard ch.isASCII, let v = ch.asciiValue else { return false }
        return (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x5F || v == 0x2D
    }

    /// `:name:` for every token — the text fallback for notifications, previews and lists.
    static func plain(_ s: String) -> String {
        guard s.contains("#") else { return s }
        return segments(s).map {
            switch $0 {
            case .text(let t): return t
            case .emoji(let n, _): return ":\(n):"
            }
        }.joined()
    }

    /// A body that is only 1–3 tokens (and whitespace) renders "jumbo".
    static func jumboEmoji(_ s: String) -> [Segment]? {
        let segs = segments(s)
        var tokens: [Segment] = []
        for seg in segs {
            switch seg {
            case .emoji: tokens.append(seg)
            case .text(let t): if !t.allSatisfy({ $0.isWhitespace }) { return nil }
            }
        }
        return (1...3).contains(tokens.count) ? tokens : nil
    }

    /// Rewrite the `:name:` the user typed into `:name#ref8:` for every name in `set`. Existing
    /// tokens are left alone; unknown names stay as typed. Scans left to right and consumes the
    /// closing colon so `:a::b:` yields two tokens.
    static func rewriteForSend(_ s: String, set: [EmojiSetEntry]) -> String {
        guard s.contains(":"), !set.isEmpty else { return s }
        var byName: [String: EmojiSetEntry] = [:]
        for e in set { byName[e.name] = e }
        let chars = Array(s)
        var out = ""
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            guard ch == ":" else { out.append(ch); i += 1; continue }
            // An already-formed token passes through untouched.
            if let (_, _, end) = token(in: chars, at: i) { out.append(contentsOf: chars[i..<end]); i = end; continue }
            var j = i + 1
            var name = ""
            while j < chars.count, name.count <= 32, isNameChar(chars[j]) { name.append(chars[j]); j += 1 }
            if j < chars.count, chars[j] == ":", let e = byName[name], !e.token.isEmpty {
                out.append(e.token); i = j + 1
            } else {
                out.append(ch); i += 1
            }
        }
        return out
    }

    /// Which entry does a token point at? The ref8 pins the image; the name is only a hint.
    static func resolve(name: String, ref8: String, in set: [EmojiSetEntry]) -> EmojiSetEntry? {
        set.first { $0.name == name && $0.ref8 == ref8 } ?? set.first { $0.ref8 == ref8 }
    }
}

// MARK: - ':' autocomplete

enum EmojiAutocomplete {
    /// The partial name being typed at the end of `text` (`"hi :par"` → `"par"`), or nil. The colon
    /// must start the text or follow whitespace so times (`12:30`) and URLs never pop suggestions.
    static func activeQuery(in text: String) -> String? {
        guard let colon = text.lastIndex(of: ":") else { return nil }
        let after = text[text.index(after: colon)...]
        guard !after.isEmpty, after.count <= 32,
              after.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-") })
        else { return nil }
        if colon != text.startIndex {
            let before = text[text.index(before: colon)]
            guard before.isWhitespace else { return nil }
        }
        return String(after)
    }

    /// Prefix matches first, then substring matches; capped.
    static func matches(_ query: String, in set: [EmojiSetEntry], limit: Int = 12) -> [EmojiSetEntry] {
        let q = query.lowercased()
        guard !q.isEmpty else { return [] }
        let prefix = set.filter { $0.name.hasPrefix(q) }
        let rest = set.filter { !$0.name.hasPrefix(q) && $0.name.contains(q) }
        return Array((prefix + rest).prefix(limit))
    }

    /// Replace the partial `:par` at the end of `text` with `:name: `.
    static func completing(_ text: String, with name: String) -> String {
        guard let colon = text.lastIndex(of: ":") else { return text }
        return String(text[..<colon]) + ":\(name): "
    }
}

// MARK: - Reactions

/// "Frequently used": what the picker's first row and the one-tap reactions offer.
enum FrequentEmoji {
    static let defaults = ["❤️", "😂", "🎉", "👍", "🔥", "🥹", "😮", "😢", "🙏", "💯"]

    /// Most used first, topped up with the defaults. The counts also hold custom emoji (`:name#ref8:`): one is
    /// offered only where `hasPicture` says it can be drawn. An emoji too new for this device waits for `canDraw`,
    /// and nothing else that would read as code ever is.
    static func rank(_ counts: [String: Int], limit: Int, canDraw: (String) -> Bool = { _ in true },
                     hasPicture: (_ name: String, _ ref8: String) -> Bool) -> [String] {
        var out = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key).filter {
            switch ReactionKind.parse($0) {
            case .unicode(let e)?: return canDraw(e)
            case .custom(let name, let ref8)?: return hasPicture(name, ref8)
            case .gif?, nil: return false
            }
        }
        for d in defaults where !out.contains(d) { out.append(d) }
        return Array(out.prefix(limit))
    }
}

/// The reaction string grammar — `haven_p2p::emoji::parse_reaction`.
enum ReactionKind: Equatable {
    case unicode(String)
    case custom(name: String, ref8: String)
    case gif(ref: String)

    static func parse(_ s: String) -> ReactionKind? {
        guard !s.isEmpty, s.utf8.count <= EmojiLimits.maxReactionBytes,
              !s.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        if s.hasPrefix("gif:") {
            let rest = String(s.dropFirst(4))
            let ok = !rest.isEmpty && rest.utf8.count <= 80 && rest.utf8.allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F || $0 == 0x2D
            }
            return ok ? .gif(ref: rest) : nil
        }
        if s.hasPrefix(":") {
            if case .emoji(let n, let r)? = EmojiToken.segments(s).first, EmojiToken.segments(s).count == 1 {
                return .custom(name: n, ref8: r)
            }
            return nil
        }
        return .unicode(s)
    }

    /// Plain text for a reaction in a notification or activity row: the emoji itself, `:name:` for a
    /// custom emoji, "GIF" for a GIF.
    static func activityText(_ reaction: String?) -> String {
        guard let r = reaction, !r.isEmpty else { return "👍" }
        switch parse(r) {
        case .custom(let n, _)?: return ":\(n):"
        case .gif?: return "GIF"
        default: return r
        }
    }

    static func gifReaction(forRef ref: String) -> String? {
        let s = "gif:\(ref)"
        if case .gif? = parse(s) { return s }
        return nil
    }
}

// MARK: - Motion settings + policy

/// Settings ▸ Motion ▸ Play GIFs.
enum GifPlayMode: Int, CaseIterable, Sendable {
    case automatic = 0, tapToPlay = 1, never = 2
}

/// The system conditions that quiet animation regardless of the setting.
struct MotionContext: Equatable, Sendable {
    var mode: GifPlayMode = .automatic
    var reduceMotion = false
    var lowPower = false
    var lowData = false
}

enum AnimationPolicy {
    enum Effective: Equatable { case autoplay, tapToPlay, never }

    /// "Never" stays never. Automatic becomes tap-to-play under Reduce Motion, Low Power or Low Data.
    static func effective(_ c: MotionContext) -> Effective {
        switch c.mode {
        case .never: return .never
        case .tapToPlay: return .tapToPlay
        case .automatic: return (c.reduceMotion || c.lowPower || c.lowData) ? .tapToPlay : .autoplay
        }
    }

    /// Low Data skips fetching animated frames at all — poster only — unless the person asked to play.
    static func fetchesAnimatedFrames(_ c: MotionContext) -> Bool {
        !(c.lowData && c.mode != .tapToPlay) && c.mode != .never
    }

    /// One pass through the frames.
    static func loopDuration(_ delays: [TimeInterval]) -> TimeInterval { delays.reduce(0, +) }

    /// max(2 loops, 3 s), capped at 6 s.
    static func runDuration(loop: TimeInterval) -> TimeInterval { min(6, max(3, 2 * max(loop, 0))) }

    /// Which frame is on screen `elapsed` seconds into a run, and whether the run is over (rest on
    /// frame 0, the poster).
    static func frame(atElapsed elapsed: TimeInterval, delays: [TimeInterval]) -> (index: Int, finished: Bool) {
        guard delays.count > 1 else { return (0, true) }
        let loop = loopDuration(delays)
        guard loop > 0 else { return (0, true) }
        if elapsed >= runDuration(loop: loop) { return (0, true) }
        var t = elapsed.truncatingRemainder(dividingBy: loop)
        for (i, d) in delays.enumerated() {
            if t < d { return (i, false) }
            t -= d
        }
        return (delays.count - 1, false)
    }
}

/// One image's play/rest bookkeeping. Pure: the view feeds it visibility and time.
///
/// A run starts when the image becomes ≥ 50 % visible (if autoplay is allowed), freezes while it is
/// off screen, and resumes if it comes back within a second. After a longer absence, the next
/// appearance plays a fresh run. A finished run rests on the poster until tapped or re-entered.
struct PlaybackState: Equatable {
    /// Re-entry after at least this long off screen replays.
    static let replayAfterOffscreen: TimeInterval = 1

    private(set) var startedAt: TimeInterval?
    private(set) var held: TimeInterval?        // elapsed, frozen while off screen mid-run
    private(set) var leftAt: TimeInterval?
    private(set) var visible = false
    private(set) var consumed = false           // this visit's run already played to the end

    var isPlaying: Bool { startedAt != nil }

    /// Seconds into the current run, or nil when resting / not started.
    func elapsed(now: TimeInterval) -> TimeInterval? { startedAt.map { now - $0 } }

    /// Visibility crossed the 50 % line. `canAutoplay` is false for tap-to-play / never, or for a
    /// large image that is not the arbiter's pick.
    mutating func visibilityChanged(visible v: Bool, now: TimeInterval, canAutoplay: Bool) {
        guard v != visible else { return }
        visible = v
        if v {
            let away = leftAt.map { now - $0 }
            leftAt = nil
            if let h = held, let a = away, a < Self.replayAfterOffscreen {
                startedAt = now - h; held = nil; return          // quick scroll-away: resume the same run
            }
            held = nil
            if away == nil || (away ?? 0) >= Self.replayAfterOffscreen { consumed = false }
            if canAutoplay && !consumed { startedAt = now }
        } else {
            leftAt = now
            if let s = startedAt { held = now - s }
            startedAt = nil
        }
    }

    /// The arbiter picked this image (or the policy now allows play): start a pending run.
    mutating func grantAutoplay(now: TimeInterval) {
        guard visible, startedAt == nil, held == nil, !consumed else { return }
        startedAt = now
    }

    /// A tap always plays from the start.
    mutating func tapped(now: TimeInterval) { startedAt = now; held = nil; consumed = false }

    /// The view noticed the run is over: rest on the poster.
    mutating func finished() { startedAt = nil; held = nil; consumed = true }

    /// Policy turned autoplay off (setting changed, Low Power on): stop and rest.
    mutating func stop() { startedAt = nil; held = nil; consumed = true }
}

/// "At most one large GIF plays at a time — the most visible one."
enum AnimationArbiter {
    struct Candidate: Equatable {
        let id: String
        let fraction: Double      // visible fraction 0…1
        let wantsToPlay: Bool     // autoplay allowed and a run is pending
    }

    /// Keep `current` while it is still visible and still wants to play; otherwise the most visible
    /// candidate that wants to play (ties → smallest id, so the choice is stable).
    static func winner(current: String?, candidates: [Candidate]) -> String? {
        if let c = current, let cand = candidates.first(where: { $0.id == c }), cand.fraction >= 0.5, cand.wantsToPlay { return c }
        return candidates
            .filter { $0.fraction >= 0.5 && $0.wantsToPlay }
            .sorted { $0.fraction != $1.fraction ? $0.fraction > $1.fraction : $0.id < $1.id }
            .first?.id
    }
}

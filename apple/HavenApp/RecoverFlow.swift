import Foundation

/// Where a better copy can come from.
struct RecoverSource: Equatable, Codable, Sendable {
    enum Place: Equatable, Codable, Sendable {
        /// A larger file Haven still has: re-optimizing took its place in the post, not on the device.
        case haven(String)
        /// In the photo library. `edited: false` = the version from before it was edited there.
        case photos(id: String, edited: Bool)
        /// Picked by hand.
        case file(String)
    }
    var place: Place
    var facts: RecoverMatch.Facts
    /// Posted was only a part of it, from here.
    var start: Double?
}

/// What waits, so that quitting Haven in the middle loses nothing and repeats nothing.
struct RecoverLedger: Codable, Equatable, Sendable {
    struct Made: Codable, Equatable, Sendable {
        var ref: String
        var poster: String?
        var bytes: Int
        /// Haven's own file it was made from.
        var from: String?
    }
    enum Settled: String, Codable, Sendable { case fine, noGain, recovered, left }

    /// Still to do, in this order.
    var queue: [String] = []
    /// Made, and perhaps not in the post yet.
    var made: [String: Made] = [:]
    /// Not offered again.
    var settled: [String: Settled] = [:]
    /// The person has to say whether it is the same one.
    var asking: [String: RecoverSource] = [:]
    /// Smaller copy → what took its place. The smaller one stays until friends have the new one.
    var replaced: [String: String] = [:]

    /// The compression settings that "a new copy would look no better" was found with.
    var settings = ""

    init() {}

    /// With other settings a new copy may well look better: ask again.
    mutating func use(settings now: String) {
        guard settings != now else { return }
        settings = now
        settled = settled.filter { $0.value != .noGain }
    }

    static let limit = 2000
    mutating func trim() {
        if settled.count > Self.limit { settled = Dictionary(uniqueKeysWithValues: settled.shuffled().prefix(Self.limit / 2).map { ($0.key, $0.value) }) }
        if replaced.count > Self.limit { replaced = Dictionary(uniqueKeysWithValues: replaced.shuffled().prefix(Self.limit / 2).map { ($0.key, $0.value) }) }
    }

    /// Files no clean-up may take: what was made and is not in a post yet, and the smaller copies whose replacement friends
    /// can't fetch yet (`waiting`: the new files that friends still wait for).
    func neededFiles(waiting: Set<String>) -> Set<String> {
        var out = Set<String>()
        for m in made.values { out.insert(m.ref); if let p = m.poster { out.insert(p) } }
        for (old, new) in replaced where waiting.contains(new) { out.insert(old) }
        return out
    }
}

/// One photo or video, from looking for its original to the post showing the better copy. The order of the steps is what
/// keeps it safe, so it stands here without Photos, the encoder or the feed, and the tests can break it off anywhere.
@MainActor
struct RecoverFlow {
    enum Wait: Equatable, Sendable { case cloud, wifi, space, interrupted }
    enum Lookup: Equatable, Sendable {
        case found(RecoverSource), maybe(RecoverSource)
        case nothing
        /// Haven may not look into the library.
        case noAccess
        case later(Wait)
    }
    enum File: Equatable, Sendable { case here(URL), gone, later(Wait) }
    enum Encoded: Equatable, Sendable { case made(RecoverLedger.Made), failed, interrupted }
    enum Result: Equatable, Sendable {
        case better(from: Int, to: Int)
        /// It already looks like the original.
        case fine
        /// A new copy would not look better.
        case noGain
        /// No original: the post stays as it is.
        case gone
        case noAccess
        /// The posted file isn't on this device.
        case notHere
        case ask(RecoverSource)
        case later(Wait)
        case failed
        /// No post of mine shows it any more.
        case unused

        /// For the log: without naming anything in the photo library.
        var name: String {
            switch self {
            case .better(let from, let to): "better (\(from) → \(to) bytes)"
            case .fine: "fine as it is"
            case .noGain: "no better copy possible"
            case .gone: "no original"
            case .noAccess: "no access to Photos"
            case .notHere: "not on this device"
            case .ask: "asking"
            case .later(let why): "later (\(why))"
            case .failed: "failed"
            case .unused: "in no post any more"
            }
        }
    }
    struct Posted: Equatable, Sendable { var facts: RecoverMatch.Facts; var bytes: Int }

    var posted: (_ ref: String) async -> Posted?
    /// The best larger copy Haven still has, compared and found to be the same.
    var own: (_ ref: String, _ posted: Posted) async -> RecoverSource?
    var photos: (_ ref: String, _ posted: Posted) async -> Lookup
    var open: (_ source: RecoverSource, _ posted: Posted) async -> File
    /// How much detail `copy` still has next to the original.
    var detail: (_ copy: String, _ original: URL) async -> Double?
    var encode: (_ original: URL, _ ref: String, _ source: RecoverSource) async -> Encoded
    /// Throw away a copy that is not used.
    var discard: (_ made: RecoverLedger.Made) -> Void
    var has: (_ ref: String) -> Bool
    /// Put it in every post of mine that shows the old one. Answers how many posts show the new one afterwards, also when
    /// an earlier start got that far. nil = could not be done now.
    var apply: (_ old: String, _ made: RecoverLedger.Made) async -> Int?
    var load: () -> RecoverLedger
    var change: (@MainActor (inout RecoverLedger) -> Void) -> Void

    /// `approved`: the person said that this is the one, or picked it.
    func recover(_ ref: String, approved: RecoverSource? = nil) async -> Result {
        // Made before Haven was closed: only the last step is left.
        if let made = load().made[ref] {
            if has(made.ref) { return await finish(ref, made, oldBytes: await posted(ref)?.bytes ?? 0) }
            change { $0.made[ref] = nil }
        }
        guard let now = await posted(ref) else { return .notHere }

        let source: RecoverSource
        if let approved {
            source = approved
        } else {
            let mine = await own(ref, now)
            if let mine, RecoverMatch.isPlenty(mine.facts) {
                source = mine
            } else {
                let found = await photos(ref, now)
                switch (found, mine) {
                case (.found(let theirs), let mine?): source = RecoverMatch.better(theirs.facts, than: mine.facts) ? theirs : mine
                case (.found(let theirs), nil): source = theirs
                case (_, let mine?): source = mine
                case (.maybe(let theirs), nil):
                    change { $0.asking[ref] = theirs }
                    return .ask(theirs)
                case (.nothing, nil): return .gone
                case (.noAccess, nil): return .noAccess
                case (.later(let why), nil): return .later(why)
                }
            }
        }

        let original: URL
        switch await open(source, now) {
        case .here(let url): original = url
        case .gone: return .gone
        case .later(let why): return .later(why)
        }
        defer { if original.lastPathComponent.hasPrefix(Self.scratch) { try? FileManager.default.removeItem(at: original) } }

        let before = await detail(ref, original)
        if RecoverMatch.isFine(before) { return settle(ref, .fine, .fine) }

        let made: RecoverLedger.Made
        switch await encode(original, ref, source) {
        case .made(let m): made = m
        case .failed: return .failed
        case .interrupted: return .later(.interrupted)
        }
        guard made.ref != ref else { return settle(ref, .noGain, .noGain) }
        let after = await detail(made.ref, original)
        guard RecoverMatch.isWorthIt(old: before, new: after, oldBytes: now.bytes, newBytes: made.bytes) else {
            discard(made)
            return settle(ref, .noGain, .noGain)
        }
        change { $0.made[ref] = made }          // before the post is touched: from here on nothing is made twice
        return await finish(ref, made, oldBytes: now.bytes)
    }

    nonisolated static let scratch = "recover_"

    private func finish(_ ref: String, _ made: RecoverLedger.Made, oldBytes: Int) async -> Result {
        guard let posts = await apply(ref, made) else { return .later(.interrupted) }
        change {
            $0.made[ref] = nil
            $0.asking[ref] = nil
            if posts > 0 {
                $0.settled[ref] = .recovered
                $0.settled[made.ref] = .recovered
                $0.replaced[ref] = made.ref
            }
        }
        guard posts > 0 else { return .unused }   // taken back, or edited, meanwhile
        return .better(from: oldBytes, to: made.bytes)
    }

    private func settle(_ ref: String, _ how: RecoverLedger.Settled, _ result: Result) -> Result {
        change { $0.settled[ref] = how; $0.asking[ref] = nil }
        return result
    }
}

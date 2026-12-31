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
        /// The photo library item it was made from, so that the original is found at once the next time.
        var asset: String? = nil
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

    /// Copies that came out far too large and have been replaced: deleted once nobody waits for them. (Optional: older
    /// ledgers don't have it.)
    var spent: [String]? = nil
    /// "Use the new one anyway": made from this, and not weighed against the old one.
    var insisted: [String: RecoverSource]? = nil
    /// No original was found, and in which photos and videos it was looked for (`RecoverSearch.signature`).
    var searched: [String: String]? = nil

    /// The compression settings that "a new copy would look no better" was found with.
    var settings = ""

    init() {}

    /// With other settings a new copy may well look better: ask again. Before animated pictures were kept moving, one that
    /// had become a still was settled as fine, since its first frame is.
    mutating func use(settings now: String) {
        guard settings != now else { return }
        let stills = now.contains(Self.moving) && !settings.contains(Self.moving)
        settings = now
        settled = settled.filter { $0.value != .noGain && !(stills && $0.value == .fine && $0.key.hasPrefix("img_")) }
    }
    static let moving = "moving"

    static let limit = 2000
    mutating func trim() {
        if settled.count > Self.limit { settled = Dictionary(uniqueKeysWithValues: settled.shuffled().prefix(Self.limit / 2).map { ($0.key, $0.value) }) }
        if let s = searched, s.count > Self.limit { searched = Dictionary(uniqueKeysWithValues: s.shuffled().prefix(Self.limit / 2).map { ($0.key, $0.value) }) }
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

    /// `large` came out far too large and `right` has taken its place in the posts.
    mutating func corrected(_ large: String, _ right: String) {
        for (old, new) in replaced where new == large { replaced[old] = right }
        replaced[large] = right
        settled[large] = .recovered
        settled[right] = .recovered
        spent = (spent ?? []).filter { $0 != large } + [large]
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
        /// An earlier recovered copy was far too large: a right one took its place.
        case corrected(from: Int, to: Int)
        /// The new copy came out larger than a video of this length may be. It is thrown away.
        case tooLarge
        /// It already looks like the original.
        case fine
        /// A new copy would not look better, and why.
        case noGain(NoGain)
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
            case .corrected(let from, let to): "a right-sized copy for one that was too large (\(from) → \(to) bytes)"
            case .tooLarge: "came out too large"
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
    /// A new copy was made and is not used.
    struct NoGain: Equatable, Sendable {
        /// nil: could not be compared with the original.
        var old: RecoverMatch.Kept?, new: RecoverMatch.Kept?
        var oldBytes: Int, newBytes: Int
        /// Compressing the original again gave the very same file.
        var identical = false
        var source: RecoverSource
        var compared: Bool { old != nil && new != nil }
    }
    struct Posted: Equatable, Sendable { var facts: RecoverMatch.Facts; var bytes: Int }

    var posted: (_ ref: String) async -> Posted?
    /// The best larger copy Haven still has, compared and found to be the same.
    var own: (_ ref: String, _ posted: Posted) async -> RecoverSource?
    var photos: (_ ref: String, _ posted: Posted) async -> Lookup
    var open: (_ source: RecoverSource, _ posted: Posted) async -> File
    /// How much detail `copy` still has next to the original.
    var detail: (_ copy: String, _ original: URL) async -> RecoverMatch.Kept?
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
            if has(made.ref), let new = await posted(made.ref), RecoverMatch.isWithinLimit(new.facts, bytes: new.bytes) {
                let old = await posted(ref)
                return await finish(ref, made, old: old, corrects: isTooLarge(ref, old))
            }
            if has(made.ref) { discard(made) }
            change { $0.made[ref] = nil }
        }
        guard let now = await posted(ref) else { return .notHere }
        if isTooLarge(ref, now) { return await correct(ref, now) }

        let source: RecoverSource
        let insists = load().insisted?[ref]
        if let approved = insists ?? approved {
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

        // What was posted stands still and its original moves: then only that counts, and not how sharp the first frame is.
        let wakes = source.facts.moves == true && now.facts.moves != true && !now.facts.video
        let before = await detail(ref, original)
        if insists == nil, !wakes, RecoverMatch.isFine(before) { return settle(ref, .fine, .fine) }

        var made: RecoverLedger.Made
        switch await encode(original, ref, source) {
        case .made(let m): made = m
        case .failed: return .failed
        case .interrupted: return .later(.interrupted)
        }
        // Whatever the encoder says: what everyone has to load is measured here, on the file itself.
        if await !isRightSize(made) {
            let smaller = await again(made, ref)
            if made.ref != ref {
                if smaller?.poster == made.poster { made.poster = nil }      // the same picture: it is used
                discard(made)
            }
            guard let smaller else { return .tooLarge }
            made = smaller
        }
        guard made.ref != ref else {
            return settle(ref, .noGain, .noGain(.init(old: before, new: before, oldBytes: now.bytes, newBytes: now.bytes, identical: true, source: source)))
        }
        let after = await detail(made.ref, original)
        let awake = wakes ? await posted(made.ref)?.facts.moves == true : false
        guard insists != nil || awake || RecoverMatch.isWorthIt(old: before, new: after, oldBytes: now.bytes, newBytes: made.bytes) else {
            discard(made)
            let why = NoGain(old: before, new: after, oldBytes: now.bytes, newBytes: made.bytes, source: source)
            guard why.compared else { return .noGain(why) }       // not settled: next time they may be readable
            return settle(ref, .noGain, .noGain(why))
        }
        change { $0.made[ref] = made }          // before the post is touched: from here on nothing is made twice
        return await finish(ref, made, old: now, corrects: false)
    }

    /// One that came out too large, compressed once more: it is an ordinary file now, whatever was special about the
    /// camera's. nil: that is no use either.
    private func again(_ large: RecoverLedger.Made, _ ref: String) async -> RecoverLedger.Made? {
        guard large.ref != ref, let size = await posted(large.ref) else { return nil }
        let source = RecoverSource(place: .haven(large.ref), facts: size.facts, start: nil)
        guard case .here(let url) = await open(source, size), case .made(var made) = await encode(url, ref, source),
              made.ref != large.ref else { return nil }
        guard await isRightSize(made) else {
            if made.ref != ref { discard(made) }
            return nil
        }
        made.from = large.from
        made.asset = large.asset
        return made
    }

    private func isRightSize(_ made: RecoverLedger.Made) async -> Bool {
        guard let new = await posted(made.ref) else { return false }
        return RecoverMatch.isWithinLimit(new.facts, bytes: new.bytes)
    }

    /// A copy this made earlier, over the limit for its length: an encoder that didn't keep to its size (Dec 30, 2026).
    private func isTooLarge(_ ref: String, _ now: Posted?) -> Bool {
        guard let now, load().replaced.values.contains(ref) else { return false }
        return !RecoverMatch.isWithinLimit(now.facts, bytes: now.bytes)
    }

    /// Put a right-sized copy in its place. Made from the large one: at several times the bits it can't be told from the
    /// original, it is on this device, and nothing has to be found or downloaded again.
    private func correct(_ ref: String, _ now: Posted) async -> Result {
        let source = RecoverSource(place: .haven(ref), facts: now.facts, start: nil)
        let original: URL
        switch await open(source, now) {
        case .here(let url): original = url
        case .gone: return .notHere
        case .later(let why): return .later(why)
        }
        var made: RecoverLedger.Made
        switch await encode(original, ref, source) {
        case .made(let m): made = m
        case .failed: return .failed
        case .interrupted: return .later(.interrupted)
        }
        guard made.ref != ref else { return .tooLarge }
        if await !isRightSize(made) {
            let smaller = await again(made, ref)
            if smaller?.poster == made.poster { made.poster = nil }
            discard(made)
            guard let smaller else { return .tooLarge }
            made = smaller
        }
        made.from = nil          // the large one is not a file to keep
        change { $0.made[ref] = made }
        return await finish(ref, made, old: now, corrects: true)
    }

    nonisolated static let scratch = "recover_"

    private func finish(_ ref: String, _ made: RecoverLedger.Made, old: Posted?, corrects: Bool) async -> Result {
        guard let posts = await apply(ref, made) else { return .later(.interrupted) }
        change {
            $0.made[ref] = nil
            $0.asking[ref] = nil
            $0.insisted?[ref] = nil
            if posts > 0, corrects {
                $0.corrected(ref, made.ref)
            } else if posts > 0 {
                $0.settled[ref] = .recovered
                $0.settled[made.ref] = .recovered
                $0.replaced[ref] = made.ref
            }
        }
        guard posts > 0 else { return .unused }   // taken back, or edited, meanwhile
        return corrects ? .corrected(from: old?.bytes ?? 0, to: made.bytes) : .better(from: old?.bytes ?? 0, to: made.bytes)
    }

    private func settle(_ ref: String, _ how: RecoverLedger.Settled, _ result: Result) -> Result {
        change { $0.settled[ref] = how; $0.asking[ref] = nil }
        return result
    }
}

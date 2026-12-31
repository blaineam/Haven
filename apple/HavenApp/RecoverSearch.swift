import Foundation

/// Looking for an original in the photo library without going on for ever. Foundation only, so the rules are tested without
/// a phone.
///
/// A post whose original is gone used to be compared with up to nine videos, four of them longer ones that were read
/// frame by frame from one end to the other, each with its own bar and the largest first (Dec 30, 2026).
/// Now there is one search with one limit, and a longer video is only sampled.
enum RecoverSearch {
    /// Seconds one search may compare. A video of the same length is recognised by fourteen pictures and a trimmed one by a
    /// few dozen, a matter of a second to a few; downloading a likely original from iCloud doesn't count.
    static let limit = 10.0
    /// Originals that may be downloaded for one post: it has to look like one already.
    static let mostDownloads = 2
    /// How alike the still in Photos has to be before a longer video is downloaded to look for the post inside it.
    static let worthDownload = 0.7

    /// The time a search has used, without the waits for iCloud.
    struct Clock: Sendable {
        private(set) var limit: Double
        private var began: Double, paused = 0.0
        private var pausedAt: Double?
        init(limit: Double, now: Double) { self.limit = limit; began = now }
        mutating func pause(now: Double) { if pausedAt == nil { pausedAt = now } }
        mutating func goOn(now: Double) { if let p = pausedAt { paused += now - p; pausedAt = nil } }
        func used(now: Double) -> Double { (pausedAt ?? now) - began - paused }
        func isOver(now: Double) -> Bool { used(now: now) >= limit }
        /// For the one bar of the whole search.
        func fraction(now: Double) -> Double { limit > 0 && limit.isFinite ? min(1, max(0, used(now: now) / limit)) : 0 }
        /// The moment at which it is over if nothing pauses it.
        func end(now: Double) -> Double { now + limit - used(now: now) }
    }

    // MARK: which first

    /// Videos of the same length, the ones whose still looks most like the first picture of the post in front. Those that look
    /// like something else are left to the end. `all`: by `RecoverMatch.order`, which stays the order among equals.
    static func sameLength(_ all: [RecoverMatch.Candidate], posted: RecoverMatch.Facts, stills: [String: Double])
        -> (likely: [RecoverMatch.Candidate], unlikely: [RecoverMatch.Candidate]) {
        let same = all.filter { RecoverMatch.sameLength(posted.seconds, $0.facts.seconds) && mayHaveMore($0.facts, than: posted) }
        func tier(_ c: RecoverMatch.Candidate) -> Int { stills[c.id].map { $0 >= 0.9 ? 0 : ($0 >= 0.5 ? 1 : 3) } ?? 1 }
        let sorted = same.enumerated().sorted { (tier($0.element), $0.offset) < (tier($1.element), $1.offset) }.map(\.element)
        return (sorted.filter { tier($0) < 3 }, sorted.filter { tier($0) == 3 })
    }

    /// Longer videos the post may be a part of: looking alike first, then taken closest before the post, and of one day the
    /// shorter ones first, since those are through sooner.
    static func longer(_ all: [RecoverMatch.Candidate], posted: RecoverMatch.Facts, postedAt: Date, stills: [String: Double]) -> [RecoverMatch.Candidate] {
        func key(_ c: RecoverMatch.Candidate) -> (Int, Double, Double) {
            var days = 100_000.0
            if let d = c.created {
                let before = postedAt.timeIntervalSince(d) / 86_400
                days = before >= -1 ? abs(before).rounded(.down) : 1000 + abs(before)
            }
            return ((stills[c.id] ?? 0) >= worthDownload ? 0 : 1, days, c.facts.seconds)
        }
        return all.filter { RecoverMatch.couldContain($0.facts.seconds, posted.seconds) && mayHaveMore($0.facts, than: posted) }.sorted { key($0) < key($1) }
    }

    /// A smaller picture than the posted one can't be its original. (The rate is only known once the file is there.)
    static func mayHaveMore(_ c: RecoverMatch.Facts, than posted: RecoverMatch.Facts) -> Bool {
        c.moves ?? false && !(posted.moves ?? false) || c.longest == 0 || Double(c.longest) >= Double(posted.longest) * 0.98
    }

    // MARK: a post inside a longer video

    /// The part of the post that is looked for: all of a short one, twelve seconds from the middle of a longer one.
    static func window(_ seconds: Double) -> (from: Double, length: Double) {
        let length = min(12, max(0, seconds))
        return ((seconds - length) / 2, length)
    }
    /// How far apart the longer video is sampled: four to five pictures fall inside the part that is looked for.
    static func step(_ length: Double) -> Double { min(3, max(0.25, length / 4.5)) }

    struct Key: Equatable, Sendable { var at: Double; var look: RecoverMatch.Look }

    /// Where in the longer video the post begins, in seconds. `window`: the part of the post from `from` on, `fps` pictures a
    /// second. `keys`: samples of the longer video, wherever its decoder could stop cheaply. The best place first and up to
    /// two others, since a view in which little moves looks much the same everywhere. Empty: it isn't in there.
    static func places(window: [RecoverMatch.Look], fps: Double, from: Double, seconds: Double, keys: [Key], whole: Double) -> [Double] {
        guard fps > 0, window.count >= 3, keys.count >= 3, whole >= seconds else { return [] }
        let mine = window.map { Small($0) }, theirs = keys.map { Small($0.look) }
        let length = Double(window.count) / fps
        var all: [(score: Double, start: Double)] = []
        var first = 0
        // `s`: where in the longer video the window begins.
        for i in 0...max(0, Int(((whole - seconds) * fps).rounded(.up))) {
            let s = from + Double(i) / fps
            while first < keys.count, keys[first].at < s - 0.5 / fps { first += 1 }
            var sum = 0.0, n = 0, k = first
            while k < keys.count, keys[k].at < s + length {
                let j = Int(((keys[k].at - s) * fps).rounded())
                if j >= 0, j < mine.count, let v = mine[j].likeness(theirs[k]) {
                    sum += v; n += 1
                    if n == 1, v < 0.3 { break }          // nowhere near
                }
                k += 1
            }
            if n >= 3, sum / Double(n) >= RecoverMatch.maybeMiddle { all.append((sum / Double(n), max(0, s - from))) }
        }
        var out: [Double] = []
        for a in all.sorted(by: { $0.score > $1.score }) where out.allSatisfy({ abs($0 - a.start) > 1 }) {
            out.append(a.start)
            if out.count == 3 { break }
        }
        return out
    }

    /// A look at half its size, made ready so that comparing two is one multiplication per point.
    private struct Small {
        let v: [Float]           // empty: all of one shade
        init(_ l: RecoverMatch.Look) {
            let n = RecoverMatch.Look.side, h = n / 2
            guard l.grey.count == n * n else { v = []; return }
            var out = [Float](repeating: 0, count: h * h)
            for y in 0..<h { for x in 0..<h {
                let p = 2 * y * n + 2 * x
                out[y * h + x] = Float(Int(l.grey[p]) + Int(l.grey[p + 1]) + Int(l.grey[p + n]) + Int(l.grey[p + n + 1])) / 4
            } }
            let mean = out.reduce(0, +) / Float(out.count)
            var square: Float = 0
            for i in out.indices { out[i] -= mean; square += out[i] * out[i] }
            guard square / Float(out.count) > 4 else { v = []; return }
            let size = square.squareRoot()
            v = out.map { $0 / size }
        }
        func likeness(_ o: Small) -> Double? {
            guard !v.isEmpty, v.count == o.v.count else { return nil }
            var sum: Float = 0
            for i in v.indices { sum += v[i] * o.v[i] }
            return Double(sum)
        }
    }

    // MARK: not again

    /// Says which videos or photos of the library a post was compared with. As long as it is the same, looking again finds
    /// nothing either. The same after a restart, which Swift's own hash is not.
    /// The 1 in front: a search that finds more than this one gets another number.
    static func signature(_ all: [RecoverMatch.Candidate]) -> String {
        var h: UInt64 = 14_695_981_039_346_656_037
        for line in all.map({ "\($0.id) \(Int($0.facts.seconds * 10)) \($0.facts.longest)\($0.facts.moves ?? false ? " moving" : "")" }).sorted() {
            for b in line.utf8 { h = (h ^ UInt64(b)) &* 1_099_511_628_211 }
            h = (h ^ 10) &* 1_099_511_628_211
        }
        return "1-\(all.count)-\(String(h, radix: 36))"
    }
}

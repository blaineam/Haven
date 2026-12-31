import Foundation

/// "Recover details": telling whether a photo or video in the photo library is the original of one that was posted, and
/// whether a new copy made from it really looks better.
///
/// What was posted carries nothing that says where it came from: location, date and camera are removed before
/// anything is shared. So the length and shape narrow the library down, and then the pictures themselves are compared.
/// Foundation only, so every rule here is tested without a phone.
///
/// The limits below were set on night, daylight and hand-held clips at 0.6 to 12 Mbit/s. The right clip scored 0.94 or
/// more in every frame, however blocky; the same clip a second off dropped below 0.9, and another clip scored
/// below 0.3.
enum RecoverMatch {

    // MARK: what is known about a file

    struct Facts: Equatable, Codable, Sendable {
        var video: Bool
        var seconds: Double = 0
        var width: Int
        var height: Int
        /// Bits per second over the whole file, or all the bits of a photo; 0 when unknown.
        var bitrate = 0
        var longest: Int { max(width, height) }
    }

    /// One moment of a video, or a photo: a small grey picture to compare what is in it, and an even smaller one in
    /// colour to notice a filter.
    struct Look: Equatable, Sendable {
        static let side = 48, colourSide = 8
        var grey: [UInt8]                 // side * side, row by row
        var colour: [UInt8] = []          // colourSide * colourSide * 3; empty = not known

        /// Turned clockwise in quarter turns: a video's frames lie on their side until the player turns them.
        func turned(_ quarters: Int) -> Look {
            let q = ((quarters % 4) + 4) % 4, n = Look.side
            guard q > 0, grey.count == n * n else { return self }
            var out = self
            for y in 0..<n { for x in 0..<n {
                let from: Int
                switch q {
                case 1: from = (n - 1 - x) * n + y
                case 2: from = (n - 1 - y) * n + (n - 1 - x)
                default: from = x * n + (n - 1 - y)
                }
                out.grey[y * n + x] = grey[from]
            } }
            out.colour = []
            return out
        }
    }

    // MARK: narrowing the library down

    /// Rounding a size down to even numbers moves the shape a little. The size may be given lying on its side.
    static func sameShape(_ a: Facts, _ b: Facts) -> Bool {
        guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return true }   // unknown rules nothing out
        let x = Double(a.width) / Double(a.height), y = Double(b.width) / Double(b.height)
        return abs(x / y - 1) <= 0.03 || abs(x * y - 1) <= 0.03
    }

    /// Compressing keeps the length to within a frame or the end of the sound.
    static func lengthSlack(_ seconds: Double) -> Double { max(0.25, seconds * 0.005) }
    static func sameLength(_ a: Double, _ b: Double) -> Bool { a > 0 && b > 0 && abs(a - b) <= lengthSlack(a) }
    /// Could the posted clip have been cut out of this one?
    static func couldContain(_ whole: Double, _ part: Double) -> Bool { part > 0 && whole > part + lengthSlack(part) }

    struct Candidate: Equatable, Sendable {
        var id: String
        var facts: Facts
        var created: Date?
    }

    /// Which to look at first: the same length, then the most detail (Haven can save its own small copies to Photos, and
    /// the camera's file must win over those), then taken closest before the post.
    static func order(_ all: [Candidate], for posted: Facts, postedAt: Date) -> [Candidate] {
        func distance(_ c: Candidate) -> Double {
            guard let d = c.created else { return .greatestFiniteMagnitude }
            let before = postedAt.timeIntervalSince(d)
            return before >= -86_400 ? abs(before) : abs(before) * 1000   // taken after it was posted: not likely
        }
        return all.filter { $0.facts.video == posted.video && sameShape($0.facts, posted) }.sorted { a, b in
            if posted.video {
                let x = sameLength(posted.seconds, a.facts.seconds), y = sameLength(posted.seconds, b.facts.seconds)
                if x != y { return x }
            }
            if a.facts.longest != b.facts.longest, posted.video { return a.facts.longest > b.facts.longest }
            return distance(a) < distance(b)
        }
    }

    /// Is this file worth starting from at all? A copy as small as the posted one has nothing to give back.
    static func hasMore(_ source: Facts, than posted: Facts) -> Bool {
        if source.longest > Int(Double(posted.longest) * 1.05) { return true }
        guard source.longest >= Int(Double(posted.longest) * 0.98) else { return false }
        if source.bitrate == 0 || posted.bitrate == 0 { return !source.video }
        return Double(source.bitrate) >= Double(posted.bitrate) * 1.4
    }

    /// Of two files with the same content, the one to start from. Past 1920 pixels nothing is gained: that is what is sent.
    static func better(_ a: Facts, than b: Facts) -> Bool {
        let x = min(a.longest, 1920), y = min(b.longest, 1920)
        if x != y { return x > y }
        return a.bitrate > b.bitrate
    }
    /// A copy this good needs no original from the photo library (no permission, no download from iCloud).
    static func isPlenty(_ f: Facts) -> Bool { f.video && f.longest >= 1900 && f.bitrate >= 12_000_000 }

    // MARK: the pictures

    /// How alike two small pictures are, −1…1, whatever their brightness and contrast. nil when one is all one shade.
    static func likeness(_ a: Look, _ b: Look) -> Double? {
        let n = a.grey.count
        guard n > 0, n == b.grey.count else { return nil }
        var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
        for i in 0..<n {
            let x = Double(a.grey[i]), y = Double(b.grey[i])
            sa += x; sb += y; saa += x * x; sbb += y * y; sab += x * y
        }
        let c = Double(n), va = saa / c - (sa / c) * (sa / c), vb = sbb / c - (sb / c) * (sb / c)
        guard va > 4, vb > 4 else { return nil }
        return (sab / c - sa / c * sb / c) / (va * vb).squareRoot()
    }

    /// What moves, compared alone: two takes of the same view from a tripod differ in nothing else. nil when hardly
    /// anything moves.
    static func motionLikeness(_ a: [Look], _ b: [Look]) -> Double? {
        guard a.count == b.count, a.count >= 3, let n = a.first?.grey.count, n > 0,
              a.allSatisfy({ $0.grey.count == n }), b.allSatisfy({ $0.grey.count == n }) else { return nil }
        let k = Double(a.count)
        var aa = 0.0, bb = 0.0, ab = 0.0
        for i in 0..<n {
            var ma = 0.0, mb = 0.0
            for j in 0..<a.count { ma += Double(a[j].grey[i]); mb += Double(b[j].grey[i]) }
            ma /= k; mb /= k
            for j in 0..<a.count {
                let x = Double(a[j].grey[i]) - ma, y = Double(b[j].grey[i]) - mb
                aa += x * x; bb += y * y; ab += x * y
            }
        }
        let count = Double(n) * k
        guard aa / count > 6, bb / count > 1 else { return nil }
        return ab / (aa * bb).squareRoot()
    }

    /// Mean difference in colour, 0…255. nil when not known.
    static func colourGap(_ a: Look, _ b: Look) -> Double? {
        guard !a.colour.isEmpty, a.colour.count == b.colour.count else { return nil }
        var sum = 0
        for i in 0..<a.colour.count { sum += abs(Int(a.colour[i]) - Int(b.colour[i])) }
        return Double(sum) / Double(a.colour.count)
    }

    enum Verdict: Equatable, Sendable {
        case same
        /// Probably, but only the person can tell.
        case unsure
        case different
    }

    static let sameFloor = 0.85, sameMiddle = 0.93, maybeMiddle = 0.75, filterGap = 18.0
    /// Two shots of one burst look alike at this size, so a single photo has to agree more.
    static let photoSame = 0.985, photoMaybe = 0.93

    /// `posted` and `found`: the same moments of both, nil where one could not be read.
    static func judge(posted: [Look?], found: [Look?], video: Bool) -> Verdict {
        let pairs = zip(posted, found).compactMap { p, f in p.flatMap { p in f.map { (p, $0) } } }
        let scores = pairs.compactMap { likeness($0.0, $0.1) }.sorted()
        guard let worst = scores.first else { return pairs.isEmpty ? .unsure : .different }
        let middle = scores[scores.count / 2]
        var verdict: Verdict
        if video {
            verdict = middle < maybeMiddle ? .different : (middle >= sameMiddle && worst >= sameFloor ? .same : .unsure)
            if scores.count < 3, verdict == .same { verdict = .unsure }   // black, or hardly anything could be read
            if verdict == .same, let motion = motionLikeness(pairs.map(\.0), pairs.map(\.1)), motion < 0.6 { verdict = .unsure }
        } else {
            verdict = middle < photoMaybe ? .different : (middle >= photoSame ? .same : .unsure)
        }
        // A filter was put on it in Haven: the original would take that away again.
        let gaps = pairs.compactMap { colourGap($0.0, $0.1) }
        if verdict == .same, !gaps.isEmpty, gaps.reduce(0, +) / Double(gaps.count) > filterGap { verdict = .unsure }
        return verdict
    }

    /// The moments to compare, spread over the clip and set on whole frames of the copy (30 a second at most).
    static func moments(_ seconds: Double, count: Int = 7) -> [Double] {
        guard seconds.isFinite, seconds > 0 else { return [0] }
        return (0..<count).map { (i: Int) -> Double in
            let t = seconds * (Double(i) + 0.5) / Double(count)
            return (t * 30).rounded(.down) / 30 + 0.003
        }
    }

    /// Where in a longer video the posted part begins. `strip`: the longer video, `fps` pictures a second.
    /// `at`: the moments of `posted`. nil when it is nowhere in there.
    static func place(posted: [Look?], at: [Double], in strip: [Look], fps: Double, seconds: Double) -> Double? {
        let have = zip(posted, at).compactMap { p, t in p.map { ($0, t) } }
        guard have.count >= 3, fps > 0, !strip.isEmpty else { return nil }
        let last = Int(((Double(strip.count) / fps) - seconds) * fps)
        guard last >= 0 else { return nil }
        var best = (score: 0.0, start: -1)
        for start in 0...last {
            var sum = 0.0, n = 0
            for (i, (look, t)) in have.enumerated() {
                let k = start + Int((t * fps).rounded())
                guard k < strip.count else { continue }
                if let s = likeness(look, strip[k]) { sum += s; n += 1 }
                if i == 1, n > 0, sum / Double(n) < 0.3 { break }     // nowhere near
            }
            guard n >= 3 else { continue }
            let score = sum / Double(n)
            if score > best.score { best = (score, start) }
        }
        return best.start >= 0 && best.score >= maybeMiddle ? Double(best.start) / fps : nil
    }

    // MARK: is it really better?

    /// How much of the original's fine detail a copy still has, 0…1, over 8 by 8 squares (the size blocky
    /// compression works in). 0.99 can't be told from the original; clips with visible blocks scored 0.8 to 0.95.
    static func detail(original a: [UInt8], copy b: [UInt8], width: Int, height: Int) -> Double? {
        let n = 8
        guard width >= n, height >= n, a.count == width * height, b.count == a.count else { return nil }
        var total = 0.0, squares = 0
        for by in 0..<(height / n) { for bx in 0..<(width / n) {
            var sa = 0, sb = 0, saa = 0, sbb = 0, sab = 0
            for y in 0..<n {
                let row = (by * n + y) * width + bx * n
                for x in 0..<n {
                    let p = Int(a[row + x]), q = Int(b[row + x])
                    sa += p; sb += q; saa += p * p; sbb += q * q; sab += p * q
                }
            }
            let c = Double(n * n), ma = Double(sa) / c, mb = Double(sb) / c
            let va = Double(saa) / c - ma * ma, vb = Double(sbb) / c - mb * mb, cov = Double(sab) / c - ma * mb
            total += (2 * cov + 58.5) / (va + vb + 58.5)
            squares += 1
        } }
        return total / Double(squares)
    }

    /// How much detail a copy has kept over all the moments that were looked at, and in the worst third of them: a long video
    /// can be fine for the most part and all blocks where it moves fast.
    struct Kept: Equatable, Sendable {
        var mean: Double, worst: Double
        init(mean: Double, worst: Double) { self.mean = mean; self.worst = worst }
        init?(_ moments: [Double]) {
            guard !moments.isEmpty else { return nil }
            let low = moments.sorted().prefix(max(1, moments.count / 3))
            mean = moments.reduce(0, +) / Double(moments.count)
            worst = low.reduce(0, +) / Double(low.count)
        }
    }

    /// Nothing worth recovering.
    static let fineDetail = 0.985, fineWorst = 0.965
    static func isFine(_ kept: Kept?) -> Bool { kept.map { $0.mean >= fineDetail && $0.worst >= fineWorst } ?? false }

    /// The new copy goes out only when it has clearly more detail, overall or where the old one was at its worst: everyone
    /// loads it again. Where the two could not be compared, the one that was given clearly more is taken.
    static func isWorthIt(old: Kept?, new: Kept?, oldBytes: Int, newBytes: Int) -> Bool {
        guard let old, let new else { return Double(newBytes) >= Double(oldBytes) * 1.3 }
        func won(_ a: Double, _ b: Double) -> Bool { b > a && (1 - b) <= (1 - a) * 0.8 }
        return won(old.mean, new.mean) || (won(old.worst, new.worst) && new.mean >= old.mean)
    }

    /// The seconds in which a video got the most bits, and so moves the most, at least `apart` seconds from each other and
    /// from `taken`. `perSecond`: bytes of each second.
    static func busiest(_ perSecond: [Int], count: Int, apart: Double = 1.5, taken: [Double] = []) -> [Double] {
        var out: [Double] = []
        for (i, bytes) in perSecond.enumerated().sorted(by: { ($0.element, $1.offset) > ($1.element, $0.offset) }) {
            guard out.count < count, bytes > 0 else { break }
            let t = Double(i) + 0.5
            if (out + taken).allSatisfy({ abs($0 - t) >= apart }) { out.append(t) }
        }
        return out.sorted()
    }
    /// How many moments to compare: a longer video has more places to go wrong.
    static func momentCount(_ seconds: Double) -> Int { seconds.isFinite ? min(10, max(5, 5 + Int(seconds / 30))) : 5 }

    /// May a recovered copy weigh this much? What a new post of this length may weigh, and a little more for an encoder that
    /// runs over. Photos have their size from their pixels.
    static func isWithinLimit(_ f: Facts, bytes: Int) -> Bool {
        guard f.video else { return true }
        guard f.seconds.isFinite, f.seconds > 0 else { return false }
        return Double(bytes) * 8 / f.seconds <= Double(VideoEncoderTargets.ceiling(seconds: f.seconds)) * 1.15 + 8 * 300_000 / f.seconds
    }

    /// Videos worth looking at when all posts are gone through: made by Haven, at a rate earlier versions used.
    /// One made since at a higher rate is not looked at again.
    static let earlierCeiling = 3_400_000
    static func mayLackDetail(_ f: Facts, codec: String) -> Bool {
        f.video ? codec == "avc1" && f.longest <= 1958 && f.bitrate > 0 && f.bitrate <= earlierCeiling
                : f.longest > 0 && f.longest < 1568
    }
}

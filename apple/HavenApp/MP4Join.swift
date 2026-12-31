import Foundation

/// Puts the finished parts of a video one behind the other and adds its sound, without AVFoundation.
///
/// The parts are small MP4 files Haven wrote itself, one H.264 track each, and the sound is one more. Joining them is
/// copying bytes and writing a new index. It used to be a job for AVFoundation's reader and writer, which on an iPhone
/// live in another process: off screen that process stopped answering, and posts stood at 88% (Dec 30, 2026). Here
/// nothing can stand still, it takes a fraction of a second, and it needs nothing iOS withholds from an app off screen.
///
/// Foundation only, so HavenLogicTests covers it, on Linux too.
enum MP4Join {

    /// One track of a file, with everything about its samples.
    struct Track {
        let file: URL
        var timescale = 0
        var description = Data()        // the whole `stsd` box
        var width: UInt32 = 0, height: UInt32 = 0
        var language: UInt16 = 0x55C4   // "und"
        /// Seconds before the first sample is due, and where in the media that is.
        var wait = 0.0, begins: Int64 = 0
        /// Seconds of it to play; nil: all of it.
        var plays: Double?
        var offsets: [Int64] = [], sizes: [Int] = []
        var decode: [Int64] = [], shift: [Int64] = [], lasts: [Int64] = []
        var sync: [Bool] = []
        /// How much a decoder has to hear before the sound is right (`sgpd`, `sbgp`), as it is.
        var groups = Data()
        var count: Int { sizes.count }

        /// Picture size and H.264 headers: parts go together when these are alike. nil: not a plain H.264 track.
        var kind: Data? {
            // stsd: size, type, version, count | entry: size, type, 78 bytes of picture | boxes
            let d = [UInt8](description)
            guard d.count > 16 + 86, u32(d, 12) == 1, name(d, 20) == "avc1" else { return nil }
            var at = 16 + 86
            while at + 8 <= d.count {
                let n = Int(u32(d, at))
                guard n >= 8, at + n <= d.count else { return nil }
                if name(d, at + 4) == "avcC" { return Data(d[48..<52]) + Data(d[(at + 8)..<(at + n)]) }
                at += n
            }
            return nil
        }
    }

    // MARK: reading

    /// The first video (`vide`) or sound (`soun`) track of an MP4 or QuickTime file. nil: none, or not a file that lists
    /// all of its samples in one index.
    static func read(_ url: URL, _ wanted: String) -> Track? {
        guard let file = try? FileHandle(forReadingFrom: url), let end = try? file.seekToEnd() else { return nil }
        defer { try? file.close() }
        var at: UInt64 = 0
        while at + 8 <= end {
            guard (try? file.seek(toOffset: at)) != nil, let head = try? file.read(upToCount: 16), head.count >= 8 else { return nil }
            let h = [UInt8](head)
            var n = UInt64(u32(h, 0)), skip: UInt64 = 8
            if n == 1 { guard h.count == 16 else { return nil }; n = u64(h, 8); skip = 16 } else if n == 0 { n = end - at }
            guard n >= skip, n <= end - at else { return nil }
            if name(h, 4) == "moov" {
                guard n < 256 << 20, (try? file.seek(toOffset: at + skip)) != nil,
                      let d = try? file.read(upToCount: Int(n - skip)), d.count == Int(n - skip) else { return nil }
                return track([UInt8](d), wanted, url, fileSize: Int64(end))
            }
            at += n
        }
        return nil
    }

    private static func boxes(_ d: [UInt8], _ from: Int, _ to: Int) -> [(name: String, from: Int, to: Int)]? {
        var at = from, all: [(String, Int, Int)] = []
        while at + 8 <= to {
            var n = Int(u32(d, at)), skip = 8
            if n == 1 { guard at + 16 <= to, let big = Int(exactly: u64(d, at + 8)) else { return nil }; n = big; skip = 16 } else if n == 0 { n = to - at }
            guard n >= skip, n <= to - at else { return nil }
            all.append((name(d, at + 4), at + skip, at + n))
            at += n
        }
        return all
    }

    private static func track(_ d: [UInt8], _ wanted: String, _ url: URL, fileSize: Int64) -> Track? {
        guard let top = boxes(d, 0, d.count), !top.contains(where: { $0.name == "mvex" }),
              let mvhd = top.first(where: { $0.name == "mvhd" }) else { return nil }
        let movie = mvhd.to - mvhd.from >= 32 ? Double(u32(d, mvhd.from + (d[mvhd.from] == 1 ? 20 : 12))) : 0
        guard movie > 0 else { return nil }
        for trak in top where trak.name == "trak" {
            guard let inTrak = boxes(d, trak.from, trak.to), let mdia = inTrak.first(where: { $0.name == "mdia" }),
                  let inMdia = boxes(d, mdia.from, mdia.to), let hdlr = inMdia.first(where: { $0.name == "hdlr" }),
                  hdlr.to - hdlr.from >= 12, name(d, hdlr.from + 8) == wanted else { continue }
            guard let mdhd = inMdia.first(where: { $0.name == "mdhd" }), mdhd.to - mdhd.from >= 22,
                  let minf = inMdia.first(where: { $0.name == "minf" }), let inMinf = boxes(d, minf.from, minf.to),
                  let stbl = inMinf.first(where: { $0.name == "stbl" }), let tables = boxes(d, stbl.from, stbl.to) else { return nil }
            var t = Track(file: url)
            let long = d[mdhd.from] == 1
            guard !long || mdhd.to - mdhd.from >= 34 else { return nil }
            t.timescale = Int(u32(d, mdhd.from + (long ? 20 : 12)))
            t.language = UInt16(truncatingIfNeeded: u32(d, mdhd.from + (long ? 32 : 20) - 2))
            guard t.timescale > 0 else { return nil }
            if let k = inTrak.first(where: { $0.name == "tkhd" }), k.to - k.from >= 84 { t.width = u32(d, k.to - 8); t.height = u32(d, k.to - 4) }
            if let edts = inTrak.first(where: { $0.name == "edts" }), let e = boxes(d, edts.from, edts.to)?.first(where: { $0.name == "elst" }) {
                guard edits(d, e.from, e.to, movie, &t) else { return nil }
            }
            guard samples(d, tables, &t, fileSize) else { return nil }
            return t
        }
        return nil
    }

    private static func edits(_ d: [UInt8], _ from: Int, _ to: Int, _ movie: Double, _ t: inout Track) -> Bool {
        guard to - from >= 8 else { return false }
        let long = d[from] == 1, step = long ? 20 : 12, n = Int(u32(d, from + 4))
        guard n <= (to - from - 8) / step else { return false }
        var real = 0
        for i in 0..<n {
            let at = from + 8 + i * step
            let length = Double(long ? u64(d, at) : UInt64(u32(d, at))) / movie
            let media = long ? Int64(bitPattern: u64(d, at + 8)) : Int64(Int32(bitPattern: u32(d, at + 4)))
            if media < 0 { if real == 0 { t.wait += length }; continue }
            real += 1
            if real == 1 { t.begins = media; t.plays = length > 0 ? length : nil }
        }
        return real <= 1    // cut and rearranged: none of ours
    }

    private static func samples(_ d: [UInt8], _ tables: [(name: String, from: Int, to: Int)], _ t: inout Track, _ fileSize: Int64) -> Bool {
        /// Where the rows of a table start, if they all fit.
        func rows(_ n: String, row: Int, header: Int = 8) -> (at: Int, n: Int)? {
            guard let b = tables.first(where: { $0.name == n }), b.to - b.from >= header else { return nil }
            let n = Int(u32(d, b.from + header - 4))
            return n <= (b.to - b.from - header) / max(1, row) ? (b.from + header, n) : nil
        }
        guard let stsd = tables.first(where: { $0.name == "stsd" }) else { return false }
        t.description = Data(d[(stsd.from - 8)..<stsd.to])
        guard let z = tables.first(where: { $0.name == "stsz" }), z.to - z.from >= 12 else { return false }
        let same = Int(u32(d, z.from + 4)), n = Int(u32(d, z.from + 8))
        guard n > 0, n <= fileSize, same > 0 || n <= (z.to - z.from - 12) / 4 else { return false }
        t.sizes = same > 0 ? Array(repeating: same, count: n) : (0..<n).map { Int(u32(d, z.from + 12 + $0 * 4)) }

        guard let stts = rows("stts", row: 8) else { return false }
        var now: Int64 = 0
        t.decode.reserveCapacity(n); t.lasts.reserveCapacity(n)
        for i in 0..<stts.n {
            let many = Int(u32(d, stts.at + i * 8)), each = Int64(u32(d, stts.at + i * 8 + 4))
            guard many <= n - t.decode.count else { return false }
            for _ in 0..<many { t.decode.append(now); t.lasts.append(each); now += each }
        }
        guard t.decode.count == n else { return false }
        if tables.contains(where: { $0.name == "ctts" }) {
            guard let c = rows("ctts", row: 8) else { return false }
            for i in 0..<c.n {
                let many = Int(u32(d, c.at + i * 8)), by = Int64(Int32(bitPattern: u32(d, c.at + i * 8 + 4)))
                guard many <= n - t.shift.count else { return false }
                t.shift.append(contentsOf: repeatElement(by, count: many))
            }
        }
        t.shift.append(contentsOf: repeatElement(0, count: n - t.shift.count))
        if tables.contains(where: { $0.name == "stss" }) {
            guard let s = rows("stss", row: 4) else { return false }
            t.sync = Array(repeating: false, count: n)
            for i in 0..<s.n { let k = Int(u32(d, s.at + i * 4)); if k >= 1, k <= n { t.sync[k - 1] = true } }
        } else { t.sync = Array(repeating: true, count: n) }

        let wide = tables.contains { $0.name == "co64" }
        guard let chunks = wide ? rows("co64", row: 8) : rows("stco", row: 4), let runs = rows("stsc", row: 12), runs.n > 0 else { return false }
        t.offsets.reserveCapacity(n)
        for r in 0..<runs.n {
            let first = Int(u32(d, runs.at + r * 12)), per = Int(u32(d, runs.at + r * 12 + 4))
            guard u32(d, runs.at + r * 12 + 8) == 1 else { return false }      // a second description: none of ours
            let next = r + 1 < runs.n ? Int(u32(d, runs.at + (r + 1) * 12)) : chunks.n + 1
            guard first >= 1, next >= first, next <= chunks.n + 1 else { return false }
            for c in first..<next {
                var at = wide ? Int64(truncatingIfNeeded: u64(d, chunks.at + (c - 1) * 8)) : Int64(u32(d, chunks.at + (c - 1) * 4))
                for _ in 0..<min(per, n - t.offsets.count) {
                    let size = Int64(t.sizes[t.offsets.count])
                    guard at >= 0, size <= fileSize, at <= fileSize - size else { return false }
                    t.offsets.append(at)
                    at += size
                }
            }
        }
        guard t.offsets.count == n else { return false }
        for g in tables where g.name == "sgpd" || g.name == "sbgp" { t.groups.append(contentsOf: d[(g.from - 8)..<g.to]) }
        return true
    }

    // MARK: which parts go together

    /// The parts that can't be read, or whose headers differ from what most of them have.
    static func odd(_ files: [URL]) -> Set<Int> {
        var kinds: [Data: [Int]] = [:]
        for (i, f) in files.enumerated() { if let k = read(f, "vide")?.kind { kinds[k, default: []].append(i) } }
        guard let most = kinds.values.max(by: { ($0.count, -$0[0]) < ($1.count, -$1[0]) }) else { return Set(files.indices) }
        return Set(files.indices).subtracting(most)
    }

    // MARK: joining

    private struct Sample { var file: Int, offset: Int64, size: Int, decode: Int64, shift: Int64, sync: Bool }
    private struct Out {
        var timescale = 0, description = Data(), samples: [Sample] = [], length: Int64 = 0
        var width: UInt32 = 0, height: UInt32 = 0, language: UInt16 = 0x55C4, groups = Data()
        var wait = 0.0, begins: Int64 = 0, plays = 0.0
        var sound = false
        var chunks: [Range<Int>] = [], places: [Int64] = []
    }

    /// `parts`: each with the second it starts at. false: they don't go together, or it could not be written; nothing is
    /// left at `dst` then.
    static func join(_ parts: [(file: URL, start: Double)], sound: URL?, to dst: URL, stopped: () -> Bool = { false },
                     progress: (Double) -> Void = { _ in }) -> Bool {
        let read = parts.compactMap { self.read($0.file, "vide") }
        guard !read.isEmpty, read.count == parts.count, let kind = read[0].kind, read.allSatisfy({ $0.kind == kind }) else { return false }
        var out = [picture(read, starts: parts.map(\.start))]
        var files = parts.map(\.file)
        if let sound {
            guard let t = self.read(sound, "soun") else { return false }
            var s = Out(timescale: t.timescale, description: t.description, length: (t.decode.last ?? 0) + (t.lasts.last ?? 0), language: t.language, groups: t.groups)
            s.samples = t.sizes.indices.map { Sample(file: files.count, offset: t.offsets[$0], size: t.sizes[$0], decode: t.decode[$0], shift: 0, sync: true) }
            s.wait = t.wait; s.begins = t.begins; s.sound = true
            s.plays = t.plays ?? Double(max(0, s.length - t.begins)) / Double(t.timescale)
            files.append(sound)
            out.append(s)
        }
        return write(out, files, to: dst, stopped: stopped, progress: progress)
    }

    private static func picture(_ parts: [Track], starts: [Double]) -> Out {
        // In the parts' own time where that is exact, so that no frame moves by a hair.
        let own = parts[0].timescale
        let exact = parts.allSatisfy { $0.timescale == own } && starts.allSatisfy { ($0 * Double(own)).rounded() == $0 * Double(own) }
        let scale = exact ? own : 90_000
        var o = Out(timescale: scale, description: parts[0].description, width: parts[0].width, height: parts[0].height, language: parts[0].language)
        var before = Int64.min, first = Int64.max, end = Int64.min
        for (f, p) in parts.enumerated() {
            let begin = Int64(((starts[f] + p.wait) * Double(scale)).rounded())
            func place(_ media: Int64) -> Int64 {
                exact ? begin + media - p.begins : begin + Int64((Double(media - p.begins) * Double(scale) / Double(p.timescale)).rounded())
            }
            for i in 0..<p.count {
                let shown = place(p.decode[i] + p.shift[i])
                // Decoded one after the other, also where two parts meet.
                let decoded = before == .min ? place(p.decode[i]) : max(before + 1, place(p.decode[i]))
                o.samples.append(Sample(file: f, offset: p.offsets[i], size: p.sizes[i], decode: decoded, shift: shown - decoded, sync: p.sync[i]))
                before = decoded
                first = min(first, shown)
                end = max(end, shown + max(1, place(p.decode[i] + p.lasts[i]) - place(p.decode[i])))
            }
        }
        let zero = o.samples[0].decode, start = max(0, first)
        for i in o.samples.indices { o.samples[i].decode -= zero }
        let last = parts[parts.count - 1]
        o.length = o.samples[o.samples.count - 1].decode + max(1, Int64((Double(last.lasts.last ?? 1) * Double(scale) / Double(last.timescale)).rounded()))
        o.wait = Double(start) / Double(scale)
        o.begins = start - zero
        o.plays = Double(end - start) / Double(scale)
        return o
    }

    /// Everything here is counted in this many a second.
    private static let movie = 90_000.0

    private static func write(_ tracks: [Out], _ files: [URL], to dst: URL, stopped: () -> Bool, progress: (Double) -> Void) -> Bool {
        var out = tracks
        // Half a second of picture, half a second of sound: a player that streams has both at hand.
        for t in out.indices {
            var from = 0
            for i in 1...out[t].samples.count where i == out[t].samples.count
                || out[t].samples[i].decode - out[t].samples[from].decode >= Int64(out[t].timescale) / 2 {
                out[t].chunks.append(from..<i)
                from = i
            }
            out[t].places = Array(repeating: 0, count: out[t].chunks.count)
        }
        func due(_ t: Int, _ c: Int) -> Double { Double(out[t].samples[out[t].chunks[c].lowerBound].decode - out[t].begins) / Double(out[t].timescale) + out[t].wait }
        var order: [(track: Int, chunk: Int)] = [], next = out.map { _ in 0 }
        while let t = out.indices.filter({ next[$0] < out[$0].chunks.count }).min(by: { due($0, next[$0]) < due($1, next[$1]) }) {
            order.append((t, next[t]))
            next[t] += 1
        }
        let total = out.reduce(Int64(0)) { $1.samples.reduce($0) { $0 + Int64($1.size) } }
        let wide = total > 0xF000_0000
        // The index goes first, so that a video plays before all of it is there. Its size does not depend on the places in it.
        let kind = box("ftyp", Data("mp42".utf8), b32(1), Data("isommp41mp42".utf8))
        var at = Int64(kind.count + index(out, wide: wide).count + 16)
        for (t, c) in order {
            out[t].places[c] = at
            for i in out[t].chunks[c] { at += Int64(out[t].samples[i].size) }
        }
        var head = kind
        for d in [index(out, wide: wide), b32(1), Data("mdat".utf8), b64(UInt64(total + 16))] { head.append(d) }

        let part = dst.appendingPathExtension("part")
        let fm = FileManager.default
        try? fm.removeItem(at: dst)
        try? fm.removeItem(at: part)
        guard fm.createFile(atPath: part.path, contents: nil), let to = try? FileHandle(forWritingTo: part) else { return false }
        var from: [Int: FileHandle] = [:]
        func copy() throws -> Bool {
            try to.write(contentsOf: head)
            var done: Int64 = 0
            for (t, c) in order {
                if stopped() { return false }
                let all = out[t].samples, chunk = out[t].chunks[c]
                var i = chunk.lowerBound
                while i < chunk.upperBound {
                    // What lies side by side is read in one go.
                    var size = all[i].size, k = i + 1
                    while k < chunk.upperBound, all[k].file == all[i].file, all[k].offset == all[i].offset + Int64(size) { size += all[k].size; k += 1 }
                    let ok: Bool = try pooled {
                        let f = try from[all[i].file] ?? FileHandle(forReadingFrom: files[all[i].file])
                        from[all[i].file] = f
                        try f.seek(toOffset: UInt64(all[i].offset))
                        guard size > 0 else { return true }
                        guard let d = try f.read(upToCount: size), d.count == size else { return false }
                        try to.write(contentsOf: d)
                        return true
                    }
                    guard ok else { return false }
                    done += Int64(size)
                    i = k
                }
                progress(Double(done) / Double(max(1, total)))
            }
            return true
        }
        let whole = (try? copy()) ?? false
        for f in from.values { try? f.close() }
        let closed = (try? to.close()) != nil
        guard whole, closed, (try? fm.moveItem(at: part, to: dst)) != nil else { try? fm.removeItem(at: part); return false }
        return true
    }

    private static func index(_ tracks: [Out], wide: Bool) -> Data {
        func ticks(_ s: Double) -> UInt64 { UInt64(max(0, s * movie).rounded()) }
        var matrix = Data()
        for v in [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000] as [UInt32] { matrix.append(b32(v)) }
        let length = tracks.map { ticks($0.wait) + ticks($0.plays) }.max() ?? 0
        /// Times are 32 bits wide, or 64 where they don't fit.
        func time(_ wide: Bool, _ v: UInt64) -> Data { wide ? b64(v) : b32(UInt32(v)) }
        let far = length > 0x7FFF_0000, form = version(far ? 1 : 0), never = time(far, 0)
        var all = [box("mvhd", form, never, never, b32(UInt32(movie)), time(far, length), b32(0x10000), b16(0x100), Data(count: 10),
                       matrix, Data(count: 24), b32(UInt32(tracks.count + 1)))]
        for (k, t) in tracks.enumerated() {
            let head = box("tkhd", version(far ? 1 : 0, flags: 3), never, never, b32(UInt32(k + 1)), b32(0), time(far, ticks(t.wait) + ticks(t.plays)),
                           Data(count: 12), b16(t.sound ? 0x100 : 0), b16(0), matrix, b32(t.width), b32(t.height))
            let big = far || t.begins > Int64(Int32.max), waits = ticks(t.wait) > 0
            var edits = b32(waits ? 2 : 1)
            func edit(_ length: UInt64, _ media: Int64) {
                edits.append(time(big, length))
                edits.append(big ? b64(UInt64(bitPattern: media)) : b32(UInt32(bitPattern: Int32(media))))
                edits.append(b32(0x10000))
            }
            if waits { edit(ticks(t.wait), -1) }
            edit(ticks(t.plays), t.begins)
            let slow = t.length > Int64(UInt32.max)
            let clock = box("mdhd", version(slow ? 1 : 0), time(slow, 0), time(slow, 0), b32(UInt32(t.timescale)), time(slow, UInt64(t.length)), b16(t.language), b16(0))
            let kind = box("hdlr", version(0), b32(0), Data((t.sound ? "soun" : "vide").utf8), Data(count: 12), Data((t.sound ? "Sound" : "Video").utf8), Data([0]))
            let media = t.sound ? box("smhd", version(0), b32(0)) : box("vmhd", version(0, flags: 1), Data(count: 8))
            let here = box("dinf", box("dref", version(0), b32(1), box("url ", version(0, flags: 1))))
            let samples = box("minf", media, here, box("stbl", tables(t, wide: wide)))
            all.append(box("trak", head, box("edts", box("elst", version(big ? 1 : 0), edits)), box("mdia", clock, kind, samples)))
        }
        return box("moov", all.reduce(into: Data()) { $0.append($1) })
    }

    private static func tables(_ t: Out, wide: Bool) -> Data {
        let s = t.samples
        /// The same value many times over is said once.
        func runs(_ v: (Int) -> UInt32) -> Data {
            var d = Data(), n: UInt32 = 0, i = 0
            while i < s.count {
                let x = v(i)
                var k = i + 1
                while k < s.count, v(k) == x { k += 1 }
                d.append(b32(UInt32(k - i)))
                d.append(b32(x))
                n += 1
                i = k
            }
            return b32(n) + d
        }
        func list(_ n: Int, _ v: (Int) -> Data) -> Data {
            var d = b32(UInt32(n))
            for i in 0..<n { d.append(v(i)) }
            return d
        }
        var all = t.description
        all.append(box("stts", version(0), runs { i in
            let next: Int64 = i + 1 < s.count ? s[i + 1].decode : t.length
            return UInt32(truncatingIfNeeded: next - s[i].decode)
        }))
        if s.contains(where: { $0.shift != 0 }) {
            let early = s.contains { $0.shift < 0 }
            all.append(box("ctts", version(early ? 1 : 0), runs { UInt32(bitPattern: Int32(truncatingIfNeeded: s[$0].shift)) }))
        }
        if s.contains(where: { !$0.sync }) {
            let keys = s.indices.filter { s[$0].sync }
            all.append(box("stss", version(0), list(keys.count) { b32(UInt32(keys[$0] + 1)) }))
        }
        var per: [(chunk: Int, count: Int)] = []
        for (c, r) in t.chunks.enumerated() where per.last?.count != r.count { per.append((c + 1, r.count)) }
        all.append(box("stsc", version(0), list(per.count) { b32(UInt32(per[$0].chunk)) + b32(UInt32(per[$0].count)) + b32(1) }))
        all.append(box("stsz", version(0), b32(0), list(s.count) { b32(UInt32(s[$0].size)) }))
        all.append(box(wide ? "co64" : "stco", version(0), list(t.places.count) { wide ? b64(UInt64(t.places[$0])) : b32(UInt32(t.places[$0])) }))
        all.append(t.groups)
        return all
    }

    // MARK: bytes

    private static func pooled<T>(_ f: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: f)
        #else
        return try f()
        #endif
    }
    private static func box(_ n: String, _ inside: Data...) -> Data {
        var d = b32(UInt32(inside.reduce(8) { $0 + $1.count }))
        d.append(Data(n.utf8))
        for i in inside { d.append(i) }
        return d
    }
    private static func version(_ v: UInt32, flags: UInt32 = 0) -> Data { b32(v << 24 | flags) }
    private static func b16(_ v: UInt16) -> Data { Data([UInt8(v >> 8), UInt8(v & 255)]) }
    private static func b32(_ v: UInt32) -> Data { Data([UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    private static func b64(_ v: UInt64) -> Data { b32(UInt32(v >> 32)) + b32(UInt32(v & 0xFFFF_FFFF)) }
    fileprivate static func u32(_ d: [UInt8], _ i: Int) -> UInt32 { UInt32(d[i]) << 24 | UInt32(d[i + 1]) << 16 | UInt32(d[i + 2]) << 8 | UInt32(d[i + 3]) }
    fileprivate static func u64(_ d: [UInt8], _ i: Int) -> UInt64 { UInt64(u32(d, i)) << 32 | UInt64(u32(d, i + 4)) }
    fileprivate static func name(_ d: [UInt8], _ i: Int) -> String { String(decoding: d[i..<(i + 4)], as: UTF8.self) }
}

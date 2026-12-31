import Foundation
import CryptoKit

/// Which 8 MB windows of a chunked media upload still have to cross the wire — and, just as
/// important, when skipping a window is SAFE.
///
/// The Apple half of a rule all three platforms now share; the Android original is
/// `core/MediaUploadPlan.kt` and the desktop one is `desktop/src-tauri/src/mediaresume.rs`
/// (the upload half, below the download index). The names match on purpose: `trustedPrefix`,
/// `skipCount`, `sealFingerprint`. If you change the rule here, change it in all three.
///
/// ---- Why resume at all ------------------------------------------------------------------------
///
/// A large sealed video rides as 8 MB windows written IN ORDER to `haven/media/<ref>.p/<i>`, followed
/// by an `HVCHUNK1` manifest at `haven/media/<ref>`. The uploader used to re-send every window from 0
/// on each attempt, and on a phone leaving the app IS an interruption: a 600 MB video (≈75 windows)
/// would push maybe 20, get suspended, and start again at window 0 next time. It never converges — the
/// blob is simply larger than one uninterrupted session can push, and no amount of retrying fixes that
/// when every retry throws the progress away.
///
/// ---- Why the probe is a PREFIX scan -----------------------------------------------------------
///
/// Windows are written strictly in order and the loop stops at the first failure, so a destination's
/// progress is always a PREFIX — never a hole in the middle. Probing sequentially and stopping at the
/// first miss costs exactly (skipped + 1) probes, i.e. ONE when there is no prior progress. That is
/// what keeps it affordable on destinations (S3, a relay's HTTP interface) whose only existence check
/// is a full GET — the previous code probed EVERY window, so a 75-window video cost 75 full-blob GETs.
///
/// ---- Why a probe is NOT enough: the silent-corruption trap -------------------------------------
///
/// This is the correctness half, and it is not optional. Sealing is NOT byte-stable: the envelope
/// carries per-recipient key material (so its length moves as device rosters arrive) AND a fresh nonce
/// — so for an IDENTICAL recipient set the bytes differ while the length matches EXACTLY.
///
/// Splice windows from one seal onto windows from another and the blob reassembles to precisely the
/// right length and decrypts to nothing. The equal-length case is the COMMON one, so it corrupts
/// SILENTLY, presents as "this one photo never loads", and — the key being content-addressed and
/// write-once — is then frozen in place. One such blob is already in the field.
///
/// Keeping `.seal-<ref>.tmp` across retries (so OUR retries reuse identical bytes) is necessary but
/// NOT sufficient. Asking a destination "do you hold window i?" cannot distinguish "present" from
/// "present AND sliced from these bytes", and there are two ordinary ways to get a YES that must not
/// be trusted:
///
///  * the seal was replaced PART-WAY through an upload. The destination now holds a mix: the leading
///    windows this attempt rewrote, and a tail left over from the old seal. Every one probes present.
///  * ANOTHER DEVICE OF THE SAME ACCOUNT uploaded the same ref. Same plaintext → same ref → an
///    entirely different seal. Own-device media sync makes this routine, not a corner case.
///
/// So a window is skipped only when WE wrote it, from THESE bytes: ``trustedPrefix`` caps the skip at
/// the high-water mark recorded for that destination under this exact fingerprint, and the probe then
/// confirms the bytes are still there (a relay may have swept them). Both must agree. The asymmetry is
/// the whole point — a cap that is too LOW costs a re-upload of bytes that were fine, while one that is
/// too HIGH is permanent corruption. When in doubt, re-send.
enum MediaUploadPlan {

    /// 8 MB — well under the relay's 256 MB MAX_BLOB, and identical on Android/desktop so the three
    /// platforms slice the same sealed blob into the same chunk keys.
    static let chunkBytes = 8 * 1024 * 1024

    /// Byte ranges of each window over a blob of `size` bytes: `(from, toExclusive)`, in wire order.
    static func windows(size: Int, chunkBytes: Int = MediaUploadPlan.chunkBytes) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var off = 0
        while off < size {
            let end = min(off + chunkBytes, size)
            out.append((off, end))
            off = end
        }
        return out
    }

    /// Identity of the exact sealed bytes an upload is made of, streamed so a 600 MB envelope never
    /// lands on the managed heap (holding one whole is what traps the allocator — see `putMediaFile`).
    /// Hashing a few hundred MB costs about a second: trivial next to the tens of windows of network
    /// this decision gates, and it runs only when a reachable destination actually needs the blob.
    static func sealFingerprint(fileURL: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            // A pool per read: its buffers are autoreleased, and without one they pile up to the file's size.
            guard let block = autoreleasepool(invoking: { (try? fh.read(upToCount: 4 * 1024 * 1024)) ?? nil }),
                  !block.isEmpty else { break }
            hasher.update(data: block)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Fingerprint of bytes already in memory — the small-blob and test path.
    static func sealFingerprint(_ blob: Data) -> String {
        SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
    }

    /// How many leading windows this destination may be ASKED about — the count we ourselves wrote to
    /// it from these exact sealed bytes, and nothing beyond. Windows past this point may well be
    /// present; they are simply not provably ours (see the two YES-you-must-not-trust cases above).
    ///
    /// `force` is the recovery path, whose whole purpose is to OVERWRITE what is stored, so it trusts
    /// nothing — skipping windows the destination already has would leave in place exactly the bytes
    /// we came to replace, repairing nothing. A destination with no record for this ref (first attempt,
    /// another device's upload, or an eviction from the bounded record) also trusts nothing and
    /// re-sends everything: the safe direction, and the only one that is safe.
    static func trustedPrefix(force: Bool, recordedFp: String?, currentFp: String,
                              recordedWindows: Int, total: Int) -> Int {
        if force || currentFp.isEmpty { return 0 }
        guard let recordedFp, recordedFp == currentFp else { return 0 }
        return max(0, min(recordedWindows, total))
    }

    /// Index of the first window that still has to be sent, given the probe answers gathered so far.
    /// Anything after the first miss is ignored even if it is `true`: a gap means the "progress is a
    /// prefix" invariant did not hold, and re-sending is the safe reading of that.
    static func skipCount(probed: [Bool]) -> Int {
        var n = 0
        while n < probed.count && probed[n] { n += 1 }
        return n
    }

    /// How many leading windows to SKIP for one destination: the ones we ourselves wrote there from
    /// these exact sealed bytes (``trustedPrefix``) AND that it still holds (the probe, which may find
    /// a relay has swept them). Both must agree.
    ///
    /// A probe that THROWS or times out counts as a MISS — an unreachable destination must re-send,
    /// never skip. The probe is never even consulted when the trusted prefix is 0, which is what makes
    /// the common path cost nothing and the two untrustworthy-YES cases impossible to act on.
    static func resumeSkip(force: Bool, recorded: (fp: String, windows: Int)?, currentFp: String,
                           total: Int, probe: (Int) async -> Bool) async -> Int {
        let trusted = trustedPrefix(force: force, recordedFp: recorded?.fp, currentFp: currentFp,
                                    recordedWindows: recorded?.windows ?? 0, total: total)
        if trusted == 0 { return 0 }
        var probed: [Bool] = []
        for i in 0..<trusted {
            let held = await probe(i)
            probed.append(held)
            if !held { break }
        }
        return skipCount(probed: probed)
    }
}

/// How large the next part of an upload is, by how fast the parts before it went.
///
/// A relay takes a part only whole, and drops one that takes longer than half a minute plus a second for every 128 KB. An
/// 8 MB part then needs 90 KB/s. On two bars of 5G no part was ever through in time, each try began it again, and the
/// video never got anywhere (Dec 30, 2026). A small part is through in time on nearly any connection.
///
/// Readers go by the sizes in the manifest, or simply join what is there: parts need not be alike.
struct UploadParts: Equatable, Sendable {
    static let largest = MediaUploadPlan.chunkBytes
    /// 8 KB/s is enough for one of these. Not below the 64 KB a file's key is looked for in (`keyTailBytes`).
    static let smallest = 256 * 1024
    /// With nothing known yet: quickly through where the connection is good, and in time where it is poor.
    static let first = 1024 * 1024
    /// What a part should take. Well under the relay's limit for the smallest, since a connection gets worse, too.
    static let aimSeconds = 15.0

    private(set) var rate: Double?   // bytes per second
    private var atMost = UploadParts.first

    /// The next part.
    var size: Int { min(byRate ?? Self.first, atMost) }
    /// Whether a file goes as one: a photo needs no parts, unless the connection is known to be too slow for it.
    func asOne(_ bytes: Int) -> Bool {
        bytes <= Self.largest && Double(bytes) / (rate ?? .infinity) <= Self.limit(bytes) / 2
    }
    /// The longest a relay waits for all of a part (`body_deadline` in haven-net).
    static func limit(_ bytes: Int) -> Double { 30 + Double(bytes) / 131_072 }

    private var byRate: Int? {
        guard let rate else { return nil }
        var s = Self.smallest
        while s < Self.largest, Double(s * 2) <= rate * Self.aimSeconds { s *= 2 }
        return s
    }

    mutating func landed(_ bytes: Int, seconds: Double) {
        guard bytes >= Self.smallest else { return }   // a last scrap says more about the answer than about the speed
        rate = Double(bytes) / max(0.01, seconds)
        atMost = max(atMost, min(Self.largest, bytes * 4))
    }

    /// `sent`: how much of it got away, when that is known. Dropped or too slow, the next one is smaller either way.
    mutating func failed(_ bytes: Int, sent: Int? = nil, seconds: Double) {
        atMost = max(Self.smallest, min(atMost, bytes / 2))
        guard seconds >= 10 else { return }            // cut off at once: that says nothing about the speed
        rate = min(rate ?? .infinity, Double(min(bytes, max(1, sent ?? bytes / 2))) / seconds)
    }
}

/// How far a chunked upload of a ref got on ONE destination, and from WHICH sealed bytes.
///
/// Per DESTINATION, not per ref, because progress is per destination — and the fingerprint travels
/// with it because windows written from a different seal must never be counted (see
/// ``MediaUploadPlan``). PERSISTED, because the interruption this exists for is the app being
/// suspended or killed; an in-memory record would be empty exactly when the decision gets made.
///
/// Written after each window, which is nothing beside the 8 MB PUT it follows. Losing the last write
/// or two to a kill is harmless in the only direction that matters: it UNDERSTATES progress, costing a
/// re-sent window, and can never overstate it.
enum MediaUploadResume {

    /// Bounded like every other durable record here. Eviction only costs a full re-upload of a
    /// long-idle ref (the safe direction — see ``MediaUploadPlan``), never correctness.
    static let maxRecords = 2_000

    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded = false
    /// `sizes`: the parts that are there. `sending`: the one that was on its way last. Its answer may be lost and the part
    /// there all the same, and another relay may have copied it by now: it must go again exactly as it was cut.
    struct Record: Equatable { var fp: String; var sizes: [Int]; var sending: Int? }
    nonisolated(unsafe) private static var records: [String: Record] = [:]   // "<dest>|<ref>"
    /// Overridable so tests get their own file instead of the app's.
    nonisolated(unsafe) static var storeURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("haven-media-upload-resume.txt")
    }()

    private static func recordKey(_ dest: String, _ ref: String) -> String { "\(dest)|\(ref)" }

    private static func loadLocked() {
        guard !loaded else { return }
        loaded = true
        guard let text = try? String(contentsOf: storeURL, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            // `<dest>\t<ref>\t<fp>\t<windows>` and, since 2.4.4, `\t<sizes>\t<sending>`. Tab-separated because a ref
            // may contain ':' but never a tab or a newline. A line that doesn't parse is dropped, not guessed at.
            let f = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard f.count == 4 || f.count == 6, let n = Int(f[3]), n >= 0, !f[0].isEmpty, !f[1].isEmpty, !f[2].isEmpty
            else { continue }
            var sizes = Array(repeating: MediaUploadPlan.chunkBytes, count: min(n, 100_000)), sending: Int?
            if f.count == 6 {
                guard let read = parse(String(f[4])), read.count == n else { continue }
                sizes = read
                sending = Int(f[5]).flatMap { $0 > 0 ? $0 : nil }
            }
            records[recordKey(String(f[0]), String(f[1]))] = Record(fp: String(f[2]), sizes: sizes, sending: sending)
        }
    }

    /// "1048576*1,8388608*70"
    static func text(_ sizes: [Int]) -> String {
        var runs: [(size: Int, n: Int)] = []
        for s in sizes {
            if runs.last?.size == s { runs[runs.count - 1].n += 1 } else { runs.append((s, 1)) }
        }
        return runs.map { "\($0.size)*\($0.n)" }.joined(separator: ",")
    }
    static func parse(_ text: String) -> [Int]? {
        var out: [Int] = []
        for run in text.split(separator: ",") {
            let p = run.split(separator: "*")
            guard p.count == 2, let size = Int(p[0]), let n = Int(p[1]), size > 0, n > 0, out.count + n <= 100_000 else { return nil }
            out += Array(repeating: size, count: n)
        }
        return out
    }

    private static func saveLocked() {
        let body = records.compactMap { (k, v) -> String? in
            guard let bar = k.lastIndex(of: "|") else { return nil }
            return "\(k[k.startIndex..<bar])\t\(k[k.index(after: bar)...])\t\(v.fp)\t\(v.sizes.count)\t\(text(v.sizes))\t\(v.sending ?? 0)"
        }.joined(separator: "\n")
        try? body.write(to: storeURL, atomically: true, encoding: .utf8)
    }

    static func record(dest: String, ref: String) -> Record? {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        return records[recordKey(dest, ref)]
    }

    /// The `(fingerprint, windows)` this destination was last given for `ref`, or nil if we have no
    /// record — in which case nothing may be skipped.
    static func progress(dest: String, ref: String) -> (fp: String, windows: Int)? {
        record(dest: dest, ref: ref).map { ($0.fp, $0.sizes.count) }
    }

    /// Record that `windows` leading windows of `ref`, sealed to `fp`, are on `dest`, 8 MB each.
    static func record(dest: String, ref: String, fp: String, windows: Int) {
        record(dest: dest, ref: ref, fp: fp, sizes: Array(repeating: MediaUploadPlan.chunkBytes, count: max(0, windows)))
    }

    /// Record which leading parts of `ref`, sealed to `fp`, are on `dest`, and which size is on its way there.
    static func record(dest: String, ref: String, fp: String, sizes: [Int], sending: Int? = nil) {
        guard !fp.isEmpty, !dest.isEmpty, !ref.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        let k = recordKey(dest, ref), v = Record(fp: fp, sizes: sizes, sending: sending)
        if records[k] == v { return }
        records[k] = v
        while records.count > maxRecords, let victim = records.keys.first(where: { $0 != k }) {
            records.removeValue(forKey: victim)
        }
        saveLocked()
    }

    /// A finished upload needs no resume record; drop it rather than let it age out of the cap.
    static func clear(dest: String, ref: String) {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        guard records.removeValue(forKey: recordKey(dest, ref)) != nil else { return }
        saveLocked()
    }

    /// Test seam: forget everything in memory so the next read comes off `storeURL`.
    static func resetForTesting(storeURL url: URL) {
        lock.lock(); defer { lock.unlock() }
        storeURL = url
        records = [:]
        loaded = false
    }
}

import Foundation

/// The history handoff's wire format — relay keys, request/manifest records, and the page codec
/// (`HistoryHandoff.swift` drives it). Foundation only, so `HavenLogicTests` covers it host-less.
enum HistoryHandoffWire {
    // MARK: keys
    //
    //   history-req/<target>                        the ask (Request)
    //   history-m/<target>/<source>                 one manifest PER SOURCE — two devices holding the
    //                                               history must not overwrite each other's progress
    //   history/<target>/<source>/<run>/<n>         the pages

    static func lane(_ acct: String) -> String { "haven/self/\(acct.lowercased())/" }
    static func requestPrefix(_ acct: String) -> String { lane(acct) + "history-req/" }
    static func requestKey(_ acct: String, _ target: String) -> String { requestPrefix(acct) + target.lowercased() }
    static func manifestPrefix(_ acct: String, _ target: String) -> String {
        lane(acct) + "history-m/\(target.lowercased())/"
    }
    static func manifestKey(_ acct: String, _ target: String, _ source: String) -> String {
        manifestPrefix(acct, target) + source.lowercased()
    }
    static func pageKey(_ acct: String, _ target: String, _ source: String, _ run: String, _ n: Int) -> String {
        lane(acct) + "history/\(target.lowercased())/\(source.lowercased())/\(run)/\(n)"
    }

    /// A source whose manifest hasn't moved for this long is presumed gone (uninstalled, wiped): a
    /// second source may take the request over, and the target may switch to it.
    static let staleSourceMs: UInt64 = 45 * 60 * 1000

    struct Request: Codable {
        var v = 1
        var device: String
        var at: UInt64
        var done: Bool?
        /// The requesting device's account-signed roster wire (base64). The source ingests it before
        /// exporting: a circle whose members are all current seals its key to known DEVICE ids only,
        /// so a source that has never seen the new device would export pages it can't open.
        var roster: String?
        /// The target stopped this request (Cancel transfer on the new device). Sources drop the run
        /// and never serve this `at` again; a fresh request (a new `at`) starts over. Optional, so
        /// older builds decode it — they ignore it and simply keep serving until the request is done.
        var cancelled: Bool?
    }
    struct Manifest: Codable {
        var v = 1
        var run: String
        var source: String
        /// The request (`Request.at`) this run answers — a manifest from an older ask is stale.
        var forRequest: UInt64
        var pages: Int
        var complete: Bool
        /// Last progress, ms. Optional so a manifest without it still decodes (treated as stale).
        var updatedAt: UInt64?
        /// Events the source will send in total (an upper bound) and has sent so far — the target's
        /// progress bar. Optional: older manifests just show an indeterminate bar.
        var totalEvents: Int?
        var servedEvents: Int?
        /// The source stopped serving this request (Cancel transfer on the old device). The target
        /// stops pulling; no other source takes the request over. Optional for older builds.
        var cancelled: Bool?

        func isLive(now: UInt64) -> Bool { complete || now &- (updatedAt ?? 0) < HistoryHandoffWire.staleSourceMs }
    }

    // MARK: per-item media keys (docs/DECISIONS.md D27; core `mediakeys.rs` matches these)
    //
    //   media-keys-req/<target>                      the ask (KeysRequest)
    //   media-keys-m/<target>/<source>               progress (KeysManifest), one per source
    //   media-keys/<target>/<source>/<run>/<n>       the batches, signed and sealed to <target>

    static func keysRequestPrefix(_ acct: String) -> String { lane(acct) + "media-keys-req/" }
    static func keysRequestKey(_ acct: String, _ target: String) -> String {
        keysRequestPrefix(acct) + target.lowercased()
    }
    static func keysManifestPrefix(_ acct: String, _ target: String) -> String {
        lane(acct) + "media-keys-m/\(target.lowercased())/"
    }
    static func keysManifestKey(_ acct: String, _ target: String, _ source: String) -> String {
        keysManifestPrefix(acct, target) + source.lowercased()
    }
    static func keysBatchKey(_ acct: String, _ target: String, _ source: String, _ run: String, _ n: Int) -> String {
        lane(acct) + "media-keys/\(target.lowercased())/\(source.lowercased())/\(run)/\(n)"
    }

    /// Blobs per batch.
    static let keyBatch = 40
    /// The closing bytes of a blob read first: its signature and about fifty recipient entries.
    static let keyTailBytes = 64 * 1024

    /// The most of one blob that is read into memory to find its key, when its closing bytes did
    /// not give it. Handing bytes to the engine copies them, and several lookups run at once:
    /// reading whole videos ran the app out of memory and it aborted.
    static let keyWholeMaxBytes = 32 * 1024 * 1024

    /// May `next` more bytes be added to the `held` already read of one blob?
    static func fitsKeyRead(held: Int, next: Int) -> Bool { next <= keyWholeMaxBytes - held }

    /// Is a blob in `chunks` windows of 8 MB certainly too big to read whole? Asked before any of
    /// it is downloaded.
    static func tooManyChunksToReadWhole(_ chunks: Int) -> Bool {
        chunks > keyWholeMaxBytes / (8 * 1024 * 1024) + 1
    }

    struct KeysRequest: Codable {
        var v = 1
        var device: String
        var at: UInt64
        var done: Bool?
    }

    struct KeysManifest: Codable {
        var v = 1
        var run: String
        var source: String
        var forRequest: UInt64
        var batches: Int
        var complete: Bool
        var updatedAt: UInt64
        var total: Int
        var done: Int
        var missing: Int

        func isLive(now: UInt64) -> Bool {
            complete || now < updatedAt || now - updatedAt < HistoryHandoffWire.staleSourceMs
        }
    }

    /// The end of a chunked blob: the end of the chunk before the last, then the last.
    static func joinTail(before: Data?, last: Data) -> Data {
        guard let before, last.count < keyTailBytes else { return last }
        return Data(before.suffix(keyTailBytes - last.count)) + last
    }

    static func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    /// After the last thing went up, the sending banner stays this long and then goes.
    static let sendingLingerMs: UInt64 = 120 * 1000

    /// Is this device still sending history? A run whose pages are all up is NOT, even though its
    /// record is kept until the other device says it has read everything: a linked browser reads a
    /// few pages and reads on only as its reader scrolls back, so that word may be weeks away, and
    /// the banner sat on the phone the whole time asking to be kept open.
    static func stillSending(hasUnfinishedRun: Bool, mediaAsked: Bool, lastSentAt: UInt64, now: UInt64) -> Bool {
        hasUnfinishedRun || mediaAsked || (lastSentAt > 0 && now >= lastSentAt && now - lastSentAt < sendingLingerMs)
    }

    /// What the mailbox poll does for the hand-off.
    enum PollStep: Equatable { case drive, check, wait }

    /// How often a poll runs a pass of its own while nothing is moving.
    static let idleCheckMs: UInt64 = 60 * 1000

    /// The back-to-back loop is only for a transfer that is moving: it ends at once otherwise. So
    /// when nothing is, the poll runs a pass itself, WHATEVER is still unfinished. Unfinished work
    /// that has gone quiet (a relaunch, a pause over two minutes) is moved again only by a pass.
    static func pollStep(isMoving: Bool, sinceCheckMs: UInt64) -> PollStep {
        if isMoving { return .drive }
        return sinceCheckMs > idleCheckMs ? .check : .wait
    }

    /// Put the items of kept stories where the next batch is taken from, the rest in the order
    /// they had. Kept stories are few and a profile is full of them: at the back of a library's
    /// worth of keys they arrived hours after everything else.
    static func keptNext<T>(_ left: [T], takenFromEnd: Bool, isKept: (T) -> Bool) -> [T] {
        let kept = left.filter(isKept), rest = left.filter { !isKept($0) }
        return takenFromEnd ? rest + kept : kept + rest
    }

    /// What the pages of a history run are worth. 1: others' events signed as the account. Pages
    /// before that lost everything a friend wrote, so a run begun then is sent again.
    static let serveFormat = 1

    /// The order one pass answers its open key requests in, a batch per turn: the latest request
    /// first (the device somebody is most likely looking at), then each of the others, and round
    /// again. Answered one device at a time, a pass's whole budget went to whichever came first.
    static func keyTurns(_ open: [(device: String, requestAt: UInt64)], rounds: Int) -> [String] {
        let order = open.sorted { ($0.requestAt, $1.device) > ($1.requestAt, $0.device) }.map(\.device)
        return (0..<max(rounds, 0)).flatMap { _ in order }
    }

    /// Tag byte of a sealed event envelope (core `TAG_EPOCH_EVENT`) — what progress counts.
    static let eventTag: UInt8 = 0x02
    static func eventCount(_ envelopes: [Data]) -> Int { envelopes.reduce(0) { $0 + ($1.first == eventTag ? 1 : 0) } }

    // MARK: media (direct first, relay fallback)
    //
    //   history-need/<target>/<source>/<run>/<n>              target → source: "I couldn't get page n's
    //                                                         media directly — put it on the relay"
    //   history/<target>/<source>/<run>/m/<ref>/<i>           that media, circle-sealed, 8 MB chunks
    //   history/<target>/<source>/<run>/mready/<n>            source → target: page n's media is up
    //
    // The DIRECT lane is the existing own-device media stream (frame 3 ask → frame 5 chunks sealed
    // with the account's own-media key, over the mesh and iroh). Nothing is copied to a relay unless
    // the new device asks for it, so a handoff between two phones that can reach each other never
    // parks your library on a server.

    static let mediaChunkBytes = 8 * 1024 * 1024

    static func needPrefix(_ acct: String, _ target: String, _ source: String, _ run: String) -> String {
        lane(acct) + "history-need/\(target.lowercased())/\(source.lowercased())/\(run)/"
    }
    static func needKey(_ acct: String, _ target: String, _ source: String, _ run: String, _ page: Int) -> String {
        needPrefix(acct, target, source, run) + String(page)
    }
    static func mediaChunkKey(_ acct: String, _ target: String, _ source: String, _ run: String, _ ref: String, _ i: Int) -> String {
        lane(acct) + "history/\(target.lowercased())/\(source.lowercased())/\(run)/m/\(keySafe(ref))/\(i)"
    }
    static func mediaReadyKey(_ acct: String, _ target: String, _ source: String, _ run: String, _ page: Int) -> String {
        lane(acct) + "history/\(target.lowercased())/\(source.lowercased())/\(run)/mready/\(page)"
    }
    /// Refs are `<kind>:<hash>` — keep relay path segments to plain ASCII (no dots, so no `..`).
    static func keySafe(_ ref: String) -> String {
        String(ref.map { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" ? $0 : "_" })
    }

    /// One media blob a page names: its content ref and plaintext size (progress + wait budgets).
    struct MediaItem: Codable, Equatable { var ref: String; var size: Int64 }
    /// Written by the source once page n's media is on the relay. A ref it no longer holds is simply
    /// absent — the target stops waiting for it.
    struct MediaReady: Codable {
        var v = 1
        var items: [Ready]
        /// Rewritten after EACH upload so the target starts downloading while the rest goes up;
        /// `complete` once the page is done (only then may a missing ref be given up on).
        var complete: Bool?
        struct Ready: Codable { var ref: String; var chunks: Int }
    }

    /// The content refs behind a page's signed media lists: every variant marker (poster, thumb,
    /// preview, original) expands to the blobs it pairs, plain entries pass through. Deduped, in order.
    static func blobRefs(_ entries: [String]) -> [String] {
        var out: [String] = []
        func add(_ r: String) { if !r.isEmpty, !out.contains(r) { out.append(r) } }
        for e in entries {
            if let p = MediaVariants.parsePoster(e) { add(p.video); add(p.poster) }
            else if let t = MediaVariants.parseThumb(e) { add(t.content); add(t.thumb) }
            else if let v = MediaVariants.parsePreview(e) { add(v.content); add(v.preview) }
            else if let o = MediaVariants.parseOriginal(e) { add(o.optimized); add(o.original) }
            else { add(e) }
        }
        return out
    }

    // MARK: page wire format
    //
    //   v1  "HVH1" ‖ u16 circle-id length ‖ circle id ‖ u32 count ‖ count × (u32 length ‖ envelope)
    //   v2  "HVH2" ‖ (v1 body) ‖ u32 media count ‖ count × (u16 ref length ‖ ref ‖ u64 size)
    //
    // One circle per page, so a page that can't be ingested yet (its circle hasn't reached this
    // device) holds back only that circle. v1 pages (rc.1/rc.2 sources) still decode, with no media.

    static let magic = Data("HVH1".utf8)
    static let magicV2 = Data("HVH2".utf8)

    static func encodePage(circleId: String, envelopes: [Data], media: [MediaItem] = []) -> Data {
        var out = magicV2
        let cid = Data(circleId.utf8)
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { out.append(contentsOf: $0) } }
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { out.append(contentsOf: $0) } }
        func u64(_ v: Int64) { withUnsafeBytes(of: UInt64(max(0, v)).littleEndian) { out.append(contentsOf: $0) } }
        u16(cid.count); out.append(cid)
        u32(envelopes.count)
        for e in envelopes { u32(e.count); out.append(e) }
        u32(media.count)
        for m in media { let r = Data(m.ref.utf8); u16(r.count); out.append(r); u64(m.size) }
        return out
    }

    static func decodePage(_ data: Data) -> (circleId: String, envelopes: [Data], media: [MediaItem])? {
        let b = [UInt8](data)
        guard b.count >= 10 else { return nil }
        let head = Data(b[0..<4])
        let v2 = head == magicV2
        guard v2 || head == magic else { return nil }
        var i = 4
        func take(_ n: Int) -> ArraySlice<UInt8>? {
            guard n >= 0, i + n <= b.count else { return nil }
            defer { i += n }
            return b[i..<(i + n)]
        }
        func uint(_ n: Int) -> Int? { take(n).map { s in (0..<n).reduce(0) { $0 | Int(s[s.startIndex + $1]) << (8 * $1) } } }
        guard let cl = uint(2), let cb = take(cl), let cid = String(bytes: cb, encoding: .utf8),
              let count = uint(4) else { return nil }
        var envs: [Data] = []
        envs.reserveCapacity(count)
        for _ in 0..<count {
            guard let n = uint(4), let e = take(n) else { return nil }
            envs.append(Data(e))
        }
        var media: [MediaItem] = []
        if v2 {
            guard let mc = uint(4) else { return nil }
            for _ in 0..<mc {
                guard let rl = uint(2), let rb = take(rl), let ref = String(bytes: rb, encoding: .utf8),
                      let size = uint(8) else { return nil }
                media.append(MediaItem(ref: ref, size: Int64(size)))
            }
        }
        return (cid, envs, media)
    }

    // MARK: cancelling
    //
    // Either device may cancel. The stop travels on the same account lane the handoff uses — the
    // TARGET rewrites its request with `cancelled`, a SOURCE rewrites its manifest with `cancelled` —
    // followed by a frame-36 nudge (mesh / Multipeer / iroh) so an awake peer reads it at once. The
    // nudge carries no authority of its own: only my own devices can write the lane. A peer that is
    // offline reads the record on its next wake; a cancel that couldn't be published yet (no relay)
    // stays queued here and is retried on every tick.
}

/// The cancel bookkeeping of a history handoff — persisted by `HistoryHandoff`, Foundation-only so
/// `HavenLogicTests` drives the state machine without the engine.
struct HandoffCancelLedger: Codable, Equatable {
    /// TARGET: the request (`Want.at`) that was cancelled here or by the source. A pull still in
    /// flight when the cancel lands must never write that request back (no auto-resume).
    var cancelledRequestAt: UInt64?
    /// SOURCE: per target device, the newest request this device will not serve.
    var declined: [String: UInt64] = [:]
    /// Lane records not published yet (the relay was unreachable when the user cancelled).
    var pending: [Signal] = []
    /// "Transfer cancelled", shown until dismissed or a new transfer starts.
    var banner: Banner?

    enum Banner: String, Codable, Equatable { case byThisDevice, byOtherDevice }
    struct Signal: Codable, Equatable { var key: String; var body: Data }

    /// What a source does with a request it finds on the lane.
    enum SourceVerdict: Equatable {
        case serve
        /// The target has everything.
        case finished
        /// The target cancelled it: drop the run, say so.
        case cancelledByTarget
        /// Cancelled earlier (on either end) — ignore it.
        case declined
    }

    /// May the target persist (or keep following) the request made at `at`?
    func acceptsWant(at: UInt64) -> Bool { cancelledRequestAt != at }

    /// May this source keep serving `device`'s request made at `requestAt`?
    func acceptsServe(device: String, requestAt: UInt64) -> Bool {
        guard let d = declined[device.lowercased()] else { return true }
        return requestAt > d
    }

    func verdict(device: String, request: HistoryHandoffWire.Request) -> SourceVerdict {
        if request.done == true { return .finished }
        guard acceptsServe(device: device, requestAt: request.at) else { return .declined }
        return request.cancelled == true ? .cancelledByTarget : .serve
    }

    /// The TARGET's view: did any source cancel the request made at `requestAt`?
    static func sourceCancelled(_ manifests: [HistoryHandoffWire.Manifest], requestAt: UInt64) -> Bool {
        manifests.contains { $0.cancelled == true && $0.forRequest >= requestAt }
    }

    /// TARGET cancels the request made at `requestAt`. `remote`: a source cancelled it — nothing to
    /// tell anyone (the source already knows), the request just stops here.
    mutating func cancelAsTarget(account: String, me: String, requestAt: UInt64, remote: Bool) {
        cancelledRequestAt = requestAt
        banner = remote ? .byOtherDevice : .byThisDevice
        guard !remote else { return }
        let req = HistoryHandoffWire.Request(device: me.lowercased(), at: requestAt, cancelled: true)
        if let body = try? JSONEncoder().encode(req) {
            enqueue(Signal(key: HistoryHandoffWire.requestKey(account, me), body: body))
        }
    }

    /// One run a SOURCE is stopping.
    struct Run: Equatable {
        var device: String
        var requestAt: UInt64
        var run: String
        var pages: Int
        var totalEvents: Int
        var servedEvents: Int
    }

    /// SOURCE stops serving `runs`. `remote`: the target cancelled — decline it, publish nothing.
    mutating func cancelAsSource(account: String, me: String, runs: [Run], remote: Bool, now: UInt64) {
        for r in runs {
            let dev = r.device.lowercased()
            declined[dev] = max(declined[dev] ?? 0, r.requestAt)
            guard !remote else { continue }
            let m = HistoryHandoffWire.Manifest(run: r.run, source: me.lowercased(), forRequest: r.requestAt,
                                                pages: r.pages, complete: false, updatedAt: now,
                                                totalEvents: r.totalEvents, servedEvents: r.servedEvents,
                                                cancelled: true)
            if let body = try? JSONEncoder().encode(m) {
                enqueue(Signal(key: HistoryHandoffWire.manifestKey(account, dev, me), body: body))
            }
        }
        if !runs.isEmpty { banner = remote ? .byOtherDevice : .byThisDevice }
    }

    /// A new transfer starts (this device asks again): its `at` is fresh, so the old cancel doesn't
    /// apply to it — but `cancelledRequestAt` stays, so a pull of the OLD request still in flight
    /// can't write it back. Only the banner goes.
    mutating func startedAgain() { banner = nil }

    mutating func published(_ s: Signal) { pending.removeAll { $0 == s } }

    /// One record per key: a newer cancel for the same key replaces the queued one.
    private mutating func enqueue(_ s: Signal) {
        pending.removeAll { $0.key == s.key }
        pending.append(s)
    }
}

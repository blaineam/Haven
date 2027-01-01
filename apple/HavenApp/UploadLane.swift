import Foundation

// Pure decisions behind uploading what someone just posted, and how that is counted. Foundation only,
// so HavenLogicTests covers them on the host Mac.
//
// Field report (Dec 29, 2026): a post with several videos sat at "Uploading" for 43 minutes on the
// relay's own Wi-Fi while a photo post went through at once. What the old queue did:
//
//   • One file was copied to EVERY relay the phone knows, one after another, before it counted as
//     uploaded and before the next file started. A video to a slow or half-reachable relay takes
//     minutes; a photo hides it. Now the first copy a friend can fetch finishes the job
//     (`UploadDestinations`), and the other copies are made afterwards, beside newer uploads.
//   • When the relay could not be reached, every waiting file was given its own growing wait, twice
//     per try: 20 seconds, 4 minutes, 16 minutes, an hour. A relay that is away is not each file's
//     fault: now the whole lane waits briefly and one file asks again (`UploadOutage`).
//   • Files went in post order, so photos stood behind the videos picked before them.
//   • Every number on screen counted something else (`UploadTally`).

/// The wait of the whole just-posted lane while no relay can be reached.
struct UploadOutage: Equatable, Sendable {
    static let gapsMs: [UInt64] = [3_000, 5_000, 10_000, 20_000, 30_000]
    private(set) var tries = 0
    private(set) var until: UInt64 = 0

    var active: Bool { tries > 0 }
    /// Milliseconds until the next try; 0 = go now.
    func wait(nowMs: UInt64) -> UInt64 {
        // A clock set back must not turn a short wait into a long one.
        until > nowMs ? min(until - nowMs, Self.gapsMs.last ?? 0) : 0
    }
    /// No relay answered. Returns how long to wait.
    mutating func noAnswer(nowMs: UInt64) -> UInt64 {
        let gap = Self.gapsMs[min(tries, Self.gapsMs.count - 1)]
        tries += 1
        until = nowMs &+ gap
        return gap
    }
    /// A relay answered, or there is a new reason to think one will (the network changed, the app was opened).
    mutating func clear() { self = UploadOutage() }
}

/// What one try at a just-posted file came to.
enum FreshCopy: Equatable, Sendable {
    /// Somewhere a friend can fetch it. `more`: other relays should still get a copy.
    case landed(more: Bool)
    /// A relay answered and this file still did not get across: the file's own problem.
    case failed
    /// Nothing answered: nobody's fault but the connection's.
    case unreachable
}

/// Why the last try at a file did not get it across. A post that only ever said "Uploading" gave its author
/// nothing to act on, and nothing to report. Most useful first: that one is shown when files differ.
enum UploadTrouble: Int, CaseIterable, Sendable {
    /// No room here for the encrypted copy that is uploaded.
    case deviceFull
    /// The relay is below the free space its owner's disk must keep.
    case relayFull
    /// Not on this device any more, and on no relay that answered.
    case fileMissing
    /// The circle's relay knows who is asking and goes on refusing.
    case refused
    /// The circle's relay goes on failing to verify what this device signs: a clock that is off, most of all.
    case unverified
    /// It could not be encrypted, or the relay turned this one file down.
    case fileTrouble

    var isRefusal: Bool { self == .refused || self == .unverified }

    static func worst(_ all: [UploadTrouble]) -> UploadTrouble? { all.min { $0.rawValue < $1.rawValue } }

    /// What an answer to an upload says about the FILE. nil = nothing: the connection's or the relay's trouble.
    static func answer(status: Int) -> UploadTrouble? {
        switch status {
        case 507: return .relayFull
        case 413: return .fileTrouble
        default: return nil
        }
    }

    /// Tries before a file that is nowhere stops holding back the post it belongs to.
    static let triesBeforeLost = 3
}

/// A relay takes only so many requests from one device in five minutes. Asking for everything as fast as it goes used
/// that up on a long absence, and then the relay turned down whatever came next, files just posted too. So the posts of
/// a long absence take a good half of it, what is looked at has its own share beyond that, and there is always room for
/// what is sent and for the lists that bring news.
struct RequestPace {
    static let window: TimeInterval = 300
    private static let slotSeconds: TimeInterval = 10
    /// The ceiling of relays that don't say theirs (`X-Haven-Requests`).
    private(set) var ceiling = 4_096
    private var slots: [(began: Date, count: Int)] = []
    private var restUntil = Date.distantPast

    var forCatchingUp: Int { ceiling * 6 / 10 }
    var forLooking: Int { ceiling * 85 / 100 }
    /// Posts a pass may always take, however many came before: news must not wait for an old backlog.
    static let always = 20

    private mutating func inWindow(_ now: Date) -> Int {
        slots.removeAll { now.timeIntervalSince($0.began) > Self.window + Self.slotSeconds }
        return slots.reduce(0) { $0 + $1.count }
    }
    mutating func sent(_ n: Int = 1, at now: Date) {
        guard let last = slots.last, now.timeIntervalSince(last.began) < Self.slotSeconds else {
            slots.append((now, n)); return
        }
        slots[slots.count - 1].count += n
    }
    /// How many of `wanted` waiting posts to fetch now. They count as asked for from here on.
    mutating func take(_ wanted: Int, at now: Date) -> Int {
        let room = now < restUntil ? 0 : forCatchingUp - inWindow(now)
        let n = min(wanted, max(Self.always, room))
        sent(n, at: now)
        return n
    }
    /// The share for catching up is used up: the next lot comes with a later poll, not at once.
    mutating func spent(at now: Date) -> Bool { now < restUntil || inWindow(now) >= forCatchingUp }
    /// Whether a photo, a video or a look at what the relay holds may be asked for now.
    mutating func mayLook(at now: Date) -> Bool { now >= restUntil && inWindow(now) < forLooking }
    /// The relay says it is too much.
    mutating func usedUp(at now: Date) { restUntil = now.addingTimeInterval(15) }
    mutating func allows(_ n: Int) { if n >= 1_000 { ceiling = min(n, 1_000_000) } }
}

/// A relay that turns files down, one after the other. Usually that ends by itself within seconds.
struct RefusalStreak {
    static let tries = 3, seconds: TimeInterval = 60
    /// After so long without one, the next refusal starts a new count.
    static let forgotten: TimeInterval = 600
    private var first: Date?, last: Date?, count = 0

    /// One more. True once it is no passing thing any more.
    mutating func note(at now: Date, patience: TimeInterval = seconds) -> Bool {
        if let last, now.timeIntervalSince(last) > Self.forgotten { self = RefusalStreak() }
        let since = first ?? now
        first = since; last = now; count += 1
        return count >= Self.tries && now.timeIntervalSince(since) >= patience
    }
    mutating func age(by seconds: TimeInterval) { first = first?.addingTimeInterval(-seconds) }
}

/// The relay answered, and will not store this file now. Not an outage: its address stays open for the files
/// behind this one, and asking the same relay another way changes nothing.
struct UploadRefused: Error { let trouble: UploadTrouble }

/// Where the first copy of a just-posted file goes.
enum UploadDestinations {
    struct Relay: Equatable, Sendable {
        var id: String
        /// Serves the circle, so its members look there.
        var servesCircle: Bool
        /// It has an address on the network we are on, and that address is not in its pause.
        var near = false
        /// It has a public address that is not in its pause.
        var publicAddress = false
        /// It failed a moment ago and is being left alone.
        var pausing = false
    }

    /// Fastest first: the relay on this network, then one with a public address, then the rest; a pausing one
    /// last. Relays that don't serve the circle come after all that do: they are only a fallback.
    static func order(_ relays: [Relay]) -> [String] {
        func rank(_ r: Relay) -> Int {
            (r.servesCircle ? 0 : 10) + (r.pausing ? 3 : r.near ? 0 : r.publicAddress ? 1 : 2)
        }
        return relays.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element.id)
    }

    /// Try the destinations in order until one holds a copy.
    /// `copy` answers whether the file is there now, and whether the destination answered at all.
    static func firstCopy(to order: [String],
                          copy: (String) async -> (landed: Bool, answered: Bool)) async -> (at: String?, answered: Bool) {
        var answered = false
        for dest in order {
            let r = await copy(dest)
            answered = answered || r.answered
            if r.landed { return (dest, true) }
        }
        return (nil, answered)
    }
}

/// How long an HTTP upload of `bytes` may go without an answer. A flat two minutes meant that an address on the
/// home network, asked from anywhere else, held the queue for two minutes over a one-byte marker.
enum UploadPatience {
    /// What is large gets more from the start: once it is handed to the system nothing is heard until all of it is there,
    /// and on two bars a quarter of a megabyte is half a minute. (Its marker went first and proved the address.)
    static func seconds(bytes: Int) -> TimeInterval { min(120, (bytes >= 65_536 ? 45 : 10) + Double(max(0, bytes)) / 65_536) }
    /// Pauses before a part of a file is sent again. One dropped packet on Wi-Fi used to shut the relay's
    /// address for a minute and fail everything waiting behind it.
    static let partRetryGapsMs: [UInt64] = [400, 1_500]
    /// A connection that dropped, yes. Not one that hung (it took its time already), that does not exist, or a
    /// relay that said no.
    static func worthAnotherTry(_ error: Error) -> Bool {
        guard let e = error as? URLError else { return false }
        return [.networkConnectionLost, .badServerResponse, .cannotParseResponse, .secureConnectionFailed].contains(e.code)
    }
    /// Pauses before a relay that says it is busy is asked again.
    static let busyGapsMs: [UInt64] = [1_000, 3_000]
    /// No part of a file across for this long: the try is given up. Long, because one part over a bad connection is
    /// minutes of honest work.
    static let silenceMs: UInt64 = 600_000

    /// `work`'s answer, or `silent` once `progress` has not changed for `ms`.
    @MainActor
    static func unlessSilent<T: Sendable>(for ms: UInt64, every tickMs: UInt64 = 5_000, work: Task<T, Never>, silent: T,
                                          progress: @escaping @MainActor () -> Int) async -> T {
        let once = Once<T>()
        return await withCheckedContinuation { c in
            once.waiting = c
            Task { @MainActor in once.answer(await work.value) }
            Task { @MainActor in
                var seen = progress(), still: UInt64 = 0
                while once.waiting != nil {
                    try? await Task.sleep(nanoseconds: tickMs * 1_000_000)
                    let now = progress()
                    if now != seen { seen = now; still = 0 } else { still += tickMs }
                    if still >= ms { work.cancel(); once.answer(silent) }
                }
            }
        }
    }
    @MainActor private final class Once<T: Sendable> {
        var waiting: CheckedContinuation<T, Never>?
        func answer(_ v: T) { waiting?.resume(returning: v); waiting = nil }
    }

    /// The longest a just-posted file waits after a failure of its own.
    static let freshWaitMs: UInt64 = 60_000
    /// Between two just-posted files: next to nothing, unless uploading has to make room
    /// (`HeavyWorkPolicy.Conditions.slowFreshUploads`).
    static func restMs(_ c: HeavyWorkPolicy.Conditions) -> UInt64 { c.slowFreshUploads ? 2_000 : 30 }
}

/// Getting something small out at once. Field report (Jan 1, 2027): a small post waited about two minutes for a relay.
/// Every way to a relay was tried only after the one before it had run out of time (10 s for an address, up to 30 s for
/// a direct connection), every relay after the one before it, and an address that had failed a moment earlier, for
/// whatever reason, was not asked at all for a minute. Now the next way starts beside the first after a moment.
enum QuickSend {
    /// Another relay beside the one that says nothing.
    static let nextRelayMs: UInt64 = 2_000
    /// Once one relay has it, the others get this long before the post counts as sent. They go on all the same.
    static let othersMs: UInt64 = 1_000
    /// Nothing answers at all: wait a little and begin anew, rather than sit out every time limit there is.
    static let giveUpMs: UInt64 = 12_000
    /// For one relay: when the next way to it is tried beside the first (a new connection, its other address, the direct
    /// connection), and when it counts as silent. What is not that small gets longer, or a poor connection would carry it
    /// two and three times and never get one through.
    static func time(bytes: Int) -> (nextWayMs: UInt64, giveUpMs: UInt64) {
        let onTwoBars = UInt64(max(0, bytes)) * 1_000 / 8_192
        return (2_500 + onTwoBars, giveUpMs + 4 * onTwoBars)
    }
    /// The longest something posted waits between two tries while Haven runs.
    static let retryCapSecs: UInt64 = 30

    /// Ways to one relay, in the order they are tried.
    enum Way: Equatable, Sendable {
        case address(String)
        /// The same address over a new connection. One that died unnoticed, in a pocket or with a change of network, takes
        /// what it is given and never answers.
        case again(String)
        case direct
    }
    /// `resting`: addresses that failed a moment ago. They come last, but they do come: what failed for a poll in a dead
    /// spot says nothing about now.
    static func ways(_ addresses: [String], resting: Set<String>) -> [Way] {
        let open = addresses.filter { !resting.contains($0) }
        var out: [Way] = []
        for (i, a) in open.enumerated() {
            out.append(.address(a))
            if i == 0 { out.append(.again(a)) }
        }
        return out + [.direct] + addresses.filter(resting.contains).map(Way.address)
    }

    /// When a photo that says nothing is sent a second time, over a new connection. Three times what it should take, so
    /// that a slow connection is not made to carry it twice. nil = never: what is large goes in parts.
    static func secondTryMs(bytes: Int, rate: Double?) -> UInt64? {
        guard bytes >= 65_536, bytes <= 1_048_576 else { return nil }
        return UInt64(1_000 * (6 + 3 * Double(bytes) / max(1, rate ?? 98_304)))
    }

    private enum RaceEvent<T: Sendable>: Sendable { case ended(Int, T), next(Int), over }
    /// Run `tries` side by side, each begun `gapMs` after the one before it, or at once when none is running any more.
    /// Returns what there is as soon as it is `enough`, all have ended or `capMs` is over. Once it is enough, the others
    /// get `graceMs`. Those still running then are cancelled, or left to finish by themselves (`letFinish`).
    @MainActor
    static func race<T: Sendable>(_ tries: [@MainActor () async -> T], gapMs: UInt64, capMs: UInt64, graceMs: UInt64 = 0,
                                  letFinish: Bool = false, enough: @MainActor ([Int: T]) -> Bool) async -> [Int: T] {
        let (events, tell) = AsyncStream<RaceEvent<T>>.makeStream()
        var running: [Int: Task<Void, Never>] = [:], clocks: [Task<Void, Never>] = [], got: [Int: T] = [:], begun = 0
        func tellIn(_ ms: UInt64, _ e: RaceEvent<T>) {
            clocks.append(Task { if (try? await Task.sleep(nanoseconds: ms * 1_000_000)) != nil { tell.yield(e) } })
        }
        func begin() {
            let i = begun, work = tries[i]
            begun += 1
            running[i] = Task { @MainActor in tell.yield(.ended(i, await work())) }
            if gapMs > 0, begun < tries.count { tellIn(gapMs, .next(begun)) }
        }
        guard !tries.isEmpty else { return [:] }
        tellIn(capMs, .over)
        repeat { begin() } while gapMs == 0 && begun < tries.count
        var settled = false
        loop: for await e in events {
            switch e {
            case .ended(let i, let v):
                running[i] = nil
                got[i] = v
                if !settled, enough(got) {
                    settled = true
                    if graceMs > 0 { tellIn(graceMs, .over) }
                }
                if settled, graceMs == 0 || running.isEmpty { break loop }
                if running.isEmpty {
                    guard begun < tries.count else { break loop }
                    begin()
                }
            case .next(let i): if !settled, i == begun { begin() }
            case .over: break loop
            }
        }
        clocks.forEach { $0.cancel() }
        if !letFinish || Task.isCancelled { running.values.forEach { $0.cancel() } }
        return got
    }
}

/// Counting uploads the way a person counts them: photos and videos, never the previews, stills and
/// markers that travel with each. The pill said "49" for a post of about fifteen, while the page behind it and the
/// relay page each counted something else.
enum UploadTally {
    /// The photo or video that `ref` belongs to (itself, when it is one).
    static func item(of ref: String, in media: [String]) -> String {
        for m in media {
            if let p = MediaVariants.parsePoster(m), p.poster == ref { return p.video }
            if let t = MediaVariants.parseThumb(m), t.thumb == ref { return t.content }
            if let v = MediaVariants.parsePreview(m), v.preview == ref { return v.content }
            if let o = MediaVariants.parseOriginal(m), o.original == ref { return o.optimized }
        }
        return ref
    }

    /// Order of upload: what fills the placeholders, then photos, then videos, then originals. A photo must not
    /// stand behind the video picked before it.
    static func rank(of ref: String, in media: [String]) -> Int {
        switch MediaVariants.role(of: ref, in: media) {
        case .preview, .thumb, .poster: return 0
        case .original: return 3
        case .content, nil: return ref.hasPrefix("vid_") ? 2 : 1
        }
    }

    /// Photos, videos and files of a post or message, in its order.
    static func items(in media: [String]) -> [String] {
        var seen = Set<String>()
        return MediaVariants.displayRefs(media).filter { !isMarker($0) && seen.insert($0).inserted }
    }

    /// Everything `media` names that carries bytes: the listed blobs and those named only inside a marker.
    static func blobs(in media: [String]) -> [String] {
        var seen = Set<String>()
        return (MediaVariants.allPreviews(in: media) + MediaVariants.allThumbs(in: media)
                + MediaVariants.uploadOrder(media)).filter { seen.insert($0).inserted }
    }

    /// How many of its photos and videos are there whole. `there` answers for one blob.
    static func count(_ media: [String], there: (String) -> Bool) -> (done: Int, total: Int) {
        let all = items(in: media)
        var missing = Set<String>()
        for b in blobs(in: media) where !there(b) { missing.insert(item(of: b, in: media)) }
        return (all.filter { !missing.contains($0) }.count, all.count)
    }

    private static func isMarker(_ ref: String) -> Bool {
        guard let i = ref.firstIndex(of: ":") else { return false }
        return ref.distance(from: ref.startIndex, to: i) > 1
    }
}

/// The uploads under way in bytes, until all of them are done: what the ring off screen goes by. Counted in files, the
/// still of a video, through in a second, was as much as the video.
struct UploadBytes: Equatable, Sendable {
    private var sizes: [String: Int64] = [:]
    private(set) var left: Int64 = 0
    var total: Int64 { sizes.values.reduce(0, +) }

    /// `waiting`: one key for each upload that is not through. `size` is asked once for each.
    mutating func update(waiting: [String], size: (String) -> Int64) {
        guard !waiting.isEmpty else { self = UploadBytes(); return }
        for k in waiting where sizes[k] == nil { sizes[k] = max(1, size(k)) }
        left = Set(waiting).reduce(0) { $0 + (sizes[$1] ?? 0) }
    }
}

/// "3 of 14", per circle: the photos and videos of the uploads under way, until all of them are done.
struct UploadBatch: Equatable, Sendable {
    private var items: [String: Set<String>] = [:]

    /// `waiting`: what is still to upload now, per circle.
    mutating func update(waiting: [String: Set<String>]) {
        items = waiting.filter { !$0.value.isEmpty }.reduce(into: [:]) { out, e in
            out[e.key] = (items[e.key] ?? []).union(e.value)
        }
    }
    func total(_ circleId: String) -> Int { items[circleId]?.count ?? 0 }
    var totals: [String: Int] { items.mapValues(\.count) }
}

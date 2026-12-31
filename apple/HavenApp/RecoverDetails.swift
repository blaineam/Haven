import AVFoundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// "Recover details": give a post back what too much compression took from it. For each photo or video the original is
/// looked for (a larger copy Haven still has, then the photo library), compressed again with today's settings, and
/// put in the same post by a silent edit: same place, date, comments and reactions, no alert.
///
/// `RecoverMatch` holds the rules, `RecoverFlow` the order of the steps. This is the part that does them. One at a
/// time, only while Haven is open; what is left goes on by itself the next time.
@MainActor
final class RecoverDetails: ObservableObject {
    static let shared = RecoverDetails()

    enum Step: Equatable {
        case waiting, looking, downloading(Double)
        /// How far through a long video, when it is one.
        case comparing(Double?)
        case compressing(RecoverPace)
        case finished(RecoverFlow.Result)
    }
    enum Pause: Equatable { case call, heat }

    /// Where each photo or video stands. Only those asked for since Haven was opened.
    @Published private(set) var steps: [String: Step] = [:]
    /// Those, in the order they were asked for.
    @Published private(set) var order: [String] = []
    @Published private(set) var running = false
    @Published private(set) var pause: Pause?
    @Published private(set) var access: RecoverAccess?
    /// My videos and photos that may lack detail, newest first. nil = not looked yet.
    @Published private(set) var offered: [String]?
    @Published private(set) var scanning = false
    /// What they weigh, as far as looked at.
    @Published private(set) var bytes: [String: Int] = [:]
    /// Videos and photos asked for since the last time nothing was running, for "3 of 10".
    private(set) var batch: [String] = []
    /// The person has to say whether these are the same.
    @Published private(set) var asking: [String: RecoverSource] = [:]

    var library: RecoverLibrary = PhotosRecoverLibrary()
    private(set) var ledger: RecoverLedger
    private let file: URL
    @Published private(set) var stopping = false
    /// Files fetched while comparing, so that the one that matched isn't fetched twice.
    private var fetched: [String: URL] = [:]
    private var originals: [String: Original] = [:]
    private var single = false
    /// The one under way.
    private var current: String?
    private var lastLook = 0.0

    init(file: URL? = nil) {
        let at = file ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("haven-recover.json")
        self.file = at
        ledger = (try? Data(contentsOf: at)).flatMap { try? JSONDecoder().decode(RecoverLedger.self, from: $0) } ?? RecoverLedger()
        ledger.use(settings: Self.settings)
        asking = ledger.asking
    }

    /// Changes whenever new photos or videos are compressed differently.
    static let settings = "\(VideoEncoderTargets.quality(.standard)) \(VideoEncoderTargets.limits(.standard).short) \(MediaOptimizationTarget.imageMaxDimension) \(MediaOptimizationTarget.imageQuality)"

    private func change(_ edit: @MainActor (inout RecoverLedger) -> Void) {
        var next = ledger
        edit(&next)
        next.trim()
        guard next != ledger else { return }
        ledger = next
        if asking != next.asking { asking = next.asking }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let d = try? JSONEncoder().encode(next) else { return }
        try? d.write(to: file, options: .atomic)
        BackupPolicy.setExcluded(file, true)      // names files of this device only
    }

    func wipe() {
        stopping = true
        ledger = RecoverLedger()
        ledger.use(settings: Self.settings)
        asking = [:]; steps = [:]; order = []; offered = nil; measured = []; bytes = [:]; batch = []
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: Self.stills)
        try? FileManager.default.removeItem(at: Self.pieces)
    }

    // MARK: files the clean-ups must leave

    /// Stems of files that look unused and are not, yet.
    func neededStems() -> Set<String> {
        let waiting = Set(HeldPostStore.shared.items.flatMap { $0.needs ?? [] })
        return Set(ledger.neededFiles(waiting: waiting).flatMap { MediaStore.storedStems(for: $0) })
    }

    /// Made by this from an original: re-optimizing has nothing to add.
    func isRecovered(_ ref: String) -> Bool { ledger.settled[ref] == .recovered }

    // MARK: where a picked photo came from

    private static let sourcesKey = "haven.media.photoSources"
    /// Remember which photo library item a draft's file was made from. Stays on this device.
    static func remember(_ refs: [String], from asset: String?) {
        guard let asset, !asset.isEmpty else { return }
        let real = MediaVariants.displayRefs(refs).filter { !MediaStore.isSynthetic($0) && !PendingAttachment.isPending($0) }
        guard !real.isEmpty else { return }
        var all = (SpilledDefaults.shared.dictionary(forKey: sourcesKey) as? [String: String]) ?? [:]
        if all.count > 4000 { all = Dictionary(uniqueKeysWithValues: Array(all.suffix(2000))) }
        for r in real { all[r] = asset }
        SpilledDefaults.shared.set(all, forKey: sourcesKey)
    }
    /// A trimmed copy comes from the same item.
    static func carryOver(from old: String, to new: String) { remember([new], from: source(of: old)) }
    static func source(of ref: String) -> String? {
        let all = (SpilledDefaults.shared.dictionary(forKey: sourcesKey) as? [String: String]) ?? [:]
        var at = ref
        let before = Dictionary(ReplacedMedia.all().filter { !$0.value.isEmpty }.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })
        for _ in 0..<8 {
            if let s = all[at] { return s }
            guard let larger = before[at], larger != at else { return nil }
            at = larger
        }
        return nil
    }

    // MARK: what there is to do

    /// The photos and videos of one post that this can be tried on.
    static func refs(in media: [String]) -> [String] {
        MediaVariants.displayRefs(media).filter { ref in
            guard !MediaStore.isSynthetic(ref), let kind = MediaKind(ref: ref) else { return false }
            return kind == .image || kind == .video
        }
    }

    /// Go through everything I shared for what may lack detail.
    func scan() async {
        guard !scanning, !running else { return }
        scanning = true
        defer { scanning = false }
        access = await library.access(asking: false)
        var newest: [String: UInt64] = [:]
        for t in await FeedStore.shared.reoptimizeTargets() {
            for ref in Self.refs(in: t.media) { newest[ref] = max(newest[ref] ?? 0, t.createdAtMs) }
        }
        let shrunk = Set(ReplacedMedia.all().values)
        let done = ledger.settled
        let here: [(ref: String, url: URL, at: UInt64)] = newest.compactMap { ref, at in
            guard done[ref] == nil, let url = MediaStore.shared.storagePath(for: ref), MediaStore.shared.hasLocalFile(ref) else { return nil }
            return (ref, url, at)
        }
        let found = await Task.detached(priority: .userInitiated) {
            var out: [(ref: String, at: UInt64, bytes: Int)] = []
            for f in here {
                guard let m = await RecoverFrames.measure(f.url, video: MediaKind(ref: f.ref) == .video) else { continue }
                if shrunk.contains(f.ref) || RecoverMatch.mayLackDetail(m.facts, codec: m.codec) { out.append((f.ref, f.at, m.bytes)) }
            }
            return out.sorted { $0.at > $1.at }
        }.value
        for f in found { bytes[f.ref] = f.bytes }
        offered = found.map(\.ref)
    }

    /// Start on these, first come first served. `one`: from a single post, so its owner is watching.
    func start(_ refs: [String], one: Bool = false) async {
        access = await library.access(asking: true)
        // One this already recovered, or one that waits for its turn or an answer, isn't started again.
        let more = refs.filter { ledger.settled[$0] != .recovered && ledger.asking[$0] == nil }
        for r in refs where ledger.settled[r] == .recovered && steps[r] == nil { steps[r] = .finished(.fine) }
        for r in more { steps[r] = .waiting }
        order += refs.filter { !order.contains($0) }
        weigh(refs)
        if !running { batch = [] }
        batch += more.filter { !batch.contains($0) }
        change { l in
            l.queue = one ? more + l.queue.filter { !more.contains($0) } : l.queue + more.filter { !l.queue.contains($0) }
            for r in more { l.settled[r] = nil }      // asked for by hand: look again
        }
        single = one
        go()
    }

    private func weigh(_ refs: [String]) {
        for r in refs where bytes[r] == nil {
            guard let u = MediaStore.shared.storagePath(for: r), let n = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { continue }
            bytes[r] = n
        }
    }

    var tally: RecoverTally {
        var results: [String: RecoverFlow.Result] = [:]
        let queue = Set(ledger.queue)
        for r in batch where !queue.contains(r) { if case .finished(let f) = steps[r] { results[r] = f } }
        return RecoverTally(order: batch, waiting: queue, results: results, bytes: bytes)
    }

    /// A new copy was made and thrown away; the person looked at both and wants it all the same.
    func useAnyway(_ ref: String) {
        guard case .finished(.noGain(let why)) = steps[ref] else { return }
        change { l in
            l.insisted = (l.insisted ?? [:]).merging([ref: why.source]) { $1 }
            l.settled[ref] = nil
            l.queue = l.queue.filter { $0 != ref } + [ref]
        }
        steps[ref] = .waiting
        if !running { batch = [] }
        batch = batch.filter { $0 != ref } + [ref]
        single = !running
        go()
    }

    func stop() {
        stopping = true
        change { $0.queue = [] }
        for (r, s) in steps where s == .waiting { steps[r] = nil }
    }

    /// From the heartbeat: go on with what quitting or leaving Haven cut short.
    func carryOn() {
        guard !running, FeedStore.shared.appIsForeground, !DemoEnv.isDemo else { return }
        checkSizes()
        let left = !ledger.queue.isEmpty
        // Made, but the post could not be changed then.
        let now = ProcessInfo.processInfo.systemUptime
        guard left || (!ledger.made.isEmpty && now - lastLook > 300) else { return }
        lastLook = now
        if !left { change { l in l.queue = Array(l.made.keys) } }
        go()
    }

    // MARK: copies that came out far too large

    /// Copies looked at since Haven was opened.
    private var measured: Set<String> = []
    private var checking = false

    /// 2.4.4 (744) could put a copy in a post that was many times larger than a video of its length may be, and every
    /// friend loads that. Those get a right-sized one, with nothing to press and no alert. Only copies this made, never
    /// another post. `asked`: Recover details is open on the screen; else it waits for Wi-Fi, since the new one is sent.
    func checkSizes(asked: Bool = false) {
        guard !checking, !DemoEnv.isDemo, asked || HeavyWorkMonitor.current.onWiFi else { return }
        let waiting = Set(HeldPostStore.shared.items.flatMap { $0.needs ?? [] })
        let look = Set(ledger.replaced.values).subtracting(measured).filter { MediaKind(ref: $0) == .video && MediaStore.shared.hasLocalFile($0) }
        let spent = (ledger.spent ?? []).filter { !waiting.contains($0) }
        guard !look.isEmpty || !spent.isEmpty else { return }
        checking = true
        Task { @MainActor in
            defer { checking = false }
            measured.formUnion(look)
            var found: [String] = []
            for ref in look.sorted() {
                guard let m = await RecoverFrames.measure(postedURL(ref), video: true) else { continue }
                if !RecoverMatch.isWithinLimit(m.facts, bytes: m.bytes) { found.append(ref) }
            }
            guard FeedStore.shared.engineForUploads != nil, !MediaSweepGuard.isHeld() else { return measured.subtract(look) }
            let used = Set(await FeedStore.shared.reoptimizeTargets().flatMap(\.media))
            // Nobody waits for these and no post shows them: hundreds of megabytes for nothing.
            for ref in spent where !used.contains(ref) { MediaStore.shared.delete(ref) }
            let queue = found.filter { used.contains($0) && !ledger.queue.contains($0) }
            change { l in
                if !spent.isEmpty { l.spent = (l.spent ?? []).filter { !spent.contains($0) } }
                l.queue = (running ? Array(l.queue.prefix(1)) : []) + queue + l.queue.dropFirst(running ? 1 : 0)
            }
            guard !queue.isEmpty else { return }
            HavenLog.sync("recover: \(queue.count) copies are too large for their length, making them again")
            for ref in queue { steps[ref] = .waiting }
            order = queue + order.filter { !queue.contains($0) }
            if !running { batch = [] }
            batch += queue.filter { !batch.contains($0) }
            go(awake: asked)
        }
    }

    /// The person looked at both pictures.
    func answer(_ ref: String, same: Bool) {
        guard let source = ledger.asking[ref] else { return }
        change { l in
            l.asking[ref] = nil
            if !same { l.settled[ref] = .left }
        }
        guard same else { steps[ref] = nil; offered?.removeAll { $0 == ref }; return }
        approved[ref] = source
        change { l in l.queue = [ref] + l.queue.filter { $0 != ref } }
        steps[ref] = .waiting
        go()
    }

    /// The person picked the original by hand. False: it shows something else.
    func use(_ url: URL, for ref: String) async -> Bool {
        let video = MediaKind(ref: ref) == .video
        guard let mine = await posted(ref), let theirs = await RecoverFrames.measure(url, video: video) else { TempSweep.discardIfTemp(url); return false }
        var source = RecoverSource(place: .file(url.path), facts: theirs.facts, start: nil)
        let at = video ? RecoverMatch.moments(mine.facts.seconds) : [0]
        let looks = await RecoverFrames.looks(postedURL(ref), video: video, at: at)
        var verdict = RecoverMatch.Verdict.different
        if !video || RecoverMatch.sameLength(mine.facts.seconds, theirs.facts.seconds) {
            verdict = RecoverMatch.judge(posted: looks, found: await RecoverFrames.looks(url, video: video, at: at), video: video)
        } else if RecoverMatch.couldContain(theirs.facts.seconds, mine.facts.seconds) {
            (verdict, source.start) = await part(of: url, looks: looks, at: at, seconds: mine.facts.seconds)
        }
        guard verdict != .different else { TempSweep.discardIfTemp(url); return false }
        approved[ref] = source
        change { l in l.queue = [ref] + l.queue.filter { $0 != ref }; l.settled[ref] = nil }
        steps[ref] = .waiting
        single = true
        go()
        return true
    }
    private var approved: [String: RecoverSource] = [:]

    // MARK: the work

    /// `awake`: someone asked for this and watches, so the screen stays on.
    private func go(awake: Bool = true) {
        guard !running else { return }
        running = true
        stopping = false
        Task { @MainActor in
            #if os(iOS)
            let before = UIApplication.shared.isIdleTimerDisabled
            if awake { UIApplication.shared.isIdleTimerDisabled = true }
            defer { if awake { UIApplication.shared.isIdleTimerDisabled = before } }
            #endif
            var tries: [String: Int] = [:]
            while !stopping, let ref = ledger.queue.first {
                if !order.contains(ref) { order.append(ref) }
                if !batch.contains(ref) { batch.append(ref) }
                current = ref
                weigh([ref])
                await untilCalm()
                await AppPresence.shared.untilOpen()
                if stopping { break }
                let result = await flow().recover(ref, approved: approved[ref])
                forgetFetched()
                // Cut short by leaving Haven: the same one again, when it is open.
                if result == .later(.interrupted), tries[ref, default: 0] < 3 {
                    tries[ref, default: 0] += 1
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                approved[ref] = nil
                change { l in
                    l.queue.removeAll { $0 == ref }
                    if l.insisted?[ref] != nil { l.insisted?[ref] = nil }
                }
                steps[ref] = .finished(result)
                HavenLog.sync("recover: \(ref.prefix(12)) \(result.name)")
                switch result {
                case .better, .corrected, .fine, .unused: offered?.removeAll { $0 == ref }
                case .noGain(let why):
                    offered?.removeAll { $0 == ref }
                    if let a = why.old, let b = why.new {
                        HavenLog.sync("recover: kept \(Int(a.mean * 1000))/\(Int(a.worst * 1000)), new \(Int(b.mean * 1000))/\(Int(b.worst * 1000)) of 1000")
                    }
                default: break
                }
            }
            // Stopped in the middle of it: it is as it was.
            if let c = current { if case .finished = steps[c] {} else { steps[c] = nil } }
            current = nil
            running = false
            stopping = false
            pause = nil
        }
    }

    /// A call has the phone's encoder and its battery, and a hot phone needs a rest. Low Power Mode doesn't stop what
    /// someone asked for.
    private func untilCalm() async {
        while !stopping {
            let c = HeavyWorkMonitor.current
            let why: Pause? = c.havenCall || c.systemCall ? .call : (c.heat >= .serious ? .heat : nil)
            if pause != why { pause = why }
            if why == nil { return }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    private func postedURL(_ ref: String) -> URL { MediaStore.shared.storagePath(for: ref) ?? URL(fileURLWithPath: "/dev/null") }

    private func posted(_ ref: String) async -> RecoverFlow.Posted? {
        guard let kind = MediaKind(ref: ref), MediaStore.shared.hasLocalFile(ref),
              let m = await RecoverFrames.measure(postedURL(ref), video: kind == .video) else { return nil }
        return .init(facts: m.facts, bytes: m.bytes)
    }

    func flow() -> RecoverFlow {
        RecoverFlow(
            posted: { [self] ref in
                if ref == current { steps[ref] = .looking }      // a new copy is measured this way too
                return await posted(ref)
            },
            own: { [self] ref, posted in await own(ref, posted) },
            photos: { [self] ref, posted in await photos(ref, posted) },
            open: { [self] source, posted in await open(source, posted) },
            detail: { [self] copy, original in await detail(copy, original) },
            encode: { [self] original, ref, source in await encode(original, ref, source) },
            discard: { made in
                Task { @MainActor in
                    // The same bytes may be in another post of mine.
                    let used = Set(await FeedStore.shared.reoptimizeTargets().flatMap(\.media))
                    for r in [made.ref, made.poster].compactMap({ $0 }) where !used.contains(r) { MediaStore.shared.delete(r) }
                }
            },
            has: { MediaStore.shared.hasLocalFile($0) },
            apply: { [self] old, made in await apply(old, made) },
            load: { [self] in ledger },
            change: { [self] edit in change(edit) })
    }

    // MARK: Haven's own copies

    private func own(_ ref: String, _ posted: RecoverFlow.Posted) async -> RecoverSource? {
        let video = posted.facts.video
        let targets = await FeedStore.shared.reoptimizeTargets()
        var tries: [String] = targets.compactMap { MediaVariants.original(for: ref, in: $0.media) }     // sent along on purpose
        let replaced = ReplacedMedia.all()
        tries += replaced.filter { $0.value == ref }.map(\.key)
        if video {
            // Before there was a note of what replaced what: any large video that no post names.
            let named = Set(targets.flatMap(\.media).flatMap { MediaStore.storedStems(for: $0) })
            let bytes = posted.bytes
            let loose = await Task.detached(priority: .utility) {
                MediaStore.storedBlobs().filter { $0.ref.hasPrefix("vid_") && $0.bytes > Int64(Double(bytes) * 1.4) && !named.contains($0.ref) }.map(\.ref)
            }.value
            tries += loose.filter { (replaced[$0] ?? "").isEmpty }
        }
        let at = video ? RecoverMatch.moments(posted.facts.seconds) : [0]
        var looks: [RecoverMatch.Look?]?
        var best: RecoverSource?
        for other in tries where other != ref {
            guard MediaKind(ref: other) == MediaKind(ref: ref), MediaStore.shared.hasLocalFile(other), let url = MediaStore.shared.storagePath(for: other),
                  let m = await RecoverFrames.measure(url, video: video),
                  !video || RecoverMatch.sameLength(posted.facts.seconds, m.facts.seconds),
                  RecoverMatch.sameShape(posted.facts, m.facts), RecoverMatch.hasMore(m.facts, than: posted.facts),
                  best.map({ RecoverMatch.better(m.facts, than: $0.facts) }) ?? true else { continue }
            if looks == nil { looks = await RecoverFrames.looks(postedURL(ref), video: video, at: at) }
            let theirs = await RecoverFrames.looks(url, video: video, at: at)
            if RecoverMatch.judge(posted: looks ?? [], found: theirs, video: video) == .same { best = .init(place: .haven(other), facts: m.facts, start: nil) }
        }
        return best
    }

    // MARK: the photo library

    private func key(_ id: String, _ edited: Bool) -> String { "\(id)|\(edited)" }

    private func fetch(_ id: String, edited: Bool, for ref: String) async -> RecoverFlow.File {
        if let u = fetched[key(id, edited)] { return .here(u) }
        // Gigabytes from iCloud wait for Wi-Fi, unless someone asked for this very post.
        let may = single || HeavyWorkMonitor.current.onWiFi
        let f = await library.file(id, edited: edited, mayDownload: may) { [weak self] p in
            if p < 1 { self?.steps[ref] = .downloading(p) }
        }
        steps[ref] = .comparing(nil)
        if case .here(let u) = f { fetched[key(id, edited)] = u }
        return f
    }
    private func drop(_ id: String, _ edited: Bool) {
        if let u = fetched.removeValue(forKey: key(id, edited)) { try? FileManager.default.removeItem(at: u) }
    }
    private func forgetFetched() {
        for u in fetched.values { try? FileManager.default.removeItem(at: u) }
        fetched = [:]
        originals = [:]
    }

    /// Files opened for one search: each may be a download.
    private static let mostOpened = 5, mostPartsOpened = 4

    private func photos(_ ref: String, _ posted: RecoverFlow.Posted) async -> RecoverFlow.Lookup {
        let may = await library.access(asking: false)
        if access != may { access = may }
        guard may != .closed else { return .noAccess }
        let video = posted.facts.video
        let at = video ? RecoverMatch.moments(posted.facts.seconds) : [0]
        let looks = await RecoverFrames.looks(postedURL(ref), video: video, at: at)
        guard looks.contains(where: { $0 != nil }) else { return .later(.interrupted) }
        let targets = await FeedStore.shared.reoptimizeTargets().filter { $0.media.contains(ref) }
        let since = targets.map(\.createdAtMs).min().map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date()

        var maybe: RecoverSource?
        var later: RecoverFlow.Wait?
        /// Compare one library item, as it is now and as it was before it was edited in Photos.
        func check(_ c: RecoverMatch.Candidate) async -> RecoverSource? {
            for edited in library.wasEdited(c.id) ? [true, false] : [true] {
                switch await fetch(c.id, edited: edited, for: ref) {
                case .gone: continue
                case .later(let why): later = why; continue
                case .here(let url):
                    guard let m = await RecoverFrames.measure(url, video: video), RecoverMatch.sameShape(posted.facts, m.facts),
                          RecoverMatch.hasMore(m.facts, than: posted.facts) else { drop(c.id, edited); continue }
                    var source = RecoverSource(place: .photos(id: c.id, edited: edited), facts: m.facts, start: nil)
                    var verdict = RecoverMatch.Verdict.different
                    if !video || RecoverMatch.sameLength(posted.facts.seconds, m.facts.seconds) {
                        verdict = RecoverMatch.judge(posted: looks, found: await RecoverFrames.looks(url, video: video, at: at), video: video)
                    } else if RecoverMatch.couldContain(m.facts.seconds, posted.facts.seconds) {
                        (verdict, source.start) = await part(of: url, looks: looks, at: at, seconds: posted.facts.seconds) { [weak self] p in
                            if case .comparing = self?.steps[ref] { self?.steps[ref] = .comparing(p) }
                        }
                        steps[ref] = .comparing(nil)
                    }
                    if verdict == .same { return source }
                    if verdict == .unsure, maybe == nil { maybe = source } else { drop(c.id, edited) }
                }
            }
            return nil
        }

        // Known from when it was picked.
        if let id = Self.source(of: ref), let c = library.candidate(id), let found = await check(c) { return .found(found) }

        let all = RecoverMatch.order(await library.candidates(like: posted.facts, postedAt: since), for: posted.facts, postedAt: since)
        if video {
            // The still Photos shows is on the device: what looks nothing like the posted one goes to the back.
            let start = await RecoverFrames.looks(postedURL(ref), video: true, at: [0.003]).first ?? nil
            var likely: [RecoverMatch.Candidate] = [], unlikely: [RecoverMatch.Candidate] = []
            for c in all.filter({ RecoverMatch.sameLength(posted.facts.seconds, $0.facts.seconds) }).prefix(40) {
                let still = await library.thumbnail(c.id).map(RecoverFrames.look)
                if let start, let still, let s = RecoverMatch.likeness(start, still), s < 0.5 { unlikely.append(c) } else { likely.append(c) }
            }
            for c in (likely + unlikely).prefix(Self.mostOpened) {
                if stopping { return .later(.interrupted) }
                if let found = await check(c) { return .found(found) }
            }
            if maybe == nil {
                for c in all.filter({ RecoverMatch.couldContain($0.facts.seconds, posted.facts.seconds) }).prefix(Self.mostPartsOpened) {
                    if stopping { return .later(.interrupted) }
                    if let found = await check(c) { return .found(found) }
                }
            }
        } else if let mine = looks.first ?? nil {
            // Thousands of photos, by the small pictures Photos keeps on the device.
            var close: [(RecoverMatch.Candidate, Double)] = []
            for (i, c) in all.enumerated() {
                if stopping { return .later(.interrupted) }
                if i % 50 == 0 { await Task.yield() }
                guard let still = await library.thumbnail(c.id) else { continue }
                if let s = RecoverMatch.likeness(mine, RecoverFrames.look(still)), s > 0.85 { close.append((c, s)) }
            }
            // Among those that look the same, the camera's file before a smaller copy saved from Haven.
            let order = close.sorted { a, b in
                (a.1 > 0.97) != (b.1 > 0.97) ? a.1 > b.1 : (a.0.facts.longest != b.0.facts.longest ? a.0.facts.longest > b.0.facts.longest : a.1 > b.1)
            }
            for (c, _) in order.prefix(Self.mostOpened) {
                if let found = await check(c) { return .found(found) }
            }
        }
        if let maybe { return .maybe(maybe) }
        return later.map { .later($0) } ?? .nothing
    }

    /// Find the posted clip inside a longer one, then compare there, to within a frame.
    private func part(of url: URL, looks: [RecoverMatch.Look?], at: [Double], seconds: Double,
                      progress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }) async -> (RecoverMatch.Verdict, Double?) {
        let fps = 15.0
        let strip = await RecoverFrames.strip(url, fps: fps, progress: progress)
        let rough = await Task.detached(priority: .utility) { RecoverMatch.place(posted: looks, at: at, in: strip, fps: fps, seconds: seconds) }.value
        guard let rough else { return (.different, nil) }
        var best = (score: -1.0, start: rough, looks: [RecoverMatch.Look?]())
        for step in -3...3 {
            let start = max(0, rough + Double(step) / 45)
            let found = await RecoverFrames.looks(url, video: true, at: at.map { $0 + start })
            let scores = zip(looks, found).compactMap { a, b in a.flatMap { a in b.flatMap { RecoverMatch.likeness(a, $0) } } }
            let score = scores.isEmpty ? -1 : scores.reduce(0, +) / Double(scores.count)
            if score > best.score { best = (score, start, found) }
        }
        return (RecoverMatch.judge(posted: looks, found: best.looks, video: true), best.start)
    }

    private func open(_ source: RecoverSource, _ posted: RecoverFlow.Posted) async -> RecoverFlow.File {
        let whole: URL
        switch source.place {
        case .haven(let ref):
            guard let u = MediaStore.shared.storagePath(for: ref), MediaStore.shared.hasLocalFile(ref) else { return .gone }
            whole = u
        case .file(let path):
            guard FileManager.default.fileExists(atPath: path) else { return .gone }
            whole = URL(fileURLWithPath: path)
        case .photos(let id, let edited):
            let ref = current ?? ""
            switch await fetch(id, edited: edited, for: ref) {
            case .here(let u): whole = u
            case let other: return other
            }
        }
        let bytes = Int64((try? whole.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        guard Self.roomFor(bytes) else { return .later(.space) }
        guard let start = source.start else { return .here(whole) }
        return await RecoverFrames.cut(whole, from: start, seconds: posted.facts.seconds).map { .here($0) } ?? .later(.interrupted)
    }

    private static func roomFor(_ bytes: Int64) -> Bool {
        guard let free = (try? MediaStore.storageDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage else { return true }
        return free > bytes + 512 * 1_048_576
    }

    /// The moments compared, and the original's pictures there. The same for the old copy and the new one.
    private struct Original { var at: [Double]; var frame: Double; var width: Int; var height: Int; var grey: [[UInt8]]; var worst: Double? }
    private struct Score: Sendable { var moment: Int; var neighbour: Int; var score: Double }
    private static let around = [-2, -1, 0, 1, 2]

    /// How much detail a copy has kept, over five moments or more, some of them where the most moves. A copy shows a frame a
    /// hair earlier or later than the camera's file does, so each is compared with its neighbours too and the best counts.
    private func detail(_ copy: String, _ original: URL) async -> RecoverMatch.Kept? {
        let video = MediaKind(ref: copy) == .video, url = postedURL(copy)
        // The posted one is always looked at first.
        let ref = current ?? copy, folder = Self.stills(of: ref), name = copy == ref ? "old" : "new"
        if copy == ref { try? FileManager.default.removeItem(at: folder) }
        if case .compressing = steps[ref] { steps[ref] = .comparing(nil) }
        guard video else {
            return await Task.detached(priority: .utility) {
                guard let a = RecoverFrames.photo(url, longest: 1024), let b = RecoverFrames.photo(original, longest: 1024) else { return nil }
                Self.keep(a, name, in: folder); Self.keep(b, "original", in: folder)
                return RecoverMatch.detail(original: RecoverFrames.grey(b, a.width, a.height), copy: RecoverFrames.grey(a, a.width, a.height),
                                           width: a.width, height: a.height).map { .init(mean: $0, worst: $0) }
            }.value
        }
        guard let m = await RecoverFrames.measure(url, video: true) else { return nil }
        let seconds = m.facts.seconds, around = Self.around
        var theirs = originals[original.path]
        let at: [Double]
        if let theirs { at = theirs.at } else {
            let even = RecoverMatch.moments(seconds, count: RecoverMatch.momentCount(seconds))
            let busy = seconds < 6 ? [] : RecoverMatch.busiest(await RecoverFrames.bytesPerSecond(url), count: 4, taken: even)
            at = (even + busy.filter { $0 < seconds - 0.2 }).sorted()
        }
        let copies = await RecoverFrames.pictures(url, at: at, longest: 960)
        guard let size = copies.compactMap({ $0 }).first else { return nil }
        let w = size.width, h = size.height
        if theirs?.width != w || theirs?.height != h {
            guard let o = await RecoverFrames.measure(original, video: true) else { return nil }
            let frame = 1 / max(24, min(240, o.rate))
            let pictures = await RecoverFrames.pictures(original, at: at.flatMap { t in around.map { t + Double($0) * frame } }, longest: 960)
            let grey = await Task.detached(priority: .utility) { pictures.map { $0.map { RecoverFrames.grey($0, w, h) } ?? [] } }.value
            theirs = Original(at: at, frame: frame, width: w, height: h, grey: grey, worst: theirs?.worst)
        }
        guard var base = theirs else { return nil }
        let grey = base.grey
        let scores = await Task.detached(priority: .utility) { () -> [Score] in
            var out: [Score] = []
            for (i, c) in copies.enumerated() {
                guard let c, c.width == w, c.height == h else { continue }
                let mine = RecoverFrames.grey(c, w, h)
                var best: Score?
                for k in around.indices {
                    guard let d = RecoverMatch.detail(original: grey[i * around.count + k], copy: mine, width: w, height: h) else { continue }
                    if d > (best?.score ?? -1) { best = Score(moment: i, neighbour: k, score: d) }
                }
                if let best { out.append(best) }
            }
            return out
        }.value
        guard scores.count >= 3, let low = scores.min(by: { $0.score < $1.score }) else { originals[original.path] = base; return nil }
        // Kept to be looked at: the moment at which the posted copy is at its worst.
        let shown = base.worst.flatMap { w in scores.first { at[$0.moment] == w } } ?? low
        if base.worst == nil {
            base.worst = at[shown.moment]
            let t = at[shown.moment] + Double(around[shown.neighbour]) * base.frame
            if let o = await RecoverFrames.pictures(original, at: [t], longest: 1440).first ?? nil { Self.keep(o, "original", in: folder) }
        }
        if let c = await RecoverFrames.pictures(url, at: [at[shown.moment]], longest: 1440).first ?? nil { Self.keep(c, name, in: folder) }
        originals[original.path] = base
        return RecoverMatch.Kept(scores.map(\.score))
    }

    // MARK: stills to compare

    private nonisolated static let stills = FileManager.default.temporaryDirectory.appendingPathComponent("recover-stills", isDirectory: true)
    /// Longer videos are compressed in pieces, and the finished ones survive leaving Haven.
    private nonisolated static let pieces = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("recover-pieces", isDirectory: true)
    private nonisolated static func stills(of ref: String) -> URL { stills.appendingPathComponent(ref.filter { $0.isLetter || $0.isNumber }) }
    private nonisolated static func keep(_ image: CGImage, _ name: String, in folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? MediaStore.encodeJPEG(image, quality: 0.95)?.write(to: folder.appendingPathComponent(name + ".jpg"))
    }
    /// The posted copy, the new one and the original at the same moment. Until Haven is closed, or the post changes.
    func still(_ name: String, of ref: String) -> URL? {
        let u = Self.stills(of: ref).appendingPathComponent(name + ".jpg")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// Through the same door as a new attachment, so it gets whatever settings new videos get.
    private func encode(_ original: URL, _ ref: String, _ source: RecoverSource) async -> RecoverFlow.Encoded {
        let clock = { ProcessInfo.processInfo.systemUptime }
        steps[ref] = .compressing(RecoverPace(now: clock()))
        var from: String?, asset: String?
        switch source.place {
        case .haven(let r): from = r
        case .photos(let id, _): asset = id
        case .file: break
        }
        guard MediaKind(ref: ref) == .video else {
            let prepared = await Task.detached(priority: .utility) { MediaStore.prepareImage(fileURL: original, optimize: true) }.value
            guard let prepared else { return .failed }
            return .made(.init(ref: MediaStore.shared.adopt(prepared), poster: nil, bytes: prepared.jpeg.count, from: from, asset: asset))
        }
        let left = AppPresence.shared.timesLeft
        let before = await RecoverFrames.measure(original, video: true)
        let turn = UUID(), work = Self.pieces.appendingPathComponent(ref.filter { $0.isLetter || $0.isNumber })
        MediaProcessing.shared.follow(turn) { [weak self] value, pass in
            guard let self, case .compressing(var pace) = steps[ref] else { return }
            pace.report(value, pass: pass, now: clock())
            steps[ref] = .compressing(pace)
        }
        defer { MediaProcessing.shared.follow(turn, nil) }
        let made = await MediaStore.shared.prepareVideo(url: original, forceOptimize: true, alsoOriginal: false, quiet: true,
                                                              orNothing: true, work: work, turn: turn)
        // Leaving Haven in the middle keeps the finished pieces for the next start.
        if AppPresence.shared.timesLeft == left { try? FileManager.default.removeItem(at: work) }
        let trouble: RecoverFlow.Encoded = AppPresence.shared.timesLeft != left ? .interrupted : .failed
        guard !made.isEmpty, let after = await RecoverFrames.measure(postedURL(made.videoRef), video: true) else { return trouble }
        let result = RecoverLedger.Made(ref: made.videoRef, poster: made.posterRef, bytes: after.bytes, from: from, asset: asset)
        let mine = await RecoverFrames.measure(postedURL(ref), video: true)
        // Compressing can fail and hand the camera's file on; and nothing is replaced by less than the whole of it.
        let passedOn = after.codec != "avc1" || (Double(after.bytes) > Double(before?.bytes ?? 0) * 0.9
            && !VideoShrink.fineAsItIs(bytes: after.bytes, seconds: after.facts.seconds))
        let whole = VideoShrink.isWhole(oldSeconds: mine?.facts.seconds ?? 0, newSeconds: after.facts.seconds,
                                        oldHasSound: mine?.sound ?? false, newHasSound: after.sound)
        guard !passedOn, whole, after.bytes <= VideoEncoderTargets.mostBytes(seconds: after.facts.seconds) else {
            flow().discard(result)
            return trouble
        }
        return .made(result)
    }

    /// The posts are read again now: one that was edited or taken back meanwhile keeps that.
    private func apply(_ old: String, _ made: RecoverLedger.Made) async -> Int? {
        let store = FeedStore.shared
        guard store.engineForUploads != nil, !MediaSweepGuard.isHeld() else { return nil }
        for target in await store.reoptimizeTargets() where target.media.contains(old) {
            let media = MediaVariants.withoutStrayStills(MediaVariants.rewriteMedia(target.media, swap: [old: made.ref], posters: made.poster.map { [old: $0] } ?? [:]))
            guard await store.applyReoptimized(target, media: media) else { return nil }
        }
        if let from = made.from { ReplacedMedia.note([from: made.ref]) }
        let larger = ReplacedMedia.all().filter { $0.value == old }.map(\.key)
        ReplacedMedia.note(Dictionary(larger.map { ($0, made.ref) }, uniquingKeysWith: { a, _ in a }))
        // One that came out far too large isn't copied to further relays either.
        if ledger.replaced.values.contains(old) { MediaBackupQueue.shared.dropSpares(of: old) }
        // The original is found at once if this is ever done again.
        Self.remember([made.ref], from: made.asset ?? Self.source(of: old))
        store.refresh()
        return await store.reoptimizeTargets().filter { $0.media.contains(made.ref) }.count
    }
}

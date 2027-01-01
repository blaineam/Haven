import Foundation
import CryptoKit
import os
#if canImport(UIKit)
import UIKit   // UIApplication.beginBackgroundTask for the media-upload drain (no-op path on macOS)
#endif

/// The "volunteer as tribute" shared circle store. A member who turns this on keeps a
/// sealed copy of the circle's media in their own S3 bucket and re-serves it to anyone
/// who's missing it — so memories survive even when the original sender is offline.
///
/// Security: every blob is sealed to the *circle* (seal_circle_media), so the bucket
/// host stores only opaque bytes it cannot read, and a fetched blob is verified against
/// the circle roster before it's opened. No credentials are ever shared between members
/// — the volunteer simply acts as a durable, always-available media source over the
/// existing P2P media protocol. Keys live only in the device Keychain.
/// The circle's shared relay bucket, received (sealed) from whoever volunteered theirs.
/// Distinct from StorageStore (your *own* bucket). Secret lives only in the Keychain.
@MainActor
final class SharedMailboxStore: ObservableObject {
    static let shared = SharedMailboxStore()
    @Published private(set) var config: S3Config?

    private let d = UserDefaults.standard
    private let key = "haven.sharedMailbox"

    private init() {
        if let data = d.data(forKey: key), var c = try? JSONDecoder().decode(S3Config.self, from: data) {
            c.secret = Keychain.get("sharedMailboxSecret") ?? ""
            config = c
        }
    }

    func set(_ c: S3Config) {
        var stored = c; stored.secret = ""   // keep the secret out of UserDefaults
        d.set(try? JSONEncoder().encode(stored), forKey: key)
        Keychain.set(c.secret, for: "sharedMailboxSecret")
        config = c
    }
    func clear() {
        d.removeObject(forKey: key)
        Keychain.set("", for: "sharedMailboxSecret")
        config = nil
    }
}

/// Serializes media backups so they don't all load full files into memory at once. backfillMailboxMedia
/// and the per-post backup sites used to spawn a Task PER media ref concurrently — each loading + sealing a
/// full file (2× in RAM) — which ballooned memory to ~3.4GB and jetsam-killed iOS once a device held a lot
/// of media. Process ONE at a time so peak memory is ~one media file, not the whole library.
///
/// Uploads a freshly-posted media blob to the circle's relay(s). Hardened to match `BackgroundUploader`
/// (which handles the post ENVELOPE): the queue is PERSISTED, the drain holds a background-task
/// assertion so it finishes after the app leaves the foreground, and a failed upload is RETRIED rather
/// than dropped. Without all three, posting a story and immediately locking the phone (the whole point of
/// a story) suspended the app mid-upload — the envelope reached the relay (viewers saw the story) but the
/// BLOB never did, so it "failed to load from a relay". The in-memory queue was also lost on app kill, so
/// only whatever happened to finish while foregrounded (the most recent items) ever landed.
@MainActor
final class MediaBackupQueue {
    static let shared = MediaBackupQueue()
    /// `at` (authored ms, priority lane only) lets the drain announce a FRESH post's media to the
    /// circle the moment it lands (frame 32) — optional so old persisted queues still decode.
    /// `mine` (backfill lane): the post/comment carrying the ref is MY account's. nil = unknown
    /// (a job persisted by an older build, or a blob received from a peer) — treated as mirroring.
    /// `item` (fresh lane): the photo or video on screen this file belongs to, so progress counts what the
    /// person sees and not the previews and stills that travel with it. `rank`: small and quick first.
    private struct Job: Codable, Equatable {
        let ref: String; let cid: String; var at: UInt64?; var mine: Bool?
        var item: String? = nil
        var rank: Int? = nil
    }
    private let key = "haven.mediaBackupQueue"
    private let hiKey = "haven.mediaBackupQueue.hi"
    private var pending: [Job]
    /// High-priority lane, drained FIRST: media of just-authored posts. Without it a fresh story's
    /// blob queued behind a long historical backfill and friends saw the post minutes before its
    /// media could possibly land.
    private var priorityPending: [Job]
    private var draining = false
    /// The fresh lane has a loop of its own, so a long copy of something old never stands in front of what was
    /// just posted.
    private var freshDraining = false
    /// Per circle: the relay of one being away says nothing about another's.
    private var outages: [String: UploadOutage] = [:]
    /// The fresh loop has nothing it could send and is waiting for a relay to come back.
    private var waitingOutage = false
    /// What the fresh loop sleeps on between tries; cancelled when there is a reason to try at once.
    private var freshNap: Task<Void, Never>?
    private var freshAlarm: Task<Void, Never>?
    private var batch = UploadBatch()
    private var weights = UploadBytes()
    /// Jobs a drain pass has taken off the lanes and is uploading RIGHT NOW, per lane. Keeps
    /// `hasPending` honest (upload indicator), the enqueue dedup tight, and `save()` complete
    /// (the disk copy must never lose an in-flight job to a kill mid-pass) while a pass owns them.
    private var inFlightHi: [Job] = []
    private var inFlightLo: [Job] = []

    private init() {
        if let d = UserDefaults.standard.data(forKey: key), let list = try? JSONDecoder().decode([Job].self, from: d) {
            pending = list
        } else {
            pending = []
        }
        if let d = UserDefaults.standard.data(forKey: hiKey), let list = try? JSONDecoder().decode([Job].self, from: d) {
            priorityPending = list
        } else {
            priorityPending = []
        }
        reindexPending()   // a restored queue must answer hasPending before the first save()
    }
    /// Something just posted is uploading, or could be this moment. While no relay answers it is neither: the
    /// backfill lane gains nothing from that wait, and loses nothing by it either.
    var freshBusy: Bool { freshDraining && !waitingOutage }
    /// Old posts being offered again share the connection with what was just posted, and on a slow one took most of it.
    /// They wait, but not for ever: a long video may take an hour, and friends may need the others too.
    func letFreshGoFirst() async {
        while freshBusy, let since = freshSince, Date().timeIntervalSince(since) < 900 {
            guard (try? await Task.sleep(nanoseconds: 1_000_000_000)) != nil else { return }
        }
    }
    private var freshSince: Date?

    private func save() {
        reindexPending()
        // In-flight jobs lead their lane on disk: a kill mid-pass relaunches with them queued first.
        if let d = try? JSONEncoder().encode(inFlightLo + pending) { UserDefaults.standard.set(d, forKey: key) }
        if let d = try? JSONEncoder().encode(inFlightHi + priorityPending) { UserDefaults.standard.set(d, forKey: hiKey) }
    }

    /// Refs present in ANY of the four collections — an O(1) answer for `hasPending`.
    ///
    /// This is read from a view body: the feed's upload-state cluster asks it per blob inside a
    /// `TimelineView(.periodic(by: 1.0))`. The old shape scanned all four arrays linearly, and
    /// `pending` is bounded at 10,000, so a screen of your own posts could burn tens of thousands of
    /// comparisons per second on the main thread — for an answer that changes only when the queue
    /// does. Rebuilt wherever the collections are assigned; `save()` is the single choke point every
    /// mutation already passes through, so it re-derives there too.
    private var pendingRefs: Set<String> = []
    private func reindexPending() {
        pendingRefs = Set((inFlightHi + inFlightLo + pending + priorityPending).map(\.ref))
        // The sync pill waits on media you just posted too (fresh-post jobs carry `at`; a backfill
        // job promoted for a waiting peer does not, and is nothing the user is waiting on).
        var waiting: [String: Set<String>] = [:]
        for j in inFlightHi + priorityPending where j.at != nil { waiting[j.cid, default: []].insert(j.item ?? j.ref) }
        batch.update(waiting: waiting)
        var troubles: [String: UploadTrouble] = [:]
        for j in inFlightHi + priorityPending where j.at != nil {
            guard let t = MediaBackupBackoff.trouble(j.ref) else { continue }
            troubles[j.cid] = UploadTrouble.worst([t, troubles[j.cid]].compactMap { $0 })
        }
        BackgroundUploader.shared.setAuthoredMediaPending(waiting.mapValues(\.count), totals: batch.totals,
                                                          retrying: Set(waiting.keys).intersection(outages.keys),
                                                          troubles: troubles)
    }

    /// Why files of `media` are still waiting, when the last try at one of them said.
    func trouble(_ media: [String], circleId: String) -> UploadTrouble? {
        UploadTrouble.worst(freshPending(media, circleId: circleId).compactMap { MediaBackupBackoff.trouble($0) })
    }

    /// On-disk names of files that exist nowhere but here as far as this device knows: waiting to be uploaded,
    /// and not confirmed on anyone else's disk. No storage limit may delete one of these.
    var onlyHereStems: Set<String> {
        let own = RelayHost.shared.serving ? RelayHost.shared.nodeId : ""
        var stems = Set<String>()
        for ref in pendingRefs where !MediaBackupLedger.hasAnyRemote(ref, ownRelayHex: own) {
            stems.formUnion(MediaStore.storedStems(for: ref))
        }
        return stems
    }

    /// Files of `media` still on their way to their first relay (a further copy being made later doesn't count).
    func freshPending(_ media: [String], circleId: String) -> Set<String> {
        let mine = Set(UploadTally.blobs(in: media))
        return Set((inFlightHi + priorityPending).filter { $0.cid == circleId && mine.contains($0.ref) }.map(\.ref))
    }

    /// What was just posted, in bytes: a still is no half of a video. The total holds what was there the last time this
    /// was asked, until all of it is through or it is asked `anew`. Circles that have nowhere to send it don't count.
    func freshBytes(anew: Bool = false) -> (left: Int64, total: Int64) {
        if anew { weights = UploadBytes() }
        var waiting: [String] = [], refs: [String: String] = [:]
        for j in inFlightHi + priorityPending where j.at != nil && SharedStore.hasMailbox(j.cid) {
            let k = "\(j.ref)|\(j.cid)"
            waiting.append(k)
            refs[k] = j.ref
        }
        weights.update(waiting: waiting) { bytes(of: refs[$0] ?? "") }
        return (weights.left, weights.total)
    }
    func bytes(of ref: String) -> Int64 {
        let path = MediaStore.shared.storagePath(for: ref)?.path ?? ""
        return max(1, ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 1)
    }

    /// The file being uploaded this moment for something just posted.
    var freshUploading: String? { inFlightHi.first?.ref }

    /// Uploads queued by a version that didn't note which photo or video a file belongs to.
    func learnItems(_ media: [String], circleId: String) {
        let blobs = Set(UploadTally.blobs(in: media))
        var changed = false
        for i in priorityPending.indices where priorityPending[i].item == nil && priorityPending[i].cid == circleId
            && blobs.contains(priorityPending[i].ref) {
            priorityPending[i].item = UploadTally.item(of: priorityPending[i].ref, in: media)
            priorityPending[i].rank = UploadTally.rank(of: priorityPending[i].ref, in: media)
            changed = true
        }
        if changed { save() }
    }

    /// Jobs given up on while a pass had them in hand ("ref|circle"): they do not go back to their lane.
    private var givenUp: Set<String> = []

    /// The circles that media of something I wrote is still on its way to.
    var authoredCircles: Set<String> { Set((inFlightHi + priorityPending).filter { $0.at != nil }.map(\.cid)) }

    /// Stop uploading media of things I wrote and have taken back: nobody will look at it, and nothing asks for it
    /// again, so a job that failed once would sit in the composer's pill for good. `unwanted` is asked about each
    /// job queued before `cutoffMs` (what came later may belong to something newer than the answer).
    func giveUpAuthored(before cutoffMs: UInt64, where unwanted: (_ ref: String, _ circleId: String) -> Bool) {
        func drop(_ j: Job) -> Bool { j.at.map { $0 <= cutoffMs } == true && unwanted(j.ref, j.cid) }
        let going = (inFlightHi + priorityPending).filter(drop)
        guard !going.isEmpty else { return }
        for j in inFlightHi where drop(j) { givenUp.insert("\(j.ref)|\(j.cid)") }
        inFlightHi.removeAll(where: drop)
        priorityPending.removeAll(where: drop)
        save()
        for j in going { MediaLedgerChanges.shared.note(j.ref) }
        HavenLog.sync("media-backup: gave up \(going.count) upload(s) of something taken back")
    }

    /// No further copies of a file that is in no post any more: those for a second relay wait in the lane for old media.
    /// One being sent this moment is finished.
    func dropSpares(of ref: String) {
        let before = pending.count
        pending.removeAll { $0.ref == ref }
        guard pending.count != before else { return }
        save()
        MediaLedgerChanges.shared.note(ref)
    }

    /// Whether a specific blob is still waiting to reach a relay (drives the post upload indicator).
    func hasPending(_ ref: String) -> Bool { pendingRefs.contains(ref) }

    /// The circle a queued / in-flight upload of `ref` is headed for — the relay-first serve's
    /// fallback when the ref is not (yet) in any feed it can walk.
    func circleId(forPending ref: String) -> String? {
        guard pendingRefs.contains(ref) else { return nil }
        return (inFlightHi + priorityPending + inFlightLo + pending).first { $0.ref == ref }?.cid
    }

    /// Is ANY blob still owed to a relay? Read by `NotificationManager.scheduleRefresh` to decide
    /// whether a background wake is worth asking iOS for. Refs sitting inside their retry backoff
    /// still count — they are unfinished work, just not yet due.
    var hasAnyPending: Bool {
        !pending.isEmpty || !priorityPending.isEmpty || !inFlightHi.isEmpty || !inFlightLo.isEmpty
    }

    /// Something just posted is still here, and only that is worth asking iOS for minutes in the background.
    var hasFreshPending: Bool { !priorityPending.isEmpty || !inFlightHi.isEmpty }
    /// Go on with it now, and only with it.
    func finishFresh() { if let engine = FeedStore.shared.engineForUploads { drainFresh(engine: engine) } }

    /// `priority`: a just-authored event's media — drained before any backfill backlog. Callers
    /// enqueue in the media list's order (thumbs/posters ride before the video), which the lane
    /// preserves, so a poster is on the relay before its (much larger) video starts.
    /// `mine` (backfill only): whether the item carrying `ref` is my own — see `MediaHolding.isBackgroundMirror`.
    /// `media` (priority only): the whole list the file was posted with.
    func enqueue(_ ref: String, circleId: String, engine: Engine, priority: Bool = false, mine: Bool? = nil,
                 media: [String] = []) {
        if MediaStore.isSynthetic(ref) { return }   // geo: pins et al. carry no bytes — never relay-storable
        // It waited as a spare copy, where a warm phone or Low Power Mode holds it back and no pill counts it. Now
        // someone waits for it.
        if priority, let i = pending.firstIndex(where: { $0.ref == ref && $0.cid == circleId }) {
            pending.remove(at: i)
            MediaBackupBackoff.forgive([ref])
        }
        let queued = (inFlightHi + inFlightLo).contains(where: { $0.ref == ref && $0.cid == circleId })
            || pending.contains(where: { $0.ref == ref && $0.cid == circleId })
            || priorityPending.contains(where: { $0.ref == ref && $0.cid == circleId })
        if !queued {
            if priority {
                priorityPending.append(Job(ref: ref, cid: circleId,
                                           at: UInt64(Date().timeIntervalSince1970 * 1000), mine: true,
                                           item: UploadTally.item(of: ref, in: media),
                                           rank: UploadTally.rank(of: ref, in: media)))
                if priorityPending.count > 10_000 { priorityPending.removeFirst(priorityPending.count - 10_000) }
            } else {
                pending.append(Job(ref: ref, cid: circleId, at: nil, mine: mine))
                if pending.count > 10_000 { pending.removeFirst(pending.count - 10_000) }   // bound the queue itself
            }
            save()
            MediaLedgerChanges.shared.note(ref)   // its badge starts showing the upload
        } else if let mine, let i = pending.firstIndex(where: { $0.ref == ref && $0.cid == circleId }),
                  pending[i].mine == nil {
            pending[i].mine = mine   // a job persisted by an older build learns its authorship
            save()
        }
        drain(engine: engine)
    }

    /// Kick a drain for anything persisted from a prior session — call on launch so media that was
    /// mid-upload when the app was killed still reaches the relay.
    func drainPersisted(engine: Engine) { drain(engine: engine) }

    /// Move a queued backfill job to the FRONT of the priority lane: a peer is waiting on this blob
    /// (we answered their direct ask with "it'll be on the relay" instead of streaming it). No-op
    /// when the ref is not queued, already prioritized, or already in flight. The next pass takes it.
    func promote(_ ref: String) {
        guard let i = pending.firstIndex(where: { $0.ref == ref }) else { return }
        let job = pending.remove(at: i)
        priorityPending.insert(Job(ref: job.ref, cid: job.cid, at: nil, mine: job.mine), at: 0)
        save()
        if let engine = FeedStore.shared.engineForUploads { drainFresh(engine: engine) }
    }

    /// There is a new reason to think a relay will answer: the network changed, or the app was opened. Waits that
    /// grew while it could not be reached say nothing about now.
    func tryAgainNow(engine: Engine) {
        outages.removeAll()
        MediaBackupBackoff.forgive(inFlightHi.map(\.ref) + priorityPending.map(\.ref))
        freshNap?.cancel()
        reindexPending()
        drain(engine: engine)
    }

    private static func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    /// May this job go over the link we have (a satellite link takes previews only), and is it due?
    private func sendable(_ job: Job) -> Bool {
        if MediaBackupBackoff.shouldSkip(job.ref) { return false }
        return LowDataMonitor.shared.effective != .ultra || MediaStore.shared.maySendOnUltraConstrained(job.ref)
    }

    /// The next just-posted file: previews and stills, then photos, then videos, then originals; oldest first
    /// within each. A file the other lane has in hand is left alone (both would write the same sealed copy).
    private func nextFresh() -> Job? {
        let busy = Set(inFlightLo.map(\.ref)), now = Self.nowMs()
        let away = Set(outages.filter { $0.value.wait(nowMs: now) > 0 }.keys)
        return priorityPending.filter { sendable($0) && !busy.contains($0.ref) && !away.contains($0.cid) }
            .enumerated().min { ($0.element.rank ?? 1, $0.offset) < ($1.element.rank ?? 1, $1.offset) }?.element
    }

    /// Upload what was just posted, one file after another, until none is left. Each is done once ONE relay its
    /// circle uses has it; the other copies are made afterwards by the backfill lane.
    private func drainFresh(engine: Engine) {
        guard !HavenNet.httpOffline, !freshDraining, !priorityPending.isEmpty else { return }
        freshDraining = true
        freshSince = Date()
        freshAlarm?.cancel()
        Task { @MainActor in
            // Keep uploading for a while after the app leaves the screen. The handler is what ends the loop in
            // time: a held assertion is background battery, and iOS kills an app that overstays.
            var outOfTime = false
            #if canImport(UIKit)
            var bgId: UIBackgroundTaskIdentifier = .invalid
            bgId = UIApplication.shared.beginBackgroundTask(withName: "haven.media-backup.fresh") {
                outOfTime = true
                let id = bgId
                bgId = .invalid
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
            }
            defer {
                let id = bgId
                bgId = .invalid
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
            }
            #endif
            while !HeavyWorkMonitor.current.pauseEverything {
                // On screen, or iOS lets a post finish without it (`BackgroundPosting`).
                let mayGoOn = BackgroundPosting.shared.mayStay
                if outOfTime, !mayGoOn { break }
                guard let job = nextFresh() else {
                    let now = Self.nowMs(), waiting = Set(priorityPending.map(\.cid))
                    let waits = outages.filter { waiting.contains($0.key) }.map { $0.value.wait(nowMs: now) }.filter { $0 > 0 }
                    // Off screen nobody is waiting: the next wake or open tries again.
                    guard let wait = waits.min(), mayGoOn else { break }
                    waitingOutage = true
                    drainBackfill(engine: engine)
                    await nap(wait)
                    waitingOutage = false
                    continue
                }
                // Past the wait, ask for real: its addresses are still marked as failed from the last try.
                if outages[job.cid] != nil { SharedStore.forgetPauses(circleId: job.cid) }
                priorityPending.removeAll { $0.ref == job.ref && $0.cid == job.cid }
                inFlightHi = [job]
                reindexPending()
                let result = await tryFresh(job, engine: engine)
                inFlightHi = []
                let takenBack = givenUp.remove("\(job.ref)|\(job.cid)") != nil
                switch result {
                case .landed(let more):
                    outages[job.cid] = nil
                    MediaBackupBackoff.anotherLanded(priorityPending.filter { $0.cid == job.cid }.map(\.ref))
                    if more, !takenBack, !pending.contains(where: { $0.ref == job.ref && $0.cid == job.cid }) {
                        pending.append(Job(ref: job.ref, cid: job.cid, at: nil, mine: job.mine))
                    }
                    save()
                    MediaLedgerChanges.shared.note(job.ref)
                    // Anyone we told "it'll be on the relay" instead of streaming it: tell them now.
                    FeedStore.shared.mediaBackupLanded(ref: job.ref, circleId: job.cid)
                    if let at = job.at, Self.nowMs() &- at < 600_000 {
                        // Fresh: the circle's devices fetch it now, not on their next look for missing media.
                        FeedStore.shared.announceMediaLanded(ref: job.ref, circleId: job.cid)
                    }
                case .failed:
                    outages[job.cid] = nil   // a relay answered; `backupFresh` gave this one file its wait
                    if !takenBack, MediaBackupBackoff.isLost(job.ref) {
                        // Neither here nor on any relay: the post stops waiting for it, and the pill with it. Still
                        // looked for now and then, in case a relay that has it comes back.
                        HavenLog.sync("media-backup: ref=\(job.ref.prefix(16)) is nowhere to be found, its post goes on without it")
                        if !pending.contains(where: { $0.ref == job.ref && $0.cid == job.cid }) {
                            pending.append(Job(ref: job.ref, cid: job.cid, at: nil, mine: job.mine))
                        }
                        save()
                        MediaLedgerChanges.shared.note(job.ref)
                        FeedStore.shared.announceWatchablePosts()
                    } else if !takenBack { requeueFresh(job) }
                    HavenLog.sync("media-backup RETRY ref=\(job.ref.prefix(16)) circle=\(job.cid.prefix(12)) lane=fresh")
                case .unreachable:
                    let gap = outages[job.cid, default: UploadOutage()].noAnswer(nowMs: Self.nowMs())
                    if !takenBack { requeueFresh(job) }
                    HavenLog.sync("media-backup: no relay answered, \(priorityPending.count) fresh file(s) wait \(gap / 1000)s")
                }
                await nap(UploadPatience.restMs(HeavyWorkMonitor.current))
            }
            freshDraining = false
            armFreshAlarm(engine: engine)
            drainBackfill(engine: engine)   // it stood back for this one
        }
    }

    /// One try at a file, let go of when nothing about it has moved for a long time. A request that never comes back
    /// must not hold this slot: every file behind it would wait until the app is quit.
    private func tryFresh(_ job: Job, engine: Engine) async -> FreshCopy {
        let work = Task { @MainActor in await SharedStore.backupFresh(ref: job.ref, circleId: job.cid, engine: engine) }
        return await UploadPatience.unlessSilent(for: UploadPatience.silenceMs, work: work, silent: .unreachable) {
            // Bits of a part count too: over a very slow connection one part takes longer than that.
            (MediaUploadProgress.shared.state(job.ref)?.done ?? 0) * 1_000 + Int(UploadPulse.fraction(of: job.ref) * 1_000)
        }
    }

    private func requeueFresh(_ job: Job) {
        // Back to its place, not the end: the wait lives in the backoff, and what is due next is chosen by rank.
        if !priorityPending.contains(where: { $0.ref == job.ref && $0.cid == job.cid }) { priorityPending.insert(job, at: 0) }
        save()
    }

    private func nap(_ ms: UInt64) async {
        let t = Task { _ = try? await Task.sleep(nanoseconds: ms * 1_000_000) }
        freshNap = t
        await t.value
    }

    /// Files whose own wait has not run out: look again when the first one is due, while someone is looking.
    private func armFreshAlarm(engine: Engine) {
        freshAlarm?.cancel()
        let refs = priorityPending.filter { LowDataMonitor.shared.effective != .ultra
            || MediaStore.shared.maySendOnUltraConstrained($0.ref) }.map(\.ref)
        guard BackgroundPosting.shared.mayStay,
              !HeavyWorkMonitor.current.pauseEverything, !refs.isEmpty else { return }
        let now = Self.nowMs()
        let due = MediaBackupBackoff.earliestDue(refs) ?? (now + 2_000)
        freshAlarm = Task { @MainActor [weak self] in
            guard (try? await Task.sleep(nanoseconds: (due > now ? due - now : 0) * 1_000_000 + 100_000_000)) != nil else { return }
            self?.drainFresh(engine: engine)
        }
    }

    private func drain(engine: Engine) {
        drainFresh(engine: engine)
        drainBackfill(engine: engine)
    }

    private func drainBackfill(engine: Engine) {
        // HAVEN_NO_NET: media backup is an outbound lane, and `configureForCurrentIdentity` calls
        // `drainPersisted` BEFORE its offline guard. The queue is persisted, so refusing here only
        // defers the work to a run that can actually deliver it — it never drops anything.
        guard !HavenNet.httpOffline else { return }
        guard !draining, !pending.isEmpty else { return }
        // What was just posted goes first; its loop starts this one again when it is through.
        guard !freshBusy else { return }
        draining = true
        Task { @MainActor in
            // Keep the upload alive after the app backgrounds (iOS suspends otherwise). No-op on macOS.
            // Always install an expirationHandler: without one, a hung PUT holds the assertion until
            // iOS kills the process — and every second of that window is "Background" battery.
            #if canImport(UIKit)
            var bgId: UIBackgroundTaskIdentifier = .invalid
            bgId = UIApplication.shared.beginBackgroundTask(withName: "haven.media-backup") {
                let id = bgId
                bgId = .invalid
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
            }
            defer {
                let id = bgId
                bgId = .invalid
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
            }
            #endif
            // BUDGETED pass. A Mac hosting a circle relay with a large library used to seal+upload
            // every pending ref in one go (videos × 2 in RAM) → multi‑GB footprint and beachball.
            // Failures + leftovers stay queued; we re-arm after a short rest so the UI can breathe.
            // Priority lane (just-authored posts) drains FIRST; backfill takes what's left.
            //
            // The taken jobs come OFF the live lanes for the duration of the pass (inFlight covers
            // them for hasPending/dedup). The previous shape — snapshot the leftovers up front,
            // assign the snapshot back after the awaits — silently DROPPED any job enqueued while
            // the pass was in flight: a fresh video post authored during a retry/backfill pass had
            // its blob clobbered out of the queue, and the post's media never uploaded until the
            // 2-min backfill stumbled on it. The disk copy keeps the full pre-pass set until the
            // end-of-pass save, so a kill mid-pass still restores the in-flight jobs on relaunch.
            // HONOUR THE BACKOFF. backup() records a stall for every ref that reached no
            // destination and grows the retry gap 2min → 1hr, but nothing here ever read it: the
            // pass took the head of each lane regardless, failed the same refs against the same
            // unreachable relays, and re-armed 2 seconds later — forever, holding a background
            // assertion each time so iOS could never suspend us. That is a phone that is warm after
            // a minute of use and shows 4h45m of background activity for 1m on screen.
            //
            // Filter rather than take the head, or a few permanently-stalled refs at the front
            // starve everything behind them (head-of-line blocking).
            let budget = 5
            // HEAVY-I/O GATE (HeavyWorkPolicy.uploadBudget): during a call / Low Power Mode / .serious
            // the priority lane (media you just authored — what spares every future peer serve)
            // keeps going ONE job per pass and the backfill lane waits; .critical stops both. The
            // gate lifting re-drives this queue (HeavyWorkMonitor → FeedStore.heavyWorkLifted).
            //
            // MIRRORING (`gate.mirror`): backfill of media this device is not the only safe holder of —
            // a friend's post, or your own post a relay already holds (a "Load history from your
            // relays" recovery is hundreds of those) — is background work: it waits already at
            // `.fair`, and a phone takes only a couple per pass. rc.3 field report: a warm iPhone kept
            // re-mirroring a just-recovered history and never cooled down.
            #if os(iOS)
            let phone = true
            #else
            let phone = false
            #endif
            let gate = HeavyWorkPolicy.uploadBudget(base: budget, phone: phone, HeavyWorkMonitor.current)
            let ownRelayHex = RelayHost.shared.serving ? RelayHost.shared.nodeId : ""
            let isMirror: (Job) -> Bool = { job in
                MediaHolding.isBackgroundMirror(
                    mine: job.mine,
                    heldRemotely: MediaBackupLedger.hasAnyRemote(job.ref, ownRelayHex: ownRelayHex))
            }
            // ULTRA-CONSTRAINED LINK: previews only (docs/PREVIEW-TIER-DESIGN.md §4.1).
            //
            // A ~6 KB preview is the one media that can actually cross a satellite bearer; the
            // optimized copy and the original cannot, and attempting them would spend the whole
            // pass failing. Filtered rather than dropped — an untaken job stays on its lane and
            // persists, so the rest of the post uploads on its own when service returns (the
            // improvement nudge in LowDataMonitor kicks this queue).
            //
            // The post itself has already gone: it is real, signed and sealed. What is deferred is
            // bytes, not authenticity.
            var loWork: [Job] = []
            var mirrorsTaken = 0
            let busy = Set(inFlightHi.map(\.ref))
            for job in pending where loWork.count < min(gate.backfill, budget) && sendable(job) && !busy.contains(job.ref) {
                if isMirror(job) {
                    guard mirrorsTaken < gate.mirror else { continue }   // stays queued for a cooler pass
                    mirrorsTaken += 1
                }
                loWork.append(job)
            }
            guard !loWork.isEmpty else {
                // Everything queued is inside its backoff window. Do NOT re-arm on a timer: the
                // 2-minute backfill sweep already re-enqueues refs whose window has elapsed (it is
                // the one caller that checked shouldSkip), so it is the natural retry driver. Going
                // quiet here is what lets the process actually suspend.
                draining = false
                return
            }
            let loTaken = Set(loWork.map { "\($0.ref)|\($0.cid)" })
            pending.removeAll { loTaken.contains("\($0.ref)|\($0.cid)") }
            inFlightLo = loWork
            reindexPending()   // taken off the lanes but still pending — the indicator must agree
            var failedLo: [Job] = []
            var preempted: [Job] = []
            for job in loWork {
                // Fresh media outranks backfill MID-PASS: a post authored (or a blob promoted for a
                // waiting peer) uploads beside the job in hand, and the untouched ones go back.
                if !preempted.isEmpty || freshBusy {
                    preempted.append(job)
                    continue
                }
                // Own hosted store: if the blob is already local under the media key, ledger it and
                // skip the expensive seal path for that dest (backup still mirrors to remote peers).
                // A backfill job of my own media that the probe finds already safe on a relay is
                // mirroring from then on: its remaining uploads wait for a cool device.
                let ok = await SharedStore.backup(ref: job.ref, circleId: job.cid, engine: engine,
                                                  deferMirrorWhenWarm: true)
                inFlightLo.removeAll { $0 == job }
                if !ok {
                    // `backup` recorded the stall, once, whichever way it failed. A ref that failed without one
                    // would be taken again two seconds later, for ever; one recorded twice (as it was, there
                    // and here) skipped the short waits and stood still for minutes, then an hour.
                    HavenLog.sync("media-backup RETRY ref=\(job.ref.prefix(16)) circle=\(job.cid.prefix(12)) lane=lo — pass failed, backing off")
                    failedLo.append(job)
                } else {
                    // Anyone we told "it'll be on the relay" instead of streaming it: tell them now.
                    FeedStore.shared.mediaBackupLanded(ref: job.ref, circleId: job.cid)
                }
                // Yield between large jobs so SwiftUI / Multipeer can run.
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            inFlightLo = []
            // Failures rejoin the BACK of their lane (no head-of-line starvation) — and only if the
            // same ref+circle wasn't re-enqueued while this pass ran.
            pending.append(contentsOf: failedLo.filter { j in
                !pending.contains(where: { $0.ref == j.ref && $0.cid == j.cid })
            })
            // Preempted backfill never started — it goes back to the FRONT, keeping its place.
            pending.insert(contentsOf: preempted.filter { j in
                !pending.contains(where: { $0.ref == j.ref && $0.cid == j.cid })
            }, at: 0)
            save()
            draining = false
            if !preempted.isEmpty {
                HavenLog.sync("media-backup: fresh media queued mid-pass — \(preempted.count) backfill job(s) yield to it")
                drain(engine: engine)   // it may be through already; if not, its end starts this lane again
                return
            }
            // Re-arm ONLY for work that is actually retryable now. Re-arming whenever the lanes
            // are non-empty is what turned a permanently-unreachable relay into a 2-second forever
            // loop: the queue is never empty in that state, so the timer never stopped.
            let queuedRefs = pending.map(\.ref)
            let anyDueNow = !queuedRefs.isEmpty && MediaBackupBackoff.earliestDue(queuedRefs) == nil
            if anyDueNow {
                #if os(iOS)
                // Pocketed: ONE budgeted pass per wake, then stop. Chaining 2s re-arms here is how a
                // non-empty backlog held a UIApplication assertion for hours (Settings → Battery →
                // Background 2h+ with zero activity). Foreground timer / next push / BGAppRefresh
                // re-drives the queue; backfill does not need to finish in the pocket.
                if !FeedStore.shared.appIsForeground {
                    HavenLog.sync("media-backup: background — one pass done, not re-arming (\(queuedRefs.count) still queued)")
                } else {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        MediaBackupQueue.shared.drainPersisted(engine: engine)
                    }
                }
                #else
                // Continue later without stacking concurrent drains.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    MediaBackupQueue.shared.drainPersisted(engine: engine)
                }
                #endif
            } else if !queuedRefs.isEmpty {
                HavenLog.sync("media-backup idle — \(queuedRefs.count) ref(s) all in backoff; the 2-min sweep will re-drive them")
            }
        }
    }
}

/// Records which media blobs we've CONFIRMED are on which destination (relay node id, or "s3"), so
/// the every-2-min backfill stops re-uploading — or even re-reading/re-sealing — a blob the relay
/// already has. Media keys are content-addressed (`haven/media/<ref>`), so a blob never changes: once
/// it's on a relay it's there for good, making this a permanent, staleness-free cache. Before this,
/// the ONLY dedup was a live `has()`/`head()` round-trip, which fails over a flaky transport and made
/// the device re-upload the whole blob every cycle — "the iPhone constantly sends media the relay
/// already possesses." Keyed "dest|ref".
@MainActor
enum MediaBackupLedger {
    private static let defaultsKey = "haven.media.backedUp"
    private static var set: Set<String> = Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])

    /// ref → destinations holding it. A DERIVED INDEX over `set` (which stays the source of truth and
    /// the on-disk shape), rebuilt on load and kept in step by mark/forgetDest.
    ///
    /// Every lookup here used to be `set.contains { $0.hasSuffix("|\(ref)") }` — a linear scan of up
    /// to 20,000 strings, each doing a suffix comparison. That is fine once; it is not fine from a
    /// view body. The feed's upload-state cluster calls hasAnyRemote + hasAny PER BLOB inside a
    /// `TimelineView(.periodic(by: 1.0))`, so on a screen of your own posts the app was running tens
    /// of thousands of string comparisons every second, on the main thread, forever — including when
    /// everything was long since uploaded and nothing could possibly change. That is the choppy feed
    /// scrolling and a warm phone sitting idle.
    private static var byRef: [String: Set<String>] = Self.index(set)

    private static func index(_ entries: Set<String>) -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        for e in entries {
            guard let bar = e.firstIndex(of: "|") else { continue }
            let dest = String(e[e.startIndex..<bar])
            let ref = String(e[e.index(after: bar)...])
            out[ref, default: []].insert(dest)
        }
        return out
    }

    static func has(_ dest: String, _ ref: String) -> Bool { byRef[ref]?.contains(dest) ?? false }
    /// Confirmed on ANY destination (relay node or s3), INCLUDING our own in-process relay.
    static func hasAny(_ ref: String) -> Bool { !(byRef[ref]?.isEmpty ?? true) }

    /// Confirmed somewhere a DIFFERENT DEVICE can read it — what "backed up" should have meant.
    ///
    /// `hasAny` counts our own in-process relay, and writing to that is a LOCAL FILE COPY: it never
    /// crosses the network and cannot fail. So a post whose media only ever reached this device's own
    /// relay showed a confident "backed up to a relay" tick while no one else could fetch it. That is
    /// precisely what happened tonight — a user watched checked-cloud icons on every post while their
    /// friends saw nothing, because the only relay the media reached was the one running inside their
    /// own app. An indicator that cannot distinguish "safe" from "only I have it" is worse than none:
    /// it is the reason the failure went unnoticed for hours.
    ///
    /// Our own relay is excluded even though it may be reachable by others (LAN, or a public URL),
    /// because we cannot tell from here — and the honest failure is to under-claim, not over-claim.
    static func hasAnyRemote(_ ref: String, ownRelayHex: String) -> Bool {
        guard let dests = byRef[ref] else { return false }
        return dests.contains { $0 != ownRelayHex }
    }
    /// Every destination confirmed to hold `ref`.
    ///
    /// The ledger has always known this — it is keyed `dest|ref` — but nothing ever showed it, so
    /// "is my post actually anywhere?" could only be answered by reading logs. That question came up
    /// while debugging a delivery failure where the tick was green and no friend could fetch a thing.
    static func destinations(for ref: String) -> [String] { Array(byRef[ref] ?? []) }

    static func mark(_ dest: String, _ ref: String) {
        guard set.insert("\(dest)|\(ref)").inserted else { return }
        if set.count > 20_000 {
            set = Set(set.suffix(20_000))
            byRef = index(set)                      // the trim can drop anything — reindex wholesale
        } else {
            byRef[ref, default: []].insert(dest)
        }
        UserDefaults.standard.set(Array(set), forKey: defaultsKey)
        MediaLedgerChanges.shared.note(ref)
    }
    /// Forget every confirmation for ONE ref, so the next pass re-probes every destination instead of
    /// trusting a verdict that has since turned out to be wrong.
    ///
    /// The ledger is otherwise write-once, which is right while a stored blob is immutable AND
    /// complete — and wrong the moment one isn't. A relay copy missing chunks is never re-examined,
    /// so it stays broken forever while this device keeps reporting the post as safely backed up.
    /// The complement of `forgetDest`, which drops a whole destination rather than one ref.
    static func forget(_ ref: String) {
        guard !(byRef[ref]?.isEmpty ?? true) else { return }
        set = set.filter { !$0.hasSuffix("|\(ref)") }
        byRef[ref] = nil
        UserDefaults.standard.set(Array(set), forKey: defaultsKey)
        MediaLedgerChanges.shared.note(ref)
    }

    /// Forget that ONE destination holds `ref` (it was found to hold only part of it).
    static func forget(_ ref: String, on dest: String) {
        guard set.remove("\(dest)|\(ref)") != nil else { return }
        byRef[ref]?.remove(dest)
        UserDefaults.standard.set(Array(set), forKey: defaultsKey)
        MediaLedgerChanges.shared.note(ref)
    }

    /// Forget a destination's confirmations (e.g. a relay was wiped/forgotten) so we re-mirror to it.
    static func forgetDest(_ dest: String) {
        let before = set.count
        set = set.filter { !$0.hasPrefix("\(dest)|") }
        if set.count != before {
            byRef = index(set)
            UserDefaults.standard.set(Array(set), forKey: defaultsKey)
            MediaLedgerChanges.shared.noteAll()
        }
    }
}

/// "The backup ledger (or the upload queue) changed for these refs" — what the backed-up badge on your
/// own posts re-renders on.
///
/// The badge computes its state from `MediaBackupLedger` inside a `PostCard` marked `.equatable()`,
/// whose equality compares only the post. So a ledger change never reached a card that was already on
/// screen: it ticked hourly unless an upload was in flight, and the You tab kept the orange "not backed
/// up" cloud for posts the relay held completely, while the circle feed — rebuilt for unrelated reasons
/// — showed the pink check for the very same post (rc.3 field report). Coalesced like `MediaArrivals`;
/// the badge filters `lastBatch` by its own refs in `onReceive`, so a mark re-evaluates only the badges
/// it concerns — never every card on screen.
@MainActor
final class MediaLedgerChanges: ObservableObject {
    static let shared = MediaLedgerChanges()
    @Published private(set) var generation: UInt64 = 0
    /// Refs changed in the last published burst; `everything` = a whole destination was dropped.
    private(set) var lastBatch: Set<String> = []
    private(set) var everything = false
    private var pending: Set<String> = []
    private var pendingAll = false
    private var flushScheduled = false

    func note(_ ref: String) { pending.insert(ref); schedule() }
    func noteAll() { pendingAll = true; schedule() }
    /// Whether the last burst touched any of `refs`.
    func touched(_ refs: [String]) -> Bool { everything || refs.contains(where: lastBatch.contains) }

    private func schedule() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self else { return }
            self.flushScheduled = false
            self.lastBatch = self.pending
            self.everything = self.pendingAll
            self.pending.removeAll()
            self.pendingAll = false
            self.generation &+= 1
        }
    }
}

/// One-time recovery for media posted during the 1.0.7 device-signed-media bug. Media I authored then
/// was sealed under a device key and frozen (the blob is content-addressed + write-once), so friends
/// could never open it. This re-seals my OWN authored media under the fixed (account-signed) scheme and
/// OVERWRITES the frozen blob on every destination, so a friend's stuck media loads again. Only media I
/// still hold the plaintext for (the seal reads the original file); anything cleared by the storage
/// sweep is gone. Runs once, in the background, off-main — it re-uploads that media a single time.
enum MediaRecovery {
    private static let doneKey = "haven.media.reseal.1_0_8.done"
    private static let refsKey = "haven.media.reseal.1_0_8.refs"      // refs confirmed overwritten on ≥1 dest
    private static let attemptsKey = "haven.media.reseal.1_0_8.attempts"
    // A content-addressed blob can ONLY be repaired by the force-overwrite (the normal backfill sees the
    // frozen blob as "present" and skips it forever), and the overwrite lands only on destinations
    // reachable during the pass. So we RETRY across launches until every repairable ref is confirmed —
    // capped so a user with no reachable destination (nothing was ever uploaded, nothing to repair)
    // still stops after a bounded number of cheap passes.
    private static let maxAttempts = 10
    private static var inFlight = false

    static func runOnceIfNeeded(engine: Engine) {
        guard !UserDefaults.standard.bool(forKey: doneKey), !inFlight else { return }
        inFlight = true
        // `.utility`, not `.background`: the feed walk below is one hold of the engine actor, and a
        // background-QoS job starves under the launch burst — the hold log caught a trivial walk on an
        // EMPTY account holding the actor 4.3s of wall time, with every user-initiated pass queued
        // behind it. Utility matches the other maintenance passes.
        Task.detached(priority: .utility) {
            defer { Task { @MainActor in inFlight = false } }
            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            // On the engine actor like every other engine walk: un-gated, this feed sweep held the Rust
            // mutex outside the actor's serialization — a holder the hold log could not name.
            let owned: [(ref: String, cid: String)] = await engine.run { social in
                var owned: [(ref: String, cid: String)] = []
                var seen = Set<String>()
                for c in social.circles() {
                    for item in social.feed(circleId: c.id, nowMs: nowMs, viewerRetentionSecs: nil) where item.isMe {
                        for r in item.media where seen.insert(r).inserted { owned.append((r, c.id)) }
                        for cm in item.comments where cm.isMe {
                            for r in cm.media where seen.insert(r).inserted { owned.append((r, c.id)) }
                        }
                    }
                }
                return owned
            }
            // Only media I still hold the plaintext for — the re-seal reads the original file. Anything
            // the storage sweep cleared is gone and must not block the latch.
            var held: [(ref: String, cid: String)] = []
            for m in owned {
                if let u = await MediaStore.shared.storagePath(for: m.ref),
                   FileManager.default.fileExists(atPath: u.path) { held.append(m) }
            }
            var done = Set(UserDefaults.standard.stringArray(forKey: refsKey) ?? [])
            let todo = held.filter { !done.contains($0.ref) }
            for m in todo {
                if await SharedStore.backup(ref: m.ref, circleId: m.cid, engine: engine, force: true, reseal: true) {
                    done.insert(m.ref)   // a destination accepted the fresh blob → this ref is repaired
                }
            }
            UserDefaults.standard.set(Array(done), forKey: refsKey)
            let attempts = UserDefaults.standard.integer(forKey: attemptsKey) + 1
            UserDefaults.standard.set(attempts, forKey: attemptsKey)
            // Latch when every repairable ref is confirmed, or after enough tries that a still-failing
            // ref is almost certainly un-repairable (its destination is gone / was never reachable).
            if held.allSatisfy({ done.contains($0.ref) }) || attempts >= maxAttempts {
                UserDefaults.standard.set(true, forKey: doneKey)
            }
            if !todo.isEmpty {
                HavenLog.sync("media recovery: \(done.count)/\(held.count) authored blobs re-sealed + overwritten (attempt \(attempts))")
            }
        }
    }
}

/// Exponential backoff for media backups that keep FAILING to land on any destination. Without this,
/// the every-2-min `backfillMailboxMedia` re-reads, re-seals and re-uploads the same blob forever when
/// no relay can hold it (e.g. every relay is behind a NAT the iroh blob ALPN can't traverse and there's
/// no S3 bucket) — the "my posts get synced again and again" heat/traffic storm. Once a blob lands
/// anywhere the backoff is cleared; while it can't land the retry interval doubles 2min → … → ~1h, so a
/// genuinely-unreachable blob costs one attempt an hour instead of thirty. In-memory only: a fresh
/// launch is a legitimate reason to retry promptly (the transport may have changed).
@MainActor
enum MediaBackupBackoff {
    private static let baseMs: UInt64 = 2 * 60 * 1000        // first retry gap after a stall
    private static let capMs: UInt64 = 60 * 60 * 1000        // never wait longer than an hour
    private static var nextTry: [String: UInt64] = [:]       // ref → earliest retry (epoch ms)
    private static var fails: [String: Int] = [:]            // ref → consecutive stall count

    private static func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    /// The soonest moment any of `refs` becomes retryable, or nil if one is due NOW.
    static func earliestDue(_ refs: [String]) -> UInt64? {
        var soonest: UInt64?
        for r in refs {
            guard let due = nextTry[r], due > nowMs() else { return nil }   // something is due now
            soonest = min(soonest ?? due, due)
        }
        return soonest
    }

    /// True if `ref` stalled recently and its backoff window hasn't elapsed — skip re-enqueueing it.
    static func shouldSkip(_ ref: String) -> Bool {
        guard let due = nextTry[ref] else { return false }
        return nowMs() < due
    }

    /// The last pass for `ref` reached no destination, and none has since.
    static func isStalled(_ ref: String) -> Bool { (fails[ref] ?? 0) > 0 }

    /// The blob reached at least one destination (or is fully confirmed) — stop backing off.
    static func recordLanded(_ ref: String) {
        nextTry[ref] = nil
        fails[ref] = nil
        troubles[ref] = nil
        refusedPendingEnrollment.remove(ref)
    }

    /// What the last try at `ref` ran into, when it was more than a relay not answering. Kept until the file lands.
    private static var troubles: [String: UploadTrouble] = [:]
    /// Noted during the try under way. The last reason stays readable while a new try runs, and goes only if that
    /// one ends without it.
    private static var notedNow: Set<String> = []
    static func note(_ trouble: UploadTrouble, _ ref: String) { troubles[ref] = trouble; notedNow.insert(ref) }
    static func beginTry(_ ref: String) { notedNow.remove(ref) }
    static func trouble(_ ref: String) -> UploadTrouble? { troubles[ref] }
    /// Neither this device nor any relay that answers has it, try after try: nothing is left to wait for.
    static func isLost(_ ref: String) -> Bool {
        troubles[ref] == .fileMissing && (fails[ref] ?? 0) >= UploadTrouble.triesBeforeLost
    }

    /// Refs whose last failure included a 403 from a relay still PENDING ENROLLMENT (a friend-invite
    /// relay the inviter hasn't enrolled us on yet). Their stall takes a short flat gap and no strike
    /// (`PendingEnrollment`) — a 2 min → 1 h backoff would hold a new friend's first photos for up
    /// to an hour over a refusal that clears on its own in seconds.
    private static var refusedPendingEnrollment = Set<String>()
    private static var awaitingEnrollment = Set<String>()
    static func notePendingEnrollment(_ ref: String) { refusedPendingEnrollment.insert(ref) }
    /// Enrollment landed (or the short gap elapsed): make every deferred ref due NOW.
    @discardableResult
    static func releasePendingEnrollment() -> Int {
        let refs = awaitingEnrollment
        for r in refs { nextTry[r] = nil }
        awaitingEnrollment.removeAll()
        return refs.count
    }

    /// Another file has just landed, so uploading works: files that failed earlier without a reason of their own go
    /// now. Dec 29: the last files of a post sat out an hour's wait while larger ones went past them in seconds, and
    /// only quitting the app, which forgets the waits, got them moving.
    /// A refusal goes with it: the relay takes files from this device.
    static func anotherLanded(_ refs: [String]) {
        refs.forEach(dropRefusal)
        forgive(refs.filter { troubles[$0] == nil })
    }

    /// Nothing answered this time: what a relay said earlier is no longer what holds the file up.
    static func dropRefusal(_ ref: String) { if troubles[ref]?.isRefusal == true { troubles[ref] = nil } }

    /// The relay that turned files down last, for the text that says so.
    private(set) static var refusingRelay: String?
    static func noteRefused(by node: String, _ trouble: UploadTrouble, _ ref: String) {
        refusingRelay = node
        note(trouble, ref)
    }

    /// The network changed or the app was opened: failures from before say nothing about now.
    static func forgive(_ refs: [String]) {
        // A file that is gone stays gone whatever the network does: its count goes on, only its wait ends.
        for r in refs { nextTry[r] = nil; if troubles[r] != .fileMissing { fails[r] = nil } }
    }

    /// Two short gaps before the long ones, so a BLIP (a relay mid-restart, a moment of no route)
    /// still recovers in seconds. Without these, honouring the backoff everywhere — which is what
    /// stops the 2-second forever-spin — would also mean a fresh post's media waited a full two
    /// minutes after one unlucky attempt, and "my friends didn't get it for minutes" is the report
    /// that the priority lane exists to prevent. Two quick tries cost 2 wakeups; the forever-spin
    /// cost 1,800 an hour.
    private static let quickGapsMs: [UInt64] = [5_000, 20_000]

    /// The blob reached NO destination this pass — grow the retry gap.
    /// `fresh`: something just posted. Its author is looking at it, so it never waits long.
    static func recordStalled(_ ref: String, fresh: Bool = false) {
        if refusedPendingEnrollment.remove(ref) != nil {
            nextTry[ref] = nowMs() + PendingEnrollment.retryGapMs   // flat, no strike
            awaitingEnrollment.insert(ref)
            return
        }
        if notedNow.remove(ref) == nil { troubles[ref] = nil }
        let n = (fails[ref] ?? 0) + 1
        fails[ref] = n
        let gap: UInt64
        if n <= quickGapsMs.count {
            gap = quickGapsMs[n - 1]                         // 5s, 20s — transient blips
        } else {
            let shift = min(n - 1 - quickGapsMs.count, 5)    // then 2,4,8,16,32,64 min → capped
            gap = min(baseMs << UInt64(shift), capMs)
        }
        nextTry[ref] = nowMs() + (fresh ? min(gap, UploadPatience.freshWaitMs) : gap)
        if nextTry.count > 20_000 {                          // bound memory on huge feeds
            nextTry.removeAll(); fails.removeAll(); troubles.removeAll()
        }
    }
}

@MainActor
enum SharedStore {
    /// The bucket to use for the circle's mailbox: the shared relay if one was set,
    /// otherwise your own bucket *if* you've opted in as the volunteer.
    static func mailboxClient() -> S3Client? {
        if let c = SharedMailboxStore.shared.config, c.isComplete { return S3Client(config: c) }
        if StorageStore.shared.shareCircleMedia { return S3Client(StorageStore.shared) }
        return nil
    }
    /// True when this device participates in a shared mailbox (own volunteer or received relay).
    static var isVolunteering: Bool { mailboxClient() != nil }

    private static func key(_ ref: String) -> String { "haven/media/\(ref)" }
    // Chunks live in a SIBLING directory "<ref>.p/", NOT nested under the manifest key. On a hierarchical
    // disk relay (blobstore local_put maps each key segment to a directory) the manifest key "haven/media/<ref>"
    // is a FILE, so chunks under "haven/media/<ref>/<i>" would force "<ref>" to be a directory too — a
    // file-vs-dir collision that fails the manifest write. "<ref>.p" is a distinct name → no collision.
    private static func chunkKey(_ ref: String, _ i: Int) -> String { "haven/media/\(ref).p/\(i)" }

    // MARK: - Media scope (core blobstore `media_scope_key`)
    //
    // A media ref names no circle, so relay mesh replication used to copy every blob to every sibling
    // relay — a private circle's or a DM's ciphertext landed on a friend's relay that only shares some
    // OTHER circle with us. Before a blob goes to a relay we PUT a content-free marker
    // "haven/media/<ref>.c/<circle>" there; the relay then replicates the ref only to relays that serve
    // that circle. A relay that doesn't serve the circle refuses the marker (403): it is then no
    // destination for this circle's media. Blob keys are unchanged, so every reader, restore and
    // relay-first path — and older clients/relays — are unaffected.
    private static func scopeKey(_ ref: String, _ circleId: String) -> String { "haven/media/\(ref).c/\(circleId)" }
    private static let scopeBody = Data("1".utf8)
    /// "<node>|<circle>" → until: that relay refused to scope media into that circle.
    private static var scopeRefusedUntil: [String: Date] = [:]
    private static func scopeRefused(_ node: String, _ circleId: String) -> Bool {
        (scopeRefusedUntil["\(node)|\(circleId)"] ?? .distantPast) > Date()
    }
    /// A relay refused this circle's scope marker. One of the circle's OWN relays is enrollment lag
    /// (the usual refusal path: roster heal + retry); any other relay simply doesn't serve the circle,
    /// so it is skipped as a media destination for it (re-checked after 30 min).
    private static func noteScopeRefused(_ node: String, _ circleId: String, ref: String) {
        if relayNodes(circleId).contains(node) { noteRefused(node, "media scope", ref: ref); return }
        if scopeRefusedUntil.count > 4096 { scopeRefusedUntil.removeAll() }
        scopeRefusedUntil["\(node)|\(circleId)"] = Date().addingTimeInterval(1800)
        HavenLog.sync("relay \(node.prefix(8)) doesn't serve \(circleId.prefix(12)) — not a media destination for it")
    }
    /// How long each relay has been turning down this circle's files. Gone with the first one it takes.
    private static var refusals: [String: RefusalStreak] = [:]
    /// `node` turned `ref` down. Not every refusal is worth a word to the author: a relay that doesn't serve the
    /// circle was never meant to have the file, one a friend's invite brought hasn't been told about us yet, and
    /// any other usually takes the file a moment later (`healForbiddenRelays`). Only one that goes on is.
    private static func noteTurnedDown(_ node: String, _ circleId: String, ref: String, status: Int) {
        guard relayNodes(circleId).contains(node), !RelayEnrollment.isPending(node) else { return }
        let key = "\(node)|\(circleId)"
        var streak = refusals[key] ?? RefusalStreak()
        // An older relay answers 401 at its ceiling on requests too, for as long as its window lasts.
        let lasting = streak.note(at: Date(), patience: status == 401 ? RequestPace.window + 60 : RefusalStreak.seconds)
        refusals[key] = streak
        if lasting { MediaBackupBackoff.noteRefused(by: node, status == 401 ? .unverified : .refused, ref) }
    }
    private static func tookFile(_ node: String, _ circleId: String) { refusals["\(node)|\(circleId)"] = nil }
    #if DEBUG
    /// Tests: this relay has been refusing for so long already.
    static func ageRefusals(by seconds: TimeInterval) {
        for k in refusals.keys { refusals[k]?.age(by: seconds) }
    }
    static func clearRefusals() { refusals = [:]; paces = [:]; secondSignatureFailed = [:]; scopeRefusedUntil = [:]; lastHeal = .distantPast }
    #endif
    private enum ScopeResult { case scoped, refused(status: Int), full, unreachable }
    /// Scope `ref` to `circleId` on a relay's HTTP interface; the first base that answers decides.
    private static func scopeOverHttp(_ ref: String, _ circleId: String,
                                      urls: [String], token: String) async -> ScopeResult {
        for base in urls where !httpUrlBad(base) {
            switch await httpPut(base, token, scopeKey(ref, circleId), scopeBody) {
            case .success: return .scoped
            case .failure(let e as RelayForbidden): return .refused(status: e.status)
            case .failure(is UploadRefused): return .full
            case .failure: markHttpUrlBad(base)
            }
        }
        return .unreachable
    }

    // MARK: - Chunked media transfer (large-blob fix)
    //
    // A relay/S3 blob is capped at MAX_BLOB = 256 MB (core/haven-net blobstore). Large videos
    // (600 MB+) sealed into ONE blob under "haven/media/<ref>" exceed that, so a GET truncates and
    // the receiver can't play them (photos, ~5 MB, worked). Fix: slice the SEALED bytes into 8 MB
    // chunks under "haven/media/<ref>.p/<i>" and store a tiny manifest under "haven/media/<ref>". On
    // download, fetch chunks IN ORDER and APPEND to a file on disk (streaming — never hold the full
    // sealed blob in RAM, which OOM-killed Android before). Small media (<= one chunk) stays a single
    // sealed blob (no manifest) for back-compat. This format is BYTE-IDENTICAL across iOS/macOS,
    // Android and desktop so they interoperate.
    static let mediaChunkBytes = 8 * 1024 * 1024   // 8 MB — well under MAX_BLOB, memory-safe
    /// Magic prefix that marks a manifest blob (a sealed envelope is JSON starting with '{', so it can
    /// never collide). Exactly these 9 bytes, then a JSON body.
    static let manifestMagic = Data("HVCHUNK1\n".utf8)

    /// Build the manifest blob for a sealed media of `sizes` chunk lengths.
    private static func makeManifest(sizes: [Int]) -> Data {
        let total = sizes.reduce(0, +)
        let json: [String: Any] = ["v": 1, "chunks": sizes.count, "total": total, "sizes": sizes]
        var out = manifestMagic
        out.append((try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8))
        return out
    }
    /// How the file of a manifest was cut. Empty when it is none, or doesn't say.
    private static func manifestSizes(_ blob: Data) -> [Int] {
        guard blob.count > manifestMagic.count, blob.prefix(manifestMagic.count) == manifestMagic,
              let obj = try? JSONSerialization.jsonObject(with: blob.dropFirst(manifestMagic.count)) as? [String: Any],
              let sizes = obj["sizes"] as? [Int], sizes.allSatisfy({ (1...UploadParts.largest).contains($0) }) else { return [] }
        return sizes
    }
    /// If `blob` is a chunk manifest, return the parsed chunk count; else nil (legacy/small single blob).
    private static func parseManifest(_ blob: Data) -> Int? {
        guard blob.count > manifestMagic.count, blob.prefix(manifestMagic.count) == manifestMagic else { return nil }
        let body = blob.suffix(from: blob.startIndex + manifestMagic.count)
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let n = obj["chunks"] as? Int, n > 0 else { return nil }
        return n
    }

    /// True when a destination holds a COMPLETE copy of `ref` — every chunk, not merely the manifest.
    ///
    /// A probe that asks only "is `haven/media/<ref>` there?" cannot tell a finished upload from a
    /// manifest stranded over a partial chunk set, and answering yes to the second is PERMANENT: the
    /// ref goes into `MediaBackupLedger`, no later pass revisits it, and the missing windows are never
    /// sent again. Readers are then stuck for good — `restore` resumes at the first absent chunk,
    /// fails on it, keeps the partial, and does the identical thing on every retry until the fetch
    /// backoff gives up and the post settles on "No longer available". Field case: a 5-chunk video
    /// whose relay copy held chunks 0–2, retried for days, while the author's device showed it as
    /// safely backed up.
    ///
    /// `head` is whatever the destination returned for the manifest key; nil = it has nothing. A
    /// non-manifest head means a small unchunked blob, whose presence IS completeness.
    ///
    /// Otherwise probe the LAST window only. An upload that dies partway leaves a TAIL of missing
    /// chunks, so one probe catches that whole class at O(1) rather than spending N round-trips
    /// against a 137-window video. It cannot catch a hole in the MIDDLE — that shape came from mesh
    /// replication pulling a manifest ahead of its chunks, which is fixed at the source (chunks now
    /// rank ahead of manifests, and a manifest whose chunks didn't arrive is dropped), and `restore`
    /// now falls through to other relays for any chunk a source lacks.
    private static func holdsCompleteBlob(_ ref: String, head: Data?,
                                          has: (String) async -> Bool) async -> Bool {
        guard let head else { return false }
        guard let chunks = parseManifest(head), chunks > 0 else { return true }
        for i in 0..<chunks {
            if !(await has(chunkKey(ref, i))) { return false }
        }
        return true
    }

    /// Is this device's own copy of `ref` one that is stored in windows? Judged with a margin:
    /// sealing adds a little, and a "yes" that is wrong costs one small read.
    private static func ownCopyIsChunked(_ ref: String) -> Bool {
        guard let url = MediaStore.shared.storagePath(for: ref),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
        else { return false }
        return size > mediaChunkBytes - 256 * 1024
    }

    // MARK: - Resumable chunked restore (.part bookkeeping)
    //
    // A chunked relay download used to be all-or-nothing: any chunk miss threw the temp file away,
    // so a 600 MB video over a flaky tunnel restarted from chunk 0 every retry — the mirror image
    // of the upload-resume problem (frame-33 peer resume already fixed the peer path). Chunks are
    // fetched IN ORDER and appended, so resume state is just "how many leading chunks are in the
    // .part file", persisted in a sidecar next to it. The manifest's chunk count keys validity: a
    // count mismatch (different seal uploaded meanwhile) discards the partial.
    nonisolated private static var restorePartsDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("haven-relay-parts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    nonisolated private static func restorePartURL(_ ref: String) -> URL {
        let safe = SHA256.hash(data: Data(ref.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
        return restorePartsDir.appendingPathComponent("\(safe).part")
    }
    /// `fp` identifies the exact sealed bytes the partial was built from — see `manifestFingerprint`.
    /// Optional so a partial written by an older build (which recorded no fingerprint) simply fails
    /// the match and restarts, which is the safe direction: continuing it could splice two seals.
    private struct RestorePartMeta: Codable { let chunks: Int; var got: Int; var fp: String? }
    nonisolated private static func restoreMetaURL(_ ref: String) -> URL {
        restorePartURL(ref).appendingPathExtension("meta")
    }
    /// How many leading windows of THIS seal are already on disk. The `fp` check is what makes that
    /// "of this seal" rather than merely "of something with the same number of windows" — two seals of
    /// one file normally agree on chunk count, so the count alone let a partial cross seals silently.
    nonisolated private static func loadRestorePart(_ ref: String, chunks: Int, fp: String) -> Int {
        guard let d = try? Data(contentsOf: restoreMetaURL(ref)),
              let m = try? JSONDecoder().decode(RestorePartMeta.self, from: d),
              m.chunks == chunks, m.fp == fp, m.got > 0, m.got <= chunks,
              FileManager.default.fileExists(atPath: restorePartURL(ref).path) else { return 0 }
        return m.got
    }
    nonisolated private static func saveRestorePart(_ ref: String, chunks: Int, got: Int, fp: String) {
        if let d = try? JSONEncoder().encode(RestorePartMeta(chunks: chunks, got: got, fp: fp)) {
            try? d.write(to: restoreMetaURL(ref), options: .atomic)
        }
    }
    nonisolated private static func clearRestorePart(_ ref: String) {
        try? FileManager.default.removeItem(at: restorePartURL(ref))
        try? FileManager.default.removeItem(at: restoreMetaURL(ref))
    }
    /// Reclaim abandoned partials (untouched > 7 days) — cheap, called opportunistically.
    private static var sweptRestoreParts = false
    private static func sweepRestorePartsOnce() {
        guard !sweptRestoreParts else { return }
        sweptRestoreParts = true
        let dir = restorePartsDir
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
            for url in items {
                if let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   Date().timeIntervalSince(m) > 7 * 86_400 {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    /// The relay node ids serving a circle (the common path) — posts are mirrored to ALL of them
    /// and read from any (graceful fallback if one is down). Ordered so live public HTTP (Mac CF
    /// tunnel) is tried before a long-dead NAS that still sits in the active pool.
    private static func relayNodes(_ circleId: String) -> [String] {
        preferLiveRelays(RelayMailboxStore.shared.relays(forCircle: circleId))
    }

    /// Sort relays: own host → public HTTP → proven alive → others; mid-backoff last.
    private static func preferLiveRelays(_ nodes: [String]) -> [String] {
        let own = RelayHost.shared.serving ? RelayHost.shared.nodeId.lowercased() : ""
        func score(_ n: String) -> Int {
            var s = 0
            let nl = n.lowercased()
            if !own.isEmpty, nl == own { s += 1_000 }
            if let http = RelayMailboxStore.shared.httpInterface(n) {
                if http.urls.contains(where: { RelayMailboxStore.urlReachableByOthers($0) }) { s += 200 }
                else { s += 40 }
            }
            if RelayHealth.shared.provenAlive(n, withinMs: 900_000) { s += 100 }
            else if !RelayHealth.shared.available(n) { s -= 80 }
            return s
        }
        return nodes.sorted { a, b in
            let sa = score(a), sb = score(b)
            if sa != sb { return sa > sb }
            return a < b
        }
    }
    /// First configured relay — for "does this circle have a relay at all" checks.
    private static func relayNode(_ circleId: String) -> String? {
        relayNodes(circleId).first
    }

    /// Relay node ids to MIRROR media to / FETCH media from — the circle's own relays PLUS every other
    /// known relay. Media keys (`haven/media/<ref>`) are content-addressed and NOT gated per circle,
    /// so a blob may safely live on ANY relay the members can reach — but since audit F4 they are no
    /// longer permission-FREE: `blob_forbidden` denies any peer it does not already know as a member
    /// of some circle it serves, media included. A device earns that only by publishing its
    /// account-signed roster (`publishDeviceRoster`). Treat a refusal from these relays as "publish
    /// the roster and retry" (`healForbiddenRelays`), never as "this relay is down" — conflating the
    /// two is what reported present-but-refused media as NOT FOUND. Mirroring to every known relay is what makes media land when a circle's own
    /// relays are all offline/NAT-unreachable but some OTHER relay (e.g. a hosted/NAS relay configured
    /// for a different circle) is reachable — that relay accepts the media even though it forbids the
    /// device's mailbox writes. Content-addressed keys make the extra puts idempotent, unreachable
    /// relays fail fast and back off, and mesh anti-entropy replicates the blob onto the circle's own
    /// relays once they return; a friend who shares any of these relays fetches it directly. `allRelays`
    /// is already active-only (deleted/forgotten relays excluded); s3: pseudo-nodes are handled by S3.
    private static func mediaDests(_ circleId: String) -> [String] {
        // relayNodes already preferLiveRelays; append other known relays the same way.
        let nodes = relayNodes(circleId).filter { !$0.hasPrefix("s3:") }
        var extra: [String] = []
        // …except a relay that refused this circle's scope marker: it doesn't serve the circle and
        // must hold none of its media (see `scopeKey`).
        for r in RelayMailboxStore.shared.allRelays() where !r.hasPrefix("s3:") && !nodes.contains(r)
            && !scopeRefused(r, circleId) {
            extra.append(r)
        }
        return nodes + preferLiveRelays(extra)
    }
    /// The relays that may hold a file one of these circles names, each of them once. A relay keeps a file under one
    /// name, whichever circle it is in. Asked circle by circle, the same relay got the same question for each of them:
    /// with fifteen circles and conversations fifteen times for every photo that is not there, and "Load history" over a
    /// few hundred of those used up what it answers one device in five minutes.
    private static func mediaRelays(_ circleIds: [String]) -> [String] {
        var seen = Set<String>()
        return circleIds.flatMap { mediaDests($0) }.filter {
            !(RelayHost.shared.serving && $0 == RelayHost.shared.nodeId) && seen.insert($0).inserted
        }
    }
    /// This device's OWN S3 bucket (the owner uses its credentials directly).
    static func ownerS3() -> S3Client? { S3Client(StorageStore.shared) }
    private static func isOwner(_ circleId: String) -> Bool {
        PresignStore.shared.ownedCircles.contains(circleId) && ownerS3() != nil
    }
    /// True when a circle has *some* mailbox — a Haven relay, a pre-signed pool, or raw S3 creds.
    static func hasMailbox(_ circleId: String) -> Bool {
        relayNode(circleId) != nil || isOwner(circleId) || PresignStore.shared.hasPool(circleId) || mailboxClient() != nil
    }

    /// Seal a locally-held media blob to the circle and store it in the circle's mailbox
    /// (relay if set, else S3) — idempotent.
    /// `force` (recovery only): re-seal and OVERWRITE the blob on every reachable destination,
    /// bypassing the "already has it" probe. A blob is content-addressed and write-once, so a blob
    /// sealed the wrong way (the 1.0.7 device-signed media bug) stays frozen — the normal path probes,
    /// sees the relay already holds THAT ref, and skips. Forcing re-uploads the correctly-sealed bytes
    /// to the same key (every PUT replaces by key), which is what recovers a friend's stuck media.
    /// Returns whether some destination now holds the blob (a probe hit, or — under `force` — accepted
    /// the freshly re-sealed overwrite). The recovery migration uses this to know a ref is repaired.
    @discardableResult
    /// `reseal` discards any cached seal and seals afresh from the plaintext. Distinct from `force`,
    /// which only re-PUTs bytes we may already have uploaded: a REPAIR needs new bytes, because the
    /// thing that changed is the RECIPIENT SET, and re-uploading the old seal repairs nothing while
    /// truthfully reporting success. Media is sealed once and never re-sealed, so a member who joins
    /// after a blob was posted is not one of its recipients and can never open it — the roster-skew
    /// case the seal-reuse guard below silently made permanent.
    ///
    /// `deferMirrorWhenWarm` (backfill only): if the probe finds a relay another device can read
    /// already holding the blob, the remaining uploads are redundancy — skip them while the device is
    /// not cool enough for background mirroring (`HeavyWorkPolicy.Conditions.backgroundMirrorAllowed`).
    /// The next 2-minute sweep re-enqueues the ref as a mirror job, gated accordingly.
    ///
    /// A false return has recorded the stall (`MediaBackupBackoff`), once: this is the one place that does.
    static func backup(ref: String, circleId: String, engine: Engine, force: Bool = false,
                       reseal: Bool = false, deferMirrorWhenWarm: Bool = false) async -> Bool {
        MediaBackupBackoff.beginTry(ref)
        let ok = await backupTries(ref: ref, circleId: circleId, engine: engine, force: force, reseal: reseal,
                                   deferMirrorWhenWarm: deferMirrorWhenWarm)
        if ok { MediaBackupBackoff.recordLanded(ref) } else { MediaBackupBackoff.recordStalled(ref) }
        return ok
    }

    /// Get something just posted to the FIRST relay its circle can fetch it from, the nearest one first, and stop
    /// there. The post waits for this and nothing else: the other relays get their copies afterwards.
    static func backupFresh(ref: String, circleId: String, engine: Engine) async -> FreshCopy {
        guard MediaStore.shared.storagePath(for: ref).map({ FileManager.default.fileExists(atPath: $0.path) }) == true else {
            return await backup(ref: ref, circleId: circleId, engine: engine) ? .landed(more: false) : .failed
        }
        guard HeavyWorkPolicy.mayMoveOverLink(ultraConstrained: LowDataMonitor.shared.effective == .ultra,
                                              satelliteSafe: MediaStore.shared.maySendOnUltraConstrained(ref)) else {
            MediaBackupBackoff.recordStalled(ref, fresh: true)
            return .failed
        }
        MediaBackupBackoff.beginTry(ref)
        // My own hosted relay is this disk. It never stands in for one that others can reach.
        let own = RelayHost.shared.serving ? RelayHost.shared.nodeId : ""
        let dests = mediaDests(circleId)
        var landed = false
        if !own.isEmpty, dests.contains(own) {
            landed = await backupOnce(ref: ref, circleId: circleId, engine: engine, only: [own])
        }
        let serving = Set(relayNodes(circleId))
        var relays = dests.filter { $0 != own }.map { node -> UploadDestinations.Relay in
            let open = (RelayMailboxStore.shared.httpInterface(node)?.urls ?? []).filter { !httpUrlBad($0) }
            return .init(id: node, servesCircle: serving.contains(node),
                         near: open.contains { !RelayMailboxStore.urlReachableByOthers($0) },
                         publicAddress: open.contains { RelayMailboxStore.urlReachableByOthers($0) },
                         pausing: open.isEmpty && !RelayHealth.shared.available(node))
        }
        if mediaS3(for: circleId) != nil {
            relays.insert(.init(id: "s3", servesCircle: true, publicAddress: true), at: 0)
        }
        let all = UploadDestinations.order(relays)
        // Only the circle's own relays say whether the connection is the trouble: someone else's relay refusing a
        // circle it doesn't serve is no sign of life for this upload.
        let counts = Set(relays.filter(\.servesCircle).map(\.id))
        func tryAll() async -> (at: String?, answered: Bool) {
            var left = all, answered = false, more = true
            // Ask who is there before the file is offered to anyone. One relay after the other, each until its time was up,
            // a small photo waited a minute and more behind one that was away.
            while more {
                let there: Set<String>
                (there, more) = await whoAnswers(left, ref: ref, circleId: circleId, serving: serving.union(["s3"]))
                let got = await UploadDestinations.firstCopy(to: left.filter(there.contains)) { dest in
                    let reach = Reach()
                    let ok = await backupOnce(ref: ref, circleId: circleId, engine: engine, only: [dest], reach: reach)
                    return (ok, reach.answered && counts.contains(dest))
                }
                answered = answered || got.answered
                if got.at != nil { return (got.at, true) }
                left.removeAll(where: there.contains)   // it didn't take it: then another one
            }
            return (nil, answered)
        }
        var got = await tryAll()
        if got.at == nil, await healForbiddenRelays(engine: engine, gap: 4) {   // see `backupTries`
            let again = await tryAll()
            got = (again.at, got.answered || again.answered)
        }
        if got.at != nil || (landed && counts.isEmpty) {
            MediaBackupBackoff.recordLanded(ref)
            let more = all.contains { !MediaBackupLedger.has($0, ref) && !scopeRefused($0, circleId) }
            return .landed(more: more)
        }
        if !got.answered, !counts.isEmpty { MediaBackupBackoff.dropRefusal(ref); return .unreachable }
        MediaBackupBackoff.recordStalled(ref, fresh: true)
        return .failed
    }

    /// The destinations of `order` that say something now, in that order: the first that takes the file's marker, and those
    /// that answered before it. Someone else's relay (not in `serving`) only ends the wait when none of the circle's is left.
    /// `more`: one took it, so others may not have had the time to say anything.
    private static func whoAnswers(_ order: [String], ref: String, circleId: String, serving: Set<String>) async -> (there: Set<String>, more: Bool) {
        if order.isEmpty || order == ["s3"] { return (Set(order), false) }
        enum Word: Sendable { case ready, said, silent }
        let tries = order.map { dest -> @MainActor () async -> Word in
            {
                if dest == "s3" { return await mediaS3(for: circleId)?.headObjectExists(key: key(ref)) == nil ? .silent : .ready }
                // Held after a pending-enrollment refusal: `backupOnce` notes that, without asking again.
                guard RelayEnrollment.mayAttempt(dest), !scopeRefused(dest, circleId) else { return .said }
                switch await sendSmall(dest, key: scopeKey(ref, circleId), scopeBody) {
                case .took(let base):
                    scopedJustNow["\(dest)|\(ref)|\(circleId)"] = (Date(), base)
                    return .ready
                case .refused, .full: return .said
                case .unreachable: return .silent
                }
            }
        }
        let own = Set(order.indices.filter { serving.contains(order[$0]) })
        scopedJustNow = scopedJustNow.filter { Date().timeIntervalSince($0.value.at) < 60 }
        let got = await QuickSend.race(tries, gapMs: QuickSend.nextRelayMs, capMs: QuickSend.giveUpMs) { got in
            let ready = got.filter { $0.value == .ready }.keys
            return ready.contains(where: own.contains) || (!ready.isEmpty && own.isSubset(of: Set(got.keys)))
        }
        return (Set(got.filter { $0.value != .silent }.map { order[$0.key] }), got.values.contains(.ready))
    }
    /// Markers a relay took a moment ago, and by which address (nil = the direct connection).
    private static var scopedJustNow: [String: (at: Date, base: String?)] = [:]

    private enum Small: Sendable { case took(base: String?), refused(status: Int), full, unreachable }
    /// Get something small to one relay, by every way there is (`QuickSend.ways`). For what someone just posted: an
    /// address, or a relay, that failed a moment ago is asked all the same.
    private static func sendSmall(_ node: String, key: String, _ body: Data) async -> Small {
        let http = RelayMailboxStore.shared.httpInterface(node)
        // On a mobile connection an address in the home network leads nowhere.
        let near = nearFirst(http?.urls ?? []), others = near.filter(RelayMailboxStore.urlReachableByOthers)
        let urls = LowDataMonitor.shared.onCellular ? others + near.filter { !others.contains($0) } : near
        let ways = QuickSend.ways(urls, resting: Set(urls.filter(httpUrlBad)))
        var failed = Set<String>()
        let tries = ways.map { way -> @MainActor () async -> Small in
            {
                switch way {
                case .address(let base), .again(let base):
                    if case .again = way {
                        // It didn't hang, it failed: a new connection would do no better.
                        guard !failed.contains(base) else { return .unreachable }
                        HavenHTTP.renew()
                    }
                    switch await httpPut(base, http?.token ?? "", key, body) {
                    case .success: clearHttpUrlBad(base); return .took(base: base)
                    case .failure(let e as RelayForbidden): return .refused(status: e.status)
                    case .failure(is UploadRefused): return .full
                    case .failure:
                        if !Task.isCancelled { failed.insert(base) }
                        return .unreachable
                    }
                case .direct:
                    guard let c = await RelayClients.client(node, evenIfResting: true) else { return .unreachable }
                    do { try await c.put(key: key, data: body); return .took(base: nil) }
                    catch {
                        if RelayEnrollment.isForbidden(error) { return .refused(status: 403) }
                        if !Task.isCancelled { RelayHealth.shared.recordFailure(node) }
                        return .unreachable
                    }
                }
            }
        }
        let time = QuickSend.time(bytes: body.count)
        let got = await QuickSend.race(tries, gapMs: time.nextWayMs, capMs: time.giveUpMs) {
            $0.values.contains { if case .unreachable = $0 { false } else { true } }
        }
        let answer = got.values.first { if case .took = $0 { true } else { false } }
            ?? got.values.first { if case .unreachable = $0 { false } else { true } } ?? .unreachable
        // What goes next doesn't start with an address that said nothing while another way worked.
        failed.formUnion(urls.filter { hung($0, ways, got) })
        if case .took(let base?) = answer { failed.remove(base) }
        failed.forEach(markHttpUrlBad)
        return answer
    }
    /// `address` was asked and had not answered by the end.
    private static func hung(_ address: String, _ ways: [QuickSend.Way], _ got: [Int: Small]) -> Bool {
        guard let i = ways.firstIndex(of: .address(address)), got[i] == nil else { return false }
        return got.keys.contains { $0 > i } || got.isEmpty
    }

    /// Whether a relay answered at all during one try, whatever it said.
    private final class Reach { var answered = false }

    /// The addresses of a relay, the one on this network first: the same relay through a public tunnel is the
    /// same disk by a far longer way.
    private static func nearFirst(_ urls: [String]) -> [String] {
        urls.filter { !RelayMailboxStore.urlReachableByOthers($0) } + urls.filter { RelayMailboxStore.urlReachableByOthers($0) }
    }

    private static func backupTries(ref: String, circleId: String, engine: Engine, force: Bool,
                                    reseal: Bool, deferMirrorWhenWarm: Bool) async -> Bool {
        // ULTRA-CONSTRAINED LINK: previews only, by EVERY upload path. The queue filters its own jobs
        // (MediaBackupQueue.drain), but a friend's media-wanted ask, a direct-ask re-probe or a
        // quarantine re-seal call this directly — and one of those put a 330 KB original on the relay
        // while the link was forced to satellite (e2e `satellite holds back the full photo`). Not
        // uploaded is not lost: the persisted queue re-offers it when the link improves, and an asker
        // re-asks.
        if !HeavyWorkPolicy.mayMoveOverLink(ultraConstrained: LowDataMonitor.shared.effective == .ultra,
                                            satelliteSafe: MediaStore.shared.maySendOnUltraConstrained(ref)) {
            HavenLog.sync("backup ref=\(ref.prefix(12)) held — link is ultra-constrained (previews only)")
            return false
        }
        if await backupOnce(ref: ref, circleId: circleId, engine: engine, force: force, reseal: reseal,
                            deferMirrorWhenWarm: deferMirrorWhenWarm) { return true }
        // Nothing took the blob and at least one relay REFUSED it rather than being down: publish our
        // roster to the refusers and try once more, exactly as `restore` does for the read side. A
        // device that has never been authorized anywhere otherwise never gets its FIRST blob up — and
        // because that upload failure is invisible, the damage surfaces much later as a fetch that
        // genuinely 404s, an absence manufactured entirely by a permissions problem.
        guard await healForbiddenRelays(engine: engine) else { return false }
        return await backupOnce(ref: ref, circleId: circleId, engine: engine, force: force, reseal: reseal,
                                deferMirrorWhenWarm: deferMirrorWhenWarm)
    }

    /// Copy a sealed blob from a relay that HOLDS it to the circle's relays that don't, for a ref this
    /// device can no longer produce (the local plaintext is gone, so there is nothing to seal).
    ///
    /// This is a pure CIPHERTEXT copy and changes nothing about the privacy model: relays only ever
    /// store sealed envelopes, and `key(ref)` is content-addressed on the PLAINTEXT, so another
    /// relay's envelope is a valid blob under the same key even though its nonce (and therefore its
    /// bytes) differ from any seal we would have made. The device moves bytes it usually cannot even
    /// open. No key material is read, derived or transmitted.
    ///
    /// Memory: chunked blobs are copied ONE 8 MB window at a time, never reassembled — the whole
    /// point of the chunk format. A single-blob media is by definition <= one window.
    private static func mirrorSealedAcrossRelays(ref: String, circleId: String) async -> Bool {
        let dests = mediaDests(circleId)
        // One relay is worth asking too: it may hold the file already, and then this upload is done. Without the
        // question it failed for ever, silently, and the post waited with it.
        guard !dests.isEmpty else { return false }

        typealias Endpoint = (node: String, base: String, token: String)
        var holders: [Endpoint] = []
        var missing: [Endpoint] = []
        // OUR OWN HOSTED RELAY is a destination too, and it has no HTTP interface to itself — it is
        // the local store. Without this the Mac that HOSTS a relay was skipped entirely by the
        // mirror, so anything living only on the NAS relay never reached it. `backupOnce` has the
        // same own-relay branch for the upload path; the mirror needs it for the same reason.
        var ownRelayNeeds = false
        let ownNode = RelayHost.shared.serving ? RelayHost.shared.nodeId.lowercased() : ""
        if !ownNode.isEmpty, dests.contains(where: { $0.lowercased() == ownNode }) {
            _ = RelayHost.shared.localPut(scopeKey(ref, circleId), scopeBody)   // scope before the blob
            if RelayHost.shared.localHas(key(ref)) {
                MediaBackupLedger.mark(ownNode, ref)
            } else {
                ownRelayNeeds = true
            }
        }
        var asked = 0, answered = 0
        for node in dests where node.lowercased() != ownNode && RelayEnrollment.mayAttempt(node) {
            asked += 1
            guard let http = RelayMailboxStore.shared.httpInterface(node) else { continue }
            // Scope first: a relay that doesn't serve this circle gets none of its media, and one
            // that already holds the blob (a reshare) learns it belongs to this circle too.
            switch await scopeOverHttp(ref, circleId, urls: http.urls, token: http.token) {
            case .scoped: break
            case .refused: noteScopeRefused(node, circleId, ref: ref); continue
            case .full, .unreachable: continue
            }
            guard let base = http.urls.first(where: { !httpUrlBad($0) }) else { continue }
            // HEAD first (see `probeHttpHold`): a holder's bytes are only needed if some relay is
            // MISSING the blob, and usually none is — the old GET probe downloaded the whole blob
            // from every holder on every pass just to learn that.
            switch await probeHttpHold(ref, base: base, token: http.token) {
            case .complete:
                MediaBackupLedger.mark(node, ref)
                holders.append((node, base, http.token))
            case .absent, .incomplete:
                missing.append((node, base, http.token)); answered += 1
            case .refused:
                noteRefused(node, "mirror probe", ref: ref)
            case .unreachable:
                markHttpUrlBad(base)   // unreachable — not "absent"
            }
        }
        guard !holders.isEmpty else {
            // "Nobody has it" takes an answer. A relay that is away may well hold it.
            if !missing.isEmpty, answered == asked, ownNode.isEmpty || ownRelayNeeds { MediaBackupBackoff.note(.fileMissing, ref) }
            // Nobody reachable holds it and we cannot re-seal it — genuinely stalled: `backup` takes the
            // backoff, rather than re-probing every relay on every 2-minute pass forever.
            HavenLog.sync("media mirror NO-SOURCE ref=\(ref) — no reachable relay holds it")
            return false
        }
        guard !missing.isEmpty || ownRelayNeeds else { return true }   // everyone reachable holds it
        // Something needs a copy: NOW fetch the source's manifest key (for a single-blob media this is
        // the media itself) from the first holder that still serves it.
        var picked: (src: Endpoint, head: Data)?
        for h in holders {
            if case .success(let d?) = await httpGet(h.base, h.token, key(ref)) { picked = (h, d); break }
        }
        guard let (src, head) = picked else {
            HavenLog.sync("media mirror ref=\(ref) — holders stopped serving it between probe and copy")
            return true   // still on at least one relay; the next pass retries the copy
        }
        let chunks = parseManifest(head)

        var mirrored = false
        // Fill our OWN hosted relay from the holder, straight into the local store — no HTTP round
        // trip to ourselves. Same window-at-a-time discipline so a big video never lands in RAM whole.
        if ownRelayNeeds {
            var ok = true
            if let n = chunks {
                for i in 0..<n {
                    guard case .success(let maybeWindow) = await httpGet(src.base, src.token, chunkKey(ref, i)),
                          let window = maybeWindow else { ok = false; break }
                    if !RelayHost.shared.localPut(chunkKey(ref, i), window) { ok = false; break }
                }
            }
            if ok, RelayHost.shared.localPut(key(ref), head) {   // manifest last, same as below
                MediaBackupLedger.mark(ownNode, ref)
                mirrored = true
                HavenLog.sync("media mirror ref=\(ref) \(src.node.prefix(8))→OWN relay windows=\(chunks ?? 1)")
            } else {
                HavenLog.sync("media mirror INCOMPLETE ref=\(ref) → OWN relay — windows unavailable")
            }
        }
        for dst in missing {
            var ok = true
            if let n = chunks {
                for i in 0..<n {
                    guard case .success(let maybeWindow) = await httpGet(src.base, src.token, chunkKey(ref, i)),
                          let window = maybeWindow else { ok = false; break }
                    if case .failure = await httpPut(dst.base, dst.token, chunkKey(ref, i), window) { ok = false; break }
                }
            }
            guard ok else {
                HavenLog.sync("media mirror INCOMPLETE ref=\(ref) → \(dst.node.prefix(8)) — windows unavailable")
                continue
            }
            // Manifest LAST: its presence is what makes the media resolvable, so publishing it before
            // its windows would advertise a blob that reassembles short.
            if case .success = await httpPut(dst.base, dst.token, key(ref), head) {
                MediaBackupLedger.mark(dst.node, ref)
                mirrored = true
                HavenLog.sync("media mirror ref=\(ref) \(src.node.prefix(8))→\(dst.node.prefix(8)) windows=\(chunks ?? 1)")
            }
        }
        if mirrored { MediaBackupBackoff.recordLanded(ref) }
        return true   // the blob is safe on at least one relay either way
    }

    /// The upload stopped at reading this device's own file, not at the relay.
    private static func sealedCopyGone(_ e: Error) -> Bool { (e as? URLError)?.code == .cannotOpenFile || e is CocoaError }

    /// `only`: these destinations and no others (relay ids, "s3").
    private static func backupOnce(ref: String, circleId: String, engine: Engine, force: Bool = false,
                                   reseal: Bool = false, deferMirrorWhenWarm: Bool = false,
                                   only: [String]? = nil, reach: Reach? = nil) async -> Bool {
        // Skip entirely if this blob is already confirmed on EVERY destination — before the expensive
        // file read + seal. Content-addressed keys never change, so a confirmed upload is permanent.
        // This is what stops the periodic backfill from re-sending media the relay already has.
        // mediaDests broadens beyond the circle's own (possibly all-NAT'd) relays to any reachable
        // shared relay, so a video isn't stranded when the circle's relay is offline.
        let destNodes = only.map { $0.filter { $0 != "s3" } } ?? mediaDests(circleId)
        let s3 = only.map { $0.contains("s3") } ?? true ? mediaS3(for: circleId) : nil
        let allConfirmed = !force
            && destNodes.allSatisfy { MediaBackupLedger.has($0, ref) }
            && (s3 == nil || MediaBackupLedger.has("s3", ref))
        if allConfirmed && (!destNodes.isEmpty || s3 != nil) { MediaBackupBackoff.recordLanded(ref); return true }
        guard let url = MediaStore.shared.storagePath(for: ref),
              FileManager.default.fileExists(atPath: url.path) else {
            // No local plaintext, so we cannot seal — but that must NOT mean a relay which lacks the
            // blob stays empty forever. Adding a second relay after the fact (the Mac relay next to
            // the NAS) left it permanently missing every older item: nothing in the system ever
            // copies a blob relay→relay, and the only device that could re-upload had long since
            // evicted the original file. Mirror the CIPHERTEXT instead.
            return await mirrorSealedAcrossRelays(ref: ref, circleId: circleId)
        }

        // ---- Probe phase: NO file read, NO seal. `key(ref)` is content-addressed — independent of
        // the sealed bytes — so every unconfirmed destination can be asked "do you already hold it?"
        // first. Sealing costs ~2× the file size in transient RAM (a 600 MB video → GBs), and doing it
        // only to find every unconfirmed relay unreachable/in backoff made EVERY backfill pass spike
        // memory for nothing. Only a destination that is REACHABLE and MISSING the blob justifies the
        // read+seal below; an unreachable one is retried on a later pass, after its backoff.
        enum Route { case ownRelay; case http(base: String, token: String); case dial(RelayClient) }
        var uploads: [(node: String, route: Route)] = []
        var s3Needs = false
        var landed = false   // some destination holds it (probe hit) or accepted it (upload)

        // S3/HTTP bucket — the DEFAULT media transport (see the upload ordering note below).
        if s3 != nil, force {
            s3Needs = true   // recovery: overwrite unconditionally, no head probe
        } else if let s3, !MediaBackupLedger.has("s3", ref) {
            switch await s3.headObjectExists(key: key(ref)) {
            case .some(true): MediaBackupLedger.mark("s3", ref); landed = true; reach?.answered = true
            case .some(false): s3Needs = true; reach?.answered = true
            case .none: break   // bucket unreachable — don't seal on its behalf
            }
        } else if s3 != nil { landed = true }

        for node in destNodes {
            if !force && MediaBackupLedger.has(node, ref) { landed = true; continue }   // already confirmed
            // Held after a pending-enrollment refusal: skip it this pass — no probe, no strike.
            guard RelayEnrollment.mayAttempt(node) else {
                MediaBackupBackoff.notePendingEnrollment(ref); reach?.answered = true; continue
            }
            // Our OWN hosted relay: the local store answers instantly (no dial).
            if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
                // Scope first (our own store: no gate) — so our relay never offers this ref to a
                // sibling of another circle, including when it already holds it (a reshare).
                _ = RelayHost.shared.localPut(scopeKey(ref, circleId), scopeBody)
                // localHas, NOT localGet != nil: this only asks "is it already there?", and localGet
                // reads the WHOLE blob to answer it — a full media file, hundreds of MB for a video,
                // pulled into memory on the MAIN ACTOR (RelayHost is @MainActor). The 2-minute media
                // backfill runs this for every ref the device knows, so hosting a relay meant reading
                // your entire media library into RAM on the main thread every two minutes. That is the
                // "my Mac became unresponsive after I enabled the relay" report: not the relay serving
                // peers, but the host's own backup check. localHas answers from the index.
                //
                // COMPLETE, not merely present — see `holdsCompleteBlob`. `localGet` is only reached
                // once chunk 0 is known to exist, i.e. once the manifest key is known to be a ~100-byte
                // manifest rather than a whole media file: reading a full blob here is precisely the
                // trap `localHas` was introduced to avoid.
                if !force, RelayHost.shared.localHas(key(ref)) {
                    let head: Data? = RelayHost.shared.localHas(chunkKey(ref, 0)) || ownCopyIsChunked(ref)
                        ? RelayHost.shared.localGet(key(ref))
                        : Data()   // not chunked → presence is completeness
                    if await holdsCompleteBlob(ref, head: head, has: { RelayHost.shared.localHas($0) }) {
                        MediaBackupLedger.mark(node, ref); landed = true
                    } else {
                        HavenLog.sync("backup probe ref=\(ref.prefix(12)) own-relay: manifest present but chunks INCOMPLETE — re-uploading")
                        uploads.append((node, .ownRelay))
                    }
                }
                else { uploads.append((node, .ownRelay)) }
                continue
            }
            // Plain-HTTP interface first (the reliable cross-NAT path). A reachable relay that
            // answers is authoritative — the iroh path serves the SAME store, so don't also dial.
            var scoped = false
            if let just = scopedJustNow["\(node)|\(ref)|\(circleId)"], let base = just.base, !httpUrlBad(base),
               Date().timeIntervalSince(just.at) < 60 {
                scoped = true; reach?.answered = true   // `whoAnswers` has just left the marker there
            } else if let http = RelayMailboxStore.shared.httpInterface(node) {
                // Scope the ref on this relay BEFORE anything else (probe hit or upload). A refusal
                // means the relay doesn't serve this circle: it gets none of the circle's media.
                switch await scopeOverHttp(ref, circleId, urls: nearFirst(http.urls), token: http.token) {
                case .scoped: scoped = true; reach?.answered = true
                case .refused(let status):
                    noteScopeRefused(node, circleId, ref: ref); reach?.answered = true
                    noteTurnedDown(node, circleId, ref: ref, status: status)
                    continue
                case .full: MediaBackupBackoff.note(.relayFull, ref); reach?.answered = true; continue
                case .unreachable: break   // no HTTP door answered — the dial below scopes + probes
                }
            }
            if scoped, let http = RelayMailboxStore.shared.httpInterface(node) {
                // Recovery: don't probe — queue an overwrite to the first good base and move on.
                if force {
                    if let base = nearFirst(http.urls).first(where: { !httpUrlBad($0) }) {
                        uploads.append((node, .http(base: base, token: http.token)))
                        continue
                    }
                }
                var resolved = false
                var refused = false
                for base in nearFirst(http.urls) where !httpUrlBad(base) {
                    // HEAD, not GET: the old probe downloaded the WHOLE blob (every photo, in full)
                    // just to learn "yes, it's there" — and after a history recovery the phone did
                    // that for every recovered photo, from the relay it had just downloaded it from.
                    // Complete, not merely present (see `holdsCompleteBlob`); a relay that doesn't
                    // speak HEAD gets the old GET probe. Paid at most once per (ref, relay): a blob
                    // that checks out is marked in the ledger and never probed again.
                    let probe = await probeHttpHold(ref, base: base, token: http.token)
                    switch probe {
                    case .complete:
                        RelayMailboxStore.shared.markSeen(node)
                        MediaBackupLedger.mark(node, ref); landed = true
                        resolved = true
                    case .incomplete, .absent:
                        if probe == .incomplete {
                            HavenLog.sync("backup probe ref=\(ref.prefix(12)) relay=\(node.prefix(8)): manifest present but chunks INCOMPLETE — re-uploading")
                        }
                        uploads.append((node, .http(base: base, token: http.token)))
                        resolved = true
                    case .refused:
                        // Reachable and healthy — it just doesn't know us. Backing off here would
                        // strand our media on a relay that would happily store it once authorized.
                        // Its other URLs and the iroh dial reach the SAME store behind the SAME
                        // membership gate — asking again only multiplies the refusal (and a dial
                        // in cooldown then took a relay-health strike for a relay that answered).
                        noteRefused(node, "media probe", ref: ref)
                        noteTurnedDown(node, circleId, ref: ref, status: 403)
                        refused = true
                    case .unreachable:
                        markHttpUrlBad(base)
                    }
                    if resolved || refused { break }
                }
                if resolved || refused { continue }
            }
            // iroh fallback — RelayClients honors RelayHealth backoff (nil = skip WITHOUT sealing).
            guard let c = await RelayClients.client(node) else {
                HavenLog.sync("backup probe SKIP ref=\(ref) relay=\(node.prefix(8)) — unreachable/backing off (no http, no dial)")
                continue
            }
            if !scoped {
                // No HTTP door took the marker: scope over the dial (same store, same gate).
                do { try await c.put(key: scopeKey(ref, circleId), data: scopeBody); reach?.answered = true }
                catch {
                    if RelayEnrollment.isForbidden(error) {
                        noteScopeRefused(node, circleId, ref: ref); reach?.answered = true
                        noteTurnedDown(node, circleId, ref: ref, status: 403)
                    }
                    else { RelayHealth.shared.recordFailure(node) }
                    continue
                }
            }
            if force {
                uploads.append((node, .dial(c)))
            } else {
                // A THROW here means the dial failed — NOT that the relay lacks the blob. Queueing
                // an upload on a failed probe is what burned a full re-seal (~2× file size in RAM)
                // every pass: the probe re-armed the dial cooldown microseconds before the put,
                // which then bailed on it. Unreachable ⇒ skip this relay, retry next pass.
                do {
                    if try await c.has(key: key(ref)) {
                        RelayHealth.shared.recordSuccess(node); RelayMailboxStore.shared.markSeen(node)
                        // Complete, not merely present — see `holdsCompleteBlob`. `has` carries no
                        // bytes, so the manifest is only GET-ed once chunk 0 proves the blob is
                        // chunked (and therefore that the manifest key is tiny).
                        let firstThere = try await c.has(key: chunkKey(ref, 0))
                        let head: Data? = firstThere || ownCopyIsChunked(ref)
                            ? await c.get(key: key(ref))
                            : Data()
                        if await holdsCompleteBlob(ref, head: head, has: { (try? await c.has(key: $0)) ?? false }) {
                            MediaBackupLedger.mark(node, ref); landed = true
                        } else {
                            HavenLog.sync("backup probe ref=\(ref.prefix(12)) relay=\(node.prefix(8)): manifest present but chunks INCOMPLETE — re-uploading")
                            uploads.append((node, .dial(c)))
                        }
                    } else {
                        RelayHealth.shared.recordSuccess(node)   // it answered — it just lacks it
                        uploads.append((node, .dial(c)))
                    }
                } catch {
                    HavenLog.sync("backup probe SKIP ref=\(ref) relay=\(node.prefix(8)) — dial failed: \(error.localizedDescription)")
                    // A pending-enrollment refusal is not an outage: no relay-health strike.
                    if !(RelayEnrollment.isForbidden(error) && RelayEnrollment.absorbRefusal(node, ref: ref)) {
                        RelayHealth.shared.recordFailure(node)
                    }
                    continue
                }
            }
        }

        // MIRRORING WAITS FOR A COOL DEVICE. A backfill job of my own media whose probe just found a
        // relay another device can read holding it is no longer "the only copy is here" — what is
        // left is redundancy, and sealing + uploading a full blob for redundancy on a warm phone is
        // the rc.3 heat report. Report it as landed (it IS safe on a relay); the next 2-minute sweep
        // re-enqueues it as a mirror job, which the drain only runs while the device is cool.
        if deferMirrorWhenWarm, s3Needs || !uploads.isEmpty,
           !HeavyWorkMonitor.current.backgroundMirrorAllowed {
            let ownHex = RelayHost.shared.serving ? RelayHost.shared.nodeId : ""
            if MediaBackupLedger.hasAnyRemote(ref, ownRelayHex: ownHex) {
                HavenLog.sync("backup ref=\(ref.prefix(12)): already on a relay — mirroring to \(uploads.count + (s3Needs ? 1 : 0)) more dest(s) deferred until the device cools [\(HeavyWorkMonitor.current.reason)]")
                MediaBackupBackoff.recordLanded(ref)
                MediaUploadProgress.shared.finish(ref)
                return true
            }
        }

        guard s3Needs || !uploads.isEmpty else {
            // Every unconfirmed destination either turned out to already hold the blob (now in the
            // ledger) or was unreachable/backing off — the file is never read or sealed this pass.
            if !landed { HavenLog.sync("backup NO-DEST ref=\(ref)") }
            else { MediaBackupBackoff.recordLanded(ref) }
        // The ring's job is done the moment the ledger can answer; leaving the entry behind
        // would keep a finished upload showing as in-flight.
        if landed { MediaUploadProgress.shared.finish(ref) }
            return landed
        }

        // ---- Seal to a TEMP FILE, now known to be needed by at least one reachable destination.
        // File→file in NATIVE memory (seal_circle_media_file): a large video sealed via the in-memory
        // path forces the whole sealed envelope through one contiguous Swift `Data`, which TRAPS
        // (EXC_BREAKPOINT in __DataStorage.init) when the allocation can't be satisfied — the app
        // crashed the instant a big video was posted. Sealing to disk keeps the big buffers off the
        // managed heap; the uploads below then stream the sealed file in 8 MB windows (never whole).
        // OFF the main thread — the serial backup queue runs these back-to-back.
        // A file shared to several circles at once is sealed ONCE for all of them (see `MediaCircleSets`);
        // the set is part of the cached seal's name so a seal made for fewer circles is never reused.
        let sealSet = MediaCircleSets.shared.sealSet(ref: ref, circleId: circleId)
        guard MediaRef.isSafe(ref),
              let sealedURL = MediaRef.contained(in: url.deletingLastPathComponent(),
                                                 ".seal-\(ref)\(MediaCircleSets.tag(sealSet)).tmp") else {
            HavenLog.sync("backup refused a malformed ref")
            return false
        }
        // REUSE an existing seal rather than making a new one per attempt. Two reasons, and the first
        // is a correctness bug, not an optimisation:
        //
        // 1. Sealing is NOT byte-stable. The envelope carries per-recipient key material, so its size
        //    moves as device rosters arrive (observed on one 297 MB video across retries: 297496263,
        //    297487820, 297498198 bytes) — and even with an identical recipient set the nonce differs,
        //    so the bytes change while the LENGTH stays the same. A resumed chunked upload skips the
        //    windows already stored and sends the rest from the NEW seal, producing a blob that
        //    reassembles to the right length and decrypts to nothing. The same-length case is the
        //    common one, so this would corrupt silently and look like "media won't open".
        // 2. Re-sealing 297 MB on every retry, every ~90s, for an upload that keeps failing, is a
        //    staggering amount of CPU and disk for no gain.
        //
        // `seal_circle_media_file` writes `<out>.part` and renames, so a file AT this path is a
        // COMPLETE seal — never a half-written one. Stale seals are bounded below.
        let existing = (try? sealedURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]))
        var sealedOK = false
        if !reseal, let existing, (existing.fileSize ?? 0) > 0,
           let made = existing.contentModificationDate,
           Date().timeIntervalSince(made) < 24 * 3600 {
            HavenLog.sync("backup ref=\(ref): reusing the existing seal (stable bytes → resume is safe)")
            sealedOK = true
        } else {
            if reseal { HavenLog.sync("backup ref=\(ref): RE-SEALING (repair — the recipient set may have changed)") }
            if existing != nil { try? FileManager.default.removeItem(at: sealedURL) }   // stale → re-seal
            // On the engine actor: the seal holds the engine's state mutex for the whole seal (read →
            // lock → seal), and un-gated it was a holder the hold log could not name — gated bodies
            // were seen waiting 2.2s for the mutex with no gated holder to blame.
            sealedOK = await engine.run {
                if $0.sealCircleMediaFileMulti(circleIds: sealSet, inPath: url.path, outPath: sealedURL.path) { return true }
                // Shared to several circles, one of which I have left since: no seal can name that one any more, and
                // the file could never be uploaded for the others either.
                let known = Set($0.circles().map(\.id))
                let left = sealSet.filter(known.contains)
                guard left.contains(circleId), left.count < sealSet.count else { return false }
                return $0.sealCircleMediaFileMulti(circleIds: left, inPath: url.path, outPath: sealedURL.path)
            }
        }
        if !sealedOK {
            // Both copies are on this disk until the upload is done, so a full device fails here and only for
            // what is large: the photos of a post go up and its videos never start.
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let room = await hasRoom(forOpening: bytes, beside: url)
            MediaBackupBackoff.note(room ? .fileTrouble : .deviceFull, ref)
        }
        guard sealedOK,
              let sealedSize = (try? FileManager.default.attributesOfItem(atPath: sealedURL.path)[.size] as? Int) ?? nil
        else { HavenLog.sync("backup SEAL-FAIL ref=\(ref)"); return false }
        let chunked = sealedSize > mediaChunkBytes
        // Identity of the exact bytes about to be uploaded. A destination's stored windows may only be
        // skipped if WE put them there from THESE bytes — the at-rest seal for a ref is not immutable
        // (a fresh nonce per seal, plus per-recipient key material that moves as rosters arrive), and
        // another device of this account may have uploaded the same ref from a seal of its own. Only
        // needed for the chunked path; a small blob is one whole PUT with nothing to resume.
        // Streamed and off the main actor: this is a hash of hundreds of MB.
        let sealFp: String = chunked
            ? await Task.detached(priority: .utility) { MediaUploadPlan.sealFingerprint(fileURL: sealedURL) ?? "" }.value
            : ""
        HavenLog.sync("backup ref=\(ref) size=\(sealedSize) chunked=\(chunked) dests=\(uploads.count + (s3Needs ? 1 : 0)) s3=\(s3Needs)")

        // 1) S3/HTTP bucket FIRST — the DEFAULT media transport. Plain HTTPS traverses any NAT,
        //    whereas the iroh blob ALPN (haven/blob/1) drops its outbound datagrams over a
        //    pure-relay cross-NAT path (noq/iroh fork bug), so blob transfers that must cross a NAT
        //    stall and die while messaging on the same relay path works.
        if s3Needs, let s3 {
            do {
                try await putMediaFile(ref: ref, dest: "s3", sealedURL: sealedURL, size: sealedSize,
                                       sealFp: sealFp, force: force,
                                       exists: { await s3.headObjectExists(key: $0) }, read: { try? await s3.getObject(key: $0) }) {
                    try await s3.putObject(key: $0, data: $1)
                }
                HavenLog.sync("backup s3-put OK ref=\(ref) size=\(sealedSize) chunked=\(chunked)")
                MediaBackupLedger.mark("s3", ref); landed = true
            }
            catch { HavenLog.sync("backup s3-put FAIL ref=\(ref): \(error.localizedDescription)") }
        }
        // 2) Mirror to every relay that probed reachable-and-missing (redundancy + the LAN/hosted
        //    fast-path). Content-addressed key → idempotent re-puts.
        for (node, route) in uploads {
            switch route {
            case .ownRelay:
                // Our OWN hosted relay: store directly in the local mailbox (no iroh self-dial).
                //
                // The put's failure is HONOURED — both halves of that used to be thrown away, and a
                // chunked upload cannot survive it. `localPut` returns false when the store write
                // fails, and `_ =` discarded it, so `putMediaFile`'s window loop carried on past a
                // window that never landed and then wrote the manifest at the end regardless. That
                // leaves a manifest promising N chunks over a store holding fewer — and because every
                // later probe asks only whether the MANIFEST is there, the upload is then considered
                // done forever and the missing windows are never re-sent. The outer `try?` + the
                // unconditional `mark` below completed the trap: even a thrown failure was recorded as
                // a successful backup. A window that doesn't land must stop the upload BEFORE the
                // manifest is written, and must not be marked as landed.
                do {
                    try await putMediaFile(ref: ref, dest: node, sealedURL: sealedURL, size: sealedSize,
                                           sealFp: sealFp, force: force,
                                           exists: { RelayHost.shared.localHas($0) }, read: { RelayHost.shared.localGet($0) }) { k, d in
                        guard RelayHost.shared.localPut(k, d) else { throw URLError(.cannotWriteToFile) }
                    }
                    MediaBackupLedger.mark(node, ref); landed = true
                } catch {
                    HavenLog.sync("backup own-relay put FAIL ref=\(ref): \(error.localizedDescription) — NOT marked as landed; retrying next pass")
                }
            case .http(let base, let token):
                do {
                    try await putMediaFile(
                        ref: ref, dest: node, sealedURL: sealedURL, size: sealedSize,
                        sealFp: sealFp, force: force,
                        // HEAD, not GET: a resume probe used to download each 8 MB window it asked about.
                        exists: { await httpExists(base, token, $0) },
                        read: { (try? await httpGet(base, token, $0).get()) ?? nil }) { k, d in
                        try await putPart(base, token, k, d, rate: partSizes[node]?.rate)
                    }
                    RelayMailboxStore.shared.markSeen(node)
                    RelayEnrollment.confirm(node)
                    tookFile(node, circleId)
                    HavenLog.sync("backup http-put OK ref=\(ref) relay=\(node.prefix(8))")
                    MediaBackupLedger.mark(node, ref); landed = true
                } catch let e as UploadRefused {
                    // It answered: its address stays open for the files behind this one, and a dial reaches the
                    // same full disk.
                    MediaBackupBackoff.note(e.trouble, ref)
                    HavenLog.sync("backup http-put NOT STORED ref=\(ref) relay=\(node.prefix(8)) size=\(sealedSize): \(e.trouble)")
                } catch let e as RelayForbidden {
                    noteTurnedDown(node, circleId, ref: ref, status: e.status)
                    // Reachable and healthy — it just doesn't know this device yet. Neither remedy below
                    // applies: backing the URL off strands the blob on a relay that would store it, and
                    // the blob dial goes through the SAME membership gate, so it only repeats the
                    // refusal. Record it and let the heal + retry in `backup` publish our roster first.
                    noteRefused(node, "media upload \(ref.prefix(10))", ref: ref)
                    HavenLog.sync("backup http-put REFUSED ref=\(ref) relay=\(node.prefix(8)) — not an outage; roster publish pending")
                } catch let e where sealedCopyGone(e) {
                    // Two tries at one file at once (just posted, and asked for by a friend): the first is through and
                    // has cleared the sealed copy away. That is no fault of the relay, whose address used to be
                    // closed for a minute over it.
                    if MediaBackupLedger.has(node, ref) { landed = true }
                    HavenLog.sync("backup http-put ENDED ref=\(ref) relay=\(node.prefix(8)): its sealed copy is gone, landed=\(landed)")
                } catch {
                    markHttpUrlBad(base)
                    HavenLog.sync("backup http-put FAIL ref=\(ref) relay=\(node.prefix(8)): \(error.localizedDescription) — trying blob dial")
                    // The HTTP interface died mid-upload — fall back to the iroh dial (same store).
                    guard let c = await RelayClients.client(node) else { continue }
                    do {
                        try await putMediaFile(ref: ref, dest: node, sealedURL: sealedURL, size: sealedSize,
                                               sealFp: sealFp, force: force,
                                               // `has` is an exact, cheap existence check here — no download.
                                               exists: { try? await c.has(key: $0) }, read: { await c.get(key: $0) }) { try await c.put(key: $0, data: $1) }
                        RelayHealth.shared.recordSuccess(node); RelayMailboxStore.shared.markSeen(node)
                        tookFile(node, circleId)
                        HavenLog.sync("backup blob-dial OK ref=\(ref) relay=\(node.prefix(8)) size=\(sealedSize) — cross-NAT blob path WORKS")
                        RelayEnrollment.confirm(node)
                        MediaBackupLedger.mark(node, ref); landed = true
                    }
                    catch {
                        HavenLog.sync("backup blob-dial FAIL ref=\(ref) relay=\(node.prefix(8)) size=\(sealedSize): \(error.localizedDescription)")
                        if !(RelayEnrollment.isForbidden(error) && RelayEnrollment.absorbRefusal(node, ref: ref)) {
                            RelayHealth.shared.recordFailure(node)   // backoff still applies; the CLIENT is kept — see below
                        }
                    }
                }
            case .dial(let c):
                do {
                    try await putMediaFile(ref: ref, dest: node, sealedURL: sealedURL, size: sealedSize,
                                           sealFp: sealFp, force: force,
                                           // `has` is an exact, cheap existence check here — no download.
                                           exists: { try? await c.has(key: $0) }, read: { await c.get(key: $0) }) { try await c.put(key: $0, data: $1) }
                    RelayHealth.shared.recordSuccess(node); RelayMailboxStore.shared.markSeen(node)
                    tookFile(node, circleId)
                    HavenLog.sync("backup blob-dial OK ref=\(ref) relay=\(node.prefix(8)) size=\(sealedSize) — cross-NAT blob path WORKS")
                    RelayEnrollment.confirm(node)
                    MediaBackupLedger.mark(node, ref); landed = true
                }
                catch {
                    HavenLog.sync("backup blob-dial FAIL ref=\(ref) relay=\(node.prefix(8)) size=\(sealedSize): \(error.localizedDescription)")
                    if !(RelayEnrollment.isForbidden(error) && RelayEnrollment.absorbRefusal(node, ref: ref)) {
                        RelayHealth.shared.recordFailure(node)   // backoff still applies; the CLIENT is kept — see below
                    }
                }
            }
        }
        if !landed { HavenLog.sync("backup NO-DEST ref=\(ref)") }
        else { MediaBackupBackoff.recordLanded(ref) }
        // The ring's job is done the moment the ledger can answer; leaving the entry behind
        // would keep a finished upload showing as in-flight.
        if landed {
            MediaUploadProgress.shared.finish(ref)
            // Drop the seal ONLY on success. Deleting it on every exit (the old unconditional defer)
            // is what forced a fresh, byte-different seal on each retry. A failed attempt keeps it so
            // the next one resumes against identical bytes; the 24h staleness check above bounds it,
            // and the scratch sweep reclaims anything abandoned.
            try? FileManager.default.removeItem(at: sealedURL)
        }
        return landed
    }

    /// Publish this device's account-signed device roster to every known relay under
    /// `haven/devroster/<myAccountHex>`. A device connects to a relay AS its DEVICE id, but a HEADLESS
    /// relay only knows ACCOUNT ids (from the operator's link), so without this it `ERR forbidden`s
    /// every one of the account's devices' mailbox ops — "my own NAS relay rejects my phone". The wire
    /// (from `exportOwnRoster`) carries the account bundle + an account-SIGNED DeviceList, so the relay
    /// verifies it WITHOUT decrypting anything and then authorizes the account's device ids (see
    /// haven-net `verify_devroster`). The key is permission-free, so this write is allowed BEFORE
    /// authorization (it's the bootstrap). Idempotent + cheap; call on the sync timer so a restarted
    /// relay re-learns our devices promptly.
    /// Relays that already hold this exact roster, and when we confirmed it. A roster is ~30 KB (each
    /// device credential carries a hybrid PQ signature), and this ran on the sync tick against every
    /// relay — tens of KB every couple of minutes, per relay, forever, whether or not anything had
    /// changed. That is what was timing out (`relay put timed out` / ConnectionLost) and starving the
    /// rest of sync. Content is what matters, so key on the wire's hash: an unchanged roster is
    /// re-sent only after `ROSTER_REPUBLISH` as liveness, and any CHANGE republishes immediately.
    private static var rosterPublished: [String: (hash: Int, at: Date)] = [:]
    private static let rosterRepublish: TimeInterval = 1800   // 30 min

    static func publishDeviceRoster(engine: Engine, force: Bool = false) async {
        // SharedStore is a @MainActor enum: every engine call here used to take the Rust mutex ON
        // MAIN (stall detector, 2026-09-01: 0.50s parked in publishDeviceRoster → exportOwnRoster
        // behind the sync pass's seal). Each one is a pass on the engine actor.
        guard let r = await engine.run({ $0.exportOwnRoster().first }) else { HavenLog.sync("devroster SKIP — no own roster yet"); return }
        let key = "haven/devroster/\(r.accountHex)"
        let wire = r.wire
        let wireHash = wire.hashValue
        HavenLog.sync("devroster publish acct=\(r.accountHex.prefix(8)) size=\(wire.count) → \(RelayMailboxStore.shared.allRelays().count) relays")
        var skipped = 0
        for node in RelayMailboxStore.shared.allRelays() where !node.hasPrefix("s3:") {
            if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
                _ = RelayHost.shared.localPut(key, wire); continue
            }
            // Already holds these exact bytes and confirmed recently → nothing to say.
            if !force, let seen = rosterPublished[node], seen.hash == wireHash,
               Date().timeIntervalSince(seen.at) < rosterRepublish {
                skipped += 1
                continue
            }
            // Plain-HTTP interface first (the cross-NAT path), else the iroh dial.
            let httpIf = RelayMailboxStore.shared.httpInterface(node)
            if httpIf == nil || httpIf!.urls.allSatisfy(httpUrlBad) {
                HavenLog.sync("devroster relay=\(node.prefix(8)) no usable HTTP (\(httpIf == nil ? "no interface" : "all URLs backed off")) — dialing")
            }
            if let http = httpIf {
                var done = false
                for base in http.urls where !httpUrlBad(base) {
                    switch await httpPut(base, http.token, key, wire) {
                    case .success:
                        RelayMailboxStore.shared.markSeen(node)
                        rosterPublished[node] = (wireHash, Date())
                        HavenLog.sync("devroster http-put OK relay=\(node.prefix(8))")
                        // A 200 here does NOT mean the relay STORED it — see the note on the blob
                        // path below. This is the rung the phone actually uses, so the self-adopt
                        // has to hang off THIS success or a device whose roster version regressed
                        // never climbs back above the fleet's copy.
                        await adoptOwnRosterIfOutranked(engine: engine)
                        done = true
                    case .failure(is RelayForbidden):
                        // The devroster key is permission-FREE, so a refusal here is the relay rejecting
                        // our SIGNATURE, not our membership — `noteRefused` would only schedule a heal
                        // that repeats this very publish. Still never back the URL off: this is the one
                        // write that authorizes all the others, and sealing it for two minutes is how a
                        // device stays unauthorized (and unable to upload) far longer than it needs to.
                        HavenLog.sync("devroster http-put REFUSED relay=\(node.prefix(8)) — signature rejected, trying dial")
                    case .failure(is UploadRefused): break   // it answered: no room is not an outage
                    case .failure(let error):
                        // Say why: this is the write that authorizes every other one, and a silent
                        // back-off here left a device locked out with nothing in the log to show for it.
                        HavenLog.sync("devroster http-put FAIL relay=\(node.prefix(8)) \(base): \(error)")
                        markHttpUrlBad(base)
                    }
                    if done { break }
                }
                if done { continue }
            }
            guard let c = await RelayClients.client(node) else {
                HavenLog.sync("devroster SKIP relay=\(node.prefix(8)) — unreachable")
                continue
            }
            do {
                try await c.put(key: key, data: wire)
                RelayHealth.shared.recordSuccess(node); RelayMailboxStore.shared.markSeen(node)
                rosterPublished[node] = (wireHash, Date())
                HavenLog.sync("devroster blob-put OK relay=\(node.prefix(8)) — relay should now authorize our device")
                // A 200 does NOT mean the relay STORED it. `verify_devroster_put` answers an
                // out-of-date version with AuthOnly: it takes our signed device ids into the auth
                // union, KEEPS the newer blob on disk, and still replies 200 OK. So the rollback
                // remedy below never ran — it hangs off the `catch`, and there is no error.
                //
                // That is not cosmetic. If this device's roster version regressed (a reset or a
                // reinstall restarts it low while the account id stays the same), every peer rejects
                // our current roster as a replay — `verify_and_store_roster` refuses any contact
                // roster whose version is <= the one it holds. They then never learn THIS device id,
                // so anything we seal under it is unopenable to them and our device-signed call
                // frames fail their declared-vs-signer check. Pulling our own roster back fixes it at
                // the source: the `acct_id == my_id` branch UNION-merges and re-signs, so the version
                // climbs past whatever the fleet holds instead of racing it from underneath.
                await adoptOwnRosterIfOutranked(engine: engine)
            } catch {
                HavenLog.sync("devroster blob-put FAIL relay=\(node.prefix(8)): \(error.localizedDescription)")
                // Record it, like every OTHER failure path does. Without this a relay that never
                // answers accumulates no backoff from roster publishing, so the 120s backfill tick
                // re-attempts it forever — 9 of 22 failures in one 20-minute window came from here,
                // against a relay advertising a private address nobody outside its own LAN can reach.
                // `available()` is what gates the other paths, and it can only hold a relay off if
                // somebody tells it the relay is failing.
                RelayHealth.shared.recordFailure(node)
                await adoptNewerOwnRosterAndRetry(node: node, key: key, sent: wire, engine: engine, error: error)
            }
        }
        if skipped > 0 {
            HavenLog.sync("devroster: \(skipped) relay(s) already hold this exact roster — not re-sending \(wire.count) B each")
        }
    }

    /// When we last pulled our own roster back to union-merge it (see the call site above).
    private static var lastOwnRosterAdopt = Date.distantPast

    /// Pull our OWN account's roster from the relays and let the engine union-merge it.
    ///
    /// Safe by construction: `ingestRosterWire` verifies the ACCOUNT signature, and only our account
    /// key could have produced it — a relay can serve these bytes, never forge them. For our own
    /// account the engine unions devices and revocations (both grow-only) and re-signs, so this can
    /// only ever move the version FORWARD and can never drop a device another of our devices
    /// registered. Throttled: the wire is tens of KB and the answer changes rarely.
    private static func adoptOwnRosterIfOutranked(engine: Engine) async {
        guard Date().timeIntervalSince(lastOwnRosterAdopt) > 600 else { return }
        lastOwnRosterAdopt = Date()
        let mine = await engine.run { $0.myNodeHex() }   // off-main (0.53s parked here at launch)
        guard mine.count == 64 else { return }
        if await fetchContactRoster(accountHex: mine, engine: engine) {
            HavenLog.sync("devroster: adopted + union-merged our OWN roster — version now moves ahead of the fleet's copy")
        }
    }

    /// Recover from a REFUSED publish of our own roster.
    ///
    /// `verify_devroster_put` applies a rollback defense: a validly-signed roster whose version is
    /// strictly older than the one already stored is refused. That is correct against replay, but it
    /// deadlocks a device that has simply fallen behind — say another of our devices published a newer
    /// version. The publish is the BOOTSTRAP that authorizes this device, so being refused means the
    /// device can never become authorized, and every later op (media PUT, media GET, frame-9 call
    /// forwarding) is forbidden too. Nothing else teaches us the newer roster: `fetchContactRoster`
    /// runs for CONTACTS, and self-sync doesn't cover a relay we can't yet write to.
    ///
    /// So adopt what we're being out-versioned by, then publish again at that version. Pulling our own
    /// roster is safe for the same reason the relay's check is: `ingestRosterWire` verifies the account
    /// signature, and only our account key could have produced it — a relay can serve it, never forge it.
    private static func adoptNewerOwnRosterAndRetry(node: String, key: String, sent: Data, engine: Engine, error: Error) async {
        guard error.localizedDescription.lowercased().contains("forbidden") else { return }
        guard let acct = await engine.run({ $0.exportOwnRoster().first?.accountHex }) else { return }
        HavenLog.sync("devroster refused by \(node.prefix(8)) — pulling the newer roster it holds and re-publishing")
        guard await fetchContactRoster(accountHex: acct, engine: engine) else {
            HavenLog.sync("devroster: could not read our own stored roster back from any relay — still unauthorized on \(node.prefix(8))")
            return
        }
        guard let fresh = await engine.run({ $0.exportOwnRoster().first }), fresh.wire != sent else {
            HavenLog.sync("devroster: adopted roster is identical to the one refused — refusal is NOT a version rollback on \(node.prefix(8))")
            return
        }
        guard let c = await RelayClients.client(node) else { return }
        do {
            try await c.put(key: key, data: fresh.wire)
            RelayHealth.shared.recordSuccess(node); RelayMailboxStore.shared.markSeen(node)
            HavenLog.sync("devroster blob-put OK relay=\(node.prefix(8)) after adopting its newer roster — this device is authorized again")
        } catch {
            HavenLog.sync("devroster STILL refused by \(node.prefix(8)) after adopting: \(error.localizedDescription)")
        }
    }

    /// PULL a CONTACT's device roster from the relays and ingest it — the missing half of
    /// `publishDeviceRoster`, which only ever pushed OUR OWN.
    ///
    /// The only other way to learn a contact's roster is frame 27, sent over a DIRECT iroh send on the
    /// periodic sweep. That never arrives when neither peer is directly reachable — two CGNAT networks,
    /// Starlink being the everyday case. Without their roster `accountForDevice` cannot map their
    /// signing device to their account, so every device-signed call frame they send us fails the
    /// declared-vs-signer check and is discarded as a forgery. That is precisely "the callee answers,
    /// the caller sits on Calling forever": their ACCEPT arrives and we throw it away. The relay has
    /// been holding their roster the whole time — nobody ever asked it for one.
    ///
    /// Safe against a hostile relay: `ingestRosterWire` verifies the ACCOUNT signature over the
    /// DeviceList itself and refuses anything that doesn't bind to the account named in the key, so a
    /// relay can serve these bytes but cannot forge or alter them.
    /// When each contact's roster was last ASKED for. A contact whose roster is on no relay never
    /// becomes resolvable, so without a backoff the caller retries them on every sync tick forever —
    /// every relay, every contact, HTTP timeouts overlapping — which is a dial storm, and iroh
    /// answers a dial storm with unbounded path-discovery churn. Ask rarely; the cost of being a few
    /// minutes late to a roster is nothing next to that.
    private static var rosterPullAt: [String: Date] = [:]
    private static let rosterPullBackoff: TimeInterval = 600   // 10 min

    static func rosterPullDue(_ accountHex: String) -> Bool {
        let k = accountHex.lowercased()
        guard let last = rosterPullAt[k] else { return true }
        return Date().timeIntervalSince(last) > rosterPullBackoff
    }
    static func noteRosterPullAttempt(_ accountHex: String) {
        rosterPullAt[accountHex.lowercased()] = Date()
        if rosterPullAt.count > 500 { rosterPullAt.removeAll() }
    }
    /// Forget the backoff — for one contact, or everyone (nil). Called when there is NEW reason to
    /// expect the roster is fetchable now: a relay was just adopted (a pull that ran with no relay
    /// to ask burned the whole 10 min on nothing), a friend was approved, an invite grant arrived.
    static func clearRosterPullBackoff(_ accountHex: String? = nil) {
        if let accountHex { rosterPullAt.removeValue(forKey: accountHex.lowercased()) }
        else { rosterPullAt.removeAll() }
    }
    /// Whether a roster pull has anywhere to look: a relay to ask, or our own hosted store. With
    /// none, an attempt learns nothing and must NOT start the backoff clock.
    static func rosterPullHasCandidates() -> Bool {
        RelayHost.shared.serving || RelayMailboxStore.shared.allRelays().contains { !$0.hasPrefix("s3:") }
    }

    /// Posted when a contact's roster CHANGED, which moves the circle epoch. The observer re-seals
    /// my history under the new epoch (see `backfillMailbox`) — matching AccountStore's
    /// `didAdoptSeedlessNotification` convention.
    static let rosterEpochChangedNotification = Notification.Name("haven.rosterEpochChanged")

    /// Learn a contact's device roster from any relay that has it.
    ///
    /// Returns true once the roster is KNOWN. Crucially it keeps asking the remaining relays when a
    /// copy is merely already-current: stopping at the first relay holding the same version pins this
    /// device to a stale roster while its siblings move on. Only a roster that actually CHANGED ends
    /// the search — and that is also the only case that must re-seal history under the new epoch.
    @discardableResult
    static func fetchContactRoster(accountHex: String, engine: Engine) async -> Bool {
        let acct = accountHex.lowercased()
        guard acct.count == 64 else { return false }
        let key = "haven/devroster/\(acct)"
        var known = false

        // -1 refused, 0 already current, 1 stored (changed).
        func ingest(_ wire: Data, from node: String?) async -> Bool {
            // The ingest drains pending epoch envelopes (deserialize + verify per event) — real CPU,
            // and it ran on main (0.63s at launch). Off-main under the gate.
            let status = await engine.run { $0.ingestRosterWireStatus(wire: wire) }
            if status < 0 {
                HavenLog.sync("devroster REFUSED \(acct.prefix(8)) — forged, or a rollback to an older version")
                return false
            }
            known = true
            if let node { RelayMailboxStore.shared.markSeen(node) }
            guard status > 0 else { return false }   // already current: keep looking for a newer one
            HavenLog.sync("devroster PULLED \(acct.prefix(8)) — roster CHANGED")
            // The roster changed, so the circle epoch moved. Anything I already posted under the
            // PREVIOUS epoch is unreadable to a member who joins or advances past it, and the full
            // re-seal is the documented repair — it just was never triggered from here, so the fix
            // waited on the next periodic backfill.
            NotificationCenter.default.post(name: SharedStore.rosterEpochChangedNotification, object: nil)
            return true
        }

        // Our own hosted store first — no dial, and a relay-hosting device usually already holds it.
        if RelayHost.shared.serving, let wire = RelayHost.shared.localGet(key), !wire.isEmpty,
           await ingest(wire, from: nil) {
            return true
        }
        for node in RelayMailboxStore.shared.allRelays() where !node.hasPrefix("s3:") {
            if RelayHost.shared.serving, node == RelayHost.shared.nodeId { continue }
            if let http = RelayMailboxStore.shared.httpInterface(node) {
                for base in http.urls where !httpUrlBad(base) {
                    switch await httpGet(base, http.token, key) {
                    case .success(let wire):
                        if let wire, !wire.isEmpty, await ingest(wire, from: node) { return true }
                    case .failure(is RelayForbidden):
                        noteRefused(node, "devroster read for \(acct.prefix(8))")
                    case .failure:
                        markHttpUrlBad(base)
                    }
                }
            }
            guard let c = await RelayClients.client(node) else { continue }
            if let wire = await c.get(key: key), !wire.isEmpty {
                RelayHealth.shared.recordSuccess(node)
                if await ingest(wire, from: node) { return true }
            }
        }
        return known
    }

    /// The bucket used for MEDIA in this circle: the owner's own creds for a circle whose pre-signed
    /// pool we mint, else the shared/volunteer mailbox bucket. Same selection as `uploadEvent`.
    private static func mediaS3(for circleId: String) -> S3Client? {
        isOwner(circleId) ? ownerS3() : mailboxClient()
    }

    /// PUT one sealed media blob that lives in a FILE through a destination's key/value writer,
    /// STREAMING the file in 8 MB windows so the whole sealed blob is never resident on the managed
    /// heap (a large video's sealed envelope is hundreds of MB — holding it whole traps the allocator).
    /// Large → 8 MB chunk keys + a manifest; small → a single blob. Same wire format as `putMedia`.
    /// `exists` lets a destination say it already holds a chunk key, so an interrupted upload RESUMES
    /// instead of restarting.
    ///
    /// Without it, this loop re-sent every window from 0 on every attempt — and a phone only gets a
    /// foreground session plus ~30s of background time, while iOS suspends the app the moment the user
    /// leaves. So a 600 MB video (≈75 windows) would upload maybe 20 of them, get suspended, and start
    /// again at window 0 next time. It never converges: the blob is simply larger than what one
    /// uninterrupted session can push, and no amount of retrying fixes that when every retry throws away
    /// the progress. That is the difference between "slow" and "never", and it is why an upload could sit
    /// on the same indicator for hours.
    ///
    /// `exists` alone is NOT enough to make that safe, and this is the correctness half. "The
    /// destination holds window i" does not mean "window i was sliced from THESE bytes": sealing is not
    /// byte-stable, so a seal replaced part-way through an upload — or, routinely, ANOTHER DEVICE OF
    /// THIS ACCOUNT uploading the same ref from its own seal — leaves windows that all probe present
    /// and belong to a different envelope. Splicing them produces a blob of exactly the right length
    /// that decrypts to nothing. So `dest`/`sealFp` gate the probe: only the leading windows WE wrote
    /// to THIS destination from THESE bytes may be asked about at all. See `MediaUploadPlan`, and its
    /// Android (`MediaUploadPlan.kt`) and desktop (`mediaresume.rs`) twins.
    ///
    /// How large a part is goes by how fast this destination took the last ones (`UploadParts`), unless the copy that is
    /// there, cut as its manifest says, is missing some: `read` gets that manifest. Its other parts may still be there, or
    /// with another relay that copied them, and parts cut in another way would not join with those.
    private static func putMediaFile(ref: String, dest: String, sealedURL: URL, size: Int,
                                     sealFp: String = "", force: Bool = false,
                                     exists: (String) async -> Bool?,
                                     read: (String) async -> Data?,
                                     put rawPut: (String, Data) async throws -> Void) async throws {
        // The same file twice at once (just posted, and asked for by a friend) would be cut twice, each in its own way,
        // over the same keys: the second waits, and has nothing left to do when the first got it there.
        let name = "\(dest)|\(ref)", lane = uploadLanes[name] ?? UploadTurn()
        uploadLanes[name] = lane
        lane.users += 1
        defer { lane.users -= 1; if lane.users == 0 { uploadLanes[name] = nil } }
        var waited = false
        while lane.busy { waited = true; try await Task.sleep(nanoseconds: 200_000_000) }
        lane.busy = true
        defer { lane.busy = false }
        if waited, !force, !sealFp.isEmpty, lane.done == sealFp { return }

        // What one part's fate says about the connection, for the next part and the next try.
        func timed(_ k: String, _ d: Data) async throws {
            let asked = Date()
            func took() -> Double { Date().timeIntervalSince(asked) * clockSpeed }
            do {
                try await rawPut(k, d)
                partSizes[dest, default: UploadParts()].landed(d.count, seconds: took())
            } catch {
                // A relay that turned it down says nothing about the way there.
                if !(error is RelayForbidden || error is UploadRefused || error is CancellationError || (error as? URLError)?.code == .cancelled) {
                    partSizes[dest, default: UploadParts()].failed(d.count, sent: UploadPulse.sent(k, of: d.count), seconds: took())
                }
                throw error
            }
        }
        // One dropped connection used to end the whole video and close the relay's address for a minute, which
        // failed everything queued behind it. Send that part again first.
        func again(_ error: Error, _ gaps: inout ArraySlice<UInt64>) async throws {
            guard UploadPatience.worthAnotherTry(error), let gap = gaps.popFirst() else { throw error }
            HavenLog.sync("backup ref=\(ref.prefix(12)): a part failed (\(error.localizedDescription)), sending it again")
            try? await Task.sleep(nanoseconds: gap * 1_000_000)
        }
        func small(_ k: String, _ d: Data) async throws {
            var gaps = UploadPatience.partRetryGapsMs[...]
            while true {
                do { return try await rawPut(k, d) } catch { try await again(error, &gaps) }
            }
        }

        if partSizes[dest, default: UploadParts()].asOne(size) {
            // Small (≤ one window): reading it whole is memory-safe.
            let whole = (try? Data(contentsOf: sealedURL)) ?? Data()
            var gaps = UploadPatience.partRetryGapsMs[...]
            while partSizes[dest, default: UploadParts()].asOne(size) {
                do { return try await timed(key(ref), whole) } catch { try await again(error, &gaps) }
            }
            HavenLog.sync("backup ref=\(ref.prefix(12)): too slow for \(size) bytes at once, going on in parts")
        }

        guard let fh = try? FileHandle(forReadingFrom: sealedURL) else { throw URLError(.cannotOpenFile) }
        defer { try? fh.close() }
        let fp = !sealFp.isEmpty ? sealFp
            : await Task.detached(priority: .utility) { MediaUploadPlan.sealFingerprint(fileURL: sealedURL) ?? "" }.value
        // How many leading parts may be skipped: capped by our own record for this destination under this exact
        // fingerprint, then confirmed by the probe (a relay may have swept the parts since). Both must agree; with no
        // record the probe is never consulted.
        let before = force || fp.isEmpty ? nil : MediaUploadResume.record(dest: dest, ref: ref)
        let known = before.flatMap { $0.fp == fp && $0.sizes.reduce(0, +) <= size ? $0 : nil }
        let skip = await MediaUploadPlan.resumeSkip(
            force: force, recorded: known.map { ($0.fp, $0.sizes.count) }, currentFp: fp, total: known?.sizes.count ?? 0,
            probe: { i in
                // Put there minutes ago: no need to ask for each of a hundred parts at every try.
                if let s = partsSeen["\(dest)|\(ref)|\(fp)"], i < s.count, Date().timeIntervalSince(s.at) < 600 { return true }
                return await exists(chunkKey(ref, i)) == true
            })
        var sizes = Array((known?.sizes ?? []).prefix(skip))
        var at = sizes.reduce(0, +)
        // Part `skip` as it was cut before, while it may be there: see `MediaUploadResume.Record`.
        var held = known.flatMap { skip < $0.sizes.count ? $0.sizes[skip] : $0.sending }
        let there = await exists(key(ref)) == true ? await read(key(ref)) : nil
        var layout = there.map(manifestSizes) ?? []
        if layout.reduce(0, +) != size { layout = [] }
        MediaUploadProgress.shared.begin(ref, bytes: size, done: at)
        while at < size {
            let k = chunkKey(ref, sizes.count)
            var gaps = UploadPatience.partRetryGapsMs[...]
            if held != nil, await exists(k) == false { held = nil }
            while true {
                let asThere = layout.count > sizes.count && layout.starts(with: sizes) ? layout[sizes.count] : nil
                let length = min(held ?? asThere ?? partSizes[dest, default: UploadParts()].size, size - at)
                try fh.seek(toOffset: UInt64(at))
                guard let slice = (try? fh.read(upToCount: length)) ?? nil, slice.count == length else {
                    throw URLError(.cannotOpenFile)
                }
                MediaUploadResume.record(dest: dest, ref: ref, fp: fp, sizes: sizes, sending: length)
                MediaUploadProgress.shared.sending(ref, part: length)
                do { try await timed(k, slice); sizes.append(length); break } catch {
                    try await again(error, &gaps)
                    held = await exists(k) == false ? nil : length
                    layout = []   // cut like that it may never get there
                }
            }
            held = nil
            at += sizes[sizes.count - 1]
            // Recorded AFTER the part is on the far side, never before: understating progress
            // costs a re-sent part, overstating it corrupts the blob.
            MediaUploadResume.record(dest: dest, ref: ref, fp: fp, sizes: sizes)
            partsSeen["\(dest)|\(ref)|\(fp)"] = (sizes.count, Date())
            MediaUploadProgress.shared.advance(ref, done: at)
        }
        if skip > 0 {
            HavenLog.sync("backup ref=\(ref.prefix(12)): resumed on \(dest.prefix(8)), \(skip)/\(sizes.count) parts already stored from these bytes")
        }
        try await small(key(ref), makeManifest(sizes: sizes))
        // The manifest is what makes the blob readable, so its write is the moment the upload is
        // done. Nothing left to resume.
        MediaUploadResume.clear(dest: dest, ref: ref)
        partsSeen["\(dest)|\(ref)|\(fp)"] = nil
        lane.done = fp
    }
    private final class UploadTurn { var busy = false, users = 0, done = "" }
    private static var uploadLanes: [String: UploadTurn] = [:]
    private static var partsSeen: [String: (count: Int, at: Date)] = [:]
    /// How large a part each destination takes in time, as the last ones went.
    private static var partSizes: [String: UploadParts] = [:]
    private(set) static var clockSpeed = 1.0
    #if DEBUG
    /// A test's hour is a minute.
    static func testParts(clockSpeed: Double = 1) { partSizes = [:]; partsSeen = [:]; Self.clockSpeed = clockSpeed }
    #endif

    /// A source that can serve the manifest+chunk keys for one media ref.
    private enum MediaSource {
        case ownRelay                              // our own hosted relay (local store)
        case relay(RelayClient, String)            // dialed relay client + node hex
        case s3(S3Client)                          // shared/owner bucket
        case http(String, String, String)          // relay plain-HTTP interface (base url, token, node hex)
    }
    /// Who to credit in `MediaBackupLedger` for a blob this source just served in full.
    private static func holder(_ src: MediaSource) -> MediaHolding.Source? {
        switch src {
        case .ownRelay: return RelayHost.shared.serving ? .relay(RelayHost.shared.nodeId) : nil
        case .relay(_, let node): return .relay(node)
        case .http(_, _, let node): return .relay(node)
        case .s3: return .s3
        }
    }
    /// Every source that could serve this circle's media keys, in the same priority order the
    /// manifest search uses. Built only when a chunk MISSES, so the happy path never pays for it.
    private static func mediaSources(circleIds: [String]) async -> [MediaSource] {
        var out: [MediaSource] = []
        if RelayHost.shared.serving,
           circleIds.contains(where: { relayNodes($0).contains(RelayHost.shared.nodeId) }) {
            out.append(.ownRelay)
        }
        let relays = mediaRelays(circleIds)
        for node in relays {
            if let http = RelayMailboxStore.shared.httpInterface(node),
               let base = http.urls.first(where: { !httpUrlBad($0) }) {
                out.append(.http(base, http.token, node))
            }
        }
        if let s3 = circleIds.compactMap({ mediaS3(for: $0) }).first { out.append(.s3(s3)) }
        for node in relays {
            if let c = await RelayClients.client(node) { out.append(.relay(c, node)) }
        }
        return out
    }

    /// Fetch one chunk, falling through EVERY reachable relay/bucket rather than only the source that
    /// happened to serve the manifest.
    ///
    /// `restore` used to pin the manifest's source and pull every window from it, so a source holding
    /// a manifest but not all of its chunks was a permanent dead end — even with a sibling relay in
    /// the same circle holding the complete blob, because it was never asked. That is the shape of the
    /// "my own video never loads on my Mac" report: the Mac's own hosted relay held the manifest and
    /// chunks 0–2 of 5, and being checked FIRST it won the source race on every single attempt.
    /// Reassemble one chunked blob from a SINGLE source, streaming each window to a persistent .part
    /// file (bounded RAM: one 8 MB window at a time). Returns that file, now the whole sealed blob (the
    /// caller drops it with `dropRestorePart` once opened), or nil if this source cannot complete it — in which case the partial is kept so a later attempt against the SAME
    /// seal resumes rather than restarting a multi-hundred-MB pull.
    ///
    /// Every window comes from `source`, and the partial is stamped with `head`'s fingerprint. Both
    /// halves of that matter: see the cross-seal note in `restore`.
    /// `servedTail` is set when THIS source served the final window in this call — with the manifest,
    /// the same "manifest + last window" completeness bar `holdsCompleteBlob` applies, so the caller
    /// may credit the source in the backup ledger.
    private static func reassemble(ref: String, head: Data, source: MediaSource, src: String,
                                   servedTail: inout Bool) async -> URL? {
        servedTail = false
        guard let chunkCount = parseManifest(head) else { return nil }
        sweepRestorePartsOnce()
        let fp = manifestFingerprint(head)
        let temp = restorePartURL(ref)
        var have = loadRestorePart(ref, chunks: chunkCount, fp: fp)
        // Windows go into the file as they arrive, so its end may be part of one that never finished.
        let sizes = VideoFront.sizes(manifest: head.dropFirst(manifestMagic.count))
        if let sizes { have = VideoFront.resume(sizes: sizes, whole: have, fileBytes: await fileBytes(temp)).windows }
        if have == 0 {
            // No partial, or one built from DIFFERENT bytes — start fresh either way.
            VideoStreams.shared.restarted(ref)
            try? FileManager.default.removeItem(at: temp)
            FileManager.default.createFile(atPath: temp.path, contents: nil)
        } else {
            HavenLog.relay("media restore \(ref.prefix(12)): resuming at chunk \(have)/\(chunkCount) via \(src)")
        }
        guard let handle = try? FileHandle(forWritingTo: temp) else {
            clearRestorePart(ref)
            HavenLog.relay("media restore \(ref.prefix(12)): temp-open FAIL"); return nil
        }
        var ok = true
        var at = (sizes ?? []).prefix(have).reduce(0, +)
        do { if sizes != nil { try handle.truncate(atOffset: UInt64(at)) }; try handle.seekToEnd() } catch { ok = false }
        // For whoever plays it meanwhile: the end holds the key. Without `Range` that takes the whole last window,
        // which is then kept for its turn.
        let last = LastWindow()
        let tail: @MainActor () async -> Data? = { await sealedTail(ref, source: source, chunks: chunkCount, keep: last) }
        func tell(_ bytes: Int) { VideoStreams.shared.arrived(ref, Int64(bytes), part: temp, seal: fp, tail: tail) }
        if have > 0, sizes != nil { tell(at) }
        if ok {
            for i in have..<chunkCount {
                if stopWanted.contains(ref) { ok = false; break }
                if let sizes, case .http(let base, let token, _) = source {
                    let from = at
                    guard await httpGetWindow(base, token, chunkKey(ref, i), bytes: sizes[i], into: handle, arrived: { n in
                        Task { @MainActor in tell(from + n) }
                    }) else {
                        // What came of this window is dropped; the whole ones before it are kept.
                        try? handle.truncate(atOffset: UInt64(from))
                        VideoStreams.shared.cut(ref, to: Int64(from))
                        ok = false; break
                    }
                    at += sizes[i]
                    tell(at)
                    await noteRestorePart(ref, chunks: chunkCount, got: i + 1, fp: fp)
                    have = i + 1
                    if have == chunkCount { servedTail = true }
                    FeedStore.shared.noteRestoreProgress(ref, done: have, total: chunkCount)
                    continue
                }
                let kept = i == chunkCount - 1 ? last.data : nil
                var next = kept
                if next == nil { next = await fetch(source, chunkKey(ref, i)) }
                guard let part = next, !part.isEmpty else { ok = false; break }
                // The 8 MB write + sidecar happen OFF the main actor (this enum is @MainActor).
                guard await appendRestoreChunk(handle, part, ref: ref, chunks: chunkCount, got: i + 1, fp: fp) else {
                    ok = false; break
                }
                have = i + 1
                at += part.count
                if sizes != nil { tell(at) }
                if have == chunkCount { servedTail = true }
                // Honest progress for the placeholder: i/n while a chunked blob reassembles.
                FeedStore.shared.noteRestoreProgress(ref, done: have, total: chunkCount)
            }
        }
        try? handle.close()
        guard ok else {
            // KEEP the partial + sidecar — a later attempt against this same seal resumes from `have`.
            // The i/n stays too: those chunks ARE held, and resetting it made a transfer that was
            // switching lanes look like it had started over. The caller's lanes (or the no-progress
            // watchdog) decide when the spinner comes down.
            HavenLog.relay("media restore \(ref.prefix(12)): reassemble STALLED at \(have)/\(chunkCount) via \(src) — partial kept for resume")
            return nil
        }
        FeedStore.shared.clearRestoreProgress(ref)
        return temp
    }

    private final class LastWindow { var data: Data? }
    /// The end of a chunked file, from the source its windows come from.
    private static func sealedTail(_ ref: String, source: MediaSource, chunks: Int, keep: LastWindow) async -> Data? {
        func end(_ i: Int) async -> Data? {
            guard case .http(let base, let token, _) = source else { return await fetch(source, chunkKey(ref, i)) }
            guard case .success(let got) = await httpGetTail(base, token, chunkKey(ref, i)) else { return nil }
            return got?.data
        }
        guard let last = await end(chunks - 1) else { return nil }
        if case .http = source {} else { keep.data = last }
        let before = last.count < HistoryHandoffWire.keyTailBytes && chunks > 1 ? await end(chunks - 2) : nil
        return Data(HistoryHandoffWire.joinTail(before: before, last: last).suffix(HistoryHandoffWire.keyTailBytes * 4))
    }
    nonisolated private static func fileBytes(_ url: URL) async -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }
    nonisolated private static func noteRestorePart(_ ref: String, chunks: Int, got: Int, fp: String) async {
        saveRestorePart(ref, chunks: chunks, got: got, fp: fp)
    }

    /// One reassembled window onto the .part file plus its resume sidecar — off the main actor
    /// (a `nonisolated async` function runs on the global executor).
    nonisolated private static func appendRestoreChunk(_ handle: FileHandle, _ part: Data, ref: String,
                                                       chunks: Int, got: Int, fp: String) async -> Bool {
        HavenPerf.shared.checkMediaStoreOffMain()
        do { try handle.write(contentsOf: part) } catch { return false }
        saveRestorePart(ref, chunks: chunks, got: got, fp: fp)
        return true
    }
    /// Room for the opened copy of a sealed file while both exist, with a little to spare.
    nonisolated private static func hasRoom(forOpening bytes: Int, beside file: URL) async -> Bool {
        let dir = file.deletingLastPathComponent()
        guard let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage else { return true }   // unknown: try
        return free > Int64(bytes) + 64 * 1_048_576
    }

    /// The sealed file has been opened (or can't be): delete it and its sidecar, off the main actor.
    nonisolated private static func dropRestorePart(_ ref: String) async { clearRestorePart(ref) }

    /// Identity of the exact sealed bytes a manifest describes.
    ///
    /// Two seals of the SAME media are not byte-identical (per-recipient key material plus a fresh
    /// nonce), and their chunk COUNT is usually identical — so the count cannot tell them apart, and
    /// a partial built from one must never be continued from the other. The manifest encodes the
    /// per-window sizes and the total, so hashing it distinguishes them. Mirror of
    /// `MediaUploadPlan.sealFingerprint` on the download side.
    private static func manifestFingerprint(_ head: Data) -> String {
        String(SHA256.hash(data: head).map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    /// Fetch one key's bytes from a source (nil = miss).
    private static func fetch(_ src: MediaSource, _ key: String) async -> Data? {
        switch src {
        case .ownRelay: return RelayHost.shared.localGet(key)
        case .relay(let c, _): return await c.get(key: key)
        case .s3(let s3): return try? await s3.getObject(key: key)
        case .http(let base, let token, _): return (try? await httpGet(base, token, key).get()) ?? nil
        }
    }

    // MARK: - Relay plain-HTTP media interface (client side)
    //
    // GET/PUT against a relay's HTTP interface (core httprelay.rs): `<base>/k/<key>`. This is the
    // DEFAULT cross-NAT media transport; a URL that doesn't answer is backed off for 2 minutes so a
    // dead LAN address doesn't cost a connect-timeout per chunk.
    //
    // AUTHORIZATION: each request is SIGNED by this device's transport key, not gated on a shared
    // bearer token. The relay verifies the signature to learn WHO is asking and then runs the same
    // circle-membership check the iroh path runs (core httprelay.rs). The token from the sealed
    // frame-19 announce is still required — but it is now mixed into the signed transcript instead
    // of being sent, so it never crosses the wire.
    //
    // The seed MUST be the same one `HavenNode.start` binds the transport to (DeviceKeyStore's
    // per-device seed), or the relay sees a node id that is in no roster and answers 403.

    private static var httpUrlBadUntil: [String: Date] = [:]
    static func httpUrlBad(_ base: String) -> Bool { (httpUrlBadUntil[base] ?? .distantPast) > Date() }
    /// Skip a base URL briefly after transport failure. Free trycloudflare DNS flaps hard on some
    /// networks (system NXDOMAIN while DoH works) — a 120s skip made the iPhone UI thrash
    /// unreachable→reachable every couple of minutes and blocked mailbox poll for linked devices.
    /// When a relay's address last answered anything, and whether the last failure there was a wait that ran out.
    private static var doorAnswered: [String: Date] = [:]
    private static var doorRanOut = Set<String>()
    private static func answered(_ base: String) { doorAnswered[base] = Date(); doorRanOut.remove(base) }
    /// Relays whose last failure was of a request sent before everyone got a clean slate.
    private static var doorStale = Set<String>()
    private static var slateCleared = Date.distantPast
    private static func failed(_ base: String, _ error: Error, asked: Date) {
        if asked < slateCleared { doorStale.insert(base) } else { doorStale.remove(base) }
        if (error as? URLError)?.code == .timedOut { doorRanOut.insert(base) } else { doorRanOut.remove(base) }
    }
    /// One file that never comes is not a relay that is away: while it hung, the same address handed out others. Skipping
    /// the relay for it stopped every other download for a minute, on exactly the slow connections where a wait runs out.
    private static func onlyOneFileHung(_ base: String) -> Bool {
        doorRanOut.contains(base) && Date().timeIntervalSince(doorAnswered[base] ?? .distantPast) < 15
    }
    private static func markHttpUrlBad(_ base: String) {
        guard !onlyOneFileHung(base) else { return }
        // Sent on the Wi-Fi we have left, or before the relay moved: it says nothing about now. It closed the address for a
        // minute right after the switch had opened it.
        guard doorStale.remove(base) == nil, !HavenNet.httpOffline else { return }
        let cool: TimeInterval = base.contains("trycloudflare.com") ? 25 : 60
        httpUrlBadUntil[base] = Date().addingTimeInterval(cool)
    }
    /// Clear a URL's skip so a recovered free tunnel is tried again immediately (e.g. after host reannounce).
    static func clearHttpUrlBad(_ base: String) { httpUrlBadUntil.removeValue(forKey: base) }
    static func clearAllHttpUrlBad() { httpUrlBadUntil.removeAll(); slateCleared = Date() }
    /// Ask this circle's relays again although they failed a moment ago: something just posted waits for them.
    static func forgetPauses(circleId: String) {
        for node in relayNodes(circleId) {
            for u in RelayMailboxStore.shared.httpInterface(node)?.urls ?? [] { clearHttpUrlBad(u) }
        }
    }

    /// Relays that have refused us since our roster last reached them. A refusal is not a dead
    /// endpoint — it means the relay has never been told this DEVICE id belongs to our account, so
    /// `blob_forbidden` denies us before it ever considers the key. Publishing the account-signed
    /// roster is precisely the remedy, so record the refusal and let `healForbiddenRelays` fix the
    /// cause rather than backing off from a relay that is working perfectly.
    private static var rosterNeeded: Set<String> = []
    private static var lastHeal = Date.distantPast

    /// Every refusal lands here — so a relay still PENDING ENROLLMENT (a friend-invite relay the
    /// inviter hasn't enrolled us on yet) is held for the flat retry gap whichever lane hit it
    /// (`RelayEnrollment.absorbRefusal`); `ref` also moves that media ref onto the short gap.
    /// Returns true for such an expected pending-enrollment refusal.
    @discardableResult
    static func noteRefused(_ node: String, _ what: String, ref: String? = nil) -> Bool {
        rosterNeeded.insert(node)
        HavenLog.relay("relay \(node.prefix(8)) REFUSED \(what) — not an outage; our device id isn't authorized there yet")
        return RelayEnrollment.absorbRefusal(node, ref: ref)
    }

    /// Re-publish our device roster to every relay that refused us, so the next attempt is allowed.
    /// Returns true if anything was published (i.e. a retry is worth making). Rate-limited: a relay
    /// that refuses us for some OTHER reason must not turn every media miss into a publish storm.
    /// (`gap` shorter for something just posted: its author is looking at it, and its lane waits between tries anyway.)
    @discardableResult
    static func healForbiddenRelays(engine: Engine, gap: TimeInterval = 30) async -> Bool {
        guard !rosterNeeded.isEmpty, Date().timeIntervalSince(lastHeal) > gap else { return false }
        let nodes = rosterNeeded.map { $0.prefix(8) }.joined(separator: ",")
        HavenLog.relay("re-publishing device roster after refusal from [\(nodes)]")
        lastHeal = Date()
        rosterNeeded.removeAll()
        // force: a refusal means the relay does NOT have a usable roster from us, so the
        // "already holds these bytes" skip must not suppress the very publish that fixes it.
        await publishDeviceRoster(engine: engine, force: true)
        return true
    }

    /// Connect-time rule for a relay reached by a DNS NAME. `URLSession` has no resolver hook, so the
    /// name is resolved here first and the request goes ahead only when EVERY answer is one a relay may
    /// use (`RelayAnnounceTrust.refusedAnswer`): a public-looking name cannot be pointed at loopback,
    /// the local network or a metadata address (the owner's own relays may use a private one). The
    /// session then resolves the name again itself, so a record that changes between the two lookups
    /// is not covered (core and desktop connect to exactly the addresses their own resolver returned).
    /// IP literals are not resolved and are judged by the URL rules.
    static func relayNameRefused(_ base: String) async -> Bool {
        guard let host = URL(string: base)?.host?.lowercased(), !RelayAnnounceTrust.isIpLiteral(host) else { return false }
        let trusted = await MainActor.run {
            RelayMailboxStore.shared.entries.values.contains { e in
                e.isOwnerAdded && ((e.httpUrls ?? []) + [e.derpUrl ?? ""]).contains { URL(string: $0)?.host?.lowercased() == host }
            }
        }
        let answers = RelayAnnounceTrust.systemResolve(host)
        let refused = RelayAnnounceTrust.refusedAnswer(host: host, ownerTrusted: trusted, resolve: { _ in answers }) != nil
        // A name refused only for a private answer is the one sign that a relay belongs on the owner's
        // network: remember it, so an entry an upgrade could not place can ask the owner once.
        if !trusted, RelayAnnounceTrust.refusedForPrivateAnswer(host: host, answers: answers) {
            await MainActor.run { RelayMailboxStore.shared.notePrivateRefusal(host) }
        }
        return refused
    }

    private static func httpKeyURL(_ base: String, _ key: String) -> URL? {
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        let enc = key.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? key
        return URL(string: "\(trimmed)/k/\(enc)")
    }

    /// LIST: `GET /l/<prefix>` — signed over the raw store prefix (not the `/l/` route).
    private static func httpListURL(_ base: String, _ prefix: String) -> URL? {
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        let enc = prefix.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? prefix
        return URL(string: "\(trimmed)/l/\(enc)")
    }

    /// LIST keys under a prefix via the relay's plain-HTTP interface. Three-way like `httpGet`.
    private static func httpList(_ base: String, _ token: String, _ prefix: String) async -> Result<[String], Error> {
        switch await httpListDelta(base, token, prefix, digest: nil) {
        case .success(let r): return .success(r.keys ?? [])
        case .failure(let e): return .failure(e)
        }
    }

    /// Delta-LIST (the radio saver): echo the last-seen `X-Haven-List-Digest` for this prefix and
    /// an UNCHANGED key set comes back as a bodiless 204 (`keys == nil`) instead of the same list
    /// again. A 200 carries the fresh keys plus the digest to echo next time. A relay that doesn't
    /// speak the header simply never answers 204 and never hands us a digest — today's behavior.
    private static func httpListDelta(_ base: String, _ token: String, _ prefix: String,
                                      digest: String?) async -> Result<(keys: [String]?, digest: String?), Error> {
        guard !HavenNet.httpOffline else { return .failure(URLError(.notConnectedToInternet)) }
        guard !(await relayNameRefused(base)) else { return .failure(URLError(.cannotFindHost)) }
        guard let url = httpListURL(base, prefix) else { return .failure(URLError(.badURL)) }
        guard let auth = httpAuth(token, "GET", prefix, Data()) else { return .failure(URLError(.userAuthenticationRequired)) }
        // Without an answer for this long it is away: the pass, and every pass after it, waits for this one.
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        if let digest, !digest.isEmpty { req.setValue(digest, forHTTPHeaderField: "X-Haven-List-Digest") }
        let asked = Date()
        do {
            let (data, resp) = try await sendSigned(req, base: base, token: token, key: prefix)
            answered(base)
            let http = resp as? HTTPURLResponse
            let respDigest = http?.value(forHTTPHeaderField: "X-Haven-List-Digest")
            if let n = http?.value(forHTTPHeaderField: "X-Haven-Requests").flatMap({ Int($0) }) {
                paces[token, default: RequestPace()].allows(n)
            }
            let code = http?.statusCode ?? 0
            qaCount(base, (200...299).contains(code) ? "listOk" : (code == 401 || code == 403) ? "listRefused" : "listFail")
            if code == 401 { noteUnverified(base) }
            switch code {
            case 204:
                return .success((keys: nil, digest: respDigest))   // nothing new — skip the GETs
            case 200...299:
                // Parse off-main: a big circle's LIST is tens of thousands of
                // newline-separated keys, and SharedStore is main-actor bound —
                // the stall detector caught this exact split blocking main 0.5s.
                let keys: [String] = await Task.detached(priority: .utility) {
                    let text = String(data: data, encoding: .utf8) ?? ""
                    return text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
                }.value
                return .success((keys: keys, digest: respDigest))
            case 401, 403: return .failure(RelayForbidden())
            default: return .failure(URLError(.badServerResponse))
            }
        } catch { failed(base, error, asked: asked); qaCount(base, "listFail"); return .failure(error) }
    }

    /// Last-seen LIST digest per (relay, circle prefix). Only committed once a listing's GET batch
    /// finished WITHOUT deferrals/failures — otherwise a 204 on the next poll would skip keys we
    /// listed but never fetched (the seen-set semantics stay exactly as they were).
    private static var mailboxListDigests: [String: String] = [:]

    /// Sign ONE request. Never cache the result: it carries a timestamp, a one-shot nonce and a
    /// digest of THIS body, so a reused header is a replay and the relay refuses it.
    /// `key` is the raw (un-percent-encoded) store key — the relay decodes the path before verifying.
    private static func httpAuth(_ token: String, _ method: String, _ key: String, _ body: Data) -> String? {
        try? httpAuthHeader(seed: DeviceKeyStore.deviceAccount().secretSeed(),
                            token: token, method: method, key: key, body: body)
    }

    /// GET one key. `.success(nil)` = relay reached but doesn't hold it (a real MISS — the iroh
    /// path serves the same store, so don't dial it for the same key); `.failure` = unreachable.
    /// The relay REFUSED us — it is reachable and healthy, we are simply not (yet) a member it
    /// recognises. Distinct from a transport failure because the remedies are opposite: a broken
    /// endpoint should be backed off, whereas a refusal should trigger a device-roster publish and a
    /// retry. Folding the two together is what made a permissions problem present as missing media:
    /// the 403 became `.failure` → `markHttpUrlBad` → the relay was skipped → "NOT FOUND on any
    /// relay/S3", for a blob sitting on that relay's disk the whole time.
    struct RelayForbidden: Error {
        /// 401: it could not verify the request. 403: it did, and does not know us.
        var status = 403
    }

    /// Addresses that turned down a request signed afresh too, and when: signing twice is no help there.
    private static var secondSignatureFailed: [String: Date] = [:]
    /// Send a signed request. Two answers are about the request and not about us, and are dealt with here:
    /// - 401 although the signature is good. It is good for one use, and URLSession asks a question (GET, HEAD) again BY
    ///   ITSELF, same signature and all, when its connection drops before the answer: Haven suspended for a moment, or
    ///   Wi-Fi gone. The relay has seen that signature. So: sign again, ask once more.
    /// - 503 or 429, busy: wait a moment, then ask again.
    /// `counted`: it was counted when its pass was planned (`RequestPace.take`).
    private static func sendSigned(_ req: URLRequest, base: String, token: String, key: String, counted: Bool = false,
                                   body: Data? = nil, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, URLResponse) {
        var req = req, resigned = false, busyGaps = UploadPatience.busyGapsMs[...]
        while true {
            if !counted { paces[token, default: RequestPace()].sent(at: Date()) }
            let got = body == nil ? try await HavenHTTP.session.data(for: req)
                : try await HavenHTTP.session.upload(for: req, from: body!, delegate: delegate)
            switch (got.1 as? HTTPURLResponse)?.statusCode ?? 0 {
            case 401 where !resigned && Date().timeIntervalSince(secondSignatureFailed[base] ?? .distantPast) > 30:
                resigned = true
            case 401:
                if resigned { secondSignatureFailed[base] = Date(); paces[token, default: RequestPace()].usedUp(at: Date()) }
                return got
            case 429, 503:
                guard let gap = busyGaps.popFirst() else { return got }
                paces[token, default: RequestPace()].usedUp(at: Date())
                try await Task.sleep(nanoseconds: gap * 1_000_000)
            default:
                if resigned { secondSignatureFailed[base] = nil }
                return got
            }
            guard let auth = httpAuth(token, req.httpMethod ?? "GET", key, body ?? Data()) else { return got }
            req.setValue(auth, forHTTPHeaderField: "Authorization")
        }
    }

    /// How fast this device may ask each relay, by the relay's token (one relay has several addresses).
    private static var paces: [String: RequestPace] = [:]
    /// Wait until this may be asked. What someone sends, and the lists that bring news, are few and never wait.
    private static func myTurn(_ token: String) async {
        while !Task.isCancelled, !paces[token, default: RequestPace()].mayLook(at: Date()) {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }
    /// Some relay has given all it may for now of a long absence.
    static var catchingUpPauses: Bool {
        let now = Date()
        return paces.keys.contains { paces[$0]?.spent(at: now) == true }
    }

    private static func httpGet(_ base: String, _ token: String, _ key: String, counted: Bool = false) async -> Result<Data?, Error> {
        guard !HavenNet.httpOffline else { return .failure(URLError(.notConnectedToInternet)) }
        guard !(await relayNameRefused(base)) else { return .failure(URLError(.cannotFindHost)) }
        guard let url = httpKeyURL(base, key) else { return .failure(URLError(.badURL)) }
        if !counted { await myTurn(token) }
        guard let auth = httpAuth(token, "GET", key, Data()) else { return .failure(URLError(.userAuthenticationRequired)) }
        // 20s not 60s: a dead NAS / expired trycloudflare was burning a full minute *before*
        // the live Mac Cloudflare front door was tried, so media looked permanently stuck.
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        let asked = Date()
        do {
            let (data, resp) = try await sendSigned(req, base: base, token: token, key: key, counted: counted)
            answered(base)
            switch (resp as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200...299: qaCount(base, "getOk"); return .success(data)
            case 404: qaCount(base, "getMiss"); return .success(nil)
            case 401, 403:
                qaCount(base, "getRefused")
                if (resp as? HTTPURLResponse)?.statusCode == 401 { noteUnverified(base) }
                return .failure(RelayForbidden())
            default: qaCount(base, "getFail"); return .failure(URLError(.badServerResponse))
            }
        } catch { failed(base, error, asked: asked); qaCount(base, "getFail"); return .failure(error) }
    }

    /// GET one window of a chunked file straight onto the end of `file`, telling `arrived` how much of it is there.
    /// On a slow link a window takes many seconds, and a video can play from its first second of bytes. False: it did not
    /// come whole, and some of it may be in the file.
    private static func httpGetWindow(_ base: String, _ token: String, _ key: String, bytes: Int, into file: FileHandle,
                                      arrived: @escaping @Sendable (Int) -> Void) async -> Bool {
        guard !HavenNet.httpOffline, !(await relayNameRefused(base)), let url = httpKeyURL(base, key),
              let auth = httpAuth(token, "GET", key, Data()) else { return false }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        let got = await WindowDownload(bytes: bytes, file: file, arrived: arrived).run(req)
        if got.status > 0 { answered(base) }
        switch got.status {
        case 200...299: qaCount(base, got.whole ? "getOk" : "getFail")
        case 404: qaCount(base, "getMiss")
        case 401, 403: qaCount(base, "getRefused"); if got.status == 401 { noteUnverified(base) }
        default: qaCount(base, "getFail")
        }
        return got.whole
    }

    /// One signed GET of a store key for callers outside this type (relay emoji packs). Nil on a
    /// miss, a refusal or any failure — the caller treats all three as "not available here".
    static func relayGet(base: String, token: String, key: String) async -> Data? {
        if case .success(let d) = await httpGet(base, token, key) { return d }
        return nil
    }

    /// GET the closing bytes of one key. A relay that honors `Range` sends those (`partial`); an
    /// older one sends the whole body.
    private static func httpGetTail(_ base: String, _ token: String, _ key: String) async
        -> Result<(data: Data, partial: Bool)?, Error> {
        guard !HavenNet.httpOffline else { return .failure(URLError(.notConnectedToInternet)) }
        guard !(await relayNameRefused(base)) else { return .failure(URLError(.cannotFindHost)) }
        guard let url = httpKeyURL(base, key) else { return .failure(URLError(.badURL)) }
        await myTurn(token)
        guard let auth = httpAuth(token, "GET", key, Data()) else { return .failure(URLError(.userAuthenticationRequired)) }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        req.setValue("bytes=-\(HistoryHandoffWire.keyTailBytes)", forHTTPHeaderField: "Range")
        let asked = Date()
        do {
            let (data, resp) = try await sendSigned(req, base: base, token: token, key: key)
            answered(base)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200...299: qaCount(base, "getOk"); return .success((data, code == 206))
            case 404: qaCount(base, "getMiss"); return .success(nil)
            case 401, 403:
                qaCount(base, "getRefused")
                if code == 401 { noteUnverified(base) }
                return .failure(RelayForbidden())
            default: qaCount(base, "getFail"); return .failure(URLError(.badServerResponse))
            }
        } catch { failed(base, error, asked: asked); qaCount(base, "getFail"); return .failure(error) }
    }

    // MARK: - Per-item media keys (DECISIONS D27)

    /// What looking for one blob's content key came to.
    enum ItemKeyLookup {
        case found(Data)
        /// Every destination answered and none gave a key for it.
        case missing
        /// Something did not answer: try again later rather than give the blob up.
        case unreachable
    }

    /// One blob's content key, from whichever destination holds the blob, reading as little of it
    /// as the destination allows. `unwrap` is the engine: the key `id ‖ key` from a blob's closing
    /// bytes (or all of it), nil when my entry is not within them.
    static func findItemKey(ref: String, circleId: String,
                            unwrap: @escaping (Data) async -> Data?) async -> ItemKeyLookup {
        let sources = await mediaSources(circleIds: [circleId])
        var unanswered = sources.isEmpty
        // Relays that said whether they hold it. Any other one (its address parked as failing, no
        // way to dial it, a read that failed) was not asked, which is not the same as not
        // holding the blob.
        var answered = Set<String>()
        if RelayHost.shared.serving { answered.insert(RelayHost.shared.nodeId) }
        for source in sources {
            if case .http(let base, let token, let node) = source {
                switch await itemKeyOverHttp(base, token, ref: ref, unwrap: unwrap) {
                case .success(let entry?): return .found(entry)
                case .success(nil): answered.insert(node); continue
                case .failure(let error):
                    if !(error is RelayForbidden) { markHttpUrlBad(base) }
                    unanswered = true
                }
            } else {
                guard let head = await fetch(source, key(ref)) else {
                    // A dialed relay's `get` folds a failure into "not held"; `has` surfaces it.
                    if case .relay(let client, let node) = source,
                       (try? await client.has(key: key(ref))) == false {
                        answered.insert(node)
                    }
                    continue
                }
                var sealed = head
                if let count = parseManifest(head) {
                    guard let last = await fetch(source, chunkKey(ref, count - 1)) else { continue }
                    let before = count > 1 ? await fetch(source, chunkKey(ref, count - 2)) : nil
                    sealed = HistoryHandoffWire.joinTail(before: before, last: last)
                }
                if let entry = await unwrap(sealed) { return .found(entry) }
                if case .relay(_, let node) = source { answered.insert(node) }
            }
        }
        if mediaDests(circleId).contains(where: { !answered.contains($0) }) { unanswered = true }
        return unanswered ? .unreachable : .missing
    }

    private static func itemKeyOverHttp(_ base: String, _ token: String, ref: String,
                                        unwrap: (Data) async -> Data?) async -> Result<Data?, Error> {
        do {
            guard let first = try await httpGetTail(base, token, key(ref)).get() else { return .success(nil) }
            var tail = first.data
            var partial = first.partial
            let chunks = parseManifest(first.data)
            if let count = chunks {
                guard let last = try await httpGetTail(base, token, chunkKey(ref, count - 1)).get() else { return .success(nil) }
                tail = last.data
                partial = last.partial
                if tail.count < HistoryHandoffWire.keyTailBytes, count > 1 {
                    // A short last chunk: the entries run back into the one before it.
                    guard let before = try await httpGetTail(base, token, chunkKey(ref, count - 2)).get() else { return .success(nil) }
                    partial = partial || before.partial
                    tail = HistoryHandoffWire.joinTail(before: before.data, last: tail)
                }
            }
            // A relay that ignores `Range` answers with the whole object, so even the "tail" is
            // measured before the engine is handed it.
            guard HistoryHandoffWire.fitsKeyRead(held: 0, next: tail.count) else { return .success(nil) }
            if let entry = await unwrap(tail) { return .success(entry) }
            guard partial else { return .success(nil) }
            // More recipients than the tail holds, or an old JSON envelope: read it whole.
            var whole = Data()
            if let count = chunks {
                if HistoryHandoffWire.tooManyChunksToReadWhole(count) { return .success(nil) }
                for i in 0..<count {
                    guard let c = try await httpGet(base, token, chunkKey(ref, i)).get(),
                          HistoryHandoffWire.fitsKeyRead(held: whole.count, next: c.count) else { return .success(nil) }
                    whole.append(c)
                }
            } else {
                guard let all = try await httpGet(base, token, key(ref)).get(),
                      HistoryHandoffWire.fitsKeyRead(held: 0, next: all.count) else { return .success(nil) }
                whole = all
            }
            return .success(await unwrap(whole))
        } catch {
            return .failure(error)
        }
    }

    /// HEAD one key: does the relay hold it, without the body. haven-relay serves `HEAD /k/<key>`
    /// (signed exactly like a GET, method "HEAD") since its HTTP interface shipped. 400/405/501 — an
    /// old relay or a proxy that won't pass HEAD — is `.unsupported`, and the caller falls back to GET.
    private static func httpHead(_ base: String, _ token: String, _ key: String) async -> MediaHolding.Head {
        guard !HavenNet.httpOffline else { return .unreachable }
        guard !(await relayNameRefused(base)) else { return .unreachable }
        guard let url = httpKeyURL(base, key) else { return .unreachable }
        await myTurn(token)
        guard let auth = httpAuth(token, "HEAD", key, Data()) else { return .unreachable }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "HEAD"
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        let asked = Date()
        do {
            let (_, resp) = try await sendSigned(req, base: base, token: token, key: key)
            answered(base)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200...299: qaCount(base, "headOk"); return .present
            case 404: qaCount(base, "headMiss"); return .absent
            case 401, 403:
                qaCount(base, "headRefused")
                if code == 401 { noteUnverified(base) }
                return .refused
            case 400, 405, 501: qaCount(base, "headUnsupported"); return .unsupported
            default: qaCount(base, "headFail"); return .unreachable
            }
        } catch { failed(base, error, asked: asked); qaCount(base, "headFail"); return .unreachable }
    }

    /// Plain existence of one key (a chunk window), HEAD-first; GET only where HEAD is unsupported.
    /// nil: no answer to that.
    private static func httpExists(_ base: String, _ token: String, _ key: String) async -> Bool? {
        switch await httpHead(base, token, key) {
        case .present: return true
        case .unsupported:
            qaCount(base, "probeGet")
            guard case .success(let d) = await httpGet(base, token, key) else { return nil }
            return d?.isEmpty == false
        case .absent: return false
        case .refused, .unreachable: return nil
        }
    }

    /// Does the relay behind `base` hold a COMPLETE copy of `ref`? HEAD-first (`MediaHolding.probe`);
    /// full GETs only against a relay that won't answer HEAD. Each such GET is counted as `probeGet`
    /// in the QA dump — the e2e `relayhistory` step asserts recovered media is never re-downloaded.
    private static func probeHttpHold(_ ref: String, base: String, token: String) async -> MediaHolding.Verdict {
        let r = await MediaHolding.probe(
            manifestKey: key(ref), chunkKey: { chunkKey(ref, $0) },
            head: { await httpHead(base, token, $0) },
            get: { k in
                switch await httpGet(base, token, k) {
                case .success(let d?): return .data(d)
                case .success(nil): return .miss
                case .failure(is RelayForbidden): return .refused
                case .failure: return .unreachable
                }
            },
            chunkCount: { parseManifest($0) },
            expectChunked: ownCopyIsChunked(ref))
        for _ in 0..<r.fullGets { qaCount(base, "probeGet") }
        return r.verdict
    }

    // MARK: - Audit of stored media

    private static let auditedKey = "haven.media.audited.v1"
    private static var auditing = false

    /// My own chunked media that a relay is recorded as holding: is it still whole there? A record
    /// of an upload was never looked at again, so a window lost afterwards stayed lost: every
    /// reader got "not found" for it, and this device believed it was stored. A few per pass; one
    /// found whole is not looked at again for a week.
    ///
    /// Only a PARTIAL copy is repaired. An item gone altogether is left alone: a relay whose owner
    /// limits its storage removes old media, and sending it back would undo that. `mine` must be
    /// media I posted: mine is the copy that says who may open it.
    static func auditStoredMedia(mine: [(ref: String, circleId: String)], engine: Engine) async {
        guard !auditing, !ThermalPolicy.suspendHeavyIO else { return }
        auditing = true
        defer { auditing = false }
        var audited = (UserDefaults.standard.dictionary(forKey: auditedKey) as? [String: NSNumber]) ?? [:]
        let hosted = RelayHost.shared.serving ? RelayHost.shared.nodeId : ""
        var candidates: [((dest: String, ref: String, circle: String), UInt64?)] = []
        var seen = Set<String>()
        for item in mine where ownCopyIsChunked(item.ref) {
            for node in mediaDests(item.circleId) where node != hosted && MediaBackupLedger.has(node, item.ref) {
                let k = "\(node)|\(item.ref)"
                guard seen.insert(k).inserted else { continue }
                candidates.append(((node, item.ref, item.circleId), audited[k]?.uint64Value))
            }
        }
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var changed = false
        for c in MediaHolding.pickForAudit(candidates, now: now, cap: MediaHolding.auditPerPass) {
            guard let http = RelayMailboxStore.shared.httpInterface(c.dest),
                  let base = http.urls.first(where: { !httpUrlBad($0) }) else { continue }
            switch await probeHttpHold(c.ref, base: base, token: http.token) {
            case .complete, .absent:
                audited["\(c.dest)|\(c.ref)"] = NSNumber(value: now)
                changed = true
            case .incomplete:
                HavenLog.sync("media audit: relay \(c.dest.prefix(8)) holds only part of \(c.ref.prefix(12)) — sending it again")
                // With no record of windows already sent, every one goes up again from one copy
                // (windows of two seals would join into something nobody can open), manifest last.
                // Not stamped: once re-sent it is checked again.
                MediaBackupLedger.forget(c.ref, on: c.dest)
                MediaUploadResume.clear(dest: c.dest, ref: c.ref)
                MediaBackupQueue.shared.enqueue(c.ref, circleId: c.circle, engine: engine, mine: true)
            case .refused, .unreachable:
                continue
            }
        }
        if changed { UserDefaults.standard.set(audited, forKey: auditedKey) }
    }

    /// PUT one key. `.success` = stored; `.failure(RelayForbidden)` = the relay is up and would take
    /// this write the moment it knows our device; any other `.failure` = unreachable. The same
    /// three-way split `httpGet` needs, for the mirror-image reason: a device that has never been
    /// authorized cannot upload at all, and a 403 read as an outage backs off the very relay the write
    /// needs — so the blob never lands, and the damage surfaces much later as a fetch that genuinely
    /// 404s. A real absence, manufactured by a permissions problem.
    private static func httpPut(_ base: String, _ token: String, _ key: String, _ body: Data) async -> Result<Void, Error> {
        // HAVEN_NO_NET backstop. `httpInterface` already refuses, so no live caller reaches here —
        // but these four primitives are the only place the app's own bytes hit the relay wire, and
        // a future route built from a base URL and token some other way must not slip past.
        guard !HavenNet.httpOffline else { return .failure(URLError(.notConnectedToInternet)) }
        guard !(await relayNameRefused(base)) else { return .failure(URLError(.cannotFindHost)) }
        guard let url = httpKeyURL(base, key) else { return .failure(URLError(.badURL)) }
        // Digest over the EXACT bytes that go on the wire — `upload(for:from:)` sends `body` verbatim.
        guard let auth = httpAuth(token, "PUT", key, body) else { return .failure(URLError(.userAuthenticationRequired)) }
        var req = URLRequest(url: url, timeoutInterval: UploadPatience.seconds(bytes: body.count))
        req.httpMethod = "PUT"
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let asked = Date()
        do {
            // Large ones say how far they are.
            let (_, resp) = try await sendSigned(req, base: base, token: token, key: key, body: body,
                                                 delegate: body.count > 262_144 ? UploadPulse(key: key) : nil)
            answered(base)
            switch (resp as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200...299: qaCount(base, "putOk"); return .success(())
            case 401, 403:
                qaCount(base, "putRefused")
                if (resp as? HTTPURLResponse)?.statusCode == 401 { noteUnverified(base) }
                return .failure(RelayForbidden(status: (resp as? HTTPURLResponse)?.statusCode ?? 403))
            case let code:
                qaCount(base, "putFail")
                if let t = UploadTrouble.answer(status: code) { return .failure(UploadRefused(trouble: t)) }
                return .failure(URLError(.badServerResponse))
            }
        } catch { failed(base, error, asked: asked); qaCount(base, "putFail"); return .failure(error) }
    }

    /// A photo, or a part of something larger. One that says nothing for longer than it should take goes once more over a
    /// new connection, and the first answer counts: on a connection that had died unnoticed it sat out 45 seconds and more.
    private static func putPart(_ base: String, _ token: String, _ key: String, _ body: Data, rate: Double?) async throws {
        guard let second = QuickSend.secondTryMs(bytes: body.count, rate: rate) else { return try await httpPut(base, token, key, body).get() }
        var failed = false
        let got = await QuickSend.race([
            { let r = await httpPut(base, token, key, body); failed = true; return r },
            {
                // The first one failed, it didn't hang: what to do about that is `putMediaFile`'s to say.
                guard !failed else { return .failure(CancellationError()) }
                HavenHTTP.renew()
                return await httpPut(base, token, key, body)
            },
        ], gapMs: second, capMs: 300_000) { $0.values.contains { if case .success = $0 { true } else { false } } }
        for case .success in got.values { return }
        try (got[0] ?? got[1] ?? .failure(URLError(.timedOut))).get()
    }

    /// The relay could not VERIFY our request (401) — as opposed to verifying it and refusing us as a
    /// non-member (403). The usual cause is a token we no longer share: the operator rotated the
    /// relay's `http_token` (or reinstalled it), our signatures fold in the old one, and every
    /// request is unverifiable. A roster re-publish (the 403 remedy) cannot fix that, and nothing
    /// else ever re-learned the token — the mailbox LIST path returns on a refusal before its iroh
    /// fallback, and the interface self-heal only fired for URLs marked BAD, which a 401 never marks.
    /// So the relay stayed refused forever (e2e `multirelay`, token rotation). Ask the relay for its
    /// self-published interface over iroh — which is not token-gated — and adopt the new token.
    /// `refreshRelayInterfaceIfNeeded` rate-limits to one fetch per relay per 5 minutes.
    private static func noteUnverified(_ base: String) {
        guard let node = RelayMailboxStore.shared.entries.values
            .first(where: { ($0.httpUrls ?? []).contains(base) })?.hex else { return }
        FeedStore.shared.refreshRelayInterfaceIfNeeded(node, force: true)
    }

    // MARK: - QA (DEBUG): per-relay HTTP outcomes + a signed probe (e2e step `multirelay`)

    /// Count one HTTP outcome against the base URL it went to. The dump folds these into
    /// `relay_stats` per relay (a relay's counters = the sum over its announced URLs), which is how
    /// the multi-relay e2e tells "A's writes landed on A's relay" from "they all went to one" — and
    /// how it measures a retry storm against a relay that is down. No-op in release.
    private static func qaCount(_ base: String, _ what: String) {
        #if DEBUG
        qaHttpCounts[base, default: [:]][what, default: 0] += 1
        #endif
    }

    #if DEBUG
    private static var qaHttpCounts: [String: [String: Int]] = [:]
    static let qaHttpCountKeys = ["putOk", "putRefused", "putFail", "getOk", "getMiss", "getRefused",
                                  "getFail", "listOk", "listRefused", "listFail",
                                  "headOk", "headMiss", "headRefused", "headUnsupported", "headFail",
                                  "probeGet"]

    /// The dump's `relay_stats`: one row per relay this device knows, with its announced URLs, a
    /// fingerprint of its token (never the token), health/backoff, the circles it serves HERE, and
    /// the HTTP outcome counters summed over its URLs. Field names are a contract (docs/QA.md).
    static func qaRelayStats() -> [[String: Any]] {
        let store = RelayMailboxStore.shared
        let circleIds = FeedStore.shared.circles.map(\.id)
        return store.allEntries().map { e in
            let urls = e.httpUrls ?? []
            var row: [String: Any] = [
                "relay": e.hex,
                "name": e.name,
                "active": e.active,
                "urls": urls,
                "urlsBad": urls.filter { httpUrlBad($0) },
                "tokenFp": qaTokenFingerprint(e.httpToken ?? ""),
                "addedAtMs": e.addedAtMs ?? 0,
                "isDefault": store.defaultNodeHex == e.hex,
                "circles": circleIds.filter { store.relays(forCircle: $0).contains(e.hex) },
            ]
            for (k, v) in RelayHealth.shared.qaRow(e.hex) { row[k] = v }
            if RelayEnrollment.pendingRelays().contains(e.hex.lowercased()) { row["reason"] = "pendingEnrollment" }
            for k in qaHttpCountKeys {
                row[k] = urls.reduce(0) { $0 + (qaHttpCounts[$1]?[k] ?? 0) }
            }
            return row
        }
    }

    /// First 12 hex of SHA-256(token) — enough for the harness (which knows every relay's token) to
    /// check attribution, never enough to use.
    static func qaTokenFingerprint(_ token: String) -> String {
        guard !token.isEmpty else { return "" }
        return String(SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12))
    }

    /// QA: one request against a relay's HTTP interface, SIGNED AS THIS DEVICE exactly like every
    /// real request (`httpAuth`). The multi-relay e2e uses it to prove the relay's authorization —
    /// "may this device write into another account's self-sync lane?" — with the product's own
    /// signer rather than a harness re-implementation. Returns {status, url} per URL tried.
    static func qaProbe(node: String, method: String, key: String, body: Data) async -> [String: Any] {
        guard let http = RelayMailboxStore.shared.httpInterface(node) else {
            return ["relay": node, "method": method, "key": key, "status": -1, "error": "no http interface"]
        }
        var last: [String: Any] = ["relay": node, "method": method, "key": key, "status": -1]
        for base in http.urls {
            let isList = method == "LIST"
            let wireMethod = isList ? "GET" : method
            guard let url = isList ? httpListURL(base, key) : httpKeyURL(base, key),
                  let auth = httpAuth(http.token, wireMethod, key, body) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = wireMethod
            req.setValue(auth, forHTTPHeaderField: "Authorization")
            if wireMethod == "PUT" { req.httpBody = body }
            do {
                let (_, resp) = try await HavenHTTP.session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                last = ["relay": node, "method": method, "key": key, "status": code, "url": base]
                return last
            } catch {
                last = ["relay": node, "method": method, "key": key, "status": -1, "url": base,
                        "error": error.localizedDescription]
            }
        }
        return last
    }
    #endif

    // MARK: - Self-sync slot transport (the relay-HTTP rung of SelfSyncCoordinator's ladder)
    //
    // Self-sync used to be iroh-only, which made it a dead lane for exactly the relays that carry
    // everything else (in-app stub / free-CF / cold DERP: HTTP answers while the dial can't) — the
    // "linked devices each receive different things" complaint. These wrappers give the coordinator
    // the same own-relay → signed-HTTP → iroh ladder as uploadEvent, without leaking base URLs or
    // tokens out of this file. Keys are the canonical `haven/self/…` slots; the relay serves them
    // to the account's own fleet only (owner-or-roster-device gate, core blobstore).

    /// Outcome of one self-sync HTTP fetch. `hit`/`miss` both mean the relay was REACHED — it
    /// serves the same store as its iroh path, so the caller must NOT redial for the same key.
    enum RelayHttpFetch { case hit(Data); case miss; case unavailable }

    /// LIST a self-sync prefix over a relay's HTTP interface. nil = no usable interface or every
    /// URL failed/refused → the caller falls through to iroh. A refusal is roster lag, not an
    /// outage: note it so `healForbiddenRelays` republishes the devroster that authorizes us.
    static func selfSyncHttpList(_ node: String, prefix: String) async -> [String]? {
        guard let http = RelayMailboxStore.shared.httpInterface(node) else { return nil }
        for base in http.urls where !httpUrlBad(base) {
            switch await httpList(base, http.token, prefix) {
            case .success(let keys):
                RelayHealth.shared.recordSuccess(node)
                RelayMailboxStore.shared.markSeen(node)
                return keys
            case .failure(is RelayForbidden):
                noteRefused(node, "selfsync list")
                RelayHealth.shared.recordSuccess(node)   // reachable enough to refuse
                return nil
            case .failure:
                markHttpUrlBad(base)
            }
        }
        return nil
    }

    /// GET one self-sync slot over a relay's HTTP interface (three-way, see `RelayHttpFetch`).
    static func selfSyncHttpGet(_ node: String, key: String) async -> RelayHttpFetch {
        guard let http = RelayMailboxStore.shared.httpInterface(node) else { return .unavailable }
        for base in http.urls where !httpUrlBad(base) {
            switch await httpGet(base, http.token, key) {
            case .success(let data):
                RelayHealth.shared.recordSuccess(node)
                RelayMailboxStore.shared.markSeen(node)
                if let data, !data.isEmpty { return .hit(data) }
                return .miss
            case .failure(is RelayForbidden):
                noteRefused(node, "selfsync get")
                RelayHealth.shared.recordSuccess(node)
                return .unavailable
            case .failure:
                markHttpUrlBad(base)
            }
        }
        return .unavailable
    }

    /// PUT one self-sync slot over a relay's HTTP interface. false = didn't land here (no
    /// interface, unreachable, or refused pending roster) → the caller may still try iroh.
    static func selfSyncHttpPut(_ node: String, key: String, data: Data) async -> Bool {
        guard let http = RelayMailboxStore.shared.httpInterface(node) else { return false }
        for base in http.urls where !httpUrlBad(base) {
            switch await httpPut(base, http.token, key, data) {
            case .success:
                RelayHealth.shared.recordSuccess(node)
                RelayMailboxStore.shared.markSeen(node)
                return true
            case .failure(is RelayForbidden):
                noteRefused(node, "selfsync put")
                RelayHealth.shared.recordSuccess(node)
                return false
            case .failure(is UploadRefused): break   // it answered: no room is not an outage
            case .failure:
                markHttpUrlBad(base)
            }
        }
        return false
    }

    /// Fetch a media blob from the circle's mailbox and open it for whichever circle it belongs to.
    /// If the mailbox holds a chunked manifest (large media), reassemble the sealed bytes by streaming
    /// each 8 MB chunk to a temp file on disk — the full sealed blob is NEVER held in RAM during transfer.
    ///
    /// SINGLE-FLIGHT per ref: a caller that finds a restore of the same ref already running gets
    /// THAT run's result instead of starting a second one. Up to four lanes ask for the same small
    /// companion the moment a post lands (the fresh lane, the thumb sweep, `requestMedia` on view,
    /// the relay-history resync); running them concurrently bought nothing and raced on the one
    /// per-ref resume `.part` — one run's fresh start truncated the file the other was appending to,
    /// the reassembled blob failed to open, and the ref was blacklisted for the session (desktop
    /// 85dd646b is the same race on its raw-blob file).
    ///
    /// The blob is STORED (verified against its content address) before this returns, inside the one
    /// run, so callers that share a run don't each hash and write the file again. Returns its size, or
    /// nil when it is not on this device now. Large media never passes through `Data`: its pieces
    /// collect in a file, and the core opens that file into another.
    static func restore(ref: String, circleIds: [String], engine: Engine) async -> Int? {
        await restoreFlights.run(ref) {
            guard let opened = await restoreOnce(ref: ref, circleIds: circleIds, engine: engine) else { return nil }
            let bytes: Int
            let stored: Bool
            switch opened {
            case .bytes(let data):
                bytes = data.count
                stored = await MediaStore.shared.storeAsync(ref, data)
            case .file(let url):
                bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                stored = await MediaStore.shared.adoptAsync(ref, from: url)
            }
            guard stored else {
                // It opened but is not what the ref names (or could not be written). Asking the same
                // relay again gives the same bytes: leave its copy alone until the next launch.
                FeedStore.shared.noteUnopenableMedia(ref)
                return nil
            }
            return bytes
        }
    }
    private static let restoreFlights = SingleFlight<Int?>()

    /// A media blob opened from a relay: small ones in memory, large ones as a temp file.
    private enum OpenedMedia { case bytes(Data), file(URL) }
    /// A complete sealed blob: whole when it came as one piece, a file when it came in several.
    private enum SealedMedia { case bytes(Data), file(URL) }

    // Why the last restore of a ref missed: a relay that could not be REACHED is not a relay that said "not
    // here" (see `NoRelayMediaPolicy.unreachableRetryDelayMs`).
    private static let restoreOutcomeLock = NSLock()
    private static var restoreUnreachable = Set<String>()
    private static var restoreRealMiss = Set<String>()
    private static func noteRestore(_ ref: String, unreachable: Bool) {
        restoreOutcomeLock.lock(); defer { restoreOutcomeLock.unlock() }
        if unreachable { restoreUnreachable.insert(ref) } else { restoreRealMiss.insert(ref) }
    }
    private static func resetRestoreOutcome(_ ref: String) {
        restoreOutcomeLock.lock(); defer { restoreOutcomeLock.unlock() }
        restoreUnreachable.remove(ref); restoreRealMiss.remove(ref)
    }
    /// True once, when the last restore of `ref` met unreachable relays and none answered a real miss.
    static func takeRestoreOnlyUnreachable(_ ref: String) -> Bool {
        restoreOutcomeLock.lock(); defer { restoreOutcomeLock.unlock() }
        let only = restoreUnreachable.contains(ref) && !restoreRealMiss.contains(ref)
        restoreUnreachable.remove(ref); restoreRealMiss.remove(ref)
        return only
    }

    /// Large downloads to end at their next piece: nothing shows the file any more. What has arrived is kept.
    private static var stopWanted = Set<String>()
    private static var stopped = Set<String>()
    static func stopRestore(_ ref: String) { stopWanted.insert(ref) }
    /// True once, when the last restore of `ref` ended because it was stopped.
    static func takeStoppedRestore(_ ref: String) -> Bool { stopped.remove(ref) != nil }

    private static func restoreOnce(ref: String, circleIds: [String], engine: Engine) async -> OpenedMedia? {
        resetRestoreOutcome(ref)
        stopWanted.remove(ref); stopped.remove(ref)
        var chosen: MediaSource?
        var head: Data?
        var src = "none"
        // We fetch the manifest key "haven/media/<ref>" first; whichever source serves it also serves
        // the chunks. Source order: (1) our OWN hosted relay's local store (instant, no dial),
        // (2) each relay's plain-HTTP interface — the DEFAULT cross-NAT media transport,
        // (3) the S3 bucket (only present when the user configured one — rare),
        // (4) dialed iroh relays — the opportunistic fast-path (the blob ALPN stalls ~30s and dies
        // when the dial must cross a NAT over pure relay, so it's tried LAST, not first).
        if RelayHost.shared.serving,
           circleIds.contains(where: { relayNodes($0).contains(RelayHost.shared.nodeId) }),
           let s = RelayMediaBody.usable(RelayHost.shared.localGet(key(ref))) {
            head = s; chosen = .ownRelay; src = "own:\(RelayHost.shared.nodeId.prefix(8))"
        }
        // Relays whose HTTP interface answered 404: the iroh path serves the same store — skip dialing.
        var httpMissed = Set<String>()
        if head == nil {
            httpOuter: for node in mediaRelays(circleIds) {
                guard let http = RelayMailboxStore.shared.httpInterface(node) else { continue }
                var anyBase = false
                var nodeFailedAll = true
                for base in http.urls where !httpUrlBad(base) {
                    anyBase = true
                    switch await httpGet(base, http.token, key(ref)) {
                    case .success(let s):
                        nodeFailedAll = false
                        // Reachable over HTTP = proof-of-life (green in Storage).
                        RelayHealth.shared.recordSuccess(node)
                        // A 200 with an EMPTY body counts as a miss (RelayMediaBody), never as
                        // a stored copy that "failed to open" and gets blacklisted.
                        if let s = RelayMediaBody.usable(s) {
                            RelayMailboxStore.shared.markSeen(node)
                            head = s; chosen = .http(base, http.token, node); src = "http:\(node.prefix(8))"
                            break httpOuter
                        }
                        httpMissed.insert(node)   // reachable, doesn't hold it
                        noteRestore(ref, unreachable: false)
                    case .failure(is RelayForbidden):
                        nodeFailedAll = false
                        // NOT a miss: never add to `httpMissed`, or the iroh fallback below is
                        // skipped too and a refusal is laundered into "nobody has it".
                        noteRefused(node, "media fetch \(ref.prefix(10))")
                        continue
                    case .failure:
                        if onlyOneFileHung(base) { nodeFailedAll = false }   // nor is it a mark against the relay
                        markHttpUrlBad(base)
                        noteRestore(ref, unreachable: true)
                        continue
                    }
                    break   // reached the relay (miss) → don't try its other URLs
                }
                // Dead front door (stale trycloudflare / offline NAS): backoff so we stop
                // burning 60s timeouts before the live Mac tunnel on every restore.
                if anyBase && nodeFailedAll {
                    RelayHealth.shared.recordFailure(node)
                }
                // Every front door of this relay is parked from an earlier failure: not looked at, not a miss.
                if !anyBase && !http.urls.isEmpty { noteRestore(ref, unreachable: true) }
            }
        }
        if head == nil, let s3 = circleIds.compactMap({ mediaS3(for: $0) }).first {
            if let s = RelayMediaBody.usable(try? await s3.getObject(key: key(ref))) { head = s; chosen = .s3(s3); src = "s3" }
        }
        if head == nil {
            // Our own hosted relay was already consulted above; it is not among these.
            outer: for node in mediaRelays(circleIds) {
                if httpMissed.contains(node) { continue }   // same store already said MISS over HTTP
                guard let c = await RelayClients.client(node) else { noteRestore(ref, unreachable: true); continue }
                let raw = await c.get(key: key(ref))
                if raw == nil { noteRestore(ref, unreachable: true) } else if RelayMediaBody.usable(raw) == nil { noteRestore(ref, unreachable: false) }
                if let s = RelayMediaBody.usable(raw) { RelayHealth.shared.recordSuccess(node); RelayMailboxStore.shared.markSeen(node); head = s; chosen = .relay(c, node); src = "dial:\(node.prefix(8))"; break outer }
            }
        }
        guard let head, let source = chosen else {
            // Say which it was. "NOT FOUND" for what was actually a refusal is what made a
            // membership problem look like data loss for days — the blob was on the relay the
            // whole time, and the device simply wasn't allowed to ask for it.
            if rosterNeeded.isEmpty {
                // How many sources were actually ASKED: our own relay, each circle's media relays, S3.
                // A fetch that asked none proved nothing — it must not claim "the relays answered and
                // none holds it" (`NoRelayMediaPolicy`).
                let ownAsked = RelayHost.shared.serving && circleIds.contains(where: { relayNodes($0).contains(RelayHost.shared.nodeId) })
                let relaysAsked = (ownAsked ? 1 : 0) + circleIds.reduce(0) { $0 + mediaDests($1).count } + (circleIds.contains(where: { mediaS3(for: $0) != nil }) ? 1 : 0)
                HavenLog.relay("media restore \(ref.prefix(12)): NOT FOUND on any relay/S3" + (NoRelayMediaPolicy.relaysAnsweredEmpty(relaysAsked: relaysAsked) ? "" : " (no relay known for this circle — none asked)"))
                // Honest placeholder state: the relays answered and none holds it — we are now
                // waiting on the SENDER to put it (back) up, which is a different thing from
                // "downloading" or "gone forever". With NO relay asked there is nothing to wait on the
                // sender for: say "Finding a relay…" instead.
                if NoRelayMediaPolicy.relaysAnsweredEmpty(relaysAsked: relaysAsked) {
                    FeedStore.shared.noteMediaMissingOnRelays(ref)
                } else {
                    FeedStore.shared.noteMediaFindingRelay(ref)
                }
                // A full miss is ALSO the signature of a relay whose HTTP front door we can't use
                // (rotated tunnel / never learned): the blob may sit on a relay we only failed to
                // ASK properly. Try to fetch each dest relay's self-published interface over iroh —
                // if one lands, the retry path finds the blob and the URL gets re-announced.
                for node in mediaRelays(circleIds) { FeedStore.shared.refreshRelayInterfaceIfNeeded(node) }
            } else {
                HavenLog.relay("media restore \(ref.prefix(12)): REFUSED by \(rosterNeeded.count) relay(s) — not missing; re-publishing our roster so the retry is allowed")
            }
            return nil
        }

        // Reassemble the SEALED bytes. If `head` is a manifest, stream each chunk to a PERSISTENT
        // .part file on disk (bounded RAM: one 8 MB chunk at a time); otherwise `head` IS the
        // sealed blob (legacy/small). RESUMABLE: chunks append in order and the sidecar records how
        // many landed, so a retry after a mid-download failure fetches only the missing chunks
        // (mirror of the frame-33 peer resume) instead of restarting a multi-hundred-MB pull.
        var sealed: SealedMedia?
        // The source that served the COMPLETE sealed blob — credited in the backup ledger once it opens.
        var servedBy: MediaSource?
        if parseManifest(head) != nil {
            // EVERY WINDOW FROM ONE SOURCE'S SEAL — never a mix.
            //
            // Sealing is not byte-stable: the envelope carries per-recipient key material and a fresh
            // nonce, so two relays that each hold a complete copy of this ref generally hold DIFFERENT
            // bytes under the same content-addressed key. Splicing windows across them yields a blob
            // that reassembles to a plausible length and decrypts to nothing — the exact trap
            // `MediaUploadPlan` guards on the upload side. (Observed here: windows 0–2 from one seal
            // plus 3–4 from another produced 40,352,062 bytes against a manifest declaring
            // 40,342,326, and "found … but OPEN FAILED for all 10 circles".)
            //
            // So the fallback is per SOURCE, not per window: if the source that served the manifest
            // cannot finish, start over against another source's OWN manifest. The partial is keyed to
            // the manifest's fingerprint (see `RestorePartMeta.fp`), so switching sources discards a
            // partial built from different bytes instead of silently continuing it — which is what the
            // old chunk-count-only check allowed, since two seals of one file usually have the SAME
            // chunk count.
            var attempts: [(source: MediaSource, head: Data, label: String)] = [(source, head, src)]
            var altsLoaded = false
            var i = 0
            while i < attempts.count {
                let attempt = attempts[i]; i += 1
                var tail = false
                if let file = await reassemble(ref: ref, head: attempt.head, source: attempt.source,
                                               src: attempt.label, servedTail: &tail) {
                    sealed = .file(file)
                    servedBy = tail ? attempt.source : nil
                    break
                }
                if stopWanted.remove(ref) != nil {
                    HavenLog.relay("media restore \(ref.prefix(12)): stopped, no post shows it any more")
                    stopped.insert(ref)
                    return nil
                }
                guard !altsLoaded else { continue }
                altsLoaded = true
                for alt in await mediaSources(circleIds: circleIds) {
                    guard let altHead = await fetch(alt, key(ref)), parseManifest(altHead) != nil else { continue }
                    attempts.append((alt, altHead, "alt"))
                }
                if attempts.count > 1 {
                    HavenLog.relay("media restore \(ref.prefix(12)): \(attempt.label) can't complete it — trying \(attempts.count - 1) other source(s), each from its OWN seal")
                }
            }
            guard sealed != nil else {
                // No source could hand us a complete copy of its own. That is not a slow link: the
                // stored copies are incomplete, and retrying will fail identically forever — which is
                // how a post ends up "No longer available" while its author still holds the original.
                HavenLog.relay("media restore \(ref.prefix(12)): no source holds a COMPLETE copy — the stored copies are incomplete, not in flight")
                if MediaStore.shared.hasLocalFile(ref), let cid = circleIds.first {
                    // We hold the plaintext, so we can put the missing windows back. A forced backup
                    // bypasses the ledger (which believes this landed) and re-uploads every window —
                    // the same remedy the present-but-undecryptable case below uses.
                    HavenLog.relay("media restore \(ref.prefix(12)): we hold the plaintext — re-uploading to replace the incomplete copy")
                    Task { @MainActor in _ = await SharedStore.backup(ref: ref, circleId: cid, engine: engine, force: true, reseal: true) }
                } else {
                    // Only a device holding the original can repair this. Tell the UI the truth: we
                    // are waiting on the sender to put it (all) up — a different thing from
                    // "downloading" and from "gone", and the state that offers the ask-the-author
                    // affordance.
                    FeedStore.shared.noteMediaMissingOnRelays(ref)
                }
                return nil
            }
        } else {
            sealed = .bytes(head)
            servedBy = source   // unchunked: the head IS the whole blob
        }
        guard let blob = sealed else {
            HavenLog.relay("media restore \(ref.prefix(12)): reassembled read FAIL via \(src)"); return nil
        }
        // The open is real crypto over the whole blob and used to run on main per restore
        // (@MainActor enum). On the engine actor; same first-circle-that-opens semantics.
        let opened: OpenedMedia?
        let sealedBytes: Int
        switch blob {
        case .bytes(let sealed):
            sealedBytes = sealed.count
            let plain: Data? = await engine.run(readOnly: true) { s in
                for cid in circleIds {
                    if let data = s.openCircleMedia(circleId: cid, sealed: sealed) { return data }
                }
                return nil
            }
            opened = plain.map { .bytes($0) }
        case .file(let sealed):
            // File to file. As `Data` this was the sealed video, its parsed copy, the plaintext and a
            // copy at each side of the language boundary: about four times the video, for every video
            // of a new friend's posts. The core now decrypts it in the one buffer it is read into, and
            // tries the circle named first, then every other circle of mine.
            sealedBytes = (try? sealed.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            // No room for the opened copy says nothing about the relay's: keep what was downloaded, and
            // finish when there is room.
            guard await hasRoom(forOpening: sealedBytes, beside: sealed) else {
                HavenLog.relay("media restore \(ref.prefix(12)): downloaded, but no room to open \(sealedBytes)B")
                return nil
            }
            let out = MediaStore.shared.makeTempFile()
            let cid = circleIds.first ?? ""
            let ok = await engine.run(readOnly: true) {
                $0.openCircleMediaFile(circleId: cid, sealedPath: sealed.path, outPath: out.path)
            }
            await dropRestorePart(ref)
            if !ok { try? FileManager.default.removeItem(at: out) }
            opened = ok ? .file(out) : nil
            VideoStreams.shared.ended(ref, whole: ok)
        }
        if let opened {
            HavenLog.relay("media restore \(ref.prefix(12)): OK via \(src), \(sealedBytes)B sealed")
            // The relay we just downloaded a complete, openable copy from HOLDS it. Record that, or
            // the 2-minute backfill treats this freshly downloaded blob as unbacked and probes — and
            // used to re-download — it from that very relay, then re-seals it for the others (the
            // rc.3 "phone heats up after Load history from your relays" report). Only here: a
            // partial or an undecryptable copy proves nothing about what the source holds.
            if let dest = MediaHolding.holderToRecord(from: servedBy.flatMap(holder), complete: servedBy != nil,
                                                      opened: true) {
                MediaBackupLedger.mark(dest, ref)
            }
            return opened
        }
        guard sealedBytes > 0 else {
            // Nothing to judge: an empty blob is a MISS, never "found but corrupt" — blacklisting it
            // would stop every retry this session for a ref that may be fine on the relay.
            HavenLog.relay("media restore \(ref.prefix(12)): \(src) served an EMPTY blob — treating as a miss")
            return nil
        }
        HavenLog.relay("media restore \(ref.prefix(12)): found via \(src) (\(sealedBytes)B) but OPEN FAILED for all \(circleIds.count) circles")
        // Present-but-undecryptable: remember it for this session so the missing-media sweeps stop
        // re-downloading the same bad blob every cycle (Android/desktop parity — unopenableMedia).
        FeedStore.shared.noteUnopenableMedia(ref)
        // The bytes are THERE and cannot be decrypted — the stored copy is bad, not missing. Until now
        // that was a permanent dead end: every cycle re-fetched the same unopenable blob, failed
        // identically, and nothing ever replaced it.
        //
        // The most likely way a blob gets into this state is a resumed chunked upload that stitched
        // windows from two DIFFERENT seals: sealing is not byte-stable (per-recipient key material
        // plus a fresh nonce), so the result reassembles to exactly the right length and decrypts to
        // nothing. That is fixed at the source now — a seal is reused across retries — but blobs
        // written during the window are still out there, and one is already in the field.
        //
        // If we hold the plaintext we can repair it: a FORCED backup re-seals and overwrites the
        // stored copy. If we don't, there is nothing to do here but say so — the author's device is
        // the only one that can fix it.
        if MediaStore.shared.hasLocalFile(ref), let cid = circleIds.first {
            HavenLog.relay("media restore \(ref.prefix(12)): we hold the plaintext — re-sealing and overwriting the bad copy")
            Task { @MainActor in _ = await SharedStore.backup(ref: ref, circleId: cid, engine: engine, force: true, reseal: true) }
        }
        return nil
    }

    // MARK: - Shared mailbox (store-and-forward for ALL events)
    //
    // A sealed event envelope is already encrypted to the whole circle, so we store the
    // envelope itself in the bucket under mailbox/<circle>/<hash>. The sender uploads
    // when they're online; any member polls + downloads when *they're* online — the two
    // never need to overlap. The bucket only ever holds opaque, circle-sealed blobs.

    // Mailbox keys already ingested or confirmed uploaded — PERSISTED. This was in-memory only,
    // so every cold start treated the whole mailbox as new and re-downloaded + re-verified every
    // envelope (observed: ~6700 keys for an 88-event circle → the 30-second cold start on the
    // circle feed, all burned on crypto for duplicates the engine then dropped). Guarded by a lock
    // (poll/upload run on detached tasks); writes are debounced to one file save per burst.
    nonisolated private static let seenLock = NSLock()
    nonisolated(unsafe) private static var seenLoaded = false
    nonisolated(unsafe) private static var seenMailbox = Set<String>()
    nonisolated(unsafe) private static var seenSavePending = false
    nonisolated private static var seenURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("haven-mailbox-seen.txt")
    }
    /// The on-disk form: append-only (see `SeenJournal`). Guarded by `seenLock` like the set; its
    /// file writes are serialized by `seenWriteLock` so an append never races a rewrite.
    nonisolated private static let seenJournal = SeenJournal(url: seenURL)
    nonisolated private static let seenWriteLock = NSLock()
    nonisolated private static func withSeen<T>(_ body: (inout Set<String>) -> T) -> T {
        seenLock.lock(); defer { seenLock.unlock() }
        if !seenLoaded {
            seenLoaded = true
            seenMailbox = seenJournal.load()
        }
        return body(&seenMailbox)
    }
    /// Run `body` on the set and tell the journal keys may have LEFT it (any removal → one rewrite).
    nonisolated private static func withSeenRemoving<T>(_ body: (inout Set<String>) -> T) -> T {
        withSeen { set in
            let before = set.count
            let r = body(&set)
            if set.count != before { seenJournal.noteRemoved() }
            return r
        }
    }
    nonisolated private static func seenContains(_ key: String) -> Bool {
        withSeen { $0.contains(key) } || awaitingPersist.withLock { $0[key] != nil }
    }
    /// Keys a mailbox pass INGESTED whose engine state is not on disk yet (the debounced persist has
    /// not landed): skipped by the next poll like seen keys, but held in memory only — a kill before
    /// the save forgets them and they are re-fetched, exactly as unmarked keys always were. A count,
    /// so two passes holding the same key release it only when both have.
    nonisolated private static let awaitingPersist = OSAllocatedUnfairLock(initialState: [String: Int]())
    nonisolated static func holdAwaitingPersist(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        awaitingPersist.withLock { m in for k in keys { m[k, default: 0] += 1 } }
    }
    nonisolated static func releaseAwaitingPersist(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        awaitingPersist.withLock { m in
            for k in keys {
                if let n = m[k], n > 1 { m[k] = n - 1 } else { m.removeValue(forKey: k) }
            }
        }
    }
    /// Record a key as seen and schedule a debounced save (one write per burst, off the caller).
    /// Public so FeedStore can mark HELLO/event keys after successful ingest only.
    nonisolated static func markSeenPublic(_ key: String) { markSeen(key) }
    /// Has a mailbox pass taken this key in (saved or not)?
    nonisolated static func hasIngested(_ key: String) -> Bool { seenContains(key) }
    /// Durably seen (on the persisted seen-set, not merely held awaiting a persist). A re-offered
    /// control key is: its mark was paid long ago, so a pass that re-ingests it owes none.
    nonisolated static func isDurablySeen(_ key: String) -> Bool { withSeen { $0.contains(key) } }

    /// Drop seen-cursor entries under a mailbox circle prefix so a later poll re-GETs them.
    /// Used when a newly-opened key commit must re-drain epoch events that were marked seen while
    /// unopenable (linked-host recovery: Mac had the blobs on disk but never the peer epoch key).
    nonisolated static func forgetSeenPrefix(_ prefix: String) {
        let removed: Int = withSeenRemoving { set in
            let before = set.count
            set = set.filter { !$0.hasPrefix(prefix) || $0.contains("/__live__/") }
            return before - set.count
        }
        // A re-open means "fetch these again" — for keys still awaiting their persist too.
        awaitingPersist.withLock { m in m = m.filter { !$0.key.hasPrefix(prefix) } }
        if removed > 0 {
            HavenLog.relay("mailbox seen: forgot \(removed) keys under \(prefix.prefix(48))")
            scheduleSeenSave()
        }
    }

    /// One-shot recovery for linked Mac hosts: DM mailbox keys that were marked seen while the
    /// device still lacked peer epoch keys (or under older mark-at-fetch races) stay forever
    /// skipped — iPhone (primary / push path) shows mom's activity; Mac store holds the blobs
    /// but the feed never re-opens them. Forget DM content seen-cursors once so control plane
    /// (key commits) and events re-drain under the durable pending buffer. Idempotent via defaults.
    @MainActor static func repairLinkedHostMailboxSeenOnce() {
        let flag = "haven.repair.linkedHostMailbox.v1"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        UserDefaults.standard.set(true, forKey: flag)
        let removed: Int = withSeenRemoving { set in
            let before = set.count
            set = set.filter { key in
                // Keep non-DM and live-call frames; drop DM content + hellos so commits re-apply.
                if !key.contains("/dm:") && !key.contains("/dm%3A") { return true }
                if key.contains("/__live__/") { return true }
                return false
            }
            return before - set.count
        }
        if removed > 0 {
            HavenLog.relay("mailbox seen: linked-host repair forgot \(removed) DM keys")
            scheduleSeenSave()
            mailboxListDigests.removeAll()   // re-list in full so the re-queued keys re-GET
        }
    }

    /// One-shot recovery for the hello lane. Earlier builds marked EVERY `__hello__` key seen —
    /// including slots addressed to OTHER ids (other members, sibling devices, stale device ids)
    /// — which (a) consumed circle invites that a correct claim filter would have delivered, and
    /// (b) the sender-side global mark suppressed putHello re-offers to later-adopted relays.
    /// Forget all hello seen-cursors once: the claim filter (pollMailbox/pullMailbox) and the
    /// per-(relay,key) putHello marks now do the right thing, and re-ingesting an already-applied
    /// hello is idempotent (handleHello upserts + reply cooldown). Idempotent via defaults.
    ///
    /// v2: builds through 1.1.4 also marked hellos seen at CLAIM time even when handleHello HELD
    /// them (connection-approval gate, verification hold) — the circle grant riding the hello was
    /// consumed without ever applying (hosting-Mac / E2E-stub "invite never lands" symptom). Now
    /// that pullMailbox marks only CONSUMED hellos, sweep the polluted marks once more so grants
    /// still sitting in a mailbox (own store or a friend's relay) get re-offered and re-judged.
    @MainActor static func repairHelloSeenOnce() {
        let flag = "haven.repair.helloSeen.v2"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        UserDefaults.standard.set(true, forKey: flag)
        let removed: Int = withSeenRemoving { set in
            let before = set.count
            set = set.filter { !$0.contains("/__hello__/") }
            return before - set.count
        }
        if removed > 0 {
            HavenLog.relay("mailbox seen: hello repair forgot \(removed) keys")
            scheduleSeenSave()
            mailboxListDigests.removeAll()   // re-list in full so re-claimable hellos re-GET
        }
    }

    /// This device lost its history, and with it who is in each circle and which DMs exist. The handshakes
    /// that say so (one per friend and circle or DM) are still on the relay, but the same bytes were taken in
    /// before the loss, so they are marked as fetched and no poll would look at them again: only a friend who
    /// happened to be online with this device was known again. Offer those of my contacts once more; one from
    /// anybody else (a request declined, a contact deleted) stays answered. Returns the keys.
    @MainActor static func forgetHellosAfterLoss(from contacts: Set<String>) -> [String] {
        let removed: [String] = withSeenRemoving { set in
            let again = set.filter { LostHistoryPlan.helloSender($0).map(contacts.contains) ?? false }
            set.subtract(again)
            return Array(again)
        }
        mailboxListDigests.removeAll()   // re-list in full so they are fetched
        guard !removed.isEmpty else { return [] }
        HavenLog.relay("lost history: \(removed.count) handshakes will be read again")
        scheduleSeenSave()
        return removed
    }

    /// One-shot recovery from the 2026-07-23 storm-kill burn: builds 349–354 marked mailbox keys
    /// seen INSIDE the ingest batch while the engine state persisted only after it — every process
    /// kill in that gap (three jetsams plus the direct-run iteration kills, fleet-wide) left keys
    /// durably "seen" whose events — including friends' KEY COMMITS — never reached the engine.
    /// Downstream content then buffered forever against commits that would never re-deliver:
    /// pushes flowed, every layer beneath went dark, both directions. The mailboxes still hold
    /// everything (30-day TTL); clearing the whole mailbox seen-cursor once re-drains it through
    /// the now-safe machinery (single-flight, mark-after-persist, bounded drain). Live-call frames
    /// keep their marks — re-feeding stale call lanes rings ghosts.
    @MainActor static func repairStormBurnedSeenOnce() {
        let flag = "haven.repair.stormBurnedSeen.v1"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        UserDefaults.standard.set(true, forKey: flag)
        let removed: Int = withSeenRemoving { set in
            let before = set.count
            set = set.filter { $0.contains("/__live__/") }
            return before - set.count
        }
        if removed > 0 {
            HavenLog.relay("mailbox seen: storm-burn repair forgot \(removed) keys — full re-drain")
            scheduleSeenSave()
            mailboxListDigests.removeAll()
        }
    }

    nonisolated private static func scheduleSeenSave() {
        let schedule: Bool = withSeen { _ in
            guard !seenSavePending else { return false }
            seenSavePending = true
            return true
        }
        guard schedule else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            writeSeenJournal(clearingPending: true)
        }
    }

    /// Bring the journal file up to date with the set: normally an append of the new marks, a full
    /// rewrite only after removals / for compaction. Serialized with every other journal write.
    nonisolated private static func writeSeenJournal(clearingPending: Bool) {
        seenWriteLock.lock(); defer { seenWriteLock.unlock() }
        let write: SeenJournal.Write? = withSeen { set in
            if clearingPending { seenSavePending = false }
            return seenJournal.takeWrite(current: set)
        }
        guard let write else { return }
        if !SeenJournal.perform(write, at: seenURL) {
            withSeen { _ in seenJournal.requeue(write) }
        }
    }

    nonisolated private static func markSeen(_ key: String) {
        let inserted: Bool = withSeen { set in
            let fresh = set.insert(key).inserted
            if fresh { seenJournal.noteInserted(key) }
            return fresh
        }
        if inserted { scheduleSeenSave() }
    }

    // Per-circle drain state from the latest mailbox poll. The re-open-after-key-commit seen-wipe
    // consults this: wiping a circle's seen-set while thousands of keys are STILL draining resets
    // the drain to zero — at 200 keys per poll an 8.5k mailbox needs ~30 minutes, so any wipe
    // cadence shorter than the drain keeps the backlog permanently full (the "deferred never
    // shrinks" treadmill). The gate is a POSITIVE fully-drained proof (a real listing with nothing
    // new and nothing deferred) rather than "no backlog recorded": a transient empty LIST (relay
    // store handle flip logs "0 keys, 0 new") records zero and would otherwise unlock the wipe
    // mid-drain — exactly the min9 relapse in the 352 direct-run.
    // Keyed by "(relay-node)|(circle)": a circle is read from SEVERAL relays, and each has its
    // own drain state. Keying by circle alone let the NAS relay's fully-seen HTTP listing
    // (fresh 0 / deferred 0 from ITS side) overwrite the own-relay record that still had
    // thousands deferred — readyForReopen went true and the wipe fired mid-drain anyway.
    nonisolated(unsafe) private static var drainByRelayCircle: [String: (keys: Int, fresh: Int, deferred: Int)] = [:]
    // nonisolated: an NSLock is thread-safe by construction, but SharedStore is @MainActor
    // so the property inherits that isolation and the nonisolated readers below cannot touch it
    // under Swift 6. Being reachable off-main is the entire reason it exists.
    nonisolated private static let backlogLock = NSLock()
    nonisolated private static func noteBacklog(_ node: String, _ cid: String, keys: Int, fresh: Int, deferred: Int) {
        // An EMPTY listing carries no gating information: it's either a truly-empty mailbox
        // (then other relays' records decide) or a transient store flip ("0 keys, 0 new" during
        // a relay handle swap) — and letting the flip overwrite a mid-drain record is how a wipe
        // sneaks in. Never write zero-key records.
        guard keys > 0 else { return }
        backlogLock.lock()
        drainByRelayCircle["\(node)|\(cid)"] = (keys, fresh, deferred)
        backlogLock.unlock()
    }
    /// True only when EVERY relay we poll for this circle proves fully drained.
    nonisolated static func readyForReopen(_ cid: String) -> Bool {
        backlogLock.lock()
        defer { backlogLock.unlock() }
        let records = drainByRelayCircle.filter { $0.key.hasSuffix("|\(cid)") }.values
        guard !records.isEmpty else { return false }
        return records.allSatisfy { $0.fresh == 0 && $0.deferred == 0 }
    }

    /// Any circle still owing deferred keys? While true, the poll scheduler holds its tight base
    /// cadence instead of the idle stretch — an idle Mac otherwise drains 200 keys every ~5–9 min
    /// and an 8k backlog takes hours.
    nonisolated static func anyOutstandingBacklog() -> Bool {
        backlogLock.lock()
        defer { backlogLock.unlock() }
        return drainByRelayCircle.contains { $0.value.deferred > 0 }
    }

    /// Wipe the persisted seen-set — identity reset/adoption must not inherit the old identity's
    /// ingestion cursor (its keys are meaningless to the new engine state).
    static func resetSeenMailbox() {
        seenWriteLock.lock()
        withSeen { set in set.removeAll(); seenJournal.noteReset() }
        try? FileManager.default.removeItem(at: seenURL)
        seenWriteLock.unlock()
        mailboxListDigests.removeAll()   // a fresh cursor must re-list everything
    }

    /// Force the seen-set to disk NOW (called on background/terminate). The normal save is debounced
    /// 2s and one-shot per burst — an app killed during the initial sync burst (common on iOS) never
    /// wrote it, so the next launch treated the WHOLE mailbox as new and re-downloaded + re-verified
    /// every envelope (the "redownloads old posts on every launch" heat report). A synchronous flush
    /// on the way to the background closes that window.
    ///
    /// Append-only since 2026-10-02: the flush writes only the marks since the last save (it used to
    /// rewrite the whole 20+ MB set on every trip to the background).
    static func flushSeenMailbox() {
        seenLock.lock()
        let loaded = seenLoaded
        seenLock.unlock()
        guard loaded else { return }   // never read → nothing new to write (and no 20 MB load on the way out)
        writeSeenJournal(clearingPending: false)
    }

    /// Nonisolated + a table hex encode: this used to be `String(format: "%02x")` × 32 on the main
    /// actor per envelope, and the launch flush runs it for every queued item (stall detector,
    /// 2026-09-01: 0.54s in `mailboxKey` under `uploadEvent`).
    nonisolated private static func mailboxKey(_ circleId: String, _ env: Data) -> String {
        "haven/mailbox/\(circleId)/\(hexString(SHA256.hash(data: env)))"
    }
    nonisolated private static func hexString<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(64)
        for b in bytes { out.append(digits[Int(b >> 4)]); out.append(digits[Int(b & 0x0f)]) }
        return String(decoding: out, as: UTF8.self)
    }

    /// The deterministic mailbox key an envelope will be uploaded under — PUBLIC so the author can
    /// seal it into the push banner (`mk`): the recipient's NSE then GETs exactly this key the
    /// moment the banner lands (push-before-content), no LIST, no sweep.
    static func mailboxKeyHint(circleId: String, env: Data) -> String {
        mailboxKey(circleId, env)
    }

    /// Is an event I authored in a mailbox a friend can read? Per relay, so a dead second relay does not
    /// hold up the answer. My own relay counts only when it is the circle's one relay: writing to it is
    /// a local copy.
    static func inFriendsMailbox(circleId: String, key: String) -> Bool {
        if seenContains(key) { return true }   // the whole upload finished
        let nodes = relayNodes(circleId)
        let own = RelayHost.shared.serving ? RelayHost.shared.nodeId : ""
        return nodes.contains { ($0 != own || nodes == [own]) && seenContains("put:\($0)|\(key)") }
    }

    /// Content-addressed live-call frame key under an existing circle mailbox
    /// (`blob_forbidden` already allows mailbox/* for known members — no new allow-list).
    private static func liveCallKey(circleId: String, destHex: String, frame: Data) -> String {
        let h = SHA256.hash(data: frame).map { String(format: "%02x", $0) }.joined()
        return "haven/mailbox/\(circleId)/__live__/\(destHex.lowercased())/\(h)"
    }

    /// PUT sealed call wire frames (`[type][payload]`) for each destination under circle mailboxes.
    /// HTTP-mailbox-only topology fallback when iroh dial is unreachable (matrix stub / free CF).
    static func uploadLiveCallFrames(circleIds: [String], dests: [String], frame: Data) async {
        let clean = dests.map { $0.lowercased() }.filter { $0.count == 64 }
        guard !clean.isEmpty, !frame.isEmpty else { return }
        let cids = circleIds.isEmpty ? ["default"] : circleIds
        for circleId in cids {
            for dest in clean {
                let key = liveCallKey(circleId: circleId, destHex: dest, frame: frame)
                // Do NOT markSeen on put — the destination must still list+ingest this key.
                var landed = false
                for node in relayNodes(circleId) {
                    if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
                        _ = RelayHost.shared.localPut(key, frame)
                        landed = true
                        continue
                    }
                    guard let http = RelayMailboxStore.shared.httpInterface(node) else { continue }
                    for base in http.urls where !httpUrlBad(base) {
                        switch await httpPut(base, http.token, key, frame) {
                        case .success:
                            RelayMailboxStore.shared.markSeen(node)
                            HavenLog.relay("live-call http-put OK to=\(dest.prefix(8)) relay=\(node.prefix(8))")
                            landed = true
                        case .failure(is RelayForbidden):
                            noteRefused(node, "live-call put")
                        case .failure(is UploadRefused): break   // it answered: no room is not an outage
                        case .failure:
                            markHttpUrlBad(base)
                        }
                        if landed { break }
                    }
                    if landed { break }
                }
            }
        }
    }

    /// LIST+GET live-call frames addressed to any of `myHexes` (device + account).
    /// Claims each key (markSeen) before return so concurrent 2s polls cannot double-dispatch.
    static func pollLiveCallFrames(circleIds: [String], myHexes: [String]) async -> [(key: String, frame: Data)] {
        let mine = myHexes.map { $0.lowercased() }.filter { $0.count == 64 }
        guard !mine.isEmpty else { return [] }
        let cids = circleIds.isEmpty ? ["default"] : circleIds
        var out: [(String, Data)] = []
        for circleId in cids {
            for node in relayNodes(circleId) {
                guard let http = RelayMailboxStore.shared.httpInterface(node) else {
                    if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
                        for who in mine {
                            let prefix = "haven/mailbox/\(circleId)/__live__/\(who)/"
                            for key in RelayHost.shared.localList(prefix) where !seenContains(key) {
                                markSeen(key)
                                if let d = RelayHost.shared.localGet(key), !d.isEmpty {
                                    out.append((key, d))
                                }
                            }
                        }
                    }
                    continue
                }
                for who in mine {
                    let prefix = "haven/mailbox/\(circleId)/__live__/\(who)/"
                    for base in http.urls where !httpUrlBad(base) {
                        switch await httpList(base, http.token, prefix) {
                        case .success(let keys):
                            RelayMailboxStore.shared.markSeen(node)
                            for key in keys where !seenContains(key) {
                                markSeen(key)   // claim before GET so concurrent pollers skip
                                switch await httpGet(base, http.token, key) {
                                case .success(let data?):
                                    if !data.isEmpty { out.append((key, data)) }
                                case .success(nil), .failure:
                                    break
                                }
                            }
                        case .failure(is RelayForbidden):
                            noteRefused(node, "live-call list")
                        case .failure:
                            markHttpUrlBad(base)
                        }
                        break
                    }
                }
            }
        }
        return out
    }

    /// Publish a sealed frame-19 relay announce into the circle mailbox so friends who miss live
    /// iroh still learn the relay over HTTP LIST/GET. Keyed by the announce's PLAINTEXT
    /// (`RelayAnnounceKey`): a repeat of the same announcement is one entry, a rotated free-CF URL
    /// is a new key rather than stuck behind a seen cursor.
    static func putRelayAnnounce(circleId: String, nodeHex: String, plain: Data, payload: Data) async {
        guard !circleId.isEmpty, nodeHex.count == 64, !payload.isEmpty else { return }
        let key = RelayAnnounceKey.key(circleId: circleId, nodeHex: nodeHex, plain: plain)
        if seenContains(key) { return }   // this exact announce already landed
        var landed = false
        for node in relayNodes(circleId) {
            if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
                _ = RelayHost.shared.localPut(key, payload)
                landed = true
                continue
            }
            if let http = RelayMailboxStore.shared.httpInterface(node) {
                for base in http.urls where !httpUrlBad(base) {
                    switch await httpPut(base, http.token, key, payload) {
                    case .success:
                        RelayHealth.shared.recordSuccess(node)
                        RelayMailboxStore.shared.markSeen(node)
                        landed = true
                    case .failure(is RelayForbidden):
                        noteRefused(node, "relay announce put")
                        RelayHealth.shared.recordSuccess(node)
                    case .failure(is UploadRefused): break   // it answered: no room is not an outage
                    case .failure:
                        markHttpUrlBad(base)
                    }
                    if landed { break }
                }
            }
            if landed { break }
            guard let c = await RelayClients.client(node) else { continue }
            do {
                try await c.put(key: key, data: payload)
                RelayHealth.shared.recordSuccess(node)
                RelayMailboxStore.shared.markSeen(node)
                landed = true
            } catch {
                RelayHealth.shared.recordFailure(node)
            }
            if landed { break }
        }
        if landed {
            markSeen(key)
            HavenLog.relay("relay announce mailbox put circle=\(circleId.prefix(12)) node=\(nodeHex.prefix(8))")
        }
    }

    /// One relay's copy of an event. True once it is there.
    private static func putEvent(_ env: Data, key: String, on node: String, now: Bool) async -> Bool {
        // Our OWN hosted relay: store directly into the local mailbox (no iroh self-connection,
        // which blows up iroh's path machinery) so offline members can still pull our posts.
        if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
            if RelayHost.shared.localPut(key, env) { markSeen("put:\(node)|\(key)") }
            return true
        }
        if now {
            let answer = await sendSmall(node, key: key, env)
            switch answer {
            case .took, .refused: RelayHealth.shared.recordSuccess(node)
            case .full, .unreachable: return false
            }
            guard case .took(let base) = answer else { noteRefused(node, "mailbox put"); return false }
            RelayMailboxStore.shared.markSeen(node)
            RelayEnrollment.confirm(node)
            markSeen("put:\(node)|\(key)")
            HavenLog.relay("mailbox put OK relay=\(node.prefix(8)) \(base == nil ? "direct" : "http")")
            return true
        }
        // Plain-HTTP first (same cross-NAT path as media/devroster). Event envelopes used to
        // be iroh-only, so a relay whose node id had no addressing (in-app stub / CF / cold
        // DERP) could hold media and rosters over HTTP while every post never left the phone.
        if let http = RelayMailboxStore.shared.httpInterface(node) {
            var done = false
            var refused = false
            for base in http.urls where !httpUrlBad(base) {
                switch await httpPut(base, http.token, key, env) {
                case .success:
                    RelayHealth.shared.recordSuccess(node)
                    RelayMailboxStore.shared.markSeen(node)
                    HavenLog.relay("mailbox http-put OK relay=\(node.prefix(8))")
                    RelayEnrollment.confirm(node)
                    markSeen("put:\(node)|\(key)")
                    done = true
                case .failure(is RelayForbidden):
                    // Pending enrollment → held for the short flat retry (noteRefused). The
                    // other URLs and the iroh dial hit the same gate: don't ask again.
                    noteRefused(node, "mailbox put")
                    RelayHealth.shared.recordSuccess(node)
                    refused = true
                case .failure(is UploadRefused): break   // it answered: no room is not an outage
                case .failure:
                    markHttpUrlBad(base)
                }
                if done { return true }
                if refused { return false }
            }
        }
        guard let c = await RelayClients.client(node) else { return false }
        if (try? await c.has(key: key)) == true { RelayHealth.shared.recordSuccess(node); RelayMailboxStore.shared.markSeen(node); markSeen("put:\(node)|\(key)"); return true }
        do {
            try await c.put(key: key, data: env)
            RelayHealth.shared.recordSuccess(node); RelayMailboxStore.shared.markSeen(node)
            RelayEnrollment.confirm(node)
            markSeen("put:\(node)|\(key)")
            return true
        }
        catch {
            // backoff applies; the CLIENT is kept (RelayClients.forget) — except for the
            // expected 403 of a relay still pending enrollment (short retry, no strike).
            if !(RelayEnrollment.isForbidden(error) && RelayEnrollment.absorbRefusal(node)) {
                RelayHealth.shared.recordFailure(node)
            }
            return false
        }
    }

    /// Drop a sealed event envelope into the circle's mailbox (idempotent). Returns whether it
    /// is now safely in the mailbox (already present or just uploaded) — the background uploader
    /// uses this to know when to stop retrying. We only mark a key "seen" on success, so a
    /// failed upload is retried rather than silently dropped.
    /// `now`: someone has just written it, or waits for what comes with it. Pauses after earlier failures don't count
    /// then, and no way to a relay is waited out before the next is tried (`QuickSend`).
    @discardableResult
    static func uploadEvent(circleId: String, env: Data, now: Bool = false) async -> Bool {
        // Relay (common path) → owner's own bucket → member's pre-signed pool → legacy creds.
        let nodes = relayNodes(circleId)
        // The key hash and the per-relay seen filter — which loads and splits the whole seen file on
        // first use — are CPU + lock work; SharedStore is a @MainActor enum, so they ran on main for
        // every item of the launch flush (stall detector, 2026-09-01: 0.61s in `withSeen` and 0.54s
        // in `mailboxKey` under `uploadEvent`). One detached hop per envelope, both computed there.
        let (key, unlanded): (String, [String]) = await Task.detached(priority: .utility) {
            let k = mailboxKey(circleId, env)
            return (k, nodes.filter { !seenContains("put:\($0)|\(k)") })
        }.value
        if nodes.isEmpty {
            if seenContains(key) { return true }
            HavenLog.net("uploadEvent: no relays for circle=\(circleId.prefix(20)) — mailbox skip")
        }
        if !nodes.isEmpty {
            // Mirror to EVERY configured relay. The skip is PER (relay, key) — the old global
            // "seen once anywhere → skip forever" starved every relay adopted, recovered, or
            // GC-swept AFTER a key first landed. The epoch-head KEY COMMIT has a stable
            // content-addressed key, so it landed once years of epochs ago and was never PUT to
            // the relay a peer actually polls: their copy of every event sealed under that epoch
            // sat in pending_epoch forever (512 buffered vs 177 applied on a live store — the
            // "pushes arrive, nothing opens" blackout's sender half). Same fix the hello lane
            // needed. Heads ride every post, so a missed relay converges on the next one.
            if unlanded.isEmpty { return true }
            // One relay is enough, whoever put it there: the backfill walks the same events, and may get to one
            // first. Counting only what THIS call delivers left such an event "retrying" for as long as the
            // circle's other relay was down, though friends had it (Android and desktop parity).
            var landed = unlanded.count < nodes.count
            // A relay held after a pending-enrollment refusal is skipped (the queue retries it on
            // the flat gap) instead of being asked again by every envelope of every pass.
            //
            // All of them at once. One after the other, a post stood behind every relay that was away until each way to
            // it had run out of time, with a good one next in line. What is still under way when one has it goes on.
            let asked = unlanded.filter(RelayEnrollment.mayAttempt)
            let took = await QuickSend.race(asked.map { node in { await putEvent(env, key: key, on: node, now: now) } },
                                            gapMs: 0, capMs: now ? 60_000 : 120_000,
                                            graceMs: now ? QuickSend.othersMs : 120_000, letFinish: true) { $0.values.contains(true) }
            if took.values.contains(true) { landed = true }
            if landed { markSeen(key); FeedStore.shared.markRelay(true); return true }
            FeedStore.shared.markRelay(false); return false
        }
        if PresignStore.shared.hasPool(circleId) && !isOwner(circleId) {
            // Member: write to one of our pre-signed PUT slots (no credentials).
            guard let put = await PresignStore.shared.nextPutURL(circleId: circleId, myHex: FeedStore.shared.myNodeHex) else {
                FeedStore.shared.markRelay(false); return false
            }
            if await S3Client.putURL(put, data: env) { markSeen(key); FeedStore.shared.markRelay(true); return true }
            FeedStore.shared.markRelay(false); return false
        }
        guard let s3 = isOwner(circleId) ? ownerS3() : mailboxClient() else { return false }
        if await s3.headObject(key: key) { markSeen(key); FeedStore.shared.markRelay(true); return true }
        do {
            try await s3.putObject(key: key, data: env)
            markSeen(key); FeedStore.shared.markRelay(true); return true
        } catch {
            FeedStore.shared.markRelay(false); return false
        }
    }

    /// Refresh the liveness of every envelope in `envelopes` on every relay serving `circleId`
    /// (relay-side mailbox GC deletes entries no member refreshes for 30 days — legacy duplicate
    /// and stale-epoch envelopes age out; these stay). ONE batched TOUCH per relay, not a
    /// round-trip per key; the relay replies with the keys it lacks and we re-PUT those, so the
    /// daily refresh doubles as repair (it also self-heals a relay that GC'd our history while
    /// we were away). Deliberately ignores the seen-set — "seen" means uploaded ONCE, and the
    /// whole point here is re-asserting entries that already exist.
    static func refreshMailbox(circleId: String, envelopes: [Data]) async {
        guard !envelopes.isEmpty else { return }
        var byKey: [String: Data] = [:]
        for env in envelopes { byKey[mailboxKey(circleId, env)] = env }
        let keys = Array(byKey.keys)
        let prefix = "haven/mailbox/\(circleId)/"
        for node in relayNodes(circleId) where !node.hasPrefix("s3:") {
            // Our OWN hosted relay: touch the local store directly (no iroh self-connection).
            // OFF-MAIN — a TOUCH is a file open + mtime write per key, and the re-PUT of each miss
            // is another file write. SharedStore is @MainActor, so both loops ran on the thread
            // drawing the UI, once per key, for as many keys as the circle has.
            if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
                let host = RelayHost.shared
                await Task.detached(priority: .utility) {
                    for k in host.localTouch(keys) {
                        if let env = byKey[k] { _ = host.localPut(k, env) }
                    }
                }.value
                continue
            }
            guard let c = await RelayClients.client(node) else { continue }
            do {
                let misses = try await c.touch(prefix: prefix, keys: keys)
                RelayHealth.shared.recordSuccess(node)
                RelayMailboxStore.shared.markSeen(node)
                for k in misses {
                    if let env = byKey[k] { try? await c.put(key: k, data: env) }
                }
            } catch {
                // Unreachable, or a pre-GC relay that doesn't speak TOUCH — either way it
                // isn't sweeping anything, so skipping the refresh is safe.
                HavenLog.relay("touch \(node.prefix(10)) \(circleId): \(error)")
            }
        }
    }

    /// Every POST key we've already ingested for a circle (from the persisted seen-set; control
    /// keys excluded — see `MailboxKeepAlive`). Used to keep-alive posts we RECEIVED but didn't author — we can't re-derive a peer's key (only the
    /// author can re-seal), but we hold the keys we fetched, so we can TOUCH them.
    static func seenKeys(circleId: String) -> [String] {
        let prefix = "haven/mailbox/\(circleId)/"
        return withSeen { $0.filter { $0.hasPrefix(prefix) && MailboxKeepAlive.isKeepAliveKey($0) } }
    }

    /// TOUCH keys we HOLD but did not author, to keep them alive against the relay's 30-day GC.
    /// Unlike `refreshMailbox` this never re-PUTs misses (a reader can't reconstruct a peer's sealed
    /// envelope) — a key the relay already swept simply stays gone until its author refreshes it.
    /// This is what makes "any active member keeps a post alive", not just its author.
    static func touchHeldKeys(circleId: String) async {
        let keys = seenKeys(circleId: circleId)
        guard !keys.isEmpty else { return }
        let prefix = "haven/mailbox/\(circleId)/"
        for node in relayNodes(circleId) where !node.hasPrefix("s3:") {
            if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
                // OFF-MAIN. `keys` here is EVERY mailbox key this device has ever ingested for the
                // circle — the largest batch anything hands localTouch, and the one that stalled.
                let host = RelayHost.shared
                await Task.detached(priority: .utility) { _ = host.localTouch(keys) }.value
                continue
            }
            guard let c = await RelayClients.client(node) else { continue }
            if let _ = try? await c.touch(prefix: prefix, keys: keys) {
                RelayHealth.shared.recordSuccess(node)
                RelayMailboxStore.shared.markSeen(node)
            }
        }
    }

    /// HTTP HELLO key under a circle mailbox (membership-gated like events).
    /// `haven/mailbox/<circle>/__hello__/<toAcct>/<fromAcct>/<sha256>`
    static func helloMailboxKey(circleId: String, toHex: String, fromHex: String, body: Data) -> String {
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        return "haven/mailbox/\(circleId)/__hello__/\(toHex.lowercased())/\(fromHex.lowercased())/\(digest)"
    }

    /// Store-and-forward a HELLO when iroh cannot dial the peer (matrix / cross-NAT).
    /// The key is content-addressed over the hello body, and the dedupe is per (RELAY, key):
    /// "landed SOMEWHERE once" used to mark the bare key seen and short-circuit every later call,
    /// so a relay adopted (or wired via its HTTP interface) AFTER the hello first landed never
    /// received it — and the circle invite riding that hello never reached the member that relay
    /// hosts. The per-relay suffix keeps each relay's copy independently retried until it lands;
    /// sibling relays that mesh-replicate converge anyway, so a redundant PUT is just idempotent.
    static func putHello(circleId: String, toHex: String, fromHex: String, hello: Data, force: Bool = false) async {
        // Route under a mailbox prefix the RECIPIENT actually polls. A freshly-created
        // circle has no relay association yet (relayNodes(circleId) is empty → the PUT
        // silently dropped, losing the invite), and the recipient can't poll a circle
        // it hasn't learned about — so fall back to the shared "default" prefix. The
        // hello PAYLOAD carries the real circle grant; handleHello reads the circle
        // from the payload, never from the key path.
        let route = "default"
        let key = helloMailboxKey(circleId: route, toHex: toHex, fromHex: fromHex, body: hello)
        // Mark shape puts the node FIRST so the mark never shares the `haven/mailbox/…` prefix —
        // seenKeys()/touchHeldKeys sweep that prefix into relay TOUCH bodies, and a mark is not a
        // mailbox key. (repairHelloSeenOnce still matches it via the embedded `/__hello__/`.)
        func relayMark(_ node: String) -> String { "hello@\(node.lowercased())|\(key)" }
        let due = relayNodes(route).filter { !$0.hasPrefix("s3:") && !seenContains(relayMark($0)) }
        if due.isEmpty {
            HavenLog.net("putHello drop: no due relays (route=\(route) all=\(relayNodes(route).count)) to=\(toHex.prefix(8))")
            return
        }
        // Warm device: the ROUTINE hello fan-out is deferrable radio — iroh + nearby still
        // carry the live path. But a FORCED hello (invite grant, handshake reply, connection
        // request) is a user action whose loss is user-visible — it ships through heat.
        if !force, ThermalPolicy.skipHelloFanOut {
            HavenLog.net("putHello drop: thermal skip to=\(toHex.prefix(8))")
            return
        }
        for node in due where RelayEnrollment.mayAttempt(node) {
            if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
                if RelayHost.shared.localPut(key, hello) {
                    HavenLog.relay("hello local-put OK to=\(toHex.prefix(8))")
                    markSeen(relayMark(node))
                }
                continue
            }
            guard let http = RelayMailboxStore.shared.httpInterface(node) else { continue }
            var done = false   // one PUT per node — its URLs serve the same store
            for base in http.urls where !httpUrlBad(base) {
                switch await httpPut(base, http.token, key, hello) {
                case .success:
                    RelayMailboxStore.shared.markSeen(node)
                    HavenLog.relay("hello http-put OK to=\(toHex.prefix(8)) relay=\(node.prefix(8))")
                    // Only a SUCCESSFUL PUT marks this relay's copy seen, so a failed upload
                    // retries next tick rather than being silently dropped.
                    markSeen(relayMark(node))
                    done = true
                case .failure(is RelayForbidden):
                    noteRefused(node, "hello put")
                    done = true   // its other URLs serve the same store behind the same gate
                case .failure(is UploadRefused): break   // it answered: no room is not an outage
                case .failure:
                    markHttpUrlBad(base)
                }
                if done { break }
            }
        }
    }

    /// Per-poll GET batch cap (mirrors the own-relay cap): a cold device drains a fat mailbox
    /// over a few polls instead of one unbounded burst. Control-plane keys rank first — they
    /// unlock everything else. (Mailbox keys are content hashes, so "newest first" is not
    /// derivable from the key; control-first is the useful half.)
    static let mailboxFetchCap = 200
    /// `nonisolated`: pure string inspection, no state. It is called from the off-main key filter in
    /// pollMailbox, which is where the main thread was losing 4.4% of its samples to key parsing.
    nonisolated private static func controlKeyRank(_ key: String) -> Int {
        if key.contains("/__hello__/") { return 0 }
        if key.contains("/__relay__/") { return 1 }
        return 2
    }

    /// Drop cached LIST digests for a circle so the next poll re-lists in full — required after a
    /// key-commit re-queue (`forgetSeenPrefix`), where previously-seen keys must be re-GET even
    /// though the relay's key SET (and so its digest) hasn't changed.
    static func invalidateMailboxListDigests(circleId: String) {
        let suffix = "|\(circleId)"
        for k in mailboxListDigests.keys where k.hasSuffix(suffix) {
            mailboxListDigests.removeValue(forKey: k)
        }
    }

    /// Targeted single-key GET — NO LIST. The push-hints fast path: a push names the exact mailbox
    /// key it announced, so the app fetches just that envelope instead of sweeping every circle
    /// first. Returns nil when already ingested (seen) or when no relay serves it; the caller
    /// routes the bytes through the same ingest/mark-seen path as a polled envelope.
    static func fetchMailboxKey(circleId: String, key: String) async -> Data? {
        guard key.hasPrefix("haven/mailbox/\(circleId)/") else { return nil }   // hint sanity
        if seenContains(key) { return nil }
        for node in relayNodes(circleId) where !node.hasPrefix("s3:") {
            if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
                if let d = RelayHost.shared.localGet(key), !d.isEmpty { return d }
                continue
            }
            if let http = RelayMailboxStore.shared.httpInterface(node) {
                var reached = false
                for base in http.urls where !httpUrlBad(base) {
                    switch await httpGet(base, http.token, key) {
                    case .success(let d):
                        RelayHealth.shared.recordSuccess(node)
                        RelayMailboxStore.shared.markSeen(node)
                        if let d, !d.isEmpty { return d }
                        reached = true   // reachable, doesn't hold it → next node
                    case .failure(is RelayForbidden):
                        noteRefused(node, "hinted mailbox get")
                        reached = true
                    case .failure:
                        markHttpUrlBad(base)
                    }
                    if reached { break }
                }
                if reached { continue }
            }
            guard let c = await RelayClients.client(node) else { continue }
            if let d = await c.get(key: key), !d.isEmpty {
                RelayHealth.shared.recordSuccess(node)
                RelayMailboxStore.shared.markSeen(node)
                return d
            }
        }
        return nil
    }

    // MARK: - Relay history resync ("Load history from your relays" — RelayHistoryResync.swift)

    /// The relays the deep resync reads a circle from: the circle's own relays (best first), never
    /// the S3 pseudo-nodes (a legacy bucket is outside "your relays").
    static func historyRelayNodes(_ circleId: String) -> [String] {
        relayNodes(circleId).filter { !$0.hasPrefix("s3:") }
    }

    /// One relay's FULL listing of a circle's mailbox — never the delta digest (a 204 would hide
    /// exactly the keys a resync is for), never filtered by the seen-set. nil = the relay could not
    /// be listed (unreachable, or it refused us); an empty array is a real empty mailbox.
    static func historyList(circleId: String, node: String) async -> [String]? {
        guard RelayEnrollment.mayAttempt(node) else { return nil }
        let prefix = "haven/mailbox/\(circleId)/"
        if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
            let host = RelayHost.shared
            return await Task.detached(priority: .utility) { host.localList(prefix) }.value
        }
        if let http = RelayMailboxStore.shared.httpInterface(node) {
            for base in http.urls where !httpUrlBad(base) {
                switch await httpList(base, http.token, prefix) {
                case .success(let keys):
                    RelayHealth.shared.recordSuccess(node)
                    RelayMailboxStore.shared.markSeen(node)
                    return keys
                case .failure(is RelayForbidden):
                    noteRefused(node, "history list")
                    return nil   // its other URLs and the iroh LIST sit behind the same gate
                case .failure:
                    markHttpUrlBad(base)
                }
            }
        }
        guard let c = await RelayClients.client(node), let keys = try? await c.list(prefix: prefix) else { return nil }
        RelayHealth.shared.recordSuccess(node)
        RelayMailboxStore.shared.markSeen(node)
        return keys
    }

    /// GET one mailbox key from one relay, ignoring the seen-set (unlike `fetchMailboxKey`).
    static func historyGet(node: String, key: String) async -> Data? {
        if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
            let host = RelayHost.shared
            return await Task.detached(priority: .utility) { host.localGet(key) }.value
        }
        if let http = RelayMailboxStore.shared.httpInterface(node) {
            for base in http.urls where !httpUrlBad(base) {
                switch await httpGet(base, http.token, key) {
                case .success(let d): return (d?.isEmpty ?? true) ? nil : d
                case .failure(is RelayForbidden): return nil
                case .failure: markHttpUrlBad(base)
                }
            }
        }
        guard let c = await RelayClients.client(node), let d = await c.get(key: key), !d.isEmpty else { return nil }
        return d
    }

    /// The ids a mailbox HELLO addressed to THIS device may be claimed under: our account hex
    /// (the canonical slot every sender now targets) plus our CURRENT transport device id
    /// (transition-build senders addressed hellos per dial target). STALE/former device ids are
    /// deliberately absent — those slots are dead and stay unclaimed for the relay's TTL.
    static func myHelloClaimIds() -> Set<String> {
        var ids = Set<String>()
        let acct = FeedStore.shared.myNodeHex.lowercased()
        if !acct.isEmpty { ids.insert(acct) }
        let dev = FeedStore.shared.transportNodeHex.lowercased()
        if !dev.isEmpty { ids.insert(dev) }
        return ids
    }

    /// Non-hello keys always pass. A `__hello__` key names its recipient in the path
    /// (`…/__hello__/<to>/…`): fetch only slots addressed to one of `myIds`. Slots addressed to
    /// OTHER ids are left entirely alone — never fetched, never marked seen — so their real owner
    /// (or the relay TTL) gets them. Claiming them is how circle invites died: whichever member
    /// or sibling device polled first mark-seen'd every hello slot in the circle, and the invite
    /// riding a hello addressed to someone else evaporated.
    nonisolated static func helloKeyClaimable(_ key: String, myIds: Set<String>) -> Bool {
        guard let r = key.range(of: "/__hello__/") else { return true }
        let to = key[r.upperBound...].prefix(while: { $0 != "/" }).lowercased()
        return myIds.contains(String(to))
    }

    /// Poll the mailbox for envelopes we haven't seen. Returns (circleId, key, envelope) triples.
    /// Keys are needed so HELLO blobs (`/__hello__/`) can be routed to handleHello, not receive().
    ///
    /// CONCURRENT within the pass (bounded): each (circle, relay) pair is one unit, and up to
    /// `mailboxUnitConcurrency` units run at once — so one dead relay's 20–60s timeouts no longer
    /// delay every other circle behind it. Units start in `circleIds` order, so callers put the
    /// circle on screen first. This is parallelism INSIDE one pass only: `pullMailbox` stays
    /// single-flight, and nothing here marks a key seen (the ingest does, after the bytes are in
    /// hand and the engine state is saved) — both mailbox invariants are untouched.
    static func pollMailbox(circleIds: [String]) async -> [(String, String, Data)] {
        let all = Gathered()
        await pollMailbox(circleIds: circleIds) { all.parts += $0 }
        return all.parts
    }
    private final class Gathered { var parts: [(String, String, Data)] = [] }

    /// The same pass, handing over what each relay brings as it comes, `mailboxSlice` envelopes at a time. A pass used
    /// to hand everything over at its end: one relay that was away kept every post off the screen until its requests
    /// had timed out, and a long absence until the last of 200 files was in.
    static func pollMailbox(circleIds: [String], deliver: @escaping @MainActor ([(String, String, Data)]) async -> Void) async {
        let myHelloIds = myHelloClaimIds()   // hello slots addressed to anyone else stay untouched
        let claims = MailboxPassClaims()
        var units: [MailboxPollUnit] = []
        for cid in circleIds {
            let nodes = relayNodes(cid)
            if nodes.isEmpty {
                units.append(MailboxPollUnit(cid: cid, node: nil))
            } else {
                // Read from ALL relays; seenMailbox is keyed by the content-addressed key, so the
                // same envelope mirrored on several relays is ingested exactly once (dedup).
                for node in nodes { units.append(MailboxPollUnit(cid: cid, node: node)) }
            }
        }
        _ = await fanOut(units, limit: mailboxUnitConcurrency) { u -> Bool in
            let rest: [(String, String, Data)]
            if let node = u.node {
                rest = await pollMailboxRelay(cid: u.cid, node: node, myHelloIds: myHelloIds, claims: claims, deliver: deliver)
            } else {
                rest = await pollMailboxNonRelay(cid: u.cid)
            }
            if !rest.isEmpty { await deliver(rest) }
            return true
        }
    }
    /// How many envelopes a relay's share brings before they are shown.
    static let mailboxSlice = 40

    /// (circle, relay) units in flight at once, and per-unit concurrent key GETs. Bounded so a big
    /// backlog can't open hundreds of sockets: at most units × keys requests at any moment.
    static let mailboxUnitConcurrency = 6
    static let mailboxKeyFetchConcurrency = 8

    /// One relay's share of a mailbox pass for one circle (the body of the old serial loop).
    private static func pollMailboxRelay(cid: String, node: String, myHelloIds: Set<String>,
                                         claims: MailboxPassClaims,
                                         deliver: @escaping @MainActor ([(String, String, Data)]) async -> Void) async -> [(String, String, Data)] {
        var out: [(String, String, Data)] = []
        // Held after a pending-enrollment refusal: it will refuse the LIST too — skip until the gap
        // elapses or the grant / an announce lifts the hold.
        guard RelayEnrollment.mayAttempt(node) else { return out }
        let prefix = "haven/mailbox/\(cid)/"
        // OUR OWN hosted relay: read the local store directly — we can't dial ourselves
        // (self-dial guard), so this is how the host ingests what a sibling device or a
        // friend uploaded to it (the previously-missing read-own-relay path).
        if RelayHost.shared.serving, node == RelayHost.shared.nodeId {
            let host = RelayHost.shared
            // LIST and FILTER off-main too, not just the reads. `localList` enumerates the
            // whole circle prefix — one real store here holds 7,557 keys in a single
            // circle — and the seen-set filter walks every one of them. Leaving those two
            // on the main actor meant that even with nothing new to fetch, every poll
            // still cost ~10k directory entries plus 10k set lookups on the thread drawing
            // the UI, per circle. Fast enough to hide on an M4; not on an M1 with a real
            // store behind it. The seen-set is NSLock-guarded and always was — it just
            // wasn't declared callable from off the main actor.
            //
            // LINKED-HOST RECOVERY: also re-offer a bounded set of already-seen *control*
            // envelopes (key commits 0x03, device rosters 0x04). A Mac hosting the relay
            // can mark those seen before it can open them (roster lag / dual-open race /
            // older mark-at-fetch), leave peer_epoch_keys empty, and then never retry —
            // while the iPhone (linked, push-capable) decrypts the same traffic fine.
            // Cap keeps the retry cheap; once keys land, receive returns false for
            // duplicates and we stop thrashing.
            let scan: (all: Int, want: [String], reoffered: Int) = await Task.detached(priority: .utility) {
                let all = host.localList(prefix).filter { !$0.contains("/__live__/") }
                // Re-probe seen control-plane keys (bounded) after every unseen one — see
                // MailboxIngest.planOwnRelayScan. Cap both hits and files inspected so a fat circle
                // (thousands of already-seen event blobs) does not re-read the whole store every poll.
                let plan = MailboxIngest.planOwnRelayScan(
                    keys: all, isSeen: { seenContains($0) },
                    claimable: { helloKeyClaimable($0, myIds: myHelloIds) },
                    controlTag: { host.localGet($0)?.first })
                return (all.count, plan.unseen + plan.reoffered, plan.reoffered.count)
            }.value
            var fresh = scan.want
            let localKeys = scan.all
            // BOUND the pass. On a freshly-enabled relay nothing is in the seen-set, so
            // "fresh" is the WHOLE store — thousands of envelopes — and this loop used to
            // read every one of them synchronously ON THE MAIN THREAD (SharedStore is
            // @MainActor and RelayHost was too). That is why enabling the relay made the
            // app unresponsive within seconds rather than gradually: one poll could block
            // main for thousands of file reads back to back. The remainder is picked up by
            // the next poll — ingestion is idempotent and the seen-set carries across.
            let cap = 200
            let deferred = max(0, fresh.count - cap)
            if deferred > 0 { fresh = Array(fresh.prefix(cap)) }
            // Drained-proof gating must ignore the ALWAYS-present control re-offer
            // (≤48 already-seen 0x03/0x04 keys re-fed by design) — counting them kept
            // `fresh` nonzero forever and permanently blocked parked re-opens.
            noteBacklog(node, cid, keys: localKeys,
                        fresh: max(0, fresh.count - scan.reoffered), deferred: deferred)
            // "new" = genuinely unseen; the constant control re-offer is counted apart, so a steady
            // state reads "0 new" (it used to read "17 new" forever and look like a stuck seen-set).
            HavenLog.relay("poll OWN relay \(cid): \(localKeys) keys, \(max(0, fresh.count - scan.reoffered)) new, \(scan.reoffered) control re-offered\(deferred > 0 ? " (+\(deferred) next poll)" : "")")
            // Read OFF the main actor — RelayHost's accessors are nonisolated precisely so
            // this file I/O doesn't have to happen on the thread drawing the UI.
            let read: [(String, Data)] = await Task.detached(priority: .utility) {
                var acc: [(String, Data)] = []
                for key in fresh {
                    if let data = host.localGet(key) { acc.append((key, data)) }
                }
                return acc
            }.value
            // Mark seen only once the bytes are in hand, so a failed read is retried on the
            // next poll instead of being skipped forever.
            for (key, data) in read { out.append((cid, key, data)) }
            return out
        }
        // Plain-HTTP LIST+GET first — same reason as uploadEvent: iroh dial may be
        // unreachable while the relay's media port answers. Delta-LIST: echo the last
        // digest for this (relay, circle) so an unchanged mailbox is one bodiless 204
        // instead of a full key dump + N seen-set walks (the idle radio saver).
        if let http = RelayMailboxStore.shared.httpInterface(node) {
            var listedViaHttp = false
            var refused = false
            let digestKey = "\(node)|\(cid)"
            for base in http.urls where !httpUrlBad(base) {
                switch await httpListDelta(base, http.token, prefix, digest: mailboxListDigests[digestKey]) {
                case .success(let r):
                    listedViaHttp = true
                    // HTTP LIST is a real reachability proof — without this the UI only
                    // greened on iroh dial success, so free-CF (HTTP-only) relays flapped
                    // orange whenever a dial timed out while HTTP was fine.
                    RelayHealth.shared.recordSuccess(node)
                    RelayMailboxStore.shared.markSeen(node)
                    guard let keys = r.keys else { break }   // 204: nothing new — skip the GETs
                    // Unclaimed live-call frames are NOT content: they're claimed by the
                    // in-call 2s poll, and GETting them here just re-fetched frames that
                    // then failed receive() forever. Same for hello slots addressed to
                    // other ids (theirs to claim). Control-plane first, capped batch.
                    // OFF-MAIN, like the hosted path a few lines up already does.
                    //
                    // This filter+sort is pure STRING work over every key a relay lists —
                    // seenContains does set lookups on full key strings, helloKeyClaimable
                    // splits and prefix-matches, controlKeyRank scans for markers. Cheap
                    // per key, thousands of keys, and it ran on the MAIN ACTOR every poll
                    // because SharedStore is a @MainActor enum.
                    //
                    // A Time Profiler run attributed 4.4% of ALL main-thread samples to
                    // pullMailbox, every one of them under pollMailbox, and the leaves were
                    // String._uncheckedFromUTF8 / Substring.subscript / _allASCII /
                    // KeyPath._projectReadOnly — this loop, not crypto and not rendering.
                    // It is also why the main thread never reached idle: polls never stop.
                    var fresh = await Task.detached(priority: .utility) { () -> [String] in
                        var f = keys.filter {
                            !seenContains($0) && !$0.contains("/__live__/")
                                && helloKeyClaimable($0, myIds: myHelloIds)
                        }
                        f.sort { controlKeyRank($0) < controlKeyRank($1) }
                        return f
                    }.value
                    let cap = MailboxIngest.fetchCap(open: FeedStore.shared.appIsForeground, hosting: RelayHost.shared.serving,
                                                     hot: ThermalPolicy.isSeriousOrWorse)
                    let taking = paces[http.token, default: RequestPace()].take(min(cap, fresh.count), at: Date())
                    let deferred = max(0, fresh.count - taking)
                    if deferred > 0 { fresh = Array(fresh.prefix(taking)) }
                    noteBacklog(node, cid, keys: keys.count, fresh: fresh.count, deferred: deferred)
                    // GETs run CONCURRENTLY (bounded): up to 200 awaited one-by-one meant a slow relay
                    // held the whole pass — every other circle and relay waited behind it. A key a
                    // sibling relay's task already brought in this pass is skipped (mirrors hold the
                    // same content-addressed key); skipping is not a failure for this listing.
                    var allFetched = true
                    let token = http.token
                    var from = 0
                    while from < fresh.count {
                        let slice = Array(fresh[from..<min(from + Self.mailboxSlice, fresh.count)])
                        from += slice.count
                        let got = await fanOut(slice, limit: Self.mailboxKeyFetchConcurrency) { key -> (Data?, Bool) in
                            if claims.has(cid, key) { return (nil, true) }
                            if case .success(let data?) = await httpGet(base, token, key, counted: true) {
                                claims.add(cid, key)
                                return (data, true)
                            }
                            return (nil, false)
                        }
                        for (i, r) in got.enumerated() {
                            if let data = r.0 { out.append((cid, slice[i], data)) }
                            if !r.1 { allFetched = false }
                        }
                        if from < fresh.count, !out.isEmpty {
                            await deliver(out)
                            out = []
                        }
                    }
                    // Commit the digest ONLY when this listing is fully drained — a 204
                    // next poll must never hide keys we still owe a GET.
                    if allFetched, deferred == 0, let d = r.digest, !d.isEmpty {
                        mailboxListDigests[digestKey] = d
                        if mailboxListDigests.count > 500 { mailboxListDigests.removeAll() }
                    }
                case .failure(is RelayForbidden):
                    noteRefused(node, "mailbox list")
                    // Reachable enough to refuse — not a dead endpoint. Its other URLs and the
                    // iroh LIST sit behind the same membership gate: don't ask again this pass.
                    RelayHealth.shared.recordSuccess(node)
                    refused = true
                case .failure:
                    markHttpUrlBad(base)
                }
                if listedViaHttp || refused { break }
            }
            if listedViaHttp || refused { return out }
        }
        guard let c = await RelayClients.client(node) else { return out }
        // list() now throws so a dead iroh dial isn't read as an empty mailbox;
        // a failure means this relay gave us nothing — try the next one.
        guard let keys = try? await c.list(prefix: prefix) else { return out }
        RelayHealth.shared.recordSuccess(node)
        RelayMailboxStore.shared.markSeen(node)
        // We reached this relay over iroh but hold no usable HTTP interface for it —
        // exactly the state a restarted CLI relay (rotated free-tunnel URL) leaves every
        // client in, where mailbox flows and MEDIA silently dies (the blob dial drops
        // cross-NAT). Fetch its self-published interface and adopt + re-announce.
        FeedStore.shared.refreshRelayInterfaceIfNeeded(node)
        // Same shape as the HTTP path: skip unclaimed live-call frames + other ids'
        // hello slots, control first, cap.
        // Off-main for the same reason as the HTTP path above: string work over every
        // listed key, on the main actor, on every poll.
        let fresh = await Task.detached(priority: .utility) { () -> [String] in
            var f = keys.filter {
                !seenContains($0) && !$0.contains("/__live__/")
                    && helloKeyClaimable($0, myIds: myHelloIds)
            }
            f.sort { controlKeyRank($0) < controlKeyRank($1) }
            return f
        }.value
        noteBacklog(node, cid, keys: keys.count, fresh: min(fresh.count, mailboxFetchCap),
                    deferred: max(0, fresh.count - mailboxFetchCap))
        let batch = Array(fresh.prefix(mailboxFetchCap))
        let got = await fanOut(batch, limit: Self.mailboxKeyFetchConcurrency) { key -> Data? in
            if claims.has(cid, key) { return nil }
            guard let data = await c.get(key: key) else { return nil }
            claims.add(cid, key)
            return data
        }
        for (i, data) in got.enumerated() {
            if let data { out.append((cid, batch[i], data)) }
        }
        return out
    }

    /// A circle with no relay: the S3 / pre-signed pool path (unchanged, one unit per circle).
    private static func pollMailboxNonRelay(cid: String) async -> [(String, String, Data)] {
        var out: [(String, String, Data)] = []
        let prefix = "haven/mailbox/\(cid)/"
        if PresignStore.shared.hasPool(cid) && !isOwner(cid) {
            // Member: LIST + GET via the pre-signed pool URLs (no credentials).
            if let listURL = await PresignStore.shared.listURL(cid), let xml = await S3Client.getURL(listURL) {
                for key in S3Client.parseListKeys(xml) where !seenContains(key) {
                    if let g = await PresignStore.shared.getURL(circleId: cid, key: key), let data = await S3Client.getURL(g) {
                        out.append((cid, key, data))
                    }
                }
            }
        } else if let s3 = isOwner(cid) ? ownerS3() : mailboxClient(), let s3keys = try? await s3.listKeys(prefix: prefix) {
            for key in s3keys where !seenContains(key) {
                if let data = try? await s3.getObject(key: key) { out.append((cid, key, data)) }
            }
        }
        return out
    }

    /// Bounded concurrent map, results in input order — see `BoundedFanOut.run`.
    static func fanOut<I: Sendable, T: Sendable>(_ items: [I], limit: Int,
                                                 _ op: @escaping @Sendable @MainActor (I) async -> T) async -> [T] {
        await BoundedFanOut.run(items, limit: limit, op)
    }
}

/// One unit of a concurrent mailbox pass: a circle and one of its relays (nil = S3 / pool path).
struct MailboxPollUnit: Sendable {
    let cid: String
    let node: String?
}

/// Keys already brought in by ANY unit of the current pass, so a key mirrored on several relays is
/// GET once rather than once per relay. Recorded only AFTER the bytes are in hand — a failed GET
/// never suppresses a sibling relay's attempt. Pass-scoped (never persisted): this is not the
/// seen-set, and it marks nothing seen.
@MainActor
final class MailboxPassClaims {
    private var keys = Set<String>()
    func has(_ cid: String, _ key: String) -> Bool { keys.contains(key) }
    func add(_ cid: String, _ key: String) { keys.insert(key) }
}

// MARK: - Push hints (app-group hand-off from the NSE/push worker)

/// One hint the push pipeline wrote for the app: which circle (`c`), the exact mailbox key the
/// push announced (`mk`), media refs to prefetch (`mr`), and the post to deep-link (`p`).
struct SharedPushHint: Decodable {
    let c: String
    let mk: String?
    let mr: [String]?
    let p: String?
}

/// Reader for the app-group push-hint drop (`haven.push.hints.v1`): the NSE appends hints as it
/// processes pushes; the app drains them on foreground/push and turns each into a targeted mailbox
/// GET + media prefetch — closing the "banner arrived before the content was fetchable" gap.
/// Tolerant of the key not existing yet (older NSE builds simply never write it).
enum SharedPushHints {
    static let key = "haven.push.hints.v1"

    @MainActor static func drain() -> [SharedPushHint] {
        guard let d = UserDefaults(suiteName: SharedNotificationPrivacy.appGroup) else { return [] }
        let raw: Data?
        if let data = d.data(forKey: key) { raw = data }
        else if let s = d.string(forKey: key) { raw = Data(s.utf8) }
        else { raw = nil }
        guard let raw, !raw.isEmpty else { return [] }
        d.removeObject(forKey: key)
        guard let hints = try? JSONDecoder().decode([SharedPushHint].self, from: raw) else { return [] }
        return hints.filter { !$0.c.isEmpty }
    }
}

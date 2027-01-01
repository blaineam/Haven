import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Makes sure a post/message you authored reaches the shared mailbox even if you background
/// the app mid-upload. Authored events are enqueued to a persisted queue and flushed under a
/// UIKit background-task assertion (so iOS grants extra time to finish on the way out); anything
/// that still doesn't make it is retried on the next launch / background refresh. Uploads are
/// idempotent (content-addressed mailbox keys), so retries are always safe.
@MainActor
final class BackgroundUploader: ObservableObject {
    static let shared = BackgroundUploader()

    /// `maintenance` = not something the user authored (an epoch head re-published on launch). Still
    /// uploaded, never counted in `progress`. Optional so a queue persisted by an older build decodes.
    fileprivate struct Pending: Codable, Sendable {
        let circleId: String; let env: Data; var maintenance: Bool? = nil
        var id = UUID()
        private enum CodingKeys: String, CodingKey { case circleId, env, maintenance }
        var isUser: Bool { maintenance != true }
    }
    private let key = "haven.pendingUploads"
    private let maxQueued = 200
    private var queue: [Pending]
    private var flushing = false
    private var savePending = false
    /// Re-arm state. Two bugs lived here (field-reported as "my posts/reactions don't reach
    /// anyone until I relaunch the app"): (1) `enqueue` during an in-flight flush bounced off the
    /// `flushing` guard, so anything authored inside another upload's network round-trip — every
    /// reaction burst — sat queued with NOTHING scheduled to send it; (2) a failed upload had no
    /// retry timer at all, so one relay hiccup stranded the event until the next launch /
    /// scene-phase / BGRefresh trigger. Now every pass that ends with work left (or work that
    /// arrived mid-pass) schedules the next pass itself, with capped backoff. Uploads are
    /// idempotent (content-addressed keys), so the worst a retry can do is a no-op.
    private var retryTask: Task<Void, Never>?
    private var backoffSecs: UInt64 = 3
    private let backoffCapSecs: UInt64 = 120
    /// One worker for each circle with something queued, while a pass runs: a circle whose relay is away must not hold up
    /// what was just posted to another one.
    private var workers: [String: Task<Void, Never>] = [:]
    /// What the running pass has tried.
    private var tried = Set<UUID>()
    private var outOfTime = false
    private var lastWritten = Date.distantPast
    private var mayGoOn: Bool { !outOfTime || BackgroundPosting.shared.continued }

    /// What the composer's sync pill reads (see `SyncBadgeState`). Published only when it changes, and
    /// only the pill observes this object — never the feed.
    @Published private(set) var progress = UploadProgress()
    private var passTotal: [String: Int] = [:]
    private var passDone: [String: Int] = [:]
    /// Circles with an item the last pass could not deliver; a backoff timer owns the next attempt.
    private var lastPassFailed: Set<String> = []

    private func publishProgress() {
        var p = UploadProgress()
        for item in queue where item.isUser { p.pendingByCircle[item.circleId, default: 0] += 1 }
        p.flushing = flushing
        p.flushTotalByCircle = flushing ? passTotal : [:]
        p.flushDoneByCircle = flushing ? passDone : [:]
        // Stays set through the retry pass itself: flipping to "Sending 0 of 1" for every attempt and
        // back to "Retrying" between them read as noise. A pass that lands everything clears it.
        p.retryingCircles = lastPassFailed.intersection(p.pendingByCircle.keys).union(authoredMediaRetrying)
        p.mediaPendingByCircle = authoredMediaPending
        p.mediaTotalByCircle = authoredMediaTotal
        p.troubles = authoredMediaTroubles
        if p != progress { progress = p }
    }
    /// Fresh-post media still headed for a relay, per circle — reported by `MediaBackupQueue`, which
    /// owns those uploads; folded in here so the pill has ONE source of truth.
    private var authoredMediaPending: [String: Int] = [:]
    private var authoredMediaTotal: [String: Int] = [:]
    /// Circles whose fresh media waits because no relay answers.
    private var authoredMediaRetrying: Set<String> = []
    private var authoredMediaTroubles: [String: UploadTrouble] = [:]
    func setAuthoredMediaPending(_ byCircle: [String: Int], totals: [String: Int] = [:], retrying: Set<String> = [],
                                 troubles: [String: UploadTrouble] = [:]) {
        guard byCircle != authoredMediaPending || totals != authoredMediaTotal || retrying != authoredMediaRetrying
            || troubles != authoredMediaTroubles else { return }
        authoredMediaTroubles = troubles
        authoredMediaPending = byCircle
        authoredMediaTotal = totals
        authoredMediaRetrying = retrying
        publishProgress()
    }

    private init() {
        if Self.qaSimulated {
            queue = []   // scripted UI-test runs start clean and never touch the real persisted queue
        } else if let list = UploadQueuePersister.load() {
            queue = list
        } else if let data = UserDefaults.standard.data(forKey: key),
                  let list = try? JSONDecoder().decode([Pending].self, from: data) {
            // Legacy location (pre-file-store): adopt once, then evict below.
            queue = list
        } else {
            queue = []
        }
        // One-time eviction of the legacy prefs blob, off-main: cfprefsd loads the
        // WHOLE plist into every process at launch, so a fat stale queue taxed each
        // start even after migration — and removeObject is itself a sync XPC.
        let legacyKey = key
        DispatchQueue.global(qos: .utility).async {
            UserDefaults.standard.removeObject(forKey: legacyKey)
        }
        if !queue.isEmpty { save() }   // seed the file so the next launch skips legacy
        publishProgress()   // a restored queue is real pending work — the pill says so from launch
    }

    /// Whether any authored event for this circle is still waiting to reach the relay mailbox (drives
    /// the post sync-status light: pending = "syncing", empty = "in the relay").
    func hasPending(circleId: String) -> Bool { queue.contains { $0.circleId == circleId } }

    /// Is ANY authored event still waiting for a mailbox, in any circle? This is one of the few
    /// honest reasons to ask iOS for another background wake — see
    /// `NotificationManager.scheduleRefresh`.
    var hasAnyPending: Bool { !queue.isEmpty }

    /// Is an upload flush ACTIVELY running right now? The sync-status light shows "Syncing…" off this
    /// (a transient, real upload) rather than off `hasPending` (a queue that may be stuck/unreachable and
    /// would otherwise pin the badge to yellow forever — the post already went directly to online members,
    /// and the relay copy is best-effort + retried silently).
    var isFlushing: Bool { flushing }

    /// Queue an authored event for mailbox upload and kick off a flush. `maintenance` marks upkeep the
    /// user didn't author (epoch heads) so it never shows as "Syncing" in the composer.
    func enqueue(circleId: String, env: Data, maintenance: Bool = false) {
        // The epoch head rides along with every event and stays the same for days: while no relay answers, a
        // copy per event would fill the queue and push out what the person wrote.
        guard !queue.contains(where: { $0.circleId == circleId && $0.env == env }) else {
            if !flushing { Task { await flush() } }
            return
        }
        queue.append(Pending(circleId: circleId, env: env, maintenance: maintenance ? true : nil))
        if queue.count > maxQueued { queue.removeFirst(queue.count - maxQueued) }
        save()
        backoffSecs = 3   // fresh user action: retry eagerly again even if we'd backed off
        if !maintenance { lastWritten = Date() }
        if flushing {
            // The running pass takes it along: the guard would eat another flush.
            if !maintenance { passTotal[circleId, default: 0] += 1 }
            publishProgress()
            work(circleId)
        } else {
            publishProgress()
            Task { await flush() }
        }
    }

    /// Schedule the next flush attempt. One timer at a time — a newer schedule replaces the old.
    private func scheduleRetry(after secs: UInt64) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: secs * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    /// Upload everything still pending, holding a background-task assertion so it can finish
    /// after the app leaves the foreground. Items that fail stay queued for the next attempt.
    func flush() async {
        // HAVEN_NO_NET: authoring still queues (and the queue is persisted, so nothing is lost —
        // a later online run delivers it), but a flush that cannot reach a relay would just
        // re-arm `scheduleRetry` every few seconds for the length of a UI-test run.
        guard !HavenNet.httpOffline || Self.qaSimulated else { return }
        guard !flushing, !queue.isEmpty else { return }
        flushing = true
        passTotal = [:]; passDone = [:]; tried = []; outOfTime = false
        for item in queue where item.isUser { passTotal[item.circleId, default: 0] += 1 }
        publishProgress()
        defer {
            flushing = false
            passTotal = [:]; passDone = [:]; tried = []
            publishProgress()
        }

        // iOS suspends the app shortly after backgrounding; a background-task assertion keeps the
        // upload alive long enough to finish. macOS apps aren't suspended this way — no-op there.
        // Expiration handler is mandatory: a hung relay PUT must not pin the process (and the
        // battery meter) until the system force-kills us.
        #if canImport(UIKit)
        var bgId: UIBackgroundTaskIdentifier = .invalid
        bgId = UIApplication.shared.beginBackgroundTask(withName: "haven.upload") {
            let id = bgId
            bgId = .invalid
            // System revoked our time: what is left stays queued for the next wake.
            MainActor.assumeIsolated { BackgroundUploader.shared.outOfTime = true }
            if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
        }
        if bgId == .invalid { outOfTime = true }
        defer {
            let id = bgId
            bgId = .invalid
            if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
        }
        #endif

        for circle in Set(queue.map(\.circleId)) { work(circle) }
        // Something posted meanwhile may start one more.
        while let w = workers.values.first { await w.value }
        save()

        // Re-arm. This is what turns one-shot best-effort into "keeps trying until it's in the relay": failures go
        // again on capped backoff.
        lastPassFailed = Set(queue.filter(\.isUser).map(\.circleId))
        if queue.isEmpty {
            backoffSecs = 3
            retryTask?.cancel(); retryTask = nil
        } else if RelayEnrollment.anyPending() {
            // A friend-invite relay is still pending enrollment (403 until the inviter enrolls us):
            // retry on the short FLAT gap, and don't grow the backoff over an expected refusal.
            let gap = PendingEnrollment.retryGapMs / 1000
            HavenLog.sync("uploader: \(queue.count) event(s) pending enrollment — retrying in \(gap)s")
            scheduleRetry(after: gap)
        } else {
            HavenLog.sync("uploader: \(queue.count) event(s) still pending — retrying in \(backoffSecs)s")
            scheduleRetry(after: backoffSecs)
            // What someone has just written never waits long for its next try: at 3, 6, 12, 24 and 48 seconds, a relay that
            // was back after a minute had it after a minute and a half.
            let recent = !lastPassFailed.isEmpty && Date().timeIntervalSince(lastWritten) < 600
            backoffSecs = recent ? min(backoffSecs * 3 / 2, QuickSend.retryCapSecs) : min(backoffSecs * 2, backoffCapSecs)
        }
    }

    /// Send what is queued for one circle, in order, until all of it has been tried.
    private func work(_ circle: String) {
        guard workers[circle] == nil else { return }
        workers[circle] = Task { @MainActor in
            defer { workers[circle] = nil }
            while mayGoOn, let item = queue.first(where: { $0.circleId == circle && !tried.contains($0.id) }) {
                tried.insert(item.id)
                let begun = Date()
                // The keys that go ahead of a post are as urgent as the post: friends can't open it without them.
                let now = queue.contains { $0.circleId == circle && $0.isUser }
                let ok = Self.qaSimulated ? await Self.qaUpload()
                    : await SharedStore.uploadEvent(circleId: circle, env: item.env, now: now)
                if ok {
                    queue.removeAll { $0.id == item.id }
                    save()
                    if item.isUser { passDone[circle, default: 0] += 1 }
                    publishProgress()
                } else if Date().timeIntervalSince(begun) > 5 {
                    break   // nothing answers: each of the others would wait as long to learn the same
                }
            }
        }
    }

    // MARK: - UI-test hook

    /// `HAVEN_QA_UPLOADS` (DEBUG + HAVEN_DEMO only): drive the REAL queue / progress / backoff machine
    /// with scripted outcomes instead of a relay, so HavenUITests can assert the sync pill.
    ///   ok   — every upload lands after ~2.5s (slow enough for a UI test to watch it)
    ///   fail — every upload fails (the pass ends in backoff → "Retrying")
    static var qaSimulated: Bool {
        #if DEBUG
        return DemoEnv.isDemo && qaUploadMode != nil
        #else
        return false
        #endif
    }
    private static let qaUploadMode = ProcessInfo.processInfo.environment["HAVEN_QA_UPLOADS"]
    private static func qaUpload() async -> Bool {
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        return qaUploadMode == "ok"
    }

    /// Persist the queue — debounced, encoded and written OFF the main actor.
    ///
    /// This used to be `UserDefaults.standard.set(encode(queue))` inline: writing a
    /// queue of full sealed envelopes through cfprefsd is a SYNCHRONOUS XPC round
    /// trip plus an O(queue) encode, all on the main actor, on EVERY enqueue and
    /// every flush. The stall detector caught launch's first enqueue blocking main
    /// for 0.65s inside CFPreferencesSetAppValue — one visible slice of the
    /// "freezes right after foregrounding" report. A reaction burst re-paid it per
    /// tap. The 100ms coalesce window is the only loss risk on a hard kill, and the
    /// queue is best-effort + idempotent by design (content-addressed keys, and the
    /// post already reached online members directly).
    private func save() {
        guard !savePending, !Self.qaSimulated else { return }
        savePending = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let self else { return }
            self.savePending = false
            let snapshot = self.queue
            await UploadQueuePersister.shared.persist(snapshot)
        }
    }
}

/// Serializes pending-upload persistence off the main actor (same shape as
/// `StatePersister`): one write at a time, in order, so an older snapshot can never
/// land after a newer one. The file replaces the legacy UserDefaults blob — sealed
/// envelopes stay protected at rest, readable after first unlock so the
/// background-task flush on the way out can still append.
private actor UploadQueuePersister {
    static let shared = UploadQueuePersister()

    fileprivate static let url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("haven-pending-uploads.json")
    }()

    /// Synchronous load for `BackgroundUploader.init` — a small local file read
    /// (envelopes are KB-scale; media rides the media store, never this queue),
    /// with none of the cfprefsd XPC the legacy path paid.
    fileprivate static func load() -> [BackgroundUploader.Pending]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([BackgroundUploader.Pending].self, from: data)
    }

    fileprivate func persist(_ list: [BackgroundUploader.Pending]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: Self.url,
                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

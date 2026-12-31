import Foundation
#if os(iOS)
import BackgroundTasks
import UIKit
#endif

/// Lets a post finish after its author has left Haven.
///
/// iOS 26 and later: tapping Post starts a "continued processing" task. iOS then lets Haven go on compressing and
/// sending with the app closed to the background, and shows how far it is, with a button to stop it. It must be asked for
/// from the foreground, by something the person did, so it is asked for at the tap and not on the way out.
///
/// Before iOS 26, and whenever iOS declines: the half minute every app gets on being left. What is not done by then stays
/// where it is (`PostOutbox`, `MediaBackupQueue`) and goes on when iOS next gives Haven a moment, or it is opened.
///
/// On a Mac nothing here applies: apps there are not suspended.
@MainActor
final class BackgroundPosting: ObservableObject {
    static let shared = BackgroundPosting()

    /// iOS is keeping the job going whether or not Haven is on screen.
    @Published private(set) var continued = false
    private var extraTime = false
    private var windows = 0
    private var refused = false
    /// Times compressing off screen was turned down or cut short. Only grows; like leaving the app, it says nothing about
    /// the video.
    private(set) var turnedDown = 0
    /// Something was taken back since the last tap on Post: a job that ends now has not sent anything.
    private var takenBack = false
    private var strikes = 0
    private var could = true

    #if DEBUG
    /// Hosted tests: as if Haven were off screen on a phone.
    var testRights: PostingRights? { didSet { if testRights?.open ?? true { refused = false; strikes = 0 }; changed() } }
    #endif

    var rights: PostingRights {
        #if DEBUG
        if var t = testRights { t.refused = t.refused || refused; return t }
        #endif
        #if os(iOS)
        return PostingRights(open: UIApplication.shared.applicationState != .background, continued: continued,
                             extraTime: extraTime || windows > 0, refused: refused)
        #else
        return PostingRights()
        #endif
    }

    /// May a loop that sends what was posted go on?
    var mayWork: Bool { rights.mayWork }

    /// May it even wait for something, like a relay to answer again? (Not in a window of seconds.)
    var mayStay: Bool { rights.open || rights.continued }

    // MARK: waiting for a moment to compress

    private var waiting: [CheckedContinuation<Void, Never>] = []
    func untilMayEncode() async {
        while rights.encoding == nil { await withCheckedContinuation { waiting.append($0) } }
    }
    /// A video could not be compressed off screen although it was allowed. Twice: iOS keeps the encoder from us. Wait for
    /// the app to be opened instead of asking again and again.
    func encodingRefused() {
        guard !rights.open else { return }
        turnedDown += 1
        strikes += 1
        guard strikes > 1 else { return }
        refused = true
        HavenLog.sync("posting: iOS would not compress off screen, going on when Haven is open")
        changed()
    }
    private func changed() {
        let may = rights.encoding != nil
        VideoEncoder.stopDirect.set(!may)
        if could, !may { turnedDown += 1 }
        could = may
        guard may else { return }
        let all = waiting
        waiting = []
        all.forEach { $0.resume() }
    }

    // MARK: life of the app

    private var watching = false
    /// Once, at launch.
    func start() {
        guard !watching else { return }
        watching = true
        #if os(iOS)
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { BackgroundPosting.shared.goneOffScreen() }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { BackgroundPosting.shared.opened() }
        }
        // iOS takes a request only from an app on screen, so it is asked again while there still is one: when Haven is
        // opened with something unfinished, also after a relaunch, and once more on the way out.
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { BackgroundPosting.shared.askAgain() } }
        }
        #endif
    }
    func opened() {
        refused = false; strikes = 0
        // What stopped while Haven was away is given up within two seconds and taken up again from the last finished part.
        EncodeWatch.opened()
        changed()
        PostOutbox.shared.resume()
        MediaBackupQueue.shared.finishFresh()
    }

    /// Something the person posted is unfinished, and iOS is not keeping it going (any more): the job it ended, or that
    /// ended with the app, is not the end of their post. It goes on with what they asked for, never with anything else.
    var wantsMoreTime: Bool {
        let l = left()
        return l.preparing > 0 || l.files > 0
    }
    func askAgain() {
        guard !continued, rights.open, wantsMoreTime else { return }
        #if DEBUG
        testAsked += 1
        #endif
        #if os(iOS)
        if #available(iOS 26.0, *) { ask() }
        #endif
    }
    #if DEBUG
    private(set) var testAsked = 0
    /// Hosted tests: what the ring and the line under it say after another `seconds`.
    func testLook(after seconds: Double, new: Bool = false) -> (shown: Double, waits: Bool) {
        if new { meter = PostingMeter(); hadVideos = false; moved = Date(); _ = MediaBackupQueue.shared.freshBytes(anew: true) }
        lastTick = Date().addingTimeInterval(-seconds)
        _ = tick()
        return (meter.shown, waitsForConnection)
    }
    #endif

    /// Its author took something back. A job with nothing left to do ends now, and doesn't say that it sent something.
    func tookBack() {
        let l = left()
        guard l.preparing == 0, l.files == 0 else { return }   // another post is still on its way
        takenBack = true
        quiet = max(quiet, 2)
    }

    /// A window iOS opened by itself (background refresh or processing): work until `body` returns.
    func inWindow(_ body: () async -> Void) async {
        windows += 1
        lastNews = Date()
        changed()
        await body()
        windows -= 1
        changed()
    }

    #if os(iOS)
    // MARK: the half minute

    private var assertion = UIBackgroundTaskIdentifier.invalid
    private var busy: Bool { MediaProcessing.shared.isBusy || PostOutbox.shared.posts.contains { $0.hold == nil } }

    /// Uploads hold assertions of their own; this one is for what still has to be made ready.
    private func goneOffScreen() {
        changed()
        guard busy, !continued, assertion == .invalid else { return }
        extraTime = true
        assertion = UIApplication.shared.beginBackgroundTask(withName: "haven.posting") {
            MainActor.assumeIsolated { BackgroundPosting.shared.endExtraTime() }
        }
        guard assertion != .invalid else { extraTime = false; changed(); return }
        changed()
        Task { @MainActor in
            // No longer than there is something to do.
            while assertion != .invalid {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if !busy || rights.open || continued || (refused && PostOutbox.shared.posts.allSatisfy { !$0.ready }) { endExtraTime() }
            }
        }
    }
    private func endExtraTime() {
        let id = assertion
        assertion = .invalid
        extraTime = false
        changed()
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }
    #endif

    // MARK: the job iOS keeps going

    private var meter = PostingMeter()
    private var hadVideos = false
    private var lastTick = Date()
    private var lastNews = Date()
    private var lastSeen: [Int] = []
    private var quiet = 0
    /// A request is with iOS, or its job is running. A second post joins the first one's job.
    private var asked = false

    /// Someone tapped Post, or Send, on this. A photo is through in the half minute every app gets; a video, or
    /// something that is not ready yet, is worth iOS's own progress display.
    func posted(_ media: [String]) {
        #if os(iOS)
        takenBack = false
        guard media.contains(where: { PendingAttachment.isPending($0) || MediaKind(ref: $0) == .video }) else { return }
        if #available(iOS 26.0, *) { ask() }
        #endif
    }

    /// What is left of everything posted from here, in circles that have somewhere to send it. (Without a relay a post
    /// waits for a friend to be there, and iOS would not keep an app going for that.)
    func left(now: Date = Date()) -> PostingEnd.Left {
        let p = BackgroundUploader.shared.progress, box = PostOutbox.shared.posts
        func count(_ d: [String: Int]) -> Int { d.reduce(0) { $0 + (SharedStore.hasMailbox($1.key) ? $1.value : 0) } }
        let files = count(p.mediaPendingByCircle), events = count(p.pendingByCircle)
        let preparing = box.filter { $0.hold == nil }.count
        // Anything that moved counts as news; so does a try that has not failed yet.
        let seen = [files, events, preparing, Int(MediaProcessing.shared.videos.fraction * 1000), Int(sending.sent * 1000)]
        if seen != lastSeen || !p.backingOff { lastSeen = seen; lastNews = now }
        // Off screen, and iOS keeps the encoder from us: nothing gets smaller until Haven is opened.
        let stuck = preparing > 0 && rights.encoding == nil && !box.contains { $0.hold == nil && $0.waiting == 0 }
        return .init(preparing: preparing, held: box.count - preparing, files: files, events: events, stuck: stuck,
                     silentFor: now.timeIntervalSince(lastNews))
    }

    /// How much of the uploads is through, and will be once the piece under way is.
    private var sending: (sent: Double, next: Double) {
        let queue = MediaBackupQueue.shared, b = queue.freshBytes()
        guard let ref = queue.freshUploading else { return PostingMeter.sending(left: b.left, total: b.total) }
        let s = MediaUploadProgress.shared.state(ref)
        return PostingMeter.sending(left: b.left, total: b.total, file: queue.bytes(of: ref), done: s?.fraction ?? 0,
                                    part: s.map { Double($0.part) / Double(max(1, $0.bytes)) } ?? 1, pulse: UploadPulse.fraction(of: ref))
    }
    /// When a bit of anything last got anywhere.
    private var moved = Date(), movedTo = -1.0
    private var waitsForConnection: Bool {
        PostingEnd.waitsForConnection(preparing: PostOutbox.shared.posts.contains { $0.hold == nil && $0.waiting > 0 },
                                      still: Date().timeIntervalSince(moved), retrying: BackgroundUploader.shared.progress.backingOff)
    }

    private func tick() -> PostingEnd {
        let now = Date(), videos = MediaProcessing.shared.videos
        let preparing = PostOutbox.shared.posts.contains { $0.hold == nil && $0.waiting > 0 } ? videos.fraction : nil
        if preparing != nil { hadVideos = true }
        let s = sending, all = s.sent + (preparing ?? 0) + Double(PostOutbox.shared.posts.count)
        if all != movedTo { movedTo = all; moved = now }
        meter.update(preparing: preparing, hadVideos: hadVideos, sent: s.sent, next: s.next, seconds: now.timeIntervalSince(lastTick))
        lastTick = now
        return PostingEnd.now(left(now: now), open: rights.open)
    }

    #if os(iOS)
    @available(iOS 26.0, *)
    private func ask() {
        if asked {
            // Running, or waiting its turn. One that iOS never started, or someone removed, must not stand in the way.
            guard !continued, Date().timeIntervalSince(askedAt) > 60 else { return }
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: askedId)
        }
        asked = true
        askedAt = Date()
        // One of `com.blaineam.kith.posting.*` in Info.plist. A name can be registered once per launch.
        let id = (Bundle.main.bundleIdentifier ?? "com.blaineam.kith") + ".posting." + UUID().uuidString
        askedId = id
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
            nonisolated(unsafe) let task = task
            MainActor.assumeIsolated {
                guard let job = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
                BackgroundPosting.shared.run(job)
            }
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: Self.title, subtitle: subtitle(.goOn))
        // The graphics chip is not asked for: no iPhone gives it to an app off screen, and nothing here needs it.
        // Busy with other apps' jobs: ours waits its turn rather than being dropped.
        request.strategy = .queue
        do {
            guard registered else { throw CocoaError(.featureUnsupported) }
            try BGTaskScheduler.shared.submit(request)
        } catch {
            asked = false
            HavenLog.sync("posting: iOS declined to keep it going off screen (\(error.localizedDescription))")
        }
    }
    private var askedId = "", askedAt = Date.distantPast
    /// Which job is the one under way; what an earlier one still says counts for nothing.
    private var jobs = 0

    @available(iOS 26.0, *)
    private func run(_ job: BGContinuedProcessingTask) {
        guard !continued else { job.setTaskCompleted(success: true); return }   // one job sees everything through
        continued = true
        jobs += 1
        let mine = jobs
        meter = PostingMeter(); hadVideos = false; lastTick = Date(); lastNews = lastTick; moved = lastTick; quiet = 0
        _ = MediaBackupQueue.shared.freshBytes(anew: true)
        job.progress.totalUnitCount = PostingMeter.units
        nonisolated(unsafe) let task = job
        // The person pressed Stop, or iOS needs the phone for something else. Both leave everything where it is.
        job.expirationHandler = {
            DispatchQueue.main.async { MainActor.assumeIsolated { BackgroundPosting.shared.finish(task, mine, success: false, "stopped by iOS or the person") } }
        }
        changed()
        PostOutbox.shared.resume()
        Task { @MainActor in
            var said = ""
            while continued, jobs == mine {
                let end = tick()
                task.progress.completedUnitCount = max(task.progress.completedUnitCount, meter.completed)
                let line = subtitle(end)
                if line != said { said = line; task.updateTitle(Self.title, subtitle: line) }
                // Between one step and the next there is a moment with nothing queued.
                quiet = end == .goOn ? 0 : quiet + 1
                if quiet >= 3 {
                    if end == .done { task.progress.completedUnitCount = PostingMeter.units }
                    finish(task, mine, success: end == .done, "\(end)")
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    @available(iOS 26.0, *)
    private func finish(_ job: BGContinuedProcessingTask, _ number: Int, success: Bool, _ why: String) {
        // A job is told that it is over once. A second time, by the one before it, iOS ends the app.
        guard continued, jobs == number else { return }
        continued = false; asked = false
        changed()
        HavenLog.sync("posting: off-screen job over (\(why))")
        if !success { tellAuthor() }
        job.setTaskCompleted(success: success)
        if !success { NotificationManager.shared.scheduleRefresh(); NotificationManager.shared.scheduleFinishPosts() }
    }

    /// iOS only says that something failed, whether the connection was gone too long or it wanted the phone for something
    /// else. Nothing is lost: it goes on, and that has to be said.
    private func tellAuthor() {
        let l = left()
        guard !rights.open, l.preparing + l.files + l.events > 0 else { return }
        NotificationManager.shared.notify(title: l.stuck ? String(localized: "Your post is waiting for you") : String(localized: "Your post isn't out yet"),
                                          body: l.stuck ? String(localized: "Open Haven to finish it")
                                              : String(localized: "It goes on by itself as soon as it can, and right away when you open Haven."),
                                          dedupeKey: "posting.\(askedId)")
    }

    private static var title: String { String(localized: "Sending your post") }
    private func subtitle(_ end: PostingEnd) -> String {
        switch end {
        case .done: return takenBack ? String(localized: "Post discarded") : String(localized: "Sent")
        case .needsAuthor: return String(localized: "Open Haven to finish it")
        case .nobodyThere: return String(localized: "No relay answers right now. It goes out as soon as one does.")
        case .goOn:
            let v = MediaProcessing.shared.videos
            if v.busy, v.total > 1 { return String(localized: "Making video \(v.position) of \(v.total) smaller") }
            if v.busy { return String(localized: "Making your video smaller") }
            return waitsForConnection ? String(localized: "Waiting for a connection") : String(localized: "Uploading")
        }
    }
    #endif
}

/// How much of the piece being uploaded has left the phone. Pieces are 8 MB: over a slow connection that is a minute in
/// which nothing else moves.
final class UploadPulse: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var latest: (key: String, fraction: Double) = ("", 0)
    private let key: String
    init(key: String) {
        self.key = key
        super.init()
        Self.set(key, 0)
    }
    private static func set(_ key: String, _ f: Double) { lock.lock(); latest = (key, f); lock.unlock() }
    static func fraction(of ref: String) -> Double {
        lock.lock(); defer { lock.unlock() }
        return latest.key.contains(ref) ? latest.fraction : 0
    }
    /// Bytes of the request for `key` that got away. nil when it was not followed.
    static func sent(_ key: String, of bytes: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return latest.key == key ? Int(latest.fraction * Double(bytes)) : nil
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        // Handed to the system is not yet received by the relay: the last bit is the relay's to give.
        Self.set(key, min(0.95, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }
}

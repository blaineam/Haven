import AVFoundation
import Foundation

/// Plays a video while the rest of it is still loading.
///
/// A sealed file proves itself only once it is complete, so its beginning may not be shown just because it decrypts. The
/// signed post lists the hash of each piece (`mediaPiecesEntry`), the core hands out a piece only when it matches, and
/// only those pieces reach the player (`core/haven-p2p/src/mediastream.rs`). The download itself is the ordinary one: it
/// ends, is opened, checked and kept exactly as before. This only reads along.
@MainActor
final class VideoStreams {
    static let shared = VideoStreams()

    /// A download this can read along with.
    private final class Download {
        let part: URL, seal: String
        /// The end of the sealed file, where its key is wrapped.
        let tail: @MainActor () async -> Data?
        var here: Int64 = 0
        /// Kept open: the finished download is opened and deleted while the last pieces are still being read.
        var file: FileHandle?
        var pieces: MediaStreamFfi?
        var gaveUp = false, tries = 0
        init(part: URL, seal: String, tail: @escaping @MainActor () async -> Data?) { self.part = part; self.seal = seal; self.tail = tail }
    }
    /// What the signed posts on screen say about their videos' pieces, by video.
    private var entries: [String: String] = [:]
    private var downloads: [String: Download] = [:]
    private var videos: [String: StreamedVideo] = [:]
    private var reading = Set<String>()

    /// `ref` is on screen and not here yet: this post may say how to play it early.
    func watch(_ ref: String, in media: [String]) {
        guard entries[ref] == nil, let entry = MediaVariants.pieces(for: ref, in: media) else { return }
        if entries.count > 200 { entries.removeAll() }
        entries[ref] = entry
        read(ref)
    }

    /// So many bytes of `ref`'s sealed file are on disk, in order. `seal` names the sealed file they belong to.
    func arrived(_ ref: String, _ bytes: Int64, part: URL, seal: String, tail: @escaping @MainActor () async -> Data?) {
        if downloads[ref]?.seal != seal { downloads[ref] = Download(part: part, seal: seal, tail: tail) }
        downloads[ref]?.here = max(bytes, downloads[ref]?.here ?? 0)
        read(ref)
    }
    /// The download begins again from nothing, in a new file.
    func restarted(_ ref: String) { downloads[ref] = nil }
    /// What came of an unfinished window was dropped: only the first `bytes` are still there.
    func cut(_ ref: String, to bytes: Int64) { downloads[ref]?.here = bytes }

    /// The download ended. Someone may be watching what came so far: that player is given the rest, if this was the rest.
    func ended(_ ref: String, whole: Bool) {
        guard whole else { return }
        entries[ref] = nil
        guard let d = downloads[ref] else { return }
        func done() { downloads[ref] = nil; videos[ref]?.stop(); videos[ref] = nil }
        guard d.pieces != nil, !d.gaveUp else { return done() }
        Task {   // `follow` hands on the last pieces; should it not, whoever is watching goes on with the file
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            if downloads[ref] === d { done(); MediaArrivals.shared.note(ref) }
        }
    }

    /// The video as far as it is here, once it can start. The player waits by itself for what is still coming.
    func video(_ ref: String) -> StreamedVideo? { videos[ref].flatMap { $0.canStart ? $0 : nil } }

    private func read(_ ref: String) {
        guard let d = downloads[ref], !d.gaveUp, d.here >= 128, entries[ref] != nil || d.pieces != nil, !reading.contains(ref) else { return }
        reading.insert(ref)
        Task {
            await follow(ref, d)
            reading.remove(ref)
            if let now = downloads[ref], now !== d { read(ref) }   // another seal took its place meanwhile
        }
    }

    private func follow(_ ref: String, _ d: Download) async {
        if d.pieces == nil {
            guard let entry = entries[ref], let engine = FeedStore.shared.engineForUploads else { return }
            d.file = d.file ?? (try? FileHandle(forReadingFrom: d.part))
            guard let file = d.file else { return }
            guard Self.hasRoom(d.part) else { d.gaveUp = true; return }
            guard let tail = await d.tail() else {   // the connection, most likely
                d.tries += 1
                if d.tries >= 3 { d.gaveUp = true }
                return
            }
            guard let head = await Task.detached(operation: { Self.bytes(file, 0, 128) }).value,
                  let p = await engine.run(readOnly: true, { $0.openMediaStream(entry: entry, head: head, tail: tail) }) else {
                d.gaveUp = true   // no key of ours at its end, or not the video the post describes: it plays once it is all here
                HavenLog.relay("media \(ref.prefix(12)): can't start early, waiting for all of it")
                return
            }
            d.pieces = p
        }
        guard let pieces = d.pieces, let file = d.file else { return }
        let video: StreamedVideo
        if let v = videos[ref] { video = v } else {
            guard let v = StreamedVideo(total: Int64(pieces.total())) else { d.gaveUp = true; return }
            videos[ref] = v; video = v
        }
        let size = Int64(pieces.pieceBytes())
        while downloads[ref] === d, video.here < video.total {
            let index = UInt32(video.here / size), length = min(size, video.total - video.here)
            guard let start = pieces.sealedStart(index: index), Int64(start) + length <= d.here else { return }
            let first = index == 0
            let done: Bool? = await Task.detached(priority: .userInitiated) {
                guard let sealed = Self.bytes(file, start, Int(length)) else { return nil }   // cut back meanwhile, comes again
                guard let plain = pieces.openPiece(index: index, sealed: sealed),
                      !first || VideoFront.startsWithIndex(plain) else { return false }
                return video.add(plain)
            }.value
            guard let done else { return }
            guard done else {
                d.gaveUp = true
                video.stop()   // whoever plays it goes on with the finished file
                videos[ref] = nil
                HavenLog.relay("media \(ref.prefix(12)): piece \(index) can't be played early, waiting for all of it")
                return
            }
            if first {
                HavenLog.relay("media \(ref.prefix(12)): playing while it loads")
                MediaArrivals.shared.note(ref)
            }
        }
        if video.here == video.total { downloads[ref] = nil; videos[ref] = nil }   // players hold on to what they play
    }

    /// Playing early keeps one more copy for a while. It may not take the room the finished file needs.
    nonisolated private static func hasRoom(_ part: URL) -> Bool {
        guard let v = try? part.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = v.volumeAvailableCapacityForImportantUsage else { return true }
        return free > 1_500_000_000
    }
    nonisolated private static func bytes(_ file: FileHandle, _ at: UInt64, _ count: Int) -> Data? {
        guard (try? file.seek(toOffset: at)) != nil, let d = try? file.read(upToCount: count), d.count == count else { return nil }
        return d
    }
}

/// The beginning of a video, growing as its pieces come, served to the player. Everything in it has been checked.
final class StreamedVideo: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let total: Int64
    private let file: URL, handle: FileHandle
    private let queue = DispatchQueue(label: "haven.streamed-video", qos: .userInitiated)
    private let lock = NSLock()
    private var _here: Int64 = 0, _type: String?, _stopped = false
    private var waiting: [AVAssetResourceLoadingRequest] = []   // on `queue`

    var here: Int64 { lock.withLock { _here } }
    var canStart: Bool { lock.withLock { _type != nil && !_stopped } }
    /// The rest will not come this way: play the finished file instead.
    var stopped: Bool { lock.withLock { _stopped } }
    func stop() { lock.withLock { _stopped = true } }

    @MainActor init?(total: Int64) {
        let u = MediaStore.shared.makeTempFile()
        guard total > 0, let h = try? FileHandle(forUpdating: u) else { return nil }
        self.total = total; file = u; handle = h
    }
    deinit {
        try? handle.close()
        try? FileManager.default.removeItem(at: file)
    }

    /// The next piece. False when it can't be kept (no room).
    func add(_ plain: Data) -> Bool {
        queue.sync {
            do {
                try handle.seek(toOffset: UInt64(here))
                try handle.write(contentsOf: plain)
            } catch { return false }
            lock.withLock {
                if _here == 0 { _type = VideoFront.contentType(plain) }
                _here += Int64(plain.count)
            }
            waiting.removeAll(where: serve)
            return true
        }
    }

    /// On a slow connection the player waits until it is sure never to stop again, which can be the whole download. After
    /// a few seconds of that, play what is here: it waits again by itself when it runs out.
    @MainActor static func startSoon(_ player: AVPlayer) {
        Task { @MainActor [weak player] in
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let player, let item = player.currentItem, item.status != .failed else { return }
                if player.timeControlStatus == .playing { return }
                if player.timeControlStatus == .waitingToPlayAtSpecifiedRate, item.status == .readyToPlay { player.playImmediately(atRate: 1) }
            }
        }
    }

    private static let scheme = "haven-loading"
    nonisolated(unsafe) private static var keep: UInt8 = 0

    func asset(_ ref: String) -> AVURLAsset {
        let a = AVURLAsset(url: URL(string: "\(Self.scheme)://video/\(ref).mp4")!)
        a.resourceLoader.setDelegate(self, queue: queue)
        // The loader does not hold its delegate, and the player outlives the download.
        objc_setAssociatedObject(a, &Self.keep, self, .OBJC_ASSOCIATION_RETAIN)
        return a
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource r: AVAssetResourceLoadingRequest) -> Bool {
        if !serve(r) { waiting.append(r) }
        return true
    }
    func resourceLoader(_ loader: AVAssetResourceLoader, didCancel r: AVAssetResourceLoadingRequest) {
        waiting.removeAll { $0 === r }
    }

    /// Hand over what is here. True when the request has all it asked for.
    private func serve(_ r: AVAssetResourceLoadingRequest) -> Bool {
        if r.isCancelled { return true }
        if let info = r.contentInformationRequest {
            info.contentType = lock.withLock { _type }
            info.contentLength = total
            info.isByteRangeAccessSupported = true
        }
        if let want = r.dataRequest {
            let end = want.requestsAllDataToEndOfResource ? total : min(total, want.requestedOffset + Int64(want.requestedLength))
            while let next = VideoFront.ready(from: want.currentOffset, length: end - want.currentOffset, have: here) {
                guard (try? handle.seek(toOffset: UInt64(next.lowerBound))) != nil,
                      let d = try? handle.read(upToCount: Int(next.upperBound - next.lowerBound)), !d.isEmpty else {
                    r.finishLoading(with: URLError(.cannotOpenFile))
                    return true
                }
                want.respond(with: d)
            }
            if want.currentOffset < end { return false }
        }
        r.finishLoading()
        return true
    }
}

/// One window of a file, written as it comes.
final class WindowDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let bytes: Int, file: FileHandle, arrived: @Sendable (Int) -> Void
    // All on the session's delegate queue, one call at a time.
    private var got = 0, told = 0, status = 0, failed = false
    private var done: CheckedContinuation<(whole: Bool, status: Int), Never>?

    init(bytes: Int, file: FileHandle, arrived: @escaping @Sendable (Int) -> Void) {
        self.bytes = bytes; self.file = file; self.arrived = arrived
    }
    func run(_ req: URLRequest) async -> (whole: Bool, status: Int) {
        let task = HavenHTTP.session.dataTask(with: req)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                done = c
                task.delegate = self
                task.resume()
            }
        } onCancel: { task.cancel() }
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (r as? HTTPURLResponse)?.statusCode ?? 0
        failed = !(200...299).contains(status)
        completionHandler(failed ? .cancel : .allow)
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !failed else { return }
        guard got + data.count <= bytes, (try? file.write(contentsOf: data)) != nil else { failed = true; dataTask.cancel(); return }
        got += data.count
        guard got == bytes || got - told >= 256 * 1024 else { return }
        told = got
        arrived(got)
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        done?.resume(returning: (error == nil && !failed && got == bytes, status))
        done = nil
    }
}

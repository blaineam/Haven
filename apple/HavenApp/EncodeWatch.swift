import AVFoundation
import Foundation

/// Watches one read-and-write job of AVFoundation and ends it when it stands still.
///
/// iOS takes the video encoder, the decoder or the audio converter away when Haven leaves the screen, and does not always
/// say so: the reader gives no more frames, or the writer never asks for the next one. Whoever waited for that waited for
/// ever. On Dec 30, 2026 a post stood at 88% until Haven was force quit: every part of its video was done, and nobody
/// noticed that putting them together had stopped.
final class EncodeWatch: @unchecked Sendable {
    /// A frame of a large HDR clip takes a fraction of a second even on an old phone.
    nonisolated(unsafe) static var patience = 20.0   // tests don't wait that long
    /// Once Haven is back on screen it has the encoder again: what has not moved by then will not.
    static let patienceAfterOpening = 2.0

    enum End: Equatable, Sendable { case stalled, failed, stopped }

    private let lock = NSLock()
    private var last = EncodeWatch.now
    private var _end: End?
    private var endings: [() -> Void] = []
    private let stop: StopFlag?
    private let what: String
    init(_ what: String, stop: StopFlag? = nil) { self.what = what; self.stop = stop }

    static var now: Double { ProcessInfo.processInfo.systemUptime }
    private static let openLock = NSLock()
    nonisolated(unsafe) private static var openedAt = -1.0
    /// Haven came back on screen.
    static func opened() { openLock.lock(); openedAt = now; openLock.unlock() }
    private static var opening: Double { openLock.lock(); defer { openLock.unlock() }; return openedAt }

    var end: End? { lock.lock(); defer { lock.unlock() }; return _end }
    var over: Bool { end != nil }
    private var moved: Double { lock.lock(); defer { lock.unlock() }; return last }
    /// Something moved.
    func beat() { lock.lock(); last = Self.now; lock.unlock() }

    /// Called once when the job is given up; at once when it already is.
    func onEnd(_ f: @escaping () -> Void) {
        lock.lock()
        if _end == nil { endings.append(f); lock.unlock(); return }
        lock.unlock()
        f()
    }
    func give(up why: End) {
        lock.lock()
        guard _end == nil else { lock.unlock(); return }
        _end = why
        let all = endings
        endings = []
        lock.unlock()
        if why != .stopped { HavenLog.sync("video: \(what) \(why), giving that try up") }
        all.forEach { $0() }
    }

    /// Has it stood still for too long? Pure, for the tests.
    static func stalled(now: Double, last: Double, opened: Double, lookedAt: Double) -> Bool {
        // Not looked at for seconds: the app was asleep, and so was the job. It gets its chance first.
        if now - lookedAt > 3 { return false }
        if opened > last { return now - opened >= patienceAfterOpening }
        return now - last >= patience
    }

    func start(reader: AVAssetReader?, writer: AVAssetWriter) -> Task<Void, Never> {
        nonisolated(unsafe) let reader = reader, writer = writer
        // Unblocks a read that is waiting for a frame.
        onEnd { reader?.cancelReading() }
        return Task.detached { [self] in
            var looked = Self.now, woke = -1.0
            while !Task.isCancelled, !over {
                guard (try? await Task.sleep(nanoseconds: 250_000_000)) != nil else { return }
                let now = Self.now
                if now - looked > 3 { woke = now }
                if stop?.isSet == true { give(up: .stopped) }
                else if writer.status == .failed || reader?.status == .failed { give(up: .failed) }
                else if Self.stalled(now: now, last: moved, opened: max(Self.opening, woke), lookedAt: looked) { give(up: .stalled) }
                looked = now
            }
        }
    }
}

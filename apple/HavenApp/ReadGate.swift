import Foundation

/// Lets the reads (or writes) under way come to an end before what they use is taken down.
///
/// Apple's reader must not be canceled while another thread is taking a sample from it: "cancelReading should not be
/// called concurrently with any calls to copyNextSampleBuffer". On Dec 30, 2026 Haven did, to end a read that stood still,
/// and iOS ended Haven (build 746, on the queue that read a video's sound).
///
/// So whoever gives up only closes the gate. With nothing going through, `end` runs right away. Otherwise the last one
/// through runs it, however long that takes: nobody waits for it, and nothing goes through afterwards.
final class ReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var inside = 0
    private var closed = false
    private var end: (() -> Void)?

    /// `end`: takes down what goes through here. Runs at most once, and never while something is going through.
    init(end: @escaping () -> Void) { self.end = end }

    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    /// nil when the gate is closed, or was closed meanwhile: what comes too late is of no use to anyone.
    func through<T>(_ work: () -> T?) -> T? {
        lock.lock()
        guard !closed else { lock.unlock(); return nil }
        inside += 1
        lock.unlock()
        let got = work()
        lock.lock()
        inside -= 1
        let late = closed, last = takeEnd()
        lock.unlock()
        last?()
        return late ? nil : got
    }

    /// For work that ends later, by calling `done` (once). nil: the gate was closed, nothing was begun.
    func hold(_ begin: (_ done: @escaping @Sendable () -> Void) -> Void) -> Void? {
        lock.lock()
        guard !closed else { lock.unlock(); return nil }
        inside += 1
        lock.unlock()
        begin { [self] in
            lock.lock()
            inside -= 1
            let last = takeEnd()
            lock.unlock()
            last?()
        }
        return ()
    }

    func close() {
        lock.lock()
        closed = true
        let last = takeEnd()
        lock.unlock()
        last?()
    }

    private func takeEnd() -> (() -> Void)? {
        guard closed, inside == 0 else { return nil }
        defer { end = nil }
        return end
    }
}

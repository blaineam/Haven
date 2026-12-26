import Foundation

/// Adapts the Rust `InboundListener` callback to a Swift closure. The Rust node calls
/// `onInbound` (off the main thread) for each inbound frame; FeedStore handles it.
/// `fromHex` is the sender's AUTHENTICATED transport node id (the iroh connection's remote
/// endpoint id), or "" when the frame wasn't received over a direct peer connection —
/// FeedStore uses it to learn a dialable device id for a contact from any direct hello.
final class InboundBridge: InboundListener {
    private let onData: @Sendable (String, Data) -> Void
    init(onData: @escaping @Sendable (String, Data) -> Void) { self.onData = onData }
    func onInbound(fromHex: String, payload: Data) { onData(fromHex, payload) }
}

/// Serializes engine-state exports + writes OFF the main actor. The exported state holds DECRYPTED
/// content + contacts + derived key material, so it stays protected at rest (readable only after
/// first unlock — the NSE/background can still reach it), never in a locked-device forensic image
/// or unencrypted backup. A burst of persist() calls runs one export at a time and in order
/// (`SaveCoalescer`) — an older export can never land after (and clobber) a newer one.
actor StatePersister {
    static let shared = StatePersister()
    private let saves = SaveCoalescer()
    /// `destination` is asked AFTER the export: an identity switch can retire this engine while
    /// it runs, and its state then belongs on that identity's shelf, not in the live file the next
    /// identity imports (nil = drop).
    /// True when the engine's state as of this call is on disk afterwards — written now, or already
    /// written by an earlier export (nothing changed since). False = dropped (retired engine) or the
    /// write failed; callers that order work after the save (seen-marks) must then not do it.
    @discardableResult
    nonisolated func persist(engine: Engine, reason: String = "",
                             to destination: @escaping @Sendable () async -> URL?) async -> Bool {
        await saves.run(ObjectIdentifier(engine)) {
            await self.export(engine: engine, reason: reason, to: destination)
        }
    }

    /// Every save asked for so far has ended, and this engine's latest one reached the disk (or none ran).
    nonisolated func settled(_ engine: Engine) async -> Bool { await saves.settled(ObjectIdentifier(engine)) }

    private func export(engine: Engine, reason: String, to destination: @Sendable () async -> URL?) async -> Bool {
        // exportState() holds the engine mutex for 100s of ms on a large account — it runs on the
        // engine actor like every other call, so it can't race a mailbox receive / feed rebuild storm.
        //
        // Skipped outright when no state-changing engine call ran since the last export that
        // reached disk (the mailbox drain persists after EVERY pass, most of which change nothing):
        // the whole-state clone under the mutex is the expensive part, and it would write the same
        // bytes again.
        let startedAtMs = HavenPerf.nowMs()
        guard let (data, generation) = await engine.exportIfChanged() else { return true }
        HavenPerf.shared.notePersistExport(reason: reason, startedAtMs: startedAtMs)
        // Nothing at all is never an engine's state (the core answers that when it can't write one out).
        guard !data.isEmpty, let url = await destination() else { return false }
        // Sealed at rest (StateAtRest): temp file → read back + open (first write per destination) →
        // atomic rename. False when the sealing key is unavailable (locked) or anything failed: the
        // old file is untouched and the engine stays dirty, so the next persist tries again.
        guard StateVault.shared.write(data, to: url) else { return false }
        await engine.markPersisted(generation)
        // Export + write cost sets how soon the next network-driven export may run.
        PersistCadence.record(bytes: data.count, duration: Double(HavenPerf.nowMs() &- startedAtMs) / 1000)
        return true
    }
}

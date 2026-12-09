import Foundation

/// The core's notification replay guard, wired into `PushReplayGuard`'s persistence. A byte-identical
/// sealed blob is a replay, a signed `ts` that is too old (or too far ahead) is stale; the core keeps the
/// guard bounded (per sender, in senders, and by age). Damaged stored state reads as an empty guard.
enum PushGuardCore {
    static func judge(senderHex: String, blob: Data, data: Data) -> PushFreshness {
        PushReplayGuard.judge(senderHex: senderHex, blob: blob, data: data) { state, sender, blob, data, nowMs in
            let g = NotificationReplayGuard.fromState(state: state)
            let code = g.check(senderHex: sender, blob: blob, data: data, nowMs: nowMs)
            return (code, g.toState())
        }
    }
}

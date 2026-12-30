import Foundation

/// The pure half of the "is this phone allowed to do heavy media I/O right now?" policy.
///
/// Field report (2026-09-28): an iPhone got hot DURING A CALL because Haven was streaming a whole
/// video peer-to-peer to a friend — sealing every 32 KB chunk on the engine actor — while the same
/// blob either already sat on the user's relay or was minutes from landing there. Nothing on the
/// serving side looked at the call, the thermal state, Low Power Mode, or the relay; every holder
/// answered every ask. This file holds the decisions (Foundation only, so HavenLogicTests covers
/// them host-less); `HeavyWorkMonitor` feeds it the live conditions.
///
/// The rule it encodes: THE RELAY IS THE MEDIA PATH. Peer-to-peer streaming to a friend is the
/// fallback for a circle with no relay at all (or a relay copy the requester provably cannot read),
/// and even then only while the device is cool, on power budget, and not in any call.
enum HeavyWorkPolicy {
    /// `ProcessInfo.ThermalState` mirrored as a Comparable — the test target can build these directly.
    enum Heat: Int, Comparable {
        case nominal = 0, fair, serious, critical
        static func < (a: Heat, b: Heat) -> Bool { a.rawValue < b.rawValue }
        init(_ s: ProcessInfo.ThermalState) {
            switch s {
            case .fair: self = .fair
            case .serious: self = .serious
            case .critical: self = .critical
            default: self = .nominal
            }
        }
    }

    /// The live inputs, sampled together.
    struct Conditions: Equatable {
        /// A Haven call exists (ringing, connecting, or connected).
        var havenCall = false
        /// Any OTHER call on the device: cellular, FaceTime, another VoIP app (CXCallObserver).
        var systemCall = false
        var heat: Heat = .nominal
        /// iOS Low Power Mode / macOS low-power mode.
        var lowPower = false
        /// On Wi-Fi (or a cable): sending costs little battery, and is over soonest at full speed.
        var onWiFi = false
        /// A forced suspension and its reason ("" = none). Only the DEBUG `heavy_work_override` qa op
        /// sets it — the e2e suite's way to exercise the gate without a real call or a hot phone.
        var forced = ""

        /// Stop every deferrable heavy transfer: peer media serving, backfill uploads, non-thumbnail
        /// media prefetch, history handoff, heavy self-sync. A call's audio/video pipeline already
        /// owns the SoC and the radio; this phone's battery budget says no; or it is hot.
        var suspendHeavyIO: Bool { havenCall || systemCall || heat >= .serious || lowPower || !forced.isEmpty }

        /// Media of a post someone JUST made goes one file at a time. A call and a hot phone always ask for that. Low
        /// Power Mode does only away from Wi-Fi: a post with several videos stood still for the better part of an
        /// hour on the relay's own network because of it.
        var slowFreshUploads: Bool {
            havenCall || systemCall || heat >= .serious || !forced.isEmpty || (lowPower && !onWiFi)
        }

        /// Streaming a blob to a FRIEND is the most expensive thing Haven does per byte (a KEM seal
        /// per chunk). Only when nothing above applies AND the device is fully cool — at .fair the
        /// relay upload is what gets the budget, not peer serving.
        var peerServingAllowedForFriends: Bool { !suspendHeavyIO && heat < .fair }

        /// Background mirroring (backfill of media this device is not the only safe holder of) —
        /// the same bar as friend serving: nothing suspended AND fully cool.
        var backgroundMirrorAllowed: Bool { !suspendHeavyIO && heat < .fair }

        /// Sending to a friend who is right here. Only a real suspension stops it: refusing a warm
        /// phone (one that just compressed the video) left the person next to it waiting on an upload.
        var nearbyServingAllowed: Bool { !suspendHeavyIO }

        /// .critical: everything waits, including the upload of media you just authored.
        var pauseEverything: Bool { heat >= .critical }

        /// Human-readable reason for logs ("" when nothing is suspended).
        var reason: String {
            var r: [String] = []
            if havenCall { r.append("haven-call") }
            if systemCall { r.append("system-call") }
            if heat >= .fair { r.append("thermal=\(heat)") }
            if lowPower { r.append("low-power") }
            if !forced.isEmpty { r.append("forced=\(forced)") }
            return r.joined(separator: ",")
        }
    }

    // MARK: - Serving a peer's media request (frame 3 / frame 33)

    struct ServeRequest: Equatable {
        /// The requester is another device on MY account.
        var isOwnDevice: Bool
        /// ...and it is the target of an in-progress history handoff (own-device bulk copy).
        var isHandoffTarget = false
        /// The ref is confirmed (backup ledger) on a relay a different device can read.
        var onRelay: Bool
        /// The ref is queued or in flight in this device's relay upload queue.
        var uploadPending: Bool
        /// ...but its last try reached no relay and it is waiting out a retry gap (or trying again).
        /// Nobody should be told to wait for an upload that is getting nowhere.
        var uploadStalled = false
        /// The circle the ref belongs to has a relay/mailbox the requester can fetch from.
        var circleHasRelay: Bool
        /// Relay hints (frame 32) already sent to this requester for this ref, recently. A requester
        /// that keeps asking after being pointed at the relay provably cannot read that copy.
        var hintsAlreadySent: Int
        /// A friend on the nearby link (Bluetooth / peer-to-peer Wi-Fi): the fastest copy there is,
        /// and the only one with no internet. Never sent off to wait for a relay.
        var requesterNearby = false
    }

    enum ServeDecision: Equatable {
        /// Stream the bytes peer-to-peer.
        case stream
        /// The relay holds it: answer with frame 32 so the requester pulls from the relay.
        case hintRelay
        /// Our own upload of it is queued / in flight: finish that FIRST and answer with frame 32
        /// when it lands (the upload is also promoted to the priority lane).
        case hintWhenUploaded
        /// Say nothing; the requester re-asks on its own schedule.
        case decline(String)
    }

    /// After this many relay hints for one ref, a requester that still asks gets the direct path
    /// (when the gate allows) — its relay fetch is failing for a reason a hint cannot fix.
    static let maxRelayHints = 3

    static func decideServe(_ r: ServeRequest, _ c: Conditions) -> ServeDecision {
        if c.pauseEverything { return .decline("critical-thermal") }
        if c.suspendHeavyIO { return .decline("suspended(\(c.reason))") }
        if r.requesterNearby, !r.isOwnDevice { return .stream }
        if r.isOwnDevice {
            // Own devices ride the cheap symmetric-key lane (nearby Multipeer, iroh) — no per-chunk
            // KEM seal — so they are served whenever heavy I/O is allowed. The one exception: our own
            // relay upload is about to land, and a sibling that is not mid-handoff can pull it there.
            if r.uploadPending, !r.uploadStalled, !r.isHandoffTarget, r.hintsAlreadySent < maxRelayHints {
                return .hintWhenUploaded
            }
            return .stream
        }
        if r.circleHasRelay, r.hintsAlreadySent < maxRelayHints {
            if r.onRelay { return .hintRelay }
            if r.uploadPending, !r.uploadStalled { return .hintWhenUploaded }
        }
        return c.peerServingAllowedForFriends ? .stream : .decline("friend-serving-off(\(c.reason.isEmpty ? "relay-first" : c.reason))")
    }

    /// Why a friend's ask ended in `.stream` rather than a hint — QA attribution only (the e2e
    /// `relayfirst` step names the cause of any direct serve). `circleKnown`: the ref resolved to
    /// a circle at all (an unresolved ref reads as "no relay" to `decideServe`).
    static func streamReason(_ r: ServeRequest, circleKnown: Bool) -> String {
        if r.isOwnDevice { return "own-device" }
        if !circleKnown { return "circle-unresolved" }
        if !r.circleHasRelay { return "circle-has-no-relay" }
        if r.hintsAlreadySent >= maxRelayHints { return "hints-exhausted" }
        if !r.onRelay && !r.uploadPending { return "not-on-relay-nor-queued" }
        if !r.onRelay && r.uploadStalled { return "upload-stalled" }
        return "other"
    }

    // MARK: - Announcing a video

    /// May friends who are not nearby be told about a post now? Only once every video in it is
    /// somewhere they can fetch it. A circle with no relay has nothing to wait for.
    static func watchable(videos: [String], circleHasRelay: Bool, onReadableRelay: (String) -> Bool) -> Bool {
        !circleHasRelay || videos.allSatisfy(onReadableRelay)
    }

    // MARK: - Who is nearby

    /// Is a nearby peer one of `account`'s devices? A nearby name is the first 28 characters of the
    /// account id, a dash, then of the device id. It only chooses a faster route: what is sent is
    /// sealed to the account that asked.
    static func nearbyPeer(_ name: String, isAccount account: String) -> Bool {
        account.count >= 28 && name.hasPrefix(String(account.prefix(28)) + "-")
    }

    /// Could any of these nearby peers be `account`? Looser than `nearbyPeer`: an older Haven's
    /// nearby name is the account id alone. When none can be, what is sent to that account must not
    /// wait for the nearby link's (deliberately small) budget.
    static func nearbyMayReach(_ names: [String], account: String) -> Bool {
        account.count >= 28 && names.contains { $0.hasPrefix(String(account.prefix(28))) }
    }

    // MARK: - Requester side

    /// How long a FRESH ref waits on the relay before anyone is asked directly. The author's upload
    /// is usually what is still running; asking peers now makes the author's phone stream the whole
    /// file while its own relay upload competes for the same radio. An author whose upload is moving
    /// answers an ask with "wait for the relay" (`hintWhenUploaded`), so asking costs little; waiting
    /// is what hurts when that upload is stalled. It was 150 s.
    static let freshRelayPatienceMs: UInt64 = 60_000

    /// Whether a relay miss may fall through to a direct peer ask.
    ///
    /// - `small`: thumbs/posters/previews (≤32 KB by contract) — cheap for everyone, always allowed.
    /// - `ageMs`: how old the post/comment referencing the ref is (nil = unknown → treated as old).
    static func mayDirectAskAfterRelayMiss(small: Bool, circleHasRelay: Bool, ageMs: UInt64?,
                                           userInitiated: Bool, holderNearby: Bool = false,
                                           _ c: Conditions) -> Bool {
        if small { return true }
        if c.suspendHeavyIO { return false }
        // No patience for the relay when the person who has it is right here.
        if userInitiated || holderNearby { return true }
        if circleHasRelay, let ageMs, ageMs < freshRelayPatienceMs { return false }
        return true
    }

    /// Direct asks go to the ref's AUTHOR first (one holder, not every contact). After this many
    /// targeted asks without an answer the ask widens to every contact, so media whose author is
    /// offline can still come from another holder.
    static let targetedAsksBeforeBroadcast = 2

    /// Missing-media lanes: full-size prefetch pauses under suspend; thumbs never do.
    static func prefetchAllowed(small: Bool, _ c: Conditions) -> Bool {
        small || !c.suspendHeavyIO
    }

    // MARK: - Relay upload queue

    struct UploadBudget: Equatable {
        /// Jobs this pass may take from the priority (just-authored) lane.
        var priority: Int
        /// Jobs this pass may take from the backfill lane.
        var backfill: Int
        /// Of those backfill jobs, how many may be MIRRORING — media this device is not the only safe
        /// holder of (`MediaHolding.isBackgroundMirror`): a friend's post, or your own post a relay
        /// already holds (a history recovery). Background priority: it stops already at `.fair`.
        var mirror: Int
    }

    /// Mirroring jobs per pass on a phone while it is cool. Each one can be a seal + upload of a full
    /// photo or video, and a recovered history is hundreds of them.
    static let phoneMirrorPerPass = 2

    /// Uploading your OWN fresh media to the relay is what saves every future peer serve, so it keeps
    /// going (one at a time) through a call / .serious / Low Power Mode off Wi-Fi, and at full speed in Low Power
    /// Mode on Wi-Fi (Dec 29, 2026); only .critical stops it.
    /// Backfill waits for the gate to lift. Mirroring (`mirror`) is redundancy, not safety, so it also
    /// waits while the device is merely WARM (`.fair`) — field report rc.3: a warm iPhone kept
    /// re-mirroring a just-recovered history and never cooled down.
    static func uploadBudget(base: Int, phone: Bool = false, _ c: Conditions) -> UploadBudget {
        if c.pauseEverything { return UploadBudget(priority: 0, backfill: 0, mirror: 0) }
        if c.suspendHeavyIO { return UploadBudget(priority: c.slowFreshUploads ? 1 : base, backfill: 0, mirror: 0) }
        let mirror = c.backgroundMirrorAllowed ? (phone ? min(base, phoneMirrorPerPass) : base) : 0
        return UploadBudget(priority: base, backfill: base, mirror: mirror)
    }

    // MARK: - Ultra-constrained (satellite) link

    /// May a blob leave this device over the current link (`docs/PREVIEW-TIER-DESIGN.md` §4.1)?
    ///
    /// On an ultra-constrained link only satellite-safe media (a preview, or anything already within
    /// the preview budget) crosses — by EVERY path: the backup queue, a forced re-seal answering a
    /// friend's media-wanted ask, a relay-hint's deferred upload, a resume serve. The queue was gated
    /// and the ask-driven paths were not, so a friend's "can't find it on the relay" ask put the full
    /// original on the relay mid-satellite-pass. Held work is deferred, not dropped: it re-runs when
    /// the link improves.
    static func mayMoveOverLink(ultraConstrained: Bool, satelliteSafe: Bool) -> Bool {
        !ultraConstrained || satelliteSafe
    }
}

/// Which of an account's devices a media stream over the internet goes to.
///
/// A friend is addressed by ACCOUNT id, but only their devices answer, and some of those are asleep:
/// dialing one costs up to 30 s. So the first piece goes to all of them, and the rest only to the
/// ones that took it. One that answers late gets what follows and asks again for what it missed; one
/// that stops answering is dropped; and with none left the stream ends, because reading and sealing
/// the rest of a video for nobody is pure heat.
final class DirectStreamTargets: @unchecked Sendable {
    enum Next: Equatable {
        case send([String])
        /// Nobody has answered yet, and somebody still may.
        case wait
        case nobody
    }

    static let maxMisses = 3
    private let lock = NSLock()
    private var probing: [String]
    private var answering: [String] = []
    private var misses: [String: Int] = [:]
    private var started = false

    init(_ targets: [String]) { probing = targets }

    /// Who the next piece goes to. The first call is the first piece.
    func next() -> Next {
        lock.lock(); defer { lock.unlock() }
        if !started {
            started = true
            return probing.isEmpty ? .nobody : .send(probing)
        }
        if !answering.isEmpty { return .send(answering) }
        return probing.isEmpty ? .nobody : .wait
    }

    func note(_ target: String, sent: Bool) {
        lock.lock(); defer { lock.unlock() }
        if let i = probing.firstIndex(of: target) {
            probing.remove(at: i)
            if sent { answering.append(target) }
            return
        }
        if sent { misses[target] = nil; return }
        let n = (misses[target] ?? 0) + 1
        misses[target] = n
        if n >= Self.maxMisses { answering.removeAll { $0 == target } }
    }
}

/// The ceiling on a media stream over the internet: the pace a friend in the same room gets. The
/// link itself is normally the limit; this only keeps a very fast one from running the phone flat out.
enum DirectStreamPace {
    static let bytesPerSecond: Double = 3 * 1024 * 1024

    /// Seconds to pause so that `sent` bytes take at least their share of time.
    static func pause(sent: Int, elapsed: TimeInterval) -> TimeInterval {
        max(0, Double(sent) / bytesPerSecond - elapsed)
    }
}

/// Which of my media refs the unsolicited own-device push (`FeedStore.pushOwnMediaNearby`) sends
/// this pass.
///
/// That push streams full originals to every one of my devices — over the nearby mesh AND iroh
/// (`sendMediaChunks` mirrors own-device chunks to all my device ids) — and it was the one serve path
/// the ultra-constrained gate never covered. On Android it put a 330 KB original on a sibling mid-
/// satellite-pass; the sibling (on a normal link) backed it up as its own and the friend got the full
/// photo (e2e `satellite holds back the full photo`). A ref the link may not carry is SKIPPED WITHOUT
/// being marked pushed, so the first pass after the link improves sends it — deferred, never dropped.
/// Mirrors Android's `OwnMediaPush.pick`.
enum OwnMediaPush {
    /// `alreadyPushed` gains every ref this pass sends; the budget counts only those.
    static func pick<S: Sequence>(_ refs: S, alreadyPushed: inout Set<String>, budget: Int,
                                  eligible: (String) -> Bool,
                                  mayMoveOverLink: (String) -> Bool) -> [String] where S.Element == String {
        var out: [String] = []
        for ref in refs {
            if out.count >= budget { break }
            if alreadyPushed.contains(ref) || !eligible(ref) { continue }
            if !mayMoveOverLink(ref) { continue }   // held for a better link — deliberately not marked
            alreadyPushed.insert(ref)
            out.append(ref)
        }
        return out
    }
}

/// Retry cadence for a FRESH missing-media ref (event younger than 5 min).
///
/// 5s → 10s → 20s → 45s → 90s, then 90s again for as long as the ref is fresh. It used to PARK after
/// the fifth round (~80 s in). A post's media that had not landed on any relay by then — the author's
/// upload held back by a slow or dying relay, the push-ahead announce lost — was never asked for
/// again until the ref aged into the old lane minutes later and some unrelated pass happened to run,
/// which is how a reader could miss a video for the whole window the blob was actually available.
enum FreshMediaLane {
    static let steps: [UInt64] = [5_000, 10_000, 20_000, 45_000, 90_000]

    /// The wait after the `attempts`-th attempt has been made (0 = after the first).
    static func gap(afterAttempt attempts: Int) -> UInt64 {
        steps[max(0, min(attempts, steps.count - 1))]
    }
}

import SwiftUI
import Combine
import AVKit
import AVFoundation
import CoreVideo
import UniformTypeIdentifiers
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

/// Old-lane retry schedule for missing media, PERSISTED across launches (mirror of
/// MediaBackupBackoff's shape, but for the FETCH side): 90s → 5m → 30m → 6h, then parked. The
/// in-memory version reset on every launch, so each app open re-requested the entire backlog of
/// permanently-missing media at the tight cadence — steady open-the-app heat for bytes that were
/// never going to arrive. A landed blob, a tap retry, or a fresh ingest of the ref clears it.
@MainActor
enum MediaFetchBackoff {
    private static let steps: [UInt64] = [90_000, 300_000, 1_800_000, 21_600_000]
    private static let defaultsKey = "haven.media.reqBackoff.v1"
    private struct Entry: Codable { var n: Int; var due: UInt64 }
    private static var map: [String: Entry] = {
        guard let d = SpilledDefaults.shared.data(forKey: defaultsKey),
              let m = try? JSONDecoder().decode([String: Entry].self, from: d) else { return [:] }
        return m
    }()
    private static var savePending = false
    private static func save() {
        guard !savePending else { return }
        savePending = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            savePending = false
            if let d = try? JSONEncoder().encode(map) { SpilledDefaults.shared.set(d, forKey: defaultsKey) }
        }
    }
    private static func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    /// Whether `ref`'s next attempt is due (an unknown ref is always due).
    static func due(_ ref: String) -> Bool {
        guard let e = map[ref] else { return true }
        return nowMs() >= e.due
    }
    /// True once every round has been spent — the caller moves the ref to `unavailableMedia`.
    ///
    /// `>=`, not `>`. `n` counts attempts MADE, and `recordAttempt` applies `steps[min(n-1, last)]`,
    /// so at `n == steps.count` all four gaps have been used and the ladder is finished — which is
    /// exactly what the schedule above says ("90s → 5m → 30m → 6h, then parked"). `>` demanded a
    /// FIFTH attempt before parking, and that attempt can only happen after the 6h gap elapses. The
    /// effect was a six-hour dead zone per ref: too spent to be due, not spent enough to count as
    /// exhausted, so nothing retried it and nothing offered it the end state either. A stuck video
    /// sat in that window with a fix for it already shipped and unreachable.
    static func exhausted(_ ref: String) -> Bool { (map[ref]?.n ?? 0) >= steps.count }
    /// Record an attempt (grows the gap by one step).
    static func recordAttempt(_ ref: String) {
        let n = (map[ref]?.n ?? 0) + 1
        let gap = steps[min(n - 1, steps.count - 1)]
        map[ref] = Entry(n: n, due: nowMs() + gap)
        if map.count > 4000 { map.removeAll() }   // bound (matches the old throttle map's cap)
        save()
    }
    /// The blob arrived, or the user asked to try again — restart from the top.
    static func clear(_ ref: String) {
        guard map.removeValue(forKey: ref) != nil else { return }
        save()
    }
}

/// Drives the live social demo: every action goes through the real hybrid-PQ social
/// engine (seal → open → feed) in `haven-p2p`. Posts can carry media + a song.
@MainActor
final class FeedStore: ObservableObject {
    @Published private(set) var items: [FeedItemFfi] = [] {
        // The derived lists views read several times per body (and per row's onAppear) are built
        // ONCE per assignment here, not re-filtered/re-grouped on every read.
        didSet { rebuildDerivedFeedLists() }
    }
    // Mirrored into `FeedBadges` — the root view observes that, not this whole store.
    @Published private(set) var unseenCircle = 0 {      // new circle posts since last viewed
        didSet { FeedBadges.shared.setUnseenCircle(unseenCircle) }
    }
    @Published private(set) var unseenMessages = 0 {    // new DM messages since last viewed
        didSet { FeedBadges.shared.setUnseenMessages(unseenMessages) }
    }
    @Published private(set) var relayReachable = false  // the circle's relay accepted our last upload
    func markRelay(_ ok: Bool) { if relayReachable != ok { relayReachable = ok } }
    @Published private(set) var postTick = 0
    /// Increments only after a post is successfully sealed and broadcast. This
    /// is the app's completed, valuable outcome — the thing Haven exists to do.
    @Published private(set) var publishedPostCount = 0
    @Published private(set) var reactionTick = 0
    @Published private(set) var online = false
    /// True once we've actually exchanged a frame with a contact over that path —
    /// so the UI can show whether the internet and/or nearby links are really working.
    @Published private(set) var internetActive = false
    @Published private(set) var nearbyActive = false
    // Live media-sync counters — surfaced in the feed so the user (and I) can SEE whether media is moving
    // over the nearby mesh, instead of guessing from logs we can't read on every device.
    // Media-sync counters live in SyncMetrics (a SEPARATE ObservableObject) so updating them does NOT
    // re-render the whole feed/You tab — only the tap-to-open sync-detail popover observes them.
    // Diagnostics surfaced in Advanced → Connection.
    @Published private(set) var internetReady = false
    @Published private(set) var nodeError: String?
    /// NOT @Published — measured at 64 of 66 store publishes in a 5-SECOND window.
    ///
    /// sendIroh writes this on every send, and with several targets some succeed and some fail, so
    /// the value genuinely alternates nil -> error -> nil. Each write fired objectWillChange, which
    /// invalidated every view observing FeedStore — the whole feed — dozens of times a second. That
    /// is the churn behind a main thread sitting at 84% framework code (AG::Graph::propagate_dirty,
    /// UpdateStack::update, CA commits) with no hot function of our own, and the reason the phone
    /// stayed warm with the app merely open.
    ///
    /// An equality guard does not help when the value really is flip-flopping. Its ONLY reader is the
    /// Diagnostics screen, which is a debug panel — it reads the current value when it draws, and
    /// does not need waking the instant a send fails.
    private(set) var lastSendError: String?
    /// Per-contact time we last received a valid frame from them — the basis for a
    /// truthful "Online" (a live two-way link), not just "we hold their keys".
    ///
    /// NOT @Published: a fresh stamp for a peer who is already "online" changes nothing anyone can
    /// see, and every packet re-stamped it. `recordHeard` publishes only when a peer goes from not
    /// connected to connected — the one transition the presence UI draws.
    private(set) var lastHeard: [String: Date] = [:]
    /// The circles you belong to, and which one the feed is currently showing.
    @Published private(set) var circles: [CircleInfoFfi] = []
    /// Count of per-post-hidden items in the CURRENTLY SELECTED circle (the "Show hidden posts (N)"
    /// menu is per-circle, not a global tally across every circle).
    @Published private(set) var hiddenInActiveCircle = 0
    @Published var activeCircleId = "default" {
        didSet {
            FeedBadges.shared.setActiveCircleId(activeCircleId)
            guard oldValue != activeCircleId else { return }
            // Leaving a circle stops any audio it was playing — a post's song or a video's sound must
            // not keep playing under the circle you just switched to. Covers every switch path (picker,
            // deep link, create/upgrade) since it hangs off the property itself.
            AudioCoordinator.shared.stop()
            AudioCoordinator.shared.centeredPostId = nil
            // Remembered per account, so a relaunch opens (and pulls FIRST) the circle you were in —
            // it always came back on "default", and launch ingest ordered the circles accordingly.
            // Android has kept `activeCircle` in prefs all along.
            if !cachedAccountHex.isEmpty, !DemoEnv.isDemo {
                UserDefaults.standard.set(activeCircleId, forKey: Self.activeCircleKey(cachedAccountHex))
            }
        }
    }
    nonisolated static func activeCircleKey(_ accountHex: String) -> String {
        "haven.activeCircleId.\(accountHex.lowercased().prefix(16))"
    }
    static let shared = FeedStore()

    /// The engine, behind its actor (see `Engine`). This is the ONLY reference to the social engine
    /// in the app, and the only way to use it is `await engine.run { … }` — so nothing on the main
    /// actor can call it synchronously, and every result comes back as a value that is assigned
    /// here. Every `Task` that runs a pass captures the instance it started with and checks
    /// `self.engine === engine` before applying, so a pass that outlives a `reconfigure` is dropped.
    private var engine: Engine? {
        didSet { dropEngineCaches() }   // the read model follows the engine instance
    }
    /// For the upload queue, which outlives any one engine.
    var engineForUploads: Engine? { engine }
    // MARK: - Read model
    //
    // Everything a view (or another store) reads SYNCHRONOUSLY comes from here: plain values the
    // engine passes produce off the main actor and hand back. The engine itself is never consulted
    // on the main thread. A cache miss answers with what it has (the last snapshot, or nothing) and
    // schedules the pass that fills it; the pass publishes when it lands, so a view that asked
    // re-renders with the answer. Before this, each of these was a lazy "read the engine on first
    // use" fallback, and every one of them was a place the main thread could park behind the
    // engine's unfair mutex (stall detector, 2026-09-01: 2.05s in `dialTargets → myNodeHex`, 2.59s
    // in `WatchSessionManager.buildSnapshot → dmPartnerName → contactNodeIds`, 4.09s in
    // `handleRelayNode → contactNodeIds`).
    //
    // Identity: fixed the moment `configure` adopts it — read once by the boot pass.
    private var cachedAccountHex = ""
    private var cachedDeviceHex = ""
    /// My public bundle — constant for the life of an identity.
    private var cachedBundle = Data()
    /// My signed profile card, minted by the boot pass, re-minted by every sync pass and by
    /// `rebroadcastProfile`. `helloPayload` builds hellos from it without touching the engine.
    private var cachedProfileCard = Data()
    /// A photo past this many base64 characters also gets a card without it (`cachedPhotolessCard`).
    nonisolated private static let largePhotoBase64 = 4_000
    /// The same card without the photo, for `inviteHelloBody`. Empty unless the photo is a large one.
    private var cachedPhotolessCard = Data()
    /// circle id → member ACCOUNT ids. Filled by every circles read (the boot pass, `reloadCircles`,
    /// the sync pass, the DM purge); a miss schedules one.
    private var circleMembersCache: [String: [String]] = [:]
    /// lowercased account id → dialable DEVICE ids from their signed roster, or `[account]` while we
    /// hold none (the engine's own fallback shape). Filled by the boot pass and the sync pass, and
    /// re-read after every roster ingest; a miss schedules a refill.
    private var deviceIdsCache: [String: [String]] = [:]
    private var membersFillInFlight = Set<String>()
    private var deviceIdsFillInFlight = false
    private func dropEngineCaches() {
        cachedAccountHex = ""; cachedDeviceHex = ""; cachedBundle = Data(); cachedProfileCard = Data()
        cachedPhotolessCard = Data()
        circleMembersCache.removeAll(); deviceIdsCache.removeAll(); dialTargetsCache.removeAll()
        RelayDefaultScope.shared.reset()   // a new engine has learned no membership yet
        messagesCache.removeAll(); messagesStale.removeAll()
        sensitiveCache.removeAll(); reportsCache.removeAll()
        RosterEcho.shared.withLock { $0 = RosterEcho() }   // a new engine has seen no roster yet
        ownDeviceHexCache = (0, [])
    }
    /// A circle's members from the read model. A miss answers `[]` and schedules the read.
    func cachedMembers(_ circleId: String) -> [String] {
        if let m = circleMembersCache[circleId] { return m }
        scheduleMembersFill(circleId)
        return []
    }
    /// The circle's member ACCOUNT ids when this process already knows them; nil on a miss (no read is
    /// scheduled). For checks that must not wait on, or trigger, an engine read.
    func liveMemberAccounts(of circleId: String) -> [String]? { circleMembersCache[circleId] }
    private func scheduleMembersFill(_ circleId: String) {
        guard let engine, membersFillInFlight.insert(circleId).inserted else { return }
        Task { @MainActor [weak self] in
            let m = await engine.run(readOnly: true) { $0.contactNodeIds(circleId: circleId) }
            guard let self else { return }
            self.membersFillInFlight.remove(circleId)
            guard self.engine === engine else { return }
            self.adoptMembers([circleId: m])
        }
    }
    /// Merge freshly-read members; a change invalidates the dial cache and publishes so the DM
    /// helpers (thread titles, call buttons) repaint with the answer.
    private func adoptMembers(_ members: [String: [String]], publish: Bool = true) {
        var changed = false
        for (cid, m) in members where circleMembersCache[cid] != m {
            circleMembersCache[cid] = m
            dialTargetsCache.removeValue(forKey: cid)
            changed = true
        }
        if changed {
            republishRelayScope()
            if publish { objectWillChange.send() }
            scheduleDeviceIdsFill()
        }
    }
    /// Hand the membership picture to `RelayDefaultScope`, which `RelayMailboxStore.relays(forCircle:)`
    /// consults (off the main actor) to decide whether a circle inherits the all-circles default relay:
    /// a friend's relay is withheld from a circle that friend is not in.
    private func republishRelayScope() {
        let mine: Set<String> = [myNodeHex.lowercased(), myDeviceNodeHex.lowercased()]
        var out: [String: Set<String>] = [:]
        for (cid, accounts) in circleMembersCache {
            var ids = Set<String>()
            for a in accounts {
                let k = a.lowercased()
                ids.insert(k)
                for d in deviceIdsCache[k] ?? [] { ids.insert(d.lowercased()) }
            }
            out[cid] = ids.subtracting(mine)
        }
        RelayDefaultScope.shared.update(members: out)
        publishCircleMembers()
    }
    /// Mirror circle membership (account ids) for the Notification Service Extension, which checks that
    /// a push's signer belongs to the circle the push names. Skips the write when nothing changed.
    private func publishCircleMembers() {
        guard !DemoEnv.isDemo else { return }
        SharedCircleMembers.write(circleMembersCache)
    }
    /// Dial ids for an account from the read model. A miss answers the engine's own fallback (the
    /// account id) and schedules a refill.
    private func cachedDeviceIds(_ accountHex: String) -> [String] {
        let key = accountHex.lowercased()
        if let ids = deviceIdsCache[key] { return ids }
        scheduleDeviceIdsFill()
        return [accountHex]
    }
    /// Re-read every known account's device ids in ONE pass — contacts, members, me — cheap map
    /// lookups in the engine. Coalesced; runs after roster ingests and on a cache miss.
    private func scheduleDeviceIdsFill() {
        guard let engine, !deviceIdsFillInFlight else { return }
        deviceIdsFillInFlight = true
        var accounts = Set(ContactsStore.shared.contacts.map { $0.idHex.lowercased() })
        accounts.insert(myNodeHex.lowercased())
        for m in circleMembersCache.values { for a in m { accounts.insert(a.lowercased()) } }
        let list = accounts.filter { !$0.isEmpty }
        Task { @MainActor [weak self] in
            let ids: [String: [String]] = await engine.run(readOnly: true) { s in
                var out: [String: [String]] = [:]
                for a in list { out[a] = s.deviceNodeIdsFor(accountHex: a) }
                return out
            }
            guard let self else { return }
            self.deviceIdsFillInFlight = false
            guard self.engine === engine else { return }
            self.adoptDeviceIds(ids)
        }
    }
    /// Merge freshly-read device ids; a change invalidates the dial cache so the new ids dial now.
    private func adoptDeviceIds(_ ids: [String: [String]]) {
        var changed = false
        for (a, d) in ids where deviceIdsCache[a.lowercased()] != d { deviceIdsCache[a.lowercased()] = d; changed = true }
        if changed { dialTargetsCache.removeAll(); ownDeviceHexCache = (0, []); republishRelayScope() }
        publishPushSenders()
    }

    /// Mirror who may name themselves on push banners / incoming calls (non-blocked contacts, by
    /// account and authorized device ids) for the Notification Service Extension and PushKit.
    /// `SharedPushSenders.write` skips the Keychain when nothing changed.
    func publishPushSenders() {
        guard !DemoEnv.isDemo else { return }
        let contacts = ContactsStore.shared.contacts.map { c in
            (account: c.idHex, name: c.displayName, devices: deviceIdsCache[c.idHex.lowercased()] ?? [])
        }
        SharedPushSenders.write(SharedPushSenders.directory(contacts: contacts,
                                                            blocked: ConnectionsStore.shared.blocked))
    }
    /// Engine mutations that must land BEFORE a later pass may use their result — `startDM` creates
    /// the circle a `sendMessage` a moment later posts into. Actor jobs from two unstructured Tasks
    /// carry no ordering guarantee, so the later pass awaits the earlier one by circle id.
    private var pendingCircleOps: [String: Task<Void, Never>] = [:]
    private func awaitPendingCircleOp(_ circleId: String) async {
        if let t = pendingCircleOps[circleId] { await t.value }
    }
    /// Floor between two epoch-change re-seals: each is a hybrid PQ signature per event, so a fleet
    /// registering several devices at once must coalesce into one pass.
    private var lastEpochReseal = Date.distantPast
    /// Is the engine actually up? Anything holding the only copy of something the user wants sent
    /// must check this before handing it over — `post`/`sendMessage` return quietly when it's nil,
    /// which reads as success to a caller that isn't looking.
    var isConfigured: Bool { engine != nil }
    private var node: HavenNode?
    /// The messaging transport node — the in-process relay ATTACHES to its endpoint (one iroh node,
    /// two ALPNs) so hosting a relay never spins up a second node (the path-churn leak).
    var transportNode: HavenNode? { node }
    /// This device's actual TRANSPORT node id hex (account id if we host the relay, else our device id).
    /// The self-dial guard skips THIS (our own relay), so a non-host still dials the host's account-id relay.
    var transportNodeHex: String { node?.nodeIdHex() ?? myNodeHex }
    private var nearby: NearbyTransport?
    private var mailboxTimer: Timer?
    private var listener: InboundBridge?
    private var syncTimer: Timer?

    // Adaptive sync cadence (device-heat control). The timers keep a cheap fixed heartbeat, but the
    // EXPENSIVE work (contact fan-out, relay LIST/poll, mesh dials) only runs when it's due. When the
    // app is idle — foregrounded but no interaction and nothing arriving — the due-interval STRETCHES,
    // so an idle phone isn't blasting hello+roster to every contact every 20s (the main heat source).
    // Any real activity (foreground, an authored post, an arriving message, a peer connecting) resets
    // it to the tight base cadence, and pushes still wake the app for immediacy either way.
    private var lastActivityMs: UInt64 = 0
    private var nextSyncDueMs: UInt64 = 0
    private var nextPollDueMs: UInt64 = 0
    /// Last time we re-announced circle relays (frame 19). Must NOT ride every sync tick —
    /// sealing + fan-out to every member is real radio work and kept phones hot.
    private var lastRelayReannounceMs: UInt64 = 0
    /// Last Multipeer `connected` callback — flaps reconnect every few seconds on BLE and used
    /// to re-arm tight sync + re-export history each time (device log: DTLS broken-pipe storms).
    private var lastNearbyConnectMs: UInt64 = 0
    /// Last Multipeer media push on the sync path (not connect path). Mac→iPhone flood fix.
    private var lastNearbyMediaPushMs: UInt64 = 0
    /// Fabric soft-rebind: DERP URLs the live messaging node was bound with + debounce/guard.
    private var fabricBoundUrls: [String] = []
    private var fabricRebindPending = false
    private var fabricRebindInFlight = false
    /// When the last fabric rebind (of either kind) STARTED — spaces the next one by
    /// `FabricRebindPolicy.cooldownMs` (see there: the 2.0.0 (629) rebind storm).
    private var lastFabricRebindMs: UInt64 = 0
    /// Base cadences and the idle multipliers. Idle <3min = base; <15min = ×3; else ×6.
    /// Thermal pressure and super data saver stretch further so a warm phone (or one the user
    /// asked to go easy on the radio) isn't also blasting hello+roster at the tight cadence.
    ///
    /// iOS starts stretching sooner (60s / 5min) — field log: hundreds of MB of UDP in minutes
    /// while the app was merely open and "idle" by user perception but still at base cadence.
    private func adaptiveInterval(base: UInt64) -> UInt64 {
        let idle = now() &- lastActivityMs
        var mult: UInt64
        #if os(iOS)
        // Aggressive stretch: phone was still warm with 60s base stretch. After 30s idle
        // slow down; after 2 min crawl; after 10 min almost park the radio.
        if idle < 30_000 { mult = 1 }
        else if idle < 120_000 { mult = 4 }
        else if idle < 600_000 { mult = 10 }
        else { mult = 20 }
        #else
        // Mac linked host / always-on relay: shorter idle windows than the old 3/15 min —
        // sample showed main + dozen utility threads contending the engine mutex while the
        // host kept tight sync even when the user was just scrolling.
        if idle < 60_000 { mult = 1 }
        else if idle < 300_000 { mult = 3 }
        else if idle < 900_000 { mult = 6 }
        else { mult = 12 }
        // Hosting a circle relay multiplies background work (mesh, reannounce, media) —
        // stretch further so UI scroll never queues behind that pile-up.
        if RelayHost.shared.serving { mult = max(mult, mult * 2) }
        #endif
        #if os(iOS)
        mult *= ThermalPolicy.intervalMultiplier   // .fair ×2 / .serious+ ×4 — centralized policy
        #endif
        if SettingsStore.shared.dataSaverActive { mult = mult * 2 }
        return base * max(1, mult)
    }

    /// True while the app is on screen. Set from the scene-phase hook.
    ///
    /// The idle stretch above exists to stop a phone cooking itself, and it should keep doing that.
    /// But it measures INTERACTION, not attention: reading the feed without touching it for 30
    /// seconds is "idle", and someone watching the screen waiting for a reply is the most idle user
    /// there is. See `mailboxPollInterval` for what that costs and why the two cadences now differ.
    ///
    /// **Default from the real application state.** A background LAUNCH (content-available push,
    /// VoIP, BGAppRefresh after the process was killed) never fires a `scenePhase` `onChange` — the
    /// system builds the engine with no UI — so a hard-coded `true` left every timer guard and the
    /// Multipeer boot path believing we were on screen. That is how Settings still showed multi-hour
    /// Background time after the 1.4.1 park: parks only run when `setForeground(false)` is called,
    /// and on a pure background launch it never was. Same trap AudioCoordinator already fixed.
    #if os(iOS)
    private(set) var appIsForeground: Bool = {
        // `UIApplication` is ready by the time FeedStore is first touched (delegate launch /
        // SwiftUI body). `.inactive` (e.g. Control Center over us) still counts as "on screen"
        // for our purposes — only `.background` is pocketed.
        UIApplication.shared.applicationState != .background
    }()
    #else
    private(set) var appIsForeground = true
    #endif

    /// Foreground/background transition. Foregrounding also counts as activity — you just came back
    /// to look at something.
    func setForeground(_ on: Bool) {
        guard appIsForeground != on else { return }
        appIsForeground = on
        if on {
            // Foregrounding is activity — you just came back to look at something.
            bumpActivity()
            // Connections from before the phone was put away may be dead without anyone having noticed, and what failed
            // then says nothing about now.
            HavenHTTP.renew(ifOlderThan: 30)
            SharedStore.clearAllHttpUrlBad()
            // Someone is looking again: whatever they posted goes out now, not when its last wait runs out.
            if let engine { MediaBackupQueue.shared.tryAgainNow(engine: engine) }
            // Whatever landed while we were away (silent-push wake, BG refresh) may have been
            // stored without a publish: re-read what is on screen now, not on the next navigation.
            invalidateMessagesCache()
            refresh()
            #if os(iOS)
            // Background launches never open Multipeer (see bringOnline). Give nearby a short
            // discovery window now that someone is actually looking — same 12s budget as cold start.
            nearby?.nudgeDiscovery(parkAfter: 12)
            // The heartbeats were invalidated on the way out, not merely gated — put them back.
            armHeartbeats()
            #endif
            return
        }
        flushPersistIfPending()   // a debounced export must not outlive the process
        #if os(iOS)
        // HARD PARK while pocketed. Stretching the idle multipliers was not enough: any wake that
        // holds a UIApplication background-task assertion (media-backup drain, upload flush,
        // content-available push, BGAppRefresh) also keeps the main runloop alive, so the 15s/30s
        // heartbeats keep firing and re-arm hello fan-out + mailbox LIST for the whole assertion
        // window. That is how Settings shows hours of Background activity with zero real messages
        // — the phone was never permitted to suspend.
        //
        // 1.4.6: also drop live Multipeer sessions (discovery park alone left AWDL/BT warm) and
        // kill the 5s fresh-media retry timer (armed by push-hint media requests during a wake).
        // Push + BGAppRefresh call `slimBackgroundSync` / `pollMailboxNow` directly.
        nearby?.disconnectForBackground()
        armFastMediaTimer(false)
        nextPollDueMs = UInt64.max / 2
        nextSyncDueMs = UInt64.max / 2
        // 1.4.7: STOP the heartbeats, don't just gate them. See `armMailboxTimer`.
        disarmHeartbeats()
        #endif
    }

    #if os(iOS)
    /// Invalidate every repeating timer that exists only to serve a visible app. Nothing here is
    /// needed while pocketed: push + `slimBackgroundSync` own background delivery.
    ///
    /// `liveCallTimer` is deliberately NOT touched — a call that continues while the app is
    /// backgrounded still needs its 3s live-frame poll, and `callActivityChanged` already tears
    /// that down the moment the call ends.
    private func disarmHeartbeats() {
        mailboxTimer?.invalidate(); mailboxTimer = nil
        syncTimer?.invalidate(); syncTimer = nil
    }

    /// Put the heartbeats back when we come on screen. No-op before the engine exists (a cold
    /// background launch foregrounded later re-arms from `startMailboxPolling` / `bringOnline`).
    private func armHeartbeats() {
        guard engine != nil else { return }
        if mailboxTimer == nil { armMailboxTimer() }
        if syncTimer == nil { startSyncTimer() }
    }
    #endif

    /// Re-read `UIApplication.applicationState` and park if we are pocketed. Call at the top of
    /// every background entry point that can boot the engine without a scenePhase transition
    /// (remote-notification, BGAppRefresh, VoIP launch → configure). Cheap no-op when already parked
    /// or actually frontmost.
    func syncForegroundFromSystem() {
        #if os(iOS)
        let front = UIApplication.shared.applicationState != .background
        setForeground(front)
        #endif
    }

    /// How long until the next MAILBOX poll — deliberately not `adaptiveInterval`.
    ///
    /// Both timers used to share one stretch, and that conflated two very different costs. The SYNC
    /// timer's work is a fan-out: hello + roster sealed to every contact, relay re-announce, mesh
    /// dials. That is the radio traffic that cooked phones, and it should keep stretching hard.
    /// The MAILBOX poll is one LIST of our own mailbox — cheap, and the only thing that makes a post
    /// a relay is already holding actually appear on this device.
    ///
    /// Sharing the stretch meant a foregrounded, visible, merely-not-being-tapped app went to a ×4
    /// multiplier after 30 seconds — a 45s base becoming 180s, and ×10 (7.5 min) after two minutes.
    /// That is the "it takes a few minutes after a relay has a copy before it loads into the app"
    /// report, and it is worst exactly when the user is watching. So: while we are ON SCREEN, cap
    /// the poll's stretch hard. Backgrounded, it keeps the full aggressive stretch, because then
    /// nobody is waiting and pushes are what wake us anyway.
    private func mailboxPollInterval(base: UInt64) -> UInt64 {
        let full = adaptiveInterval(base: base)
        guard appIsForeground else { return full }
        #if os(iOS)
        // Thermal pressure still wins: a hot phone stretches regardless of who is looking at it.
        // (`adaptiveInterval` already folded ThermalPolicy in; this only caps the IDLE component.)
        let thermalFloor = base * UInt64(max(1, ThermalPolicy.intervalMultiplier))
        return max(thermalFloor, min(full, base * 2))
        #else
        return min(full, base * 2)
        #endif
    }

    /// Mark "something is happening" → snap both timers back to their tight base cadence immediately.
    func bumpActivity() {
        lastActivityMs = now()
        nextSyncDueMs = 0
        nextPollDueMs = 0
        // Multipeer discovery is NOT re-opened on every scroll — only forceSync / cold start /
        // peer-left rediscovery. That prevented discovery from staying warm all day.
    }

    // Chunked media reassembly: ref → temp file + which chunk indices we've received.
    // 512KB chunks overflowed MultipeerConnectivity's reliable-send buffer (small frames got through, media
    // chunks were silently dropped), so own-device media never arrived over nearby. 32KB transmits reliably
    // over a slow BLE-only link.
    private static let mediaChunkSize = 32 * 1024
    private struct IncomingMedia { let tempURL: URL; let total: Int; var got: Set<Int> }
    private var incoming: [String: IncomingMedia] = [:]

    /// DIAGNOSTIC: how often does this store tell SwiftUI "something changed"?
    ///
    /// Every objectWillChange invalidates EVERY view observing FeedStore — which is every PostCard on
    /// screen, each a ~1,500-line body. The profile said the main thread was 84% framework
    /// (AttributeGraph propagate_dirty / UpdateStack::update) with only 16% of samples containing any
    /// Haven frame: the signature of something dirtying the graph constantly rather than one slow
    /// function. This turns that inference into a number, and a rate per property.
    private var willChangeCount = 0
    private var willChangeSink: AnyCancellable?
    private var propSinks = Set<AnyCancellable>()
    private var pubBy: [String: Int] = [:]

    private init() {
        #if DEBUG
        willChangeSink = objectWillChange.sink { [weak self] _ in
            self?.willChangeCount += 1
        }
        // PER-PROPERTY attribution: which @Published is actually firing, and how often.
        func watch<T>(_ pub: Published<T>.Publisher, _ name: String) {
            pub.dropFirst().sink { [weak self] _ in self?.pubBy[name, default: 0] += 1 }.store(in: &propSinks)
        }
        watch($items, "items"); watch($postTick, "postTick")
        watch($reactionTick, "reactionTick"); watch($online, "online"); watch($circles, "circles")
        watch($internetActive, "internetActive"); watch($nearbyActive, "nearbyActive")
        watch($relayReachable, "relayReachable"); watch($internetReady, "internetReady")
        watch($unseenCircle, "unseenCircle"); watch($unseenMessages, "unseenMessages")
        watch($hiddenInActiveCircle, "hiddenInActive")
        // The three that were missing from the census — the 1101x capture attributed only 3 of them.
        watch($activeCircleId, "activeCircleId"); watch($nodeError, "nodeError")
        watch($publishedPostCount, "publishedPostCount")
        // The pill's transitions as they happen (QA `sync_badge_history`). Both publishers fire in
        // willSet, so the NEW value is the one passed in — never re-read the property here.
        BackgroundUploader.shared.$progress.dropFirst().sink { [weak self] p in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recordSyncBadge(circle: self.activeCircleId, progress: p)
            }
        }.store(in: &propSinks)
        $activeCircleId.dropFirst().sink { [weak self] cid in
            MainActor.assumeIsolated { self?.recordSyncBadge(circle: cid, progress: BackgroundUploader.shared.progress) }
        }.store(in: &propSinks)
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.willChangeCount > 0 else { return }
                let top = self.pubBy.sorted { $0.value > $1.value }.prefix(5)
                    .map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                let line = "FeedStore published \(self.willChangeCount)x in 5s — \(top)"
                HavenLog.sync(line); ThermalSampler.shared.note("[Census] " + line)
                self.willChangeCount = 0; self.pubBy.removeAll()
            }
        }
        #endif
    }

    /// Initialize the real networked store once (idempotent) and bring the P2P node
    /// online. The feed works offline too; the node just enables real delivery.
    /// Re-initialize for a different identity (e.g. after restoring from a transfer code).
    /// Tears down the old engine, networking, and on-disk state, then configures fresh.
    /// `liveStateIsIncoming`: the live file already belongs to the incoming identity — the
    /// locked-launch case, where a throwaway engine booted over the real identity's state and
    /// `reloadIfTemporary` now swaps the real identity back in. Shelving it would strand it.
    func reconfigure(seed: Data, liveStateIsIncoming: Bool = false) {
        // Captured BEFORE teardown: callers save the incoming seed first, so the keychain already
        // names the NEW identity — only the running engine still knows whose state is on disk.
        let outgoingHex = cachedAccountHex
        let incomingHex = (try? Account.fromSeed(seed: seed))?.nodeIdHex() ?? ""
        let shelve = !liveStateIsIncoming && (outgoingHex.isEmpty || outgoingHex != incomingHex)
        node = nil
        RelayClients.clearAll()   // cached clients wrap the old node's (now dead) endpoint
        // Stop Multipeer cleanly BEFORE dropping the reference — deinit-time teardown cancels the
        // browser in the same runloop turn it's freed (the Bonjour cancel crash); stop() parks
        // discovery properly and the static retire pool holds the cancelled objects.
        nearby?.stop()
        nearby = nil
        flushPersistIfPending()   // the outgoing engine's last debounced export lands before it goes
        // …and "lands" is asynchronous: that export (or one already in flight) can finish after the
        // shelve below. Route it to wherever the outgoing state now lives, never the live file the
        // incoming identity is about to import.
        retireEngine(to: shelve ? Self.shelfURL(ownerHex: outgoingHex) : stateURL)
        engine = nil
        items.removeAll()
        circles.removeAll()
        // Each identity keeps its OWN engine state file. The outgoing identity's state is shelved under
        // its id and the incoming identity's shelf (if it has one) goes live — so switching A→B→A
        // brings A's posts, DMs and circles back. (This used to be one `haven-feed.prev.json` slot:
        // the second switch overwrote it and nothing ever read it, so switching back came up empty.)
        // A re-configure of the SAME identity (the restore sheets call it right after switching)
        // leaves the live file alone. And RESET the self-sync base: a freshly-adopted identity must
        // not diff against the previous identity's base and tombstone its circles — that bug
        // propagated to the primary and wiped posts.
        if shelve {
            Self.shelveLiveState(ownerHex: outgoingHex)
            Self.unshelveState(ownerHex: incomingHex)
        }
        SelfSyncCoordinator.shared.reset()
        SharedStore.resetSeenMailbox()   // the new identity must not inherit the old ingestion cursor
        RelayHistoryResync.shared.resetJournal()   // …nor the relay-history resync's ingested journal
        // Switch-Flip: identity-scoped bookkeeping must not leak across identities — a stale
        // "account leaf retired" flag would wrongly skip migration for a legacy multi-device account.
        SwitchFlipMigration.clear()
        CircleCreatorStore.clear()
        configure(seed: seed)
    }

    /// How the engine boots (plan §5, Apple column): a SEEDED device (today's path — primary/legacy
    /// link, holds the account master seed) or a SEEDLESS device (S4 — holds only the account public
    /// bundle + its device seed, runs under `HavenSocial.newSeedless` and never signs a roster).
    enum BootMode {
        case seeded(Data)
        case seedless(accountBundle: Data, deviceSeed: Data)
    }

    /// Legacy entry point — unchanged callers keep working. Seedless devices boot via `configure(mode:)`.
    func configure(seed: Data, then: (() -> Void)? = nil) { configure(mode: .seeded(seed), then: then) }

    /// Boot the engine in whichever mode this device is persisted as: seedless (S4 — account public
    /// bundle + device seed) or seeded (account master seed). The single boot entry the app/scene
    /// call sites use so a seedless device never accidentally boots seeded off a throwaway seed.
    func configureForCurrentIdentity(then: (() -> Void)? = nil) {
        if SeedlessState.isEnabled, let bundle = AccountPublicStore.load() {
            configure(mode: .seedless(accountBundle: bundle, deviceSeed: DeviceKeyStore.deviceAccount().secretSeed()), then: then)
        } else if let seed = AccountStore.storedSeed() {
            #if !DEBUG
            // A throwaway seed an older build left in UserDefaults while the Keychain was unreadable.
            // The real seed is readable now, so that one is not this account's identity: drop it.
            UserDefaults.standard.removeObject(forKey: AccountStore.ephemeralSeedKey)
            #endif
            configure(seed: seed, then: then)
        } else {
            #if !DEBUG
            // No readable Keychain seed in a release build means the Keychain is locked or erroring
            // (AccountStore only ever mints a seed on a genuine `.notFound`). Booting a stand-in
            // identity here would import — and then export over — the REAL identity's state file, so
            // stay offline instead and boot once the Keychain answers (app activation / protected data
            // becoming available retry this; see `retryConfigureWhenSeedReadable`).
            HavenLog.net("configureForCurrentIdentity: Keychain seed unreadable — waiting, no stand-in identity")
            if let then { configureCompletions.append(then) }
            retryConfigureWhenSeedReadable()
            return
            #else
            // No keychain seed (locked, missing entitlement on unsigned sim builds, or first-run race).
            // Without a configure(), `online` stays false forever and the feed is a dead Offline shell.
            // Prefer a *stable* fallback seed in UserDefaults so restarts don't mint a new identity
            // (which breaks circle crypto / peer contacts under matrix QA). Keychain remains preferred.
            let udKey = AccountStore.ephemeralSeedKey
            let seed: Data
            if let b64 = UserDefaults.standard.string(forKey: udKey),
               let existing = Data(base64Encoded: b64), existing.count == 32 {
                HavenLog.net("configureForCurrentIdentity: no keychain seed — reusing UserDefaults ephemeral seed")
                seed = existing
            } else {
                HavenLog.net("configureForCurrentIdentity: no keychain seed — minting UserDefaults ephemeral seed")
                var bytes = [UInt8](repeating: 0, count: 32)
                _ = SecRandomCopyBytes(kSecRandomDefault, 32, &bytes)
                seed = Data(bytes)
                UserDefaults.standard.set(seed.base64EncodedString(), forKey: udKey)
            }
            configure(seed: seed, then: then)
            #endif
        }
    }

    private var seedRetryObserver: NSObjectProtocol?
    /// The Keychain (seed or state key) or the protected state file was unreadable at boot. Try again
    /// as soon as protected data is available (iOS) — app activation also re-runs
    /// `configureForCurrentIdentity`.
    private func retryConfigureWhenSeedReadable() {
        #if os(iOS)
        guard seedRetryObserver == nil else { return }
        seedRetryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if let o = self.seedRetryObserver { NotificationCenter.default.removeObserver(o) }
                self.seedRetryObserver = nil
                if self.engine == nil { self.configureForCurrentIdentity() }
            }
        }
        #endif
    }


    /// Booting the engine — constructing it, adopting the device identity, IMPORTING the persisted
    /// state and self-registering — is real work: import_state re-parses every member of every
    /// circle, and each `HavenId::from_bytes` expands an ML-DSA public key through SHAKE. The stall
    /// detector caught exactly that on the main thread at +1s of launch, under the first render
    /// (0.83s: `configure → importState → merge_circle → HavenId::from_bytes → ml_dsa::rej_ntt_poly`).
    ///
    /// The boot runs entirely off the main actor, in two engine passes: `bootEngine` (construct +
    /// identity + import + register) and `postBootPass` (everything `finishConfigure` used to do to
    /// the engine on main — the default circle, the superseded-circle heal, the removal reconcile,
    /// the crypto switches — plus the first read-model snapshot: identity, bundle, profile card,
    /// circles, members, device ids). `finishConfigure` then publishes the snapshot and continues on
    /// the main actor in the same order as before. Until then `engine` is nil — every entry point
    /// guards on it (`engineReady` says so) — and a caller that needs the engine next passes
    /// `then:`, which runs after the boot (immediately when it already exists).
    private var configureInFlight = false
    private var configureCompletions: [() -> Void] = []
    func configure(mode: BootMode, then: (() -> Void)? = nil) {
        guard engine == nil, !configureInFlight else {
            if engine != nil { then?() } else if let then { configureCompletions.append(then) }
            return
        }
        configureInFlight = true
        if let then { configureCompletions.append(then) }
        // Background launch never gets scenePhase — pin the flag from the system before any
        // Multipeer / timer / daily-backfill work below can treat a pocket wake as "on screen".
        syncForegroundFromSystem()
        // Inputs the boot needs, read on the main actor (keychain-backed stores, prefs, the state path).
        let deviceSeed = DeviceKeyStore.deviceAccount().secretSeed()
        let deviceBundle = DeviceKeyStore.deviceBundle()
        let deviceName = DeviceKeyStore.deviceName
        let rosterWire = SeedlessRosterStore.load()
        let stateURL = self.stateURL
        let isDemo = DemoEnv.isDemo
        let inputs = postBootInputs(mode: mode)
        Task(priority: .userInitiated) { @MainActor [weak self] in
            // The friend and block lists are sealed under the same key. An engine without them would take
            // friends for strangers and let blocked people in, so it waits for them as for its own state.
            guard isDemo || PersonalStores.makeReadable() else {
                HavenLog.net("configure: contacts unreadable right now (locked) — not booting; will retry")
                guard let self else { return }
                self.configureInFlight = false
                self.retryConfigureWhenSeedReadable()
                return
            }
            // The persisted state, opened (it is sealed at rest) off the main actor. If it exists but
            // can't be read right now — its key is locked, or the file is protected — do NOT boot:
            // an engine started on "no state" would export over the real one. Retry later instead.
            let loaded: StateLoad = isDemo ? .absent : await Task.detached(priority: .userInitiated) {
                StateVault.shared.load(stateURL)
            }.value
            // Before anything can save over what this boot found: is the history gone while its photos
            // and videos are still here? Then nothing unasked may delete media (MediaSweepGuard).
            if !isDemo, loaded != .unavailable {
                let clearedAt = MediaSweepGuard.clearedAt()
                let missing = await Task.detached(priority: .userInitiated) { () -> Bool in
                    var boot = MediaSweepGuard.Boot(storedMedia: MediaStore.storedFileCount(), clearedAt: clearedAt)
                    if case .absent = loaded { boot.stateAbsent = true }
                    if case .setAside = loaded { boot.setAsideNow = true }
                    let dir = stateURL.deletingLastPathComponent()
                    boot.fileNames = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                    return MediaSweepGuard.historyMissing(boot)
                }.value
                if case .plaintext = loaded {} else { SelfSyncCoordinator.shared.startedEmpty = true }
                if missing {
                    MediaSweepGuard.hold()
                    LostHistory.begin(forLossAt: MediaSweepGuard.heldSince())
                    HavenLog.sync("configure: this device's history is missing beside stored media, unasked media cleanup is on hold")
                }
            }
            // The app was deleted and installed again: the account is still in the Keychain, and so are the
            // relays it used. Or the spare stepped in for a file an older version overwrote: what that
            // version fetched meanwhile is marked as fetched and in neither, so it is read again.
            if !isDemo, case .absent = loaded, LostHistory.restoreRelays() { LostHistory.begin() }
            if !isDemo, StateVault.shared.lastLoadUsedSpare { LostHistory.begin() }
            let stateData: Data?
            switch loaded {
            case .absent:
                stateData = nil
                // A restore onto a new phone brings the identity (escrow) but never the history
                // (state files stay out of backups): explain once that it is syncing back.
                let restoreKey = "haven.restoreHistoryNoticed.v1"
                if BackupPolicy.shouldExplainEmptyRestore(stateAbsent: true,
                                                          restoredToNewDevice: RestoreDetector.wasRestoredToNewDevice && ProfileStore.shared.onboarded,
                                                          alreadyExplained: UserDefaults.standard.bool(forKey: restoreKey)) {
                    UserDefaults.standard.set(true, forKey: restoreKey)
                    NotificationManager.shared.notify(
                        title: "Restoring your history",
                        body: "This is a new phone, so Haven is syncing your messages and photos back from your other devices and relays.",
                        dedupeKey: restoreKey, persist: false)
                }
            case .plaintext(let d, _): stateData = d
            case .setAside(let moved):
                HavenLog.net("configure: state file could not be used — moved aside to \(moved.lastPathComponent), booting without it")
                stateData = nil
                // One calm notice per set-aside file: your history is being re-fetched from your other devices and relays.
                let noticeKey = "haven.stateSetAsideNoticed." + moved.lastPathComponent
                if !UserDefaults.standard.bool(forKey: noticeKey) {
                    UserDefaults.standard.set(true, forKey: noticeKey)
                    NotificationManager.shared.notify(
                        title: "Restoring your history",
                        body: "Haven set aside an older saved copy and is syncing again from your other devices and relays.",
                        dedupeKey: noticeKey, persist: false)
                }
            case .unavailable:
                HavenLog.net("configure: state file unreadable right now (locked) — not booting; will retry")
                guard let self else { return }
                self.configureInFlight = false
                self.retryConfigureWhenSeedReadable()
                return
            }
            // Construction (identity key derivation) is real work too — off the main actor, like
            // every engine call after it.
            let core: HavenSocial? = await Task.detached(priority: .userInitiated) {
                Self.constructEngine(mode: mode)
            }.value
            var engine: Engine?
            var snapshot: BootSnapshot?
            if let core {
                let e = Engine(core)
                let imported = await e.run { s in
                    Self.bootEngine(s, mode: mode, deviceSeed: deviceSeed, deviceBundle: deviceBundle, deviceName: deviceName,
                                    rosterWire: rosterWire, stateData: stateData)
                }
                if !imported {
                    // The file opened, and the core could make nothing of it. This engine is empty, and its
                    // first save would replace that file (and the spare): move it out of the way first.
                    guard await Task.detached(operation: { StateVault.shared.setAsideUnusable(stateURL) }).value else {
                        HavenLog.net("configure: saved state unusable and could not be moved aside, not booting")
                        self?.configureInFlight = false
                        return
                    }
                    HavenLog.net("configure: saved state unusable, moved aside, booting without it")
                    SelfSyncCoordinator.shared.startedEmpty = true
                    MediaSweepGuard.hold()
                    LostHistory.begin()
                }
                snapshot = await e.run { s in Self.postBootPass(s, inputs) }
                engine = e
            }
            guard let self else { return }
            self.configureInFlight = false
            await self.finishConfigure(engine, snapshot: snapshot, mode: mode)
        }
    }

    /// Construct the engine handle for `mode` (no identity adoption, no import — see `bootEngine`).
    nonisolated private static func constructEngine(mode: BootMode) -> HavenSocial? {
        switch mode {
        case .seeded(let seed): return try? HavenSocial(accountSeed: seed)
        case .seedless(let bundle, let dSeed): return try? HavenSocial.newSeedless(accountPublicBundle: bundle, deviceSeed: dSeed)
        }
    }

    /// False: there was a saved state and it could not be imported.
    ///
    /// Identity + import + register, on the engine actor. The ORDER is unchanged from the
    /// synchronous version and matters — see the comments inline.
    nonisolated private static func bootEngine(_ social: HavenSocial, mode: BootMode, deviceSeed: Data, deviceBundle: Data,
                                               deviceName: String, rosterWire: Data?, stateData: Data?) -> Bool {
        let seedless: Bool
        switch mode {
        case .seeded:
            seedless = false
            // Multi-device reachability: iroh discovery is one-owner-per-id, so two devices on the SAME account
            // id collide (the host loses → can't be reached). Resolution:
            //  • The RELAY-HOST device keeps the ACCOUNT id — it's the always-on, reachable mailbox friends dial,
            //    and its in-app relay (shared endpoint) serves on that id. One endpoint, no leak.
            //  • A NON-HOST device takes a per-DEVICE transport id so it never competes with the host for the
            //    account id; friends learn it via the host's roster. (Sealing stays account-based either way.)
            // Per-INSTANCE identity: every client instance takes its OWN unique transport/relay id
            // (DeviceKeyStore — unique per install), so any number of clients can run under ONE account id
            // without colliding on iroh discovery. The account id is the IDENTITY only (signing + the
            // contact card friends pin), never a transport address. Each client hosts its relay on its own
            // id; friends reach each via the circle's relay list (the set of these ids).
            _ = social.useDeviceIdentity(deviceSeed: deviceSeed)
        case .seedless:
            seedless = true
            // The engine runs under the DEVICE key with the account PUBLIC bundle as its trust anchor.
            // `newSeedless` adopts the device identity internally, so no separate useDeviceIdentity call.
            // Reinstall the primary-signed roster wire we persisted at enrollment (VERBATIM, incl. the
            // SeedDropCapability trailer) so this device is authorized + rebroadcasts the exact bytes.
            if let rosterWire, !rosterWire.isEmpty { _ = social.ingestRosterWire(wire: rosterWire) }
        }
        // Demo mode reseeds a fresh deterministic dataset on every launch, so it must NOT load
        // (or, later, persist) engine state — otherwise the synthetic posts/DMs/contacts compound
        // across the many per-scene launches the screenshot harness makes.
        // `stateData` is nil in demo mode and when there is no (readable) state file.
        var imported = true
        if let stateData {
            let r = social.importStateChecked(data: stateData)
            imported = r.usable
            if r.unread > 0 { HavenLog.net("configure: \(r.unread) part(s) of the saved state are from another version, kept unread") }
        }
        // Self-register THIS device AFTER importing persisted state. Registering first wrote a fresh
        // v1 roster that import_state's higher-version-wins restore then CLOBBERED with the persisted
        // roster — so if that roster carried a (stale) revocation of our own device id, the device
        // never effectively re-registered and stayed revoked forever (friends wouldn't dial us, and
        // the re-register/re-revoke flip-flop rotated every circle epoch on each launch).
        // Registering against the imported roster makes the re-authorization an explicit,
        // version-bumped update that propagates (see DeviceList::merge).
        // SEEDLESS: skip it entirely — a seedless device has no account key to sign a roster with
        // (register_device returns empty; the primary is the sole roster authority, plan §2.2 A1). Its
        // authorization comes from the primary-signed roster wire ingested above.
        if !seedless {
            _ = social.registerDevice(deviceBundle: deviceBundle, name: deviceName,
                                      createdAt: UInt64(Date().timeIntervalSince1970))
        }
        return imported
    }

    /// Main-actor state the post-boot engine pass needs, snapshotted before it runs.
    private struct PostBootInputs {
        var seedless = false
        /// Holds the account master seed (may create the default circle, pin creators, retire the leaf).
        var seedHolder = false
        var keepMyPosts = true
        var activeCircleId = "default"
        var deletedCircleIds = Set<String>()
        /// "<circleId>|<hex>" client-side severances (`ConnectionsStore.circleRemovals`).
        var circleRemovals = Set<String>()
        /// Circles this account created (`CircleCreatorStore`) — the ones whose creator pin is re-applied.
        var createdCircleIds = Set<String>()
        var contactIds: [String] = []
        var profile: (name: String, bio: String, link: String, avatar: String, emoji: String) = ("", "", "", "", "")
        /// §1 migration gate: not yet flagged retired, roster enabled — see `postBootPass`.
        var tryRetireAccountLeaf = false
    }
    /// What the post-boot pass hands back: the read model's first snapshot plus what it changed.
    private struct BootSnapshot {
        var accountHex = ""
        var deviceHex = ""
        var bundle = Data()
        var profileCard = Data()
        var photolessCard = Data()
        var circles: [CircleInfoFfi] = []
        var members: [String: [String]] = [:]
        var deviceIds: [String: [String]] = [:]
        var activeSuccessor: String?
        var createdDefaultCircle = false
        /// Superseded circles left behind (legacy id → successor) — tombstoned on main.
        var healedSuperseded: [(legacy: String, successor: String?)] = []
        var healedRemovals = 0
        /// §1 migration outcome: the roster wire to rebroadcast when the leaf was retired just now,
        /// and whether it was found already retired.
        var retiredLeafWire: Data?
        var leafAlreadyRetired = false
    }
    private func postBootInputs(mode: BootMode) -> PostBootInputs {
        var i = PostBootInputs()
        if case .seedless = mode { i.seedless = true }
        i.seedHolder = AccountStore.storedSeed() != nil
        i.keepMyPosts = SettingsStore.shared.keepMyPosts
        i.activeCircleId = activeCircleId
        i.deletedCircleIds = CircleDeletionStore.deletedIds()
        i.circleRemovals = ConnectionsStore.shared.circleRemovals
        i.createdCircleIds = CircleCreatorStore.createdIds()
        i.contactIds = ContactsStore.shared.contacts.map(\.idHex)
        let ps = ProfileStore.shared
        i.profile = (name: ps.displayName.isEmpty ? "Someone" : ps.displayName, bio: ps.bio, link: ps.link,
                     avatar: ps.avatarBase64, emoji: ps.emoji)
        i.tryRetireAccountLeaf = !i.seedless && !SwitchFlipMigration.accountLeafRetired
            && i.seedHolder && DeviceRosterManager.shared.isEnabled
        return i
    }

    /// Everything `finishConfigure` used to do to the engine on the main actor, in the same order,
    /// plus the first read-model snapshot. One engine pass, off-main.
    nonisolated private static func postBootPass(_ s: HavenSocial, _ i: PostBootInputs) -> BootSnapshot {
        var out = BootSnapshot()
        s.setKeepOwnPosts(on: i.keepMyPosts)   // apply the archive preference
        // A brand-new identity must have its own "default" circle to post into. The "default"
        // circle ("Your circle") was only ever created as a side effect of accepting your first
        // connection, which left a brand-new user's very first post silently dropped — `post` on a
        // circle the engine doesn't hold returns nil and the composer clears with nothing to show.
        // Seed-holders only; a seedless device receives it from the primary's roster sync.
        let me = s.myNodeHex()
        if i.seedHolder, !s.circles().contains(where: { $0.id == "default" }) {
            s.createCircle(id: "default", name: "Your circle")
            _ = s.setCircleCreator(circleId: "default", accountHex: me)
            out.createdDefaultCircle = true
        }
        // The superseded-circle heal (see `reloadCircles`) — the tombstones are written on main.
        for legacy in s.supersededCircleIds() where !i.deletedCircleIds.contains(legacy) {
            let succ = s.circleSuccessor(circleId: legacy)
            s.leaveCircle(id: legacy)
            out.healedSuperseded.append((legacy, succ))
        }
        // Self-heal old-build damage. A build BEFORE the authoritative-tombstone fix could re-add a
        // member you'd removed — the automatic add cleared the ENGINE tombstone while the CLIENT
        // tombstone stayed set. The result: the member is hidden in the UI (client filter) yet still
        // lives in the engine's member list, so posts/sealing/roster still treat them as present and
        // it "never sticks". Purge any engine member that's still client-tombstoned — re-running the
        // removal that was undone. Idempotent; a no-op once the fleet is on the fixed build.
        for key in i.circleRemovals {
            guard let bar = key.firstIndex(of: "|") else { continue }
            let circleId = String(key[key.startIndex..<bar])
            let hex = String(key[key.index(after: bar)...])
            guard !circleId.isEmpty, !hex.isEmpty else { continue }
            if s.contactNodeIds(circleId: circleId).contains(hex) {
                s.removeFromCircle(circleId: circleId, nodeHex: hex)   // purge + re-tombstone in the engine
                out.healedRemovals += 1
            }
        }
        // Switch-Flip 1.0.7 (docs/SWITCH-FLIP-1.0.7.md): re-apply the NON-PERSISTED crypto switches
        // every launch (§3/§4/§2/§5). Every switch is gated in core — a circle stays byte-identical
        // to 1.0.6 until its whole membership is capable — so this is safe to run unconditionally. A
        // seedless device sets keying + DM live-lanes but never the primary-only ops (seed-drop
        // retirement, account-leaf migration): the primary that holds the account key owns those.
        // §3 MLS keying master switch — every device (off→shadow→live handled by the all-joined gate).
        s.setMlsKeying(on: true)
        // §4 seed-drop retirement — PRIMARY only (a seedless device holds no bare account key to drop).
        if !i.seedless { s.setSeedDropRetire(on: true) }
        // MY OWN posts are exempt from the auto-delete window. That window exists so a member's disk
        // is not filled by OTHER people's history — my own feed is my archive, and aging it out is
        // data loss rather than a storage policy. The core has always honoured this in
        // `purge_expired`, and documents the app as owning the toggle, but no platform ever called
        // it, so it was false everywhere. Apple only escaped the consequence because its retention
        // is per-circle and defaults to off; desktop applies one global window and silently ate an
        // entire backdated Instagram import.
        s.setKeepOwnPosts(on: true)
        // §2 creator authority root + §5 DM live-ratchet lanes, re-marked for every current circle.
        for c in s.circles() {
            // §5 mark dm: circles as per-message forward-secrecy lanes (consulted only once keying-live;
            // a no-op for content while the master switch/gate is unmet, so feed circles stay epoch-keyed).
            if c.id.hasPrefix("dm:") { s.setCircleLiveLane(circleId: c.id, on: true) }
            // §2 pin the creator on circles I own — the PRIMARY issues the self-grant that propagates the
            // pin on the control lane. The default "My Circle" is always mine. A seedless device can't
            // sign the grant, so it leaves creator-pinning to the primary and learns it via that grant.
            if !i.seedless, c.id == "default" || i.createdCircleIds.contains(c.id) {
                _ = s.setCircleCreator(circleId: c.id, accountHex: me)
            }
        }
        // §1 MIGRATION — retire the bare account leaf so the roster reaches the DEVICE-ONLY shape that
        // live MLS keying and account-key retirement require. Gated + idempotent in core (a no-op until
        // the fleet is fully device-capable), and guarded by a one-time flag on main so a migrated
        // roster isn't rebroadcast every launch. Runs only on a seed-holding primary with multi-device
        // enabled; a brand-new device-only install technically never needs it, but the call is
        // harmless there (it just marks the sticky flag).
        if i.tryRetireAccountLeaf {
            if s.retireAccountLeaf() {
                out.retiredLeafWire = s.myDeviceRosterWire()
            } else if s.accountLeafRetired() {
                out.leafAlreadyRetired = true   // already retired on a prior launch / another device
            }
        }
        // The read model's first snapshot.
        out.accountHex = me
        out.deviceHex = s.myDeviceNodeHex()
        out.bundle = s.myBundle()
        out.profileCard = s.mySignedProfile(name: i.profile.name, bio: i.profile.bio, link: i.profile.link,
                                            avatar: i.profile.avatar, emoji: i.profile.emoji)
        if i.profile.avatar.utf8.count > largePhotoBase64 {
            out.photolessCard = s.myPhotolessProfile(name: i.profile.name, bio: i.profile.bio, link: i.profile.link,
                                                     emoji: i.profile.emoji)
        }
        out.circles = s.circles()
        var accounts = Set(i.contactIds.map { $0.lowercased() })
        accounts.insert(me.lowercased())
        for c in out.circles {
            let m = s.contactNodeIds(circleId: c.id)
            out.members[c.id] = m
            for a in m { accounts.insert(a.lowercased()) }
        }
        for a in accounts where !a.isEmpty { out.deviceIds[a] = s.deviceNodeIdsFor(accountHex: a) }
        out.activeSuccessor = s.circleSuccessor(circleId: i.activeCircleId)
        return out
    }

    /// The main-actor half of `configure`: publish the engine and its first snapshot, then
    /// everything that used to follow the boot, in the same order.
    private func finishConfigure(_ booted: Engine?, snapshot: BootSnapshot?, mode: BootMode) async {
        defer {
            let done = configureCompletions
            configureCompletions.removeAll()
            for f in done { f() }
        }
        let seedless: Bool
        if case .seedless = mode { seedless = true } else { seedless = false }
        engine = booted   // the didSet drops the read model; the snapshot below refills it
        if let snapshot {
            cachedAccountHex = snapshot.accountHex
            if !snapshot.accountHex.isEmpty, !DemoEnv.isDemo {
                UserDefaults.standard.set(snapshot.accountHex, forKey: Self.lastAccountHexKey)
                StateVault.shared.historyOwner = HistoryCopy.tag(snapshot.accountHex)
            }
            cachedDeviceHex = snapshot.deviceHex
            cachedBundle = snapshot.bundle
            cachedProfileCard = snapshot.profileCard
            cachedPhotolessCard = snapshot.photolessCard
            HavenLog.net("configure\(seedless ? " SEEDLESS" : "") account=\(myNodeHex.prefix(10)) instance=\(myDeviceNodeHex.prefix(10))")
            if snapshot.createdDefaultCircle { CircleCreatorStore.markCreated("default") }
        }
        bumpActivity()   // seed activity NOW so launch starts at tight cadence (not instant max backoff)
        loadLastHeard()   // so "last seen" survives an app restart
        if let snapshot {
            // Publish circles + members + device ids from the boot pass (what `refreshCircles` /
            // `warmCircleMembersCache` used to read on main), and apply what the pass changed.
            applyCirclesRead(CirclesRead(circles: snapshot.circles, members: snapshot.members,
                                         healed: snapshot.healedSuperseded, activeSuccessor: snapshot.activeSuccessor))
            // Reopen the circle this account was in, BEFORE the first mailbox pass reads
            // `activeCircleId` to decide which circle it pulls and paints first.
            if !DemoEnv.isDemo, !snapshot.accountHex.isEmpty {
                activeCircleId = LaunchOrder.restoredActiveCircle(
                    saved: UserDefaults.standard.string(forKey: Self.activeCircleKey(snapshot.accountHex)),
                    current: activeCircleId, circleIds: circles.map(\.id),
                    isDeleted: { CircleDeletionStore.isDeleted($0) })
            }
            adoptDeviceIds(snapshot.deviceIds)
            scheduleDMIntruderPurge()   // clean DM membership, as every circles read does (off-main)
            if snapshot.createdDefaultCircle || snapshot.healedRemovals > 0 { persist() }
            if let wire = snapshot.retiredLeafWire {
                SwitchFlipMigration.accountLeafRetired = true
                // Rebroadcast the now device-only roster wire to my own devices (and, via the normal
                // circle / self-sync roster export, to friends) — higher-version-wins supersedes the legacy roster.
                if !wire.isEmpty { sendToMyDevices(27, wire) }   // type-27 = signed device-roster announce
                HavenLog.net("switch-flip: retired bare account leaf → device-only roster rebroadcast")
            } else if snapshot.leafAlreadyRetired {
                SwitchFlipMigration.accountLeafRetired = true   // record the flag so we stop retrying
            }
        }
        // Paint the feed FIRST. The one-time DM warm (every DM's feed decoded in one engine pass into
        // the read model, then the unread-badge count) used to be AWAITED before this — so the feed
        // the user is looking at waited on decoding every conversation they have. refresh() queues
        // its engine read now; the warm follows it on the engine, off the launch path (badges land a
        // beat later, which nobody can see; the empty feed, everyone could).
        refresh()
        // `dm_warmup_done` marks a warm that DID something. With no DM threads it returns at once —
        // stamping that instant made "the feed did not wait on the warm" a coin-flip between two
        // unrelated main-actor hops (e2e `launch`: feed 2386 ms vs a no-op "warm" at 2384 ms).
        Task { @MainActor [weak self] in
            if await self?.warmDMThreads() == true { QaLaunch.mark("dm_warmup_done") }
        }
        // Media-backup drain holds a UIApplication assertion. On a pocket cold launch (push /
        // BGAppRefresh) the wake path already runs one budgeted pass via slimBackgroundSync —
        // starting another here stacks assertions and keeps the process warm for the whole drain.
        // Foreground open: finish mid-flight uploads so the user sees them land.
        for p in HeldPostStore.shared.items { MediaBackupQueue.shared.learnItems(p.media, circleId: p.circleId) }
        if appIsForeground, let engine { MediaBackupQueue.shared.drainPersisted(engine: engine) }
        PostOutbox.shared.resume()   // posts that were still being prepared when Haven was last quit
        BackgroundPosting.shared.askAgain()   // iOS ended what kept them going along with Haven
        giveUpUnusedUploads()
        await seedDemoIfNeeded()   // HAVEN_DEMO=1 only — PII-free synthetic dataset for screenshots
        restoreReassemblies()   // pick half-finished media transfers back up instead of restarting them
        // Reclaim leaked produce/reassembly scratch every launch (an interrupted big-video export or a
        // failed reassembly leaves mint_/incoming_ behind — invisible to Manage media, but counted in
        // storage). Off-main, and only touches scratch untouched for an hour. Partials belonging to a
        // live reassembly are spared (see sweepStaleScratch) — restoring them first is what makes
        // resume real: without it this sweep deleted the 99%-complete file every launch.
        Task.detached(priority: .utility) {
            HistoryCopy.expire(in: Self.liveStateURL.deletingLastPathComponent())
            let f = MediaStore.sweepStaleScratch()
            if f.files > 0 { HavenLog.sync("media scratch sweep: freed \(f.bytes)B across \(f.files) files") }
            // Saves the app was closed in the middle of. While history is missing they may hold it.
            if !MediaSweepGuard.isHeld() {
                let n = StateAtRest.removeInterruptedSaves(in: Self.liveStateURL.deletingLastPathComponent())
                if n > 0 { HavenLog.sync("state: removed \(n) unfinished save(s)") }
            }
            // tmp/ leaked every picked video, recording and export for months (49.5 GB on the
            // owner's phone, 2026-10-02) — reclaim anything a previous process left > 24h ago.
            // macOS: only inside the sandbox container (a non-sandboxed tmp is shared per user).
            #if os(macOS)
            let sweepTmp = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
            #else
            let sweepTmp = true
            #endif
            if sweepTmp {
                let t = TempSweep.sweep()
                if t.removed > 0 { HavenLog.sync("tmp sweep: freed \(t.bytes / 1_048_576) MB across \(t.removed) items") }
            }
            Self.migrateLegacyKithData()
            // Backup exclusion for the state files + media store and the sealing key's class, re-
            // asserted every launch (covers existing installs and anything a write left unflagged).
            if !DemoEnv.isDemo { StateVault.applyBackupPolicy() }
        }
        #if DEBUG
        CallManager.shared.debugSimulateIncomingRing()   // HAVEN_RING_TEST=1 only — bounded-ring self-test
        #endif
        guard !HavenNet.offline else { return }
        bringOnline()
        startMailboxPolling()
        if let engine { MediaRecovery.runOnceIfNeeded(engine: engine) }   // one-time re-seal of my 1.0.7-era media
        ingestPushInbox()   // drain any events delivered inline by push while we were away
        LostHistory.resume()   // this device's history was lost: go on reloading it
        RelayMailboxStore.shared.purgeStale()   // erase relays inactive AND unseen > 7 days (config else survives)
        RelayHost.shared.startIfEnabled()   // resume serving as the circle's relay if toggled on
        PresignStore.shared.remintAllOwned()   // refresh any S3 pre-signed pools I own
        // Ensure already-posted content is in the mailbox — at most once a day, not every launch.
        // This ran unconditionally at startup, and (before deterministic envelopes) every run
        // re-sealed the whole history into brand-new bytes → a NEW mailbox key per event per
        // launch. One real circle had accumulated ~6700 mailbox entries for 88 events, and every
        // cold start re-pulled + re-verified all of them — the 30-second circle-feed cold start.
        // New-relay adoption and share-history still backfill immediately (their own call sites).
        // Daily full-history re-assert is foreground work: on a pocket wake it is a multi-minute
        // seal+upload storm under a background assertion. Push / slimBackgroundSync cover delivery.
        if appIsForeground {
            dailyMailboxRefreshIfDue()
            // Retry posts that didn't reach the mailbox. Pocket boots leave this to the push /
            // BGAppRefresh handler (one flush under its own assertion, then suspend).
            Task { await BackgroundUploader.shared.flush() }
        }
        ScheduledStore.shared.start()   // one-shot arm only if anything is queued; cheap when empty
        syncHeldEvents()
        announceWatchablePosts()        // a video that finished uploading while Haven was closed
        resumeHeldAlerts()
        // A real network-path transition (Wi-Fi↔cellular, VPN toggle, sleep/wake) strands every
        // live lane on dead sockets and leaves relay/blob backoffs grown against the old path —
        // with the DERP set unchanged, nothing recovered until the user relaunched the app.
        NotificationCenter.default.addObserver(forName: LowDataMonitor.pathChangedNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.noteNetworkPathChanged() }
        }
    }

    /// Once a day: re-assert everything I authored — upload anything a mailbox never saw AND
    /// TOUCH-refresh what it already holds, so relay-side mailbox GC (30-day TTL) keeps my live
    /// entries while legacy duplicates/stale-epoch copies age out. Checked at launch and from the
    /// 30s poll timer, so an always-open Mac (weeks between relaunches) still refreshes on time.
    private func dailyMailboxRefreshIfDue() {
        let backfillKey = "haven.lastMailboxBackfillAt"
        guard Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: backfillKey) > 86_400 else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: backfillKey)
        backfillMailbox(circleIds: circles.map(\.id))
        // A roster change moves the circle epoch, and content sealed under the PREVIOUS one is
        // unreadable to anyone who joins or advances past it. The full bundle re-seals my history
        // under the new epoch — the mechanism already existed, nothing triggered it here, so the
        // repair waited for the next periodic backfill (posts invisible to a peer for a whole run).
        NotificationCenter.default.addObserver(forName: SharedStore.rosterEpochChangedNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            // The observer block is @Sendable, so the compiler cannot see that `queue: .main` already
            // delivers it on the main thread; hop explicitly before touching the store's state.
            Task { @MainActor in
                guard let self else { return }
                let now = Date()
                guard now.timeIntervalSince(self.lastEpochReseal) > 30 else { return }   // coalesce bursts
                self.lastEpochReseal = now
                self.backfillMailbox(circleIds: self.circles.map(\.id))
            }
        }
    }

    // MARK: - Demo seeding (HAVEN_DEMO=1 only — PII-free synthetic content for screenshots)

    /// The engine, exposed so `DemoSeeder` can drive the real seal→open→feed pipeline with synthetic
    /// friend identities (on the engine actor, like everything else). Nil until `configure` has run.
    var demoEngine: Engine? { engine }
    /// Save the seeded state (private `persist` wrapper for `DemoSeeder`).
    func demoPersist() { persist() }
    private func seedDemoIfNeeded() async {
        guard DemoEnv.isDemo, engine != nil else { return }
        await DemoSeeder.seed(feed: self)
        // Present the offline demo as a healthy, connected circle for the hero shots.
        online = true
        internetActive = true
        relayReachable = true
        // UI test: a handoff waiting on "my other device" (offline, so it never answers) to cancel.
        if DemoEnv.scene == .handoff { HistoryHandoff.shared.requestHistory(reason: "demo scene") }
    }

    private var liveCallTimer: Timer?
    private func startMailboxPolling() {
        mailboxTimer?.invalidate()
        liveCallTimer?.invalidate()
        liveCallTimer = nil   // callActivityChanged below re-arms it only while a call exists
        // Linked Mac host recovery: re-queue DM mailbox keys that were stuck "seen" with no peer keys.
        // Also force a self-sync pass so device rosters / circle state from the primary land before
        // we re-open the re-queued commits (linked seedless Mac often needs the primary's roster).
        SharedStore.repairLinkedHostMailboxSeenOnce()
        // Hello-lane recovery: forget hello seen-cursors claimed under the old claim-everything
        // filter, so invites swallowed by the wrong device become claimable again.
        SharedStore.repairHelloSeenOnce()
        SharedStore.repairStormBurnedSeenOnce()
        // Publish every circle's epoch HEAD (my roster + current key commit) on EVERY launch.
        // Heads already ride each post, but a member who hasn't posted since a relay was adopted,
        // recovered, or GC-swept never re-offers the commit — and every event of theirs sealed
        // under that epoch buffers forever on peers polling that relay (the content blackout).
        // Cheap: the commit is cached until the epoch/recipients change, and the per-(relay,key)
        // upload marks make repeat launches a set-lookup no-op.
        if let engine {
            // Engine read OFF the main actor: this ran synchronously on main at the exact moment the
            // launch feed rebuild holds the engine mutex (stall detector, 2026-09-01).
            let cids = circles.map(\.id)
            Task { @MainActor in
                let heads: [(String, [Data])] = await engine.run { s in
                    cids.map { ($0, s.exportEpochHead(circleId: $0)) }
                }
                guard await self.durableKeyState(engine, within: Self.keyStateBackground) else { return }   // a head can carry a freshly rotated key commit
                for (cid, envs) in heads {
                    for head in envs { BackgroundUploader.shared.enqueue(circleId: cid, env: head, maintenance: true) }
                }
            }
        }
        // Foreground cold start: pull immediately so the open feed is not empty. Background launch
        // (push / BGAppRefresh) lets the caller drive a single slimBackgroundSync / pollMailboxNow
        // and then suspend — starting a full self-sync fan-out here re-opens the heat path.
        if appIsForeground {
            forceSelfSyncNextPoll()
            pollMailboxNow()
        } else {
            // Park due-gates so the heartbeats we arm below are pure integer compares until
            // setForeground(true). (They also early-return on !appIsForeground.)
            nextPollDueMs = UInt64.max / 2
            nextSyncDueMs = UInt64.max / 2
        }
        armMailboxTimer()
    }

    /// Arm (or re-arm) the mailbox heartbeat. Split out of `startMailboxPolling` so backgrounding can
    /// **invalidate** the timer outright and foregrounding can put it back, without re-running the
    /// one-shot seen-set repairs and epoch-head publish at the top of `startMailboxPolling`.
    ///
    /// 1.4.7: an early-`return` guard inside the timer body was not enough. A repeating `Timer` on the
    /// main runloop is a scheduled *wakeup*: for as long as any assertion (upload flush, media backup,
    /// push wake, BGAppRefresh grant) keeps the process unsuspended, these fired every 15s/30s and
    /// hopped the main actor just to compare two integers and return. Invalidate them instead — a
    /// pocketed Haven should have nothing at all scheduled.
    func armMailboxTimer() {
        mailboxTimer?.invalidate()
        mailboxTimer = nil
        // HAVEN_NO_NET: `configureForCurrentIdentity` returns before `startMailboxPolling()`, but
        // `setForeground(true) → armHeartbeats()` re-arms both heartbeats on every foreground
        // transition and never passed through that guard — which is exactly how a UI-test run
        // ended up doing live mailbox LISTs and hello fan-outs against relays left on the
        // simulator's disk. The transports refuse now; don't schedule the wakeups either.
        guard !HavenNet.offline else { return }
        #if os(iOS)
        // A cold BACKGROUND launch (content-available push, VoIP, BGAppRefresh after a kill) runs
        // `startMailboxPolling` with no scenePhase ever arriving. Arming here would schedule a 15s
        // runloop wakeup for the whole grant window. `setForeground(true)` re-arms when we're seen.
        //
        // The live-call poll is armed BEFORE that guard: a PushKit VoIP launch brings the app up
        // in the background precisely so a call can ring, and it needs its 3s frame poll there.
        guard appIsForeground else {
            callActivityChanged(CallManager.shared.callInProgress)
            return
        }
        #endif
        // 10s heartbeat, but the actual poll only runs when due (30s base, stretching when idle).
        #if os(iOS)
        // 45s base. Push + activity still force a poll immediately; idle LIST is pure heat.
        //
        // The HEARTBEAT is 15s, not 30s: it does nothing but compare two integers and return unless
        // the poll is actually due, so its cost is noise — but at 30s it quantised every due time up
        // by as much as 30 seconds, which is half the interval it was gating. The throttling lives in
        // the due-gate (`mailboxPollInterval`), where it can be reasoned about; the heartbeat only
        // decides how precisely that decision gets honoured.
        let pollHeartbeat: TimeInterval = 15
        let pollBaseMs: UInt64 = 45_000
        #else
        // Host Mac: 45s base while serving — less self-LIST churn against the local mailbox.
        let pollHeartbeat: TimeInterval = RelayHost.shared.serving ? 20 : 15
        let pollBaseMs: UInt64 = RelayHost.shared.serving ? 45_000 : 30_000
        #endif
        mailboxTimer = Timer.scheduledTimer(withTimeInterval: pollHeartbeat, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                #if os(iOS)
                // Pocketed → timers are parked. Push / BGAppRefresh own background delivery.
                // (An active call still needs the live-call timer, which is a separate arm.)
                guard self.appIsForeground else { return }
                #endif
                guard self.now() >= self.nextPollDueMs else { return }
                #if os(iOS)
                // When seriously hot, park mailbox LIST entirely until thermal recovers or a push wakes us.
                switch ProcessInfo.processInfo.thermalState {
                case .serious, .critical:
                    self.nextPollDueMs = self.now() + 120_000
                    return
                default: break
                }
                #endif
                // A backlog drain in progress overrides the idle stretch: keep base cadence so
                // 200-per-poll actually finishes (8k keys in ~30 min, not hours).
                self.nextPollDueMs = self.now() + (SharedStore.anyOutstandingBacklog()
                    ? pollBaseMs : self.mailboxPollInterval(base: pollBaseMs))
                self.pollMailboxNow()
                self.dailyMailboxRefreshIfDue()   // long-lived sessions refresh without a relaunch
            }
        }
        // Live-call HTTP poll: ONLY while a call is active (ring/connect/in-call).
        // Field profile 2026-07-22 (Mac host 344, 10.6 GB, 237% CPU; iPhone scorching on open):
        // path-proxy log was ~98% `__live__` LIST — 6–17/sec continuous from idle 12s sweeps of
        // every DM×device hex (and overlapping polls piling up). Invites still land via iroh +
        // APNs/VoIP; HTTP is the fallback lane *during* a call when iroh can't carry SDP/ICE.
        // Armed ONLY while a call exists — CallManager's `active` didSet flips it through
        // callActivityChanged, so the 3s timer no longer wakes the main actor forever just to hit
        // its callInProgress guard. If a call is already up (timer restart mid-call), arm now.
        callActivityChanged(CallManager.shared.callInProgress)
    }

    /// CallManager's call lifecycle hook: arm the live-call HTTP poll on call start, kill it on end.
    func callActivityChanged(_ inProgress: Bool) {
        HeavyWorkMonitor.shared.refresh()   // a call suspends heavy media I/O (HeavyWorkPolicy)
        if inProgress {
            guard liveCallTimer == nil else { return }
            liveCallTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    guard CallManager.shared.callInProgress else { return }
                    await self.pollLiveCallFramesNow()
                }
            }
            Task { @MainActor in await self.pollLiveCallFramesNow() }   // first poll right away
        } else {
            liveCallTimer?.invalidate()
            liveCallTimer = nil
        }
    }

    private var liveCallPollInFlight = false
    /// Offers/answers already applied — see `SdpReplay`.
    private var sdpReplay = SdpReplay()

    /// Pull HTTP-mailbox live-call frames addressed to this device/account and dispatch as inbound frames.
    @MainActor
    func pollLiveCallFramesNow() async {
        guard engine != nil else { return }
        // Hard gate: never LIST __live__ when not in a call. Idle polling was the heat source.
        guard CallManager.shared.callInProgress else { return }
        // One poll at a time — a slow CF LIST of N circles used to stack every 2s tick until the
        // host was doing dozens of concurrent prefix walks (10 GB RSS, main stuck on engine lock).
        guard !liveCallPollInFlight else { return }
        liveCallPollInFlight = true
        defer { liveCallPollInFlight = false }
        var mine = [myNodeHex.lowercased()]
        let dev = myDeviceNodeHex.lowercased(); if dev.count == 64 { mine.append(dev) }
        // Active call only needs the conversation circle(s), not the entire membership graph.
        // Prefer DMs + default (where invites almost always live); cap so a huge roster can't fan out.
        var ids = circles.map(\.id).filter { $0.hasPrefix("dm:") || $0 == "default" }
        if ids.isEmpty { ids = Array(circles.prefix(2).map(\.id)) }
        else if ids.count > 6 { ids = Array(ids.prefix(6)) }
        let frames = await SharedStore.pollLiveCallFrames(circleIds: ids, myHexes: mine)
        for (key, data) in frames {
            guard !data.isEmpty else { continue }
            // Full wire frame: [type][payload] — same shape as iroh inbound.
            handleInbound(data, viaNearby: false, senderDevice: nil)
            SharedStore.markSeenPublic(key)
            HavenLog.call("live-call http-ingest type=\(data[0]) key=\(key.split(separator: "/").last.map(String.init)?.prefix(12) ?? "?")")
        }
    }

    // MARK: - Circles

    /// Re-read the circle list (and every circle's members) and publish. Fire-and-forget for the
    /// synchronous callers; `reloadCircles()` is the awaitable form for a caller that must see the
    /// new list before continuing (self-sync's post-merge pull, the circle mutations).
    func refreshCircles() {
        Task { @MainActor [weak self] in await self?.reloadCircles() }
    }

    /// One circles read, as the engine pass hands it back.
    private struct CirclesRead {
        var circles: [CircleInfoFfi]
        var members: [String: [String]]
        /// Superseded circles the pass left behind (legacy id → successor) — tombstoned on main.
        var healed: [(legacy: String, successor: String?)]
        /// The successor of the active circle, if it has one (consulted when it is tombstoned).
        var activeSuccessor: String?
    }
    private var circlesReloadGeneration: UInt64 = 0
    func reloadCircles() async {
        guard let engine else { circles = []; return }
        scheduleDMIntruderPurge()       // clean DM membership every time we read circles (off-main)
        circlesReloadGeneration &+= 1
        let gen = circlesReloadGeneration
        let deleted = CircleDeletionStore.deletedIds()
        let active = activeCircleId
        let read: CirclesRead = await engine.run { s in
            // A circle I've upgraded (or followed an upgrade off of) is SUPERSEDED — the owned successor
            // carries its name + members + history. The earlier fix only hid it via the per-device
            // `supersededCircleIds()`, which is NOT synced: my Mac (which didn't run the upgrade) kept showing
            // the legacy circle, and additive circle-sync round-trips let it "return" and duplicate. Convert
            // supersession into the SAME synced, LWW deletion tombstone used for deleting a circle — self-sync
            // honors it on every device and can never resurrect it. This also HEALS circles already upgraded
            // before this fix (they get tombstoned on the next read).
            var healed: [(legacy: String, successor: String?)] = []
            for legacy in s.supersededCircleIds() where !deleted.contains(legacy) {
                let succ = s.circleSuccessor(circleId: legacy)   // capture BEFORE leaving (lookup needs the circle)
                s.leaveCircle(id: legacy)                        // drop the duplicate row from the engine
                healed.append((legacy, succ))
            }
            let all = s.circles()
            var members: [String: [String]] = [:]
            for c in all { members[c.id] = s.contactNodeIds(circleId: c.id) }
            return CirclesRead(circles: all, members: members, healed: healed,
                               activeSuccessor: s.circleSuccessor(circleId: active))
        }
        guard self.engine === engine else { return }
        // A newer reload superseded this one: its tombstones still apply (the engine already left
        // those circles), its list does not.
        if circlesReloadGeneration != gen {
            for h in read.healed { CircleDeletionStore.markDeleted(h.legacy) }
            return
        }
        applyCirclesRead(read)
    }
    /// Publish one circles read: tombstone what the pass healed, publish the deduped list, refill
    /// the members cache, and move off a deleted active circle.
    private func applyCirclesRead(_ read: CirclesRead) {
        var changed = false
        for h in read.healed {
            CircleDeletionStore.markDeleted(h.legacy)                 // LWW tombstone → syncs to all my devices
            if activeCircleId == h.legacy, let succ = h.successor { activeCircleId = succ }
            changed = true
        }
        // Belt-and-suspenders: also filter any tombstoned circle that a sync race re-materialized before
        // its own `circle-deleted:` record applied.
        // Dedupe by id — DEFENSIVE, not a fix for an observed bug. Nothing downstream tolerates the
        // same circle twice (`for circle in circles` would fan out, poll and backfill once per copy),
        // and the cost of guaranteeing it here is one Set.
        //
        // Honest note, because the first version of this comment claimed a measured 2-4x duplication:
        // that reading was WRONG. The fan-out log truncates ids with `.prefix(20)`, and a DM id is
        // `dm:<a>-<b>`, so several distinct DM circles sharing a first party printed identically. The
        // log has been widened; the duplicates were never real. Keeps first occurrence, so ordering
        // and the active circle are unchanged.
        var seenCircleIds = Set<String>()
        let list = read.circles.filter { !CircleDeletionStore.isDeleted($0.id) && seenCircleIds.insert($0.id).inserted }
        let listChanged = circles != list
        if listChanged { circles = list }
        adoptMembers(read.members, publish: !listChanged)   // the `circles` assignment already published
        // If I'm still sitting on a superseded/deleted circle (persisted active id, or a sibling's upgrade
        // synced in), move to its successor, else fall back to the default circle rather than a blank feed.
        if CircleDeletionStore.isDeleted(activeCircleId) {
            activeCircleId = read.activeSuccessor ?? "default"
        }
        if changed { persist() }   // leaveCircle mutated the engine; the tombstone must survive relaunch
    }

    /// Evict anyone who isn't one of a DM's two parties (full-id match). Operates directly
    /// on the engine so it can run inside refreshCircles without recursing.
    /// Off the main actor (stall detector, 2026-09-01): the per-DM member reads and the removals run
    /// in one engine pass, and the pass refreshes the members cache for every circle it visits.
    /// `dmCircleAllows` is a pure parse of the circle id, so the whole check is engine-only work.
    ///
    /// The other direction too: a DM opened while the engine didn't hold the person's keys has no member, so
    /// nothing written in it can reach them. Their next handshake usually names only the shared circle, and
    /// that never added them to the DM. Once the engine knows them, the person the DM's id names joins it, and
    /// the greeting that follows makes their Haven answer, which sends them what was written meanwhile. Only
    /// for a current contact who isn't blocked or removed from the thread.
    private var dmPurgeInFlight = false
    private var dmPurgeAgain = false
    private func scheduleDMIntruderPurge() {
        guard let engine else { return }
        guard !dmPurgeInFlight else { dmPurgeAgain = true; return }   // what changed meanwhile still gets its pass
        dmPurgeInFlight = true
        dmPurgeAgain = false
        let me = myNodeHex
        let connections = ConnectionsStore.shared
        let wanted = Set(ContactsStore.shared.contacts.map { $0.idHex.lowercased() })
            .subtracting(connections.blocked.map { $0.lowercased() })
        let removals = connections.circleRemovals
        Task { @MainActor [weak self] in
            let (fixed, joined, members): (Bool, [(cid: String, hex: String)], [String: [String]]) = await engine.run { s in
                var fixed = false
                var joined: [(cid: String, hex: String)] = []
                var members: [String: [String]] = [:]
                let all = s.circles()
                for circle in all {
                    var m = s.contactNodeIds(circleId: circle.id)
                    if circle.id.hasPrefix("dm:") {
                        var purged = false
                        for nodeHex in m where !Self.dmCircleAllows(circle.id, nodeHex) {
                            s.removeFromCircle(circleId: circle.id, nodeHex: nodeHex)
                            purged = true
                        }
                        if purged { fixed = true; m = s.contactNodeIds(circleId: circle.id) }
                    }
                    members[circle.id] = m
                }
                let reachable = wanted.intersection(members.values.joined().map { $0.lowercased() })
                for circle in all where circle.id.hasPrefix("dm:") {
                    let missing = DMParticipants.joinable(circleId: circle.id, me: me, members: members[circle.id] ?? [],
                                                          reachable: reachable)
                        .filter { !removals.contains("\(circle.id)|\($0)") }
                    guard !missing.isEmpty else { continue }
                    for hex in missing { try? s.addExistingToCircle(circleId: circle.id, nodeHex: hex) }
                    let now = s.contactNodeIds(circleId: circle.id)   // the engine may refuse (its own removal mark)
                    members[circle.id] = now
                    joined += missing.filter(now.contains).map { (circle.id, $0) }
                }
                return (fixed, joined, members)
            }
            guard let self else { return }
            self.dmPurgeInFlight = false
            guard self.engine === engine else { return }
            self.adoptMembers(members)
            for j in joined {
                RelayDefaultScope.shared.learn(circleId: j.cid, members: [j.hex])
                self.invalidateSyncBundle(j.cid)   // sealed before they were in it
                self.forceHelloNextSync(j.hex, circleId: j.cid)
            }
            if fixed || !joined.isEmpty { self.persist() }
            if !joined.isEmpty { self.refreshCircles(); self.syncWithContacts() }
            if self.dmPurgeAgain { self.scheduleDMIntruderPurge() }
        }
    }

    var activeCircleName: String {
        displayName(forCircle: activeCircleId)
    }
    /// `activeCircleName` for on-screen titles only: the core names every default circle "My Circle"
    /// (it travels on the wire and into call invites, so it stays English there) — show that untouched
    /// default in the reader's language.
    var activeCircleTitle: String {
        let name = activeCircleName
        return name == "My Circle" ? String(localized: "My Circle") : name
    }

    /// What to SHOW a circle as: my own private nickname if I've set one, else its real name. The
    /// real name is what travels on the wire and what everyone else sees — renaming it for myself
    /// must never rename it for them, so the nickname is resolved only at display time.
    func displayName(forCircle id: String) -> String {
        let real = circles.first { $0.id == id }?.name ?? "My Circle"
        return CircleSettingsStore.shared.displayName(id, real: real)
    }

    func setActiveCircle(_ id: String) {
        guard id != activeCircleId else { return }
        activeCircleId = id
        refresh()
        requestMissingMedia()
    }

    // (A fresh identity's "default" circle is created by the boot pass — see `postBootPass`.)

    // MARK: - Carrying an older circle onto one with a verified owner

    /// Upgrade offers on `circleId` that I haven't followed — "so-and-so says this circle's replacement
    /// is theirs". Verified as genuinely from the signer, but NOT as proof they made the circle; the
    /// user decides. See `CircleUpgradeBanner`.
    func pendingUpgrades(_ circleId: String) async -> [CircleUpgradeOffer] {
        guard let engine else { return [] }
        return await engine.run { $0.pendingCircleUpgrades(circleId: circleId) }
    }

    /// A legacy circle with no verified owner yet — the app can offer to upgrade it, and the offer
    /// card is shown to ANY member (no device records who made a pre-1.0.7 circle; the follow side
    /// names each claimant so members pick the real creator). Excludes owned (`c1`) ids, the personal
    /// `default` circle, and two-party `dm:` threads. The empty-admin check is the core's authoritative
    /// "no owner root yet" signal (`circle_admins`), so this no longer depends on a per-device
    /// created-circles record that legacy circles never had.
    func circleIsUpgradable(_ circleId: String) async -> Bool {
        guard !circleId.hasPrefix(OwnedCircle.prefix), circleId != "default", !circleId.hasPrefix("dm:"),
              let engine else { return false }
        return await engine.run { $0.circleAdmins(circleId: circleId).isEmpty }
    }

    /// Offer to upgrade a circle I made: mints its replacement, carries the members over, and puts the
    /// signed offer on the old circle's lane. Returns the new circle's id.
    @discardableResult
    func offerCircleUpgrade(_ circleId: String) async -> String? {
        guard let engine, let new = await engine.run({ $0.upgradeCircle(legacyCircleId: circleId) }),
              self.engine === engine else { return nil }
        CircleCreatorStore.markCreated(new)   // re-pin the owner on every launch, like any circle I made
        persistUserAction(); await reloadCircles()
        activeCircleId = new
        refresh()
        return new
    }

    /// Follow someone's offer: stand up the replacement and pin them as its verified owner.
    @discardableResult
    func followCircleUpgrade(_ circleId: String, to newId: String) async -> Bool {
        guard let engine, await engine.run({ $0.acceptCircleUpgrade(circleId: circleId, newCircleId: newId) }),
              self.engine === engine else { return false }
        persistUserAction(); await reloadCircles()
        activeCircleId = newId
        refresh()
        return true
    }

    func createCircle(name: String, memberIds: [String] = []) {
        Task { @MainActor in await self.createCircleNow(name: name, memberIds: memberIds) }
    }
    /// The awaitable form (the QA driver dumps after it): the new circle's id once it exists.
    @discardableResult
    func createCircleNow(name: String, memberIds: [String] = []) async -> String? {
        guard let engine else { return nil }
        // Mint a creator-BOUND id: it commits to my account, so every member establishes this circle's
        // creator from the id itself rather than from a claim on the wire. This also pins + announces
        // the creator (the propagating self-grant), so no separate setCircleCreator is needed here.
        let id: String = await engine.run { s in
            let id = s.createCircleOwned(name: name)
            for m in memberIds { try? s.addExistingToCircle(circleId: id, nodeHex: m) }
            return id
        }
        guard self.engine === engine else { return nil }
        // Judge the new circle on its own members from the first instant — never on a snapshot that predates
        // it — so it cannot inherit a friend's default relay in the window before the circles read lands.
        RelayDefaultScope.shared.learn(circleId: id, members: Set(memberIds.map { $0.lowercased() }))
        CircleDeletionStore.markRecreated(id)   // a freshly-created circle is not deleted (LWW)
        // Switch-Flip §2: record it so the pin is re-applied on every launch.
        CircleCreatorStore.markCreated(id)
        for m in memberIds { forceHelloNextSync(m, circleId: id) }   // the grant rides the hello — never warm-skip it
        persistUserAction(); await reloadCircles()
        activeCircleId = id
        refresh()
        if !memberIds.isEmpty { syncWithContacts(force: true) }   // new members: greet now
        nudgeSelfSyncSoon()   // the new circle reaches my other devices in seconds, not minutes
        return id
    }

    /// Lift a member's removal both client-side (the guard set) and in the engine (the authoritative
    /// tombstone) — a DELIBERATE re-add. The add paths refuse a tombstoned member, so this must run
    /// first. Exposed so views outside the store (e.g. ConnectView) can un-ban before re-adding.
    func clearCircleRemovalEverywhere(idHex: String, circleId: String) {
        ConnectionsStore.shared.clearCircleRemoval(idHex, circleId: circleId)
        if let engine {
            Task { @MainActor in await engine.run { $0.clearCircleRemoval(circleId: circleId, nodeHex: idHex) } }
        }
        nudgeSelfSyncSoon()   // the re-add tombstone-lift must beat a sibling's stale removal
    }

    /// Add a known contact to the active circle, then sync so the circle forms on theirs.
    func addContactToActiveCircle(idHex: String) {
        guard let engine else { return }
        let cid = activeCircleId
        ConnectionsStore.shared.clearCircleRemoval(idHex, circleId: cid)  // deliberate re-add un-bans them
        forceHelloNextSync(idHex, circleId: cid)   // the invite rides the hello — never warm-skip it
        Task { @MainActor [weak self] in
            await engine.run { s in
                s.clearCircleRemoval(circleId: cid, nodeHex: idHex)          // …and lift the engine tombstone
                try? s.addExistingToCircle(circleId: cid, nodeHex: idHex)
            }
            guard let self, self.engine === engine else { return }
            self.persistUserAction(); await self.reloadCircles()
            self.syncWithContacts()
            self.nudgeSelfSyncSoon()   // membership change → my other devices
        }
    }

    /// Remove a member from the active (custom) circle only — not a global block. This is durable: the
    /// member is recorded as removed so they can't auto-rejoin on their next handshake, and the core
    /// purges their posts + rotates the circle's epoch so they can't read anything posted afterward.
    func removeFromActiveCircle(_ idHex: String) { removeFromCircle(idHex, circleId: activeCircleId) }

    /// Remove a member from a specific circle — works for "default" (My Circle) too. Removing from the
    /// default circle is legitimate ("remove from My Circle"); the early-return that used to skip it meant
    /// no tombstone was ever written, so the member rejoined on their next handshake/self-sync.
    func removeFromCircle(_ idHex: String, circleId: String) {
        guard let engine else { return }
        ConnectionsStore.shared.removeFromCircle(idHex, circleId: circleId)  // authoritative tombstone: block re-add
        Task { @MainActor [weak self] in
            await engine.run { $0.removeFromCircle(circleId: circleId, nodeHex: idHex) }  // purges their events + rotates epoch
            guard let self, self.engine === engine else { return }
            self.invalidateMessagesCache(circleId)   // their events are gone from the thread too
            self.persistUserAction(); await self.reloadCircles(); self.refresh()
            self.nudgeSelfSyncSoon()   // the removal tombstone reaches my other devices in seconds
            // …and the circle's RELAYS lose them too. A relay only ever added members, so a removed
            // friend kept listing and fetching this circle's mailbox on every relay that had been
            // taught about them. Only the creator may shrink the set (the relay checks), so this is
            // a no-op for circles I don't own.
            if circleId.hasPrefix("c1") { self.enrollMembers(circleId: circleId, force: true, replace: true) }
        }
    }

    /// Rip a member out of EVERY group circle at once — each removal is LWW-tombstoned so they can't
    /// rejoin any of them. This is the "get this person out of everything" action for when removing them
    /// from one circle keeps leaving them in the others. Leaves `dm:` threads alone (deleting a DM is a
    /// separate, destructive choice). Returns how many circles they were pulled from.
    @discardableResult
    func removeFromAllCircles(_ idHex: String) async -> Int {
        guard let engine else { return 0 }
        let removed: [String] = await engine.run { s in
            var out: [String] = []
            for c in s.circles() where !c.id.hasPrefix("dm:") && s.contactNodeIds(circleId: c.id).contains(idHex) {
                s.removeFromCircle(circleId: c.id, nodeHex: idHex)          // purge + engine tombstone + epoch rotate
                out.append(c.id)
            }
            return out
        }
        guard self.engine === engine else { return 0 }
        for cid in removed {
            ConnectionsStore.shared.removeFromCircle(idHex, circleId: cid)  // LWW client tombstone (now())
            invalidateMessagesCache(cid)
        }
        persistUserAction(); await reloadCircles(); refresh()
        if !removed.isEmpty { nudgeSelfSyncSoon() }   // fan the tombstones out to my other devices now
        return removed.count
    }

    // (The launch-time removal reconcile — purging engine members that are still client-tombstoned,
    // old-build damage — runs in the boot pass; see `postBootPass`.)

    /// Rename a circle (the default "My Circle" can be renamed too). Re-syncs so the new name
    /// propagates to members on their next handshake.
    func renameCircle(_ circleId: String, to name: String) {
        guard let engine else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task { @MainActor [weak self] in
            await engine.run { $0.renameCircle(id: circleId, name: trimmed) }
            guard let self, self.engine === engine else { return }
            self.persistUserAction(); await self.reloadCircles()
            self.syncWithContacts()
            self.nudgeSelfSyncSoon()   // the new name reaches my other devices in seconds
        }
    }

    /// Node ids that are members of a circle but NOT in your own contacts — people you can
    /// see in a shared circle and choose to add to your My Circle.
    func nonContactMembers(in circleId: String) -> [String] {
        guard engine != nil else { return [] }
        let mine = Set(ContactsStore.shared.contacts.map { $0.idHex })
        let myHex = myNodeHex
        return cachedMembers(circleId).filter { $0 != myHex && !mine.contains($0) }
    }

    /// Every node id to DIAL to reach a circle's members. The account id is the user-facing contact handle
    /// (QR/invite/verification) — but under the per-device transport it no longer resolves to a node, so we
    /// must dial each member's DEVICE node ids (learned from their signed roster) to actually reach them.
    /// We include the account id too, so a peer still on the pre-device-seed build (account id == node id) is
    /// reachable during cutover. De-duplicated, excludes self (both our account + device ids).
    /// dialTargets fans out to N FFI calls (deviceNodeIdsFor per member) and runs on every 20s sync
    /// tick for every circle — cache per circle for 10s. Rosters/hints change rarely; a fresh hint
    /// (recordDeviceHints) invalidates the cache so a brand-new contact is dialable immediately.
    private var dialTargetsCache: [String: (targets: [String], at: UInt64)] = [:]
    func dialTargets(_ circleId: String) -> [String] {
        guard engine != nil else { return [] }
        if let c = dialTargetsCache[circleId], now() &- c.at < 10_000 { return c.targets }
        // Cache miss: build from the read model (members + device ids). The sync pass pre-seeds every
        // circle from its off-main `SyncReads` snapshot, so this path is the exception, not the 20s
        // tick — and a read-model miss inside it schedules the fill and invalidates this cache when
        // it lands, so a brand-new member becomes dialable within one pass.
        let members = cachedMembers(circleId)
        var deviceIds: [String: [String]] = [:]
        for a in members { deviceIds[a.lowercased()] = cachedDeviceIds(a) }
        return seedDialTargets(circleId, members: members, deviceIds: deviceIds)
    }
    /// The engine-free half of `dialTargets`: build the dial set from already-read members + device
    /// ids, store it in the 10s cache, and kick the directory lookup for members with no dialable id.
    @discardableResult
    private func seedDialTargets(_ circleId: String, members: [String], deviceIds: [String: [String]]) -> [String] {
        let mineAcct = myNodeHex.lowercased()
        let mineDev = myDeviceNodeHex.lowercased()
        var out = [String]()
        var seen = Set<String>()
        func add(_ h: String) { let l = h.lowercased(); if l != mineAcct && l != mineDev && seen.insert(l).inserted { out.append(h) } }
        var undialable = [String]()
        for a in members {
            add(a)                                              // account id (contact handle; reaches old-build peers)
            let devices = deviceIds[a.lowercased()] ?? [a.lowercased()]   // the engine's answer, or its no-roster fallback
            for d in devices { add(d) }                         // their device node ids (actual reach)
            let hints = deviceHints(for: a)
            for h in hints { add(h) }                           // invite-link hints (until their roster lands)
            // Nothing but the account id, which is an identity and not an address: this member is
            // unreachable except through a shared relay. Ask the public directory for their devices.
            if hints.isEmpty, devices.allSatisfy({ $0.lowercased() == a.lowercased() }) { undialable.append(a) }
        }
        dialTargetsCache[circleId] = (out, now())
        if !undialable.isEmpty { resolveMissingDeviceIds(for: undialable) }
        return out
    }

    // MARK: - Account device discovery (relay-optional reachability)

    /// Publish my account → device-id mapping to the public directory, so a contact who holds only
    /// my account id can dial one of my devices with NO relay in common. Fire-and-forget; the
    /// publisher re-publishes on its own TTL for as long as the node lives.
    func publishAccountDevices() {
        guard let node, let engine else { return }
        Task.detached {
            do {
                let ids = try await engine.publishAccountDevices(via: node)
                if !ids.isEmpty { HavenLog.net("discovery published devices=\(ids.count)") }
            } catch {
                HavenLog.net("discovery publish failed: \(error.localizedDescription)")   // additive — never fatal
            }
        }
    }

    /// Accounts we've asked the directory about recently, so a 20s sync tick doesn't re-query a
    /// contact who simply hasn't published (every pre-discovery install — the common case).
    private static let discoveryRetrySecs: UInt64 = 10 * 60 * 1000
    private var discoveryAskedAt: [String: UInt64] = [:]

    /// Look up device ids for contacts we have NO way to dial — no signed roster, no invite hint,
    /// just an account id that isn't a transport address. Without this such a contact is only
    /// reachable through a relay both sides happen to share; with it, two online devices can find
    /// each other and let iroh hole-punch, which is the whole promise of the transport.
    ///
    /// Results land in the same hint store the invite `?d=` ids use — a dial hint, never an
    /// authorization (see `resolve_account_devices`).
    func resolveMissingDeviceIds(for accounts: [String]) {
        guard let node else { return }
        let n = now()
        var ask = [String]()
        for a in accounts {
            let key = a.lowercased()
            if let at = discoveryAskedAt[key], n - at < Self.discoveryRetrySecs { continue }
            discoveryAskedAt[key] = n
            ask.append(a)
        }
        guard !ask.isEmpty else { return }
        Task.detached { [weak self] in
            var learned = false
            for a in ask {
                guard let ids = try? await node.resolveAccountDevices(accountHex: a), !ids.isEmpty else { continue }
                learned = true
                // [weak self] on the INNER closure too: referencing the outer task's captured
                // `self` var from inside another concurrent closure is a Swift 6 error. Re-capturing
                // makes each hop own its reference instead of reaching across.
                await MainActor.run { [weak self] in
                    HavenLog.net("discovery resolved \(a.prefix(8)) devices=\(ids.count)")
                    self?.recordDeviceHints(accountHex: a, deviceIds: ids)
                }
            }
            // A peer we could not reach a moment ago is reachable NOW. Don't make them wait for the
            // next 20s tick and the 45s announce cadence to discover that: sync tight and re-announce
            // our relays immediately, which is the exact thing a peer with no relay in common is
            // missing ("his app refuses to find any of the relays I have enabled").
            if learned {
                await MainActor.run { [weak self] in
                    self?.bumpActivity()
                    self?.reannounceOwnRelay()
                    self?.syncWithContacts()
                }
            }
        }
    }

    // MARK: - Invite device-id hints (roster-bootstrap bridge)

    /// Device ids learned from a contact's INVITE LINK (`?d=` — see InviteHints). They are the only
    /// dialable ids for a device-seed friend until their signed roster (frame 27) arrives, which the
    /// hint itself makes possible: without it neither side can deliver anything to the other.
    private let deviceHintsKey = "haven.contact.deviceHints"
    /// Decoded-once mirror of the `deviceHintsKey` dictionary. The DEBUG stall detector's file sink
    /// (Caches/HavenStalls.log, 2026-09-01) caught the remaining foreground freeze right here:
    /// `contactDeviceHints.getter → _dictionaryDownCastConditional → swift_dynamicCast`, repeated
    /// 0.40–0.50s main-thread blocks reached from `deviceHints(for:)` inside `sendIroh` — the getter
    /// re-read the NSDictionary out of UserDefaults (cfprefsd) and conditionally bridged the whole
    /// thing to `[String: [String]]` on the main actor on EVERY iroh send. The setter below is the
    /// only writer, so the mirror is decoded on first read and kept in step on write: each lookup is
    /// now an O(1) native dictionary read with no bridging. Semantics are unchanged (absent or
    /// undecodable → `[:]`; every write still lands in UserDefaults).
    private var contactDeviceHintsCache: [String: [String]]?
    private var contactDeviceHints: [String: [String]] {
        get {
            if let cached = contactDeviceHintsCache { return cached }
            let decoded = (UserDefaults.standard.dictionary(forKey: deviceHintsKey) as? [String: [String]]) ?? [:]
            contactDeviceHintsCache = decoded
            return decoded
        }
        set {
            contactDeviceHintsCache = newValue
            UserDefaults.standard.set(newValue, forKey: deviceHintsKey)
        }
    }
    func recordDeviceHints(accountHex: String, deviceIds: [String]) {
        guard !deviceIds.isEmpty else { return }
        let key = accountHex.lowercased()
        var m = contactDeviceHints
        var cur = m[key] ?? []
        let before = cur
        for d in deviceIds.map({ $0.lowercased() }) where d.count == 64 && !cur.contains(d) { cur.append(d) }
        guard cur != before else { return }   // no-op for already-known hints (fires per hello)
        m[key] = Array(cur.suffix(8))
        contactDeviceHints = m
        dialTargetsCache.removeAll()   // a new hint must be dialable immediately, not in 10s
    }
    private func deviceHints(for accountHex: String) -> [String] {
        contactDeviceHints[accountHex.lowercased()] ?? []
    }

    /// Fresh evidence a peer is reachable NOW — a friend added or approved, a hello from them just
    /// arrived: clear the iroh dial backoff on every id we would dial them on. The gate (2→30 min on
    /// mobile) was armed while they were offline or not yet up, and nothing ever forgave it, so a
    /// brand-new friend could sit out half an hour of "unreachable" after both sides were online.
    func forgiveDials(accountHex: String, extra: [String] = []) {
        guard let node else { return }
        let acct = accountHex.lowercased()
        var ids: Set<String> = [acct]
        for d in deviceIdsCache[acct] ?? [] { ids.insert(d.lowercased()) }
        for h in deviceHints(for: acct) { ids.insert(h.lowercased()) }
        for e in extra { ids.insert(e.lowercased()) }
        let mine: Set<String> = [myNodeHex.lowercased(), myDeviceNodeHex.lowercased()]
        for id in ids where id.count == 64 && !mine.contains(id) { _ = node.forgiveDial(nodeHex: id) }
    }
    /// My own device ids to ride an invite link (this device first) — what a scanner dials to
    /// reach me before holding my signed roster.
    func inviteDeviceIds() -> [String] {
        guard engine != nil else { return [] }
        let acct = myNodeHex.lowercased()
        var out = [myDeviceNodeHex]
        for d in cachedDeviceIds(acct)
        where d.lowercased() != acct && !out.contains(where: { $0.lowercased() == d.lowercased() }) {
            out.append(d)
        }
        return out
    }

    /// Add a member you can already see in some circle to your own My Circle (default), and
    /// record them as a contact — without needing a fresh invite.
    func addMemberToMyCircle(_ idHex: String) {
        guard let engine else { return }
        forceHelloNextSync(idHex, circleId: "default")
        if !ContactsStore.shared.contacts.contains(where: { $0.idHex == idHex }) {
            ContactsStore.shared.add(name: String(idHex.prefix(6)), idHex: idHex)
        }
        Task { @MainActor [weak self] in
            await engine.run { try? $0.addExistingToCircle(circleId: "default", nodeHex: idHex) }
            guard let self, self.engine === engine else { return }
            self.persistUserAction(); await self.reloadCircles(); self.syncWithContacts()
            self.nudgeSelfSyncSoon()   // membership + contact change → my other devices
        }
    }

    /// Switch to a circle that isn't biometric-locked (used when an unlock is cancelled/fails,
    /// so the user lands somewhere they can actually see instead of being stuck on the lock
    /// screen). No-op if every circle requires biometrics.
    func switchToUnlockedCircle(excluding: String) {
        let cs = CircleSettingsStore.shared
        guard cs.biometricRequired(activeCircleId) else { return }   // already on an open circle
        if let open = circles.first(where: { !cs.biometricRequired($0.id) }) {
            setActiveCircle(open.id)
        }
    }

    /// Leave the active circle (you always keep the default one).
    func leaveActiveCircle() {
        guard activeCircleId != "default", let engine else { return }
        let cid = activeCircleId
        CircleDeletionStore.markDeleted(cid)   // LWW tombstone so a sibling can't re-create it
        SpotlightIndex.clearCircle(cid)        // a circle I left must not stay searchable
        Task { @MainActor [weak self] in
            await engine.run { $0.leaveCircle(id: cid) }
            guard let self, self.engine === engine else { return }
            self.invalidateMessagesCache(cid)
            self.persistUserAction(); await self.reloadCircles()
            self.activeCircleId = "default"
            self.refresh()
            self.nudgeSelfSyncSoon()   // the deletion tombstone reaches my other devices in seconds
        }
    }

    // MARK: - Direct messages (a DM is a private 2-person circle)

    /// Non-DM circles for the feed's circle switcher.
    var feedCircles: [CircleInfoFfi] { circles.filter { !$0.id.hasPrefix("dm:") } }
    /// DM circles (shown in Messages, hidden from the feed switcher).
    var dmCircles: [CircleInfoFfi] { circles.filter { $0.id.hasPrefix("dm:") } }

    /// Deterministic DM circle id (identical on both sides). Uses the FULL sorted node ids
    /// — never truncated prefixes — so two different people can never collide into one DM.
    func dmCircleId(with idHex: String) -> String {
        let pair = [myNodeHex, idHex].sorted()
        return "dm:" + pair[0] + "-" + pair[1]
    }

    /// True only if `nodeHex` is one of the full ids encoded in a `dm:` circle id — the guard that stops
    /// a third party from handshaking their way into a private DM. Works for 1:1 (two parties) AND group
    /// DMs (a `dm:` id encoding 3+ sorted members). Old short-prefix ids fail this and get purged.
    func dmCircleAllows(_ circleId: String, _ nodeHex: String) -> Bool { Self.dmCircleAllows(circleId, nodeHex) }
    nonisolated static func dmCircleAllows(_ circleId: String, _ nodeHex: String) -> Bool {
        let parts = circleId.dropFirst(3).split(separator: "-").map(String.init)
        guard parts.count >= 2 else { return false }
        return parts.contains(nodeHex)
    }

    /// One-time repair for the old broadcast-Hello bug: drop anyone who wrongly ended up
    /// inside a DM circle, so existing threads stop leaking to non-participants.

    /// Start or open a DM with a known contact; returns the dm circle id.
    @discardableResult
    func startDM(with idHex: String, name: String) -> String {
        let id = dmCircleId(with: idHex)
        guard let engine else { return id }
        CircleDeletionStore.markRecreated(id)   // re-opening a DM lifts any prior deletion (LWW)
        forceHelloNextSync(idHex, circleId: id)
        // The id is deterministic, so the caller can navigate to it now; the circle itself lands a
        // pass later. Anything that posts into it next (`sendMessage`) awaits this op first.
        pendingCircleOps[id] = Task { @MainActor [weak self] in
            await engine.run { s in
                s.createCircle(id: id, name: name)
                s.setCircleLiveLane(circleId: id, on: true)   // Switch-Flip §5: DM per-message forward secrecy
                try? s.addExistingToCircle(circleId: id, nodeHex: idHex)
            }
            guard let self else { return }
            self.pendingCircleOps[id] = nil
            guard self.engine === engine else { return }
            RelayDefaultScope.shared.learn(circleId: id, members: [idHex.lowercased()])   // a DM's relays: its parties'
            self.persistUserAction(); await self.reloadCircles(); self.syncWithContacts()
            self.nudgeSelfSyncSoon()   // the (re-)opened DM reaches my other devices in seconds
        }
        return id
    }

    /// The deterministic `dm:` id for a group DM with a specific SET of people (sorted hexes including
    /// me) — so picking the same set again reopens the same thread instead of spawning a duplicate.
    func groupDMCircleId(members: [String]) -> String {
        let all = Set(members + [myNodeHex]).sorted()
        return "dm:" + all.joined(separator: "-")
    }

    /// Start or reopen a group DM (1:n) with a subset of people; returns the dm circle id. A group DM is
    /// just a `dm:` circle with 3+ members — every point-to-point/no-broadcast DM rule already applies.
    @discardableResult
    func startGroupDM(members: [String], name: String) -> String {
        let id = groupDMCircleId(members: members)
        guard let engine else { return id }
        CircleDeletionStore.markRecreated(id)   // re-opening lifts any prior deletion (LWW)
        let others = members.filter { $0 != myNodeHex }
        pendingCircleOps[id] = Task { @MainActor [weak self] in
            await engine.run { s in
                s.createCircle(id: id, name: name)
                s.setCircleLiveLane(circleId: id, on: true)   // Switch-Flip §5: DM per-message forward secrecy
                for hex in others { try? s.addExistingToCircle(circleId: id, nodeHex: hex) }
            }
            guard let self else { return }
            self.pendingCircleOps[id] = nil
            guard self.engine === engine else { return }
            RelayDefaultScope.shared.learn(circleId: id, members: Set(others.map { $0.lowercased() }))
            self.persistUserAction(); await self.reloadCircles(); self.syncWithContacts()
            self.nudgeSelfSyncSoon()   // the (re-)opened group DM reaches my other devices in seconds
        }
        return id
    }

    /// All the OTHER members of a DM/group-DM (everyone but me) — used to ring everyone on a group call.
    func dmMemberHexes(_ circleId: String) -> [String] {
        cachedMembers(circleId).filter { $0 != myNodeHex }
    }

    /// Everyone a DM is WITH, for names and pictures: the DM's id names them even while the engine has no
    /// member for them yet (see `DMParticipants`). Whoever was removed from a group is left out. Sending and
    /// calling use the members themselves (`dmMemberHexes`), never this.
    func dmPeople(_ circleId: String) -> [String] {
        let others = DMParticipants.others(circleId: circleId, me: myNodeHex, members: cachedMembers(circleId))
        guard others.count > 1 else { return others }
        return others.filter { !ConnectionsStore.shared.isRemovedFromCircle($0, circleId: circleId) }
    }

    /// The display title of a DM: the other person's name for a 1:1, or a joined list for a group DM
    /// ("Alice, Bob & Carol").
    func dmPartnerName(_ circleId: String) -> String {
        // Someone who isn't a contact here yet still reads as one particular person (Android's and desktop's wording).
        DMParticipants.title(names: dmPeople(circleId).map {
            ContactsStore.shared.name(forNodePrefix: $0) ?? "Someone (\($0.prefix(6)))"
        })
    }

    /// The other person's node id in a DM (their picture, whether they are online).
    func dmPartnerHex(_ circleId: String) -> String? { dmPeople(circleId).first }

    // MARK: - Connection approval + block

    /// Approve a pending request: add them as a contact, complete the handshake (add
    /// their bundle, Hello back, back-fill posts), then clear the request.
    /// Approve a connection request. Adding someone to a circle SHARES THAT CIRCLE'S HISTORY —
    /// there is no longer a "new posts only" option, because there never really was one.
    ///
    /// A circle is keyed by a shared epoch. Joining it hands over the key that opens the circle's
    /// content, and the relay serves that content to any current member. The old prompt could
    /// therefore be honoured in the UI and nowhere else: we withheld our own uploads while the
    /// relay kept serving everything already published, and any other member — or our own earlier
    /// backfills — filled the rest in. Every attempt to close that gap ran into the same wall, that
    /// one epoch key cannot be readable by some members and not others.
    ///
    /// So the honest options were "make it cryptographically real by denying entitled members their
    /// history too" or "stop offering it". This is the second. Membership means access; the dialog
    /// now says so plainly rather than implying a boundary the design does not have.
    func approveConnection(_ req: ConnectionRequest) {
        Task { @MainActor in await self.approveConnectionNow(req) }
    }
    /// The awaitable form (the QA driver's `approve_connections` dumps after it).
    func approveConnectionNow(_ req: ConnectionRequest) async {
        guard let engine else { return }
        // Approving IS a deliberate re-add: clear any old removal tombstone for them, or their
        // hellos stay silently dropped (isRemovedFromCircle guard) and self-sync re-severs them
        // on every pass — the "removed a friend once, could never re-add them" bug.
        ConnectionsStore.shared.clearCircleRemoval(req.idHex, circleId: "default")
        // Lift the engine tombstone, verify + add their bundle, and re-seal my history for them
        // (`syncEnvelopes` is a hybrid signature per event — it ran on main before this) in one pass.
        let (vhex, history): (String?, [Data]) = await engine.run { s in
            s.clearCircleRemoval(circleId: "default", nodeHex: req.idHex)   // lift the engine tombstone too
            let vhex = try? s.bundleVerificationHex(bundle: req.bundle)
            s.createCircle(id: "default", name: "Your circle")
            _ = try? s.addContactBundle(circleId: "default", bundle: req.bundle)
            return (vhex, s.syncEnvelopes(circleId: "default"))
        }
        await durableKeyState(engine)   // anything that re-seal authored is on disk before it leaves
        guard self.engine === engine else { return }
        ContactsStore.shared.add(name: req.name, idHex: req.idHex, verificationHex: vhex)
        dialTargetsCache.removeAll()   // the new friend must be dialable now, not when the 10s cache expires
        ContactsStore.shared.setAuthoritativeName(idHex: req.idHex, req.name)
        // NOT recordHeard: the request usually came through the MAILBOX, which proves nothing about
        // them being online — and marking them "warm" made the next sync pass skip the hello/roster
        // to exactly the person we just approved (the 120s warm-keepalive skip). Instead: a fresh
        // start on their dial gate, tight cadence, and their roster pull un-gated.
        forgiveDials(accountHex: req.idHex)
        bumpActivity()
        pendingForcedHellos.insert("\(req.idHex.lowercased())|default")
        SharedStore.clearRosterPullBackoff(req.idHex)
        persistUserAction(); await reloadCircles()
        if let hello = helloPayload(circleId: "default", circleName: "Your circle") {
            sendIroh(0, hello, to: req.idHex); nearbyBroadcast(0, hello)
            let meHex = myNodeHex
            Task { await SharedStore.putHello(circleId: "default", toHex: req.idHex, fromHex: meHex, hello: hello, force: true) }
        }
        // Back-fill your past posts to them (and ensure the shared store has them).
        for env in history {
            sendIroh(1, eventPayload("default", env), to: req.idHex)
            Task { await SharedStore.uploadEvent(circleId: "default", env: env) }
        }
        // Make sure the relay also holds the MEDIA for that history, so the new member can pull it
        // from the relay if the direct transfer doesn't reach them — no fragmented posts. This is
        // what makes "all the history except the media" impossible rather than merely unlikely.
        backfillMailboxMedia(circleIds: ["default"])
        ConnectionsStore.shared.removePending(req.idHex)
        // If this approval answers a ticketed offline invite, park the grant on my relays so the
        // acceptor completes the friendship whenever they next come online.
        FriendInviteStore.shared.noteApproved(accountHex: req.idHex)
        // Teach my relays the new member NOW (the 10-min enroll gate would leave them refused —
        // 403 on every mailbox/media op — for up to ten minutes), tell them where my relays are
        // (frame 19; the periodic re-announce is 10 min on a phone), and wake them: a friend who
        // accepted and pocketed the phone otherwise learns of the approval on their next poll.
        enrollMembers(circleId: "default", force: true)
        // …and the relay I HOST in-process: `enrollMembers` never reaches it (RelayClients refuses
        // to dial our own node), and its allow-list otherwise refreshed only on the next sync tick
        // — the inviter IS the relay host in the plain invite topology, so the new friend's first
        // writes kept bouncing 403 in the meantime. `reloadCircles` above refilled the members.
        RelayHost.shared.authorizeMembership()
        reannounceOwnRelay()
        PushManager.shared.wake(req.idHex.lowercased(), silent: true)
        FriendInviteStore.shared.beginFirstContactFastPoll()
        syncWithContacts(force: true)
        refresh()
    }

    /// Block a node id: remember it, purge them from every circle (engine), drop them
    /// from contacts. Future posts/messages/calls/handshakes from them are dropped.
    ///
    /// Entirely local — a block never leaves the device (audit F1). Deciding you don't want to see
    /// someone is nobody's business but yours; only an explicit report notifies the developer.
    func blockConnection(_ idHex: String) {
        ConnectionsStore.shared.block(idHex)
        if let c = ContactsStore.shared.contacts.first(where: { $0.idHex == idHex }) {
            ContactsStore.shared.remove(c)
        }
        guard let engine else { return }
        Task { @MainActor [weak self] in
            await engine.run { $0.blockMember(nodeHex: idHex) }
            guard let self, self.engine === engine else { return }
            self.invalidateMessagesCache()
            self.persistUserAction(); await self.reloadCircles(); self.refresh()
        }
    }

    /// A per-DM "cleared before" watermark (ms). Deleting a conversation records now() here; because a DM's
    /// circle id is deterministic, re-starting it re-syncs the old messages (from the relay / the other
    /// party / your other device) — true network deletion is impossible in P2P. The watermark hides
    /// everything from before the clear, so a re-started DM shows fresh. Persisted so it survives relaunch.
    /// Same decoded-once mirror as `contactDeviceHints` (stall detector, 2026-09-01): this getter sits
    /// on the `messages(in:)` warm-cache path, so every chat-body paint and every notify pass re-read
    /// and re-bridged the dictionary out of cfprefsd. `clearDMBefore` is the only writer.
    private var dmClearedBeforeCache: [String: UInt64]?
    private var dmClearedBefore: [String: UInt64] {
        get {
            if let cached = dmClearedBeforeCache { return cached }
            let decoded = (UserDefaults.standard.dictionary(forKey: "haven.dm.clearedBefore") as? [String: UInt64]) ?? [:]
            dmClearedBeforeCache = decoded
            return decoded
        }
        set {
            dmClearedBeforeCache = newValue
            UserDefaults.standard.set(newValue, forKey: "haven.dm.clearedBefore")
        }
    }
    func clearDMBefore(_ circleId: String) { var m = dmClearedBefore; m[circleId] = now(); dmClearedBefore = m }

    /// Per-circle feed SNAPSHOTS — the read model behind every chat body (`ordered`), the thread
    /// list's previews, the Watch snapshot and the badge/notify paths. `feed()` is a full decrypt
    /// under the engine mutex; before the read model it ran on main on a 2s TTL, and the field
    /// beachball was the Messages view body + `notifyNewest` each calling it while utility workers
    /// held the lock. Now a circle's snapshot is replaced only by a pass: the ingest side effects
    /// store the fresh feed they read, and everything that changes a circle's events marks it stale
    /// (`invalidateMessagesCache`) so the next reader schedules the re-read.
    /// `fp`: a hash of `items` computed off-main by the pass that read them (nil if none was),
    /// so an unchanged re-read is recognised without a deep element-by-element compare on main.
    private var messagesCache: [String: (at: UInt64, items: [FeedItemFfi], fp: Int?)] = [:]
    private var messagesStale = Set<String>()
    private var messagesGeneration: [String: UInt64] = [:]
    private var messagesLoadInFlight = Set<String>()
    /// Mark a circle's snapshot stale (or every snapshot). The old items stay readable until the
    /// re-read lands, so a thread never flashes empty on its own send.
    private func invalidateMessagesCache(_ circleId: String? = nil) {
        if let circleId {
            messagesStale.insert(circleId)
            messagesGeneration[circleId, default: 0] &+= 1
        } else {
            for k in messagesCache.keys { messagesStale.insert(k); messagesGeneration[k, default: 0] &+= 1 }
            allCirclesGeneration &+= 1
        }
        scheduleWatchedMessagesReload()
    }
    /// Counts the changes that may concern any circle, also one without a snapshot.
    private var allCirclesGeneration: UInt64 = 0
    /// Moves whenever something in this circle may have changed: what a single open post is followed by
    /// (`LinkedPostFollow`), without reading the circle to find out.
    func changes(in circleId: String) -> UInt64 {
        (messagesGeneration[circleId] ?? 0) &+ allCirclesGeneration
    }

    /// Circles whose snapshot a view body read recently, with the read time (ms). Marking a
    /// snapshot stale used to rely on the NEXT body evaluation to notice and re-read, but a view
    /// only re-evaluates when something publishes, and several ingest paths invalidate without
    /// publishing (a push-inbox ingest of a non-active circle, a sibling-device merge, a block).
    /// The thread then sat stale until the user navigated away and back. A circle somebody is
    /// looking at now re-reads itself on invalidation; unwatched circles stay lazy.
    private var messagesWatchedAt: [String: UInt64] = [:]
    private var watchedReloadPending = false
    /// Coalesced (one pass per ~120 ms burst). `scheduleMessagesLoad` dedupes in-flight reads and
    /// `storeMessages` publishes only on a real change, so an unchanged re-read costs no view
    /// update and no scroll movement.
    private func scheduleWatchedMessagesReload() {
        guard !watchedReloadPending, engine != nil else { return }
        watchedReloadPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self else { return }
            self.watchedReloadPending = false
            let due = WatchedReload.circlesToReload(stale: self.messagesStale, watchedAt: self.messagesWatchedAt,
                                           activeCircleId: self.activeCircleId, nowMs: self.now())
            for cid in due { self.scheduleMessagesLoad(cid) }
        }
    }
    /// Store a freshly-read feed for a circle and publish when it changed. Bounded so many DM
    /// circles don't pin decoded feeds forever.
    private func storeMessages(_ circleId: String, _ items: [FeedItemFfi], readAt: UInt64, generation: UInt64? = nil,
                               publish: Bool = true, fingerprint: Int? = nil) {
        if let generation, (messagesGeneration[circleId] ?? 0) != generation {
            // Invalidated while this read was in flight — keep the newer staleness, re-read.
            scheduleMessagesLoad(circleId)
        } else {
            messagesStale.remove(circleId)
        }
        let changed: Bool
        if let fingerprint, let prior = messagesCache[circleId]?.fp {
            changed = prior != fingerprint
        } else {
            changed = messagesCache[circleId]?.items != items
        }
        messagesCache[circleId] = (readAt, items, fingerprint)
        if messagesCache.count > 40 {
            let stale = messagesCache.filter { readAt &- $0.value.at > 30_000 && $0.key != circleId }.map(\.key)
            for k in stale { messagesCache.removeValue(forKey: k) }
            if messagesCache.count > 40 {
                let oldest = messagesCache.sorted { $0.value.at < $1.value.at }.prefix(messagesCache.count - 32)
                for e in oldest where e.key != circleId { messagesCache.removeValue(forKey: e.key) }
            }
        }
        if changed && publish {
            objectWillChange.send()
            // A DM thread's snapshot just moved: the Messages badge counts from these snapshots, so
            // recount now rather than on the next ingest (the old TTL re-read did this incidentally).
            if circleId.hasPrefix("dm:") { recomputeUnreadDMs() }
        }
    }
    private func scheduleMessagesLoad(_ circleId: String) {
        guard let engine, messagesLoadInFlight.insert(circleId).inserted else { return }
        let retention = CircleSettingsStore.shared.retentionSecs(circleId)
        let nowMs = now()
        let gen = messagesGeneration[circleId] ?? 0
        Task { @MainActor [weak self] in
            let items = await engine.run(readOnly: true) { $0.feed(circleId: circleId, nowMs: nowMs, viewerRetentionSecs: retention) }
            guard let self else { return }
            self.messagesLoadInFlight.remove(circleId)
            guard self.engine === engine else { return }
            self.storeMessages(circleId, items, readAt: nowMs, generation: gen)
        }
    }
    /// Every DM's feed in one pass — the startup badge compute, and what makes the Messages tab
    /// paint with previews on its first open.
    /// True when there was something to warm (at least one DM thread was decoded).
    @discardableResult
    private func warmDMThreads() async -> Bool {
        guard let engine else { return false }
        let dms = circles.filter { $0.id.hasPrefix("dm:") }.map(\.id)
        guard !dms.isEmpty else { recomputeUnreadDMs(); return false }
        var retention: [String: UInt64?] = [:]
        for cid in dms { retention[cid] = CircleSettingsStore.shared.retentionSecs(cid) }
        let nowMs = now()
        let feeds: [String: [FeedItemFfi]] = await engine.run { s in
            var out: [String: [FeedItemFfi]] = [:]
            for cid in dms { out[cid] = s.feed(circleId: cid, nowMs: nowMs, viewerRetentionSecs: retention[cid] ?? nil) }
            return out
        }
        guard self.engine === engine else { return false }
        for (cid, items) in feeds { storeMessages(cid, items, readAt: nowMs) }
        recomputeUnreadDMs()
        return true
    }
    /// Is the social engine up? Lookups answer "no such post" indistinguishably from "engine still
    /// booting", so anything that reports absence to the user has to wait for this first.
    var engineReady: Bool { engine != nil }

    /// One post by id, WITHOUT applying viewer retention.
    ///
    /// `messages(in:)` filters by the circle's viewer-retention setting, which is a DISPLAY
    /// preference — "don't show me things older than N days" — not a statement that the post is
    /// gone. The deep-link target used that same lookup, so tapping an old notification reported
    /// "Post unavailable" for a post sitting right there in the feed the moment you dismissed the
    /// sheet. The feed itself reads with `viewerRetentionSecs: nil`; a tap is an explicit request
    /// for one specific post, so it must too.
    ///
    /// An id that names a COMMENT resolves to the post that CARRIES it. Comments are not top-level
    /// feed items — they live inside their parent — so an id pointing at one matched nothing here and
    /// the tap landed on "Post unavailable". That is not a rare corner: the core's `react`/`comment`
    /// work on ANY event id, so reacting to (or replying to) a comment produces an activity row and a
    /// push whose target IS the comment. Resolving it up to the parent is the honest answer to "show
    /// me this" — the comment is right there in the post, which is the context it only makes sense in.
    func post(_ postId: String, in circleId: String) async -> FeedItemFfi? {
        guard let engine else { return nil }
        let nowMs = now()
        return await engine.run(lane: .userInitiated, readOnly: true) { s in   // someone is looking at it
            let items = s.feed(circleId: circleId, nowMs: nowMs, viewerRetentionSecs: nil)
            return items.first { $0.id == postId }
                ?? items.first { $0.comments.contains { $0.id == postId } }
        }
    }

    /// Messages of a circle (for a DM thread) without disturbing the main feed — from the read
    /// model. A circle with no snapshot yet (or a stale one) answers what it has and schedules the
    /// read; the pass publishes when it lands. Safe to call from a view body: nothing here
    /// publishes synchronously.
    func messages(in circleId: String) -> [FeedItemFfi] {
        maybePurgeExpiredMedia(circleId, retention: CircleSettingsStore.shared.retentionSecs(circleId))
        let hit = messagesCache[circleId]
        messagesWatchedAt[circleId] = now()
        if hit == nil || messagesStale.contains(circleId) { scheduleMessagesLoad(circleId) }
        let all = hit?.items ?? []
        guard let cutoff = dmClearedBefore[circleId] else { return all }
        return all.filter { $0.createdAt >= cutoff }   // hide messages exchanged before this DM was cleared
    }

    /// Send a text message into a DM circle + broadcast it.
    func sendMessage(to circleId: String, _ body: String) {
        sendMessage(to: circleId, body, media: [], music: nil)
    }

    /// Send a DM with optional media (photos/videos/audio), a song, and optional
    /// disappearing retention (seconds; the message auto-deletes after that).
    /// Returns whether the message was actually authored. Callers that hold the ONLY copy of a
    /// message — the share-sheet queue does — must not throw it away on a silent failure: this
    /// returns false when the engine isn't configured yet (a share arriving on a cold launch) or
    /// the post throws, so the caller can keep it and retry.
    @discardableResult
    func sendMessage(to circleId: String, _ body: String, media rawMedia: [String], music: TrackRefFfi?, retentionSecs: UInt64? = nil) -> Bool {
        guard engine != nil else { return false }
        BackgroundPosting.shared.posted(rawMedia)
        Task { @MainActor in _ = await self.authorMessage(to: circleId, body, media: rawMedia, music: music, retentionSecs: retentionSecs) }
        return true
    }
    /// The awaitable form: true once the message is sealed and handed to every transport (the
    /// share-sheet drain and the QA driver wait for this; the UI fires and forgets).
    @discardableResult
    func authorMessage(to circleId: String, _ rawBody: String, media rawMedia: [String], music: TrackRefFfi?, retentionSecs: UInt64? = nil) async -> Bool {
        let media = await withPieces(withPreviewMarkers(withThumbMarkers(rawMedia)))
        let body = CustomEmojiStore.shared.rewrite(rawBody, circleId: circleId)   // `:name:` → `:name#ref8:` on the wire
        let ts = now()
        guard let engine else { return false }
        await awaitPendingCircleOp(circleId)   // a DM opened a moment ago must exist before we post into it
        guard let a = await authorEvent(engine, circleId: circleId, createdAt: ts, { s in
            try s.post(circleId: circleId, body: body, media: media, music: music, retentionSecs: retentionSecs, story: false, muteVideo: false, createdAt: ts)
        }), self.engine === engine else { return false }
        let name = circles.first(where: { $0.id == circleId })?.name ?? "your circle"
        // The engine derives event ids internally (BLAKE3 at author time) — the pass read back the id
        // of the message just created so the sealed banner's `p` deep-link opens THIS thread entry.
        // Best-effort: nil keeps the legacy circle route.
        // UPLOAD BEFORE BROADCAST: queue the media for the relay (priority lane, thumbs/posters
        // first) BEFORE the event goes out, so receivers' first relay lookup races a running upload
        // instead of one that has not started — and so they are not driven to ask this phone for
        // the bytes directly. Enqueue is synchronous bookkeeping; the post appears no later.
        enqueueAuthoredMedia(media, circleId: circleId, engine: engine)
        announce(circleId, a, body: body, media: media, story: false, circleName: name)
        postTick += 1
        // Heal 403-before-roster: publish device ids, then reannounce relay so the peer learns
        // public media URL immediately (cross-device / friend video DMs).
        if !media.isEmpty {
            Task { await SharedStore.publishDeviceRoster(engine: engine) }
            if RelayHost.shared.serving { reannounceOwnRelay() }
        }
        #if os(iOS)
        // Sending into a thread is what makes it "recent" — the share sheet's suggestion row is
        // ranked by donation time, so this donation is what keeps that order honest.
        ShareSuggestions.donate(circleId: circleId)
        #endif
        return true
    }

    /// Edit one of your own messages in a specific (DM) circle.
    ///
    /// `media` and `music` REPLACE what the message carries — the reducer assigns rather than merges
    /// (see the tests in `haven-p2p`'s `social.rs`). This defaulted to empty, so editing the text of
    /// a DM that had a photo or a song deleted it for both people. DMs carry attachments exactly
    /// like posts do; the empty array was only ever right for a message that had none.
    func editMessage(in circleId: String, _ id: String, _ rawBody: String,
                     media: [String] = [], music: TrackRefFfi? = nil) {
        guard let engine else { return }
        let body = CustomEmojiStore.shared.rewrite(rawBody, circleId: circleId)
        let ts = now()
        Task { @MainActor [weak self] in
            guard let self, let a = await self.authorEvent(engine, circleId: circleId, createdAt: nil, { s in
                try s.edit(circleId: circleId, target: id, body: body, media: media, music: music, muteVideo: false, createdAt: ts)
            }), self.engine === engine else { return }
            let name = self.circles.first(where: { $0.id == circleId })?.name ?? "your circle"
            self.broadcastEvent(circleId, a, banner: .forEdit(circleId: circleId, circleName: name, postId: id)); self.postTick += 1; self.refresh()
        }
    }

    /// Delete (retract) one of your own messages in a specific (DM) circle.
    func deleteMessage(in circleId: String, _ id: String) {
        guard let engine else { return }
        let ts = now()
        Task { @MainActor [weak self] in
            let media = await engine.run(readOnly: true) { Self.mediaRefs(of: id, circleId: circleId, in: $0) }
            guard let self, let a = await self.authorEvent(engine, circleId: circleId, createdAt: nil, { s in
                try s.unsend(circleId: circleId, target: id, createdAt: ts)
            }), self.engine === engine else { return }
            SpotlightIndex.remove(postId: id)   // a message I took back must not stay searchable
            self.tookBack(id, media: media, circleId: circleId)
            self.broadcastEvent(circleId, a, silent: true); self.postTick += 1; self.refresh()
        }
    }

    /// Delete a whole DM conversation locally (also clears any old contaminated thread).
    func deleteConversation(_ circleId: String) {
        guard let engine, circleId.hasPrefix("dm:") else { return }
        clearDMBefore(circleId)   // watermark so re-syncing (or re-starting) this DM won't restore old messages
        CircleDeletionStore.markDeleted(circleId)   // LWW tombstone so self-sync can't re-create it from a sibling
        Task { @MainActor [weak self] in
            await engine.run { $0.leaveCircle(id: circleId) }
            guard let self, self.engine === engine else { return }
            self.messagesCache.removeValue(forKey: circleId)
            self.persistUserAction(); await self.reloadCircles(); self.refresh()
            self.nudgeSelfSyncSoon()   // the deletion tombstone reaches my other devices in seconds
        }
        #if os(iOS)
        ShareSuggestions.forget(circleId: circleId)   // no tile for a conversation that no longer exists
        #endif
        HavenLog.sync("DELETE-DM \(circleId.prefix(24))")
    }

    /// Node ids in a circle for whom we hold keys (handshake complete).
    func handshaked(in circleId: String) -> [String] {
        cachedMembers(circleId)
    }

    // MARK: - Media GC (purge-linked deletion + orphan sweep)
    //
    // `feed()` only HIDES expired posts; `purgeExpired` really drops the events and returns their
    // media refs so the blobs can finally leave disk too. Deletion is gated on an in-use check —
    // the same photo may ride another live post (any circle, DMs included), a comment, or a
    // scheduled send, and those must keep their bytes.

    /// Circles already purged this app session (purging is idempotent; once per session is plenty).
    private var purgedCircles = Set<String>()

    /// Really delete expired content for a circle and GC the blobs the purge orphaned. Called from
    /// the feed/messages refresh paths with the SAME retention they pass to `feed` — throttled to
    /// once per circle per app session so a hot refresh loop never re-runs engine purges.
    func maybePurgeExpiredMedia(_ circleId: String, retention: UInt64?) {
        guard let engine, !DemoEnv.isDemo, !purgedCircles.contains(circleId) else { return }
        purgedCircles.insert(circleId)
        let nowMs = now()
        let scheduledRefs = ScheduledStore.shared.items.flatMap(\.media) + PostOutbox.shared.refs
        let pinnedStems = PinnedMediaStore.shared.inUseStems()   // device-pinned blobs are cleanup-exempt
        Task { @MainActor [weak self] in
            let (purged, inUseFinal): ([String], Set<String>) = await engine.run { s in
                let purged = s.purgeExpired(circleId: circleId, viewerRetentionSecs: retention, nowMs: nowMs)
                guard !purged.isEmpty else { return (purged, Set<String>()) }
                // Anything a LIVE event anywhere still names keeps its bytes (content addressing means
                // one blob can back many posts). Built AFTER the purge so this circle's dropped events
                // no longer count as users. Device-pinned blobs are held regardless of referencedness.
                var inUse = Self.mediaInUseStems(s)
                for r in scheduledRefs { inUse.formUnion(MediaStore.storedStems(for: r)) }
                inUse.formUnion(pinnedStems)
                return (purged, inUse)
            }
            guard !purged.isEmpty, let self, self.engine === engine else { return }
            self.invalidateMessagesCache(circleId)   // the purged events are gone from the snapshot too
            // Persist FIRST: once the blobs are gone, the purged events must not resurrect from
            // a stale state file and re-request their (now deleted) media forever.
            self.persist()
            // With posts missing, "nothing else names it" can't be known: the bytes stay.
            guard !MediaSweepGuard.isHeld() else { return }
            var freed: Int64 = 0
            for ref in purged where !MediaStore.isSynthetic(ref) {
                if MediaStore.storedStems(for: ref).isDisjoint(with: inUseFinal) {
                    freed += MediaStore.shared.delete(ref)
                }
            }
            if freed > 0 { HavenLog.sync("media GC purge \(circleId): freed \(freed)B") }
        }
    }

    /// The stem (on-disk basename) of every media ref a live event still references — every circle's
    /// feed (retention nil: expired-but-unpurged events still hold their bytes until purged) plus
    /// every comment. `nonisolated` because `feed()` re-opens every envelope (real CPU) and the
    /// sweep runs it for ALL circles — never on the main actor.
    nonisolated static func mediaInUseStems(_ social: HavenSocial) -> Set<String> {
        var stems = Set<String>()
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        for c in social.circles() {
            for item in social.feed(circleId: c.id, nowMs: nowMs, viewerRetentionSecs: nil) {
                // AN UNSENT POST DOES NOT KEEP ITS MEDIA ALIVE.
                //
                // `feed()` still returns a withdrawn post — as a tombstone carrying its original ref
                // list — and this walked every item, so those refs counted as IN USE and their bytes
                // could never be swept. Nothing displays them, nothing can restore them, and unsend
                // is not reversible; they are dead weight that the cleanup was structurally unable
                // to see.
                //
                // It showed up the moment the duplicate sweep withdrew 81 posts: Manage media listed
                // their blobs as "Unused — not linked to any post" (that screen skips unsent), beside
                // an identical live copy of the same size and timestamp, while "Clean up unused
                // media" answered "Nothing to clean up". Two code paths, two answers, and the one
                // that could free the space was wrong.
                if item.unsent { continue }
                for r in item.media { stems.formUnion(MediaStore.storedStems(for: r)) }
                for cm in item.comments {
                    for r in cm.media { stems.formUnion(MediaStore.storedStems(for: r)) }
                }
            }
        }
        // The pictures of custom emoji (and GIF reactions) belong to no post. Not counted here, every one
        // of them was deleted by the weekly sweep and the emoji showed as a blank from then on.
        for r in social.emojiMediaRefs() { stems.formUnion(MediaStore.storedStems(for: r)) }
        return stems
    }

    /// Walk haven-media and delete every blob no event anywhere references (Settings' "Clean up
    /// unused media" and the weekly sweep). Returns what was freed.
    /// `grace` protects bytes that may belong to work in progress — a video mid-export, a download
    /// mid-reassembly, media staged in a composer that has not been posted yet.
    ///
    /// The WEEKLY sweep keeps 48 hours, which is right for something that runs unasked. Tapping
    /// "Clean up unused media" is not that: it is a person asking now, about blobs the app has
    /// already decided nothing references. Your orphans were three hours old, so a 48h grace skipped
    /// every one of them and reported "Nothing to clean up" over 11 GB — twice, because the message
    /// is identical whether the sweep found nothing or never looked.
    ///
    /// An hour still covers an export or a download in flight, and it is the same judgement
    /// `sweepStaleScratch` already makes about what counts as live work.
    /// `unasked` (the weekly sweep) deletes nothing a missing post may still need: see `MediaSweepGuard`.
    /// Asked for, it does what was asked, and ends the hold the person was warned about.
    func cleanupUnusedMedia(grace: TimeInterval = 3600, unasked: Bool = false) async -> (bytes: Int64, files: Int) {
        guard let engine, !DemoEnv.isDemo else { return (0, 0) }
        let scheduledRefs = ScheduledStore.shared.items.flatMap(\.media) + PostOutbox.shared.refs
        let pinnedStems = PinnedMediaStore.shared.inUseStems()   // device-pinned blobs are cleanup-exempt
        var inUse: Set<String> = await engine.run { s in
            var inUse = Self.mediaInUseStems(s)
            for r in scheduledRefs { inUse.formUnion(MediaStore.storedStems(for: r)) }
            inUse.formUnion(pinnedStems)
            return inUse
        }
        inUse.formUnion(RecoverDetails.shared.neededStems())
        // Unasked, the better copies that re-optimizing replaced stay.
        if unasked {
            let named = inUse
            ReplacedMedia.seedOnce {
                MediaStore.storedBlobs().filter { $0.ref.hasPrefix("vid_") && $0.bytes > 8 * 1_048_576
                    && MediaStore.storedStems(for: $0.ref).isDisjoint(with: named) }.map(\.ref)
            }
            for r in ReplacedMedia.all().keys { inUse.formUnion(MediaStore.storedStems(for: r)) }
        }
        let used = inUse
        // While an earlier history can still be brought back, its photos count as wanted too.
        let copyKept = await historyCopyKeptAt() != nil
        let result = await Task.detached(priority: .utility) { () -> (Int64, Int) in
            MediaStore.performOrphanSweep(inUse: used, graceSeconds: grace, unasked: unasked,
                                          historyMissing: MediaSweepGuard.isHeld() || copyKept)
        }.value
        if !unasked { ReplacedMedia.forget() }
        if !unasked, MediaSweepGuard.isHeld() { MediaSweepGuard.release() }
        if result.1 > 0 {
            MediaStore.shared.clearMemoryCache()   // deleted files may still be decoded in the caches
            HavenLog.sync("media GC sweep: freed \(result.0)B across \(result.1) files")
        }
        return result
    }

    private var weeklySweepInFlight = false
    /// Run the orphan sweep at most once a week (persisted stamp), piggybacked on the sync timer.
    private func maybeWeeklyMediaSweep() {
        guard !DemoEnv.isDemo, !weeklySweepInFlight else { return }
        let key = "haven.mediagc.lastSweep"
        let last = UserDefaults.standard.double(forKey: key)
        guard Date().timeIntervalSince1970 - last > 7 * 24 * 3600 else { return }
        weeklySweepInFlight = true
        Task { @MainActor in
            _ = await self.cleanupUnusedMedia(grace: 48 * 3600, unasked: true)   // keep the long grace
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
            self.weeklySweepInFlight = false
        }
    }

    // MARK: - Cleanup screen (#1) — size-sorted inventory + multi-select delete

    /// Every stored media blob, joined to the post/DM/comment that references it (best-effort), sorted
    /// by size DESCENDING for the "Manage media" screen. A blob no live event names is an ORPHAN. The
    /// event/metadata is untouched by a delete here — only the local bytes go, so the item re-renders as
    /// a downloadable placeholder.
    func mediaInventory() async -> [MediaInventoryRow] {
        guard let engine else { return [] }
        let pinned = PinnedMediaStore.shared.refs
        let circleNames = Dictionary(circles.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        var scheduledStems = Set<String>()
        for r in ScheduledStore.shared.items.flatMap(\.media) + PostOutbox.shared.refs { scheduledStems.formUnion(MediaStore.storedStems(for: r)) }
        // stem -> the event that references it (first/newest wins). Built from every circle's feed
        // + comments so a row can name where its bytes came from.
        let owner: [String: (circleId: String, snippet: String, ts: UInt64)] = await engine.run { s in
            var owner: [String: (circleId: String, snippet: String, ts: UInt64)] = [:]
            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            for c in s.circles() {
                for item in s.feed(circleId: c.id, nowMs: nowMs, viewerRetentionSecs: nil) {
                    let snip = item.body.isEmpty ? "" : String(item.body.prefix(80))
                    func attribute(_ refs: [String], _ snippet: String, _ ts: UInt64) {
                        for r in refs {
                            for stem in MediaStore.storedStems(for: r) where owner[stem] == nil {
                                owner[stem] = (c.id, snippet, ts)
                            }
                        }
                    }
                    attribute(item.media, snip, item.createdAt)
                    for cm in item.comments {
                        attribute(cm.media, cm.body.isEmpty ? "" : String(cm.body.prefix(80)), cm.createdAt)
                    }
                }
            }
            return owner
        }
        return await Task.detached(priority: .userInitiated) { () -> [MediaInventoryRow] in
            return MediaStore.storedBlobs().map { blob -> MediaInventoryRow in
                let kind = MediaKind(ref: blob.ref)
                let scheduled = !MediaStore.storedStems(for: blob.ref).isDisjoint(with: scheduledStems)
                if let o = owner[blob.ref] {
                    let isDM = o.circleId.hasPrefix("dm:")
                    return MediaInventoryRow(
                        ref: blob.ref, bytes: blob.bytes, mtime: blob.mtime, kind: kind,
                        circleId: o.circleId,
                        circleName: isDM ? "Direct message" : (circleNames[o.circleId] ?? "A circle"),
                        snippet: o.snippet.isEmpty ? nil : o.snippet,
                        eventMs: o.ts, isOrphan: false,
                        isPinned: pinned.contains(blob.ref))
                }
                return MediaInventoryRow(
                    ref: blob.ref, bytes: blob.bytes, mtime: blob.mtime, kind: kind,
                    circleId: nil,
                    circleName: scheduled ? "Scheduled to send" : "Unused",
                    snippet: nil, eventMs: UInt64(blob.mtime.timeIntervalSince1970 * 1000),
                    isOrphan: !scheduled, isPinned: pinned.contains(blob.ref))
            }.sorted { $0.bytes > $1.bytes }
        }.value
    }

    /// Delete the LOCAL blobs for these refs (the event/metadata stays). A ref a live event still
    /// references is recorded in the evicted set with its size, so it renders as a "Download X MB"
    /// placeholder instead of being auto-refetched (that would undo the cleanup). Returns freed bytes.
    @discardableResult
    func deleteSelectedMedia(_ rows: [MediaInventoryRow]) async -> Int64 {
        guard let engine else { return 0 }
        let inUse = await engine.run { Self.mediaInUseStems($0) }
        var freed: Int64 = 0
        for row in rows where !row.isPinned {
            let referenced = !MediaStore.storedStems(for: row.ref).isDisjoint(with: inUse)
            freed += MediaStore.shared.delete(row.ref)
            if referenced { EvictedMediaStore.shared.mark(row.ref, bytes: row.bytes) }
        }
        if freed > 0 { scheduleRefresh() }
        return freed
    }

    // MARK: - Re-optimize media I already shared
    //
    // These two live here rather than in MediaReoptimize.swift only because `social` and
    // `broadcastEvent` are private to this store. Everything else about the feature — deciding what
    // needs rewriting, encoding it, driving the UI — is in that file.

    /// Every post and comment I AUTHORED that carries real media, across every circle including DMs.
    ///
    /// Authored, because re-optimizing means re-publishing: the swap below is an Edit event, and an
    /// Edit is signed by the author. I cannot re-point someone else's post at new bytes, and I should
    /// not be able to — that would be rewriting another person's signed content. So this button
    /// improves what I put into my circles, and media others sent me is left exactly as it arrived.
    ///
    /// Live stories are excluded: they expire on their own, so rewriting one spends an encode and a
    /// re-upload on bytes that are about to be dropped anyway. Unsent (retracted) items too. A story
    /// KEPT to my profile does not expire, so once its live event is gone my snapshot of it is listed.
    func reoptimizeTargets() async -> [ReoptimizeTarget] {
        guard let engine else { return [] }
        let nowMs = now()
        let (shared, liveStories) = await engine.run { s -> ([ReoptimizeTarget], Set<String>) in
            var out: [ReoptimizeTarget] = []
            var live = Set<String>()
            for c in s.circles() {
                // viewerRetentionSecs nil: retention hides old posts from MY feed, but they are still
                // live on everyone else's devices and still costing them the old bytes.
                for item in s.feed(circleId: c.id, nowMs: nowMs, viewerRetentionSecs: nil) {
                    if item.story { live.insert(item.id) }
                    if item.isMe, !item.unsent, !item.story, !item.media.isEmpty {
                        out.append(ReoptimizeTarget(circleId: c.id, eventId: item.id, body: item.body,
                                                    media: item.media, music: item.music,
                                                    muteVideo: item.muteVideo, createdAtMs: item.createdAt))
                    }
                    for cm in item.comments where cm.isMe && !cm.unsent && !cm.media.isEmpty {
                        out.append(ReoptimizeTarget(circleId: c.id, eventId: cm.id, body: cm.body,
                                                    media: cm.media, music: nil, muteVideo: false,
                                                    createdAtMs: cm.createdAt))
                    }
                }
            }
            return (out, live)
        }
        let kept = KeptStoriesStore.shared.kept
            .filter { !liveStories.contains($0.id) && !$0.media.isEmpty }
            .map { ReoptimizeTarget(circleId: "default", eventId: $0.id, body: $0.body, media: $0.media,
                                    music: nil, muteVideo: false, createdAtMs: $0.createdAt, keptStory: true) }
        return shared + kept
    }

    /// Re-point one of my posts/comments at the newly-encoded refs and re-share it.
    ///
    /// This is an ordinary Edit — the same event `EditPostSheet` writes when you change a caption.
    /// It keeps the item's id, author, thread position and timestamp, so nobody's feed reorders and
    /// no notification fires; only the media array changes. The new blob is then queued for the
    /// relay exactly as a fresh post's would be, so members who are offline right now still find it
    /// waiting for them.
    @discardableResult
    func applyReoptimized(_ target: ReoptimizeTarget, media: [String]) async -> Bool {
        guard let engine else { return false }
        if target.keptStory {
            // No event is left to edit: the saved snapshot is what changes, and self-sync carries it.
            guard KeptStoriesStore.shared.replaceMedia(id: target.eventId, media: media) else { return false }
            enqueueAuthoredMedia(media, circleId: target.circleId, engine: engine)
            return true
        }
        let media = await withPieces(withPreviewMarkers(withThumbMarkers(media)))
        let old = Set(authoredMediaRefs(target.media))
        // The new files, and any earlier one that friends still can't fetch.
        let new = authoredMediaRefs(media).filter {
            !old.contains($0) || (!MediaStore.isSynthetic($0) && MediaStore.shared.has($0) && !friendsCanWatch([$0], circleId: target.circleId))
        }
        let ts = now()
        guard let a = await authorEvent(engine, circleId: target.circleId, createdAt: ts, { s in
            try s.edit(circleId: target.circleId, target: target.eventId,
                       body: target.body, media: media, music: target.music,
                       muteVideo: target.muteVideo, createdAt: ts)
        }), self.engine === engine else { return false }
        // SILENT: this republish carries no news — it re-points an existing post at a smaller copy of
        // the same media. Notifying normally would fire one alert per rewritten post at every member
        // (25 per tap), for content nobody wrote. The event still delivers and still syncs.
        //
        // The smaller files first, the edit after them. Sent at once, it took a working video away from friends and
        // named one that was not on any relay yet; and the upload waited in the lane for old copies, behind a warm
        // phone or Low Power Mode, for an hour at a time and with no pill (Dec 30, 2026).
        if let id = a.eventId, !DemoEnv.isDemo, !friendsCanWatch(new, circleId: target.circleId) {
            HeldPostStore.shared.nowNeeds(target.eventId, media: media)
            HeldPostStore.shared.add(HeldPost(eventId: id, circleId: target.circleId, env: a.env, members: a.members,
                                              body: target.body, media: media, story: false, needs: new, target: target.eventId))
            syncHeldEvents()
            broadcastEvent(target.circleId, a, silent: true, reach: .mineOnly)
        } else {
            broadcastEvent(target.circleId, a, silent: true)
        }
        for ref in new {
            MediaBackupQueue.shared.enqueue(ref, circleId: target.circleId, engine: engine, priority: true, media: media)
        }
        // The large files that still waited to go up are not needed any more.
        let gone = old.subtracting(authoredMediaRefs(media))
        if !gone.isEmpty { giveUpUnusedUploads { ref, cid in cid == target.circleId && gone.contains(ref) } }
        return true
    }

    // MARK: - Local limits (#4) — age/size caps

    private var lastLimitSweepAt: TimeInterval = 0
    private var limitSweepInFlight = false
    /// Enforce the device-local age/size caps (Settings ▸ Storage). Deletes local blobs (metadata stays
    /// → placeholder) oldest-first, skipping pinned + in-flight media. `force` bypasses the throttle
    /// (used when the setting changes). No-op when both caps are off.
    func enforceLocalLimits(force: Bool = false) {
        guard !DemoEnv.isDemo, let engine, !limitSweepInFlight else { return }
        let maxDays = SettingsStore.shared.localMediaMaxDays
        let maxGB = SettingsStore.shared.localMediaMaxGB
        guard maxDays > 0 || maxGB > 0 else { return }
        let nowSecs = Date().timeIntervalSince1970
        guard force || nowSecs - lastLimitSweepAt > 600 else { return }   // at most every 10 min otherwise
        lastLimitSweepAt = nowSecs
        limitSweepInFlight = true
        // What still has to be uploaded exists nowhere else: deleting it here would lose it, not free it.
        let pinnedStems = PinnedMediaStore.shared.inUseStems().union(MediaBackupQueue.shared.onlyHereStems)
            .union(ReplacedMedia.all().keys.flatMap { MediaStore.storedStems(for: $0) })
            .union(PostOutbox.shared.refs.flatMap { MediaStore.storedStems(for: $0) })
            .union(RecoverDetails.shared.neededStems())
        let historyMissing = MediaSweepGuard.isHeld()
        Task { @MainActor [weak self] in
            let inUse = await engine.run { Self.mediaInUseStems($0) }
            let r = await Task.detached(priority: .utility) {
                MediaStore.performLimitSweep(maxDays: maxDays, maxGB: maxGB, pinnedStems: pinnedStems, inUse: inUse,
                                             keepUnreferenced: historyMissing)
            }.value
            guard let self else { return }
            self.limitSweepInFlight = false
            guard r.files > 0 else { return }
            for (stem, bytes) in r.evict { EvictedMediaStore.shared.mark(stem, bytes: bytes) }
            MediaStore.shared.clearMemoryCache()
            self.scheduleRefresh()
            HavenLog.sync("media limit sweep: freed \(r.bytes)B across \(r.files) files")
        }
    }

    // MARK: - On-demand download of an evicted blob (#3)

    /// Refs a Download tap is actively fetching, and refs the relay no longer has — drive the
    /// placeholder's spinner / "no longer available" states.
    ///
    /// NOT @Published on the store any more — see `MediaTransferState` (owner's thermal report:
    /// per-chunk progress here was most of `FeedStore published 1101x in 5s`, and every one of those
    /// invalidated every PostCard on screen). These forward to it so the writers below keep their
    /// shape; only the placeholders observe the changes.
    var downloadingMedia: Set<String> {
        get { MediaTransferState.shared.downloading }
        set { MediaTransferState.shared.setDownloading(newValue) }
    }
    var unavailableMedia: Set<String> {
        get { MediaTransferState.shared.unavailable }
        set { MediaTransferState.shared.setUnavailable(newValue) }
    }
    /// Relays were reachable and NONE holds the blob — we're waiting on the SENDER's device to
    /// upload it. Drives the placeholder's honest "Waiting for sender…" state.
    var waitingForSenderMedia: Set<String> {
        get { MediaTransferState.shared.waitingForSender }
        set { MediaTransferState.shared.setWaitingForSender(newValue) }
    }
    /// Chunk progress for large chunked relay restores (ref → done/total) — the placeholder's i/n.
    var mediaRestoreProgress: [String: MediaRestoreProgress] {
        get { MediaTransferState.shared.restoreProgress }
        set { MediaTransferState.shared.setRestoreProgress(newValue) }
    }
    /// Present-but-undecryptable blobs (bytes fetched, every circle failed to open them). SESSION
    /// scoped, Android/desktop parity: without it the missing-media sweep re-downloaded the same
    /// bad blob every cycle forever. A tap-retry (downloadEvicted) or relaunch clears it — by then
    /// the author's forced re-seal may have replaced the stored copy.
    var unopenableMedia: Set<String> = []

    func noteMediaMissingOnRelays(_ ref: String) {
        guard !MediaStore.shared.has(ref) else { return }
        waitingForSenderMedia.insert(ref)
        var f = MediaTransferState.shared.findingRelay
        if f.remove(ref) != nil { MediaTransferState.shared.setFindingRelay(f) }
    }
    /// This device knows NO relay for the ref's circle, so nothing was (or could be) asked: say what is
    /// really happening — "Finding a relay…" — instead of blaming the sender (`NoRelayMediaPolicy`).
    func noteMediaFindingRelay(_ ref: String) {
        guard !MediaStore.shared.has(ref) else { return }
        var f = MediaTransferState.shared.findingRelay
        if f.insert(ref).inserted { MediaTransferState.shared.setFindingRelay(f) }
    }
    func noteUnopenableMedia(_ ref: String) { unopenableMedia.insert(ref) }
    func noteRestoreProgress(_ ref: String, done: Int, total: Int) {
        MediaTransferState.shared.noteRestoreProgress(ref, done: done, total: total)   // coalesced, ~10 Hz
    }
    func clearRestoreProgress(_ ref: String) {
        MediaTransferState.shared.clearRestoreProgress(ref)
    }
    /// The bytes for `ref` just landed — clear every transient placeholder state it held.
    private func mediaArrived(_ ref: String) {
        unreachableRetries[ref] = nil
        // If someone reacted or replied to this post while this blob was still missing, tell them
        // it is here now (docs/PREVIEW-TIER-DESIGN.md §4.4). No-op unless they actually engaged.
        IncompleteInterestStore.shared.mediaArrived(ref)
        HistoryHandoff.shared.noteMediaLanded(ref)   // the handoff banner counts it now, not next tick
        downloadingMedia.remove(ref)
        waitingForSenderMedia.remove(ref)
        unavailableMedia.remove(ref)
        unopenableMedia.remove(ref)
        var finding = MediaTransferState.shared.findingRelay
        if finding.remove(ref) != nil { MediaTransferState.shared.setFindingRelay(finding) }
        MediaTransferState.shared.clearRestoreProgress(ref)   // drops pending chunk progress too
        transferWatch[ref] = nil
        // "Received" counts EVERY lane — relay restore, peer stream, handoff — not just peer
        // reassembly. Once per ref: a relay copy and a peer stream can race to land the same blob.
        if countedArrivals.insert(ref).inserted {
            if countedArrivals.count > 20_000 { countedArrivals = [ref] }
            SyncMetrics.shared.nbMediaIn += 1
        }
        if wantedMedia.arrived(ref) { publishWantedCount() }
    }

    // MARK: - Honest transfer progress (see SyncProgress.swift)

    /// Media refs the missing-media scans want and don't hold yet — "media waiting". Persistent across
    /// scans: each scan covers the active circle plus ONE rotating other circle, so its own `missing`
    /// count jumped around every pass.
    private var wantedMedia = MediaWantedSet()
    private var lastWantedPruneMs: UInt64 = 0
    /// Refs already counted into `nbMediaIn` (see `mediaArrived`).
    private var countedArrivals = Set<String>()
    private func publishWantedCount() {
        let n = wantedMedia.count
        if SyncMetrics.shared.nbMediaPending != n { SyncMetrics.shared.nbMediaPending = n }
    }

    /// Visible downloads under a no-progress watchdog. A spinner comes down when the bytes land
    /// (`mediaArrived`) or when NOTHING has arrived for `TransferStallWatch.noProgressMs` — never on a
    /// fixed timer, and never just because the relay missed while a direct transfer is still going.
    /// `markUnavailable`: a user-tapped Download that stalls says "No longer available" (with Retry).
    private var transferWatch: [String: (watch: TransferStallWatch, markUnavailable: Bool)] = [:]
    private var transferWatchTask: Task<Void, Never>?
    /// Relay restores in flight — they report nothing until a chunk lands, so a watchdog must not
    /// time out underneath one (restore has its own network timeouts).
    private var relayRestoreInFlight = Set<String>()

    /// Bytes landed so far for `ref`, by any lane: direct chunks held + relay reassembly chunks.
    private func transferProgressMark(_ ref: String) -> Int {
        (incoming[ref]?.got.count ?? 0) + (MediaTransferState.shared.restoreProgress[ref]?.done ?? 0)
    }

    private func watchTransfer(_ ref: String, markUnavailableOnStall: Bool) {
        if var e = transferWatch[ref] {
            if markUnavailableOnStall, !e.markUnavailable { e.markUnavailable = true; transferWatch[ref] = e }
            return
        }
        transferWatch[ref] = (TransferStallWatch(progress: transferProgressMark(ref), nowMs: now()),
                              markUnavailableOnStall)
        guard transferWatchTask == nil else { return }
        transferWatchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                if !self.checkTransferWatches() { self.transferWatchTask = nil; return }
            }
        }
    }

    /// One watchdog pass. False when nothing is left to watch.
    private func checkTransferWatches() -> Bool {
        let nowMs = now()
        for (ref, entry) in transferWatch {
            if MediaStore.shared.has(ref) {
                transferWatch[ref] = nil
                downloadingMedia.remove(ref)
                continue
            }
            var e = entry
            let stalled = e.watch.observe(progress: transferProgressMark(ref), nowMs: nowMs,
                                          busy: relayRestoreInFlight.contains(ref))
            guard stalled else { transferWatch[ref] = e; continue }
            transferWatch[ref] = nil
            HavenLog.relay("MEDIA-FETCH ref=\(ref.prefix(10)): no bytes for \(TransferStallWatch.noProgressMs / 1000)s — download stopped")
            downloadingMedia.remove(ref)
            clearRestoreProgress(ref)
            // Relays answered and none holds it yet: the honest state is "Waiting for sender…", not gone.
            if e.markUnavailable, !waitingForSenderMedia.contains(ref) {
                unavailableMedia.insert(ref)
                wantedMedia.gaveUp(ref); publishWantedCount()
            }
        }
        return !transferWatch.isEmpty
    }

    #if DEBUG
    /// UI-test hook (HAVEN_DEMO + HAVEN_SCENE=transfer): feed `total - 1` chunks of a fake blob through
    /// the REAL peer-chunk bookkeeping (`finishChunk`), one every 0.4s, so the placeholder's
    /// "Downloading… i/n" can be asserted to advance. Stops one short so nothing is adopted.
    /// Runs once per launch and outlives the view that asked (a re-created view must not restart it).
    func qaSimulatePeerTransfer(ref: String, total: Int) {
        guard DemoEnv.isDemo, total > 1, !qaTransferStarted else { return }
        qaTransferStarted = true
        if incoming[ref] == nil {
            incoming[ref] = IncomingMedia(tempURL: MediaStore.shared.makeTempFile(), total: total, got: [])
        }
        Task { @MainActor [weak self] in
            for i in 0..<(total - 1) {
                try? await Task.sleep(nanoseconds: 400_000_000)
                self?.finishChunk(ref: ref, index: i)
            }
        }
    }
    private var qaTransferStarted = false
    #endif

    /// User tapped "Download" on a placeholder for a blob we deliberately evicted: clear the eviction
    /// (so the normal missing-media path may fetch it), request it now, and surface a spinner. If no
    /// bytes arrive for ~45s (by any lane), mark it unavailable — unless the relays said the sender
    /// hasn't uploaded it yet, which stays "Waiting for sender…".
    func downloadEvicted(_ ref: String) {
        EvictedMediaStore.shared.clear(ref)
        unavailableMedia.remove(ref)
        // A tap retry restarts every lane from the top: backoff schedule, session-unopenable mark
        // (the author may have re-sealed the stored copy since), and the waiting state.
        MediaFetchBackoff.clear(ref)
        unopenableMedia.remove(ref)
        waitingForSenderMedia.remove(ref)
        guard !MediaStore.shared.has(ref) else { scheduleRefresh(); return }
        downloadingMedia.insert(ref)
        requestMedia(ref)
        watchTransfer(ref, markUnavailableOnStall: true)
    }

    // MARK: - Persistence (so posts + contacts survive restarts and updates)

    private var stateURL: URL { Self.liveStateURL }
    nonisolated private static var liveStateURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("haven-feed.json")
    }

    /// Where an identity's engine state waits while another identity is active.
    nonisolated private static func shelvedStateURL(ownerHex: String) -> URL {
        liveStateURL.deletingLastPathComponent().appendingPathComponent("haven-feed.id-\(ownerHex.lowercased()).json")
    }

    /// `ownerHex`'s shelf, or the legacy single slot when the owner is unknown.
    nonisolated private static func shelfURL(ownerHex: String) -> URL {
        ownerHex.isEmpty ? setAsideStateURL : shelvedStateURL(ownerHex: ownerHex)
    }

    /// Where a torn-down engine's late exports go (keyed by engine identity). A persist decides its
    /// destination when the export finishes, not when it was queued — see `persistDestination`.
    private var retiredEngineDestinations: [ObjectIdentifier: URL] = [:]
    private func retireEngine(to url: URL) {
        guard let engine else { return }
        retiredEngineDestinations[ObjectIdentifier(engine)] = url
    }
    /// Factory reset: a torn-down engine's late export must not resurrect a wiped identity's feed.
    func discardRetiredEngineWrites() { retiredEngineDestinations.removeAll() }
    private func persistDestination(for e: Engine) -> URL? {
        if e === engine { return stateURL }
        return retiredEngineDestinations[ObjectIdentifier(e)]   // nil → an engine nobody owns: drop it
    }

    /// Move the live state file onto `ownerHex`'s shelf (replacing an older shelf copy). With no
    /// known owner it falls back to the legacy single `haven-feed.prev.json` slot.
    nonisolated private static func shelveLiveState(ownerHex: String) {
        let fm = FileManager.default
        let live = liveStateURL
        guard fm.fileExists(atPath: live.path) else { return }
        // The spare is the live file's twin, and the live file is about to be another identity's. First, so
        // that no launch ever finds this identity's spare and no live file.
        try? fm.removeItem(at: StateAtRest.spareURL(in: live.deletingLastPathComponent()))
        // Replaces an older shelf copy in one step: there is always one or the other.
        if rename(live.path, shelfURL(ownerHex: ownerHex).path) != 0 {
            HavenLog.net("shelveLiveState: could not shelve the outgoing state (errno \(errno))")
        }
    }

    /// Bring `ownerHex`'s shelved state back live, if there is one and nothing is live.
    nonisolated private static func unshelveState(ownerHex: String) {
        guard !ownerHex.isEmpty else { return }
        let fm = FileManager.default
        let shelf = shelvedStateURL(ownerHex: ownerHex)
        guard fm.fileExists(atPath: shelf.path), !fm.fileExists(atPath: liveStateURL.path) else { return }
        if StateVault.shared.unshelve(shelf, to: liveStateURL) { return }
        // Can't be opened now: the load rules keep it aside, and what it holds is merged later.
        try? fm.moveItem(at: shelf, to: liveStateURL)
    }

    // MARK: Recovering a feed an older build set aside

    /// The single slot builds before per-identity shelves moved the outgoing feed into on every
    /// identity switch / restore — and never read back. After a device upgrade it typically holds
    /// the WHOLE restored history (the old phone's feed, merged into the stray identity the restore
    /// minted), so it is worth recovering into the real identity.
    nonisolated static var setAsideStateURL: URL {
        liveStateURL.deletingLastPathComponent().appendingPathComponent("haven-feed.prev.json")
    }
    nonisolated static var hasSetAsideState: Bool {
        FileManager.default.fileExists(atPath: setAsideStateURL.path)
    }

    /// Merge the set-aside feed's posts, DMs, members and FRIENDS' keys into the running identity.
    /// Returns how many events the file carried (nil if there was nothing usable). The file is
    /// renamed, never deleted, so a second attempt stays possible.
    ///
    /// The file's own-identity material is stripped first — it may belong to a different identity
    /// than the one running now: its epoch keys and circle secret (import converges slots larger-key-
    /// wins, so a stray identity's key could displace the real one), rotation stamp, sealed-commit
    /// cache, device rosters, seedless roster wire and profile card. `ownOtherIdentities` (this
    /// device's other identity ids) are removed from the member lists and their events dropped, so
    /// the stray identity doesn't become a member of the real account's circles.
    func recoverSetAsideState(ownOtherIdentities: Set<String>) async -> Int? {
        guard let engine else { return nil }
        let url = Self.setAsideStateURL
        let cleaned: (Data, Int)? = await Task.detached(priority: .userInitiated) {
            guard let raw = StateVault.shared.readPlaintext(url) else { return nil }   // sealed or legacy
            return Self.stripOwnIdentityMaterial(raw, dropping: ownOtherIdentities)
        }.value
        guard let (data, count) = cleaned else { return nil }
        await engine.run { $0.importState(data: data) }
        guard self.engine === engine else { return nil }
        persistNow()
        await reloadCircles()
        refresh()
        let stamp = Int(Date().timeIntervalSince1970)
        try? FileManager.default.moveItem(
            at: url, to: url.deletingLastPathComponent().appendingPathComponent("haven-feed.prev.recovered-\(stamp).json"))
        HavenLog.net("recoverSetAsideState: merged \(count) events from the set-aside feed")
        return count
    }

    /// This device's history is missing: merge the newest sealed copy of it that an interrupted save (or a
    /// refused file) left behind, if there is one. Posts, members and friends' keys only, as in
    /// `recoverSetAsideState`: the copy is older than the running engine. A copy of another account's history is
    /// passed over. `trying` hears each name before it is read, `done` once the merged state is on disk.
    func mergeLeftoverHistory(skipping: Set<String>, trying: (String) -> Void, done: (String) -> Void) async {
        guard let engine else { return }
        let dir = stateURL.deletingLastPathComponent()
        var skip = skipping
        while let copy = await Task.detached(priority: .utility, operation: { [skip] in
            StateVault.shared.newestLeftover(in: dir, skipping: skip)
        }).value {
            guard self.engine === engine else { return }
            skip.insert(copy.name)
            trying(copy.name)
            // The core passes over a copy that is another account's.
            let usable = await engine.run { $0.importEarlierCopy(data: copy.plaintext).usable }
            guard usable else { continue }
            guard self.engine === engine, await relayHistorySave() else { return }
            done(copy.name)
            await reloadCircles()
            refresh()
            HavenLog.sync("lost history: merged an earlier copy on this device")
            return
        }
    }

    // MARK: The 7-day copy (`HistoryCopy`)

    private func historyCopies() async -> [HistoryCopy.File] {
        let dir = stateURL.deletingLastPathComponent(), owner = HistoryCopy.tag(myNodeHex)
        return await Task.detached(priority: .userInitiated) { HistoryCopy.list(in: dir).filter { $0.owner == owner } }.value
    }

    /// When this device's history last got suddenly smaller, if what it was before is still kept.
    func historyCopyKeptAt() async -> Date? {
        await historyCopies().map(\.keptAt).max().map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    /// Bring back what the copies hold and this device doesn't. Only adds. False: none of them could be used, or
    /// the result could not be saved (the copies stay).
    func restoreHistoryCopy() async -> Bool {
        guard let engine else { return false }
        let copies = await historyCopies()
        let had = await engine.run { Set($0.circles().map(\.id)) }
        var any = false
        for c in copies {
            guard let plain = await Task.detached(priority: .userInitiated, operation: { StateVault.shared.readPlaintext(c.url) }).value
            else { continue }
            if await engine.run({ $0.importEarlierCopy(data: plain).usable }) { any = true }
        }
        guard any, self.engine === engine else { return false }
        let back = await engine.run { $0.circles().map(\.id).filter { !had.contains($0) } }
        // A conversation deleted by hand stays deleted (its watermark says so). Anything else that returns was
        // asked for just now, which is newer than whatever removed it: without this the next sync takes it away.
        let deleted = back.filter { $0.hasPrefix("dm:") && dmClearedBefore[$0] != nil && CircleDeletionStore.isDeleted($0) }
        for id in back where !deleted.contains(id) { CircleDeletionStore.markRecreated(id) }
        let blocked = ConnectionsStore.shared.blocked, removals = ConnectionsStore.shared.circleRemovals
        await engine.run { s in
            for id in deleted { s.leaveCircle(id: id) }
            // People who were blocked or removed stay out.
            for hex in blocked { s.blockMember(nodeHex: hex) }
            for r in removals {
                let part = r.split(separator: "|", maxSplits: 1).map(String.init)
                if part.count == 2 { s.removeFromCircle(circleId: part[0], nodeHex: part[1]) }
            }
        }
        guard self.engine === engine else { return false }
        let saved = await relayHistorySave()
        if saved { await eraseHistoryCopy() }
        await reloadCircles()
        refresh()
        nudgeSelfSyncSoon()
        HavenLog.sync("history copy: brought back, \(back.count - deleted.count) circle(s) returned, saved \(saved)")
        return saved
    }

    func eraseHistoryCopy() async {
        let dir = stateURL.deletingLastPathComponent(), owner = HistoryCopy.tag(myNodeHex)
        await Task.detached(priority: .userInitiated) { HistoryCopy.erase(in: dir, owner: owner) }.value
    }

    nonisolated private static func stripOwnIdentityMaterial(_ raw: Data, dropping own: Set<String>) -> (Data, Int)? {
        guard var root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let circles = root["circles"] as? [[String: Any]] else { return nil }
        let ownLower = Set(own.map { $0.lowercased() })
        // A member bundle is base64 (2.0.1+) or a decimal byte array (older state files).
        let bundleHex = PersistedStateBytes.keyHex
        var events = 0
        root["circles"] = circles.map { c -> [String: Any] in
            var c = c
            for k in ["my_epoch", "my_epoch_keys", "my_epoch_keys_alt", "my_circle_secret", "rotated_at", "cached_commit"] {
                c.removeValue(forKey: k)
            }
            if let members = c["members"] as? [Any] {
                c["members"] = members.filter { !ownLower.contains(bundleHex($0)) }
            }
            if let evs = c["events"] as? [[String: Any]] {
                let kept = evs.filter { !ownLower.contains(($0["author"] as? String ?? "").lowercased()) }
                events += kept.count
                c["events"] = kept
            }
            return c
        }
        // The key trees too: a checkpoint, held Welcomes and key-package secrets are one device's
        // seat in a circle. Merged into another identity they would fill in where the running
        // one holds nothing yet, and it would then try to act from a leaf that is not its own.
        for k in ["device_rosters", "seedless_roster_wire", "cached_profile",
                  "shadow_trees", "shadow_trees_v2", "roster_ties"] { root.removeValue(forKey: k) }
        guard events > 0, let out = try? JSONSerialization.data(withJSONObject: root) else { return nil }
        return (out, events)
    }

    /// Pre-rename (Kith) media: migrate into the current store, then drop the legacy folder — once.
    /// See `LegacyKithMigration`. Runs on the launch sweep's detached task (never main).
    nonisolated static func migrateLegacyKithData() {
        let fm = FileManager.default
        guard let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        guard let out = LegacyKithMigration.runOnce(appSupport: dir, storeDir: MediaStore.storageDir) else { return }
        for name in out.movedNames { HeldMediaIndex.shared.insert(name) }
        if out.moved + out.alreadyPresent + out.failed > 0 || !out.legacyRemoved {
            HavenLog.sync("legacy kith migration: moved \(out.moved), already held \(out.alreadyPresent), failed \(out.failed), legacy folder \(out.legacyRemoved ? "removed" : "KEPT")")
        }
    }

    /// Factory reset: no identity's state may survive, shelved or live.
    nonisolated static func deleteAllShelvedState() {
        let fm = FileManager.default
        let dir = liveStateURL.deletingLastPathComponent()
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in items where name == "haven-feed.prev.json" || (name.hasPrefix("haven-feed.id-") && name.hasSuffix(".json"))
            || StateAtRest.isSetAsideFileName(name) || name == StateAtRest.spareFileName
            || StateAtRest.isInterruptedSaveName(name) || HistoryCopy.isCopyName(name) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// The account whose state is in the live file, recorded at every boot so a device restore that
    /// arrives WITHOUT its seed can still shelve that state under the right owner.
    nonisolated private static let lastAccountHexKey = "haven.lastBootedAccountHex"

    /// A backup restored onto a new phone without its identity: shelve the restored state under the
    /// account it belongs to instead of merging it into the fresh identity about to boot. Restoring
    /// that identity later (transfer code / link) un-shelves it in `reconfigure`.
    nonisolated static func parkRestoredState() {
        shelveLiveState(ownerHex: UserDefaults.standard.string(forKey: lastAccountHexKey) ?? "")
        HavenLog.net("parkRestoredState: restored feed shelved; this phone starts without the old identity")
    }
    /// Trailing-edge debounce for `persist()`. Stall detector, 2026-09-01: at launch `configure`'s
    /// first persist() started a background `exportState` (100s of ms holding the engine mutex) at
    /// the exact moment the rest of configure / bringOnline still read the engine on the main actor
    /// — and std::sync::Mutex is unfair, so main lost every re-acquire. Coalescing the launch-time
    /// calls (default-circle bootstrap, superseded-circle heal, removal reconcile, crypto switches)
    /// into ONE export 2.5s later moves that hold past the launch reads, and a post/ingest burst
    /// writes once instead of per call. Background entry and identity teardown flush immediately
    /// (`flushPersistIfPending`).
    ///
    /// The mailbox drain used to bypass this with an immediate `persistNow()` after EVERY pass — so a
    /// burst of friends' posts (one pass per push / announce / poll) exported the whole engine once
    /// per pass: 36 exports in a 40 s burst on the e2e fleet. It now joins the debounced export and
    /// orders its seen-marks after it through `persist(then:)` — the invariant "marked seen ⇒ its
    /// event is on disk" is unchanged, the export is shared.
    private var persistDebouncePending = false
    /// Work that must run strictly AFTER the next export reaches disk (the mailbox seen-marks).
    /// `true` = the state that existed when it was queued is on disk; `false` = it was not written.
    private var afterPersist: [@MainActor (Bool) -> Void] = []
    /// What asked for the pending export (QA: `perf.persistReasons`).
    private var persistReason = ""
    /// When the armed export is due (meaningful while `persistDebouncePending`).
    private var persistDueAt: TimeInterval = 0
    /// `within`: something is waiting on this export (envelopes to send); see `PersistCadence.delay`.
    private func persist(_ why: String = #function, line: Int = #line, within: TimeInterval? = nil) {
        guard !DemoEnv.isDemo, engine != nil else { return }
        if persistReason.isEmpty { persistReason = "\(why):\(line)" }
        // 2.5 s for a small state; longer once the last export showed the state is large/slow
        // (see PersistCadence — a 55 MB state re-exported every few seconds was the field heat).
        let delay = PersistCadence.currentDelay(within: within)
        let due = Date().timeIntervalSince1970 + delay
        // Already armed: only an ask that cannot wait that long moves it.
        guard !persistDebouncePending || due < persistDueAt - 0.5 else { return }
        persistDebouncePending = true
        persistDueAt = due
        persistDebounceToken &+= 1
        let token = persistDebounceToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            // Satisfied by a persistNow() meanwhile — or re-armed after one, by a newer timer that
            // owns the next export (this one firing early would cut its window short).
            guard let self, self.persistDebouncePending, self.persistDebounceToken == token else { return }
            self.persistNow()
        }
    }
    private var persistDebounceToken: UInt64 = 0
    /// `persist()`, then `after` once that export is on disk (or known unnecessary / impossible).
    private func persist(then after: @escaping @MainActor (Bool) -> Void, _ why: String = #function, line: Int = #line,
                         within: TimeInterval? = nil) {
        guard !DemoEnv.isDemo, engine != nil else { after(false); return }
        afterPersist.append(after)
        persist(why, line: line, within: within)
    }
    /// Seen-marks currently riding `afterNextPersist` (reset by every export).
    private var deferredMarkKeys = 0
    private static let maxDeferredMarkKeys = 64
    /// Run `after` once the NEXT export — whoever asks for it — is on disk, without asking for one.
    private func afterNextPersist(_ after: @escaping @MainActor (Bool) -> Void) {
        guard !DemoEnv.isDemo, engine != nil else { after(false); return }
        afterPersist.append(after)
    }
    /// Export right now (still off-main). Satisfies a pending debounce and everything waiting on it.
    private func persistNow(_ why: String = #function, line: Int = #line) {
        let waiting = afterPersist
        afterPersist.removeAll()
        deferredMarkKeys = 0
        let reason = persistReason.isEmpty ? "\(why):\(line)" : persistReason
        persistReason = ""
        persistDebouncePending = false   // a pending debounce is satisfied by this export
        guard !DemoEnv.isDemo, let engine else { for f in waiting { f(false) }; return }
        // exportState() serializes the WHOLE engine (100s of ms on a large account) and the atomic
        // write hits disk — both used to run on the main actor after every post/ingest burst and
        // froze the UI. The actor serializes writers so an older export can never clobber a newer one.
        let destination: @Sendable () async -> URL? = { [weak self] in await self?.persistDestination(for: engine) }
        Task.detached(priority: .utility) {
            let saved = await StatePersister.shared.persist(engine: engine, reason: reason, to: destination)
            guard !waiting.isEmpty else { return }
            await MainActor.run { for f in waiting { f(saved) } }
        }
    }
    /// Backgrounding / identity teardown: a debounced export must not outlive the process or the engine.
    private func flushPersistIfPending() {
        guard persistDebouncePending || !afterPersist.isEmpty else { return }
        persistNow()
    }

    private func bringOnline() {
        // Re-entry (identity adoption paths call this again): stop the previous transport before
        // building a fresh one — overwriting `nearby` frees the old browser in the same runloop
        // turn as its cancel otherwise (the Bonjour cancel crash).
        nearby?.stop()
        // Nearby Bluetooth / Wi-Fi mesh — works even with no internet at all.
        if engine != nil {
            // Matrix QA stub is a pure relay host. Multipeer Bonjour discovery on the stub was
            // crashing CFNetwork (`_BrowserCancel` / `_CFAssertMismatchedTypeID`) under matrix
            // bounce load and is not needed for HTTP mailbox QA.
            let isQaStub = Bundle.main.bundleIdentifier?.contains("qa.stub") == true
            if !isQaStub {
                // Display name must be UNIQUE PER DEVICE, not per account: two of my own devices share the
                // account node hex, so an account-hex name made the "smaller name invites" tie-breaker a
                // no-op between them (displayName == displayName) — they NEVER connected over the mesh, which
                // is why local self-sync silently did nothing. Mix in the per-device key hex. (Identity is
                // still proven by the Hello bundle, so this only affects who-invites-whom.)
                let nearbyName = String(myNodeHex.prefix(28)) + "-" + String(DeviceKeyStore.deviceNodeHex().prefix(28))
                let nt = NearbyTransport(
                    displayName: nearbyName,
                    onInbound: { [weak self] data in Task { @MainActor in self?.handleInbound(data, viaNearby: true) } },
                    onPeerConnected: { [weak self] in Task { @MainActor in self?.nearbyPeerConnected() } }
                )
                // iOS + Mac: start Multipeer for a bounded discovery window, then park advertise/browse
                // if nobody connects. Live sessions keep working; send path is rate-limited so neither
                // side can flood (Mac→iPhone history dump was the field heat source).
                #if os(iOS)
                // Pocketed cold launch (push / BGAppRefresh / VoIP): do NOT open Multipeer at all.
                // A 12s discovery window under a background-task assertion is pure heat with nobody
                // looking, and is exactly the "hours of Background with zero activity" symptom when
                // combined with timers that still thought we were foreground (see appIsForeground).
                // Foregrounding nudges discovery; forceSync / peer-left still re-open a short window.
                if appIsForeground {
                    // Very short discovery — if Mac isn't nearby in 12s, park Bonjour. Continuous
                    // Multipeer advertise/browse on launch was a top field heat source (phone scorch).
                    switch ProcessInfo.processInfo.thermalState {
                    case .fair, .serious, .critical:
                        // Already warm: don't even start discovery; internet + mailbox cover delivery.
                        nt.start(parkAfter: 1)
                        nt.parkDiscovery()
                    default:
                        nt.start(parkAfter: 12)
                    }
                } else {
                    HavenLog.net("nearby: skipped discovery — background launch")
                }
                #else
                // Host Mac: shorter window than 120s — Multipeer + CF tunnel + engine lock was
                // the 10 GB / beachball field sample.
                nt.start(parkAfter: RelayHost.shared.serving ? 20 : 60)
                #endif
                nearby = nt
            } else {
                nearby = nil
                HavenLog.net("qa.stub: Multipeer discovery disabled (relay-only host)")
            }
            online = true
        }
        // Internet path (iroh + n0 discovery/relays).
        let bridge = InboundBridge { [weak self] fromHex, data in
            Task { @MainActor in self?.handleInbound(data, viaNearby: false, senderDevice: fromHex.isEmpty ? nil : fromHex) }
        }
        listener = bridge
        Task { @MainActor in
            do {
                // TRANSPORT = per-DEVICE seed → unique per-device relay/node id (NEVER the account id). The
                // account id is the sealing/trust anchor + contact handle only. The self-connect leak this
                // re-triggered is defended at the CORE chokepoint now (haven-net Node refuses to open a
                // connection to our OWN node id), so no app-level dial path can loop it.
                // iroh-trace.debug logging is **off by default** — full `iroh=debug` tracing
                // writes continuously during path discovery and was a real heat/battery source
                // on daily-driver phones (unbounded append + CPU). Opt-in only:
                // UserDefaults `haven.debug.irohTrace` = true (or set in a debug menu later).
                #if DEBUG
                let wantIrohTrace = UserDefaults.standard.object(forKey: "haven.debug.irohTrace") as? Bool ?? false
                #else
                let wantIrohTrace = UserDefaults.standard.bool(forKey: "haven.debug.irohTrace")
                #endif
                if wantIrohTrace,
                   let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                    initLogging(dir: dir.path)
                }
                let deviceSeed = DeviceKeyStore.deviceAccount().secretSeed()
                // Fabric before bind: prefs/UserDefaults may already know circle DERP from a prior
                // session. apply_derp_urls is process-wide and only affects this HavenNode if set
                // before start (iroh RelayMap is construct-time).
                RelayMailboxStore.refreshHavenFabric()
                let n = try await HavenNode.start(accountSeed: deviceSeed, listener: bridge)
                RelayClients.clearAll()   // never inherit clients bound to a previous endpoint
                self.node = n
                self.fabricBoundUrls = RelayMailboxStore.shared.allDerpUrls()
                self.internetReady = true
                self.online = true
                HavenLog.net("node started id=\(n.nodeIdHex().prefix(10)) account=\(myNodeHex.isEmpty ? "?" : String(myNodeHex.prefix(10)))")
                self.publishAccountDevices()   // account id → my device ids, so contacts can dial me relay-free
                // Matrix QA: dump public identity bundle so Scripts/qa-exchange-bundles.sh can seed
                // the Android peer when HELLO cannot dial (HTTP-mailbox-only stub path).
                // QA scaffolding only: release builds write nothing (and sweep what older builds left).
                #if DEBUG
                let b = self.cachedBundle
                if !b.isEmpty, let dir = QaFiles.dir {
                    try? b.write(to: dir.appendingPathComponent("qa-my-bundle.bin"), options: .atomic)
                    let name = ProfileStore.shared.displayName.isEmpty ? "SimPeer" : ProfileStore.shared.displayName
                    try? Data(name.utf8).write(to: dir.appendingPathComponent("qa-my-name.txt"), options: .atomic)
                    HavenLog.net("qa-my-bundle written bytes=\(b.count) name=\(name)")
                }
                #else
                if let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                    for leftover in ["qa-my-bundle.bin", "qa-my-name.txt"] {
                        try? FileManager.default.removeItem(at: dir.appendingPathComponent(leftover))
                    }
                }
                #endif
                // Dump account seed for linked-device Tauri (haven-seed:…). Keychain-only stores were
                // unreadable to Scripts/qa-link-tauri-to-ios.sh under the sim.
                #if DEBUG
                if let seed = AccountStore.storedSeed(), seed.count == 32,
                   let dir = QaFiles.dir {
                    let line = "haven-seed:" + seed.base64EncodedString()
                    try? line.write(to: dir.appendingPathComponent("qa-account-seed.txt"), atomically: true, encoding: .utf8)
                    try? myNodeHex.write(
                        to: dir.appendingPathComponent("qa-account-hex.txt"), atomically: true, encoding: .utf8)
                    // HTTP mailbox auth is the DEVICE transport id — stub must authorize this too.
                    try? n.nodeIdHex().write(
                        to: dir.appendingPathComponent("qa-device-hex.txt"), atomically: true, encoding: .utf8)
                    let ss = UserDefaults.standard.string(forKey: "haven.selfsync.deviceId") ?? ""
                    if !ss.isEmpty {
                        try? ss.write(to: dir.appendingPathComponent("qa-selfsync-device-hex.txt"),
                                      atomically: true, encoding: .utf8)
                    }
                    HavenLog.net("qa-account-seed written account=\(myNodeHex.isEmpty ? "?" : String(myNodeHex.prefix(12))) device=\(n.nodeIdHex().prefix(12))")
                }
                #endif
                // Ingest staged Android peer bundle (driver copies qa-peer-bundle.bin into App Support).
                self.ingestQaPeerBundle()
                // One delayed ticket snapshot for diagnostics — not a multi-probe heat loop.
                Task {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    let t = (try? await n.ticket()) ?? ""
                    HavenLog.net(t.isEmpty ? "node TICKET = EMPTY (no reachable path)" : "node TICKET len=\(t.count)")
                }
                self.startSyncTimer()
                // One boot sync after discovery settles — not three stacked fan-outs at 1/4/10s.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    self.syncWithContacts()
                }
            } catch {
                self.nodeError = error.localizedDescription
            }
        }
    }

    /// Called when circle DERP URLs change (frame 19 / adopt / host). If the messaging node is
    /// already live on a different map, debounce and soft-rebind (iroh RelayMap is bind-time).
    func noteFabricUrlsChanged(_ urls: [String]) {
        let target = urls.sorted()
        guard node != nil, !target.isEmpty, target != fabricBoundUrls,
              !fabricRebindInFlight, !fabricRebindPending else { return }
        // Schedule-ONCE debounce. The old generation-bump pattern cancelled the pending rebind on
        // every call, so a caller stream (e.g. re-ingested __relay__ frames during a mailbox storm)
        // both starved the rebind forever AND logged "scheduled" dozens of times a second. The
        // pending task recomputes the target from RelayMailboxStore at fire time, so coalescing
        // later calls into it loses nothing.
        //
        // Also spaced from the PREVIOUS rebind (FabricRebindPolicy): the debounce coalesced a burst
        // but a steady stream of changes still rebound every ~2 s, back to back.
        fabricRebindPending = true
        let delayMs = FabricRebindPolicy.delayMs(nowMs: now(), lastRebindMs: lastFabricRebindMs)
        HavenLog.net("fabric rebind scheduled (urls=\(target.count), in \(delayMs / 1000)s)")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            fabricRebindPending = false
            await rebindTransportForFabric()
        }
    }

    /// The network path changed (interface set or reachability flipped — LowDataMode's monitor).
    /// A path change strands everything in-flight: cached iroh connections keep accepting writes
    /// into a black hole, relay/blob backoffs grew against the OLD path, and the DERP set is
    /// unchanged so the fabric rebind never fires. Reset the failure state and force one rebind —
    /// the same recovery an app relaunch performs, which is what users had resorted to ("my posts
    /// and reactions don't reach anyone until I restart Haven").
    private var pathChangeRebindPending = false
    private var lastPathRebindMs: UInt64 = 0
    func noteNetworkPathChanged() {
        // At once, whatever becomes of the rest: every connection of the old path is dead, and a relay that failed on it
        // may answer on this one.
        HavenHTTP.renew(ifOlderThan: 1)
        SharedStore.clearAllHttpUrlBad()
        Task { await BackgroundUploader.shared.flush() }
        guard node != nil, !pathChangeRebindPending else { return }
        // Rate-limit HARD: a full transport rebind is expensive (node teardown + DERP
        // re-handshake + re-announce + re-sync). Even a genuinely flapping link must never trigger
        // it more than once a minute, or the recovery becomes the problem (the 1.8.0 heat/jank
        // regression). Combined with the primary-class-only signature in LowDataMode, an ordinary
        // stable session now fires this ZERO times.
        let nowMs = now()
        guard nowMs &- lastPathRebindMs > 60_000 else {
            HavenLog.net("network path changed — within 60s rebind cooldown, skipping")
            if let engine { MediaBackupQueue.shared.tryAgainNow(engine: engine) }   // cheap, and a post may be waiting
            return
        }
        lastPathRebindMs = nowMs
        pathChangeRebindPending = true
        HavenLog.net("network path changed — scheduling transport rebind + backoff reset")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)   // let the new path settle
            pathChangeRebindPending = false
            RelayHealth.shared.resetBackoffs()
            // Failures on the OLD path say nothing about the new one: re-open every iroh dial gate
            // once (strike counts kept, so a genuinely dead peer goes straight back to its cooldown).
            _ = self.node?.forgiveAllDials()
            SharedStore.clearAllHttpUrlBad()
            await rebindTransportForFabric(force: true)
            // The rebind re-announces + re-syncs; the uploader drains anything the wedged
            // session stranded (authored events already persist in its queue).
            if let engine { MediaBackupQueue.shared.tryAgainNow(engine: engine) }
            await BackgroundUploader.shared.flush()
        }
    }

    /// Stop messaging node cleanly, re-apply fabric, start again, re-attach relay host if needed.
    /// `force` skips the same-DERP-set guard: a NETWORK PATH CHANGE (Wi-Fi↔cellular, sleep/wake,
    /// router reboot) kills every socket under the endpoint without changing the DERP set, which
    /// is exactly the wedge where all send lanes no-op until an app relaunch. The forced rebind IS
    /// the relaunch, minus the relaunch.
    private func rebindTransportForFabric(force: Bool = false) async {
        guard !fabricRebindInFlight else { return }
        let target = RelayMailboxStore.shared.allDerpUrls().sorted()
        if !force {
            guard !target.isEmpty, target != fabricBoundUrls else { return }
        }
        fabricRebindInFlight = true
        lastFabricRebindMs = now()
        defer { fabricRebindInFlight = false }
        HavenLog.net("fabric rebind starting…")
        let wasHosting = RelayHost.shared.serving || RelayHost.shared.enabled
        let hostingWasLive = RelayHost.shared.serving
        if hostingWasLive {
            RelayHost.shared.detachForFabricRebind()
        }
        if let old = node {
            await old.shutdown()
            node = nil
            // The cached RelayClients wrap BlobClients bound to the endpoint we just closed. Left
            // in place they fail every op with "endpoint stopping" for the rest of the process.
            RelayClients.clearAll()
            internetReady = false
            // Let OS / accept loop finish teardown before same-seed spawn.
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard let bridge = listener else {
            HavenLog.net("fabric rebind aborted — no inbound listener")
            return
        }
        do {
            RelayMailboxStore.refreshHavenFabric()
            let deviceSeed = DeviceKeyStore.deviceAccount().secretSeed()
            let n = try await HavenNode.start(accountSeed: deviceSeed, listener: bridge)
            node = n
            fabricBoundUrls = RelayMailboxStore.shared.allDerpUrls().sorted()
            internetReady = true
            online = true
            HavenLog.net("fabric rebind ok id=\(n.nodeIdHex().prefix(10)) urls=\(fabricBoundUrls.count)")
            publishAccountDevices()   // the record is per-endpoint — re-publish on the new node
            if wasHosting {
                RelayHost.shared.reattachAfterFabricRebind()
            }
            reannounceOwnRelay()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.syncWithContacts()
            }
            // Catch learns that arrived during rebind.
            noteFabricUrlsChanged(RelayMailboxStore.shared.allDerpUrls())
        } catch {
            nodeError = error.localizedDescription
            HavenLog.net("fabric rebind failed: \(error.localizedDescription)")
            // Detach left the host in enabled-but-not-serving ("Starting…") with no node.
            // Bring the messaging node back (best effort) and re-attach the relay so a failed
            // fabric rebind can't permanently brick hosting until app restart.
            if node == nil, let bridge = listener {
                do {
                    let deviceSeed = DeviceKeyStore.deviceAccount().secretSeed()
                    let n = try await HavenNode.start(accountSeed: deviceSeed, listener: bridge)
                    node = n
                    internetReady = true
                    online = true
                    HavenLog.net("fabric rebind recovery node ok id=\(n.nodeIdHex().prefix(10))")
                } catch {
                    HavenLog.net("fabric rebind recovery node failed: \(error.localizedDescription)")
                }
            }
            if wasHosting {
                RelayHost.shared.reattachAfterFabricRebind()
            }
        }
    }

    // Diagnostics accessors.
    var myNodeIdShort: String { engine == nil ? "—" : String(myNodeHex.prefix(16)) }
    /// ACCOUNT id, from the read model (set by the boot pass; "" until the engine is up).
    var myNodeHex: String { cachedAccountHex }
    /// This DEVICE's node id (distinct from the ACCOUNT id above). Anything deciding "is this me?"
    /// against a participant list needs both — a device-transport peer is named by this one.
    var myDeviceNodeHex: String { cachedDeviceHex }
    var contactCount: Int { ContactsStore.shared.contacts.count }
    var handshakedCount: Int { cachedMembers(activeCircleId).count }
    /// True once we hold this contact's verified public bundle (handshake complete) —
    /// the point at which we can seal to / open from them.
    func isHandshaked(_ idHex: String) -> Bool {
        cachedMembers(activeCircleId).contains(idHex)
    }
    /// True only if we've actually heard from them recently — a real live link, not
    /// just holding (possibly stale) keys.
    func isConnected(_ idHex: String) -> Bool {
        guard let t = lastHeard[idHex] else { return false }
        return Date().timeIntervalSince(t) < 120
    }

    /// Prefix-tolerant "heard within window" check for keep-alive skip. `lastHeard` keys may be
    /// full device ids, account ids, or short prefixes depending on the inbound path.
    private func recentlyHeard(_ nodeHex: String, withinMs: UInt64, nowMs: UInt64) -> Bool {
        let needle = nodeHex.lowercased()
        guard !needle.isEmpty else { return false }
        for (k, date) in lastHeard {
            let key = k.lowercased()
            guard key.hasPrefix(needle) || needle.hasPrefix(key) else { continue }
            let heardMs = UInt64(max(0, date.timeIntervalSince1970) * 1000)
            if nowMs >= heardMs, nowMs &- heardMs < withinMs { return true }
        }
        return false
    }

    private let lastHeardKey = "haven.lastHeard"
    /// Note that we just heard from a peer (drives both "online" and "last seen"), persisting
    /// it so the last-seen time survives an app restart.
    private var lastHeardPersistPending = false
    func recordHeard(_ idHex: String) {
        guard !idHex.isEmpty else { return }
        let now = Date()
        // Coalesce the PUBLISH, not just the disk write. `lastHeard` is @Published and `lastHeard[id]
        // = Date()` changes the value every call, so every received packet fired FeedStore's
        // objectWillChange — and FeedView observes the whole store, so each one re-diffed the feed.
        // Under ordinary traffic that was a periodic scroll hitch ("sticks every so often") and steady
        // CPU. Both recency consumers (`isConnected`, `recentlyHeard`) use a 120s window, and the disk
        // write is already debounced to 3s, so refreshing the in-memory stamp more than once every 2s
        // per peer buys nothing. Skip the write — and its publish — inside that window.
        let prev = lastHeard[idHex]
        if let prev, now.timeIntervalSince(prev) < 2 { return }
        lastHeard[idHex] = now
        if prev.map({ now.timeIntervalSince($0) >= 120 }) ?? true { objectWillChange.send() }   // just came online
        // Debounce the disk write. This used to serialize the WHOLE dict to UserDefaults on the main
        // thread on every call — and recordHeard fires per DM message during a sync burst. Coalesce to
        // one write per few seconds ("last seen" is coarse; sub-second precision on disk is pointless).
        guard !lastHeardPersistPending else { return }
        lastHeardPersistPending = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self.lastHeardPersistPending = false
            UserDefaults.standard.set(self.lastHeard.mapValues { $0.timeIntervalSince1970 }, forKey: self.lastHeardKey)
        }
    }
    private func loadLastHeard() {
        guard let raw = UserDefaults.standard.dictionary(forKey: lastHeardKey) as? [String: Double] else { return }
        lastHeard = raw.mapValues { Date(timeIntervalSince1970: $0) }
        objectWillChange.send()   // `lastHeard` is not @Published (see its note)
    }
    func forceSync() {
        bumpActivity()
        // Open a short Multipeer discovery window when the user asks to sync (needed local mesh).
        nearby?.nudgeDiscovery(parkAfter: 45)
        ingestPushInbox()
        syncWithContacts()
        forceSelfSyncNextPoll()
        pollMailboxNow()
        pullActivity()
    }

    /// Refresh the in-app activity list from the engine (bell icon / ActivityView). Off-main via
    /// the engine actor inside ActivityStore; deduped by event id, so calling liberally is cheap.
    func pullActivity() {
        guard let engine else { return }
        ActivityStore.shared.pull(engine: engine)
    }

    private func startSyncTimer() {
        syncTimer?.invalidate()
        syncTimer = nil
        guard !HavenNet.offline else { return }   // HAVEN_NO_NET — see `armMailboxTimer`
        #if os(iOS)
        // Same trap as `armMailboxTimer`: a pocketed cold launch must schedule nothing.
        guard appIsForeground else {
            #if DEBUG
            startMatrixQaPoller()
            #endif
            return
        }
        #endif
        // 10s heartbeat, but the expensive fan-out (hello+roster to every contact, relay re-announce,
        // mesh dials) only runs when due — 20s base, stretching to 60s/120s as the app sits idle. This
        // is the primary device-heat fix: an open-but-idle phone no longer blasts the radio every 20s.
        // Heartbeat: 15s on iOS (was 10) so idle phones wake the main actor less often; due-gate
        // still decides when expensive work runs (base 30s on iOS, 20s elsewhere).
        #if os(iOS)
        // 30s heartbeat / 60s base — launch heat sample: phone back scorching within seconds of open.
        let syncHeartbeat: TimeInterval = 30
        let syncBaseMs: UInt64 = 60_000
        #else
        // Mac hosting a circle relay: prefer longer gaps so mesh/media work doesn't pin the UI.
        // (Field sample: host Mac at 10.6 GB with continuous Multipeer + __live__ + engine lock.)
        let syncHeartbeat: TimeInterval = RelayHost.shared.serving ? 30 : 15
        let syncBaseMs: UInt64 = RelayHost.shared.serving ? 90_000 : 30_000
        #endif
        syncTimer = Timer.scheduledTimer(withTimeInterval: syncHeartbeat, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !HeldPostStore.shared.items.isEmpty { self.announceWatchablePosts() }
                PostOutbox.shared.resume()
                RecoverDetails.shared.carryOn()
                #if os(iOS)
                // One device does this. Two would each replace the same video, and friends would load it twice.
                Task { await MediaReoptimizer.shared.tidyNext(); await self.offerEarlyPlay() }
                #endif
                #if os(iOS)
                // Pocketed → no hello fan-out, no media backfill sweep, no Multipeer. Those are
                // foreground work; background delivery is push + slimBackgroundSync only.
                guard self.appIsForeground else { return }
                #endif
                guard self.now() >= self.nextSyncDueMs else { return }
                // Re-read host state: user may have toggled relay after timer start.
                #if os(macOS)
                let base = RelayHost.shared.serving ? UInt64(90_000) : UInt64(30_000)
                #else
                let base = syncBaseMs
                #endif
                self.nextSyncDueMs = self.now() + self.adaptiveInterval(base: base)
                #if os(iOS)
                // Serious heat: stop Multipeer discovery and skip the expensive contact fan-out.
                // Push + mailbox recover traffic; cooking the SoC helps nobody.
                switch ProcessInfo.processInfo.thermalState {
                case .serious, .critical:
                    // Park discovery only — don't tear down live Multipeer sessions mid-transfer.
                    self.nearby?.parkDiscovery()
                    self.nextSyncDueMs = self.now() + 180_000
                    return
                case .fair:
                    // Don't re-open Multipeer discovery while already warm.
                    break
                default: break
                }
                #endif
                // requestMissingMedia runs inside syncWithContacts (already throttled) — do not
                // call it again here or every tick doubles the media-scan + restore Tasks.
                self.syncWithContacts()
                // Mesh tick only when we host a relay (avoid empty work every cycle on phones).
                // Internally throttled to ≥5 min for the expensive pull (see RelayHost.meshSyncTick).
                if RelayHost.shared.serving {
                    RelayHost.shared.meshSyncTick()
                }
                RelayMailboxStore.shared.purgeStale()   // GC relays inactive + unseen > 7 days
                LostHistory.rememberRelays()      // for a reinstall; writes only when the list changed
                self.maybeWeeklyMediaSweep()      // orphaned media blobs (at most once a week)
                self.enforceLocalLimits()         // device-local age/size caps (throttled ~10 min; no-op if off)
            }
        }
        #if DEBUG
        startMatrixQaPoller()
        #endif
    }

    #if DEBUG
    /// Matrix multi-device QA: poll Application Support for `qa-cmd.json` and honor
    /// `haven://qa?...` deep links (post / story / dm / call) without camera or picker automation.
    ///
    /// Drop file shape (deleted after one consume) — two dialects:
    /// - legacy v1: `{"post":"…","story":"…","dm_to":"<64hex>","dm":"…","call_to":"<64hex>"}`
    /// - qa-cmd v2 (docs/QA.md): `{"op":"post|story|dm|react|comment|profile|circle_create|
    ///   circle_invite|file|music_post|mark_read|dump", …}` — every op answers with a fresh
    ///   `qa-dump.json` next to the drop file.
    private var matrixQaTimer: Timer?
    /// The ticketed invite link minted by the `invite_link` qa op (exposed via the dump).
    static var qaInviteLink: String = ""
    /// The last `react` op's local latency (see the op); `[:]` until one ran / after `perf_reset`.
    static var qaReactLatency: [String: Double] = [:]
    /// The relay link minted by the `relay_link` qa op (exposed via the dump as `relay_link`).
    static var qaRelayLink: String = ""
    /// The last `pair_answer` op's outcome (`sent`, `notACode`, `expired`, `notPrimary`, `unreachable`).
    static var qaPairAnswer: String = ""
    /// Whether this build carries a web client, whether the person turned web access on, and
    /// whether the front door that is up is serving it (`host_web` in the dump; macOS hosts only).
    static func qaHostWeb() -> [String: Any] {
        #if os(macOS)
        let h = RelayHost.shared
        return ["available": h.webAccessAvailable, "enabled": h.webAccessEnabled, "serving": h.webAccessServing,
                "hosting": h.enabled]
        #else
        return ["available": false, "enabled": false, "serving": false, "hosting": false]
        #endif
    }
    /// The last `web_access` op's reading of the circle (`web_access` in the dump).
    static var qaWebAccess: [String: Any] = [:]
    /// The last `relay_probe` op's answer (`relay_probe` in the dump; `[:]` until one ran).
    static var qaRelayProbe: [String: Any] = [:]
    /// Successful dump writes, and when the last one landed. See `dump_seq` in the payload.
    nonisolated(unsafe) static var qaDumpSeq: Int = 0
    nonisolated(unsafe) static var qaLastDumpAt = Date.distantPast

    /// The 5s heartbeat dump serializes the WHOLE account (every circle's feed + members + the
    /// delivery/tree diagnostics, then a JSON encode + write) — fine on a QA simulator, a steady
    /// heat source on the owner's daily-driver phone running a Debug build (thermal report,
    /// 2026-09-01: .fair with nothing going on). So the heartbeat only runs where an orchestrator
    /// can actually be watching: the simulator, a launch carrying a QA env (`HAVEN_QA_DUMP=1`, or
    /// the rigs' `HAVEN_SKIP_ONBOARDING`), or once a QA command (drop file / `haven://qa`) has been
    /// processed this launch. The 1.5s drop-file poll itself stays — it is one failed open().
    private static var qaEngaged: Bool = {
        #if targetEnvironment(simulator)
        return true
        #else
        let env = ProcessInfo.processInfo.environment
        return env["HAVEN_QA_DUMP"] == "1" || env["HAVEN_SKIP_ONBOARDING"] != nil
            || env.keys.contains { $0.hasPrefix("HAVEN_QA_") }
        #endif
    }()
    private func startMatrixQaPoller() {
        matrixQaTimer?.invalidate()
        matrixQaTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.processMatrixQaDropFile()
                // HEARTBEAT. The orchestrator's view of this device must not depend on a command
                // arriving: a command can be lost (its writer truncates before writing, so a poll
                // landing in that window reads an empty file), and a failed dump write leaves the
                // file frozen with nothing to say so. Refreshing on a timer decouples the two, so a
                // lost command costs one interval rather than every assertion that follows.
                guard Self.qaEngaged else { return }   // see qaEngaged — no orchestrator, no heartbeat
                if Date().timeIntervalSince(Self.qaLastDumpAt) >= 5 { self.qaWriteDump() }
            }
        }
        // Also honor one-shot launch env (relaunch-driven automation).
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.processMatrixQaEnvironment()
        }
    }

    /// Handle `haven://qa?post=&story=&dm_to=&dm=&call_to=` from `onOpenURL`.
    /// A bare poke (`haven://qa?x=1`) consumes any waiting drop file immediately, so the
    /// v2 driver doesn't have to wait out the 1.5s poll tick.
    @discardableResult
    func handleMatrixQaURL(_ url: URL) -> Bool {
        guard url.scheme == "haven", url.host == "qa" else { return false }
        Self.qaEngaged = true   // an orchestrator is driving this device — the heartbeat dump may run
        processMatrixQaDropFile()
        var items: [String: String] = [:]
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .forEach { if let v = $0.value, !v.isEmpty { items[$0.name] = v } }
        applyMatrixQa(items)
        return true
    }

    private func processMatrixQaDropFile() {
        guard let dir = QaFiles.dir else { return }
        let url = dir.appendingPathComponent("qa-cmd.json")
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return }
        try? FileManager.default.removeItem(at: url)
        Self.qaEngaged = true   // an orchestrator is driving this device — the heartbeat dump may run
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            HavenLog.net("matrix-qa drop: invalid JSON")
            return
        }
        // qa-cmd v2 dialect: an explicit {"op": …} routes through the full driver contract.
        if obj["op"] is String {
            Task { @MainActor in await self.applyMatrixQaV2(obj) }
            return
        }
        var items: [String: String] = [:]
        for (k, v) in obj {
            if let s = v as? String, !s.isEmpty { items[k] = s }
        }
        applyMatrixQa(items)
    }

    private func processMatrixQaEnvironment() {
        let e = ProcessInfo.processInfo.environment
        var items: [String: String] = [:]
        if let v = e["HAVEN_QA_POST"], !v.isEmpty { items["post"] = v }
        if let v = e["HAVEN_QA_STORY"], !v.isEmpty { items["story"] = v }
        if let v = e["HAVEN_QA_DM"], !v.isEmpty { items["dm"] = v }
        if let v = e["HAVEN_QA_DM_TO"], !v.isEmpty { items["dm_to"] = v }
        if let v = e["HAVEN_QA_CALL_TO"], !v.isEmpty { items["call_to"] = v }
        guard !items.isEmpty else { return }
        applyMatrixQa(items)
    }

    private func applyMatrixQa(_ items: [String: String]) {
        guard engine != nil else {
            HavenLog.net("matrix-qa deferred — engine not ready")
            return
        }
        // Media attach: `media=photo|video` and/or `photo_path` / `video_path` (absolute file).
        // Text-only when media is absent. Video prepare is async so those paths hop a Task.
        let mediaKind = (items["media"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let photoPath = (items["photo_path"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let videoPath = (items["video_path"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let wantsMedia = mediaKind == "photo" || mediaKind == "video"
            || !photoPath.isEmpty || !videoPath.isEmpty

        // Every op awaits its engine pass before the dump, so the dump reflects the op.
        let publish: ([String]) async -> Void = { [weak self] refs in
            guard let self else { return }
            if let body = items["post"], !body.isEmpty {
                await self.postNow(body, media: refs)
                HavenLog.net("matrix-qa post body=\(body.prefix(40)) media=\(refs.map { $0.prefix(12) }.joined(separator: ","))")
            }
            if let body = items["story"], !body.isEmpty {
                if refs.isEmpty {
                    await self.postNow(body, media: [], music: nil, retentionSecs: 86_400, story: true)
                } else {
                    await self.postStoryNow(media: refs, caption: body)
                }
                HavenLog.net("matrix-qa story body=\(body.prefix(40)) media=\(refs.map { $0.prefix(12) }.joined(separator: ","))")
            }
            let dmTo = (items["dm_to"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let dmBody = items["dm"] ?? ""
            if dmTo.count == 64, !dmBody.isEmpty {
                await self.qaSendDM(to: dmTo, body: dmBody, refs: refs)
            }
            self.qaWriteDump()   // v2 contract: every qa op refreshes qa-dump.json
        }

        Task { @MainActor in
            if wantsMedia {
                let refs = await Self.qaBuildMediaRefs(photoPath: photoPath, videoPath: videoPath, kind: mediaKind)
                if refs.isEmpty {
                    HavenLog.net("matrix-qa media FAILED — no refs from kind=\(mediaKind) photo=\(photoPath.prefix(40)) video=\(videoPath.prefix(40))")
                }
                await publish(refs)
            } else {
                await publish([])
            }
        }

        let callTo = (items["call_to"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if callTo.count == 64 {
            let name = ContactsStore.shared.name(forNodePrefix: callTo) ?? "Friend"
            CallManager.shared.startCall(peerHex: callTo, name: name)
            HavenLog.net("matrix-qa call to=\(callTo.prefix(8))")
        }
        if items["call_accept"] == "1" || (items["call_accept"] ?? "").lowercased() == "true" {
            CallManager.shared.accept()
            HavenLog.net("matrix-qa call_accept")
        }
        if items["call_hangup"] == "1" || (items["call_hangup"] ?? "").lowercased() == "true" {
            CallManager.shared.endCall()
            HavenLog.net("matrix-qa call_hangup")
        }
    }

    /// Build media refs for matrix QA from paths and/or synthetic fixtures (no camera/picker).
    private static func qaBuildMediaRefs(photoPath: String, videoPath: String, kind: String) async -> [String] {
        var refs: [String] = []
        if !photoPath.isEmpty, let img = PlatformImage(contentsOfFile: photoPath) {
            refs.append(MediaStore.shared.addImage(img))
            HavenLog.net("matrix-qa photo_path → \(refs.last?.prefix(16) ?? "?")")
        } else if kind == "photo" {
            #if os(iOS)
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 480))
            let img = renderer.image { ctx in
                UIColor(red: 0.12, green: 0.56, blue: 1.0, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
                let s = "HavenQA" as NSString
                s.draw(at: CGPoint(x: 200, y: 220), withAttributes: [
                    .font: UIFont.boldSystemFont(ofSize: 48),
                    .foregroundColor: UIColor.white,
                ])
            }
            refs.append(MediaStore.shared.addImage(img))
            #else
            let img = NSImage(size: NSSize(width: 640, height: 480))
            img.lockFocus()
            NSColor(calibratedRed: 0.12, green: 0.56, blue: 1.0, alpha: 1).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: 640, height: 480)).fill()
            img.unlockFocus()
            refs.append(MediaStore.shared.addImage(img))
            #endif
            HavenLog.net("matrix-qa synthetic photo → \(refs.last?.prefix(16) ?? "?")")
        }
        if !videoPath.isEmpty {
            let url = URL(fileURLWithPath: videoPath)
            if FileManager.default.fileExists(atPath: url.path) {
                let bundle = await MediaStore.shared.prepareVideo(url: url)
                if !bundle.isEmpty {
                    refs.append(contentsOf: bundle.mediaRefs)
                    HavenLog.net("matrix-qa video_path → \(bundle.videoRef.prefix(16)) media=\(bundle.mediaRefs.count)")
                } else {
                    HavenLog.net("matrix-qa video_path prepare FAILED \(videoPath.prefix(60))")
                }
            } else {
                HavenLog.net("matrix-qa video_path missing \(videoPath.prefix(60))")
            }
        } else if kind == "video" {
            // Tiny solid-color MP4 written to temp via AVAssetWriter if no fixture path.
            if let url = await Self.qaSyntheticVideoURL() {
                let bundle = await MediaStore.shared.prepareVideo(url: url)
                if !bundle.isEmpty {
                    refs.append(contentsOf: bundle.mediaRefs)
                    HavenLog.net("matrix-qa synthetic video → \(bundle.videoRef.prefix(16))")
                }
                try? FileManager.default.removeItem(at: url)
            }
        }
        return refs
    }

    /// 1s solid-color H.264 clip for matrix video attach when no fixture is staged.
    private static func qaSyntheticVideoURL() async -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("haven-qa-\(UUID().uuidString).mp4")
        let size = CGSize(width: 320, height: 240)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        let fps: Int32 = 10
        let frames = 12
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 5_000_000) }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height),
                                kCVPixelFormatType_32ARGB, attrs as CFDictionary, &pb)
            guard let buf = pb else { continue }
            CVPixelBufferLockBaseAddress(buf, [])
            if let base = CVPixelBufferGetBaseAddress(buf) {
                let shade = Int32(0x40 + min(i * 8, 0x80))
                memset(base, shade, CVPixelBufferGetDataSize(buf))
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            let t = CMTime(value: CMTimeValue(i), timescale: fps)
            adaptor.append(buf, withPresentationTime: t)
        }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed ? url : nil
    }

    // MARK: qa-cmd v2 (docs/QA.md) — {"op": …} dispatch + qa-dump.json answer

    /// Full v2 driver contract. Each op rides the SAME code path the UI uses (post/react/…),
    /// then refreshes `qa-dump.json` so the orchestrator can assert on the resulting state.
    private func applyMatrixQaV2(_ obj: [String: Any]) async {
        guard engine != nil else {
            HavenLog.net("matrix-qa v2 deferred — engine not ready")
            return
        }
        func str(_ k: String) -> String {
            ((obj[k] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let op = str("op").lowercased()
        let body = str("body")
        HavenLog.net("matrix-qa v2 op=\(op)")

        // Content ops honor an explicit "circle_id": switch the active circle through the same
        // store call the UI's circle picker uses, then author normally. Nothing is restored —
        // the QA fleet doesn't care which circle stays selected. A missing or unknown id keeps
        // current behavior (author into whatever circle is active).
        if ["post", "story", "file", "music_post", "gif_post", "emoji_add", "emoji_remove"].contains(op) {
            let target = str("circle_id").isEmpty ? str("circle") : str("circle_id")
            if !target.isEmpty {
                if circles.contains(where: { $0.id == target }) {
                    setActiveCircle(target)
                } else {
                    HavenLog.net("matrix-qa v2 unknown circle_id=\(target.prefix(24)) — authoring into active")
                }
            }
        }

        switch op {
        #if DEBUG
        case "adopt_code":
            // QA: become another device's account through the real transfer-code path (the
            // history-handoff E2E links two simulators into one account this way).
            let ok = AccountStore.qaShared?.restore(fromTransferCode: str("code")) ?? false
            HavenLog.net("matrix-qa v2 adopt_code: \(ok ? "adopted" : "FAILED")")
            return
        case "posts_bulk":
            // QA: a history big enough to span many handoff pages.
            let n = Int(str("count")) ?? 50
            // "photo_every": every k-th post carries a DISTINCT generated photo (distinct bytes →
            // distinct content refs), so a handoff test has real media to move.
            let every = Int(str("photo_every")) ?? 0
            for i in 0..<n {
                var refs: [String] = []
                #if os(iOS)
                if every > 0, i % every == 0 {
                    let img = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 700)).image { ctx in
                        UIColor(hue: CGFloat(i % 37) / 37, saturation: 0.6, brightness: 0.9, alpha: 1).setFill()
                        ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 700))
                        ("handoff \(i) \(UUID().uuidString.prefix(8))" as NSString).draw(at: CGPoint(x: 40, y: 320),
                            withAttributes: [.font: UIFont.boldSystemFont(ofSize: 56), .foregroundColor: UIColor.white])
                    }
                    refs = [MediaStore.shared.addImage(img)]
                }
                #endif
                await postNow("\(body.isEmpty ? "bulk" : body) \(i)", media: refs)
            }
            HavenLog.net("matrix-qa v2 posts_bulk: \(n)")
            qaWriteDump()
            return
        case "history_request":
            HistoryHandoff.shared.requestHistory(reason: "qa")
            return
        case "history_cancel":
            HistoryHandoff.shared.cancelTransfer()
            return
        case "history_status":
            let st = HistoryHandoff.shared.status
            HavenLog.net("matrix-qa v2 history_status: \(st.phase) \(st.done)/\(st.total)")
            return
        case "recover_set_aside":
            // QA: the Settings "Recover earlier posts & messages" action, headless.
            let n = await recoverSetAsideState(ownOtherIdentities: [])
            HavenLog.net("matrix-qa v2 recover_set_aside: \(n.map(String.init) ?? "nothing")")
            qaWriteDump()
            return
        case "approve_connections":
            // QA: approve every pending connection request.
            //
            // Nothing in the driver could do this, so a fleet where B reached A's OTHER devices as
            // a stranger simply stopped: Android and desktop sat on an un-approvable "Matrix Stub
            // Host" request forever, and every assertion about B's content on those legs failed for
            // a reason that had nothing to do with the product. An automated suite cannot depend on
            // somebody tapping Approve.
            let reqs = ConnectionsStore.shared.pending
            for r in reqs { await approveConnectionNow(r) }
            HavenLog.net("matrix-qa v2 approve_connections: approved \(reqs.count)")
            qaWriteDump()
            return
        case "relay_history_resync":
            // QA: Settings ▸ Devices ▸ "Load history from your relays", headless. `reset_journal`
            // forgets the resync's own ingested journal first (a clean first run); progress and the
            // summary land in the dump's `relay_history` block.
            if (obj["reset_journal"] as? Bool) == true { RelayHistoryResync.shared.resetJournal() }
            RelayHistoryResync.shared.start()
            qaWriteDump()
            return
        case "relay_history_cancel":
            RelayHistoryResync.shared.cancel()
            qaWriteDump()
            return
        case "relay_backoff_reset":
            // QA: start a fresh peak-backoff window (the newfriend step measures its own span).
            RelayHealth.shared.qaResetPeak()
            qaWriteDump()
            return
        case "relay_link":
            // QA: the link You → Advanced → Relay hands to `haven-relay run --link` — every circle I
            // am in, with its members. The multirelay e2e starts A's own CLI relay from it.
            Self.qaRelayLink = relayLinkForAllCircles() ?? ""
            qaWriteDump()
            return
        case "pair_answer":
            // QA: Link a device → "Scan its code" / paste. Answers the `haven-pair:` code another
            // device (a browser) is showing — the same call the screen makes; the outcome is
            // `pair_answer` in the dump, and the request it leads to is `enroll_pending`.
            let code = str("code")
            Task { @MainActor in
                Self.qaPairAnswer = "\(await self.answerPairCode(code))"
                self.qaWriteDump()
            }
            return
        case "enroll_confirm":
            // QA: "Link this device" on the confirmation a link request raises.
            if let req = pendingEnrollRequest { confirmSeedlessEnroll(req) }
            qaWriteDump()
            return
        case "web_access":
            // QA: the "Allow this circle in web browsers" switch (circle settings / a conversation).
            let cid = str("circle_id").isEmpty ? "default" : str("circle_id")
            // Without `allow` the op only READS the circle's standing (another member's answer
            // changes it after the switch was flipped here).
            let allow = obj["allow"] as? Bool
            Task { @MainActor in
                if let allow { await self.setCircleWebAccess(allow, in: cid) }
                let st = await self.circleWebAccess(cid)
                Self.qaWebAccess = ["circle_id": cid, "allowed": st?.allowed ?? false, "mine": st?.mine ?? false,
                                    "can_sign": st?.canSign ?? false, "waiting_on": st?.waitingOn.count ?? 0]
                self.qaWriteDump()
            }
            return
        case "add_relay":
            // QA: Storage → "Connect a relay" → paste. Same call the sheet makes: a bare node id or
            // the interface JSON `haven-relay` prints, adopted for `circle_ids` (all circles when
            // absent), optionally as the default relay. Announces frame 19 like the UI does.
            var raw = str("relay")
            if raw.isEmpty, let o = obj["relay"], JSONSerialization.isValidJSONObject(o),
               let d = try? JSONSerialization.data(withJSONObject: o) {
                raw = String(decoding: d, as: UTF8.self)
            }
            let wanted = (obj["circle_ids"] as? [String]) ?? []
            let targets = wanted.isEmpty ? circles.map(\.id) : wanted.filter { cid in circles.contains { $0.id == cid } }
            adoptRelayNode(raw, circleIds: targets, setDefault: (obj["default"] as? Bool) ?? false)
            HavenLog.net("matrix-qa v2 add_relay: \(targets.count) circle(s) default=\((obj["default"] as? Bool) ?? false)")
            qaWriteDump()
            return
        case "forget_relay":
            // QA: the relay row's Forget action.
            let hex = str("hex").lowercased()
            if hex.count == 64 { forgetRelay(hex) }
            qaWriteDump()
            return
        case "host_relay":
            // QA: the "Host a relay on this device" toggle (Relays settings). The multirelay e2e takes
            // B's in-app relay offline and brings it back while A keeps posting.
            RelayHost.shared.setEnabled((obj["on"] as? Bool) ?? true)
            qaWriteDump()
            return
        case "host_web_access":
            // QA: Storage → "Web access" on a hosting Mac (serve the web client under /app/ on the
            // relay's front door). The dump's `host_web` says what this build can do and is doing.
            #if os(macOS)
            RelayHost.shared.setWebAccess((obj["on"] as? Bool) ?? true)
            #endif
            qaWriteDump()
            return
        case "remove_member":
            // QA: Circle settings → member → Remove. Durable tombstone + epoch rotation, same call.
            let who = str("dm_to").lowercased()
            let cid = str("circle_id")
            if who.count == 64, circles.contains(where: { $0.id == cid }) { removeFromCircle(who, circleId: cid) }
            qaWriteDump()
            return
        case "relay_probe":
            // QA: one request against a relay, signed as THIS device (SharedStore.qaProbe). Method
            // GET | PUT | HEAD | LIST; `body` (PUT) is sent as UTF-8.
            let node = str("relay").lowercased()
            let method = str("method").uppercased()
            let key = str("key")
            Self.qaRelayProbe = ["relay": node, "method": method, "key": key, "status": 0, "pending": true]
            qaWriteDump()
            Task { @MainActor [weak self] in
                let r = await SharedStore.qaProbe(node: node, method: method.isEmpty ? "GET" : method,
                                                  key: key, body: Data(body.utf8))
                Self.qaRelayProbe = r
                self?.qaWriteDump()
            }
            return
        case "heavy_work_override":
            // QA: force HeavyWorkPolicy's suspendHeavyIO (as a call / Low Power Mode / heat would)
            // so the e2e can prove the serve gate without a real call. {"suspend":false} lifts it.
            let suspend = (obj["suspend"] as? Bool) ?? true
            HeavyWorkMonitor.shared.qaOverride(suspend: suspend, reason: str("reason"))
            qaWriteDump()
            return
        case "ice_override":
            // QA: point this client's call ICE at a TURN server the harness names ({"urls":[...],"user","pass"}),
            // the way a circle relay's announce would. The e2e's circle has no relay of its own, and the
            // Docker-host emulator and the guest share no UDP path, so a TURN both can reach is the only route
            // for call media between them. Empty `urls` clears it. DEBUG qa op, like every other one here.
            let urls = (obj["urls"] as? [String]) ?? []
            HavenFabric.shared.updateTurn(urls: urls, user: str("user"), pass: str("pass"))
            qaWriteDump()
            return
        case "media_ask":
            // QA: send a DIRECT peer ask (frame 3/33) for `ref`, bypassing the relay-first requester
            // path — the only way to make a friend's serve gate decide something on demand.
            let ref = str("ref")
            if !ref.isEmpty {
                let me = myNodeHex
                var payload = Data(me.utf8); payload.append(Data(ref.utf8))
                askForMedia(ref: ref, myHex: me, plain: payload)
            }
            qaWriteDump()
            return
        case "link_constraint":
            // QA: force the link constraint so the satellite path can be exercised off a satellite.
            // `Ultra` is otherwise unreachable in a simulator — see LowDataMonitor.debugForce.
            let level = str("level").lowercased()
            let forced: LinkConstraint? = level == "ultra" ? .ultra
                : level == "low" ? .low
                : level == "normal" ? .normal
                : nil     // anything else (or "auto") hands control back to the real path monitor
            LowDataMonitor.shared.debugForce(forced)
            qaWriteDump()
            return
        #endif
        case "post", "story", "dm":
            // Media-carrying ops share the async ref build (photo sync, video prepare hops a Task).
            let mediaKind = str("media").lowercased()
            let photoPath = str("photo_path")
            let videoPath = str("video_path")
            let wantsMedia = mediaKind == "photo" || mediaKind == "video"
                || !photoPath.isEmpty || !videoPath.isEmpty
            var refs: [String] = []
            if wantsMedia {
                refs = await Self.qaBuildMediaRefs(photoPath: photoPath, videoPath: videoPath, kind: mediaKind)
                if refs.isEmpty {
                    HavenLog.net("matrix-qa v2 media FAILED — no refs from kind=\(mediaKind)")
                }
            }
            // The op's engine pass completes before the dump below, so the dump reflects it.
            switch op {
            case "post":
                await postNow(body, media: refs)
            case "story":
                let caption = str("caption").isEmpty ? body : str("caption")
                if refs.isEmpty {
                    await postNow(caption, media: [], music: nil, retentionSecs: 86_400, story: true)
                } else {
                    await postStoryNow(media: refs, caption: caption)
                }
            case "dm":
                await qaSendDM(to: str("dm_to").lowercased(), body: body, refs: refs)
            default: break
            }
            qaMarkUserActive(mutating: true)
            qaWriteDump()
            return

        case "perf_reset":
            // Zero the responsiveness counters (the dump's `perf`) so an e2e step measures only
            // what happens after this point.
            HavenPerf.shared.reset()
            Self.qaReactLatency = [:]
            qaWriteDump()
            return

        case "relay_emoji_refresh":
            // Fetch every adopted relay's emoji packs NOW (bypassing the 15-minute poll) through the same
            // signed relay GET the media path uses; the dump's `emoji.relay_packs` reports what verified.
            await RelayEmojiPacks.shared.refresh()
            try? await Task.sleep(nanoseconds: 800_000_000)   // images arrive on their own tasks
            Self.qaLastOp = ["op": op]
            qaWriteDump()
            return

        case "emoji_add", "emoji_remove", "gif_react", "gif_post", "motion":
            // Custom emoji / GIF ops (docs/GIFS-AND-CUSTOM-EMOJI.md ▸ Soren QA coverage). Each rides
            // the code the UI calls: the core's image sniffer, the caps, sealing as media, the
            // `:name:` → token rewrite inside `postNow`. A refusal lands in the dump's `last_op.error`
            // and changes nothing.
            var err: String?
            switch op {
            case "emoji_add":
                if let data = Data(base64Encoded: str("image_b64")) {
                    if case .failure(let e) = await addCustomEmoji(circleId: activeCircleId, name: str("name"), imageData: data, autoFit: false) { err = e.message }
                } else { err = "image_b64 is not base64" }
            case "emoji_remove":
                removeCustomEmoji(circleId: activeCircleId, name: str("name"))
                try? await Task.sleep(nanoseconds: 400_000_000)
            case "gif_react":
                let target = str("target_id")
                if let data = Data(base64Encoded: str("image_b64")), let cid = await qaFindCircleId(ofEvent: target) {
                    if case .failure(let e) = await reactGif(circleId: cid, target: target, data: data) { err = e.message }
                } else { err = "gif_react: target or image not found" }
            case "gif_post":
                if let data = Data(base64Encoded: str("image_b64")) {
                    // Staged exactly as a keyboard paste / insert is: the same ingest, the same 16 MB cap.
                    switch await AnimatedAttachment.ingest(data) {
                    case .success(let r): await postNow(body, media: [r.ref])
                    case .failure(let f): err = AnimatedAttachment.message(f)
                    }
                } else { err = "image_b64 is not base64" }
            default:
                MotionStore.shared.setMode(qa: str("mode").lowercased())
            }
            Self.qaLastOp = err.map { ["op": op, "error": $0] } ?? ["op": op]
            refreshEmojiSet(activeCircleId)
            try? await Task.sleep(nanoseconds: 300_000_000)
            qaWriteDump()
            return

        case "react":
            let target = str("target_id"), emoji = str("emoji")
            if !target.isEmpty, !emoji.isEmpty, let cid = await qaFindCircleId(ofEvent: target) {
                // Local end-to-end latency, the way a tap experiences it: the reaction path starts
                // (tap) → the engine has applied + sealed it → a feed rebuild has published it.
                let t0 = DispatchTime.now().uptimeNanoseconds
                let refreshesBefore = HavenPerf.shared.refreshCountNow
                await reactMessageNow(in: cid, target, emoji)   // the same reaction path the UI uses
                let t1 = DispatchTime.now().uptimeNanoseconds
                // `reactMessageNow` kicks a refresh; wait (bounded) for it to land.
                let deadline = t1 + 5_000_000_000
                while HavenPerf.shared.refreshCountNow == refreshesBefore,
                      DispatchTime.now().uptimeNanoseconds < deadline {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                let t2 = DispatchTime.now().uptimeNanoseconds
                let published = HavenPerf.shared.refreshCountNow != refreshesBefore
                Self.qaReactLatency = [
                    "engineAppliedMs": Double(t1 - t0) / 1_000_000,
                    "publishedMs": published ? Double(t2 - t0) / 1_000_000 : -1,
                ]
                HavenLog.net("matrix-qa v2 react latency engine=\(Int(Double(t1 - t0) / 1_000_000))ms published=\(published ? Int(Double(t2 - t0) / 1_000_000) : -1)ms")
            } else {
                HavenLog.net("matrix-qa v2 react: target not found id=\(target.prefix(16))")
            }

        case "comment":
            let target = str("target_id")
            if !target.isEmpty, !body.isEmpty, let cid = await qaFindCircleId(ofEvent: target) {
                await commentMessageNow(in: cid, target, body)
            } else {
                HavenLog.net("matrix-qa v2 comment: target not found id=\(target.prefix(16))")
            }

        case "invite_link":
            // Mint (or reuse) the ticketed invite link and expose it via the dump — the
            // invite_offline e2e reads it, kills this app, and has the peer accept it.
            if AccountStore.qaShared?.account == nil {
                HavenLog.net("matrix-qa v2 invite_link: no account (qaShared=\(AccountStore.qaShared == nil ? "nil" : "set")) — link not minted")
            }
            if let acct = AccountStore.qaShared?.account {
                Self.qaInviteLink = InviteHints.appendQuery(
                    in: InviteHints.embed(in: acct.havenLink(domain: HavenSite.inviteDomain),
                                          deviceIds: inviteDeviceIds()),
                    name: "t",
                    value: FriendInviteStore.shared.currentTicketLinkValue() ?? "")
                HavenLog.net("matrix-qa v2 invite_link: ticketed=\(Self.qaInviteLink.contains("t="))")
            }

        case "connect_link":
            let uri = str("uri")
            if !uri.isEmpty, let f = try? parseLink(s: uri) {
                ContactsStore.shared.add(name: "Friend", idHex: f.idHex, verificationHex: f.verificationHex)
                clearCircleRemovalEverywhere(idHex: f.idHex, circleId: "default")
                ConnectionsStore.shared.clearIgnored(f.idHex)
                recordDeviceHints(accountHex: f.idHex, deviceIds: InviteHints.extract(from: uri))
                if let tv = InviteHints.queryValue(from: uri, name: "t") {
                    FriendInviteStore.shared.acceptTicket(linkValue: tv)
                }
                syncWithContacts(force: true)
                HavenLog.net("matrix-qa v2 connect_link: accepted \(f.idHex.prefix(8))")
            }

        case "profile":
            let name = str("name")
            if !name.isEmpty {
                // The real settings path: the didSet persists + stamps the LWW timestamp
                // (self-sync carries it to my other devices), then push my card to contacts.
                ProfileStore.shared.displayName = name
                rebroadcastProfile()
            }

        case "circle_create":
            let name = str("name")
            if !name.isEmpty { await createCircleNow(name: name) }   // same engine call the UI uses

        case "circle_invite":
            let cid = str("circle_id"), hex = str("dm_to").lowercased()
            if !cid.isEmpty, hex.count == 64, let engine {
                // Mirror addContactToActiveCircle for a specific circle: deliberate add lifts
                // any removal tombstone, then greet + back-fill so the circle forms on theirs.
                ConnectionsStore.shared.clearCircleRemoval(hex, circleId: cid)
                await engine.run { s in
                    s.clearCircleRemoval(circleId: cid, nodeHex: hex)
                    try? s.addExistingToCircle(circleId: cid, nodeHex: hex)
                }
                forceHelloNextSync(hex, circleId: cid)   // invite rides the hello — never warm-skip
                persistUserAction(); await reloadCircles()
                syncWithContacts()
            } else {
                HavenLog.net("matrix-qa v2 circle_invite: bad args circle=\(cid.prefix(24)) hex=\(hex.prefix(8))")
            }

        case "file":
            let path = str("file_path")
            if !path.isEmpty, FileManager.default.fileExists(atPath: path) {
                // Same path the share/file picker takes: zip → `file_` ref → regular post.
                let ref = MediaStore.shared.addFile(url: URL(fileURLWithPath: path))
                if ref.isEmpty { HavenLog.net("matrix-qa v2 file: addFile failed \(path.suffix(40))") }
                else { await postNow(body, media: [ref]) }
            } else {
                HavenLog.net("matrix-qa v2 file: missing \(path.suffix(60))")
            }

        case "music_post":
            let music = obj["music"] as? [String: Any]
            let title = (music?["title"] as? String) ?? ""
            let artist = (music?["artist"] as? String) ?? ""
            // Song-card post path (composer + song picker) — a synthetic catalog id like DemoSeed's.
            await postNow(body, media: [], music: TrackRefFfi(catalogId: "qa-\(title)", title: title, artist: artist,
                                                              artworkUrl: "", durationMs: 0))

        case "mark_read":
            let cid = str("circle_id")
            if !cid.isEmpty {
                DMReadStore.shared.markRead(cid)
            } else {
                for c in circles where c.id.hasPrefix("dm:") { DMReadStore.shared.markRead(c.id) }
            }

        // Call ops. Calls were the one field failure the suite could not reproduce, because it had
        // no way to place or answer one — so "connects but carries no media" shipped twice.
        case "call":
            let peer = str("dm_to").lowercased()
            if peer.count == 64 {
                let name = ContactsStore.shared.name(forNodePrefix: peer) ?? "Friend"
                CallManager.shared.startCall(peerHex: peer, name: name)
            } else {
                HavenLog.net("matrix-qa call: bad dm_to")
            }

        case "call_accept":
            CallManager.shared.accept()

        case "call_end":
            CallManager.shared.endCall()

        case "call_video":
            // Idempotent for QA: only toggle when the current state differs from what was asked.
            let want = str("on") != "false"
            if CallManager.shared.videoOn != want { CallManager.shared.toggleVideo() }

        case "dump":
            break   // the shared dump write below is the whole op

        default:
            HavenLog.net("matrix-qa v2 unknown op=\(op)")
            qaWriteDump()
            return   // not a user action — leave the sync cadence untouched
        }
        // Every recognized op models a user actively using the app; `dump` is the one
        // non-mutating op — it marks activity but must NOT force a poll (see qaMarkUserActive).
        qaMarkUserActive(mutating: op != "dump")
        qaWriteDump()
    }

    /// qa-cmd v2 cadence contract: a qa op represents a user ACTIVELY using the app, so every op
    /// resets the adaptive idle multiplier exactly like the real user-activity/foreground hook
    /// (`bumpActivity`). Mutating ops additionally nudge an immediate mailbox poll — the slim
    /// `pollMailboxNow` path, NOT the full Multipeer `forceSync` — so freshly authored content
    /// uploads now. `dump` deliberately skips the poll: receivers must converge at their real
    /// active-cadence poll, keeping measured convergence latency honest.
    private func qaMarkUserActive(mutating: Bool) {
        bumpActivity()
        if mutating { pollMailboxNow() }
    }

    /// Author a DM (used by both the legacy `dm_to`+`dm` keys and the v2 `dm` op).
    private func qaSendDM(to dmTo: String, body: String, refs: [String]) async {
        guard dmTo.count == 64, !body.isEmpty else { return }
        let name = ContactsStore.shared.name(forNodePrefix: dmTo) ?? "Friend"
        let cid = startDM(with: dmTo, name: name)
        // Through `sendMessage`, the SAME path the UI uses, rather than calling `social.post`
        // directly. The driver's whole contract is that a driven action is indistinguishable from a
        // clicked one, and this one was not: it passed the raw refs, so it skipped
        // `withPreviewMarkers`/`withThumbMarkers` and a QA-sent DM carried no companion markers at
        // all. The satellite DM lane therefore failed against a product that attaches them
        // correctly — the harness was testing a path no user can take.
        //
        // It also picks up what the hand-rolled version had drifted from: the authored-media
        // enqueue, the roster publish + relay reannounce that heal a 403-before-roster on a media
        // DM, and the share-suggestion donation.
        _ = await authorMessage(to: cid, body, media: refs, music: nil)
        persist(); refresh()
        HavenLog.net("matrix-qa dm to=\(dmTo.prefix(8)) circle=\(cid.prefix(24)) body=\(body.prefix(40)) media=\(refs.count)")
    }

    /// Which circle holds this post (or comment) id? QA-only scan across every circle's feed —
    /// react/comment targets arrive as bare event ids from another device's dump.
    private func qaFindCircleId(ofEvent target: String) async -> String? {
        guard let engine, !target.isEmpty else { return nil }
        let nowMs = now()
        return await engine.run { s in
            for c in s.circles() {
                for item in s.feed(circleId: c.id, nowMs: nowMs, viewerRetentionSecs: nil)
                where item.id == target || item.comments.contains(where: { $0.id == target }) {
                    return c.id
                }
            }
            return nil
        }
    }

    /// One circle's worth of dump state, snapshotted off-main via the engine gate.
    private struct QaCircleSnapshot {
        let circle: CircleInfoFfi
        let items: [FeedItemFfi]
        let members: [String]
    }

    /// Stale-write guard: only the newest dump request may land (ops fire back-to-back).
    private var qaDumpGeneration: UInt64 = 0

    /// Write `qa-dump.json` next to the drop file — the v2 contract's answer after every op.
    /// Engine reads (feed() decodes every envelope) happen off-main like `refresh`; the
    /// MainActor-bound bits (MediaStore.has, ProfileStore) assemble + write on main.
    private func qaWriteDump() {
        guard let engine else { return }
        qaDumpGeneration &+= 1
        let gen = qaDumpGeneration
        let nowMs = now()
        Task { @MainActor [weak self] in
            // The diagnostics JSON (delivery + tree chain) rides the same pass — those two used to be
            // read on the main actor after the hop back, which was an engine lock on main per dump.
            let (snapshot, delivery, treeChain): ([QaCircleSnapshot], String, String) = await engine.run { s in
                let snap = s.circles().map { c in
                    QaCircleSnapshot(circle: c,
                                     items: s.feed(circleId: c.id, nowMs: nowMs, viewerRetentionSecs: nil),
                                     members: s.contactNodeIds(circleId: c.id))
                }
                return (snap, s.diagDeliveryJson(), s.debugTreeChainJson())
            }
            guard let self, self.qaDumpGeneration == gen else { return }
            self.qaWriteDumpFile(snapshot, accountHex: self.myNodeHex, tsMs: nowMs,
                                 delivery: delivery, treeChain: treeChain)
        }
    }

    /// The honest-progress UI's state, for the cross-device e2e (schema in docs/QA.md ▸ "Progress
    /// fields"): what the composer pill says for the active circle, every transfer a placeholder is
    /// showing, the wanted/received media counters, and the history handoff banner.
    private func qaProgressDump() -> [String: Any] {
        let circle = activeCircleId
        let badge = syncStatus(circleId: circle)
        let up = BackgroundUploader.shared.progress
        let state = badge.dumpState
        let t = MediaTransferState.shared
        var transfers: [[String: Any]] = []
        for ref in t.downloading.union(t.waitingForSender).sorted() {
            if let p = incoming[ref] {
                transfers.append(["ref": ref, "got": p.got.count, "total": p.total, "lane": "peer"])
            } else if t.downloading.contains(ref) {
                let p = t.restoreProgress[ref]
                transfers.append(["ref": ref, "got": p?.done ?? 0, "total": p?.total ?? 0, "lane": "relay"])
            } else {
                transfers.append(["ref": ref, "got": 0, "total": 0, "lane": "waitingForUpload"])
            }
        }
        let h = HistoryHandoff.shared.status
        let role: String
        let hState: String
        switch h.phase {
        case .idle: role = "none"; hState = "idle"
        case .waitingForSource: role = "target"; hState = "waiting"
        case .receiving: role = "target"; hState = "receiving"
        case .received: role = "target"; hState = "received"
        case .noAnswer: role = "target"; hState = "noAnswer"
        case .sending: role = "source"; hState = "sending"
        case .cancelled: role = "none"; hState = "cancelled"
        }
        return [
            "sync_badge": [
                "circle": circle,
                "state": state,
                "pending_user_uploads": up.pending(circle),
                "pending_media": up.mediaPending(circle),
                "flush_done": up.flushDoneByCircle[circle] ?? 0,
                "flush_total": up.flushTotalByCircle[circle] ?? 0,
            ] as [String: Any],
            // Every change of what the pill showed, newest last (≤ 20) — the `progress` step asserts
            // the synced → syncing → synced sequence from this rather than hoping to sample it.
            "sync_badge_history": syncBadgeHistory.entries.map {
                ["circle": $0.circle, "state": $0.state, "detail": $0.detail,
                 "pending": $0.pending, "atMs": $0.atMs] as [String: Any]
            },
            "media_transfers": transfers,
            "media_wanted_count": wantedMedia.count,
            "media_received_count": SyncMetrics.shared.nbMediaIn,
            // Refs a placeholder shows as given up ("No longer available") — the e2e `progress`
            // step asserts a transfer that is still receiving bytes never lands here.
            "media_gave_up": unavailableMedia.sorted(),
            "history_handoff": [
                "role": role, "state": hState, "done": h.done, "total": h.total,
                "media_done": h.mediaDone, "media_total": h.mediaTotal,
            ] as [String: Any],
            "relay_history": RelayHistoryResync.shared.qaSnapshot,
        ]
    }

    /// Per-relay backoff (RelayHealth) annotated with the pending-enrollment state: a ticket relay
    /// that refuses us before the inviter enrolls us is on a flat short retry, reported as
    /// `reason: "pendingEnrollment"` — the newfriend step asserts it never escalates to a long window.
    private func qaRelayBackoff() -> [String: Any] {
        var out = RelayHealth.shared.qaSnapshot()
        let pending = RelayEnrollment.pendingRelays()
        var relays = (out["relays"] as? [[String: Any]]) ?? []
        for i in relays.indices where pending.contains(((relays[i]["relay"] as? String) ?? "").lowercased()) {
            relays[i]["reason"] = "pendingEnrollment"
        }
        for r in pending where !relays.contains(where: { (($0["relay"] as? String) ?? "").lowercased() == r }) {
            relays.append(["relay": r, "fails": 0, "backoff_until_ms": 0, "backoff_remaining_ms": 0,
                           "reason": "pendingEnrollment"])
        }
        out["relays"] = relays
        out["pending_enrollment"] = pending
        out["pending_enrollment_refusals"] = QaMediaStats.count("pending_enrollment_refusals")
        return out
    }

    private func qaWriteDumpFile(_ snapshot: [QaCircleSnapshot], accountHex: String, tsMs: UInt64,
                                 delivery: String, treeChain: String) {
        guard let dir = QaFiles.dir else { return }
        #if os(iOS)
        let device = "ios"
        #else
        let device = Bundle.main.bundleIdentifier?.contains("qa.stub") == true ? "mac-stub" : "mac"
        #endif
        let me = myNodeHex
        var posts: [(ts: UInt64, row: [String: Any])] = []
        var dms: [String: [[String: Any]]] = [:]
        var circles: [[String: Any]] = []
        var ownPosts: [(id: String, refs: [String])] = []   // relay_first upload-before-broadcast check
        for snap in snapshot {
            circles.append(["id": snap.circle.id, "name": snap.circle.name, "members": snap.members])
            if snap.circle.id.hasPrefix("dm:") {
                // DM threads keyed by the peer's full account hex (group DMs fall back to the id body).
                let peer = snap.members.first(where: { $0 != me }) ?? String(snap.circle.id.dropFirst(3))
                var rows = dms[peer] ?? []
                for item in snap.items where !item.unsent {
                    // Fetchable blobs only — `poster:`/`thumb:` markers aren't bytes and must not
                    // be able to fail the orchestrator's media-blob gate (Android realRefs /
                    // desktop media_present already skip them; the stub runs THIS file).
                    let real = item.media.filter { !MediaStore.isSynthetic($0) }
                    // Companion markers on DM rows too. Without these the preview tier is
                    // invisible to QA in DMs specifically — the satellite assertions read
                    // `media_markers`, so a DM could carry (or fail to carry) a preview and no test
                    // could tell. DMs seal per-message under the sender ratchet rather than the
                    // circle epoch, so they are a genuinely different path and need their own proof.
                    rows.append(["id": item.id, "body": item.body,
                                 "media_refs": real,
                                 "media_present": real.map { MediaStore.shared.has($0) },
                                 "media_markers": item.media.filter { MediaStore.isSynthetic($0) },
                                 "companions_present": Dictionary(
                                    item.media.compactMap { m -> (String, Bool)? in
                                        let companion = MediaVariants.parsePreview(m)?.preview
                                            ?? MediaVariants.parseThumb(m)?.thumb
                                            ?? MediaVariants.parsePoster(m)?.poster
                                            ?? MediaVariants.parseOriginal(m)?.original
                                        guard let companion else { return nil }
                                        return (companion, MediaStore.shared.has(companion))
                                    // Two markers can legally name the SAME companion blob
                                    // (crashed live: uniqueKeysWithValues traps on duplicates).
                                    }, uniquingKeysWith: { a, _ in a })])
                }
                dms[peer] = rows
            } else {
                for item in snap.items where !item.unsent {
                    // Same synthetic-marker filter as the DM rows above: a `poster:`/`thumb:`
                    // marker can never be present, and mapping `has()` over it pinned a video
                    // post's media_present at [true, false, true] forever — the E2E video-blob
                    // gate failed even after the blob demonstrably landed on the relay.
                    let real = item.media.filter { !MediaStore.isSynthetic($0) }
                    if item.isMe { ownPosts.append((item.id, real)) }
                    posts.append((item.createdAt, [
                        "id": item.id,
                        "body": item.body,
                        "circle": snap.circle.id,
                        "story": item.story,
                        "caption": item.story ? item.body : NSNull(),
                        "media_refs": real,
                        "media_present": real.map { MediaStore.shared.has($0) },
                        // Companion MARKERS (`preview:`/`thumb:`/`poster:`/`orig:`) and whether the
                        // blobs they name are here.
                        //
                        // `real` above deliberately drops synthetic refs, and the bare companion ref
                        // is never listed in a post's media either — so without this a preview is
                        // invisible to QA even when it exists, is stored, and is on the wire. The
                        // satellite assertions were checking for something the dump could not
                        // report, which is a test that cannot pass rather than a product that
                        // cannot work.
                        "media_markers": item.media.filter { MediaStore.isSynthetic($0) },
                        "companions_present": Dictionary(
                            item.media.compactMap { m -> (String, Bool)? in
                                let companion = MediaVariants.parsePreview(m)?.preview
                                    ?? MediaVariants.parseThumb(m)?.thumb
                                    ?? MediaVariants.parsePoster(m)?.poster
                                    ?? MediaVariants.parseOriginal(m)?.original
                                guard let companion else { return nil }
                                return (companion, MediaStore.shared.has(companion))
                            // Same duplicate-companion tolerance as the DM rows above.
                            }, uniquingKeysWith: { a, _ in a }),
                        "reactions": Dictionary(item.reactions.map { ($0.emoji, Int($0.count)) }, uniquingKeysWith: +),
                        "comments": item.comments.filter { !$0.unsent }.map { ["id": $0.id, "body": $0.body] },
                    ]))
                }
            }
        }
        let dump: [String: Any] = [
            "device": device,
            "account_hex": accountHex,
            "ts_ms": tsMs,
            "posts": posts.sorted { $0.ts > $1.ts }.prefix(100).map { $0.row },   // newest 100
            "dms": dms,
            "profile": ["name": ProfileStore.shared.displayName],
            "circles": circles,
            // Call state, including inbound RTP byte counters. "connected" is NOT evidence a call
            // works — the field failure was both sides connected with zero audio either way — so QA
            // asserts on bytes actually received (CallManager.qaMediaSnapshot, refreshed per dump).
            "call": CallManager.shared.qaSnapshot(),
            // Relay-first media counters + the heavy-work gate (e2e step `relayfirst`, docs/QA.md).
            "relay_first": QaMediaStats.snapshot(ownPosts: ownPosts),
            "heavy_work": QaMediaStats.heavyWork(),
            // Own-post media blobs still owed to a relay (sync_badge.pending_user_uploads counts EVENTS).
            "pending_media_uploads": ownPosts.reduce(0) { n, p in n + p.refs.filter { MediaBackupQueue.shared.hasPending($0) }.count },
            // Launch timing since process start (e2e step `launch`).
            "launch": QaLaunch.snapshot(),
            // Friendship state (e2e step `newfriend`): who we know, who is waiting on approval,
            // which circles have a relay/mailbox, and each relay's backoff window.
            "contacts": ContactsStore.shared.contacts.map { ["hex": $0.idHex, "name": $0.name] },
            "pending_connections": ConnectionsStore.shared.pending.map { $0.idHex },
            "circle_relays": Dictionary(circles.map { ($0["id"] as? String ?? "", SharedStore.hasMailbox($0["id"] as? String ?? "")) },
                                        uniquingKeysWith: { a, _ in a }),
            "relay_backoff": qaRelayBackoff(),
            // Per-relay view (e2e step `multirelay`, docs/QA.md): URLs, token fingerprint, health,
            // circles served here, and the HTTP outcome counters.
            "relay_stats": SharedStore.qaRelayStats(),
            "relay_link": Self.qaRelayLink,
            "pair_answer": Self.qaPairAnswer,
            "enroll_pending": pendingEnrollRequest?.name ?? "",
            "web_access": Self.qaWebAccess,
            "host_web": Self.qaHostWeb(),
            "hosted_relay": ["node": RelayHost.shared.nodeId, "serving": RelayHost.shared.serving,
                             "enabled": RelayHost.shared.enabled, "httpPort": Int(RelayHost.shared.mediaHttpPort ?? 0),
                             "front_door_settled": RelayHost.shared.frontDoorSettled,
                             "fabric_rebinding": fabricRebindPending || fabricRebindInFlight],
            "relay_probe": Self.qaRelayProbe,
            // Custom emoji / GIFs / motion (docs/GIFS-AND-CUSTOM-EMOJI.md ▸ Soren QA coverage).
            "emoji": qaEmojiDump(snapshot),
            "last_op": Self.qaLastOp,
            // Liveness: strictly increasing while the driver is healthy. The orchestrator watches it
            // to tell a FROZEN dump apart from a device that genuinely received nothing — they are
            // indistinguishable from the file alone, and they need opposite fixes.
            "dump_seq": Self.qaDumpSeq,
            // Offline friend invites: the minted link (invite_link op) and both state lists, so
            // the e2e can assert drop-landed / consumed / granted across kills and relaunches.
            "invite_link": Self.qaInviteLink,
            // Responsiveness counters (HavenPerf) — names are a contract with the e2e suite.
            "perf": HavenPerf.shared.snapshot(heldRefSetSize: HeldMediaIndex.shared.count),
            // The last `react` op: ms from the tap to engine-applied, and to the feed publishing it
            // (-1 = no rebuild landed within 5 s).
            "react_latency": Self.qaReactLatency,
            "friend_invites": [
                "issued": FriendInviteStore.shared.issued.map {
                    // `consumed` = somebody who used it was approved (a link outlives its first friend).
                    ["consumed": $0.consumedAt != nil || ($0.guests ?? []).contains { $0.grantedAt != nil },
                     "has_acceptor": !($0.guests ?? []).isEmpty]
                },
                "accepted": FriendInviteStore.shared.accepted.map {
                    ["drop_landed": $0.dropLanded, "granted": $0.granted]
                },
            ],
            // What the engine is HOLDING BACK: parked (received-but-unopenable) envelopes per
            // circle, plus the rosters we know. A short feed alone cannot tell "never arrived" from
            // "arrived and could not be opened", and the two have opposite fixes.
            "delivery": (try? JSONSerialization.jsonObject(with: Data(delivery.utf8))) ?? [:],
            // Fork forensics — session-only chain, dump is the only window (see desktop twin).
            "tree_chain": (try? JSONSerialization.jsonObject(with: Data(treeChain.utf8))) ?? [],
        ].merging(qaProgressDump()) { a, _ in a }
        guard let data = try? JSONSerialization.data(withJSONObject: dump, options: [.sortedKeys]) else {
            HavenLog.net("matrix-qa dump: JSON encode failed — dump is now STALE")
            return
        }
        do {
            try data.write(to: dir.appendingPathComponent("qa-dump.json"), options: .atomic)
            Self.qaDumpSeq += 1
            Self.qaLastDumpAt = Date()
        } catch {
            // Was `try?`. A failed write left the file frozen at its last good state while the app
            // carried on perfectly, and the orchestrator — which can only poll that file — read every
            // later assertion against this device as "never". Sixteen minutes of that turned one
            // stalled writer into twenty delivery failures that never happened.
            HavenLog.net("matrix-qa dump WRITE FAILED: \(error.localizedDescription) — dump is now STALE")
        }
        HavenLog.net("matrix-qa dump written posts=\(min(posts.count, 100)) dms=\(dms.count) circles=\(circles.count)")
    }
    #endif

    private func now() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }
    /// Matrix QA: ingest `qa-peer-bundle.bin` from Application Support (Android peer staged by driver).
    private func ingestQaPeerBundle() {
        #if DEBUG
        guard let engine else { return }
        let dir = QaFiles.dir
        guard let url = dir?.appendingPathComponent("qa-peer-bundle.bin"),
              let bundle = try? Data(contentsOf: url), !bundle.isEmpty else { return }
        let name = (try? String(contentsOf: dir!.appendingPathComponent("qa-peer-name.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "EmuPeer"
        Task { @MainActor [weak self] in
            let result: Result<String, Error> = await engine.run { s in
                Result { try s.addContactBundle(circleId: "default", bundle: bundle) }
            }
            guard let self, self.engine === engine else { return }
            switch result {
            case .success(let hex):
                HavenLog.net("qa-peer-bundle ingested hex=\(hex.prefix(12)) name=\(name)")
                try? FileManager.default.removeItem(at: url)
                Task { await SharedStore.publishDeviceRoster(engine: engine) }
                await self.reloadCircles()
                self.scheduleRefresh()
            case .failure(let error):
                HavenLog.net("qa-peer-bundle ingest FAILED \(error.localizedDescription)")
            }
        }
        #endif
    }

    /// Stale-result guard for the off-main feed rebuild. A result publishes unless one from a NEWER
    /// refresh already has: during an ingest burst, requiring `== refreshGeneration` dropped EVERY
    /// finished rebuild while a later one was queued behind it, so the feed sat stale for the whole
    /// burst. Only results older than one already on screen are dropped now.
    private var refreshGeneration: UInt64 = 0
    private var lastPublishedRefreshGen: UInt64 = 0
    func refresh() {
        guard let engine else { items = []; return }
        // While a bulk import runs, rebuild SLOWLY — but do rebuild.
        //
        // This used to return outright, which was wrong in the worst way: on a fresh account the
        // feed starts empty, so "freeze the list" meant the Circle and You tabs stayed blank for
        // the entire import and the app looked broken. Never seeing your posts arrive is worse
        // than the list moving occasionally.
        //
        // The floor is now about CPU, not about jumping. `refresh()` re-opens every envelope in the
        // circle, so doing it per imported post is genuinely expensive — but it was never what moved
        // the content under the reader. That was cards CHANGING HEIGHT as their media arrived (see
        // MediaAspectStore and postSingleAspect), which throttling could only make less frequent,
        // never fix. With heights stable, this can be tight enough that posts appear as they land.
        if InstagramImporter.shared.isRunning {
            let now = Date().timeIntervalSince1970
            guard now - lastImportRefreshAt > 2 else { return }
            lastImportRefreshAt = now
        }
        // Snapshot the main-actor state, then run the engine read (`feed()` decodes + re-opens every
        // envelope — real CPU) and the O(posts) filter OFF the main actor. This used to run on main
        // on every 20s tick and every ingest burst — the single biggest source of feed jank.
        refreshGeneration += 1
        let gen = refreshGeneration
        let circleId = activeCircleId
        let retention = CircleSettingsStore.shared.retentionSecs(circleId)
        maybePurgeExpiredMedia(circleId, retention: retention)   // feed refresh = the purge hook (throttled)
        let blocked = ConnectionsStore.shared.blocked
        let removed = ConnectionsStore.shared.removedHexes(inCircle: circleId)   // explicit severances
        let showHidden = HiddenStore.shared.showHidden
        let hidden = HiddenStore.shared.hidden
        let nowMs = now()
        let messagesGen = messagesGeneration[circleId] ?? 0
        Task { @MainActor [weak self] in
            // One feed rebuild at a time (and not concurrent with mailbox receive / exportState). The
            // filter runs on the engine actor too — O(posts), and it keeps the whole rebuild off main.
            let read: (raw: [FeedItemFfi], filtered: [FeedItemFfi], members: [String], hiddenHere: Int,
                       sensitive: Set<String>, reports: [String: [ReportFfi]],
                       rawFP: Int, filteredFP: Int) = await engine.run(lane: .userInitiated, readOnly: true) { s in
                let raw = s.feed(circleId: circleId, nowMs: nowMs, viewerRetentionSecs: retention)
                let members = s.contactNodeIds(circleId: circleId)
                // Hide posts from blocked people and from anyone no longer in this circle (removed
                // members), so a removal actually clears their content. My own posts always stay.
                // Prefix-matching because a feed item carries the author's short id.
                let filtered = raw.filter { fi in
                    // Personal per-post hide (reversible via the "show hidden" toggle).
                    if !showHidden && hidden.contains(fi.id) { return false }
                    // Explicitly removed/blocked authors are ALWAYS hidden — even if the engine's
                    // membership list lags the severance. (Before isMe so a removal can't be defeated.)
                    if blocked.contains(where: { $0.hasPrefix(fi.authorShort) }) { return false }
                    if removed.contains(where: { $0.hasPrefix(fi.authorShort) }) { return false }
                    if fi.isMe { return true }
                    // empty list = a genuine solo circle → hide everyone else (incl. re-synced removed)
                    return members.contains(where: { $0.hasPrefix(fi.authorShort) })
                }
                let hiddenHere = raw.reduce(into: 0) { if hidden.contains($1.id) { $0 += 1 } }   // hidden IN THIS circle
                // The active circle's moderation signals ride the same pass: the sensitive-media set
                // and the reports, so the cards paint with them instead of asking per row.
                // Fingerprints for the "did anything change?" checks on main, computed here (off-main)
                // so an unchanged pass — most of them — costs main two Int compares instead of two
                // deep [FeedItemFfi] compares.
                func fp(_ list: [FeedItemFfi]) -> Int { var h = Hasher(); h.combine(list); return h.finalize() }
                return (raw, filtered, members, hiddenHere,
                        Set(s.sensitiveRefs(circleId: circleId)),
                        Dictionary(grouping: s.reports(circleId: circleId), by: { $0.target }),
                        fp(raw), fp(filtered))
            }
            let raw = read.raw, filtered = read.filtered, hiddenHere = read.hiddenHere
            guard let self, self.engine === engine, gen > self.lastPublishedRefreshGen, self.activeCircleId == circleId else { return }
            self.lastPublishedRefreshGen = gen
            HavenPerf.shared.noteRefresh()
            self.adoptMembers([circleId: read.members], publish: false)   // `items` below publishes
            // Warm the messages snapshot for the active circle so chat/feed siblings skip a cold feed().
            // (`items` below is the publish for this pass.)
            self.storeMessages(circleId, raw, readAt: nowMs, generation: messagesGen, publish: false,
                               fingerprint: read.rawFP)
            // Only republish when the content ACTUALLY changed. A refresh triggered incidentally during
            // a scroll (media backfill, a poster landing, a periodic tick) usually produces an identical
            // list; assigning it anyway re-diffs the LazyVStack and nudged the scroll offset — the
            // "position jumps around before settling" on fast flings.
            // DEDUPE BY ID before publishing.
            //
            // The feed's ForEach is keyed `id: \.id`. A duplicate id makes SwiftUI build the row
            // TWICE, and two live PostCards for one post each own their own `players` dict — so
            // the same clip gets two AVPlayers, two hardware decode sessions, audio playing over
            // itself slightly offset (the "static sounding" doubling), and a mute toggle that can
            // only ever reach one of them. It also doubles that post's layout and image decode,
            // which is heat with no CPU hotspot — matching a phone that stays warm in AIRPLANE
            // MODE.
            //
            // Logged when it fires, because a duplicate id coming out of the engine's feed() is
            // itself a bug worth chasing upstream; this keeps the UI honest meanwhile.
            //
            // The dedupe is a pure function of `filtered`, so the fingerprint of `filtered` decides
            // whether anything changed without re-comparing every post on main.
            if self.itemsFingerprint != read.filteredFP {
                var seenPostIds = Set<String>()
                let deduped = filtered.filter { seenPostIds.insert($0.id).inserted }
                if deduped.count != filtered.count {
                    HavenLog.sync("feed: DROPPED \(filtered.count - deduped.count) duplicate post id(s) of \(filtered.count)")
                }
                if self.items != deduped { self.items = deduped }
                self.itemsFingerprint = read.filteredFP   // after the assignment (its didSet clears it)
            }
            if !self.items.isEmpty { QaLaunch.mark("first_feed_rendered") }
            if self.hiddenInActiveCircle != hiddenHere { self.hiddenInActiveCircle = hiddenHere }
            // First refresh that produced anything: repair an account that was imported into
            // twice, without being asked. Guarded to once per launch, and a no-op when there is
            // nothing duplicated — see `sweepDuplicateImports`.
            self.sweepDuplicateImportsOnce()
            // A refresh may have ingested new SensitiveFlag / Report events: the active circle's
            // sets come from this pass; other circles re-read on their next ask.
            let sensitiveChanged = self.sensitiveCache.contains { $0.key != circleId && !$0.value.isEmpty }
                || (self.sensitiveCache[circleId] ?? []) != read.sensitive
            self.sensitiveCache.removeAll()
            self.reportsCache.removeAll()
            self.sensitiveCache[circleId] = read.sensitive
            self.refreshEmojiSet(circleId)   // a member may have added / removed a custom emoji
            RelayEmojiPacks.shared.refreshIfStale()
            if sensitiveChanged { SensitiveFlagsSignal.shared.bump() }
            self.reportsCache[circleId] = read.reports
            SpotlightIndex.reindexAll()       // no-op unless the user enabled Spotlight indexing
            // NB: recomputeUnreadDMs() is NOT called here. It decodes a full feed per DM circle
            // (real crypto, takes the engine lock), and refresh() fires on every sync tick /
            // ingest. It's event-driven instead: the ingest side effects (DM), markThreadRead
            // (read), and configure (startup).
        }
    }

    private var refreshPending = false
    /// Coalesced refresh — collapses a BURST of refresh requests (many media chunks / events arriving during
    /// a sync) into a single feed rebuild ~250ms later, instead of rebuilding the whole feed per item (which
    /// janked the UI). Use this on the high-frequency inbound/sync paths; keep refresh() for user actions.
    /// Last feed rebuild performed while an import was running — see the throttle in `refresh`.
    private var lastImportRefreshAt: TimeInterval = 0
    /// Id of the most recent imported post, so a deferred song credit can be attached to it.
    private(set) var lastImportedPostId: String?

    /// The final rebuild once an import stops writing, with everything in place.
    func importFinished() {
        refreshPending = false
        lastImportRefreshAt = 0   // the throttle must not swallow the last one
        refresh()
        sweepDuplicateImports()
    }

    /// Whether this launch has already swept — the duplicates are historical, so once is enough.
    private var sweptDuplicates = false

    /// Unsend posts this device authored more than once, keeping one of each.
    ///
    /// The importer is idempotent NOW — it records every archive item it publishes and skips what it
    /// has already done — but that arrived after an archive had already been imported twice, and
    /// nothing about the ledger removes the copies already sitting in the feed. Asking someone to
    /// delete two hundred posts by hand is not a fix.
    ///
    /// THE KEY IS CAPTURE TIME + CAPTION + HOW MANY ITEMS, **NOT MEDIA REFS**.
    ///
    /// My first attempt keyed on the media refs, reasoning that a ref is a sha-256 of the bytes so
    /// two posts sharing one carry the identical picture. That is true and it is useless here: the
    /// importer RE-ENCODES everything it stages (`forceOptimize`), and re-encoding is not
    /// reproducible. A video goes through AVAssetExportSession, which stamps its own timestamps, and
    /// every clip gets a freshly generated poster still. The second import therefore mints DIFFERENT
    /// refs for the same photo, the signatures never matched, and the sweep quietly found nothing —
    /// it "ran" perfectly and did nothing at all.
    ///
    /// What survives re-import unchanged is what came out of the ARCHIVE: the capture time, which is
    /// backdated from the export and identical on every run, and the caption, which is copied
    /// verbatim. Item count separates a single photo from a carousel that happens to share a second.
    ///
    /// Captions are compared after normalising whitespace and case — the same text through two
    /// import runs is byte-identical, so this is not fuzzy matching, just insensitivity to the ways
    /// the same string can be spelled. Deliberately NOT a similarity score: two posts from the same
    /// day with similar captions are two posts, and a threshold that merges them destroys content.
    ///
    /// Residual risk, stated plainly: Instagram exports capture times in SECONDS, so two genuinely
    /// different posts made in the same second, with the same caption, carrying the same number of
    /// items, would be treated as one. Text-only posts are excluded for the same reason — with no
    /// media the key is weakest exactly where a repeat is most likely deliberate ("gm" twice).
    ///
    /// Unsend, not a local hide: the duplicates went out to the circle, so they have to be withdrawn
    /// from it. That is what `unsend` is for, and members already handle the event.
    @discardableResult
    func sweepDuplicateImports() -> Int {
        // Oldest first, so the copy that has been in the circle longest is the one that stays and
        // the later re-import is what gets withdrawn.
        let candidates = items
            .filter { $0.isMe && !$0.unsent && !$0.story }
            .sorted { $0.createdAt < $1.createdAt }
            .map { item -> PostDedupe.Candidate in
                let refs = MediaVariants.displayRefs(item.media)
                // The 64px thumbnail, PEEKED only — never decoded here. A dHash is computed from a
                // 9x8 downsample, so the tiniest cached bitmap is already more detail than it needs,
                // and forcing a decode per post would put hundreds of them on the main thread at the
                // exact moment the feed is being built. A miss simply leaves the hash unknown and the
                // caption decides, which is the pre-visual behaviour.
                //
                // EVERY ref is tried, not just the first, and a video's POSTER stands in for it.
                // Looking only at `refs.first` meant a reel — whose first display ref is the clip,
                // which has no thumbnail of its own — never got a hash at all, so exactly the posts
                // an Instagram archive is full of fell back to comparing captions, and imported
                // captions are frequently empty. The poster is a real image sitting in the same
                // cache; ask for it.
                let hash = refs.lazy.compactMap { ref -> UInt64? in
                    let imageRef = MediaVariants.poster(for: ref, in: item.media) ?? ref
                    return MediaStore.shared.cachedThumbnail(imageRef, maxDimension: 64)
                        .flatMap { $0.cgImage }
                        .flatMap { PerceptualHash.dHash($0) }
                }.first
                return PostDedupe.Candidate(id: item.id, createdAt: item.createdAt, body: item.body,
                                            mediaCount: refs.count, mediaHash: hash)
            }
        let doomed = PostDedupe.duplicates(candidates)
        guard !doomed.isEmpty else {
            HavenLog.sync("dedupe: nothing duplicated across \(candidates.count) of my posts")
            return 0
        }
        HavenLog.sync("dedupe: withdrawing \(doomed.count) duplicate posts of \(candidates.count)")
        for id in doomed { unsend(id) }
        refresh()
        return doomed.count
    }

    /// Once per launch, after the feed actually has something to look at. Cheap when there is
    /// nothing to do — one pass over the items already in memory — so it costs a normal launch
    /// nothing and repairs an account that was imported into twice without being asked.
    func sweepDuplicateImportsOnce() {
        guard !sweptDuplicates, !items.isEmpty else { return }
        sweptDuplicates = true
        sweepDuplicateImports()
    }

    func scheduleRefresh(after seconds: Double = 0.25) {
        guard !refreshPending else { return }
        refreshPending = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            refreshPending = false
            refresh()
        }
    }

    private var persistPending = false
    private var missingMediaPending = false
    /// Coalesced persist — receiving a burst of posts called persist() (serialize + write the whole engine
    /// state) per post. Debounce it so a sync burst writes once, not per event.
    func schedulePersist() {
        guard !persistPending else { return }
        persistPending = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            persistPending = false
            persist()
        }
    }
    /// Coalesced "pull missing media" — it scans the whole feed; calling it per received event was O(events×items).
    func scheduleRequestMissingMedia() {
        guard !missingMediaPending else { return }
        missingMediaPending = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            missingMediaPending = false
            requestMissingMedia()
        }
    }

    /// Delivery status for a circle, for the composer's sync pill — derived from the upload queue's
    /// REAL pending user items (see `SyncBadgeState.derive`), not from "is any pass running".
    /// Filled only in DEBUG (the sinks in `init`); read by the QA dump.
    private var syncBadgeHistory = SyncBadgeHistory()
    private func recordSyncBadge(circle: String, progress: UploadProgress) {
        syncBadgeHistory.record(circle: circle, syncStatus(circleId: circle, progress: progress),
                                pending: progress.totalPending(circle), atMs: now())
    }

    func syncStatus(circleId: String) -> SyncBadgeState {
        syncStatus(circleId: circleId, progress: BackgroundUploader.shared.progress)
    }
    private func syncStatus(circleId: String, progress: UploadProgress) -> SyncBadgeState {
        let relays = RelayMailboxStore.shared.relays(forCircle: circleId)
        // If THIS device HOSTS a relay serving this circle, the mailbox is literally on this machine —
        // you're the relay, so you're synced. (Don't sit on "Syncing…" trying to client-connect to your
        // own in-process relay, which is exactly why the relay-hosting Mac showed perpetual yellow.)
        let hosts = RelayHost.shared.serving && !RelayHost.shared.nodeId.isEmpty
            && relays.contains(RelayHost.shared.nodeId)
        return SyncBadgeState.derive(progress: progress, circleId: circleId,
                                     // The UI-test upload script stands in for a relay (demo seeds none).
                                     hostsRelay: hosts, hasRelay: !relays.isEmpty || BackgroundUploader.qaSimulated,
                                     nearbyConnected: nearby?.hasConnectedPeers == true,
                                     online: online || BackgroundUploader.qaSimulated)
    }

    // MARK: - Sensitive content (federated SCA flags)

    /// Cache of sensitive media refs per circle (from the shared event log). Cleared on each refresh.
    private var sensitiveCache: [String: Set<String>] = [:]

    /// Media refs flagged sensitive in a circle by ANY member — so a viewer with no Sensitive
    /// Content Analysis (Android/desktop) is still protected once one member with SCA flags it.
    func sensitiveRefs(circleId: String) -> Set<String> {
        if let c = sensitiveCache[circleId] { return c }
        scheduleModerationFill(circleId)
        return []
    }
    private var moderationFillInFlight = Set<String>()
    /// The sensitive set + the reports of a circle, from the engine, into the read model (the active
    /// circle's ride every `refresh` pass; any other circle fills on its first ask).
    private func scheduleModerationFill(_ circleId: String) {
        guard let engine, moderationFillInFlight.insert(circleId).inserted else { return }
        Task { @MainActor [weak self] in
            let (sensitive, reports): (Set<String>, [String: [ReportFfi]]) = await engine.run(readOnly: true) { s in
                (Set(s.sensitiveRefs(circleId: circleId)), Dictionary(grouping: s.reports(circleId: circleId), by: { $0.target }))
            }
            guard let self else { return }
            self.moderationFillInFlight.remove(circleId)
            guard self.engine === engine else { return }
            let changed = self.sensitiveCache[circleId] != sensitive || self.reportsCache[circleId] == nil
            self.sensitiveCache[circleId] = sensitive
            self.reportsCache[circleId] = reports
            if changed { self.objectWillChange.send(); SensitiveFlagsSignal.shared.bump() }
        }
    }

    /// Flag a media ref as sensitive for the whole circle (called when on-device SCA flags it, or
    /// the sender confirms a flagged send). Deduped, then broadcast like any event so it traverses.
    func flagSensitive(circleId: String, ref: String) {
        guard let engine, !sensitiveRefs(circleId: circleId).contains(ref) else { return }
        sensitiveCache[circleId, default: []].insert(ref)   // optimistic local (dedupes a second ask too)
        SensitiveFlagsSignal.shared.bump()
        let ts = now()
        Task { @MainActor [weak self] in
            guard let self, let a = await self.authorEvent(engine, circleId: circleId, createdAt: nil, { s in
                try s.flagSensitive(circleId: circleId, target: ref, createdAt: ts)
            }), self.engine === engine else { return }
            self.broadcastEvent(circleId, a, silent: true)   // not user-facing news
            self.objectWillChange.send()
        }
    }

    // MARK: - Reports (decentralized moderation)

    /// My ACCOUNT node hex (the contact handle) — the ledger's pseudonymous actor id.
    var myAccountHex: String { myNodeHex }

    /// Apply the "keep my own posts" archive preference live (Settings toggle) + refresh the feed.
    func setKeepOwnPosts(_ on: Bool) {
        guard let engine else { return }
        Task { @MainActor [weak self] in
            await engine.run { $0.setKeepOwnPosts(on: on) }
            guard let self, self.engine === engine else { return }
            self.invalidateMessagesCache()
            self.refresh()
        }
    }

    /// Cache of reports per circle, keyed by the reported event id. Cleared on each refresh.
    private var reportsCache: [String: [String: [ReportFfi]]] = [:]

    /// Reports filed in a circle by ANY member, keyed by the reported event id. Circles have no
    /// owner — every member sees every report and acts with the power they already hold
    /// (hide for themselves, remove the author from their circle, block).
    func reports(circleId: String) -> [String: [ReportFfi]] {
        if let c = reportsCache[circleId] { return c }
        scheduleModerationFill(circleId)
        return [:]
    }

    /// File a report against a post/message: hide it locally right away (the reporter never sees it
    /// again), broadcast the sealed report to the whole circle, and append a content-free, signed
    /// entry (subject + category, no reporter) to the developer ledger. Returns the reported author's FULL node
    /// hex (resolved by the core from the event log) so the caller can offer an immediate block.
    @discardableResult
    func report(circleId: String, target: String, reason: String, comment: String) async -> String? {
        guard let engine else { return nil }
        let ts = now()
        guard let a = await authorEvent(engine, circleId: circleId, createdAt: nil, { s in
            try s.report(circleId: circleId, target: target, reason: reason, comment: comment, createdAt: ts)
        }), self.engine === engine else { return nil }
        broadcastEvent(circleId, a, silent: true)   // deliver the report without a lock-screen banner
        HiddenStore.shared.hide(target)
        // The report just authored names the author (resolved by the core from the event log).
        let grouped: [String: [ReportFfi]] = await engine.run { s in
            Dictionary(grouping: s.reports(circleId: circleId), by: { $0.target })
        }
        guard self.engine === engine else { return nil }
        reportsCache[circleId] = grouped
        let author = grouped[target]?.first?.author
        ModerationLedger.report(subject: author ?? "", reason: reason)
        refresh()
        return author
    }

    /// The current user's own posts — their personal archive.
    var myPosts: [FeedItemFfi] { items.filter { $0.isMe && !$0.story && !$0.unsent } }
    /// My stories for MY PROFILE: the live ones, plus any I chose to keep whose event has since
    /// expired. Kept stories appear here and here only — the circle's story row reads the live feed,
    /// so a kept story still leaves everyone else's stories when its 24 hours are up, which is the
    /// whole point of keeping it rather than re-posting it.
    var myStories: [FeedItemFfi] {
        let live = items.filter { $0.isMe && $0.story && !$0.unsent && !$0.media.isEmpty }
        let liveIds = Set(live.map(\.id))
        // Only the kept ones the feed no longer has — while a story is still live it IS the live item
        // (comments, reactions and all); the snapshot is a fallback for after it's purged.
        let revived: [FeedItemFfi] = KeptStoriesStore.shared.kept
            .filter { !liveIds.contains($0.id) && !$0.media.isEmpty }
            .map { k in
                let music: TrackRefFfi? = k.musicCatalogId.map {
                    TrackRefFfi(catalogId: $0, title: k.musicTitle ?? "", artist: k.musicArtist ?? "",
                                artworkUrl: k.musicArtworkUrl ?? "", durationMs: k.musicDurationMs ?? 0)
                }
                return FeedItemFfi(id: k.id, authorShort: myNodeHex, isMe: true, createdAt: k.createdAt,
                                   body: k.body, media: k.media, music: music, edited: false, unsent: false,
                                   story: true, muteVideo: false, comments: [], reactions: [], poll: nil)
            }
        return (live + revived).sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: - Authoring (seal locally, then broadcast to contacts)

    /// Expand a compose-time media list with `thumb:` pairing markers for photos whose tiny
    /// companion was minted at attach time (MediaStore.addImage). The marker joins the SIGNED
    /// list — same pattern as `poster:` — so old clients simply ignore it. The bare thumb ref is
    /// deliberately NOT listed: receivers learn it from the marker, so a legacy carousel never
    /// shows a duplicate tiny slide.
    private func withThumbMarkers(_ media: [String]) -> [String] {
        var out = media
        for ref in media where ref.hasPrefix("img_") {
            guard MediaVariants.thumb(for: ref, in: media) == nil,
                  let t = MediaStore.shared.thumbCompanion(ref), MediaStore.shared.has(t) else { continue }
            out.append(MediaVariants.thumbMarker(content: ref, thumb: t))
        }
        return out
    }

    /// Expand a compose-time media list with `preview:` markers for photos whose 512px AVIF was
    /// minted at attach time (`MediaStore.mintPreviewCompanion`).
    ///
    /// Same shape and the same reasoning as `withThumbMarkers`: the marker joins the SIGNED list so
    /// old clients ignore it, and the bare preview ref is deliberately NOT listed so a legacy
    /// carousel never shows a duplicate slide. This is what makes a photo sendable off-grid at all
    /// (`docs/PREVIEW-TIER-DESIGN.md` §4.1) — without the marker there is nothing small enough to
    /// cross, and the post arrives as text with a placeholder.
    private func withPreviewMarkers(_ media: [String]) -> [String] {
        var out = media
        for ref in media where ref.hasPrefix("img_") {
            guard MediaVariants.preview(for: ref, in: media) == nil,
                  let p = MediaStore.shared.previewCompanion(ref), MediaStore.shared.has(p) else { continue }
            out.append(MediaVariants.previewMarker(content: ref, preview: p))
        }
        return out
    }

    /// Add what a friend's device needs to play a long video while it still loads: the hash of each of its pieces, inside the
    /// SIGNED post (`VideoStreams`). Shorter ones travel in one go and need none. Reads the file once, off the main actor.
    private func withPieces(_ media: [String]) async -> [String] {
        var out = media
        for m in media {
            guard let p = MediaVariants.parsePoster(m), media.contains(p.video), MediaVariants.pieces(for: p.video, in: media) == nil,
                  let url = MediaStore.shared.storagePath(for: p.video) else { continue }
            let entry = await Task.detached(priority: .userInitiated) { () -> String? in
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > VideoFront.longEnough,
                      let file = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? file.close() }
                guard let head = try? file.read(upToCount: 1 << 20), VideoFront.startsWithIndex(head) else { return nil }
                return mediaPiecesEntry(video: p.video, poster: p.poster, path: url.path)
            }.value
            if let entry { out.append(entry) }
        }
        return out
    }

    private var earlyPlay: [ReoptimizeTarget]?
    /// From the heartbeat: my long videos of the last two weeks went out before posts said how to play them early. Add it,
    /// one post at a time, by the silent edit a re-optimized copy uses. Only to posts that are out and settled.
    func offerEarlyPlay() async {
        guard !DemoEnv.isDemo, ProcessInfo.processInfo.systemUptime - startedAt > 180, earlyPlay?.isEmpty != true,
              MediaBackupQueue.shared.authoredCircles.isEmpty else { return }
        if earlyPlay == nil {
            earlyPlay = []   // also: not twice at once
            let ms = now(), day: UInt64 = 86_400_000
            let mine = await reoptimizeTargets().filter { t in
                !t.keptStory && t.createdAtMs + 14 * day > ms && t.media.contains { m in
                    MediaVariants.parsePoster(m).map { MediaVariants.pieces(for: $0.video, in: t.media) == nil } ?? false
                }
            }
            earlyPlay = Array(mine.sorted { $0.createdAtMs > $1.createdAtMs }.prefix(40))
            return
        }
        guard let next = earlyPlay?.removeFirst(),
              let post = await reoptimizeTargets().first(where: { $0.eventId == next.eventId && $0.circleId == next.circleId }),
              post.createdAtMs + 600_000 < now(), friendsCanWatch(authoredMediaRefs(post.media).filter { !MediaStore.isSynthetic($0) }, circleId: post.circleId) else { return }
        let media = await withPieces(post.media)
        guard media != post.media else { return }
        if await applyReoptimized(post, media: media) { HavenLog.sync("early play: a post of mine now says how to play its video while it loads") }
    }
    private let startedAt = ProcessInfo.processInfo.systemUptime

    /// The refs a post's media enqueues for upload, in order: previews and thumbs first, then the rest.
    private func authoredMediaRefs(_ media: [String]) -> [String] {
        MediaVariants.allPreviews(in: media) + MediaVariants.allThumbs(in: media) + MediaVariants.uploadOrder(media)
    }

    /// Queue a just-authored event's media for relay backup: PRIORITY lane (ahead of any backfill
    /// backlog), thumbs first, then posters, then content — so the placeholder-feeding bytes land
    /// before the big blobs start.
    private func enqueueAuthoredMedia(_ media: [String], circleId: String, engine: Engine) {
        QaMediaStats.authoredEnqueued(media)   // upload-before-broadcast evidence (DEBUG qa dump)
        // PREVIEWS FIRST, and explicitly — `uploadOrder` can only rank refs that are IN `media`, and
        // the bare preview ref never is: a post lists the `preview:` MARKER and not the companion.
        // So the preview was never enqueued for upload at all, and the one blob that must cross a
        // satellite link was the one blob that never left. Android enqueues them explicitly for the
        // same reason; iOS did not, which is exactly why android→ delivered a preview and ios→ did
        // not, to the same stub.
        for ref in authoredMediaRefs(media) {
            MediaBackupQueue.shared.enqueue(ref, circleId: circleId, engine: engine, priority: true, media: media)
        }
    }

    /// What every authored event needs from the engine, read in ONE pass: the sealed envelope, the
    /// id the engine derived for it (the banner's deep link — only asked for when `createdAt` is
    /// given), and the broadcast inputs: the member list and the epoch HEAD that rides along the
    /// mailbox upload. The seal is a hybrid PQ signature — real crypto — and it used to run on the
    /// main actor for every post, comment and reaction.
    struct Authored {
        let env: Data
        let eventId: String?
        let members: [String]
        let epochHeads: [Data]
    }
    private func authorEvent(_ engine: Engine, circleId: String, createdAt: UInt64?,
                             _ seal: (HavenSocial) throws -> Data) async -> Authored? {
        // The user's own action (post, react, comment, DM, edit…): ahead of queued background work.
        await engine.run(lane: .userInitiated) { s -> Authored? in
            guard let env = try? seal(s) else { return nil }
            let id = createdAt.flatMap { s.lastAuthoredEventId(circleId: circleId, createdAt: $0) }
            return Authored(env: env, eventId: id, members: s.contactNodeIds(circleId: circleId),
                            epochHeads: s.exportEpochHead(circleId: circleId))
        }
    }

    func post(_ body: String, media rawMedia: [String] = [], music: TrackRefFfi? = nil, retentionSecs: UInt64? = nil, story: Bool = false, muteVideo: Bool = false, toCircles circleIds: [String]? = nil) {
        Task { @MainActor in
            // Same post, once per chosen circle (long-press Post). Each is its own event in its own circle —
            // circles have separate keys — in the order picked, the active circle first.
            let targets = circleIds ?? [self.activeCircleId]
            // The attachments are sealed ONCE for every chosen circle, so say so BEFORE the first post enqueues
            // its upload: the first circle's job must not seal for itself alone (`MediaCircleSets`).
            if targets.count > 1 {
                MediaCircleSets.shared.register(
                    refs: self.authoredMediaRefs(self.withPreviewMarkers(self.withThumbMarkers(rawMedia))), circleIds: targets)
            }
            // Each copy gets its own created_at (event id = BLAKE3(author‖created_at‖kind) — same-millisecond
            // copies of one body would collide), and the copies are remembered as a group so an edit of any
            // one reaches the rest (`PostGroups`, local only).
            let base = self.now()
            var members: [PostGroups.Member] = []
            for (i, cid) in targets.enumerated() {
                if let eid = await self.postNow(body, media: rawMedia, music: music, retentionSecs: retentionSecs, story: story, muteVideo: muteVideo, circleId: cid,
                                                createdAt: PostGroups.stagger(base: base, index: i)) {
                    members.append(.init(circleId: cid, eventId: eid))
                }
            }
            if targets.count > 1 { PostGroups.shared.register(members) }
        }
    }
    enum PostedOnce { case posted(String), notNow, circleGone }
    /// `postNow`, for a post whose sending can be taken up again after a kill (`PostOutbox`). The id of a post comes from
    /// its author and `createdAt`, so one that is in my history already is not written a second time.
    func postOnce(_ body: String, media: [String], music: TrackRefFfi?, retentionSecs: UInt64?, muteVideo: Bool,
                  circleId: String, createdAt: UInt64) async -> PostedOnce {
        guard let engine else { return .notNow }
        await awaitPendingCircleOp(circleId)
        guard circles.contains(where: { $0.id == circleId }) else { return circles.isEmpty ? .notNow : .circleGone }
        if let id = await engine.run({ $0.lastAuthoredEventId(circleId: circleId, createdAt: createdAt) }) {
            // Stopped between writing it and noting that down. Queueing its files again changes nothing if they are.
            enqueueAuthoredMedia(withPreviewMarkers(withThumbMarkers(media)), circleId: circleId, engine: engine)
            return .posted(id)
        }
        guard let id = await postNow(body, media: media, music: music, retentionSecs: retentionSecs, muteVideo: muteVideo,
                                     circleId: circleId, createdAt: createdAt) else { return .notNow }
        return .posted(id)
    }
    /// One post to several circles: its files are sealed once, for all of them (`MediaCircleSets`).
    func shareSeal(of media: [String], with circleIds: [String]) {
        MediaCircleSets.shared.register(refs: authoredMediaRefs(withPreviewMarkers(withThumbMarkers(media))), circleIds: circleIds)
    }

    /// The awaitable form of `post`: the new post's id once it is sealed and handed to every transport
    /// (nil when the engine is down or the seal failed). The QA driver dumps after it.
    @discardableResult
    func postNow(_ rawBody: String, media rawMedia: [String] = [], music: TrackRefFfi? = nil, retentionSecs: UInt64? = nil, story: Bool = false, muteVideo: Bool = false, circleId: String? = nil, createdAt: UInt64? = nil) async -> String? {
        let media = await withPieces(withPreviewMarkers(withThumbMarkers(rawMedia)))
        let ts = createdAt ?? now()
        let cid = circleId ?? activeCircleId
        let body = CustomEmojiStore.shared.rewrite(rawBody, circleId: cid)   // `:name:` → `:name#ref8:` on the wire
        guard let engine else { return nil }
        await awaitPendingCircleOp(cid)
        guard let a = await authorEvent(engine, circleId: cid, createdAt: ts, { s in
            try s.post(circleId: cid, body: body, media: media, music: music, retentionSecs: retentionSecs, story: story, muteVideo: muteVideo, createdAt: ts)
        }), self.engine === engine else { return nil }
        let name = circles.first(where: { $0.id == cid })?.name ?? "your circle"
        // The pass read back the engine-derived id of the post just authored so the sealed banner
        // carries `p` (exact tap route on the recipient). Best-effort — nil keeps the legacy circle route.
        // UPLOAD BEFORE BROADCAST: queue the media for the relay (priority lane, thumbs/posters
        // first) BEFORE the event goes out, so receivers' first relay lookup races a running upload
        // instead of one that has not started — and so they are not driven to ask this phone for
        // the bytes directly. Enqueue is synchronous bookkeeping; the post appears no later.
        enqueueAuthoredMedia(media, circleId: cid, engine: engine)
        announce(cid, a, body: body, media: media, story: story, circleName: name)
        postTick += 1; publishedPostCount += 1; refresh()
        identifyAndAttachSong(postId: a.eventId, circleId: cid, media: media, music: music, muteVideo: muteVideo)
        if !media.isEmpty {
            Task { await SharedStore.publishDeviceRoster(engine: engine) }
            if RelayHost.shared.serving { reannounceOwnRelay() }
        }
        return a.eventId
    }

    /// Name the song playing in a video I just posted (Shazam) and attach it as a CREDIT chip.
    ///
    /// User-authored videos were never fingerprinted: the only identify callers were the Instagram
    /// importer and the retry drain, so the Shazam chip existed for imported reels and for nothing
    /// anyone filmed themselves. The retry queue already does everything this needs — spills the
    /// stored clip, paces the catalog, attaches by silent edit, survives a kill — so this is one
    /// enqueue with no first delay. Skipped for a video that carries a chosen song, a muted video, a
    /// clip with no audible track, and when the `identifySongsInVideos` switch is off (the audio
    /// fingerprint goes to Apple's Shazam service).
    private func identifyAndAttachSong(postId: String?, circleId: String, media: [String],
                                       music: TrackRefFfi?, muteVideo: Bool) {
        guard SettingsStore.shared.identifySongsInVideos, music == nil, !muteVideo,
              let postId, !postId.isEmpty else { return }
        guard let ref = MediaVariants.displayRefs(media).first(where: { MediaKind(ref: $0) == .video }),
              let url = MediaStore.shared.storagePath(for: ref) else { return }
        Task { @MainActor in
            guard await SongSuggester.hasAudio(url) else {
                await ShazamScanLedger.shared.record(postId, outcome: .noAudio)   // silent: never ask again
                return
            }
            ShazamRetryQueue.shared.enqueue(postId: postId, circleId: circleId, videoRef: ref, firstDelay: 0)
            ShazamRetryQueue.shared.start()
        }
    }

    /// A video post just started playing (every feed / story / zoom start funnels through
    /// `AudioCoordinator.start`). If it is MINE, has no chip and the ledger says it has not been
    /// answered, ask Shazam — the owner's request: an older, untagged video inherits its chip the
    /// first time it is played. Cheap on the main actor (an id lookup in the active feed / DM cache
    /// and a few flag checks); the ledger read, the audio-track probe and the identification run
    /// off-main behind the queue's throttle, so playback and scrolling are never delayed. Imported
    /// reels are authored by this account, so they qualify; other people's posts never do (only the
    /// author can attach a credit, and a local-only pseudo chip would be a lie).
    func noteVideoPlaybackStarted(postId: String) {
        guard SettingsStore.shared.identifySongsInVideos, let (item, circleId) = locateCachedPost(postId) else { return }
        guard item.isMe, !item.unsent, item.music == nil, !item.muteVideo else { return }
        guard let ref = MediaVariants.displayRefs(item.media).first(where: { MediaKind(ref: $0) == .video }),
              MediaStore.shared.hasLocalFile(ref),   // scan what is already here — never fetch media just to scan
              let url = MediaStore.shared.storagePath(for: ref) else { return }
        Task { @MainActor in
            guard await ShazamScanLedger.shared.shouldScan(postId) else { return }
            guard await SongSuggester.hasAudio(url) else {
                await ShazamScanLedger.shared.record(postId, outcome: .noAudio)
                return
            }
            ShazamRetryQueue.shared.enqueue(postId: postId, circleId: circleId, videoRef: ref, firstDelay: 0)
            ShazamRetryQueue.shared.start()
        }
    }
    /// The post and its circle from what is already decoded on the main actor — the active feed
    /// (stories included) or a cached DM thread. Nothing here touches the engine.
    private func locateCachedPost(_ postId: String) -> (FeedItemFfi, String)? {
        if let it = items.first(where: { $0.id == postId }) { return (it, activeCircleId) }
        for (cid, hit) in messagesCache {
            if let it = hit.items.first(where: { $0.id == postId }) { return (it, cid) }
        }
        return nil
    }
    /// Every video post of MINE with no song chip whose bytes are on this device — the manual
    /// rescan's worklist. The feed walk runs on the engine actor; the local-file check on main.
    func ownUntaggedVideoPosts() async -> [(postId: String, circleId: String, ref: String)] {
        guard let engine else { return [] }
        let cids = circles.map(\.id)
        let nowMs = now()
        let found: [(postId: String, circleId: String, ref: String)] = await engine.run { s in
            var out: [(postId: String, circleId: String, ref: String)] = []
            for cid in cids {
                for item in s.feed(circleId: cid, nowMs: nowMs, viewerRetentionSecs: nil)
                where item.isMe && !item.unsent && item.music == nil && !item.muteVideo {
                    if let ref = MediaVariants.displayRefs(item.media).first(where: { MediaKind(ref: $0) == .video }) {
                        out.append((item.id, cid, ref))
                    }
                }
            }
            return out
        }
        return found.filter { MediaStore.shared.hasLocalFile($0.ref) }
    }

    /// Attach an identified song CREDIT to a post that already published.
    ///
    /// Identification is slow and frequently refused, so a credit often arrives long after the post
    /// did. Re-emitting the post as an edit is how it catches up — the same mechanism the
    /// re-optimize pass uses, and silent for the same reason: re-pointing an existing post at a
    /// song nobody wrote is not news.
    ///
    /// Returns whether the credit is now on the post (or was already there). `false` means "not
    /// attached — keep the queue entry": this used to look the post up in `items`, which is only the
    /// ACTIVE circle's feed, so a credit for any other circle (an import into a side circle, a
    /// story) silently attached to nothing while the retry queue deleted the entry as done.
    @discardableResult
    func attachSongCredit(postId: String, circleId: String, track: TrackRefFfi) async -> Bool {
        guard let engine else { return false }
        // Resolve the post in ITS circle, off-main: this runs from the queue's worker and a feed()
        // is a full decrypt under the engine mutex.
        let nowMs = now()
        let item: FeedItemFfi? = await engine.run { s in
            s.feed(circleId: circleId, nowMs: nowMs, viewerRetentionSecs: nil).first { $0.id == postId }
        }
        guard let item else { return false }
        guard item.music == nil else { return true }   // a song is already there — nothing to attach, nothing to retry
        let ts = now()
        guard let a = await authorEvent(engine, circleId: circleId, createdAt: nil, { s in
            try s.edit(circleId: circleId, target: postId, body: item.body,
                       media: item.media, music: track,
                       muteVideo: item.muteVideo, createdAt: ts)
        }), self.engine === engine else { return false }
        broadcastEvent(circleId, a, silent: true)
        // The chip appears IN PLACE: patch the decoded item rather than rebuilding the feed — a full
        // refresh() replaces the whole array and re-diffs the list under the reader, and the row
        // being played is exactly where the owner is looking.
        if let i = items.firstIndex(where: { $0.id == postId }) { items[i].music = track }
        else { scheduleRefresh() }
        invalidateMessagesCache(circleId)   // a DM thread re-reads on its next paint
        return true
    }

    /// Author a post that came from an ARCHIVE IMPORT (Instagram et al) — silent by construction.
    ///
    /// An import republishes a whole back-catalogue at once: a 900-post Instagram archive would fire
    /// 900 lock-screen banners at every member of the circle. That is the one case where the content
    /// is genuinely not news — the member is not being told something happened just now, the owner is
    /// backfilling history that is often years old. So this takes NO `banner` and goes out over
    /// `broadcastEvent(silent:)`: the event still delivers, still syncs, still reaches offline members
    /// through the mailbox — only the banner is suppressed (see `broadcastEvent`).
    ///
    /// Deliberately a SEPARATE entry point rather than a `silent:` flag on `post`: silence is a
    /// property of importing, not a mode the user can leave switched on. No normal authoring path can
    /// reach it, so there is no way to accidentally publish real news without notifying anyone.
    ///
    /// `createdAt` is the ORIGINAL capture time in ms (Instagram exports seconds — multiply). The feed
    /// orders by it, so backdating is what makes an imported archive slot into history instead of
    /// landing in a heap at today's date.
    func postImported(circleId: String, body: String, media rawMedia: [String],
                      music: TrackRefFfi? = nil, story: Bool = false, createdAt: UInt64) async {
        let media = await withPieces(withPreviewMarkers(withThumbMarkers(rawMedia)))
        guard let engine else { return }
        guard let a = await authorEvent(engine, circleId: circleId, createdAt: createdAt, { s in
            try s.post(circleId: circleId, body: body, media: media, music: music, retentionSecs: nil,
                       story: story, muteVideo: false, createdAt: createdAt)
        }), self.engine === engine else { return }
        // The engine derives ids at author time; the pass read it back so a deferred song credit can
        // find this exact post later (see ShazamRetryQueue).
        lastImportedPostId = a.eventId
        broadcastEvent(circleId, a, silent: true)
        postTick += 1; publishedPostCount += 1
        // Deliberately does NOT schedule a refresh. The slow floor in `refresh()` governs how
        // often the feed rebuilds during an import; asking per post is what made it thrash.
        //
        // Coalescing this to every few seconds was still wrong. Any rebuild replaces the whole
        // items array and re-diffs the list, and a LazyVStack re-measuring rows it had recycled
        // shifts the scroll offset — so the page kept lurching under the reader no matter how
        // rarely it happened. There is also nothing to be gained by streaming them in: these are
        // backdated history posts landing at the BOTTOM of a newest-first feed, where nobody is
        // watching them arrive.
        //
        // The banner reports progress; the feed updates once, when the import finishes.
        enqueueAuthoredMedia(media, circleId: circleId, engine: engine)
        if !media.isEmpty {
            Task { await SharedStore.publishDeviceRoster(engine: engine) }
            if RelayHost.shared.serving { reannounceOwnRelay() }
        }
    }

    /// Post to a SPECIFIC circle (used by the scheduler when a queued post fires — the target
    /// circle may not be the active one). Same seal → broadcast → mailbox-backup path as `post`.
    func postScheduled(circleId: String, body: String, media rawMedia: [String]) {
        let media = withPreviewMarkers(withThumbMarkers(rawMedia))
        let ts = now()
        guard let engine else { return }
        Task { @MainActor [weak self] in
            guard let media = await self?.withPieces(media) else { return }
            guard let self, let a = await self.authorEvent(engine, circleId: circleId, createdAt: ts, { s in
                try s.post(circleId: circleId, body: body, media: media, music: nil, retentionSecs: nil, story: false, muteVideo: false, createdAt: ts)
            }), self.engine === engine else { return }
            let name = self.circles.first(where: { $0.id == circleId })?.name ?? "your circle"
            self.enqueueAuthoredMedia(media, circleId: circleId, engine: engine)   // upload before broadcast
            self.broadcastEvent(circleId, a, banner: .forPost(circleId: circleId, circleName: name, body: body, media: media, story: false, postId: a.eventId), media: media)
            self.postTick += 1
            if circleId == self.activeCircleId { self.refresh() }
        }
    }

    /// Post text to a specific circle (used by App Intents with a circle filter).
    func post(_ body: String, toCircle circleId: String) {
        let ts = now()
        guard let engine else { return }
        Task { @MainActor [weak self] in
            guard let self, let a = await self.authorEvent(engine, circleId: circleId, createdAt: ts, { s in
                try s.post(circleId: circleId, body: body, media: [], music: nil, retentionSecs: nil, story: false, muteVideo: false, createdAt: ts)
            }), self.engine === engine else { return }
            let name = self.circles.first(where: { $0.id == circleId })?.name ?? "your circle"
            self.broadcastEvent(circleId, a, banner: .forPost(circleId: circleId, circleName: name, body: body, media: [], story: false, postId: a.eventId))
            self.postTick += 1; self.refresh()
        }
    }

    /// Post a full-screen story to the active circle — auto-expires after 24h (retention).
    /// Stories can carry a caption (the post body) and a song (played in the viewer).
    ///
    /// A VIDEO story must ship its poster still, exactly like video anywhere else. The story picker
    /// hands us one playable ref (StoryDraft's refs are separate CLIPS, each its own story), so the
    /// companions have to be re-attached HERE or the published event is a bare video ref:
    ///
    ///   * the receiver has nothing to draw until the ENTIRE clip lands — a "Downloading story…"
    ///     spinner where a still should be, for as long as the transfer takes;
    ///   * `enqueueAuthoredMedia` uploads thumbs and posters ahead of big blobs precisely so the
    ///     placeholder-feeding bytes arrive first, and with no poster there are none;
    ///   * `dataSaverPrefetchRefs` skips full videos by contract and falls back to the declared
    ///     poster — with neither, super data saver prefetches NOTHING for that story.
    ///
    /// `withPosterCompanions` is the same helper the camera path uses, and it is idempotent: a ref
    /// that already declares a poster passes through untouched, and non-video refs are left alone.
    func postStory(media: [String], caption: String = "", music: TrackRefFfi? = nil) {
        BackgroundPosting.shared.posted(media)
        post(caption, media: CameraView.withPosterCompanions(media), music: music,
             retentionSecs: 86_400, story: true)
    }
    /// The awaitable form of `postStory` (the QA driver dumps after it).
    @discardableResult
    func postStoryNow(media: [String], caption: String = "", music: TrackRefFfi? = nil) async -> String? {
        await postNow(caption, media: CameraView.withPosterCompanions(media), music: music,
                      retentionSecs: 86_400, story: true)
    }

    /// Stories in the active circle (full-screen, ephemeral), newest first.
    private(set) var stories: [FeedItemFfi] = []

    /// Stories grouped by author — each user's stories play together, oldest→newest,
    /// and the groups are ordered by who posted most recently.
    private(set) var groupedStories: [(author: String, items: [FeedItemFfi])] = []
    /// All stories in grouped order (what the viewer pages through).
    private(set) var groupedStoriesFlat: [FeedItemFfi] = []
    /// The index in the flat list where a given group starts.
    func storyStartIndex(forGroup g: Int) -> Int {
        groupedStories.prefix(g).reduce(0) { $0 + $1.items.count }
    }
    /// The regular feed (stories live in the tray, not the main list). Unsent posts are gone —
    /// a "Message unsent" tombstone in the feed is clutter, not information.
    private(set) var feedItems: [FeedItemFfi] = []
    /// Hash of the filtered list `items` was last built from by `refresh` (nil after any other write).
    private var itemsFingerprint: Int?

    /// Rebuild `feedItems` / `stories` / `groupedStories(Flat)` from `items`. Runs on every `items`
    /// assignment (and only then) — these were computed properties, each an O(posts) filter (the
    /// story grouping a group + sort), evaluated several times per FeedView body and once more in
    /// every row's onAppear.
    private func rebuildDerivedFeedLists() {
        itemsFingerprint = nil   // any assignment invalidates it; `refresh` re-stamps its own
        feedItems = items.filter { !$0.story && !$0.unsent }
        stories = items.filter { $0.story && !$0.unsent && !$0.media.isEmpty }
        groupedStories = Dictionary(grouping: stories) { $0.authorShort }
            .map { (author: $0.key, items: $0.value.sorted { $0.createdAt < $1.createdAt }) }
            .sorted { ($0.items.last?.createdAt ?? 0) > ($1.items.last?.createdAt ?? 0) }
        groupedStoriesFlat = groupedStories.flatMap { $0.items }
    }
    /// Media on `postId` that has NOT arrived on this device yet, excluding the companions that are
    /// not meant to be shown on their own. Used to decide whether an interaction happened against an
    /// incomplete post.
    private func missingMediaFor(_ postId: String) -> [String] {
        guard let item = items.first(where: { $0.id == postId }) else { return [] }
        return MediaVariants.displayRefs(item.media).filter { ref in
            !MediaStore.isSynthetic(ref) && !MediaStore.shared.has(ref)
        }
    }

    /// Record that this device engaged with a post whose pictures had not all arrived, so it can be
    /// told when they do.
    private func noteInterestIfIncomplete(_ postId: String) {
        let missing = missingMediaFor(postId)
        guard !missing.isEmpty else { return }
        let cid = activeCircleId
        let name = circles.first(where: { $0.id == cid })?.name ?? "your circle"
        IncompleteInterestStore.shared.note(missing: missing, postId: postId, circleId: cid, circleName: name)
    }

    func comment(_ id: String, _ body: String, _ rawMedia: [String] = []) {
        let cid = activeCircleId
        Task { @MainActor in
            await self.commentMessageNow(in: cid, id, body, rawMedia)
            self.noteInterestIfIncomplete(id)
        }
    }
    func react(_ id: String, _ emoji: String) {
        let cid = activeCircleId
        Task { @MainActor in
            await self.reactMessageNow(in: cid, id, emoji)
            self.noteInterestIfIncomplete(id)
        }
    }
    /// Remove my own reaction (emoji) from a post/comment in the active circle.
    /// Silent: un-react is not news worth a lock-screen banner (and would look like a new reaction).
    func unreact(_ id: String, _ emoji: String) { unreactMessage(in: activeCircleId, id, emoji) }
    /// React to a message in a specific (DM) circle.
    func reactMessage(in circleId: String, _ id: String, _ emoji: String) {
        Task { @MainActor in await self.reactMessageNow(in: circleId, id, emoji) }
    }
    /// The awaitable form of `reactMessage` (the QA driver dumps after it).
    func reactMessageNow(in circleId: String, _ id: String, _ emoji: String) async {
        guard let engine else { return }
        let ts = now()
        guard let a = await authorEvent(engine, circleId: circleId, createdAt: nil, { s in
            try s.react(circleId: circleId, target: id, emoji: emoji, createdAt: ts)
        }), self.engine === engine else { return }
        broadcastEvent(circleId, a, banner: .forReaction(emoji: emoji, circleId: circleId, postId: id),
                       media: AlertHold.reactionMedia(emoji))
        reactionTick += 1; refresh()
    }
    /// Remove my own reaction from a message in a specific (DM) circle. Silent (see `unreact`).
    func unreactMessage(in circleId: String, _ id: String, _ emoji: String) {
        guard let engine else { return }
        let ts = now()
        Task { @MainActor [weak self] in
            guard let self, let a = await self.authorEvent(engine, circleId: circleId, createdAt: nil, { s in
                try s.unreact(circleId: circleId, target: id, emoji: emoji, createdAt: ts)
            }), self.engine === engine else { return }
            self.broadcastEvent(circleId, a, silent: true); self.reactionTick += 1; self.refresh()
        }
    }
    /// Comment on a post in a specific circle (used by the deep-link post viewer).
    func commentMessage(in circleId: String, _ id: String, _ body: String, _ rawMedia: [String] = []) {
        Task { @MainActor in await self.commentMessageNow(in: circleId, id, body, rawMedia) }
    }
    /// The awaitable form of `commentMessage` (the QA driver dumps after it).
    func commentMessageNow(in circleId: String, _ id: String, _ rawBody: String, _ rawMedia: [String] = []) async {
        let body = CustomEmojiStore.shared.rewrite(rawBody, circleId: circleId)   // `:name:` → `:name#ref8:` on the wire
        // Same media treatment as post/sendMessage: markers so previews/thumbs exist, and
        // enqueueAuthoredMedia so the BLOB reaches the relay — a photo/voice reply used to be
        // announced while its bytes were never queued for backup anywhere.
        let media = await withPieces(withPreviewMarkers(withThumbMarkers(rawMedia)))
        guard let engine else { return }
        let ts = now()
        guard let a = await authorEvent(engine, circleId: circleId, createdAt: ts, { s in   // `ts`: its id comes back
            try s.comment(circleId: circleId, target: id, body: body, media: media, createdAt: ts)
        }), self.engine === engine else { return }
        let name = circles.first(where: { $0.id == circleId })?.name ?? "your circle"
        enqueueAuthoredMedia(media, circleId: circleId, engine: engine)   // upload before broadcast
        broadcastEvent(circleId, a, banner: .forComment(body: body, circleId: circleId, circleName: name, postId: id), media: media)
        refresh()
    }
    /// Auto-save freshly-received media to Photos (Haven ▸ Received) when "Save to Photos" is on.
    func autoSaveReceived(_ ref: String) {
        if let item = MediaStore.shared.item(ref) { PhotoSaver.saveIfEnabled(item, to: .received, circleId: activeCircleId) }
    }

    /// Whether a DM's partner is currently reachable, and when we last heard from them.
    func dmPresence(_ circleId: String) -> (online: Bool, lastSeen: Date?) {
        guard let hex = dmPartnerHex(circleId) else { return (false, nil) }
        return (isConnected(hex), lastHeard[hex])
    }
    /// Edit the post `id` that lives in `circleId`. When it was part of a multi-circle post (`PostGroups`) the
    /// same edit is authored into every sibling circle against that circle's own copy — automatically.
    func edit(_ id: String, _ rawBody: String, media rawMedia: [String] = [], music: TrackRefFfi? = nil, muteVideo: Bool = false, circleId: String? = nil) {
        let cid = circleId ?? activeCircleId   // comment edits omit it: a comment id is never in a group
        let body = CustomEmojiStore.shared.rewrite(rawBody, circleId: cid)
        let media = withPreviewMarkers(withThumbMarkers(rawMedia))
        let before = Set(items.first(where: { $0.id == id })?.media ?? [])   // pre-edit media, for "was a video added?"
        guard let engine else { return }
        let sibs = PostGroups.shared.siblings(circleId: cid, eventId: id, liveCircleIds: Set(circles.map(\.id)))
        if !sibs.isEmpty {
            // A newly added attachment must be readable in every circle of the group: seal it once for the
            // whole set, before the first job enqueues (`MediaCircleSets`). Already-sealed refs just re-assert.
            MediaCircleSets.shared.register(refs: authoredMediaRefs(media), circleIds: [cid] + sibs.map(\.circleId))
        }
        let base = now()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let media = await self.withPieces(media)
            if let a = await self.authorEvent(engine, circleId: cid, createdAt: nil, { s in
                try s.edit(circleId: cid, target: id, body: body, media: media, music: music, muteVideo: muteVideo, createdAt: base)
            }), self.engine === engine {
                let name = self.circles.first(where: { $0.id == cid })?.name ?? "your circle"
                self.enqueueAuthoredMedia(media, circleId: cid, engine: engine)   // upload before broadcast
                self.broadcastEvent(cid, a, banner: .forEdit(circleId: cid, circleName: name, postId: id)); self.refresh()
                // Only a NEWLY added video is fingerprinted — an edit that merely removed a chip is respected.
                if MediaVariants.displayRefs(media).contains(where: { MediaKind(ref: $0) == .video && !before.contains($0) }) {
                    self.identifyAndAttachSong(postId: id, circleId: cid, media: media, music: music, muteVideo: muteVideo)
                }
            }
            // Siblings: each in its own circle with its own target id; one failing never stops the rest.
            for (i, sib) in sibs.enumerated() {
                guard self.engine === engine else { return }
                let sc = sib.circleId, target = sib.eventId
                let ts = PostGroups.stagger(base: base, index: i + 1)
                guard let a = await self.authorEvent(engine, circleId: sc, createdAt: nil, { s in
                    try s.edit(circleId: sc, target: target, body: body, media: media, music: music, muteVideo: muteVideo, createdAt: ts)
                }), self.engine === engine else { continue }
                let name = self.circles.first(where: { $0.id == sc })?.name ?? "your circle"
                self.enqueueAuthoredMedia(media, circleId: sc, engine: engine)
                self.broadcastEvent(sc, a, banner: .forEdit(circleId: sc, circleName: name, postId: target)); self.refresh()
            }
        }
    }
    func unsend(_ id: String) { takeBack(id, circleId: activeCircleId) }
    func takeBack(_ id: String, circleId cid: String) {
        guard let engine else { return }
        let ts = now()
        Task { @MainActor [weak self] in
            let media = await engine.run(readOnly: true) { Self.mediaRefs(of: id, circleId: cid, in: $0) }
            guard let self, let a = await self.authorEvent(engine, circleId: cid, createdAt: nil, { s in
                try s.unsend(circleId: cid, target: id, createdAt: ts)
            }), self.engine === engine else { return }
            SpotlightIndex.remove(postId: id)   // a message I took back must not stay searchable
            self.tookBack(id, media: media, circleId: cid)
            self.broadcastEvent(cid, a, silent: true); self.refresh()   // retracting is no news: nobody's phone sounds
        }
    }

    /// The media refs of one post, message or comment of a circle. Read BEFORE it is taken back, which empties it.
    nonisolated static func mediaRefs(of id: String, circleId: String, in social: HavenSocial) -> [String] {
        for item in social.feed(circleId: circleId, nowMs: UInt64(Date().timeIntervalSince1970 * 1000), viewerRetentionSecs: nil) {
            if item.id == id { return item.media }
            if let c = item.comments.first(where: { $0.id == id }) { return c.media }
        }
        return []
    }

    /// Something of mine was taken back: whatever still waited to announce or upload it stops waiting.
    private func tookBack(_ id: String, media: [String], circleId: String) {
        let held = HeldPostStore.shared.take(id) != nil, swap = HeldPostStore.shared.dropSwaps(of: id)
        if held || swap { syncHeldEvents() }
        HeldAlertStore.shared.drop(eventId: id)
        let refs = Set(authoredMediaRefs(media))
        guard !refs.isEmpty else { return }
        giveUpUnusedUploads { ref, cid in cid == circleId && refs.contains(ref) }
        BackgroundPosting.shared.tookBack()
    }

    /// Stop the uploads of my own media that nothing in their circle shows any more. At launch this also clears
    /// what an earlier version left waiting after an unsend.
    func giveUpUnusedUploads(_ candidate: @escaping (_ ref: String, _ circleId: String) -> Bool = { _, _ in true }) {
        let circleIds = MediaBackupQueue.shared.authoredCircles
        // With posts missing, "nothing shows it" can't be known.
        guard let engine, !circleIds.isEmpty, !MediaSweepGuard.isHeld() else { return }
        let start = now()
        Task { @MainActor [weak self] in
            let used: [String: Set<String>] = await engine.run(readOnly: true) { s in
                Dictionary(uniqueKeysWithValues: circleIds.map { ($0, Self.mediaStems(circleId: $0, in: s)) })
            }
            guard let self, self.engine === engine else { return }
            MediaBackupQueue.shared.giveUpAuthored(before: start) { ref, cid in
                guard candidate(ref, cid), let used = used[cid] else { return false }
                return MediaStore.storedStems(for: ref).isDisjoint(with: used)
            }
        }
    }

    /// The stem of everything a circle still shows: posts, comments, their previews and thumbs, emoji.
    nonisolated static func mediaStems(circleId: String, in social: HavenSocial) -> Set<String> {
        var stems = Set<String>()
        func add(_ media: [String]) {
            for r in media + MediaVariants.allPreviews(in: media) + MediaVariants.allThumbs(in: media) + MediaVariants.uploadOrder(media) {
                stems.formUnion(MediaStore.storedStems(for: r))
            }
        }
        for item in social.feed(circleId: circleId, nowMs: UInt64(Date().timeIntervalSince1970 * 1000), viewerRetentionSecs: nil) where !item.unsent {
            add(item.media)
            for c in item.comments where !c.unsent { add(c.media) }
        }
        add(social.emojiMediaRefs())
        return stems
    }

    // MARK: - Wire protocol  [type][payload]: 0 Hello, 1 Event, 3 MediaReq, 5 MediaChunk
    //   Hello payload = [LP circleId][LP circleName][LP bundle][signed profile]
    //   Event payload = [LP circleId][sealed envelope]

    /// On add / online / timer: for every circle, send each member our Hello + that
    /// circle's posts, so the circle forms on their side and back-fills.
    private var lastHistoryResendMs: UInt64 = 0
    private var lastMediaBackfillMs: UInt64 = 0
    /// Sealed full-history bundles per circle. The periodic re-send re-seals EVERY event
    /// (`syncEnvelopes` — real crypto per envelope), yet between re-sends most circles haven't
    /// changed at all. Keyed by a per-circle change GENERATION bumped on every authored event,
    /// ingest, and key commit — the app-visible proxy for (epoch, eventCount, headId) — so an
    /// unchanged circle re-sends its cached bytes instead of re-sealing its whole history.
    private var syncBundleCache: [String: (gen: UInt64, envs: [Data])] = [:]
    private var syncBundleGen: [String: UInt64] = [:]
    /// Something changed in `circleId` (post/edit/unsend, ingested envelope, epoch commit) — the
    /// next history re-send must re-seal it.
    private func invalidateSyncBundle(_ circleId: String) {
        syncBundleGen[circleId, default: 0] += 1
        syncBundleCache.removeValue(forKey: circleId)
    }
    /// Generation each target last got a circle's FULL history blast at ("cid|nodehex" → gen), and
    /// the generation each circle's bundle was last mailbox-uploaded at. The b344 gen-cache made an
    /// unchanged circle cheap to RE-SEAL — but the bytes still went out every cycle, and every
    /// RECEIVER paid a full unseal-to-dedupe pass per envelope every few minutes, forever (the
    /// standing all-devices CPU/heat storm; the receiver-side hash skip in `receive` is the other
    /// half of this fix). Send the blast only when the circle changed since THAT target last got
    /// it, or when a target is new this session. Session-scoped: a restart re-blasts once, and
    /// offline/gappy peers were never served by this path anyway — the mailbox covers them.
    private var historyBlastGen: [String: UInt64] = [:]
    private var historyUploadGen: [String: UInt64] = [:]
    /// Last own-device catch-up sweep. Throttled hard (5 min): it re-seals every envelope it sends,
    /// so it must not ride the 20s sync tick. See the sweep for why it exists.
    private var lastOwnDeviceCatchupMs: UInt64 = 0
    /// Last seen-set wipe per circle (the key-commit re-open). One wipe per circle per 10 min —
    /// the backstop that keeps any future "receive reported a change" bug from turning the poll
    /// loop into an unbounded re-ingest storm (the 16.8 GB Mac incident).
    private var lastSeenWipeMs: [String: UInt64] = [:]
    /// Circles owed a re-open seen-wipe once their mailbox backlog finishes draining (a wipe
    /// mid-drain resets the drain — see the guard in pullMailbox's unlockedCircles block).
    private var pendingReopenCircles: Set<String> = []
    /// Coalesce window for the contact fan-out. The 30s heartbeat + 60s due-gate in startSyncTimer
    /// were the "primary device-heat fix", but they only govern the TIMER — and syncWithContacts has
    /// a dozen event-driven callers (a relay learned, a fabric rebind, a member change) that call it
    /// directly and bypass the gate entirely.
    ///
    /// Measured on a real iPhone, steady state, 60s window: 36 fan-outs for a single DM circle (one
    /// every 1.7s), ~180 putHello calls that dropped as "no due relays", and 289 of 300 log lines
    /// were this one subsystem. Each run walks EVERY circle and every account in it, so one trigger
    /// costs a burst — and the phone was warm doing nothing else. Whatever re-arms the callers, the
    /// fan-out itself must not run at that rate.
    ///
    /// A floor here fixes it wherever the trigger lives. User-visible work still passes force: an
    /// invite, an accepted request, or a new member greets immediately; the forced hello also rides
    /// `pendingForcedHellos`, which survives a coalesced call and ships on the next run.
    #if os(iOS)
    private static let syncContactsFloorMs: UInt64 = 20_000
    #else
    private static let syncContactsFloorMs: UInt64 = 10_000
    #endif
    private var lastSyncContactsMs: UInt64 = 0

    func syncWithContacts(force: Bool = false) {
        // HAVEN_NO_NET: the fan-out has a dozen event-driven callers (a relay learned, a fabric
        // rebind, a member change, an invite accepted) that reach it without passing any launch
        // guard — this is where `hello fan-out circle=… accounts=…` came from in a UI test. The
        // pass is also real hybrid-PQ sealing per member, so refuse before doing that work for a
        // lane that would drop it. `force: true` is a user action and offline is still offline.
        guard !HavenNet.httpOffline else { return }
        #if os(iOS)
        // Pocketed: never fan hello/roster. Event-driven callers (relay learned, fabric rebind,
        // member change) used to bypass the timer gate and keep the radio warm under a leftover
        // background assertion — same battery symptom as the timer heartbeats. User-forced
        // (force: true from Connect UI) is only reachable while frontmost.
        if !appIsForeground && !force { return }
        #endif
        let nowMsFloor = now()
        if !force, lastSyncContactsMs != 0,
           nowMsFloor &- lastSyncContactsMs < Self.syncContactsFloorMs {
            return   // coalesced — a caller fired again inside the floor
        }
        lastSyncContactsMs = nowMsFloor
        syncWithContactsNow()
    }

    /// Everything `syncWithContactsApply` used to read from the engine ON THE MAIN ACTOR, gathered in
    /// one engine pass off-main instead. Stall detector, 2026-09-01: `bringOnline → syncWithContacts
    /// → syncWithContactsNow → dialTargets → Mutex::lock` parked main 2.05s behind the launch export /
    /// first drain slices — and the pass then re-took the lock for `myDeviceRosterWire`, `myBundle`,
    /// `mySignedProfile`, `contactNodeIds` and `deviceNodeIdsFor` PER MEMBER, each another chance to
    /// lose the unfair mutex. The apply half runs on main against this snapshot and never touches the
    /// engine synchronously (the sealing/export work inside it was already off-main).
    private struct SyncReads: Sendable {
        var rosterWire = Data()
        var bundle = Data()
        var profileCard = Data()
        var photolessCard = Data()
        var members: [String: [String]] = [:]      // circle id → member ACCOUNT ids
        var deviceIds: [String: [String]] = [:]    // lowercased account id → dial ids (roster, or [account])
    }
    nonisolated private static func gatherSyncReads(_ social: HavenSocial, circleIds: [String], contactIds: [String],
                                        mineAcct: String,
                                        profile: (name: String, bio: String, link: String, avatar: String, emoji: String)) -> SyncReads {
        var r = SyncReads()
        r.rosterWire = social.myDeviceRosterWire()
        r.bundle = social.myBundle()
        r.profileCard = social.mySignedProfile(name: profile.name, bio: profile.bio, link: profile.link,
                                               avatar: profile.avatar, emoji: profile.emoji)
        if profile.avatar.utf8.count > largePhotoBase64 {
            r.photolessCard = social.myPhotolessProfile(name: profile.name, bio: profile.bio, link: profile.link,
                                                        emoji: profile.emoji)
        }
        var accounts = Set(contactIds.map { $0.lowercased() })
        accounts.insert(mineAcct)
        for cid in circleIds {
            let members = social.contactNodeIds(circleId: cid)
            r.members[cid] = members
            for a in members { accounts.insert(a.lowercased()) }
        }
        for a in accounts where !a.isEmpty { r.deviceIds[a] = social.deviceNodeIdsFor(accountHex: a) }
        return r
    }
    private var syncPassGeneration: UInt64 = 0
    private func syncWithContactsNow() {
        guard let engine else { return }
        // Snapshot the main-actor inputs, read the engine once off-main, apply on main (see SyncReads).
        let circleIds = circles.map(\.id)
        let contactIds = ContactsStore.shared.contacts.map(\.idHex)
        let mineAcct = myNodeHex.lowercased()
        let ps = ProfileStore.shared
        let profile = (name: ps.displayName.isEmpty ? "Someone" : ps.displayName, bio: ps.bio, link: ps.link,
                       avatar: ps.avatarBase64, emoji: ps.emoji)
        syncPassGeneration &+= 1
        let gen = syncPassGeneration
        Task { @MainActor [weak self] in
            let reads = await engine.run { s in
                Self.gatherSyncReads(s, circleIds: circleIds, contactIds: contactIds, mineAcct: mineAcct, profile: profile)
            }
            // A newer pass superseded this snapshot, or the engine was replaced meanwhile: drop it.
            guard let self, self.syncPassGeneration == gen, self.engine === engine else { return }
            // Refill the read model from the pass: members, device ids, and the profile card the
            // hellos below are built from (the same bytes `helloPayload(reads:)` uses).
            self.adoptMembers(reads.members)
            self.adoptDeviceIds(reads.deviceIds)
            if !reads.bundle.isEmpty { self.cachedBundle = reads.bundle }
            if !reads.profileCard.isEmpty {
                self.cachedProfileCard = reads.profileCard
                self.cachedPhotolessCard = reads.photolessCard
            }
            for cid in circleIds {
                self.seedDialTargets(cid, members: reads.members[cid] ?? [], deviceIds: reads.deviceIds)
            }
            self.syncWithContactsApply(reads)
        }
    }

    private func syncWithContactsApply(_ reads: SyncReads) {
        guard let engine else { return }
        // Re-blasting our ENTIRE history (every post → every contact) on every 20s tick flooded the
        // network with hundreds of thousands of frames (drowning real delivery). The hello goes out every
        // tick (cheap, and it's what bootstraps + keeps connections warm); the full history re-send is
        // throttled to occasional — offline members get history from the mailbox/relay, and a freshly-added
        // contact is back-filled directly by the share-history flow, not this periodic sweep.
        let nowMs = now()
        // Proactively announce MY device roster to every contact each cycle (small, signed, idempotent —
        // the receiver version-checks + dedups). Device-id transport means a friend can only AUTHORIZE +
        // dial my specific device once they hold my roster; without this it rode only rare circle
        // key-commits, so a freshly-flipped device stayed "forbidden" at friends' relays. Type 27.
        let rosterWire = reads.rosterWire
        // The nearby broadcast is a single LOCAL fan-out (not × contacts) and is the own-device
        // (iPhone↔Mac) sync path, so it stays every cycle.
        // ~3 min at the tight cadence, stretching with the SAME idle/thermal multiplier as the
        // sync base — an idle phone re-sealing + re-blasting full history every flat 3 min was a
        // straight heat source with nobody new to catch up.
        let resendHistory = nowMs &- lastHistoryResendMs > adaptiveInterval(base: 180_000)
        // When the app is open but quiet, skip keep-alive hello/roster to peers we heard from
        // recently. Real posts still go out via broadcastEvent; mailbox/poll covers the offline case.
        // Without this, every sync tick redials every warm peer (iroh path discovery / radio heat).
        // 30s idle (was 60s): warm peers don't need hello storms while you're just reading the feed.
        let skipWarmKeepalives = (nowMs &- lastActivityMs) > 30_000
        // syncEnvelopes RE-SEALS every one of my events — expensive. Used to run on main for every
        // circle on the 3-min resend path and beachball the Mac host under concurrent mailbox work.
        // Snapshot circle ids; seal off-main; hop back only to send.
        if resendHistory {
            lastHistoryResendMs = nowMs
            let circleSnap = circles.map { ($0.id, $0.name) }
            // Re-seal ONLY circles whose change generation moved since their last seal; the rest
            // re-send their cached bundle bytes (siblings dedupe, so identical bytes are fine).
            var cachedBundles: [(String, [Data])] = []
            var toSeal: [(cid: String, gen: UInt64)] = []
            var genSnap: [String: UInt64] = [:]
            for (cid, _) in circleSnap {
                let gen = syncBundleGen[cid] ?? 0
                genSnap[cid] = gen
                if let hit = syncBundleCache[cid], hit.gen == gen {
                    cachedBundles.append((cid, hit.envs))
                } else {
                    toSeal.append((cid: cid, gen: gen))
                }
            }
            Task { @MainActor [weak self] in
                let freshSealed: [(cid: String, gen: UInt64, envs: [Data])] = await engine.run { s in
                    toSeal.map { ($0.cid, $0.gen, s.syncEnvelopes(circleId: $0.cid)) }
                }
                guard let self, self.engine === engine else { return }
                guard await self.durableKeyState(engine, within: Self.keyStateBackground) else { return }
                for s in freshSealed {
                    // Cache only if the circle didn't change while sealing, and keep it bounded
                    // (history envelopes are small event JSON, but a huge circle stays uncached).
                    let bytes = s.envs.reduce(0) { $0 + $1.count }
                    if (self.syncBundleGen[s.cid] ?? 0) == s.gen, bytes < 8 * 1024 * 1024 {
                        self.syncBundleCache[s.cid] = (gen: s.gen, envs: s.envs)
                    }
                }
                let sealed = freshSealed.map { ($0.cid, $0.gen, $0.envs) }
                    + cachedBundles.map { ($0.0, genSnap[$0.0] ?? 0, $0.1) }
                for (cid, gen, envs) in sealed where !envs.isEmpty {
                    var targets = Set(self.dialTargets(cid))
                    if cid == "default" {
                        for c in ContactsStore.shared.contacts { targets.insert(c.idHex) }
                    }
                    // Circle history goes to the circle's mailbox, unconditionally. The
                    // per-recipient consent gate that used to stand here is gone with the
                    // choice that fed it (see `approveConnection`): one shared mailbox holds a
                    // single copy that every current member's epoch key opens, so it could
                    // never express a per-contact decision — it only ever withheld backfill
                    // from members who were entitled to it, while the relay went on serving
                    // everything already published to everyone.
                    if self.historyUploadGen[cid] != gen {
                        self.historyUploadGen[cid] = gen
                        for env in envs {
                            Task { await SharedStore.uploadEvent(circleId: cid, env: env) }
                        }
                    }
                    for nodeHex in targets {
                        // Unchanged since this target's last blast → nothing to teach them.
                        let blastKey = cid + "|" + nodeHex.lowercased()
                        guard self.historyBlastGen[blastKey] != gen else { continue }
                        self.historyBlastGen[blastKey] = gen
                        for env in envs {
                            self.sendIroh(1, self.eventPayload(cid, env), to: nodeHex)
                        }
                    }
                }
            }
        }
        for circle in circles {
            guard let hello = helloPayload(circleId: circle.id, circleName: circle.name, reads: reads) else { continue }
            // The default circle bootstraps with ALL QR contacts (newly-added ones aren't
            // members yet — this is how we get their bundle). Other circles target members.
            var targets = Set(dialTargets(circle.id))   // account id (handle) + device ids (actual reach)
            if circle.id == "default" {
                for c in ContactsStore.shared.contacts { targets.insert(c.idHex) }
            }
            let meHex = myNodeHex
            for nodeHex in targets {
                if skipWarmKeepalives, recentlyHeard(nodeHex, withinMs: 120_000, nowMs: nowMs) {
                    continue
                }
                sendIroh(0, hello, to: nodeHex)
                if !rosterWire.isEmpty { sendIroh(27, rosterWire, to: nodeHex) }   // announce my device roster
            }
            // HTTP mailbox HELLO when iroh cannot dial (matrix stub / cross-NAT) — addressed by the
            // member's ACCOUNT hex ONLY, never a dial target. A device id in the slot pins the
            // hello to whatever transport id we happened to hold; a stale/rotated one is a dead
            // slot nobody ever claims, and the circle invite riding the hello silently vanishes
            // (the lost-invite bug). Device ids stay exactly what they are: iroh DIAL targets
            // (the loop above). The account hex is the stable handle every fleet claims.
            var helloAccounts = Set((reads.members[circle.id] ?? []).map { $0.lowercased() })
            if circle.id == "default" {
                for c in ContactsStore.shared.contacts { helloAccounts.insert(c.idHex.lowercased()) }
            }
            helloAccounts.remove(meHex.lowercased())
            if !helloAccounts.isEmpty {
                // Full id: `prefix(20)` truncated DM ids (`dm:<a>-<b>`) to exactly the shared first party,
                // so distinct circles printed identically and a log read as duplicated work that was not.
                HavenLog.net("hello fan-out circle=\(circle.id) accounts=\(helloAccounts.count) forced=\(pendingForcedHellos.count)")
            }
            for acct in helloAccounts {
                // A just-invited member must get the hello NOW — it carries the circle grant,
                // and a member who greeted us seconds ago stays "warm" for as long as they
                // keep talking, so the warm skip alone can defer an invite indefinitely
                // (relay-only peers have no other lane).
                let forcedKey = "\(acct)|\(circle.id)"
                let forced = pendingForcedHellos.contains(forcedKey)
                if !forced, skipWarmKeepalives, recentlyHeard(acct, withinMs: 120_000, nowMs: nowMs) {
                    continue   // warm skip; a cold putHello is cheap anyway (per-relay seen marks)
                }
                if forced { pendingForcedHellos.remove(forcedKey) }
                Task { await SharedStore.putHello(circleId: circle.id, toHex: acct, fromHex: meHex, hello: hello, force: forced) }
            }
            // Bootstrap the device-id exchange over the RELAY. When a friend flips to the per-device
            // transport their ACCOUNT id stops resolving, so a direct send can't reach them to deliver my
            // roster — but their relay node (== their device messaging endpoint, one-endpoint design) IS
            // reachable. Push my roster there so the relay-hosting friend learns + authorizes my device id
            // (that's what lets me then read their mailbox). Skip my own hosted relay.
            // When idle, skip warm relays too — re-publishing every sync tick was pure dial heat.
            if !rosterWire.isEmpty, !skipWarmKeepalives {
                // Exclude OUR OWN ids: sending to our device id (RelayHost.nodeId) or our account id is a
                // self-dial. A stale relay-list entry == our account id (pre-device-seed leftover) that
                // resolves back to us sends iroh path discovery into the runaway loop (the 100GB leak). We
                // never need to announce our roster to ourselves anyway.
                let myAcct = AccountStore.currentNodeHex().lowercased()
                let myDev = RelayHost.shared.nodeId.lowercased()
                for relayHex in RelayMailboxStore.shared.relays(forCircle: circle.id) {
                    let h = relayHex.lowercased()
                    if h == myDev || h == myAcct || h.hasPrefix("s3:") { continue }
                    sendIroh(27, rosterWire, to: relayHex)
                }
                // Teach the relay this circle's MEMBERS while we're here. Publishing our own roster
                // (above) only says "these are MY devices" — it cannot say "this new person is one
                // of us", so a contact invited after the operator pasted the relay link was refused
                // by that relay forever. Every op they tried (media GET/PUT, mailbox put, devroster
                // read) came back forbidden, which reads as "media never loads and my DMs don't
                // send" rather than as a membership gap.
                //
                // The relay has always been able to accept this (`RelayAuth::learn`, additive, and
                // it re-checks that we are already served and that we name ourselves); the verb just
                // had no caller on any platform until now.
                enrollMembers(circleId: circle.id)
            }
            // Only the OPEN default circle broadcasts its handshake to nearby. Custom + DM
            // circles must NOT — a broadcast Hello let any nearby contact handshake their way
            // into a circle they were never added to (membership contamination).
            // Skip when idle with no connected peers (radio heat for nobody).
            if circle.id == "default", !skipWarmKeepalives || (nearby?.hasConnectedPeers == true) {
                nearbyBroadcast(0, hello)
            }
            // (Own-device nearby catch-up of events moved below — every cycle, off-main.)
            // Mesh: let a relay carry our handshake to members we can't reach directly.
            // When idle, only mesh-originate to cold targets (same filter as the iroh keep-alives).
            let meshDests: [String] = skipWarmKeepalives
                ? targets.filter { !recentlyHeard($0, withinMs: 120_000, nowMs: nowMs) }
                : Array(targets)
            if !meshDests.isEmpty {
                originateRelay(dests: meshDests, inner: frame(0, hello))
            }
        }
        // PULL the rosters we're missing. Announcing ours (frame 27, above) only works when the
        // contact is DIRECTLY reachable; between two CGNAT networks it never lands in either
        // direction, so neither side can resolve the other's devices — and a device-signed call
        // frame, the ACCEPT included, then fails the declared-vs-signer check and is dropped as a
        // forgery. Their roster is already sitting on the relay, so ask for it. Cheap and idempotent:
        // only contacts we currently can't resolve, and the ingest is a no-op once we hold it.
        //
        // STRICTLY BOUNDED, and it must stay that way. A contact whose roster is on NO relay never
        // becomes resolvable, so an unguarded version of this re-dials them forever: one pass per 20s
        // tick, every relay, per contact, with 60s HTTP timeouts — so passes overlap and pile up
        // without limit. That is a dial storm, and iroh answers a dial storm with unbounded
        // path-discovery churn (the self-connect leak and the open_path_on_conn OOM). It took a Mac
        // to 28 GB. Hence: one pass at a time, a few contacts per pass, and a long per-contact
        // backoff so a permanently-unresolvable contact costs almost nothing.
        // No relay to ask yet (a brand-new friend's relays arrive with the grant / frame 19): skip
        // WITHOUT recording an attempt — a pull that asked nobody used to burn the full 10-min
        // backoff, so the roster that makes a new friend's devices dialable waited it out.
        if !rosterPullInFlight, SharedStore.rosterPullHasCandidates() {
            let due = ContactsStore.shared.contacts
                .map(\.idHex)
                .filter { hex in (reads.deviceIds[hex.lowercased()] ?? [hex]).allSatisfy { $0.lowercased() == hex.lowercased() } }
                .filter { SharedStore.rosterPullDue($0) }
                .prefix(3)
            if !due.isEmpty {
                rosterPullInFlight = true
                HavenLog.sync("devroster: pulling \(due.count) contact roster(s) from relays")
                Task { @MainActor in
                    defer { rosterPullInFlight = false }
                    for hex in due {
                        SharedStore.noteRosterPullAttempt(hex)
                        await SharedStore.fetchContactRoster(accountHex: hex, engine: engine)
                    }
                    self.scheduleDeviceIdsFill()   // any roster that landed changes who is dialable
                }
            }
        }
        // Own-device catch-up over NEARBY, every cycle: a sibling that missed the instant broadcastEvent
        // (e.g. nearby was reconnecting when I posted) shows my latest post within a cycle (~20s) instead of
        // waiting for the 3-min full re-send. Re-seal (the expensive part) runs OFF the main thread; only the
        // cheap fan-out hops back to main. Capped to recent events so it isn't a congestion/CPU sink. The
        // receiver dedups known events, so re-broadcasting is harmless.
        // Own-device nearby catch-up of history belongs on **connect** (`nearbyPeerConnected`), NOT
        // every sync tick. Mac used to re-export 50 envelopes × every circle over Multipeer every
        // ~20s while the iPhone was connected — field log: continuous IncomingPacket / 32KB frames
        // and a hot phone. Internet own-device catch-up below covers multi-device when not nearby.
        // (Intentionally no periodic Multipeer history dump here.)
        // Own-device catch-up over the INTERNET. The nearby sweep above only runs when a sibling is
        // physically connected — so two devices on different networks never reconciled, and anything
        // that reached only ONE of them stayed there. That is the "a DM landed on my Mac and never on
        // my iPhone" case, and fixing the receive-time fan-out alone would not have repaired the
        // messages already sitting on one device.
        //
        // BOUNDED, deliberately: only when I actually have other devices, at most 50 events per
        // circle, and no more than every 5 minutes — this re-seals per envelope, so it is real CPU
        // and must not ride the 20s tick. Siblings dedupe, so a repeat sweep is harmless.
        // Linked-device catch-up. Mac host: 2 min. iPhone: 5 min and much smaller — exporting
        // 24 envs × every circle + liveDeliver + APNs syncSelf every 90–180s cooked open phones.
        #if os(iOS)
        let catchupEvery: UInt64 = 300_000
        let catchupLimit = 6
        let syncSelfCap = 2
        // Skip entirely when the phone is already warm/hot — mailbox + push cover delivery.
        let thermalBlocksCatchup: Bool = {
            switch ProcessInfo.processInfo.thermalState {
            case .fair, .serious, .critical: return true
            default: return false
            }
        }()
        #else
        // Hosting Mac: 3 min (was 2) — exportRecent holds the engine mutex for every circle and
        // was piling concurrent utility workers on top of mailbox receive (beachball sample).
        let catchupEvery: UInt64 = RelayHost.shared.serving ? 180_000 : 300_000
        let catchupLimit = RelayHost.shared.serving ? 10 : 16
        let syncSelfCap = 4
        let thermalBlocksCatchup = false
        #endif
        if !thermalBlocksCatchup,
           nowMs &- lastOwnDeviceCatchupMs > catchupEvery,
           !myOtherDeviceTargets(ownDeviceIds: reads.deviceIds[myNodeHex.lowercased()] ?? []).isEmpty {
            lastOwnDeviceCatchupMs = nowMs
            // Cover ALL circles via a persisted round-robin. The old "DMs + default + first 2"
            // shape meant a custom circle past the first two NEVER reconciled between own devices
            // (a steady source of the linked-device divergence reports). Budgeted slice per sweep
            // (the per-sweep cost stays what it was); the persisted index advances so successive
            // sweeps walk the whole list — and it survives relaunches, so short sessions don't
            // forever re-sweep the same head. A cold device (no index yet) does one full pass so
            // a fresh link converges without waiting out the rotation.
            let rrKey = "haven.selfCatchup.rrIndex"
            let allCids = circles.map(\.id)
            let circleBudget = 6
            let cidsForDevices: [String]
            if UserDefaults.standard.object(forKey: rrKey) == nil {
                cidsForDevices = allCids
                UserDefaults.standard.set(0, forKey: rrKey)
            } else if allCids.count <= circleBudget {
                cidsForDevices = allCids
            } else {
                let start = UserDefaults.standard.integer(forKey: rrKey) % allCids.count
                cidsForDevices = (0..<circleBudget).map { allCids[(start + $0) % allCids.count] }
                UserDefaults.standard.set((start + circleBudget) % allCids.count, forKey: rrKey)
            }
            Task { @MainActor [weak self] in
                let workFinal: [(String, [Data])] = await engine.run { s in
                    var work: [(String, [Data])] = []
                    for cid in cidsForDevices {
                        let envs = s.exportRecentEnvelopes(circleId: cid, limit: UInt32(catchupLimit))
                        if !envs.isEmpty { work.append((cid, envs)) }
                    }
                    return work
                }
                guard let self, self.engine === engine else { return }
                guard await self.durableKeyState(engine, within: Self.keyStateBackground) else { return }
                var pushed = 0
                for (cid, envs) in workFinal {
                    self.liveDeliverManyToMyDevices(1, envs.suffix(catchupLimit).map { self.eventPayload(cid, $0) })
                    for env in envs.suffix(3) where env.count < 3_500 && pushed < syncSelfCap {
                        PushManager.shared.syncSelf(event: env.base64EncodedString())
                        pushed += 1
                    }
                }
            }
        }
        // Frame-19 re-announce: throttle hard. Every sync tick used to seal + fan-out relay ids to
        // every member (iroh + nearby + mesh), which kept the radio warm even when nothing changed.
        // Hosting: 45s. iPhone non-host: 10 min (was 3) — each reannounce seals + fans out + may
        // HTTP-PUT durable __relay__ keys; doing that often on a phone was pure heat.
        #if os(iOS)
        let reannounceEvery: UInt64 = RelayHost.shared.serving ? 60_000 : 600_000
        #else
        // Host Mac: 90s (was 45) — seal+fan-out is engine-lock heavy; less often = fewer beachballs.
        let reannounceEvery: UInt64 = RelayHost.shared.serving ? 90_000 : 180_000
        #endif
        if nowMs &- lastRelayReannounceMs > reannounceEvery {
            lastRelayReannounceMs = nowMs
            reannounceOwnRelay()
        }
        // Push MY media up to every circle relay periodically. Throttled harder on iOS when idle —
        // 60s forever made an open phone re-scan/upload constantly even with nothing new.
        #if os(iOS)
        let mediaEvery: UInt64 = (nowMs &- lastActivityMs) > 60_000 ? 300_000 : 120_000
        #else
        // Host Mac used to re-scan/upload media every 60s forever — CPU + engine lock under load.
        let mediaEvery: UInt64 = RelayHost.shared.serving
            ? ((nowMs &- lastActivityMs) > 120_000 ? 600_000 : 180_000)
            : 120_000
        #endif
        if nowMs &- lastMediaBackfillMs > mediaEvery {
            lastMediaBackfillMs = nowMs
            // Relay upload is what spares this device every FUTURE peer serve, so a merely warm
            // (.fair) phone keeps backing up — it was the reverse (backup skipped at .fair while
            // peer streaming carried on), which is exactly backwards. What parks the backfill is the
            // heavy-I/O gate: .serious+, any call, Low Power Mode (the queue drain enforces it too).
            if !ThermalPolicy.suspendHeavyIO {
                backfillMailboxMedia(circleIds: circles.map { $0.id })
            }
            // Re-publish our account-signed device roster to every known relay, so a HEADLESS relay
            // (which only knows account ids from its link) authorizes THIS device's id and stops
            // ERR-forbidding our mailbox ops — the "my own NAS relay rejects my phone" fix.
            Task { await SharedStore.publishDeviceRoster(engine: engine) }
        }
        // Multipeer media: at most every 5 min on the sync path (connect still pushes once).
        // Every-tick pushOwnMediaNearby from Mac was a major iPhone heat source.
        if nearby?.hasConnectedPeers == true, nowMs &- lastNearbyMediaPushMs > 300_000 {
            lastNearbyMediaPushMs = nowMs
            pushOwnMediaNearby()
        }
        requestMissingMedia()
    }

    /// Re-emit EVERY relay this device knows for each circle (nearby + direct + mesh), WITHOUT
    /// adoptRelayNode's heavy backfill. frame 19 used to fire only once (relay start / adopt), so a
    /// sibling/friend that wasn't reachable at that instant never learned the relay — which is why
    /// the iPhone "sees the Mac nearby but won't show its relay", and why an adopted EXTERNAL relay
    /// (NAS docker daemon) never reached circle members at all: only the self-hosted relay was ever
    /// re-announced. Android already re-announces all circle relays per hello — this is that parity.
    ///
    /// Callers: host start / nearby connect / adopt may fire immediately; the periodic sync path
    /// must throttle via `lastRelayReannounceMs` (not every tick — each call fans out sealed
    /// frame-19 to every member over iroh and re-arms dials to unreachable ids).
    func reannounceOwnRelay() {
        guard let engine else { return }
        // My own other devices learn how to REACH those relays here too (a linked browser has no
        // other way) — see `teachMyDevicesRelayInterfaces`.
        teachMyDevicesRelayInterfaces()
        // Snapshot membership + announce plaintext on main (cheap), seal OFF main on the engine
        // actor — sealCircleMedia is real crypto and used to run for every circle×relay
        // on the main actor during the 45s host reannounce tick (beachball under concurrent receive).
        struct SealJob {
            let circleId: String
            let hex: String
            let members: [String]
            let plain: Data
        }
        var jobs: [SealJob] = []
        for ci in circles {
            // Active relays for the circle (adopted external + all-circles default) plus the relay
            // THIS device hosts. Skip s3: pseudo-relays — those share via the S3-config frame, and
            // handleRelayNode expects a 64-hex node id.
            // Prefer proven-alive relays, BUT also re-announce any with a public HTTPS media URL.
            // Free trycloudflare flaps made provenAlive false on the phone while the Mac host was
            // fine — then nobody re-announced, and friends (iroh-unreachable) never learned the
            // relay at all ("I'm not connected to any relays" while the owner sees them all on).
            var hexes = RelayMailboxStore.shared.relays(forCircle: ci.id).filter { hex in
                guard !hex.hasPrefix("s3:") else { return false }
                if RelayHealth.shared.provenAlive(hex, withinMs: 300_000) { return true }
                let urls = RelayMailboxStore.shared.httpInterface(hex)?.urls ?? []
                return urls.contains { $0.hasPrefix("https://") && RelayMailboxStore.urlReachableByOthers($0) }
            }
            if RelayHost.shared.serving, RelayHost.shared.nodeId.count == 64,
               !hexes.contains(RelayHost.shared.nodeId) {
                hexes.append(RelayHost.shared.nodeId)
            }
            guard !hexes.isEmpty else { continue }
            let members = dialTargets(ci.id)
            for hex in hexes where hex.count == 64 {
                jobs.append(SealJob(circleId: ci.id, hex: hex, members: members,
                                    plain: relayAnnounceData(hex)))
            }
        }
        guard !jobs.isEmpty else { return }
        let hosting = RelayHost.shared.serving
        Task { @MainActor [weak self] in
            struct SealedFrame {
                let circleId: String
                let hex: String
                let members: [String]
                let plain: Data
                let payload: Data
            }
            let sealed: [SealedFrame] = await engine.run { s in
                var out: [SealedFrame] = []
                for j in jobs {
                    guard let sealed = try? s.sealCircleMedia(circleId: j.circleId, data: j.plain) else { continue }
                    var p = Data()
                    let idBytes = Data(j.circleId.utf8)
                    let n = UInt16(idBytes.count)
                    p.append(UInt8(n & 0xff)); p.append(UInt8(n >> 8)); p.append(idBytes)
                    p.append(sealed)
                    out.append(SealedFrame(circleId: j.circleId, hex: j.hex, members: j.members, plain: j.plain, payload: p))
                }
                return out
            }
            guard let self, self.engine === engine else { return }
            for f in sealed {
                self.nearbyBroadcast(19, f.payload)
                for m in f.members { self.sendIroh(19, f.payload, to: m) }
                self.originateRelay(dests: f.members, inner: self.frame(19, f.payload))
                // Durable path: friends who miss live iroh still LIST the mailbox over HTTP and
                // learn the relay. Only the HOST (or Mac) should PUT these — every phone doing it
                // each reannounce cycle was continuous HTTP put heat.
                if hosting {
                    Task { await SharedStore.putRelayAnnounce(circleId: f.circleId, nodeHex: f.hex, plain: f.plain, payload: f.payload) }
                }
            }
        }
    }

    /// Frame 37 (`RELAY_INTERFACE`, core/haven-client/src/wire.rs): tell my OWN other devices how to
    /// reach the relays I know — each relay's HTTP URLs + token and DERP URL — sealed per device and
    /// signed by the ACCOUNT key. `[hex64 account][JSON array of frame-19 announce objects]`.
    ///
    /// A native device learns a relay's interface from the relay itself over the node's blob
    /// transport, or from a frame-19 announce once it holds the circle's key. A BROWSER linked to
    /// this account has no blob transport and gets the circle's key THROUGH the relay mailbox, so
    /// without this it can never take the first step. Receivers accept it only from the account's
    /// own key (never a contact, never another linked device), so only a seed-holding device sends
    /// it. Cheap — one small sealed frame per sibling — so it rides the re-announce tick, and goes
    /// to a device the moment it is linked (`to:`). Desktop/Android parity:
    /// `Engine::teach_my_devices_relay_interfaces`, `HavenNet.teachMyDevicesRelayInterfaces`.
    /// One of MY OWN devices just reached this one: make sure it knows how to reach our relays.
    ///
    /// The details are sent when a device is linked — which is exactly when a browser reloads its
    /// page — and otherwise only on the relay re-announce, which a phone that hosts nothing seldom
    /// runs. A browser that missed that one frame had a relay it could not use and could only be
    /// reached live (found by linking a browser to a real phone). A device making contact is the
    /// moment it can certainly be answered, so answer it: at most once a minute per device, and
    /// the cost on every other frame is one dictionary lookup.
    private func teachRelayInterfacesOnContact(_ senderDevice: String) {
        let dev = senderDevice.lowercased()
        let now = Date()
        if let last = relayTaughtAt[dev], now.timeIntervalSince(last) < 60 { return }
        guard myOtherDeviceHexes().contains(dev) else { return }
        relayTaughtAt[dev] = now
        teachMyDevicesRelayInterfaces(to: dev)
    }
    /// When each of my devices was last told how to reach our relays (`teachRelayInterfacesOnContact`).
    private var relayTaughtAt: [String: Date] = [:]

    func teachMyDevicesRelayInterfaces(to only: String? = nil) {
        guard engine != nil, AccountStore.storedSeed() != nil else { return }   // seedless devices cannot sign it
        let targets = only.map { [$0.lowercased()] } ?? myOtherDeviceHexes()
        guard !targets.isEmpty else { return }
        let store = RelayMailboxStore.shared
        let served = circles.reduce(into: [String: [String]]()) { $0[$1.id] = store.relays(forCircle: $1.id) }
        // Only relays the OWNER added, each flagged: a relay a circle announcement introduced here is
        // never vouched for to my other devices (a receiver trusts private / tailnet addresses on
        // that flag alone). Mirrors core `relay_interface_bodies`.
        let relays: [[String: Any]] = Self.interfaceRelayHexes(entries: store.entries).compactMap { hex in
            guard store.isActive(hex),
                  let http = store.httpInterface(hex), !http.urls.isEmpty else { return nil }
            guard var obj = (try? JSONSerialization.jsonObject(with: relayAnnounceData(hex))) as? [String: Any] else { return nil }
            // WHICH circles this relay serves here: the receiver assigns it to exactly those. It
            // used to assign every relay to every circle it had, which carried a private circle
            // onto a friend's relay (e2e `multirelay: no private circle's media on a friend's relay`).
            obj["circles"] = Self.circlesServed(by: hex, relaysByCircle: served)
            obj["ownerAdded"] = true
            return obj
        }
        guard !relays.isEmpty,
              let json = try? JSONSerialization.data(withJSONObject: relays, options: [.sortedKeys]) else { return }
        var body = Data(myNodeHex.lowercased().utf8)
        body.append(json)
        for dev in targets { sendCallFrame(37, body, to: dev) }
    }

    /// The relays (sorted) a frame 37 body may carry: those the owner added, and only those.
    nonisolated static func interfaceRelayHexes(entries: [String: RelayEntry]) -> [String] {
        entries.filter { RelayAnnounceTrust.mayTeachMyDevices(hex: $0.key, isOwnerAdded: $0.value.isOwnerAdded) }.keys.sorted()
    }

    /// The circles (sorted) whose relay list holds `hex` — frame 37's `circles` for that relay.
    nonisolated static func circlesServed(by hex: String, relaysByCircle: [String: [String]]) -> [String] {
        relaysByCircle.filter { $0.value.contains(hex) }.keys.sorted()
    }

    /// The frame-19 announce body for one relay: bare 64-hex, or JSON with media/DERP/TURN.
    private func relayAnnounceData(_ hex: String) -> Data {
        // Always carry the relay's adoption timestamp so receivers can LWW a stale tombstone. Use the
        // JSON form whenever we have EITHER an HTTP interface or a non-zero adoption stamp; a legacy
        // receiver ignores JSON it can't parse as a bare hex (wrong length), so this stays compatible.
        let addedAt = RelayMailboxStore.shared.addedAtMs(hex)
        let http = RelayMailboxStore.shared.httpInterface(hex)
        let entry = RelayMailboxStore.shared.entries[hex.lowercased()]
            ?? RelayMailboxStore.shared.entries[hex]
        let derp = entry?.derpUrl
        let turnUrls = entry?.turnUrls ?? []
        let turnUser = entry?.turnUser ?? ""
        let turnPass = entry?.turnPass ?? ""
        if http != nil || addedAt > 0 || (derp?.isEmpty == false) || !turnUrls.isEmpty {
            var obj: [String: Any] = ["node": hex, "addedAt": addedAt]
            if let http { obj["urls"] = http.urls; obj["token"] = http.token }
            if let derp, !derp.isEmpty { obj["derp"] = derp }
            if !turnUrls.isEmpty {
                obj["turn"] = turnUrls
                if !turnUser.isEmpty { obj["turnUser"] = turnUser }
                if !turnPass.isEmpty { obj["turnPass"] = turnPass }
            }
            // Sorted keys: the announce is hashed into its mailbox key (`RelayAnnounceKey`), and a
            // Dictionary's order differs per process — unsorted, one relay's unchanged announce got a
            // new key after every relaunch.
            if let json = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) { return json }
        }
        return Data(hex.utf8)
    }

    /// A nearby peer just connected over Bluetooth/Wi-Fi — say hello + back-fill (all circles).
    private func nearbyPeerConnected() {
        guard let engine else { return }
        nearbyActive = true
        sendHeldPostsNearby()   // whatever is waiting on a relay can go to whoever just arrived
        // Multipeer flaps (connect → broken-pipe → reconnect) were observed live on device: each
        // transition re-armed tight sync cadence + re-exported 150 envelopes/circle + re-announced
        // relays. Debounce the heavy catch-up to once per 45s; light enroll still retries.
        let nowMs = now()
        let flap = lastNearbyConnectMs > 0 && (nowMs &- lastNearbyConnectMs) < 45_000
        lastNearbyConnectMs = nowMs
        if pendingEnrollTicket != nil { sendEnrollRequest() }
        if flap { return }
        bumpActivity()   // a peer just appeared → sync tight for the catch-up burst
        // Whatever was waiting on a relay may be on this phone: ask again once its posts have arrived.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self?.fastReq.removeAll()
            self?.nudgeMediaPrefetchNow()
        }
        reannounceOwnRelay()   // a freshly-connected sibling/friend immediately learns this host's relay
        // Bounded catch-up — rate-limited bulk path; never 150×circles flood (Mac→iPhone heat).
        #if os(iOS)
        let nearbyCatchupLimit: UInt32 = 40
        #else
        let nearbyCatchupLimit: UInt32 = 80
        #endif
        let circleSnap = circles.map { (id: $0.id, name: $0.name) }
        Task { @MainActor [weak self] in
            // FIRST: offer this device's sealed self-sync slot to nearby peers. ONLY our own devices
            // (same seed) can open it — it's how a linked Mac/phone bootstraps circles + profile +
            // posts LOCALLY, with no relay or S3 at all (the local "handshake" sync). Sent before the
            // post events below so the receiver learns the circles before their posts arrive.
            let slot = await SelfSyncCoordinator.shared.sealedLocalSlot(engine: engine)
            // The re-seal (`exportRecentEnvelopes` is real crypto per envelope) ran on the main actor
            // for every circle on every connect; it rides the engine actor now.
            let recent: [(cid: String, envs: [Data])] = await engine.run { s in
                circleSnap.map { ($0.id, s.exportRecentEnvelopes(circleId: $0.id, limit: nearbyCatchupLimit)) }
            }
            guard let self, self.engine === engine else { return }
            guard await self.durableKeyState(engine, within: Self.keyStateSoon) else { return }
            if let slot { self.nearbyBroadcast(23, slot, class: .control) }
            for circle in circleSnap {
                guard let hello = self.helloPayload(circleId: circle.id, circleName: circle.name) else { continue }
                if circle.id == "default" { self.nearbyBroadcast(0, hello, class: .control) }
                // DMs + RECEIVED events — sealed; non-members drop. Rate limiter paces bulk sends.
                for env in recent.first(where: { $0.cid == circle.id })?.envs ?? [] {
                    self.nearbyBroadcast(1, self.eventPayload(circle.id, env), class: .bulk)
                }
            }
            self.pushOwnMediaNearby(freshPeer: true)   // paced bulk media via rate limiter
            self.refresh()
        }
        // Keep the Multipeer **session** for live nearby delivery; discovery is already parked
        // on connect. Do not disconnect — that forced internet-only and broke local mesh UX.
    }

    /// A self-sync slot arrived from another of the user's OWN devices over the nearby mesh (only our
    /// own seed can have produced one we can open). Merge it — this is what makes a linked device's
    /// circles/profile/posts appear locally without any relay.
    private func handleNearbySelfSync(_ payload: Data) {
        Task { @MainActor in
            if await SelfSyncCoordinator.shared.ingestPeerSlot(payload, engine: engine) {
                await reloadCircles()   // a newly-synced circle must enter the polled list + pull its history
            }
        }
    }

    // MARK: - Offline friend invites (FriendInviteStore glue — same file so the private
    // hello builder + inbound dispatch stay private)

    /// My full public bundle bytes (what a ticket's issue step parses) — from the read model.
    func myPublicBundle() -> Data? { cachedBundle.isEmpty ? nil : cachedBundle }

    /// The hello body an invite drop/grant carries — the exact frame-0 payload the live path sends.
    ///
    /// A relay takes only a small body in that lane, and a detailed profile photo alone can pass it:
    /// the request was then refused for good, with nothing on screen to say so. Past the limit the
    /// hello goes without the photo, which arrives with the first ordinary hello.
    func inviteHelloBody() -> Data? {
        guard let full = helloPayload(circleId: "default", circleName: "Your circle") else { return nil }
        guard full.count > Int(friendInviteMaxPayload()) else { return full }
        // A linked device that can't sign has no such card: a request with no name still arrives.
        return Data(full.dropLast(cachedProfileCard.count)) + cachedPhotolessCard
    }

    /// Ingest a hello delivered via the invite lane, through the normal handler: a stranger's
    /// (ticket-verified) drop surfaces the connection-request prompt; the inviter's grant hello
    /// completes a friendship the acceptor already committed to locally.
    @discardableResult
    func ingestInviteHello(_ body: Data) async -> Bool {
        let r = await handleHello(body, viaNearby: false, senderDevice: nil)
        HavenLog.net("friend-invite: ingest → consumed=\(r.consumed) why=\(r.why)")
        return r.consumed
    }

    /// The sender account hex inside a hello body ([LP circleId][LP circleName][LP bundle][profile]).
    /// LP here is the HELLO wire's u16-LE prefix (`lpAppend`/`lpRead`) — NOT the enroll wire's u32.
    func helloSenderHex(_ body: Data) -> String? {
        helloSenderBundle(body).flatMap { try? bundleNodeHex(bundleBytes: $0) }
    }

    /// Open what somebody parked for one of my friend links: sealed to my keys, so the engine does it.
    func openInviteAnswer(tickets: [String], key: String, blob: Data, now: UInt64) async -> FriendInviteAnswerFfi? {
        guard let engine else { return nil }
        return await engine.run(readOnly: true) {
            $0.friendInviteOpenAnswer(tickets: tickets, key: key, blob: blob, now: now)
        }
    }

    /// The sender's full bundle inside a hello body.
    func helloSenderBundle(_ body: Data) -> Data? {
        var off = 0
        guard lpRead(body, &off) != nil, lpRead(body, &off) != nil else { return nil }
        return lpRead(body, &off)
    }

    /// A hello from the read model: my bundle (constant) + my signed profile card (minted by the
    /// boot pass, re-minted by every sync pass and by `rebroadcastProfile`). No engine touch.
    private func helloPayload(circleId: String, circleName: String) -> Data? {
        guard engine != nil, !cachedBundle.isEmpty, !cachedProfileCard.isEmpty else { return nil }
        var p = Data()
        lpAppend(&p, Data(circleId.utf8))
        lpAppend(&p, Data(circleName.utf8))
        lpAppend(&p, cachedBundle)
        // rest = signed business card (name + bio + link)
        p.append(cachedProfileCard)
        return p
    }
    /// `helloPayload` from an off-main `SyncReads` snapshot — no engine touch on the main actor.
    private func helloPayload(circleId: String, circleName: String, reads: SyncReads) -> Data? {
        guard engine != nil else { return nil }
        var p = Data()
        lpAppend(&p, Data(circleId.utf8))
        lpAppend(&p, Data(circleName.utf8))
        lpAppend(&p, reads.bundle)
        p.append(reads.profileCard)   // signed business card (name + bio + link), minted in the same pass
        return p
    }

    /// Re-send my handshake (which carries my signed profile card) to everyone I'm connected to,
    /// so a profile change — new photo, emoji, name, bio, or link — reaches them without waiting
    /// for a fresh handshake. Call this whenever the user edits their profile.
    func rebroadcastProfile() {
        guard let engine else { return }
        // Mint the fresh card first (a signature — engine work), then fan the hellos out from it.
        let ps = ProfileStore.shared
        let name = ps.displayName.isEmpty ? "Someone" : ps.displayName
        let bio = ps.bio, link = ps.link, avatar = ps.avatarBase64, emoji = ps.emoji
        let circleSnap = circles.map { (id: $0.id, name: $0.name) }
        Task { @MainActor [weak self] in
            let (card, photoless) = await engine.run { s -> (Data, Data) in
                (s.mySignedProfile(name: name, bio: bio, link: link, avatar: avatar, emoji: emoji),
                 avatar.utf8.count > Self.largePhotoBase64
                    ? s.myPhotolessProfile(name: name, bio: bio, link: link, emoji: emoji) : Data())
            }
            guard let self, self.engine === engine else { return }
            if !card.isEmpty { self.cachedProfileCard = card; self.cachedPhotolessCard = photoless }
            for circle in circleSnap {
                guard let hello = self.helloPayload(circleId: circle.id, circleName: circle.name) else { continue }
                for hex in self.dialTargets(circle.id) { self.sendIroh(0, hello, to: hex) }
            }
        }
    }

    /// What one `receive` did. `quietRoster`: a byte-identical REPEAT of a device roster that landed
    /// no events — handled exactly like an applied envelope (fan-out, activity, refresh: the fleet's
    /// cadence and delivery timing lean on those) EXCEPT that it owes no engine export.
    typealias ReceiveOutcome = MailboxIngest.Outcome

    /// `receive`, telling a roster repeat apart from a change.
    ///
    /// The core's `receive` reports a device roster (tag 0x04) as applied whenever it VERIFIES —
    /// including a roster it already holds. Every hello reply carries the sender's roster verbatim,
    /// so an idle fleet re-delivered the same rosters every ~30 s and each one exported the whole
    /// engine (the e2e idle window's steady exports, attributed via `perf.recentApplied`).
    ///
    /// A repeat (`RosterEcho`) still goes through `receive` — every roster receipt replays the
    /// engine's parked-event and tree-commit buffers, and delivery relies on that — and it is a real
    /// change when that replay landed events (a circle's event count grew). Otherwise it is
    /// `quietRoster`. Skipping repeats outright, or treating them as not-applied, measurably slowed
    /// delivery across the fleet (receivers relaxed their poll cadence, Android's first feed after a
    /// relaunch waited 8 s to forever), so only the export is withheld.
    nonisolated static func receiveOutcome(_ s: HavenSocial, circleId: String, envelope: Data) -> ReceiveOutcome {
        guard envelope.first == 0x04, RosterEcho.shared.withLock({ $0.isRepeat(envelope) }) else {
            let ok = (try? s.receive(circleId: circleId, envelope: envelope)) == true
            if !ok, envelope.first == 0x04 { RosterEcho.shared.withLock { $0.forget(envelope) } }   // refused: retry a later copy
            return ok ? .changed : .none
        }
        let cids = s.circles().map(\.id)
        let before = cids.reduce(UInt64(0)) { $0 &+ s.historyEventCount(circleId: $1) }
        guard (try? s.receive(circleId: circleId, envelope: envelope)) == true else { return .none }
        return cids.reduce(UInt64(0)) { $0 &+ s.historyEventCount(circleId: $1) } != before ? .changed : .quietRoster
    }

    private func eventPayload(_ circleId: String, _ env: Data) -> Data {
        var p = Data(); lpAppend(&p, Data(circleId.utf8)); p.append(env); return p
    }

    /// `silent` suppresses the recipient banner — the event still delivers and still syncs. Use it for
    /// a republish that is not news (see the re-optimize pass) or un-reacts; everything a person
    /// actually wrote should notify with a kind-specific `banner`.
    ///
    /// `banner` is the lock-screen copy the recipient's NSE will show after decrypting. The NSE has
    /// the seed alone and cannot open circle events, so richness (reaction vs story vs DM preview)
    /// MUST be decided here at send time. Nil falls back to the legacy generic line.
    /// Hand a freshly authored event to every transport — but only once the engine state that sealed
    /// it is ON DISK.
    ///
    /// Authoring advances the sender's ratchet / epoch state. That state used to reach disk only via
    /// the 2.5 s persist debounce (b2ebc188 moved the mailbox drain's immediate export onto it), so a
    /// kill inside that window — a crash, jetsam, the e2e `launch` step's terminate ~3 s after a post
    /// — relaunched on OLDER sender state while the event had already gone out. The next events then
    /// re-used key material the recipients had consumed, and B silently never saw A's posts again in
    /// that circle (gate `multirelay: A's shared photo readable by B`). Now: local bookkeeping at once
    /// (the UI shows the post immediately), the export awaited, THEN the sends — in authoring order.
    /// Who an authored event goes to. A held video is sent in two halves.
    enum AuthoredReach { case everyone, mineOnly, everyoneElse }

    private func broadcastEvent(_ circleId: String, _ authored: Authored, silent: Bool = false,
                                banner: PushBanner? = nil, media: [String] = [], reach: AuthoredReach = .everyone) {
        bumpActivity()   // I just posted/messaged → keep sync tight
        invalidateMessagesCache(circleId)   // own send must not wait for the next ingest to re-read
        invalidateSyncBundle(circleId)      // the cached history bundle no longer has this event
        afterAuthoredStateDurable { [weak self] in
            self?.sendAuthored(circleId, authored, silent: silent, banner: banner, media: media, reach: reach)
        }
    }

    /// Save-before-send for key material authored OUTSIDE a post: building a bundle / re-seal /
    /// backfill can rotate an epoch, author a key commit, a genesis, an Add/Remove/Update commit or a
    /// (re-)Welcome — all minted with fresh randomness. If those envelopes leave and the process dies
    /// before the 2.5 s debounce, the relaunch mints DIFFERENT ones and every device that took the
    /// first set forks away (e2e `launch` kill → `multirelay`). Call after producing envelopes and
    /// before sending them: exports now when the engine says key state is unsaved, else returns.
    ///
    /// `within` 0 saves at once: someone tapped and is waiting. Everything a sync sends on its own
    /// accepts a wait, and shares the export that is due anyway. These used to export the WHOLE history
    /// each, past `PersistCadence`, and a new friend sets off many of them: their devices' key commits
    /// change the key state again and again while hellos, history pages and backfills go out.
    ///
    /// False when another identity has taken over meanwhile: what was produced is not to be sent.
    @discardableResult
    func durableKeyState(_ engine: Engine, within: TimeInterval = 0) async -> Bool {
        guard !DemoEnv.isDemo else { return true }
        // "Saved" is what the engine says from the moment the bytes are handed over: a write still
        // running is waited for, and one that failed is done again.
        let unsaved = await engine.run(readOnly: true, { $0.keyStateUnsaved() })
        if !unsaved, await StatePersister.shared.settled(engine) { return self.engine === engine }
        if within > 0, !PersistCadence.stateIsSmall, self.engine === engine {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                persist(then: { _ in done.resume() }, "key-state", within: within)
            }
            return self.engine === engine
        }
        let destination: @Sendable () async -> URL? = { [weak self] in await self?.persistDestination(for: engine) }
        _ = await StatePersister.shared.persist(engine: engine, reason: "key-state", to: destination)
        return self.engine === engine
    }

    /// How long after the last export a sync's own sends may wait for the next one: `soon` when a
    /// friend is on the other end right now, `background` for upkeep nobody is watching.
    nonisolated static let keyStateSoon: TimeInterval = 15
    nonisolated static let keyStateBackground: TimeInterval = 60

    /// See `SaveThenSendChain`.
    private let authoredSendChain = SaveThenSendChain()
    private func afterAuthoredStateDurable(_ send: @escaping @MainActor () -> Void) {
        guard !DemoEnv.isDemo, let engine else { send(); return }
        let destination: @Sendable () async -> URL? = { [weak self] in await self?.persistDestination(for: engine) }
        authoredSendChain.enqueue(save: {
            _ = await StatePersister.shared.persist(engine: engine, reason: "authored", to: destination)
        }, send: send)
    }

    /// A USER-initiated engine mutation (circle create/rename/leave/invite, DM start, approve, block,
    /// delete…): export now, not on the 2.5 s debounce — a kill right after the tap must not undo it.
    /// The debounce stays for network-driven and background changes.
    private func persistUserAction(_ why: String = #function, line: Int = #line) {
        persistNow(why, line: line)
    }

    // MARK: - Telling friends about a video once they can watch it

    private static func videoRefs(_ media: [String]) -> [String] {
        MediaVariants.displayRefs(media).filter { MediaKind(ref: $0) == .video }
    }

    /// Can someone else fetch every video of this post now?
    private func friendsCanWatch(_ videos: [String], circleId: String) -> Bool {
        let own = RelayHost.shared.serving ? RelayHost.shared.nodeId : ""
        // My own relay counts only when it is the one the circle uses: writing to it is a local copy.
        let ownIsTheRelay = !own.isEmpty && RelayMailboxStore.shared.relays(forCircle: circleId) == [own]
        return HeavyWorkPolicy.watchable(videos: videos, circleHasRelay: SharedStore.hasMailbox(circleId)) { ref in
            ownIsTheRelay ? MediaBackupLedger.hasAny(ref) : MediaBackupLedger.hasAnyRemote(ref, ownRelayHex: own)
        }
    }

    /// Send a new post or message. One with a video that friends cannot play yet goes to my own
    /// devices alone. Friends see it once they can play it: those nearby are sent the video and then
    /// the post, and everyone else is told once it is on a relay.
    private func announce(_ circleId: String, _ a: Authored, body: String, media: [String], story: Bool, circleName: String) {
        let banner = PushBanner.forPost(circleId: circleId, circleName: circleName, body: body, media: media,
                                        story: story, postId: a.eventId)
        let videos = Self.videoRefs(media)
        guard !DemoEnv.isDemo, let eventId = a.eventId, !videos.isEmpty, !friendsCanWatch(videos, circleId: circleId) else {
            broadcastEvent(circleId, a, banner: banner, media: media)
            return
        }
        HeldPostStore.shared.add(HeldPost(eventId: eventId, circleId: circleId, env: a.env, members: a.members,
                                          body: body, media: media, story: story))
        syncHeldEvents()   // before anything can export it
        broadcastEvent(circleId, a, banner: banner, reach: .mineOnly)
        lastLookForNearbyMs = 0
        lookForNearby(seconds: 90)
        sendHeldPostsNearby()
    }

    /// Tell the engine which posts no sync, catch-up or backfill may hand to a friend yet.
    func syncHeldEvents() {
        guard let engine else { return }
        let ids = HeldPostStore.shared.items.map(\.eventId)
        Task { @MainActor in await engine.run { $0.setHeldEvents(ids: ids) } }
    }

    /// `eventId|account` for held posts a friend nearby already has, or is being sent.
    private var heldNearbySent: Set<String> = []

    /// Give friends who are right here what is still waiting for a relay: the media first, then the
    /// post, so it appears on their phone ready to play. Beside the upload, not after it.
    private func sendHeldPostsNearby() {
        guard appIsForeground, HeavyWorkMonitor.current.nearbyServingAllowed else { return }
        for post in HeldPostStore.shared.items {
            for hex in post.members where isNearbyFriend(hex) {
                let key = "\(post.eventId)|\(hex)"
                guard heldNearbySent.insert(key).inserted else { continue }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if await !self.sendNearby(post, to: hex) { self.heldNearbySent.remove(key) }   // try again later
                }
            }
        }
    }

    private func sendNearby(_ post: HeldPost, to hex: String) async -> Bool {
        guard let engine else { return false }
        for ref in post.needs ?? authoredMediaRefs(post.media) {
            guard let url = MediaStore.shared.storagePath(for: ref), FileManager.default.fileExists(atPath: url.path) else {
                if Self.videoRefs(post.media).contains(ref) { return false }
                continue
            }
            let whole: Bool = await withCheckedContinuation { done in
                sendMediaChunks(ref: ref, fileURL: url, to: hex) { done.resume(returning: $0) }
            }
            if !whole { return false }
        }
        // The keys that open it first (they may be newer than anything this friend has), then the post.
        let circle = post.circleId
        let heads = await engine.run { $0.exportEpochHead(circleId: circle) }
        guard let nearby, nearby.isConnected(account: hex) else { return false }
        let frames = (heads + [post.env]).map { frame(1, eventPayload(circle, $0)) }
        nonisolated(unsafe) let mesh = nearby
        return await Task.detached {
            frames.allSatisfy { mesh.broadcastWaiting($0, class: .bulk, maxWaitMs: 8_000, toAccount: hex) }
        }.value
    }

    /// Tell everyone about a held post now: its video is up, or the person chose not to wait.
    func announceHeldPost(_ eventId: String) {
        guard engine != nil, let post = HeldPostStore.shared.take(eventId) else { return }
        syncHeldEvents()
        let name = circles.first(where: { $0.id == post.circleId })?.name ?? "your circle"
        let authored = Authored(env: post.env, eventId: post.eventId, members: post.members, epochHeads: [])
        if post.isSwap {   // no news: the same post, smaller
            broadcastEvent(post.circleId, authored, silent: true, reach: .everyoneElse)
            return
        }
        broadcastEvent(post.circleId, authored,
                       banner: .forPost(circleId: post.circleId, circleName: name, body: post.body, media: post.media,
                                        story: post.story, postId: post.eventId),
                       media: post.media, reach: .everyoneElse)
    }

    /// Announce whatever has become watchable. Run when an upload lands, on the heartbeat and at launch.
    func announceWatchablePosts() {
        guard engine != nil else { return }
        for post in HeldPostStore.shared.items {
            // A video that is neither on this device nor on any relay will not arrive: the rest of the post goes.
            let videos = (post.needs ?? Self.videoRefs(post.media)).filter { !MediaBackupBackoff.isLost($0) }
            guard friendsCanWatch(videos, circleId: post.circleId) else { continue }
            announceHeldPost(post.eventId)
        }
        // Still waiting: someone who walks up can have it directly.
        if !HeldPostStore.shared.items.isEmpty {
            lookForNearby()
            sendHeldPostsNearby()
        }
    }

    // MARK: - An alert waits for its content (AlertHold)

    /// Wake the members about something I shared, once they can see it.
    private func holdThenWake(_ a: HeldAlert) {
        guard !DemoEnv.isDemo, SharedStore.hasMailbox(a.circleId) else {   // no mailbox: nothing to wait for
            Task { @MainActor in await self.sendWakes(a) }
            return
        }
        // A silent wake is not kept over a relaunch: without one, friends fetch it on their next look anyway.
        if !a.banner.isEmpty { HeldAlertStore.shared.add(a) }
        waitThenWake(a)
    }

    private func waitThenWake(_ a: HeldAlert) {
        Task { @MainActor [weak self] in
            // Reacting and leaving the app at once is the normal case: ask iOS for the time to finish.
            await withBackgroundTime("haven.alert") {
                let there = await AlertHold.wait { [weak self] in self?.friendsCanSee(a) ?? true }
                guard let self, self.engine != nil, a.banner.isEmpty || HeldAlertStore.shared.take(a.key) else { return }
                if !there { HavenLog.sync("alert for \(a.circleId.prefix(12)) went out before its content was confirmed on a relay") }
                await self.sendWakes(a)
                try? await Task.sleep(nanoseconds: 2_000_000_000)   // the requests themselves still have to leave
            }
        }
    }

    /// Alerts that were still waiting when Haven was closed. Their uploads go again at launch too.
    func resumeHeldAlerts() {
        for a in HeldAlertStore.shared.items { waitThenWake(a) }
    }

    /// Is the event in the mailbox, with something to look at for each picture?
    private func friendsCanSee(_ a: HeldAlert) -> Bool {
        SharedStore.inFriendsMailbox(circleId: a.circleId, key: a.key) && AlertHold.ready(a.looks) { friendsCanWatch([$0], circleId: a.circleId) }
    }

    /// Seal + SIGN the banner to each recipient; the relay forwards it blind, their NSE decrypts AND
    /// verifies it really came from us (audit H2). One signature per member, off the main actor.
    private func sendWakes(_ a: HeldAlert) async {
        guard let engine else { return }
        guard !a.banner.isEmpty else {
            for hex in a.members { PushManager.shared.wake(hex, ciphertext: nil, event: a.env.base64EncodedString(), silent: true) }
            return
        }
        guard var banner = (try? JSONSerialization.jsonObject(with: a.banner)) as? [String: Any] else { return }
        banner["ts"] = now()   // the send time: a recipient refuses a banner that is too old
        guard let json = try? JSONSerialization.data(withJSONObject: banner) else { return }
        let members = a.members
        let sealed: [(hex: String, ciphertext: String?)] = await engine.run { s in
            members.map { ($0, (try? s.sealSignedNotification(recipientNodeHex: $0, data: json))?.base64EncodedString()) }
        }
        let eventB64 = a.env.base64EncodedString()
        for r in sealed { PushManager.shared.wake(r.hex, ciphertext: r.ciphertext, event: eventB64, silent: false) }
    }

    private func sendAuthored(_ circleId: String, _ authored: Authored, silent: Bool, banner: PushBanner?,
                              media: [String] = [], reach: AuthoredReach = .everyone) {
        QaMediaStats.broadcast(eventId: authored.eventId)
        let env = authored.env
        let payload = eventPayload(circleId, env)
        let members = authored.members
        // Build the push banner once: title = my name, body keyed to the KIND of event. We seal it
        // *per recipient* below so the relay only ever forwards ciphertext.
        let myName = ProfileStore.shared.displayName.isEmpty ? "Someone" : ProfileStore.shared.displayName
        let isDM = circleId.hasPrefix("dm:")
        let circleName = circles.first(where: { $0.id == circleId })?.name ?? "your circle"
        let resolved = banner ?? .generic(isDM: isDM, circleName: circleName,
                                          isGroupDM: PushBanner.isGroupDM(circleId))
        // `c` lets the recipient's NSE redact the banner if *they've* locked this circle.
        // `k`/`e` let a modern NSE group and format; older NSEs ignore unknown keys.
        // `mk` (the deterministic mailbox key this envelope uploads under, below) + `p`/`mr` from
        // the banner ride INSIDE the sealed blob — the recipient's NSE fetches the content the
        // moment the banner lands, and the relay never learns what was announced.
        let mailboxKey = SharedStore.mailboxKeyHint(circleId: circleId, env: env)
        let notifJSON = (try? JSONSerialization.data(
            withJSONObject: resolved.jsonObject(title: myName, circleId: circleId, mailboxKey: mailboxKey))) ?? Data()
        let eventB64 = env.base64EncodedString()   // the sealed circle event, for push-inline sync
        if reach != .everyoneElse {
            PushManager.shared.syncSelf(event: eventB64)   // multi-device: deliver to my own other devices
        }
        if reach == .mineOnly {
            liveDeliverToMyDevices(1, payload)
            nearby?.broadcast(frame(1, payload), class: .control, toAccount: myNodeHex)
            // The keys that open it can go up now: they say nothing about the post.
            for head in authored.epochHeads {
                BackgroundUploader.shared.enqueue(circleId: circleId, env: head, maintenance: true)
            }
            return
        }
        // Deliver the event to each member's DEVICE node ids (+ account id for old-build peers) — the account
        // id alone no longer resolves under device-seed. Notification sealing below stays per-ACCOUNT recipient.
        for t in dialTargets(circleId) { sendIroh(1, payload, to: t) }
        // Live delivery (D16 Phase 4b): dialTargets deliberately excludes us, so my OTHER devices only
        // ever learned about this post from the mailbox poll (~120s) or an APNs wake. Hand it to them
        // now while they're online. Strictly an optimisation — the mailbox enqueue below is unconditional
        // and remains what a sleeping/not-yet-linked device gets.
        liveDeliverToMyDevices(1, payload)
        // Nobody's phone sounds before there is something to open: the alert waits for the upload
        // below (AlertHold). The event's own delivery and the upload do not wait for anything. A silent
        // wake waits too: an event is mostly too big for a push to carry, so whoever is woken has to fetch it.
        holdThenWake(HeldAlert(key: mailboxKey, circleId: circleId, env: env, members: members, banner: silent ? Data() : notifJSON,
                               // Only what this device can upload: a blob it does not hold will never land.
                               looks: AlertHold.firstLooks(media).filter { $0.contains { MediaStore.shared.has($0) } },
                               eventId: authored.eventId))
        nearbyBroadcast(1, payload)   // sealed — only members + the user's own devices open it, so a DM syncs to your other device too
        originateRelay(dests: members, inner: frame(1, payload))   // reach members behind a relay
        // Store-and-forward mailbox upload, queued so it finishes in the background if the user
        // leaves the app before it lands (and is retried on next launch). The epoch HEAD (my roster
        // + current key commit) rides along: with the full-history backfill throttled to daily, a
        // relay-only peer could otherwise pull this event long before the commit that opens it (it
        // would sit in their pending-epoch buffer). Cheap — the commit is cached until the epoch or
        // recipient set changes, and the persisted seen-set dedupes the re-upload. Read by the same
        // pass that sealed the event, so the head is enqueued AHEAD of the event as before.
        for head in authored.epochHeads {
            BackgroundUploader.shared.enqueue(circleId: circleId, env: head, maintenance: true)
        }
        BackgroundUploader.shared.enqueue(circleId: circleId, env: env)
        // No persist here: `broadcastEvent` already exported the authored state before calling this.
    }

    /// Poll the shared mailbox and ingest any envelopes uploaded while we (or the sender)
    /// were offline. This is what delivers posts without both ends being online at once.
    private var lastSelfSyncMs: UInt64 = 0
    // pullMailbox single-flight (see its doc comment): overlap stacks duplicate ingest batches.
    private var pullMailboxInFlight = false
    private var pullMailboxQueued = false
    /// Set by explicit user actions (device link, force-sync, foreground pull): the next self-sync
    /// pass runs FORCED — past the thermal gate and the step-3/5 skip caches.
    private var selfSyncForced = false
    /// Force the next poll to run self-sync even if inside the throttle window (device link, foreground).
    func forceSelfSyncNextPoll() { lastSelfSyncMs = 0; selfSyncForced = true }

    /// Debounced "self-sync now" nudge — called by every LOCAL mutation of self-sync-carried state
    /// (profile fields, synced settings, DM pins, read watermarks, circle create/membership/rename/
    /// delete). One ~4s timer coalesces a burst of edits (typing a bio, bulk member adds) into a
    /// SINGLE forced pass, so the user's other devices converge in seconds instead of waiting out
    /// the 2-minute periodic gate. Fires ONLY on a mutation — an idle app schedules nothing (the
    /// heat fixes stand, and the periodic cadence is untouched). Thermal: a deliberate user edit
    /// pushes through .fair (the pass runs `force: true`, past `skipSelfSync`), but .serious+ stays
    /// respected — only the forced flag is set, and the parked poll runs it once the SoC recovers.
    private var selfSyncNudgeTask: Task<Void, Never>?
    func nudgeSelfSyncSoon() {
        selfSyncNudgeTask?.cancel()
        selfSyncNudgeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.selfSyncNudgeTask = nil
            self.forceSelfSyncNextPoll()
            guard !ThermalPolicy.isSeriousOrWorse else { return }
            // Live-push my sealed slot to my OWN devices (frame 23, mesh + iroh) so an ONLINE
            // sibling applies the edit immediately — its own periodic gate/idle stretch would
            // otherwise hold the published slot for minutes. One seal + two sends, mutation-only.
            if let slot = await SelfSyncCoordinator.shared.sealedLocalSlot(engine: self.engine) {
                self.sendToMyDevices(23, slot)
            }
            self.pollMailboxNow()
        }
    }

    private var lastPushPollMs: UInt64 = 0
    /// A push landed — go and FETCH, rather than trusting it to have carried the event.
    ///
    /// The push worker inlines the sealed event (`ev`) only if the whole APNs payload stays under
    /// ~3900 bytes, and silently drops it when it doesn't. So a large event produces a banner with no
    /// content attached, nothing for the NSE to stash, and — until now — nothing that made the app go
    /// look for it either: the notification was the ONLY signal that something existed, and it carried
    /// no way to get it. The result was a banner for a message that never appeared, not even after a
    /// relaunch, because there was never anything queued to ingest.
    ///
    /// Treat every push as "something is waiting" and pull the mailbox. Throttled to once per 10s so a
    /// burst of notifications can't turn into a burst of LIST+FETCH round-trips — a peer sending twenty
    /// messages must not cost twenty mailbox sweeps.
    func syncBecauseOfPush() {
        // Hints first, OUTSIDE the throttle: they're targeted single GETs (cheap by construction)
        // and immediacy is their entire point — the banner already told the user something exists.
        consumePushHints()
        let nowMs = now()
        guard nowMs &- lastPushPollMs > 10_000 else { return }
        lastPushPollMs = nowMs
        pollMailboxNow()
    }

    /// Drain `SharedPushHints` (written into the app group as pushes arrive) and act on them AHEAD
    /// of the general sweep: targeted-GET each hinted mailbox key (single GET, no LIST), pull the
    /// hinted circles first, and request the hinted media refs bypassing the fetch throttles —
    /// closing the "banner beat the content" gap. Tolerant of the drop not existing yet.
    private func consumePushHints() {
        guard engine != nil else { return }
        let hints = SharedPushHints.drain()
        guard !hints.isEmpty else { return }
        let known = Set(circles.map(\.id))
        let hintedCids = Array(Set(hints.map(\.c)).intersection(known))
        HavenLog.sync("push hints: \(hints.count) hint(s), \(hintedCids.count) known circle(s)")
        Task { @MainActor in
            // 1. Targeted single GETs for the exact keys the pushes announced.
            var fetched: [(cid: String, key: String, env: Data)] = []
            for h in hints.prefix(32) {
                guard known.contains(h.c), let mk = h.mk, !mk.isEmpty else { continue }
                if let data = await SharedStore.fetchMailboxKey(circleId: h.c, key: mk) {
                    fetched.append((cid: h.c, key: mk, env: data))
                }
            }
            if !fetched.isEmpty { await self.ingestHintedEnvelopes(fetched) }
            // 2. Hinted circles ahead of the caller's (throttled) general sweep.
            if !hintedCids.isEmpty { await self.pullMailbox(circleIds: hintedCids) }
        }
        // 3. Media the push named: request NOW, bypassing the lane throttles/backoff.
        for h in hints {
            for ref in (h.mr ?? []).prefix(8)
                where !MediaStore.isSynthetic(ref) && !MediaStore.shared.has(ref) {
                MediaFetchBackoff.clear(ref)
                fastReq[ref] = nil
                requestMedia(ref, circleId: known.contains(h.c) ? h.c : nil)
            }
        }
    }

    /// Targeted prefetch for the macOS silent-push handler (full engine in-process — no NSE
    /// limits): GET the exact mailbox key the push named + kick the named media fetches, BEFORE
    /// its banner posts, so clicking the notification opens content that is already there.
    /// Envelope path mirrors `consumePushHints` step 1; the caller bounds how long it waits.
    ///
    /// Then it waits, for at most `seconds`, until the content is really in: a sender on an older
    /// version pushes before its upload is done, so "not there" is asked again rather than believed once.
    func prefetchPush(circleId: String, mailboxKey: String?, mediaRefs: [String], postId: String? = nil,
                      waitUpTo seconds: TimeInterval = 0) async {
        let start = Date()
        await fetchPushed(circleId: circleId, mailboxKey: mailboxKey, mediaRefs: mediaRefs)
        guard seconds > 0, engine != nil, circles.contains(where: { $0.id == circleId }) else { return }
        if let mk = mailboxKey, !mk.isEmpty, SharedStore.hasMailbox(circleId) {
            var pause = 0.5
            while !hasLanded(mk), Date().timeIntervalSince(start) + pause < seconds {
                try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
                pause = min(pause * 2, 2)
                await fetchPushed(circleId: circleId, mailboxKey: mk, mediaRefs: [])
            }
        }
        // Media rides along only when the push is about the post itself, not a reaction to an old one.
        guard !mediaRefs.isEmpty, let postId else { return }
        _ = await AlertHold.wait(max(0, seconds - Date().timeIntervalSince(start))) { [weak self] in
            guard let self else { return true }
            guard let item = self.messages(in: circleId).first(where: { $0.id == postId }) else { return false }
            return self.canSee(item)
        }
    }

    /// Mailbox keys whose content reached the engine by a push path. The durable seen marks come later
    /// (after a save) or not at all (an event that was already here), so a waiting banner asks here too.
    private var pushLanded: Set<String> = []
    private func notePushLanded(_ keys: [String]) {
        if pushLanded.count > 500 { pushLanded.removeAll() }
        pushLanded.formUnion(keys)
    }
    private func hasLanded(_ mailboxKey: String) -> Bool {
        pushLanded.contains(mailboxKey) || SharedStore.hasIngested(mailboxKey)
    }

    /// Is there something of every picture in this item to look at on this device? What I removed to
    /// save space is not coming by itself, so it is not waited for.
    private func canSee(_ item: FeedItemFfi) -> Bool {
        let looks = AlertHold.firstLooks(item.media, videoStills: true)
            .filter { !$0.contains { EvictedMediaStore.shared.contains($0) } }
        return AlertHold.ready(looks) { MediaStore.shared.has($0) }
    }

    private func fetchPushed(circleId: String, mailboxKey: String?, mediaRefs: [String]) async {
        guard engine != nil, circles.contains(where: { $0.id == circleId }) else { return }
        if let mk = mailboxKey, !mk.isEmpty,
           let data = await SharedStore.fetchMailboxKey(circleId: circleId, key: mk) {
            await ingestHintedEnvelopes([(cid: circleId, key: mk, env: data)])
            // Nothing new in it: either it came another way already, or the key that opens it is still in
            // the mailbox. Take the rest of the circle's mailbox in too.
            if !SharedStore.hasIngested(mk) { await pullMailbox(circleIds: [circleId]) }
        }
        for ref in mediaRefs.prefix(8)
            where !MediaStore.isSynthetic(ref) && !MediaStore.shared.has(ref) {
            MediaFetchBackoff.clear(ref)
            fastReq[ref] = nil
            requestMedia(ref, circleId: circleId)
        }
    }

    /// Adopt sealed media the NSE prefetched into the App Group scratch while we were away: open
    /// each blob against its hinted circle (falling back to every circle) and store it, so the
    /// post's image is already on screen when the feed renders. One attempt per blob — the normal
    /// media fetch lanes stay the backstop.
    private func adoptPushMediaScratch() {
        guard let engine else { return }
        let items = SharedPushMediaScratch.drain()
        guard !items.isEmpty else { return }
        let known = circles.map(\.id)
        Task { @MainActor in
            for item in items where MediaRef.isSafe(item.ref) && !MediaStore.shared.has(item.ref) {
                var cids = [item.circleId]
                cids.append(contentsOf: known.filter { $0 != item.circleId })
                let opened: Data? = await engine.run { s in
                    for cid in cids {
                        if let d = s.openCircleMedia(circleId: cid, sealed: item.sealed) { return d }
                    }
                    return nil
                }
                guard let opened else { continue }
                await MediaStore.shared.storeAsync(item.ref, opened)
                mediaArrived(item.ref)
                MediaFetchBackoff.clear(item.ref)
            }
            // Media-only: `MediaArrivals` re-renders the tiles; the feed list itself is unchanged, so
            // no feed rebuild.
        }
    }

    /// Ingest envelopes fetched via targeted hint GETs — same receive/mark-seen/side-effect
    /// contract as pullMailbox's content path, for a tiny batch.
    private func ingestHintedEnvelopes(_ batch: [(cid: String, key: String, env: Data)]) async {
        guard let engine else { return }
        let results: [(item: (cid: String, key: String, env: Data), outcome: ReceiveOutcome)] = await engine.run { s in
            batch.map { ($0, FeedStore.receiveOutcome(s, circleId: $0.cid, envelope: $0.env)) }
        }
        let ingested = results.filter { $0.outcome.applied }.map(\.item)
        guard self.engine === engine else { return }
        notePushLanded(batch.map(\.key))
        guard !ingested.isEmpty else { return }
        // Marked seen only once the state holding them is on disk, as in `pullMailbox`: a push wake is
        // often killed before the export, and a key marked by then was never fetched again.
        let keys = ingested.map(\.key)
        SharedStore.holdAwaitingPersist(keys)
        let marks: @MainActor (Bool) -> Void = { saved in
            if saved { for k in keys { SharedStore.markSeenPublic(k) } }
            SharedStore.releaseAwaitingPersist(keys)
        }
        if results.contains(where: { $0.outcome == .changed }) {
            HavenPerf.shared.noteInboundChange("hinted")
            persist(then: marks)
        } else if deferredMarkKeys + keys.count > Self.maxDeferredMarkKeys {
            persist(then: marks)
        } else {
            deferredMarkKeys += keys.count
            afterNextPersist(marks)
        }
        bumpActivity()
        for r in results where r.outcome.applied {
            let item = r.item
            invalidateMessagesCache(item.cid)
            invalidateSyncBundle(item.cid)
            if r.outcome == .changed { liveDeliverToMyDevices(1, eventPayload(item.cid, item.env)) }   // repeats: they have it
            scheduleCircleSideEffects(item.cid)
        }
        refresh(); requestMissingMedia()
    }

    /// A push arrived while Haven is open: put its content on screen, then let the banner sound. The
    /// extension has usually fetched it already, so this is a fraction of a second. False when it was not
    /// in within `seconds` (the banner shows anyway).
    @discardableResult
    func landPushedContent(_ hint: SharedPushHint?, inline: Bool, within seconds: TimeInterval) async -> Bool {
        ingestPushInbox()
        syncBecauseOfPush()
        if let hint, let mk = hint.mk, !mk.isEmpty {
            guard circles.contains(where: { $0.id == hint.c }), SharedStore.hasMailbox(hint.c) else { return false }
            return await AlertHold.wait(seconds, every: 0.1) { [weak self] in self?.hasLanded(mk) ?? true }
        }
        if inline { return await AlertHold.wait(seconds, every: 0.1) { [weak self] in self?.pushInboxBusy == 0 } }
        return true
    }

    /// A notification was tapped: get what it announced here, whatever became of it while Haven was away.
    /// Mostly the extension has fetched it and this ends at once. When it could not (a slow link, a sender
    /// whose upload was not done), coming to the front asks for it a single time, and after that only the
    /// ordinary poll did, so what was tapped came many seconds later. Here it is asked for until it is in,
    /// for at most `AlertHold.seconds`. Nothing waits for this: the post is on screen meanwhile.
    func landTapped(_ hint: SharedPushHint?) async {
        guard let hint, let mk = hint.mk, !mk.isEmpty else { return }   // coming to the front syncs anyway
        // Haven was closed: the tap arrives before there is an engine to take anything in.
        let up = await AlertHold.wait(60) { [weak self] in
            guard let self else { return true }
            return self.engine != nil && !self.circles.isEmpty
        }
        guard up else { return }
        if await landPushedContent(hint, inline: false, within: 2) { return }
        await prefetchPush(circleId: hint.c, mailboxKey: mk, mediaRefs: hint.mr ?? [], waitUpTo: AlertHold.seconds)
    }

    /// SLIM background sync for BG-refresh and content-available push wakes: push-inbox drain +
    /// a mailbox-only pull + one upload-queue pass. Deliberately NO Multipeer nudge and NO
    /// hello/roster fan-out — those are foreground work that just cooked the SoC in a pocket wake.
    /// Returns whether anything new arrived so the caller can end the window early on an empty poll
    /// (the common case with zero activity is a quick no-op).
    @discardableResult
    /// `allowMailboxPull`: whether this wake may LIST every circle's mailbox. Push wakes pass `true`
    /// (a banner-only push carries no key, so the LIST is the only way to find what arrived).
    /// BGAppRefresh passes `false` unless it has a known backlog or the 6h safety sweep is due —
    /// listing every circle to discover nothing was the bulk of an idle wake's radio time.
    /// Push HINTS are still fetched in both cases: those are targeted single-key GETs.
    func slimBackgroundSync(allowMailboxPull: Bool = true) async -> Bool {
        guard !HavenNet.httpOffline else { return false }   // HAVEN_NO_NET — see `armMailboxTimer`
        // Re-pin the park at the start of every wake. A concurrent scenePhase blip or an
        // earlier configure that raced us must not leave Multipeer / media timers warm.
        #if os(iOS)
        syncForegroundFromSystem()
        #endif
        ingestPushInbox()
        // Hints: process in THIS task. The general `consumePushHints` spawns fire-and-forget work
        // that can outlive setTaskCompleted / fetchCompletionHandler and keep the process warm
        // after we told iOS we were done — the opposite of a quick no-op wake.
        let hints = SharedPushHints.drain()
        let known = Set(circles.map(\.id))
        let hintedCids = Array(Set(hints.map(\.c)).intersection(known))
        var gotFromHints = 0
        if !hints.isEmpty {
            var fetched: [(cid: String, key: String, env: Data)] = []
            for h in hints.prefix(32) {
                guard known.contains(h.c), let mk = h.mk, !mk.isEmpty else { continue }
                if let data = await SharedStore.fetchMailboxKey(circleId: h.c, key: mk) {
                    fetched.append((cid: h.c, key: mk, env: data))
                }
            }
            if !fetched.isEmpty {
                await ingestHintedEnvelopes(fetched)
                gotFromHints = fetched.count
            }
            // Media: do NOT call requestMedia here. That kicks peer mesh asks + a 5s fast-lane
            // timer that outlives fetchCompletionHandler and holds the process warm for minutes.
            // NSE may already have prefetched sealed blobs into the app group; the rest loads
            // when the user opens the app. Envelope text is enough for the banner.
        }
        guard engine != nil else { return gotFromHints > 0 }
        // History handoff, bounded to leave the rest of the window for the mailbox: a pocketed old
        // phone serves the new one from here — a push wake, a refresh, the safety sweep.
        await HistoryHandoff.shared.tick(budget: 12)
        // One media-backup pass only — drain itself refuses to re-arm while backgrounded. Runs even
        // on a no-LIST wake: finishing an owed upload is exactly why such a wake was requested.
        defer { if let engine { MediaBackupQueue.shared.drainPersisted(engine: engine) } }
        guard allowMailboxPull else { return gotFromHints > 0 }
        // Prefer hinted circles first, then a full sweep so a banner-only push (no mk) still lands.
        let all = circles.map(\.id)
        let ordered = hintedCids + all.filter { !hintedCids.contains($0) }
        let got = await pullMailbox(circleIds: ordered.isEmpty ? all : ordered)
        return got > 0 || gotFromHints > 0
    }

    func pollMailboxNow() {
        guard engine != nil else { return }
        guard !HavenNet.httpOffline else { return }   // HAVEN_NO_NET — see `armMailboxTimer`
        // History handoff: the loop while a transfer is moving; otherwise a bounded step once a
        // minute (a LIST of a tiny account-lane prefix when there is nothing to do), which is what
        // picks up a new request and restarts a transfer that went quiet.
        let tickNow = now()
        switch HistoryHandoffWire.pollStep(isMoving: HistoryHandoff.shared.isMoving,
                                           sinceCheckMs: tickNow >= lastHandoffCheckMs ? tickNow - lastHandoffCheckMs : 0) {
        case .drive:
            HistoryHandoff.shared.startDriver()   // no-op while its loop is already running
        case .check:
            lastHandoffCheckMs = tickNow
            Task { @MainActor in
                if await HistoryHandoff.shared.tick(budget: 20) { HistoryHandoff.shared.startDriver() }
            }
        case .wait:
            break
        }
        // Offline friend invites ride the same cadence: cheap no-op when nothing is pending.
        Task { await FriendInviteStore.shared.tick() }
        // Multi-device self-sync (profile, pins, contacts, read watermarks, circles) syncs the user's
        // OWN devices and changes rarely — running its full LIST+FETCH+merge on every 30s poll was
        // constant idle CPU/radio for no benefit. Throttle to ~2 min (convergence in 2 min instead of
        // 30s is imperceptible); explicit triggers call forceSelfSyncNextPoll to bypass it.
        let nowMs = now()
        if nowMs &- lastSelfSyncMs > 120_000 {
            lastSelfSyncMs = nowMs
            selfSyncAndPull()
        } else {
            Task { @MainActor in await self.pullMailbox(circleIds: self.circles.map { $0.id }) }
        }
    }

    private var lastHandoffCheckMs: UInt64 = 0

    private func selfSyncAndPull() {
        let force = selfSyncForced
        selfSyncForced = false
        Task { @MainActor in
            if await SelfSyncCoordinator.shared.sync(engine: self.engine, force: force) {
                // reloadCircles() — NOT just refresh() — so a circle synced from another of MY devices
                // actually enters the polled list; otherwise its mailbox is never pulled and the linked
                // device shows the circle but none of its posts.
                self.invalidateMessagesCache()   // a merge can add circles, members and events
                // Only a merge that reached the ENGINE owes an engine export (profile, pins, read
                // marks and contacts save in their own stores) — a sibling reading a post was an
                // export on this device every time.
                if SelfSyncCoordinator.shared.lastSyncTouchedEngine { self.persist() }
                await self.reloadCircles(); self.refresh()
                // Pull that circle's history from its relay now (it has structure but no posts yet),
                // and push my own already-posted content up so my other device can pull it too.
                let synced = self.circles.map(\.id)
                self.backfillMailbox(circleIds: synced)
                await self.pullMailbox(circleIds: synced)
            }
        }
        Task { @MainActor in await self.pullMailbox(circleIds: self.circles.map { $0.id }) }
    }

    /// Pull every sealed post/DM waiting in the given circles' relay mailboxes and ingest them.
    /// Returns how many envelopes actually ingested (the BG-refresh slim sync ends its window
    /// early on 0).
    ///
    /// SINGLE-FLIGHT. Keys are marked seen when the ingest BATCH runs (on the engine
    /// actor), but the fetch-time filter reads the seen-set immediately — so two overlapping
    /// pulls fetch the SAME unmarked keys and stack duplicate 200-envelope batches. With many
    /// pollMailboxNow() triggers (timer, push, relay-announce ingest tails) and a big backlog,
    /// polls outran the batches and the engine actor's queue grew without bound: 55 GB and a jetsam
    /// kill in 8 minutes on the relay-hosting Mac, `+7747 next poll` frozen across polls being
    /// the fingerprint. A pull that arrives while one is running coalesces into ONE follow-up
    /// sweep of all circles after the current pass (and its marks) complete.
    @discardableResult
    @MainActor func pullMailbox(circleIds ids: [String]) async -> Int {
        guard !HavenNet.httpOffline else { return 0 }   // HAVEN_NO_NET — see `armMailboxTimer`
        // THE EPOCH MOVED -> re-seal my history under it, so a member who joined or advanced past
        // the old epoch can still read what I already posted. Asked of the engine directly rather
        // than inferred from a roster change: the epoch also advances on periodic rotation and on
        // tree commits carrying no roster change, and those cases stranded peers on content they
        // could never open. Consuming, so it fires once per advance.
        guard let engine else { return 0 }
        let moved = await engine.run { $0.takeEpochMovedCircles() }
        guard self.engine === engine else { return 0 }
        if !moved.isEmpty {
            let now = Date()
            if now.timeIntervalSince(lastEpochReseal) > 30 {
                lastEpochReseal = now
                // Scoped: only the circles whose epoch moved (96s per trigger when it was all of them).
                backfillMailbox(circleIds: moved)
            }
        }
        guard ids.contains(where: { SharedStore.hasMailbox($0) }) else { return 0 }
        if pullMailboxInFlight {
            pullMailboxQueued = true
            return 0
        }
        pullMailboxInFlight = true
        defer {
            pullMailboxInFlight = false
            if pullMailboxQueued {
                pullMailboxQueued = false
                Task { @MainActor in
                    await self.pullMailbox(circleIds: self.circles.map { $0.id })
                }
            }
        }
        // The circle on screen FIRST, ingested and painted on its own, then everything else. One
        // monolithic pass made the visible feed wait for every DM/circle × relay (and every dead
        // relay's timeouts) before a single envelope was ingested. Still ONE single-flight pull:
        // the phases run back to back inside it, never overlapping.
        let passStart = Date()
        defer { QaLaunch.once("first_mailbox_pass", Int(Date().timeIntervalSince(passStart) * 1000)); QaLaunch.mark("first_mailbox_pass_done") }
        //
        // Each relay's share is ingested as it arrives, one after another, and a relay that is away holds up neither
        // the others' posts nor the other circles.
        let line = SerialLine(), total = PullTotal()
        mailboxTaken = 0
        if backlogPasses == 0 { syncSelfSent = [:] }
        await SharedStore.pollMailbox(circleIds: LaunchOrder.mailboxPhases(ids, active: activeCircleId).flatMap { $0 }) { msgs in
            await line.run {
                guard self.engine === engine else { return }
                QaLaunch.ingested(circles: Set(msgs.filter { !$0.1.contains("/__") }.map(\.0)))
                total.n += await self.ingestMailboxBatch(msgs, engine: engine)
            }
        }
        // More is waiting than one pass takes: go on at once while someone is looking. A friend who had been away for a
        // few days, or a new one, got 200 files, waited 45 seconds, and got the next 200.
        if !SharedStore.catchingUpPauses,
           MailboxIngest.goesOn(taken: mailboxTaken, backlog: SharedStore.anyOutstandingBacklog(), open: appIsForeground,
                                hosting: RelayHost.shared.serving, hot: ThermalPolicy.isSeriousOrWorse, passes: backlogPasses) {
            backlogPasses += 1
            pullMailboxQueued = true
        } else {
            backlogPasses = 0
        }
        return total.n
    }
    @MainActor private final class PullTotal { var n = 0 }
    /// Passes in a row that followed the one before without a pause.
    private var backlogPasses = 0
    /// Files this pass took in for the first time, opened or still waiting for their key.
    private var mailboxTaken = 0
    /// Silent pushes to my other devices, per circle: counted over all shares of a pass and the passes that follow it.
    private var syncSelfSent: [String: Int] = [:]

    /// The ingest half of one `pullMailbox` phase: route hellos / relay announces, receive() the
    /// content off-main, re-open circles a new key unlocked, paint, save, THEN mark seen.
    @MainActor private func ingestMailboxBatch(_ msgs: [(String, String, Data)], engine: Engine) async -> Int {
        let me = myNodeHex.lowercased()
        // Control plane first: HELLOs, durable relay announces (__relay__), key commits / rosters,
        // then content. LIST order is a filesystem walk — without this sort a linked host buffers
        // hundreds of events before the commit that opens them.
        var helloIngested = false
        var relayIngested = false
        func controlRank(_ key: String, _ data: Data) -> Int {
            if key.contains("/__hello__/") { return 0 }
            if key.contains("/__relay__/") { return 1 }
            switch data.first {
            case 0x03, 0x04: return 2   // key commit / device roster
            default: return 3
            }
        }
        let sorted = msgs.sorted { a, b in
            controlRank(a.1, a.2) < controlRank(b.1, b.2)
        }
        // Claim ONLY hellos addressed to one of MY ids: my account hex (the canonical slot) or my
        // CURRENT transport device id (transition senders addressed per dial target). A hello
        // addressed to any OTHER id — another member, a sibling device, a STALE id of mine — is
        // not ours to touch. The old `else { markSeen }` consumed those slots forever on whichever
        // device polled first, which is exactly how circle invites vanished; leave them for their
        // owners (or the relay TTL). pollMailbox already skips fetching them — this is the
        // belt-and-suspenders for envelopes that arrived through an older fetch path.
        var myIds: Set<String> = [me]
        let tdev = transportNodeHex.lowercased()
        if !tdev.isEmpty { myIds.insert(tdev) }
        let mdev = myDeviceNodeHex.lowercased()
        if !mdev.isEmpty { myIds.insert(mdev) }
        var heldHelloCircles = Set<String>()
        for (cid, key, data) in sorted where key.contains("/__hello__/") {
            let parts = key.split(separator: "/").map(String.init)
            var toShort = "?", fromShort = "?"
            if let i = parts.firstIndex(of: "__hello__"), parts.count > i + 1 {
                let to = parts[i + 1].lowercased()
                toShort = String(to.prefix(8))
                if parts.count > i + 2 { fromShort = String(parts[i + 2].prefix(8)) }
                guard myIds.contains(to) else {
                    // The claim decision, visible: this slot belongs to another id — untouched.
                    HavenLog.net("hello claim SKIPPED (addressed to \(toShort), not me) from=\(fromShort) circle=\(cid.prefix(12))")
                    continue
                }
            }
            let old = LostHistory.isOldHello(key)
            let outcome = await handleHello(data, viaNearby: false, senderDevice: nil, old: old)
            // Mark seen ONLY when the hello was applied or deliberately dropped. A HELD hello
            // (approval gate, verification hold, engine hiccup) keeps its mailbox slot so the
            // next poll retries — marking it here is how a circle grant riding a hello from a
            // not-yet-approved contact evaporated forever (E2E stub / hosting-Mac symptom).
            // One read again after a loss is not held: whatever it asks was answered before the loss.
            if outcome.consumed || (old && !outcome.why.hasPrefix("engine-")) {
                SharedStore.markSeenPublic(key)
                helloIngested = true
            } else {
                heldHelloCircles.insert(cid)
            }
            HavenLog.net("hello claim \(outcome.consumed ? "CONSUMED" : "HELD") (\(outcome.why)) from=\(fromShort) to=\(toShort) circle=\(cid.prefix(12))")
        }
        // A held hello stays unclaimed, but the HTTP delta-LIST digest was already committed at
        // fetch time — a 204 next poll would hide the slot and stall the retry. Re-list in full.
        for cid in heldHelloCircles { SharedStore.invalidateMailboxListDigests(circleId: cid) }
        // Durable frame-19: friends who can't iroh-dial the host still learn the relay + public
        // media URL from the mailbox ("no available relays" while the owner sees them all on).
        for (_, key, data) in sorted where key.contains("/__relay__/") {
            await handleRelayNode(data)
            SharedStore.markSeenPublic(key)
            relayIngested = true
        }
        retryParkedRelayAnnounces()   // a key may have landed in this pass (hello / event above)
        // `/__live__/` keys are call frames claimed by the in-call 2s poll — never content. An
        // unclaimed one (another device's lane, or a call long over) fed to receive() fails every
        // single poll forever; keep them out of the batch entirely.
        let content = sorted.filter {
            !$0.1.contains("/__hello__/") && !$0.1.contains("/__relay__/") && !$0.1.contains("/__live__/")
        }
        // receive() does real crypto per envelope; a backlog drain used to run the whole loop on
        // the main actor and freeze the UI for the duration. Ingest the batch off-main, then hop
        // back once with the circles that changed. Keep the NEW envelopes so we can fan them out
        // to my other linked devices (handleEvent already does this for live/iroh delivery — mailbox
        // was the hole: a friend's post landed on whichever of my devices polled first and never
        // reached the rest when their mailbox auth/relay set differed).
        let batch: (ingested: [(circleId: String, envelope: Data)],
                    controlKeys: [String: [String]],
                    unlockedCircles: Set<String>,
                    processedKeys: [String],
                    realChanged: [(circleId: String, envelope: Data)]) = await Task.detached(priority: .utility) {
            // SLICED, with real suspension points between engine holds. One monolithic
            // engine pass re-acquired the (barging, unfair) engine mutex back-to-back
            // for the whole backlog, so any main-thread social.* touch during the drain —
            // a view body's roster read, a scroll's cache miss — parked main for the
            // ENTIRE drain. That is the "freezes for a few seconds right after
            // foregrounding, then silky" report, and the background scene-create
            // 0x8BADF00D at 2 AM is the same park crossing the 30s watchdog during an
            // overnight push drain. Six envelopes per hold + a few ms of air lets a
            // parked main thread win the lock within one slice.
            var changed: [(String, Data)] = []
            var controlKeys: [String: [String]] = [:]
            var unlocked = Set<String>()
            var processed: [String] = []
            var realChanged: [(String, Data)] = []
            var sliceStart = 0
            while sliceStart < content.count {
                let slice = Array(content[sliceStart..<min(sliceStart + 6, content.count)])
                if sliceStart > 0 { try? await Task.sleep(nanoseconds: 3_000_000) }
                sliceStart += 6
                let part: ([(String, Data)], [String: [String]], Set<String>, [String], [(String, Data)])
                part = await engine.run { s in
                var outcomes: [((String, Data), ReceiveOutcome)] = []
                var changed: [(String, Data)] = []
                var controlKeys: [String: [String]] = [:]
                var unlocked = Set<String>()
                var processed: [String] = []
                for (cid, key, env) in slice {
                    let outcome = FeedStore.receiveOutcome(s, circleId: cid, envelope: env)
                    let applied = outcome.applied
                    outcomes.append(((cid, env), outcome))
                    // Every processed envelope is marked seen — `false` means "duplicate" or
                    // "buffered until its key/roster arrives" and the pending buffer is durable,
                    // so the mailbox copy is redundant either way (marking only on `true` melted
                    // the Mac: honest no-op duplicates re-fetched forever). BUT the marks are
                    // COLLECTED here and written only AFTER persist() lands the engine state:
                    // marking inside this loop put the seen-save (2s debounce, independent file)
                    // AHEAD of the engine save, and a process kill in that gap burned the batch —
                    // keys durably seen, events (including friends' KEY COMMITS) never in the
                    // engine. A day of storm-kills did exactly that fleet-wide: pushes flowed,
                    // every layer of content underneath went dark.
                    processed.append(key)
                    if applied {
                        changed.append((cid, env))
                        // Key commit (0x03) or roster (0x04) that actually changed state — peer keys
                        // may now open events that were previously marked seen while unopenable.
                        if let tag = env.first, tag == 0x03 || tag == 0x04 {
                            controlKeys[cid, default: []].append(key)
                            if tag == 0x03 { unlocked.insert(cid) }
                        }
                    }
                }
                return (changed, controlKeys, unlocked, processed, MailboxIngest.fanOut(outcomes))
                }
                realChanged += part.4
                changed += part.0
                for (k, v) in part.1 { controlKeys[k, default: []] += v }
                unlocked.formUnion(part.2)
                processed += part.3
            }
            return (changed, controlKeys, unlocked, processed, realChanged)
        }.value
        guard self.engine === engine else { return 0 }
        let ingested = batch.ingested
        // After a NEW key commit lands, re-queue that circle's mailbox content (except the control
        // keys we just applied). Older builds / mark-at-fetch races left epoch events "seen" with
        // no peer_epoch_keys — classic linked-Mac-host symptom: iPhone has mom's DMs, Mac store
        // holds hundreds of sealed blobs, feed stays empty.
        if !batch.unlockedCircles.isEmpty {
            // DAMPER: one seen-wipe per circle per 10 minutes, no matter what receive() reports.
            // The 16.8 GB Mac storm was this block firing on EVERY poll: competing key commits
            // flip-flopped the engine's epoch slot (fixed in core by deterministic convergence),
            // each flip reported "changed", and each report wiped the circle's seen-set — so every
            // poll re-fetched and re-ingested the whole mailbox, fanning out pushes per envelope.
            // The core fix ends the flip; this throttle guarantees no future "changed" bug can
            // escalate a poll loop into an unbounded re-ingest storm again. A genuinely-new commit
            // still re-opens immediately (its circle won't have wiped recently).
            let nowMs = now()
            var reopened = 0
            for cid in batch.unlockedCircles {
                if let last = lastSeenWipeMs[cid], nowMs &- last < 21_600_000 { continue }
                // NEVER wipe mid-drain: the wipe's purpose (re-open events marked seen while
                // unopenable) is served just as well AFTER the current backlog finishes, and
                // wiping while thousands of keys are still deferred resets the drain to zero —
                // the wipe cadence beat the ~30-minute drain time and the backlog never shrank
                // (the 351/352 "deferred frozen at ~8k" treadmill). Park the request; the
                // post-drain check below performs it once the circle's backlog reaches zero.
                guard SharedStore.readyForReopen(cid) else {
                    pendingReopenCircles.insert(cid)
                    continue
                }
                lastSeenWipeMs[cid] = nowMs
                reopened += 1
                SharedStore.forgetSeenPrefix("haven/mailbox/\(cid)/")
                // The relay's key SET didn't change, so its LIST digest didn't either — drop ours
                // or the next poll 204s and the re-queued keys never re-GET.
                SharedStore.invalidateMailboxListDigests(circleId: cid)
                for k in batch.controlKeys[cid] ?? [] { SharedStore.markSeenPublic(k) }
            }
            if reopened > 0 {
                HavenLog.relay("mailbox: re-open \(reopened) circle(s) after key commit")
            }
        }
        // Parked re-opens: perform each one exactly when its circle's drain completes. Runs every
        // pass because the completing poll is usually a later one than the pass that parked it.
        if !pendingReopenCircles.isEmpty {
            let nowMs = now()
            for cid in pendingReopenCircles where SharedStore.readyForReopen(cid) {
                pendingReopenCircles.remove(cid)
                if let last = lastSeenWipeMs[cid], nowMs &- last < 21_600_000 { continue }
                lastSeenWipeMs[cid] = nowMs
                SharedStore.forgetSeenPrefix("haven/mailbox/\(cid)/")
                SharedStore.invalidateMailboxListDigests(circleId: cid)
                HavenLog.relay("mailbox: parked re-open of \(cid.prefix(12)) after drain")
            }
        }
        // Paint BEFORE the export: the feed read and the whole-engine export share the engine, and
        // queuing the export first made every newly-arrived post wait out a full state
        // serialization before it could appear. (Cache invalidation first, so the paint and the DM
        // read model see the new envelopes.)
        for cid in Set(ingested.map(\.circleId)) { invalidateMessagesCache(cid); invalidateSyncBundle(cid) }
        if !ingested.isEmpty || !batch.unlockedCircles.isEmpty { refresh() }
        // Persist whenever we ran ANY receive: an envelope that only BUFFERED (event arrived before
        // its key commit / the sender's roster) mutated the now-durable pending_epoch buffer — if we
        // don't save the engine state here, a kill before the key arrives loses the buffered event.
        //
        // Seen-marks STRICTLY AFTER the engine state that contains their events is on disk. Kill
        // before persist(): nothing marked, everything re-fetched, receive() is idempotent. Kill
        // after persist() before marks: events safe, keys re-fetched once and marked as duplicates.
        // Either way nothing is ever both "seen" and absent from the engine — the invariant whose
        // violation blacked out all content while pushes kept arriving.
        //
        // The export is the DEBOUNCED one (a burst of passes shares it). Until it lands the keys are
        // held in-process as "ingested, awaiting persist" so the next poll does not re-fetch them;
        // that hold is memory only, so a kill still re-fetches exactly as before.
        //
        // A pass that ran no receive() — a 204, a hello (handleHello saves what it changes itself),
        // a relay announce — has nothing to save: persisting after it was an export per idle poll.
        let processed = batch.processedKeys
        #if DEBUG
        for (cid, env) in ingested {
            HavenPerf.shared.noteApplied("mailbox c=\(cid.prefix(10)) tag=\(env.first.map { String(format: "%02x", $0) } ?? "--") of \(processed.count) processed")
        }
        if ingested.isEmpty, !processed.isEmpty {
            HavenPerf.shared.noteApplied("mailbox NONE applied of \(processed.count): \(processed.prefix(2).map { String($0.suffix(40)) })")
        }
        #endif
        //
        // A pass where NOTHING applied (duplicates — a sibling or a hello reply re-uploading history
        // under fresh keys — or events only buffered until their key/roster lands) does not ask for
        // an export of its own: its marks ride the next one that happens anyway (new content, the
        // background flush, teardown). Until then the keys are held in memory, so a kill re-fetches
        // them — the invariant is the same, only the forced export per idle poll is gone.
        //
        // Only marks this pass OWES count: a relay host re-offers up to 48 already-seen control keys
        // every poll, and counting those toward `maxDeferredMarkKeys` forced an export every couple
        // of idle polls for marks that were already on disk (MailboxIngest.marksOwed).
        if !batch.realChanged.isEmpty || !batch.unlockedCircles.isEmpty {
            HavenPerf.shared.noteInboundChange("mailbox changed=\(batch.realChanged.count) unlocked=\(batch.unlockedCircles.count)")
        }
        let owed = MailboxIngest.marksOwed(processed, durablySeen: SharedStore.isDurablySeen)
        mailboxTaken += owed.count
        if !owed.isEmpty {
            SharedStore.holdAwaitingPersist(owed)
            let marks: @MainActor (Bool) -> Void = { saved in
                if saved { for k in owed { SharedStore.markSeenPublic(k) } }
                SharedStore.releaseAwaitingPersist(owed)
            }
            // Bounded: past `maxDeferredMarkKeys` deferred keys the pass asks for the export after
            // all, so a kill that skips the background flush re-fetches at most that many.
            // (Roster repeats count as applied for everything else, but owe no export.)
            if MailboxIngest.owesExport(changed: !batch.realChanged.isEmpty,
                                        unlockedCircle: !batch.unlockedCircles.isEmpty,
                                        deferred: deferredMarkKeys, owed: owed.count,
                                        cap: Self.maxDeferredMarkKeys) {
                persist(then: marks)
            } else {
                deferredMarkKeys += owed.count
                afterNextPersist(marks)
            }
        }
        if helloIngested { refresh(); syncWithContacts() }
        if relayIngested { objectWillChange.send() }   // Storage / circle relay chips re-read the store
        // (A key-commit-only pass already refreshed above, so a recovering linked host paints newly
        // unlocked history as the next poll drains re-queued events.)
        guard !ingested.isEmpty else { return 0 }
        bumpActivity()   // a message arrived → keep sync tight while the conversation is live
        // (Stale feed reads were dropped above, before the paint — a cold messages() per envelope
        // was the beachball: N × feed() on main while utility workers still held the engine mutex.)
        // Batch fan-out: one Task for many envelopes (same shape as own-device catch-up).
        //
        // Fan-out and pushes carry only envelopes that CHANGED this engine. A roster repeat (every
        // hello reply resends one; the relay host also re-offers up to 48 already-seen control keys
        // per poll by design) is `quietRoster`: my other devices already hold it, and pushing it
        // made a relay-hosting stub fire 200–500 silent /notify pushes a minute, forever.
        let fanOut = batch.realChanged   // MailboxIngest.fanOut of this pass's outcomes
        liveDeliverManyToMyDevices(1, fanOut.map { eventPayload($0.circleId, $0.envelope) })
        // Multipeer siblings that share no good internet path still need a hop — sealed, so only
        // members (and my other devices with the seed) open it.
        for item in fanOut {
            nearbyBroadcast(1, eventPayload(item.circleId, item.envelope), class: .bulk)
        }
        // APNs silent self-sync for LINKED devices. Own-authored events already call syncSelf in
        // broadcastEvent; mailbox ingest was the hole: host Mac polled the friend's DM first and
        // liveDelivered over iroh, but a sleeping/cellular iPhone that missed iroh never got a
        // push with the inline event — so Mac showed the DM and iPhone stayed empty until a
        // successful HTTP mailbox poll (often blocked by free-CF DNS flaps).
        // CAPPED at the newest 3 per circle per pass: a catch-up burst (or any re-ingest bug) used
        // to fire one APNs push PER envelope — the Mac storm pushed dozens a second at the iPhone
        // (heat + battery). The push's job is waking the device and painting the newest message;
        // the woken device drains the rest from the mailbox itself.
        for item in fanOut.reversed() where syncSelfSent[item.circleId, default: 0] < 3 {
            syncSelfSent[item.circleId, default: 0] += 1
            PushManager.shared.syncSelf(event: item.envelope.base64EncodedString())
        }
        for item in ingested {
            // Coalesced: one off-main feed read per circle, not notifyNewest→messages() per env.
            // DM media fetch runs inside runCircleSideEffects after the cache is warm (do NOT call
            // requestMissingDMMedia here — that would cold-call feed() on main right after invalidate).
            scheduleCircleSideEffects(item.circleId)
        }
        requestMissingMedia()   // (the paint already ran, ahead of the state export)
        return ingested.count
    }

    /// Fetch media the NEWEST messages in a DM circle reference and we don't hold.
    ///
    /// Bounded hard, because this runs off an ingest and a peer decides when that happens: newest
    /// messages only, a handful of refs, and `requestMedia` no-ops for anything already held. It
    /// deliberately does not walk the whole conversation — history fills in when you open the thread.
    @MainActor func requestMissingDMMedia(_ circleId: String) {
        let recent = messages(in: circleId).sorted { $0.createdAt > $1.createdAt }.prefix(8)
        var budget = 4
        let dataSaver = SettingsStore.shared.dataSaverActive
        for item in recent {
            // Companions FIRST. A preview/thumb/poster is named only inside its marker and never
            // listed in `item.media`, so walking the media alone never asked for one: a DM sent over
            // a satellite link — whose preview is the ONLY blob its sender uploads — arrived with its
            // preview on the relay and nothing requesting it (e2e `satellite preview blob [dm]`).
            let content = dataSaver
                ? MediaVariants.dataSaverPrefetchRefs(item.media)
                : MediaVariants.withoutOriginals(item.media).filter { !MediaStore.isSynthetic($0) }
            var candidates = MediaVariants.prefetchCompanions(in: item.media)
            for r in content where !candidates.contains(r) { candidates.append(r) }
            for ref in candidates where !MediaStore.shared.has(ref) {
                guard budget > 0 else { return }
                budget -= 1
                requestMedia(ref, circleId: circleId)
            }
        }
    }

    /// Drain events that arrived inline in a push (stashed by the NSE) and ingest them — silent
    /// sync with no mailbox round-trip. We don't carry the circle id in cleartext, so we try each
    /// circle until one opens the envelope (a wrong circle just ignores it).
    ///
    /// Mirrors `pullMailbox`'s post-ingest work: DM badges, DM media fetch, and live fan-out to the
    /// user's other devices. The old path only bumped the *feed* unseen counter and scanned the
    /// active circle's feed for missing media — so a DM that arrived inline as a push notified
    /// every device, landed on the one that opened the envelope, and left siblings with a banner
    /// and an empty thread (and never asked the mailbox for the attached photo).
    private var pushInboxBusy = 0   // batches still being opened
    func ingestPushInbox() {
        guard let engine else { return }
        adoptPushMediaScratch()   // NSE-prefetched sealed media → open + store before the feed renders
        let envs = SharedInbox.drain() + SharedPushEnvelopeScratch.drain()
        guard !envs.isEmpty else { return }
        let ids = circles.map { $0.id }
        // Trying every circle per envelope multiplies the receive() crypto — run the whole batch
        // off-main and apply the result in one main-actor hop (same shape as pullMailbox).
        pushInboxBusy += 1
        Task { @MainActor [weak self] in
            defer { self?.pushInboxBusy -= 1 }
            let ingestedFinal: [(circleId: String, envelope: Data)] = await engine.run { s in
                var ingested: [(circleId: String, envelope: Data)] = []
                for env in envs {
                    for cid in ids where (try? s.receive(circleId: cid, envelope: env)) == true {
                        ingested.append((cid, env)); break
                    }
                }
                return ingested
            }
            let failedOpen = ingestedFinal.isEmpty && !envs.isEmpty
            guard let self, self.engine === engine else { return }
            if failedOpen {
                // Banner fired but every inline envelope failed to open (wrong circle state,
                // missing epoch, seedless lag). Do NOT drop the only recovery path — always
                // pull the mailbox so posts/stories/DMs still land.
                HavenLog.sync("push inbox: \(envs.count) env(s) failed to open — polling mailbox")
                self.syncBecauseOfPush()
                return
            }
            guard !ingestedFinal.isEmpty else { return }
            self.notePushLanded(ingestedFinal.map { SharedStore.mailboxKeyHint(circleId: $0.circleId, env: $0.envelope) })
            for (cid, env) in ingestedFinal {
                self.invalidateMessagesCache(cid)
                self.invalidateSyncBundle(cid)
                self.scheduleCircleSideEffects(cid)  // notify + badge + DM media (off-main feed)
                // Fan out to my other online devices — same contract as handleEvent. The push
                // worker delivers to every device token, but the *event body* only rides the
                // push when it fits under ~3900 bytes; larger DMs notify every device and only
                // inline on none of them. Live-delivering the sealed envelope we just opened
                // is what makes "I got the banner on my phone AND my Mac shows the message"
                // true when both are awake. Mailbox poll still covers the asleep case.
                self.liveDeliverToMyDevices(1, self.eventPayload(cid, env))
            }
            self.persist(); self.refresh(); self.requestMissingMedia()
            // Also pull the mailbox — the push may have been one of several, and siblings that
            // only got a banner (no inline body) still need the store-and-forward path.
            self.pollMailboxNow()
        }
    }

    // Length-prefixed field helpers ([u16 LE len][bytes]).
    private func lpAppend(_ d: inout Data, _ field: Data) {
        let n = UInt16(field.count)
        d.append(UInt8(n & 0xff)); d.append(UInt8(n >> 8)); d.append(field)
    }
    private func lpRead(_ d: Data, _ off: inout Int) -> Data? {
        guard d.count >= off + 2 else { return nil }
        let s = d.startIndex
        let n = Int(UInt16(d[s + off]) | UInt16(d[s + off + 1]) << 8)
        off += 2
        guard d.count >= off + n else { return nil }
        let field = d.subdata(in: (s + off)..<(s + off + n))
        off += n
        return field
    }

    private func frame(_ type: UInt8, _ payload: Data) -> Data {
        var f = Data([type]); f.append(payload); return f
    }
    private func sendIroh(_ type: UInt8, _ payload: Data, to nodeHex: String) {
        guard let node else { return }
        let f = frame(type, payload)
        // Option 1 transport edge: callers pass an ACCOUNT id (so all the social/allow logic stays on
        // account ids); here we expand to that account's authorized DEVICE ids (or the account id itself
        // for a pre-multidevice peer) and deliver to each, so the post reaches whichever device is online.
        //
        // The expansion comes from the read model (the sync pass keeps it fresh); a miss reads the
        // engine on its actor and feeds the cache. This fires dozens of times per sync burst, and it
        // used to take the engine mutex on main per send (stall detector, 2026-09-01: 0.98s parked in
        // `sendIroh → deviceNodeIdsFor → Mutex::lock`). (Per-send logging stays removed: building
        // those strings on every send was itself measurable churn during sync.)
        let engine = self.engine
        let cached = deviceIdsCache[nodeHex.lowercased()]
        let hints = deviceHints(for: nodeHex)   // typed mirror — O(1), no lock
        Task.detached(priority: .userInitiated) { [weak self] in
            var targets: [String]
            if let cached { targets = cached }
            else if let engine {
                targets = await engine.run { $0.deviceNodeIdsFor(accountHex: nodeHex) }
                let learned = targets
                await MainActor.run { [weak self] in self?.adoptDeviceIds([nodeHex.lowercased(): learned]) }
            }
            else { targets = [nodeHex] }
            // Best-first, and without the dead account id when invite hints exist (`DialOrder`).
            targets = DialOrder.targets(account: nodeHex, resolved: targets, hints: hints)
            // Every target CONCURRENTLY. Serially, a new friend's dead account id (which never
            // resolves under per-device transport) sat first and burned a ~30s connect timeout —
            // and then its 2-min dial gate — before the invite-hint device id that actually
            // answers was even tried. Each target is a distinct device, so each still gets the frame.
            let results: [String?] = await withTaskGroup(of: String?.self) { group in
                for t in targets {
                    group.addTask {
                        do { try await node.sendToNode(nodeIdHex: t, payload: f); return nil }
                        catch { return error.localizedDescription }
                    }
                }
                var acc: [String?] = []
                for await r in group { acc.append(r) }
                return acc
            }
            let anyOk = results.contains { $0 == nil }
            let lastErr: String? = results.compactMap { $0 }.last
            // ONLY WRITE ON CHANGE. @Published fires objectWillChange on EVERY assignment — even
            // nil over nil — and this runs on every iroh send: hellos, call frames, event fan-out.
            // Each write invalidated every view observing FeedStore, which is every PostCard on
            // screen, so ordinary network traffic was driving whole-feed SwiftUI invalidation.
            //
            // It fits the profile exactly: the main thread was 84% framework (AttributeGraph
            // propagate_dirty / UpdateStack::update / CA commits) with only 16% of samples containing
            // ANY Haven frame — the signature of something dirtying the graph rather than one slow
            // function.
            let v: String? = anyOk ? nil : lastErr
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.lastSendError != v { self.lastSendError = v }
            }
        }
    }
    /// My OWN other devices' transport ids — the live-delivery fan-out set (D16 Phase 4b).
    /// Excludes this device (dialing our own id loops iroh's path discovery unboundedly — the
    /// self-connect leak) and the account id (a contact handle that resolves to NO endpoint under
    /// per-device transport seeds, so dialing it is a guaranteed ~30s timeout, not a sibling).
    /// Invite/device hints for MY account are included too: until self-sync merges the signed
    /// own-roster, a freshly-linked sibling is otherwise invisible to fan-out and never gets
    /// contact events that only this device received.
    private func myOtherDeviceTargets() -> [String] {
        guard engine != nil else { return [] }
        return myOtherDeviceTargets(ownDeviceIds: cachedDeviceIds(myNodeHex))
    }
    /// The engine-free half: filter an already-read own-roster device list (+ invite hints) down to
    /// the fan-out set. The sync pass and the live-deliver lanes read the roster off-main and pass it in.
    private func myOtherDeviceTargets(ownDeviceIds: [String]) -> [String] {
        let mineAcct = myNodeHex.lowercased()
        return Self.otherDeviceTargets(ownDeviceIds: ownDeviceIds, hints: deviceHints(for: mineAcct),
                                       mineAcct: mineAcct, mineDev: myDeviceNodeHex.lowercased())
    }
    nonisolated private static func otherDeviceTargets(ownDeviceIds: [String], hints: [String], mineAcct: String, mineDev: String) -> [String] {
        var out = [String]()
        var seen = Set<String>()
        func add(_ h: String) {
            let l = h.lowercased()
            guard l.count == 64, l != mineAcct, l != mineDev, seen.insert(l).inserted else { return }
            out.append(l)
        }
        for d in ownDeviceIds { add(d) }
        for h in hints { add(h) }
        return out
    }

    /// Push a frame straight to my own other devices while they're online (see `haven_net::livedelivery`).
    /// Best-effort by contract: a sibling that's asleep is the EXPECTED case, not an error — so this
    /// never touches `lastSendError` (that surfaces "we couldn't reach your contact", which this isn't)
    /// and the caller's durable mailbox path always runs regardless of what happens here.
    private func liveDeliverToMyDevices(_ type: UInt8, _ payload: Data) {
        liveDeliverManyToMyDevices(type, [payload])
    }

    /// Batched [`liveDeliverToMyDevices`] — one Task for MANY frames rather than one per frame.
    /// A catch-up sweep hands over dozens of envelopes at once; spawning a Task each would be a
    /// needless pile of concurrent sends to the same few devices.
    private func liveDeliverManyToMyDevices(_ type: UInt8, _ payloads: [Data]) {
        guard !payloads.isEmpty, let node, engine != nil else { return }
        let frames = payloads.map { frame(type, $0) }
        let mineAcct = myNodeHex.lowercased()
        let mineDev = myDeviceNodeHex.lowercased()
        let hints = deviceHints(for: mineAcct)
        // The own roster comes from the read model (stall detector, 2026-09-01: 0.49s parked in
        // `askForMedia → liveDeliverToMyDevices → myOtherDeviceTargets → Mutex::lock` when it was
        // an engine read here).
        let targets = Self.otherDeviceTargets(ownDeviceIds: cachedDeviceIds(mineAcct), hints: hints, mineAcct: mineAcct, mineDev: mineDev)
        guard !targets.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            for t in targets {
                for f in frames { try? await node.sendToNode(nodeIdHex: t, payload: f) }
            }
        }
    }

    /// Multipeer fan-out with rate class. Control = hello/announce/signals; bulk = history/media.
    private func nearbyBroadcast(_ type: UInt8, _ payload: Data, class sendClass: NearbyTransport.SendClass = .control) {
        // Large frames (media chunks / fat envelopes) are bulk by default if caller left default.
        let cls: NearbyTransport.SendClass = {
            if sendClass != .control { return sendClass }
            // Heuristic: frames > 2 KB are bulk even if tagged control (defensive).
            if payload.count > 2048 { return .bulk }
            // Explicit bulk types: event history (1) can be large; media (5) always bulk.
            if type == 5 { return .bulk }
            return sendClass
        }()
        nearby?.broadcast(frame(type, payload), class: cls)
    }

    /// `senderDevice` = the AUTHENTICATED transport id the frame arrived from (nil for nearby /
    /// relay-unwrapped frames). A direct HELLO teaches us a dialable device id for its account —
    /// the reply-path bootstrap (an invitee holds no invite hints for the initiator).
    private func handleInbound(_ data: Data, viaNearby: Bool, senderDevice: String? = nil) {
        guard let type = data.first else { return }
        if let senderDevice { teachRelayInterfacesOnContact(senderDevice) }
        // Publish ONLY on the actual false→true transition. `@Published` fires objectWillChange even
        // when the value is unchanged, and this runs on EVERY inbound frame (every hello, every media
        // chunk). Setting `= true` unconditionally re-rendered the ENTIRE UI observing FeedStore per
        // frame — during a media transfer or a post-background reconnection burst that's hundreds of
        // whole-UI re-renders/sec: the app-wide scroll jank + device heat. The guard makes it publish
        // once per transition instead of once per packet.
        if viaNearby { if !nearbyActive { nearbyActive = true } }
        else { if !internetActive { internetActive = true } }
        let payload = Data(data.dropFirst())
        // Call-signaling frames are SEALED + SIGNED to us (audit R1). Open + verify BEFORE anything
        // else: reject any frame we can't decrypt or whose signature doesn't verify (a relay-forged,
        // relay-rewritten, or replayed-as-another-type frame all fail here), and reject one whose
        // proven sender doesn't match the self-declared `from` prefix the call handlers key on. This
        // runs identically for direct and frame-9-relayed frames — authentication is the signature,
        // not the transport id the relay path lacks. Only after this do we have a PROVEN sender hex to
        // block-check and to hand (as unchanged plaintext) to CallManager.
        // 30 (handled-elsewhere) rides the same sealed+signed path: it can silence a ringing device,
        // so it must be no more forgeable than an invite or a hangup.
        // 31/32 (media wanted / media back) ride the same sealed+signed path: one asks an author to
        // re-upload, the other triggers a notification and a fetch, so neither may be forgeable.
        let callFrameTypes: Set<UInt8> = [10, 11, 12, 16, 17, 18, 21, 22, 30, 31, 32]
        if callFrameTypes.contains(type) {
            // Every rejection below is silent by design — a forged frame shouldn't announce itself.
            // But that also means a LEGITIMATE frame dropped by one of these guards is invisible, and
            // "the callee answers, the caller sits on Calling forever" is exactly what that looks
            // like: the accept (11) is dropped here and nothing, anywhere, records that it arrived.
            // Log which guard fired. The frame is already authenticated-or-not by this point, so the
            // log leaks nothing an attacker doesn't already know they sent.
            //
            // The unseal + roster resolution are ENGINE calls; frames 30/31/32 ride this path and
            // burst during media sweeps, and opening each on the main actor parked the UI on the
            // engine mutex for as long as any storm held it (beachball sample, b349). The crypto
            // runs on the engine actor, then back to the main actor to dispatch. Consecutive frames
            // enqueue in arrival order; the rare cross-frame reorder this could allow is harmless
            // to the handlers (SDP/ICE tolerate it, invite/accept/hangup key on call ids).
            guard let engine else {
                HavenLog.call("call frame type=\(type) DROPPED — no engine")
                return
            }
            Task { [weak self] in
                guard let self else { return }
                struct OpenedFrame {
                    let plaintext: Data
                    let verified: String
                    let resolved: String?
                    let transportAcct: String?
                }
                let opened: OpenedFrame? = await engine.run { social in
                    guard let o = social.openCallFrame(frameType: type, blob: payload) else {
                        // "seal/signature did not verify" collapsed two opposite causes into one
                        // line. Ask which: a decrypt failure means the frame wasn't sealed to a key
                        // we hold, while a signature failure means it WAS addressed to us and the
                        // signature is checked against the wrong id of ours. Diagnostics only.
                        let why = social.diagnoseCallFrame(frameType: type, blob: payload)
                        HavenLog.call("call frame type=\(type) DROPPED — \(why)")
                        return nil
                    }
                    let verified = o.senderHex.lowercased()
                    return OpenedFrame(
                        plaintext: Data(o.data),
                        verified: verified,
                        // The signer's ACCOUNT. A SEEDLESS sender (S4, D9) signs call/notification
                        // frames with its DEVICE key and carries the device bundle, so `verified`
                        // is a device id — resolve it to the account that authorized it (a seeded
                        // sender signs with the account key, where the account resolves to itself).
                        // This is the receive-side half of accepting device-signed frames.
                        resolved: social.accountForDevice(deviceHex: verified)?.lowercased(),
                        transportAcct: (senderDevice?.count == 64)
                            ? senderDevice.flatMap { social.accountForDevice(deviceHex: $0)?.lowercased() }
                            : nil
                    )
                }
                guard let opened else { return }
                let declared = String(data: opened.plaintext.prefix(64), encoding: .utf8)?.lowercased() ?? ""
                let signerAccount = opened.resolved ?? opened.verified
                guard opened.verified.count == 64, declared == signerAccount else {   // proven signer's account == self-declared
                    // If `resolved` is nil the sender signed as a DEVICE we can't map to an account —
                    // i.e. we don't hold their device roster — so a perfectly genuine frame from a
                    // seedless/linked device fails this check. That is a roster-propagation problem
                    // wearing a signature-mismatch costume; it is NOT a forgery.
                    HavenLog.call("call frame type=\(type) DROPPED — declared=\(declared.prefix(8)) != signerAccount=\(signerAccount.prefix(8)) (signer device=\(opened.verified.prefix(8)), device→account \(opened.resolved == nil ? "UNRESOLVED — we lack their roster" : "resolved"))")
                    return
                }
                // Defense in depth: when the transport gave us a verified device id, it must resolve
                // to the SAME account as the signer (nil on the relay path, where the signature
                // already did the work).
                if let acct = opened.transportAcct, acct != signerAccount {
                    HavenLog.call("call frame type=\(type) DROPPED — transport device \(senderDevice?.prefix(8) ?? "") maps to \(acct.prefix(8)), signer is \(signerAccount.prefix(8))")
                    return
                }
                if ConnectionsStore.shared.isBlocked(opened.verified) {
                    HavenLog.call("call frame type=\(type) DROPPED — sender \(opened.verified.prefix(8)) is blocked")
                    return
                }
                // Only a frame that OPENED is remembered: a forged copy must not shadow the real one.
                guard self.sdpReplay.firstTime(type: type, sealed: payload) else {
                    HavenLog.call("call frame type=\(type) already applied (a late copy by another route) — ignored")
                    return
                }
                HavenLog.call("call frame type=\(type) accepted from \(signerAccount.prefix(8))")
                self.dispatchInboundFrame(type, opened.plaintext, viaNearby: viaNearby, senderDevice: senderDevice)
            }
            return
        }
        if [3, 13, 15, 33].contains(type) {
            // Remaining sender-prefixed frames (media req + resume req + call audio/video
            // placeholders): drop if blocked (audit F4). These are not call SIGNALING and keep the
            // plaintext-prefix check. 33 sits here rather than in the sealed set above because it asks
            // for a SUBSET of what frame 3 already asks for in the clear — see handleMediaResumeRequest.
            let head = String(data: payload.prefix(64), encoding: .utf8) ?? ""
            if head.count == 64, ConnectionsStore.shared.isBlocked(head) { return }
        }
        dispatchInboundFrame(type, payload, viaNearby: viaNearby, senderDevice: senderDevice)
    }

    #if DEBUG
    /// Hosted unit tests: run the missing-media scan as if a transport were up. The test supplies the
    /// real fetch lane (an in-process relay behind `HavenHTTP`); there is no iroh node or Multipeer
    /// session in the harness, which is what the scan otherwise waits for.
    var debugAssumeTransport = false
    /// Test seam (hosted unit tests, `HavenMacUnitTests`): hand the store a wire frame exactly as a
    /// transport would — `[type][payload]` — so the inbound handlers can be driven without a
    /// network. DEBUG only; a release build has no way in that skips the transports.
    func deliverFrameForTesting(_ data: Data, viaNearby: Bool = false, senderDevice: String? = nil) {
        handleInbound(data, viaNearby: viaNearby, senderDevice: senderDevice)
    }
    #endif

    /// Route one authenticated inbound frame to its handler. Call-signaling frames arrive here
    /// AFTER the sealed-open + signer checks in `handleInbound` (with `payload` already the opened
    /// plaintext); everything else arrives as it came off the wire.
    private func dispatchInboundFrame(_ type: UInt8, _ payload: Data, viaNearby: Bool, senderDevice: String?) {
        switch type {
        case 0: Task { @MainActor in _ = await self.handleHello(payload, viaNearby: viaNearby, senderDevice: senderDevice); self.retryParkedRelayAnnounces() }
        case 1: handleEvent(payload, senderDevice: senderDevice, viaNearby: viaNearby); retryParkedRelayAnnounces()
        case 3: handleMediaRequest(payload)
        case 5: handleMediaChunk(payload)
        case 9: handleRelay(payload)
        case 10: CallManager.shared.handleInvite(payload)
        case 11: CallManager.shared.handleAccept(payload)
        case 12: CallManager.shared.handleHangup(payload)
        case 13: CallManager.shared.handleAudio(payload)
        case 14: handleBucketConfig(payload)
        case 15: CallManager.shared.handleVideo(payload)
        case 16: CallManager.shared.handleOffer(payload)    // WebRTC SDP offer
        case 17: CallManager.shared.handleAnswer(payload)   // WebRTC SDP answer
        case 18: CallManager.shared.handleIce(payload)      // WebRTC ICE candidate
        case 19: Task { await self.handleRelayNode(payload) }   // circle relay/mailbox node id
        case 20: handlePresignBootstrap(payload)            // pre-signed S3 pool bootstrap url
        case 21: CallManager.shared.handleGroupInvite(payload)  // WebRTC mesh group-call invite
        case 22: CallManager.shared.handleCameraState(payload)  // peer toggled their camera on/off
        case 23: handleNearbySelfSync(payload)                  // another of MY devices' self-sync slot (local, relay-free)
        case 24: handleDeviceEnrollmentRequest(payload)         // a device of mine asks to be authorized with its own key
        case 25: handleDeviceEnrollmentGrant(payload)           // the primary granted my device a credential
        case 26: handleRequestFullState(payload)                // a newly-linked device of mine asks for my full state
        case 27: handleDeviceRosterAnnounce(payload)            // a friend's signed device roster (device-id auth/dial)
        case 28: handleSeedlessEnrollRequest(payload)           // S4: a new seedless device asks my primary to enroll it
        case 29: handleSeedlessEnrollGrant(payload)             // S4: the primary granted my new device its seedless identity
        case 39: handleKeyHandoffRequest(senderDevice)          // a device of MY account asks for the content keys I hold
        case 40: handleKeyHandoff(payload)                      // …and one answers: keys sealed to this device
        case 30: CallManager.shared.handleHandledElsewhere(payload)  // another of MY devices took/declined this call
        case 31: handleMediaWanted(payload)                          // someone wants media I authored, that a relay swept
        case 32: handleMediaAvailable(payload)                       // media I asked about is back on a relay
        case 33: handleMediaResumeRequest(payload)                   // re-request carrying a bitmap of what they already have
        case 35: CallManager.shared.handleEndedElsewhere(payload)   // my account ENDED this call elsewhere
        case 34: handleHistoryRequest(payload)                       // "send me the page of your history before X"
        case HistoryHandoff.nudgeFrame:                              // 36: a device of mine asked for the whole history
            Task { @MainActor in
                await HistoryHandoff.shared.tick(budget: 25)
                HistoryHandoff.shared.startDriver()
            }
        default: break
        }
    }

    // MARK: - History handoff hooks (HistoryHandoff.swift, wire 36)

    /// One page of a circle's whole history for a new device of mine, off the main actor.
    func exportHistoryPage(circleId: String, before: UInt64, limit: UInt32) async -> HistoryPageFfi? {
        guard let engine else { return nil }
        let page = await engine.run { $0.exportHistoryPage(circleId: circleId, beforeMs: before, limit: limit) }
        await durableKeyState(engine, within: Self.keyStateSoon)
        return self.engine === engine ? page : nil
    }

    // Per-item media keys (DECISIONS D27): what a linked browser needs to open older media.

    func historyMediaRefs() async -> [MediaRefFfi] {
        guard let engine else { return [] }
        return await engine.run { $0.historyMediaRefs(nowMs: HistoryHandoffWire.nowMs()) }
    }

    /// The key entry from a sealed blob's closing bytes (or all of it); nil when mine is not there.
    func itemKey(fromTail tail: Data) async -> Data? {
        guard let engine else { return nil }
        return await engine.run { $0.itemKeyFromTail(tail: tail) }
    }

    /// Entries signed by my account and sealed to one of my devices; nil when it cannot be sealed.
    func sealItemKeys(device: String, entries: [Data]) async -> Data? {
        guard let engine else { return nil }
        return await engine.run { $0.sealItemKeys(deviceNodeHex: device, entries: entries) }
    }

    /// My account-signed device roster wire (the one the relay verifies), for a handoff request.
    func ownRosterWire() async -> Data? {
        guard let engine else { return nil }
        return await engine.run { $0.exportOwnRoster().first?.wire }
    }

    /// Publish my roster to every relay NOW — a device that just joined the account is refused on
    /// the account lane until a relay has verified a roster naming it (the timer is minutes away).
    func publishOwnRosterNow() async {
        guard let engine else { return }
        await SharedStore.publishDeviceRoster(engine: engine, force: true)
    }

    /// Ingest another of my devices' roster (union-merge + epoch rotation on a seed holder), so what
    /// I export next is sealed to that device too. -1 refused, 0 already current, 1 changed.
    func ingestOwnDeviceRoster(_ wire: Data) async -> Int8 {
        guard let engine else { return -1 }
        let status = await engine.run { $0.ingestRosterWireStatus(wire: wire) }
        if status > 0 { scheduleDeviceIdsFill(); dialTargetsCache.removeAll() }
        return status
    }

    /// Handoff media, DIRECT lane: ask my own devices (mesh + iroh) for these refs. The holder streams
    /// them back over the existing own-device media path (frame 5, own-media key), which lands them
    /// through `MediaStore.adopt` like any other transfer. Friends are not asked — this is a sync
    /// between my devices, not a fetch.
    func askMyDevicesForMedia(_ refs: [String]) {
        guard engine != nil else { return }
        let myHex = myNodeHex
        let targets = myOtherDeviceTargets()
        if targets.isEmpty {
            // No sibling known yet to send to: refill the list; the next ask (≤45s) reaches it.
            scheduleDeviceIdsFill()
        }
        HavenLog.sync("history handoff: direct ask \(refs.count) → iroh \(targets.map { String($0.prefix(8)) }) mesh peers=\(nearby?.connectedPeerCount ?? -1)")
        for ref in refs where !MediaStore.isSynthetic(ref) && !MediaStore.shared.hasLocalFile(ref) {
            var plain = Data(myHex.utf8); plain.append(Data(ref.utf8))
            let ask = resumeAsk(ref: ref, myHex: myHex)
            nearbyBroadcast(ask == nil ? 3 : 33, ask ?? plain)
            liveDeliverToMyDevices(ask == nil ? 3 : 33, ask ?? plain)
        }
    }

    /// Chunks received so far across these refs' in-flight transfers — the handoff's stall test. A
    /// big video can stream for minutes before it completes; counting only finished files read that
    /// as "stalled" and sent the page to the relay while the direct stream was working.
    func directChunkProgress(_ refs: [String]) -> Int {
        refs.reduce(0) { $0 + (incoming[$1]?.got.count ?? 0) }
    }

    /// Handoff media, RELAY lane (source side): seal a local blob for `circleId` into a temp FILE —
    /// never the whole video in memory. Sealed under the circle's CURRENT epoch, which the new device
    /// holds once its roster was ingested, plus the account/device recipient list.
    func sealMediaForHandoff(circleId: String, ref: String) async -> URL? {
        guard let engine, let src = MediaStore.shared.storagePath(for: ref),
              FileManager.default.fileExists(atPath: src.path) else { return nil }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-\(UUID().uuidString).sealed")
        let ok = await engine.run { $0.sealCircleMediaFile(circleId: circleId, inPath: src.path, outPath: out.path) }
        return ok ? out : nil
    }

    /// Handoff media, RELAY lane (target side): open a reassembled sealed FILE and adopt it under
    /// `ref` — `MediaStore.adopt` re-verifies the content address by streaming, so a wrong or
    /// tampered blob is dropped, never stored.
    func openHandoffMedia(circleId: String, sealed: URL, ref: String) async -> Bool {
        guard let engine else { return false }
        let out = MediaStore.shared.makeTempFile()
        let ok = await engine.run { $0.openCircleMediaFile(circleId: circleId, sealedPath: sealed.path, outPath: out.path) }
        guard ok else { try? FileManager.default.removeItem(at: out); return false }
        // Media-only arrival: `MediaArrivals` re-renders the tiles; no feed rebuild needed. The
        // verify + move run off-main (adoptAsync); the arrival bookkeeping is back on main here.
        let adopted = await MediaStore.shared.adoptAsync(ref, from: out)
        if adopted { mediaArrived(ref) }
        return adopted
    }

    /// The handoff's progress denominator: total events across these circles.
    func historyEventCount(circleIds: [String]) async -> Int {
        guard let engine else { return 0 }
        return await engine.run { s in circleIds.reduce(0) { $0 + Int(s.historyEventCount(circleId: $1)) } }
    }

    /// Ingest one handoff page. nil = its circle isn't on this device yet (the page must be kept and
    /// retried — `receive` doesn't record envelopes for an unknown circle, so a retry still applies).
    /// Otherwise the number applied, AFTER the engine state holding them is on disk: the caller
    /// advances its cursor past this page only then, so a kill mid-page re-ingests instead of losing it.
    func ingestHandoffPage(circleId: String, envelopes: [Data]) async -> Int? {
        guard let engine else { return nil }
        guard circles.contains(where: { $0.id == circleId }) else { return nil }
        // Control first (roster 0x04, key commit 0x03) so the page's events open on first try.
        let ordered = envelopes.sorted { a, b in
            func rank(_ d: Data) -> Int { d.first == 0x04 ? 0 : d.first == 0x03 ? 1 : 2 }
            return rank(a) < rank(b)
        }
        var applied = 0
        var i = 0
        // Sliced with air between engine holds, like the mailbox drain: a page is a couple hundred
        // unseals, and one monolithic hold parks any main-thread read behind the unfair mutex.
        while i < ordered.count {
            let slice = Array(ordered[i..<min(i + 8, ordered.count)])
            i += 8
            applied += await engine.run { s in
                slice.reduce(0) { n, env in n + (((try? s.receive(circleId: circleId, envelope: env)) == true) ? 1 : 0) }
            }
            guard self.engine === engine else { return nil }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
        // This export satisfies a pending debounce — and whatever was waiting on it.
        persistDebouncePending = false
        persistReason = ""
        let waiting = afterPersist
        afterPersist.removeAll()
        deferredMarkKeys = 0
        let destination: @Sendable () async -> URL? = { [weak self] in await self?.persistDestination(for: engine) }
        let saved = await StatePersister.shared.persist(engine: engine, reason: "\(#function):\(#line)", to: destination)
        for f in waiting { f(saved) }
        if applied > 0 {
            invalidateMessagesCache(circleId)   // an open post or thread reads what the page brought, like every other ingest
            refresh(); scheduleCircleSideEffects(circleId)
        }
        // Every page carries the source's device roster. Refresh the read model's own-device list so
        // the handoff's DIRECT media asks (live delivery to my other devices) can find the source —
        // on a freshly linked device that list is empty until something refills it.
        scheduleDeviceIdsFill(); dialTargetsCache.removeAll()
        return applied
    }

    /// Frame 36 to my own devices: "a history request is waiting on the account lane".
    func nudgeMyDevicesForHistory() {
        sendToMyDevices(HistoryHandoff.nudgeFrame, Data(DeviceKeyStore.deviceNodeHex().utf8))
    }

    // MARK: - Lazy history (wire 34)
    //
    // Adding someone used to hand them EVERYTHING. `sync_envelopes` re-seals my whole history — real
    // cryptography per event — and every envelope goes out, gets unsealed on their side, and drags
    // its media behind it. On an account carrying an imported archive that is hundreds of envelopes
    // and a gigabyte of media, delivered before the new member has looked at a single post.
    //
    // The first screenful is what they need. The rest is a backlog they may never scroll to — so it
    // is fetched the way media already is: when they get there.
    //
    // The reply is ordinary Event frames (type 1), NOT a new response type, so the receiving path is
    // the one that already ingests and dedupes envelopes. Only the ASK is new.
    //
    // The periodic full re-send stays exactly as it was and remains the backstop: paging can drop a
    // page, be answered by nobody, or stop early, and history still reconciles on its own. Nothing
    // here can strand a peer — the worst case is that they wait for the backstop instead of getting
    // it on demand.

    /// Events a new member is given up front, and the size of each page fetched afterwards. Sized to
    /// comfortably overfill a screen so the common case never needs a second round trip.
    static let historyPageSize: UInt32 = 60

    /// The cursor last asked for per circle — scrolling past the end repeatedly must not re-ask.
    private var historyAskedBefore: [String: UInt64] = [:]

    /// Ask this circle's members for the page of history older than the oldest post we hold.
    ///
    /// Idempotent per cursor: asking again only happens once an older page has actually arrived and
    /// moved the cursor. If nobody answers, the cursor stays put and the periodic full re-send
    /// eventually delivers it anyway.
    func requestOlderHistory(circleId: String? = nil) {
        let cid = circleId ?? activeCircleId
        guard engine != nil else { return }
        guard let oldest = items.map(\.createdAt).min(), oldest > 0 else { return }
        guard historyAskedBefore[cid] != oldest else { return }
        historyAskedBefore[cid] = oldest
        var payload = Data(myNodeHex.utf8)
        withUnsafeBytes(of: oldest.littleEndian) { payload.append(contentsOf: $0) }
        payload.append(contentsOf: Array(cid.utf8))
        for contact in ContactsStore.shared.contacts { sendIroh(34, payload, to: contact.idHex) }
        HavenLog.sync("history: asked for the page before \(oldest) in \(cid)")
    }

    /// Someone asked for the page of MY history older than their cursor. Answer with events only —
    /// authorship is unchanged, because `sync_envelopes_page` re-seals only what I authored.
    private func handleHistoryRequest(_ payload: Data) {
        guard payload.count > 72, let engine else { return }
        guard let requesterHex = String(data: payload.prefix(64), encoding: .utf8),
              requesterHex.count == 64,
              let cid = String(data: payload.dropFirst(72), encoding: .utf8), !cid.isEmpty,
              circles.contains(where: { $0.id == cid }) else { return }
        // Only a member of that circle may page through it. Everything below re-seals to the
        // circle's epoch anyway, so a stranger could not open it — but there is no reason to spend
        // the sealing on them, and an unbounded stranger-triggered re-seal is a free CPU drain.
        guard ContactsStore.shared.contacts.contains(where: { $0.idHex == requesterHex }) else { return }
        var before: UInt64 = 0
        for (i, byte) in payload.dropFirst(64).prefix(8).enumerated() { before |= UInt64(byte) << (8 * i) }
        Task { @MainActor [weak self] in
            // The page re-seals what I authored — a signature per event, on the engine actor.
            let page = await engine.run { $0.syncEnvelopesPage(circleId: cid, beforeMs: before, limit: Self.historyPageSize) }
            guard let self, self.engine === engine else { return }
            guard await self.durableKeyState(engine, within: Self.keyStateSoon) else { return }
            HavenLog.sync("history: serving \(page.count) envelopes before \(before) in \(cid) to \(requesterHex.prefix(8))")
            for env in page { self.sendIroh(1, self.eventPayload(cid, env), to: requesterHex) }
        }
    }

    /// A friend announced their signed device roster (type 27). Ingest it so we learn their DEVICE node
    /// ids, then refresh our relay's circle authorization — otherwise a friend on the per-device transport
    /// connects with a device id our relay's member list doesn't recognize and every fetch is "forbidden".
    private func handleDeviceRosterAnnounce(_ payload: Data) {
        guard let engine else { return }
        Task { @MainActor [weak self] in
            // The ingest drains pending epoch envelopes and re-verifies device credentials (ML-DSA
            // key expansion per device) — the 1.4–1.9s main-thread blocks the stall detector caught
            // on the self-sync path came from this same call.
            let status = await engine.run { $0.ingestRosterWireStatus(wire: payload) }
            guard let self, self.engine === engine else { return }
            if status >= 0 {
                self.scheduleDeviceIdsFill()   // the read model learns the new device ids…
                self.dialTargetsCache.removeAll()   // …and they must be dialable now
                RelayHost.shared.authorizeMembership()   // authorize the newly-learned device ids at our relay
            }
            // CHANGED, not merely known: the epoch moved, so re-seal my history under it. Same reason as
            // the self-sync path — a roster announce can carry a sibling's registration.
            if status > 0 {
                HavenPerf.shared.noteInboundChange("roster-announce")
                NotificationCenter.default.post(name: SharedStore.rosterEpochChangedNotification, object: nil)
            }
        }
    }

    /// Ask the device that holds the master seed (over the local mesh) to authorize THIS device with its
    /// own key. The grant comes back as a type-25 message carrying our credential.
    func requestDeviceEnrollment() {
        // Legacy same-seed rail: the request is bound to the account seed (only a device that already
        // holds it can ask). A seedless device links through the ticket flow instead.
        guard let seed = AccountStore.storedSeed() else { return }
        let nowSec = UInt64(Date().timeIntervalSince1970)
        legacyAskedAt = nowSec
        let p = LegacyLink.encode(seed: seed, bundle: DeviceKeyStore.deviceBundle(),
                                  name: DeviceKeyStore.deviceName,
                                  nodeHex: DeviceKeyStore.deviceNodeHex(), now: nowSec)
        nearbyBroadcast(24, p)
        if engine != nil { sendIroh(24, p, to: myNodeHex) }  // also try the iroh path
        let connected = nearby?.hasConnectedPeers ?? false
        NotificationManager.shared.notify(
            title: connected ? "Asked your primary device" : "Looking for your primary device…",
            body: connected ? "Pulling your profile + posts…"
                            : "Keep your primary device (iPhone) open on the same Wi-Fi/Bluetooth.",
            dedupeKey: "device-resync-request", persist: false)   // deliberate flow — may recur later
    }

    /// Turn on device-key multi-device on THIS (primary) device — register the account key as the
    /// primary "device #0". Only the master-seed holder can. Idempotent.
    func enableDeviceRoster() {
        guard let seed = AccountStore.storedSeed(),
              let bundle = (try? Account.fromSeed(seed: seed))?.publicBundle() else { return }
        let engine = self.engine
        Task { @MainActor in
            await DeviceRosterManager.shared.enable(engine: engine, accountSeed: seed, accountBundle: bundle, accountHex: AccountStore.currentNodeHex())
        }
    }

    /// Step this device down from being the primary (master-key) device — for when the wrong device
    /// claimed the role. It then shows the link button so it can be linked to the real primary.
    func stepDownAsPrimary() {
        DeviceRosterManager.shared.stepDown()
    }

    /// Revoke a linked device (primary only). It stops being a recipient of future circle key commits,
    /// and — Switch-Flip §6 — the account-state self-sync key is ROTATED so the revoked device (which
    /// keeps its stale key) can neither read nor LWW-write my account state afterward.
    func revokeDevice(_ nodeHex: String) {
        guard let seed = AccountStore.storedSeed(), let engine else { return }
        // A browser may be registered for Web Push under this account: the worker has to be told,
        // or the browser goes on being rung with the credential it kept.
        let wasWeb = DeviceRosterManager.shared.name(of: nodeHex).map { isWebDeviceName(name: $0) } ?? false
        Task { @MainActor [weak self] in
            guard await DeviceRosterManager.shared.revoke(nodeHex, engine: engine, accountSeed: seed) else { return }
            if wasWeb { PushManager.shared.revokeWebPush(deviceHex: nodeHex) }
            guard let self, self.engine === engine else { return }
            // Tell the removed device, once, with the roster that no longer lists it. Every relay
            // refuses it from here on, so this direct send is the only way it finds out; without
            // it a removed browser sat on what it had for ever. Best effort.
            let rosterWire = await engine.run { $0.myDeviceRosterWire() }
            if !rosterWire.isEmpty { self.sendToDeviceHex(27, rosterWire, nodeHex) }
            await self.rotateSelfSyncAfterRevocation(revokedHex: nodeHex, accountSeed: seed, engine: engine)
        }
    }

    // MARK: - Switch-Flip 1.0.7 (docs/SWITCH-FLIP-1.0.7.md) — turn the new crypto ON, per-circle-gated.
    //
    // The per-launch switches (§3 keying, §4 seed-drop retirement, §2 creator pins, §5 DM live
    // lanes) and the §1 account-leaf migration run in the boot pass — see `postBootPass`.

    /// §6: on a device revocation, rotate the self-sync key. GATED exactly like retirement
    /// (`self_sync_key_should_rotate`): a no-op (v0, byte-identical) until the switch is ON and every own
    /// device is seed-drop-capable — which is precisely when the account leaf is retired (v0 authority
    /// dropped fleet-wide). When it fires: mint a fresh key at the next epoch, re-grant it ONLY to
    /// still-authorized devices, persist it locally (so seal/open switch to the v1 dual-key path), and
    /// re-publish account state under the new key. The self-sync BASE content is untouched — rotation
    /// changes only the sealing key, never diffs an empty/stale base into a tombstone (§7 ordering guard).
    private func rotateSelfSyncAfterRevocation(revokedHex: String, accountSeed: Data, engine: Engine) async {
        let capable = await engine.run { $0.accountLeafRetired() }   // proxy for "all own devices seed-drop-capable"
        guard self.engine === engine else { return }
        guard selfSyncKeyShouldRotate(retireSwitchOn: SwitchFlipMigration.retireSwitchOn,
                                      ownDevicesAllSeedDropCapable: capable) else { return }
        let newEpoch = SelfSyncEpochStore.epoch + 1
        let key = mintSelfSyncKey()
        // Adopt the rotated key locally FIRST (so seal/open switch to v1), re-grant it ONLY to
        // still-authorized DEVICE bundles — the revoked device is simply not a recipient and keeps only
        // its stale key — then re-publish state sealed under it (the old v0 slot becomes unreadable to
        // the revoked device — the cut). sync() folds local into the EXISTING base first (no tombstone).
        SelfSyncEpochStore.save(epoch: newEpoch, key: key)
        // §6: hand the rotated key to every still-authorized device via the canonical keygrant mailbox
        // (SelfSyncCoordinator.publishEpochGrants), then re-publish state under it. Same per-device slot on
        // iOS/desktop/Android, so a rotated key crosses platforms.
        Task {
            await SelfSyncCoordinator.shared.publishEpochGrants()
            // Forced: a rotation is an explicit user action and MUST publish under the new epoch
            // now — never deferred by the thermal gate or the unchanged-state publish skip.
            _ = await SelfSyncCoordinator.shared.sync(engine: engine, force: true)
        }
        HavenLog.net("switch-flip: rotated self-sync key → epoch \(newEpoch) after revoking \(revokedHex.prefix(10))")
    }

    /// §2: promote a circle member to admin (creator/admin only; account-key-signed, propagates on the
    /// control lane). An admin can author `mls_remove_member`. The wiring point for a future "make admin"
    /// affordance; returns whether the grant was authored (false when unauthorized / unknown circle).
    @discardableResult
    func promoteToCircleAdmin(_ memberHex: String, in circleId: String) async -> Bool {
        guard let engine else { return false }
        let ok = await engine.run { $0.grantCircleAdmin(circleId: circleId, adminHex: memberHex) }
        if ok, self.engine === engine { persistUserAction() }
        return ok
    }

    /// Where a circle (or a conversation) stands on web devices — browsers linked to a member's
    /// account. Nil before the engine is up.
    func circleWebAccess(_ circleId: String) async -> CircleWebAccessFfi? {
        guard let engine else { return nil }
        return await engine.run { $0.circleWebAccess(circleId: circleId) }
    }

    /// State my account's position on web devices in a circle. Account-key-signed (so false on a
    /// linked device), rides the circle's control lane, and re-keys the circle if its answer changes.
    @discardableResult
    func setCircleWebAccess(_ allow: Bool, in circleId: String) async -> Bool {
        guard let engine else { return false }
        let ok = await engine.run { $0.setCircleWebAccess(circleId: circleId, allow: allow) }
        if ok, self.engine === engine {
            persistUserAction()
            // Publish it now, not with the next scheduled sync: the position and the key commit that
            // follows a change of answer go to the circle's mailbox for every member to pick up.
            backfillMailbox(circleIds: [circleId])
        }
        return ok
    }

    // MARK: - Legacy device link (frames 24 / 25): session + confirm

    /// Primary side: the person opened "link a device". Requests are only queued, never acted on,
    /// until they confirm one; the session lasts `LegacyLink.ttlSeconds`.
    @Published private(set) var legacyLinkPending: [LegacyLink.Request] = []
    private var legacyLinkSession = LegacyLink.Session()
    /// Requesting side: when this device last asked (unix seconds, 0 = never). A grant is stored only
    /// if it answers a recent ask.
    private var legacyAskedAt: UInt64 = 0

    private func nowSeconds() -> UInt64 { UInt64(Date().timeIntervalSince1970) }

    func openLegacyLinkSession() {
        guard AccountStore.storedSeed() != nil else { return }
        legacyLinkSession.open(now: nowSeconds())
        legacyLinkPending = []
    }

    func closeLegacyLinkSession() {
        legacyLinkSession.close()
        legacyLinkPending = []
    }

    /// I hold the master seed and a link session is open: a frame-24 request arrived. It must carry a
    /// fresh MAC under my own seed (a stranger cannot make one); it is then only QUEUED for the
    /// person's confirmation. Nothing is authorized here.
    private func handleDeviceEnrollmentRequest(_ payload: Data) {
        guard let seed = AccountStore.storedSeed() else { return }   // only the seed-holder can authorize
        let now = nowSeconds()
        guard legacyLinkSession.isOpen(now: now),
              let req = LegacyLink.verify(payload, seed: seed, myDeviceHex: DeviceKeyStore.deviceNodeHex(), now: now),
              legacyLinkSession.queue(req, now: now) else { return }
        legacyLinkPending = legacyLinkSession.pending
    }

    func rejectLegacyLink(_ deviceHex: String) {
        _ = legacyLinkSession.take(nodeHex: deviceHex, now: nowSeconds())
        legacyLinkPending = legacyLinkSession.pending
    }

    /// The person confirmed this device: issue it a credential, add it to my signed roster, and send
    /// the grant back (the requester keeps working as-is; the seed-drop that makes revocation final is
    /// a separate, guarded step).
    func approveLegacyLink(_ deviceHex: String) {
        guard let seed = AccountStore.storedSeed(),
              let req = legacyLinkSession.take(nodeHex: deviceHex, now: nowSeconds()),
              let accountBundle = (try? Account.fromSeed(seed: seed))?.publicBundle() else { return }
        legacyLinkPending = legacyLinkSession.pending
        let hex = req.nodeHex, bundle = req.bundle, name = req.name
        let accountHex = AccountStore.currentNodeHex()
        let engine = self.engine
        Task { @MainActor [weak self] in
            await DeviceRosterManager.shared.enable(engine: engine, accountSeed: seed, accountBundle: accountBundle, accountHex: accountHex)
            guard let cred = await DeviceRosterManager.shared.addLinkedDevice(bundle: bundle, nodeHex: hex, name: name, engine: engine, accountSeed: seed) else { return }
            guard let self, self.engine === engine else { return }
            var grant = Data()
            self.lpAppend(&grant, Data(hex.utf8))
            self.lpAppend(&grant, cred)
            self.sendToMyDevices(25, grant)
            // CRITICAL: linking must SYNC STATE, not just hand over a credential. Push my full account state
            // (profile photo/bio/link + circles + posts) to the newly-linked device right now, over both
            // transports (the request reached me, but a nearby-only response may never get back).
            self.pushFullStateToMyDevices()
        }
    }

    /// The primary granted my device its credential. Accepted only if THIS device asked recently, the
    /// grant names this device, and the credential is one my account really signed for it; anything
    /// else is ignored (never overwrites the stored credential). Then ASK the primary to send me its
    /// full state (so my profile photo/bio/link + posts populate), and refresh.
    private func handleDeviceEnrollmentGrant(_ payload: Data) {
        var off = 0
        guard let targetHexData = lpRead(payload, &off), let cred = lpRead(payload, &off) else { return }
        let targetHex = String(data: targetHexData, encoding: .utf8) ?? ""
        let myHex = DeviceKeyStore.deviceNodeHex()
        guard targetHex == myHex else { return }   // not for this device
        guard let seed = AccountStore.storedSeed(),
              let accountBundle = (try? Account.fromSeed(seed: seed))?.publicBundle() else { return }
        let credHex = try? verifyDeviceCredential(accountBundle: accountBundle, credential: cred)
        guard LegacyLink.grantAcceptable(askedAt: legacyAskedAt, now: nowSeconds(), targetHex: targetHex,
                                         myDeviceHex: myHex, credentialDeviceHex: credHex) else { return }
        legacyAskedAt = 0
        DeviceCredentialStore.save(cred)
        sendToMyDevices(26, Data(targetHex.utf8))   // "send me your full state" (both transports)
        refresh(); requestMissingMedia()
        NotificationManager.shared.notify(title: "Device authorized",
                                          body: "This device is now a secure linked device — syncing your stuff…",
                                          dedupeKey: "device-auth-grant", persist: false)   // deliberate flow — may recur later
    }

    /// Another of my devices asked for my full state (after being authorized). Push it: profile + circles
    /// + posts. (Same payload the passive nearby-connect sends, but triggered explicitly by linking.)
    // MARK: - Key hand-off between my own devices (frames 39 / 40; core `key_handoff`)
    //
    // Every author seals to the devices they know of. A device linked today is known to nobody but
    // its own account, so it showed its own posts and nothing of anyone else's until each contact's
    // app came online and re-sealed for it. The devices already on the account hold the keys, so
    // they hand them over: sealed to the asking device, signed by this one. The core refuses any
    // device that is not an authorized device of my own account, in both directions.

    /// When each of my devices was last answered (device hex → time).
    private var keyHandoffAnswered: [String: Date] = [:]

    private func handleKeyHandoffRequest(_ senderDevice: String?) {
        guard let dev = senderDevice?.lowercased(), dev.count == 64 else { return }
        if let last = keyHandoffAnswered[dev], Date().timeIntervalSince(last) < 30 { return }
        keyHandoffAnswered[dev] = Date()
        sendKeyHandoff(to: dev)
    }

    /// Seal what this device holds to one device of my account and send it. Sends nothing when
    /// the core does not recognise that device as mine.
    private func sendKeyHandoff(to deviceHex: String) {
        guard let engine else { return }
        Task { @MainActor [weak self] in
            let blob = await engine.run { $0.exportKeyHandoff(targetDeviceHex: deviceHex) }
            guard let self, self.engine === engine, !blob.isEmpty else { return }
            self.sendToDeviceHex(40, blob, deviceHex)
        }
    }

    /// Keys from another device of my account (the core checks who sealed them). A circle that
    /// gained a key is read from its relays again, so what was skipped for want of one opens.
    private func handleKeyHandoff(_ payload: Data) {
        guard let engine else { return }
        Task { @MainActor [weak self] in
            let gained = await engine.run { $0.importKeyHandoff(blob: payload) }
            guard let self, self.engine === engine, !gained.isEmpty else { return }
            self.persist()
            _ = await self.pullMailbox(circleIds: gained)
        }
    }

    /// Ask my account's other devices for the keys they hold (an empty frame to each).
    func requestKeyHandoff() {
        sendToMyDevices(39, Data())
    }

    private func handleRequestFullState(_ payload: Data) {
        guard AccountStore.storedSeed() != nil else { return }   // only a seed-holder can push the account state
        pushFullStateToMyDevices()
    }

    // MARK: - Seedless enrollment (seed-drop S4) — frames 28 (request) / 29 (grant)
    //
    // The seedless linking flow. A NEW device holds only its device key: it scans a `haven-enroll:`
    // ticket, sends a self-authenticating frame-28 request (MAC'd under the ticket secret), and the
    // seed-holding PRIMARY answers with a frame-29 grant carrying the account public bundle, an
    // account-signed device credential, the primary-signed roster wire, and a self-sync-key grant.
    // Only after all four verify does the new device flip into seedless mode — never a half-identity.

    /// One verified frame-28 request awaiting the primary user's confirmation ("Link 'device name'?").
    struct PendingEnrollRequest: Identifiable {
        let id = UUID()
        let deviceBundle: Data
        let deviceHex: String
        let name: String
    }
    /// Set on the PRIMARY when a valid frame-28 arrives → drives the confirmation sheet.
    @Published var pendingEnrollRequest: PendingEnrollRequest?
    /// Surfaced to the new-device linking UI so a failed grant is visible (device stays re-scannable).
    @Published var seedlessEnrollFailed = false

    /// PRIMARY side: the currently-advertised enrollment ticket (single-use, short-lived). The secret
    /// verifies the incoming request's MAC; `enrollTicket` is what the QR encodes.
    private var activeEnrollTicket: EnrollTicketFfi?
    /// The grant last issued, kept for the ticket's remaining life so it can be repeated to the
    /// device it was issued for (see `IssuedEnrollGrant`).
    private(set) var issuedEnrollGrant: IssuedEnrollGrant?
    /// How many times an issued grant was sent again (tests; nothing reads it otherwise).
    private(set) var enrollGrantRepeats = 0
    /// NEW-DEVICE side: the ticket this device is enrolling with (kept to open the frame-29 grant).
    private var pendingEnrollTicket: EnrollTicketFfi?
    /// PRIMARY side, scan-to-link: the `haven-pair:` code the active ticket was minted for. A request
    /// under that ticket is honoured only from the device the code names — reading a code off a
    /// screen must not be enough to get a device of one's own onto the account. Nil for a ticket this
    /// device showed (whoever holds that ticket may ask, as before).
    private var activeEnrollBoundCode: String?

    /// PRIMARY: mint a fresh enrollment ticket to advertise as a `haven-enroll:` QR. Only a seed-holding
    /// primary can (it must issue credentials + seal the self-sync grant). Returns nil if not a primary.
    func mintEnrollTicket() -> EnrollTicketFfi? {
        guard let seed = AccountStore.storedSeed(),
              let accountBundle = (try? Account.fromSeed(seed: seed))?.publicBundle(),
              let primaryDevice = DeviceRosterManager.hexToData(DeviceKeyStore.deviceNodeHex()) else { return nil }
        let relays = RelayMailboxStore.shared.allRelays()
        let ticket = try? enrollIssueTicket(accountBundle: accountBundle, primaryDevice: primaryDevice,
                                            issuedAt: UInt64(Date().timeIntervalSince1970), relays: relays)
        activeEnrollTicket = ticket
        activeEnrollBoundCode = nil
        return ticket
    }

    /// What happened to a `haven-pair:` code this device was asked to answer.
    enum PairAnswer { case sent, notACode, expired, notPrimary, unreachable }

    /// PRIMARY, scan-to-link: another device (a browser on a borrowed computer, say) is SHOWING a
    /// `haven-pair:` code because it cannot scan one. Mint a ticket bound to the device that code
    /// names and send it there (frame 38), sealed under the code's secret, through the relay the code
    /// names. The device then asks to join in the ordinary way and the confirmation sheet still
    /// decides. Same rules as the desktop's `link_scanned_device`.
    func answerPairCode(_ text: String) async -> PairAnswer {
        let code = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = UInt64(Date().timeIntervalSince1970)
        guard let parsed = try? pairCodeParse(text: code) else { return .notACode }
        guard (try? pairCodeIsExpired(text: code, now: now, ttlSecs: 600)) == false else { return .expired }
        let relay = parsed.relay.trimmingCharacters(in: .whitespacesAndNewlines)
        guard relay.hasPrefix("https://") || relay.hasPrefix("http://") else { return .notACode }
        let deviceHex = parsed.deviceId.map { String(format: "%02x", $0) }.joined()
        guard deviceHex != DeviceKeyStore.deviceNodeHex() else { return .notACode }
        guard AccountStore.storedSeed() != nil else { return .notPrimary }
        guard let node else { return .unreachable }
        guard let ticket = mintEnrollTicket(),
              let ticketText = try? enrollTicketEncode(ticket: ticket),
              let offer = try? pairOfferBuild(codeText: code, ticketText: ticketText, ts: now) else { return .notPrimary }
        activeEnrollBoundCode = code
        let f = frame(38, offer)
        // The other device is waiting on that relay right now; a dial can still lose a race with its
        // relay registration, so try a few times before saying it did not work.
        for attempt in 0..<4 {
            if (try? await node.sendToNodeVia(nodeIdHex: deviceHex, relayUrl: relay, payload: f)) != nil {
                return .sent
            }
            try? await Task.sleep(nanoseconds: UInt64(700_000_000 * (attempt + 1)))
        }
        // Nobody was sent this ticket: do not leave it live.
        activeEnrollTicket = nil
        activeEnrollBoundCode = nil
        return .unreachable
    }

    /// NEW DEVICE: begin enrolling with a scanned/pasted `haven-enroll:` ticket. Adopts the bootstrap
    /// relays so the directed request can reach the primary, then sends frame-28 over both rails.
    /// Idempotent — safe to call again if the first attempt didn't land (the ticket is re-scannable).
    func beginSeedlessEnroll(ticket: EnrollTicketFfi) {
        pendingEnrollTicket = ticket
        seedlessEnrollFailed = false
        if !ticket.relays.isEmpty { RelayMailboxStore.shared.adoptBootstrapRelays(ticket.relays) }
        sendEnrollRequest()
    }

    /// Re-send the frame-28 request for the pending ticket (called on begin and on a nearby peer
    /// connecting, so a primary that only just came into range still receives it).
    func sendEnrollRequest() {
        guard let ticket = pendingEnrollTicket else { return }
        let name = DeviceKeyStore.deviceName
        guard let wire = try? enrollBuildRequest(secret: ticket.secret,
                                                 deviceBundle: DeviceKeyStore.deviceBundle(),
                                                 name: name, ts: UInt64(Date().timeIntervalSince1970)) else { return }
        nearbyBroadcast(28, wire)
        // Directed to the primary's device transport id from the ticket (the reliable rail).
        let primaryHex = ticket.primaryDevice.map { String(format: "%02x", $0) }.joined()
        sendToDeviceHex(28, wire, primaryHex)
    }

    /// PRIMARY: a frame-28 request arrived. Verify its MAC + freshness against our active ticket; on
    /// success surface a confirmation sheet (only the user's confirm issues the grant). Never
    /// auto-grants — unlike the legacy type-24 path, S4 authorization is an explicit, MAC-gated step.
    private func handleSeedlessEnrollRequest(_ payload: Data) {
        // The device already approved is asking again: its grant never reached it. Send the same
        // grant to the same device. No sheet, nothing new signed, and nobody else gets anything.
        if AccountStore.storedSeed() != nil, let issued = issuedEnrollGrant,
           let again = issued.repeatFor(request: payload, now: UInt64(Date().timeIntervalSince1970)) {
            HavenLog.net("enroll: the approved device asked again — its grant is sent again")
            enrollGrantRepeats += 1
            nearbyBroadcast(29, again)
            sendToDeviceHex(29, again, issued.deviceHex)
            teachMyDevicesRelayInterfaces(to: issued.deviceHex)
            return
        }
        guard AccountStore.storedSeed() != nil, let ticket = activeEnrollTicket else { return }   // only a primary with a live ticket
        guard let req = try? enrollVerifyRequest(secret: ticket.secret, wire: payload,
                                                 now: UInt64(Date().timeIntervalSince1970), maxAgeSecs: 600) else { return }
        // A ticket minted for a scanned code enrolls the device that code names and no other.
        if let bound = activeEnrollBoundCode {
            guard (try? pairCodeMatches(text: bound, deviceBundle: req.deviceBundle)) == true else {
                HavenLog.net("enroll: a request under a scan-bound ticket came from a different device — refused")
                return
            }
        }
        let deviceHex = nodeHex(req.deviceBundle.prefix(32))
        guard deviceHex != DeviceKeyStore.deviceNodeHex() else { return }   // not our own device
        // Idempotent: don't stack duplicate sheets while one is already up for this device.
        if pendingEnrollRequest?.deviceHex == deviceHex { return }
        // The name is what the ACCOUNT signs into the device's credential, and a web device's carries
        // the web mark there (per-circle consent, core `webpolicy`). A device that linked by SHOWING a
        // code is marked here whatever it called itself; the confirmation then shows the mark too.
        let given = req.name.isEmpty ? "New device" : req.name
        let name = activeEnrollBoundCode != nil ? webDeviceName(name: given) : given
        pendingEnrollRequest = PendingEnrollRequest(deviceBundle: req.deviceBundle, deviceHex: deviceHex, name: name)
    }

    /// PRIMARY: the user confirmed the link. Issue the credential + union the device into the roster +
    /// seal the self-sync-key grant, assemble frame 29, and send it (directed to the requester + to my
    /// own devices), then push full state so the new device populates. Consumes the ticket (single-use).
    func confirmSeedlessEnroll(_ request: PendingEnrollRequest) {
        defer { pendingEnrollRequest = nil }
        guard let seed = AccountStore.storedSeed(), let ticket = activeEnrollTicket else { return }
        // Consume the ticket NOW, not after the async roster/grant steps below: a replay of the same
        // request arriving while they run must not raise a second confirmation sheet. A failed grant
        // restores it (below) so the device stays re-scannable.
        activeEnrollTicket = nil
        let now = UInt64(Date().timeIntervalSince1970)
        // Ensure roster is enabled (this device becomes/confirms primary) and union the new device in —
        // the same path legacy linking uses, so the roster wire we then export carries the new device.
        guard let accountBundle = (try? Account.fromSeed(seed: seed))?.publicBundle() else { return }
        let engine = self.engine
        let accountHex = AccountStore.currentNodeHex()
        let relays = RelayMailboxStore.shared.allRelays()
        Task { @MainActor [weak self] in
            await DeviceRosterManager.shared.enable(engine: engine, accountSeed: seed, accountBundle: accountBundle,
                                                    accountHex: accountHex)
            _ = await DeviceRosterManager.shared.addLinkedDevice(bundle: request.deviceBundle, nodeHex: request.deviceHex,
                                                                 name: request.name, engine: engine, accountSeed: seed)
            // The primary-signed roster WIRE (verbatim, incl. capability trailer) the new device installs.
            let rosterWire = await engine?.run { $0.myDeviceRosterWire() } ?? Data()
            guard let self, self.engine === engine else { return }
            // Convenience path: issues the credential, unions the device, and seals the self-sync grant.
            guard let grant = try? enrollAssembleGrant(accountSeed: seed, ticketSecret: ticket.secret,
                                                       deviceBundle: request.deviceBundle, name: request.name,
                                                       createdAt: now, rosterWire: rosterWire, relays: relays) else {
                if self.activeEnrollTicket == nil { self.activeEnrollTicket = ticket }   // failed grant: stay re-scannable
                return
            }
            // Sent once, over whatever path exists right now. Keep it: a grant that is lost on the
            // way must be repeatable, or the new device asks for ever (a used ticket answers nothing).
            self.issuedEnrollGrant = IssuedEnrollGrant(secret: ticket.secret, deviceHex: request.deviceHex,
                                                       grant: grant, issuedAt: ticket.issuedAt)
            self.nearbyBroadcast(29, grant)
            self.sendToDeviceHex(29, grant, request.deviceHex)   // directed to the requester
            // …and the content keys this device holds, so the new device reads what other people
            // posted without waiting for each of them to come online and re-seal for it.
            self.sendKeyHandoff(to: request.deviceHex)
            // …and how to reach our relays, which a browser device cannot learn any other way.
            self.teachMyDevicesRelayInterfaces(to: request.deviceHex)
            // Populate the newly-seedless device: its self-sync base initializes from this pushed slot.
            self.pushFullStateToMyDevices()
            NotificationManager.shared.notify(title: "New device linked",
                                              body: "“\(request.name)” is now a secure linked device.",
                                              dedupeKey: "seedless-enroll-\(request.deviceHex)", persist: false)
            ActivityStore.shared.note(id: "seedless-enroll-\(request.deviceHex)", kind: "device",
                                      snippet: "“\(request.name)” is now a secure linked device")
        }
    }

    /// PRIMARY: the user declined the link. Drop the pending request; the ticket stays live so a genuine
    /// device can retry (or the user can revoke the ticket by leaving the QR screen).
    func declineSeedlessEnroll() { pendingEnrollRequest = nil }

    /// NEW DEVICE: a frame-29 grant arrived. Open it against our pending ticket (all-positive: MAC,
    /// account-bundle tamper-check, credential names this device, roster authorizes us, self-sync grant
    /// opens with our device key). Only on full success do we persist + flip to seedless — otherwise the
    /// device stays in linking mode, idempotent + re-scannable (never a half-identity).
    private func handleSeedlessEnrollGrant(_ payload: Data) {
        guard let ticket = pendingEnrollTicket, !SeedlessState.isEnabled else { return }   // ignore once already seedless
        let deviceSeed = DeviceKeyStore.deviceAccount().secretSeed()
        guard let grant = try? enrollOpenGrant(deviceSeed: deviceSeed, ticket: ticket, wire: payload) else {
            seedlessEnrollFailed = true
            return
        }
        // ORDERED grant acceptance (plan §7 absence-as-deletion guard):
        // 1. Persist the seedless secrets/anchors — BEFORE booting so the engine reads them.
        SelfSyncKeyStore.save(grant.selfSyncKey)
        SeedlessRosterStore.save(grant.rosterWire)
        DeviceCredentialStore.save(grant.credential)
        AccountStore.adoptSeedless(accountBundle: grant.accountBundle)   // account public bundle + flag + drop throwaway seed
        if !grant.relays.isEmpty { RelayMailboxStore.shared.adoptBootstrapRelays(grant.relays) }
        // 2. RESET the self-sync base so the freshly-seedless engine never diffs its empty state against
        //    a STALE base (the throwaway pre-enroll identity's, or nothing) and tombstones the account.
        //    The primary's pushed slot (type-23, arriving next) becomes the authoritative base via
        //    ingestPeerSlot against this empty base — the initialize-before-first-diff ordering.
        SelfSyncCoordinator.shared.reset()
        SharedStore.resetSeenMailbox()
        pendingEnrollTicket = nil
        // 3. Tear down the throwaway engine + its on-disk state, then boot SEEDLESS. Flush FIRST: a
        //    debounced export landing after the shelve would re-create the live file under the
        //    throwaway identity and the seedless engine would import it.
        let throwawayHex = cachedAccountHex
        nearby?.stop()   // clean Multipeer teardown before the reference drops (Bonjour cancel crash)
        flushPersistIfPending()   // the outgoing engine's last debounced export lands before it goes
        retireEngine(to: Self.shelfURL(ownerHex: throwawayHex))   // …asynchronously — route it to the shelf
        Self.shelveLiveState(ownerHex: throwawayHex)
        node = nil; nearby = nil; engine = nil; items.removeAll(); circles.removeAll()
        RelayClients.clearAll()
        // 4. Once the engine is up, ask the primary to push full state now (profile/circles/posts)
        //    → it answers with the type-23 slot that seeds our base, plus the circle events. The
        //    boot is asynchronous, so the ask rides its completion.
        configure(mode: .seedless(accountBundle: grant.accountBundle, deviceSeed: deviceSeed)) { [weak self] in
            // The full-state push is the recent picture; the whole backlog comes via the handoff.
            HistoryHandoff.shared.requestHistory(reason: "enrolled as a linked device")
            self?.sendToMyDevices(26, Data(DeviceKeyStore.deviceNodeHex().utf8))
        }
        NotificationManager.shared.notify(title: "Device linked",
                                          body: "This device is now linked — syncing your circles…",
                                          dedupeKey: "seedless-grant", persist: false)
        ActivityStore.shared.note(id: "seedless-grant-\(now())", kind: "device",
                                  snippet: "This device is now linked to your account")
    }

    /// Send a frame directly to one 64-hex device transport id (no account→device expansion). Used for
    /// the enrollment request (dial the primary's device from the ticket) and the directed grant.
    private func sendToDeviceHex(_ type: UInt8, _ payload: Data, _ deviceHex: String) {
        guard let node, deviceHex.count == 64 else { return }
        let f = frame(type, payload)
        Task { try? await node.sendToNode(nodeIdHex: deviceHex, payload: f) }
    }

    /// Send to MY OWN other devices over BOTH transports — the local mesh AND iroh (directed at my own
    /// node id, which reaches my other devices). Device-link messages must not assume the nearby mesh is
    /// up; if the two are connected over iroh instead, nearby-only sends silently go nowhere.
    private func sendToMyDevices(_ type: UInt8, _ payload: Data) {
        nearbyBroadcast(type, payload)
        if engine != nil { sendIroh(type, payload, to: myNodeHex) }
    }

    /// Push my full account state (profile/circles/contacts slot + every circle's posts) to my other
    /// devices over both transports, so a freshly-linked device populates regardless of which is up.
    private func pushFullStateToMyDevices() {
        guard let engine else { return }
        // Switch-Flip §6: re-hand the rotated self-sync key to my devices via the canonical keygrant mailbox
        // so a device that missed the revocation rotation (offline / enrolled afterward) can open the
        // v1-sealed slot below.
        Task { await SelfSyncCoordinator.shared.publishEpochGrants() }
        let circleIds = circles.map(\.id)
        Task { @MainActor [weak self] in
            let slot = await SelfSyncCoordinator.shared.sealedLocalSlot(engine: engine)
            // The full re-seal of every circle's history — a signature per event, on the engine actor.
            let history: [(cid: String, envs: [Data])] = await engine.run { s in
                circleIds.map { ($0, s.syncEnvelopes(circleId: $0)) }
            }
            guard let self, self.engine === engine else { return }
            guard await self.durableKeyState(engine, within: Self.keyStateSoon) else { return }
            if let slot { self.sendToMyDevices(23, slot) }
            let myHex = self.myNodeHex
            for (cid, envs) in history {
                for env in envs {
                    let payload = self.eventPayload(cid, env)
                    if cid.hasPrefix("dm:") {
                        // DMs (incl. MY OWN sent messages) must reach my OTHER devices — but ONLY mine: send
                        // directed over iroh to my own node id, never a nearby broadcast, which would leak the
                        // DM relationship (the circle id encodes both parties) to nearby contacts.
                        self.sendIroh(1, payload, to: myHex)
                    } else {
                        self.sendToMyDevices(1, payload)
                    }
                }
            }
            self.refresh()
        }
    }

    /// Share my S3 bucket as the active circle's mailbox — WITHOUT sending the credentials.
    /// Instead, mint a pool of pre-signed URLs the circle uses; the access key/secret never
    /// leave this device. I keep the creds locally (StorageStore) and use them directly.
    func shareBucketWithCircle() {
        guard engine != nil, let s3 = SharedStore.ownerS3() else { return }
        let cid = activeCircleId
        // Remember I own this circle's bucket so it gets re-minted on launch / silent push.
        var owned = PresignStore.shared.ownedCircles; owned.append(cid); PresignStore.shared.ownedCircles = owned
        PushManager.shared.registerStorageOwner()
        let members = cachedMembers(cid)
        Task { await PresignStore.shared.mintAndPublish(circleId: cid, members: members, s3: s3) }
    }

    private func handleBucketConfig(_ payload: Data) {
        guard let engine else { return }
        var off = 0
        guard let cidData = lpRead(payload, &off) else { return }
        let circleId = String(data: cidData, encoding: .utf8) ?? ""
        let sealed = payload.subdata(in: (payload.startIndex + off)..<payload.endIndex)
        guard !circleId.isEmpty, !sealed.isEmpty else { return }
        Task { @MainActor [weak self] in
            let data = await engine.run { $0.openCircleMedia(circleId: circleId, sealed: sealed) }
            guard let self, self.engine === engine, let data,
                  let cfg = try? JSONDecoder().decode(S3Config.self, from: data) else { return }
            SharedMailboxStore.shared.set(cfg)
            self.pollMailboxNow()   // immediately pull from the newly-shared bucket
        }
    }

    /// Tell every circle to use a Haven relay (this device, or another that turned on the relay
    /// toggle) as their mailbox. The relay node id is sealed to each circle and broadcast.
    /// The relay link to hand an external `haven-relay` daemon for a circle (circle tag + the
    /// circle's member node ids — all public routing data, no keys). Defaults to the active circle.
    func relayLink(forCircle cid: String? = nil) -> String? {
        guard engine != nil else { return nil }
        let circle = cid ?? activeCircleId
        var members = cachedMembers(circle)
        members.append(myNodeHex)
        return makeRelayLink(circle: circle, members: members)
    }

    /// A relay link granting EVERY circle I'm in — the one to hand a relay you want to serve all of
    /// them, which is what picking a default relay in the app already implies.
    ///
    /// A relay authorizes exactly what its link grants. Pasting a single-circle link and then
    /// setting that relay as the default left every other circle answering `ERR forbidden` forever,
    /// with no self-heal: republishing a device roster only adds DEVICE ids to circles the relay
    /// already knows, so a circle it was never granted has nothing to expand into. The visible
    /// symptom was media that "isn't on any relay" while the relay was holding it.
    func relayLinkForAllCircles() -> String? {
        guard engine != nil else { return nil }
        let ids = circles.map(\.id)
        guard !ids.isEmpty else { return nil }
        // Parallel arrays: UniFFI has no Vec<Vec<String>>, so members ride comma-separated.
        let membersPerCircle = ids.map { cid -> String in
            var m = cachedMembers(cid)
            m.append(myNodeHex)
            return m.joined(separator: ",")
        }
        return makeRelayLinkMulti(circles: ids, membersPerCircle: membersPerCircle)
    }

    /// Adopt a relay node as the mailbox for specific circles (and optionally make it the default
    /// every present + future circle inherits). Each circle's members are told over frame 19.
    /// Adopt a relay. Accepts a bare 64-hex node id, or the JSON interface blob printed by
    /// `haven-relay` (`{"node","urls","token","derp","turn",…}`) so media + fabric + TURN are
    /// learned in one paste and re-announced to the circle (frame 19).
    func adoptRelayNode(_ nodeHex: String, circleIds: [String], setDefault: Bool) {
        var hex = nodeHex.trimmingCharacters(in: .whitespacesAndNewlines)
        var announcedUrls: [String] = []
        var announcedToken = ""
        var announcedDerp: String?
        var announcedTurn: [String] = []
        var announcedTurnUser = ""
        var announcedTurnPass = ""
        if hex.hasPrefix("{"),
           let obj = try? JSONSerialization.jsonObject(with: Data(hex.utf8)) as? [String: Any] {
            // A hand-pasted relay is the user's own choice, so a local relay on this machine (loopback) is fine.
            announcedUrls = (obj["urls"] as? [String] ?? []).filter {
                RelayAnnounceTrust.acceptableHttpUrl($0, userAdded: true)
            }
            announcedToken = obj["token"] as? String ?? ""
            if let d = obj["derp"] as? String, RelayAnnounceTrust.acceptableDerpUrl(d) {
                announcedDerp = d.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
            if let arr = obj["turn"] as? [String] {
                announcedTurn = arr.filter { RelayAnnounceTrust.acceptableTurnUrl($0) }
            } else if let s = obj["turn"] as? String, RelayAnnounceTrust.acceptableTurnUrl(s) {
                announcedTurn = [s]
            }
            announcedTurnUser = obj["turnUser"] as? String ?? ""
            announcedTurnPass = obj["turnPass"] as? String ?? ""
            if announcedTurnUser.isEmpty, !announcedTurn.isEmpty { announcedTurnUser = "haven" }
            if announcedTurnPass.isEmpty, !announcedTurn.isEmpty, !announcedToken.isEmpty {
                announcedTurnPass = announcedToken
            }
            hex = (obj["node"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        hex = hex.lowercased()
        guard let engine, hex.count == 64 else { return }
        RelayMailboxStore.shared.unforget(hex)   // explicit adoption overrides a prior Forget
        if !announcedUrls.isEmpty, !announcedToken.isEmpty {
            RelayMailboxStore.shared.setHttpInterface(hex, urls: announcedUrls, token: announcedToken, ownerAdded: true)
        } else {
            RelayMailboxStore.shared.markOwnerAdded(hex)   // pasted or scanned by the owner
        }
        if let announcedDerp {
            RelayMailboxStore.shared.setDerpUrl(hex, url: announcedDerp)
        }
        if !announcedTurn.isEmpty {
            RelayMailboxStore.shared.setTurn(hex, urls: announcedTurn, user: announcedTurnUser, pass: announcedTurnPass)
        }
        let data = relayAnnounceData(hex)
        if setDefault { RelayMailboxStore.shared.defaultNodeHex = hex }
        for cid in circleIds {
            RelayMailboxStore.shared.add(circleId: cid, nodeHex: hex)   // ADD (append), don't replace
        }
        Task { @MainActor [weak self] in
            // Seal the announce to every circle in one pass (real crypto per circle), then fan out.
            let sealedPerCircle: [(cid: String, sealed: Data)] = await engine.run { s in
                circleIds.compactMap { cid in (try? s.sealCircleMedia(circleId: cid, data: data)).map { (cid, $0) } }
            }
            guard let self, self.engine === engine else { return }
            for (cid, sealed) in sealedPerCircle {
                var p = Data(); self.lpAppend(&p, Data(cid.utf8)); p.append(sealed)
                let members = self.dialTargets(cid)
                for m in members { self.sendIroh(19, p, to: m) }
                self.nearbyBroadcast(19, p)
                self.originateRelay(dests: members, inner: self.frame(19, p))
            }
            // A mailbox just came online → backfill EVERYTHING I already posted in these circles (so a
            // member who was offline when I posted can still fetch it), push up anything still pending,
            // and pull anything waiting for us.
            self.backfillMailbox(circleIds: circleIds)
            Task { await BackgroundUploader.shared.flush() }
            self.pollMailboxNow()
        }
        // A circle's relays ride self-sync, and frame 19 above reaches only the circle's OTHER
        // members — my own devices waited out the 2-minute periodic pass (or longer) before they
        // could read a circle that now lives only on this relay (e2e multirelay 2026-10-06: a
        // private circle's post reached my Android after 4+ min, my desktop after 251 s).
        nudgeSelfSyncSoon()
    }

    /// Forget a relay across every circle (and as the default) — drops its cached connection and
    /// health, mirroring desktop `forget_relay`. Local only: other members keep their own pools.
    func forgetRelay(_ nodeHex: String) {
        RelayMailboxStore.shared.forget(nodeHex: nodeHex)
        nudgeSelfSyncSoon()   // the deletion tombstone reaches my other devices in seconds
    }

    /// Bring a DELETED relay back. Restoring is a deliberate re-adoption, so it goes through the same
    /// path as adding a relay by node id — clear the suppression + LWW tombstone, re-associate the
    /// circles, re-announce it to those circles' members, and backfill what they missed. Anything
    /// less produced an entry that existed but served nothing.
    ///
    /// A relay deleted BEFORE the archive existed has only its tombstone, so there are no circles to
    /// put it back into: it re-adopts into every circle, exactly like adding it fresh would.
    func restoreDeletedRelay(_ nodeHex: String) {
        let store = RelayMailboxStore.shared
        let hex = nodeHex.hasPrefix("s3:") ? nodeHex : nodeHex.lowercased()
        let rec = store.erasedRelays.first { $0.entry.hex == hex }
        let targets = (rec?.circles.isEmpty == false) ? rec!.circles : circles.map(\.id)
        adoptRelayNode(hex, circleIds: targets, setDefault: rec?.wasDefault ?? false)
        store.dropErased(hex)
        HavenLog.relay("restored deleted relay \(hex.prefix(8)) into \(targets.count) circle(s)")
    }

    /// Add an S3 bucket as a (store-and-forward) relay: persist its creds via SharedMailboxStore
    /// (secret → Keychain), record a RelayEntry(isS3:true) so it shows in the Relays list, and
    /// associate it with the given circles. Returns the synthetic relay id.
    @discardableResult
    func addS3Relay(_ cfg: S3Config, name: String, circleIds: [String], setDefault: Bool) -> String {
        SharedMailboxStore.shared.set(cfg)
        let hex = "s3:\(cfg.bucket)"
        let targets = circleIds.isEmpty ? circles.map(\.id) : circleIds
        for cid in targets { RelayMailboxStore.shared.add(circleId: cid, nodeHex: hex, name: name, isS3: true) }
        if setDefault { RelayMailboxStore.shared.setDefault(hex) }
        backfillMailbox(circleIds: targets)
        Task { await BackgroundUploader.shared.flush() }
        pollMailboxNow()
        nudgeSelfSyncSoon()   // the circle → bucket mapping reaches my other devices in seconds
        return hex
    }

    /// Apply a single relay (Haven or S3) to exactly one circle's override set, replacing nothing else.
    func setCircleRelay(_ nodeHex: String, circleId: String, on: Bool) {
        if on { RelayMailboxStore.shared.add(circleId: circleId, nodeHex: nodeHex, isS3: nodeHex.hasPrefix("s3:")) }
        else { RelayMailboxStore.shared.remove(circleId: circleId, nodeHex: nodeHex) }
        pollMailboxNow()
        nudgeSelfSyncSoon()   // the per-circle override reaches my other devices in seconds
    }

    /// Re-upload every post I've ALREADY authored in these circles to their mailbox. Fixes the
    /// case where you set up a relay/bucket *after* posting — those posts never reached the
    /// mailbox, so offline members couldn't get them. Idempotent (content-addressed keys — and
    /// event envelopes now re-seal deterministically, so a re-run reproduces the SAME keys and
    /// the persisted seen-set/`has()` checks skip everything already uploaded). The re-seal is
    /// still real CPU (a hybrid signature per event), so it runs off the main actor.
    func backfillMailbox(circleIds: [String]) {
        guard let engine else { return }
        let ids = circleIds.filter { SharedStore.hasMailbox($0) }
        guard !ids.isEmpty else { return }
        Task.detached(priority: .utility) {
            for cid in ids {
                let envs = await engine.run { $0.exportMyEnvelopes(circleId: cid) }
                guard await FeedStore.shared.durableKeyState(engine, within: FeedStore.keyStateBackground) else { return }
                for env in envs {
                    await MediaBackupQueue.shared.letFreshGoFirst()
                    await SharedStore.uploadEvent(circleId: cid, env: env)
                }
                // TOUCH the same refs on every relay so mailbox GC keeps them (uploadEvent is
                // seen-set-skipped once an envelope landed ONCE — without this, nothing would
                // ever refresh a live entry and the relay's 30-day TTL would eat real history).
                // The relay replies with keys it lacks and those are re-PUT inside, so the
                // daily refresh also repairs a relay that GC'd us while we were away.
                await SharedStore.refreshMailbox(circleId: cid, envelopes: envs)
                // ALSO keep alive posts I RECEIVED (didn't author): TOUCH every mailbox key I hold.
                // Without this a post was refreshed ONLY by its author, so if the author was offline
                // for 30 days it was swept even though active readers still wanted it — the
                // "relay copy expires too quickly" report. Any active member now keeps a post alive.
                await SharedStore.touchHeldKeys(circleId: cid)
            }
        }
    }

    /// Re-drive uploads deferred by a friend-invite relay's pending-enrollment 403s. `full: false`
    /// (the short-gap timer) only re-runs the media queue and the event uploader for what already
    /// failed; `full: true` (grant / announce / first successful write) also re-offers my media and
    /// my envelopes for every circle served by `relays` — content that landed on some OTHER relay
    /// is otherwise never retried on the one that refused it. Per-(relay, key) upload marks make
    /// the re-offer a no-op wherever it already landed.
    func retryPendingEnrollmentUploads(relays: [String], full: Bool) {
        guard let engine else { return }
        let released = MediaBackupBackoff.releasePendingEnrollment()
        if released > 0 { HavenLog.sync("media-backup: \(released) ref(s) released for pending-enrollment retry") }
        MediaBackupQueue.shared.drainPersisted(engine: engine)
        Task { await BackgroundUploader.shared.flush() }
        guard full, !relays.isEmpty else { return }
        let wanted = Set(relays.map { $0.lowercased() })
        let cids = circles.map(\.id).filter { cid in
            RelayMailboxStore.shared.relays(forCircle: cid).contains { wanted.contains($0.lowercased()) }
        }
        guard !cids.isEmpty else { return }
        backfillMailboxMedia(circleIds: cids)
        Task.detached(priority: .utility) {
            for cid in cids {
                let envs = await engine.run { $0.exportMyEnvelopes(circleId: cid) }
                guard await FeedStore.shared.durableKeyState(engine, within: FeedStore.keyStateBackground) else { return }
                for env in envs {
                    await MediaBackupQueue.shared.letFreshGoFirst()
                    _ = await SharedStore.uploadEvent(circleId: cid, env: env)
                }
            }
        }
    }

    /// Last member-enroll per circle — the set changes rarely, so once per 10 min is plenty — and
    /// the relays that enroll reached: a relay added since then opens the gate (`RelayIntroduction`).
    private var lastEnrollMs: [String: UInt64] = [:]
    private var lastEnrollRelays: [String: Set<String>] = [:]
    /// The member list a relay last ACCEPTED per circle (set only when an enroll landed) and whether the
    /// latest attempt landed — so a member who joined without an approval re-opens the gate, and a lost
    /// attempt retries in a minute instead of ten. Android `lastEnrollMembers`/`lastEnrollLanded` parity.
    private var lastEnrollMembers: [String: Set<String>] = [:]
    private var lastEnrollLanded: [String: Bool] = [:]
    private var relayIntro = RelayIntroduction()

    /// A relay just joined `circleId` (adopted, announced, synced, or made the default). Introduce
    /// ourselves there a beat later — our signed device roster, then the circle's members — so it
    /// serves us and our friends in seconds instead of after the next roster tick (2–3 min) or the
    /// 10-minute enroll gate. See `RelayIntroduction`.
    func relayJoined(circleId: String, relay: String) {
        guard engine != nil, relayIntro.noteJoined(circleId: circleId, relay: relay, nowMs: now()) else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: RelayIntroduction.debounceMs * 1_000_000)
            await self?.introduceToJoinedRelays()
        }
    }

    private func introduceToJoinedRelays() async {
        let cids = relayIntro.drain(circleIds: circles.map(\.id))
        guard let engine, !cids.isEmpty else { return }
        HavenLog.relay("introducing to newly joined relay(s): \(cids.count) circle(s)")
        // Roster FIRST: the enroll below is refused unless the relay already serves this device,
        // and a headless relay only learns our device ids from the roster. Unchanged-roster skips
        // keep this to the relays that have never had it.
        await SharedStore.publishDeviceRoster(engine: engine)
        for cid in cids { enrollMembers(circleId: cid, force: true) }
    }

    /// Tell every relay serving `circleId` who its members are, so a peer the operator never listed
    /// in the relay link is still served. Best-effort: a relay that refuses (we aren't served there
    /// ourselves) or predates the verb simply keeps its existing set.
    /// `replace`: state the WHOLE set (the creator after a removal) instead of adding to it — the
    /// relay drops and revokes everyone else (`RelayAuth::replace_members`), and refuses unless we
    /// speak for the circle's creator.
    func enrollMembers(circleId: String, force: Bool = false, replace: Bool = false) {
        guard engine != nil else { return }
        let nowMs = now()
        let relays = RelayMailboxStore.shared.relays(forCircle: circleId)
            .filter { !$0.hasPrefix("s3:") && $0.count == 64 }
        guard !relays.isEmpty else { return }
        // Rule (2) of `learn`: we must name OURSELVES or the relay declines outright.
        var members = Set(dialTargets(circleId).map { $0.lowercased() })
        // A replace names every remaining member's ACCOUNT too — the relay re-expands each account's
        // verified devices, so nobody who stays is dropped for want of a device id.
        if replace { for a in cachedMembers(circleId) { members.insert(a.lowercased()) } }
        members.insert(myNodeHex.lowercased())
        members.insert(myDeviceNodeHex.lowercased())
        guard members.count > 1 || replace else { return }
        // `force`: a member was just added (approval) — the set DID change, so the gate that assumes
        // it rarely does must not hold the new friend out for up to ten minutes. Same for a relay
        // added since the last enroll: it has never heard the list at all. A member set the relay has
        // not accepted yet re-opens it too (a linked device / a contact added elsewhere), and a FAILED
        // attempt retries after a minute — never marked done before the relay answered.
        guard RelayIntroduction.enrollDue(nowMs: nowMs, lastMs: lastEnrollMs[circleId],
                                          lastRelays: lastEnrollRelays[circleId] ?? [],
                                          relays: relays, force: force,
                                          membersChanged: members != lastEnrollMembers[circleId],
                                          lastLanded: lastEnrollLanded[circleId] ?? true) else { return }
        lastEnrollMs[circleId] = nowMs
        lastEnrollRelays[circleId] = Set(relays.map { $0.lowercased() })
        let list = Array(members)
        let memberSet = members
        Task.detached {
            var landed = false
            for hex in relays {
                guard let c = await RelayClients.client(hex) else { continue }
                let ok = replace
                    ? await c.enrollMembersReplace(circleId: circleId, members: list)
                    : await c.enrollMembers(circleId: circleId, members: list)
                if ok {
                    landed = true
                    HavenLog.relay("\(replace ? "replaced" : "enrolled") \(list.count) members of \(circleId) at \(hex.prefix(8))")
                }
            }
            let didLand = landed
            await MainActor.run { [weak self] in
                self?.lastEnrollLanded[circleId] = didLand
                if didLand { self?.lastEnrollMembers[circleId] = memberSet }
            }
        }
    }

    /// Push every media blob I hold for a circle to its relay/mailbox, so a member pulling EVENTS
    /// from the relay can also pull the MEDIA (instead of receiving fragmented posts). No-op without
    /// a mailbox. Used when sharing history with a new member and when a new relay is adopted.
    func backfillMailboxMedia(circleIds: [String]) {
        guard let engine else { return }
        // Host Macs with large libraries: enqueue a bounded newest-first slice per pass so the
        // 2‑min tick can't dump thousands of seal jobs onto MediaBackupQueue at once. On a phone,
        // MIRRORING (media this device is not the only safe holder of) gets a small slice too — a
        // recovered history is hundreds of refs (`MediaHolding.perCircleCap`).
        #if os(iOS)
        let phone = true
        #else
        let phone = false
        #endif
        let hosting = RelayHost.shared.serving
        let cids = circleIds.filter { SharedStore.hasMailbox($0) }
        guard !cids.isEmpty else { return }
        var retention: [String: UInt64?] = [:]
        for cid in cids { retention[cid] = CircleSettingsStore.shared.retentionSecs(cid) }
        let nowMs = now()
        // The feed walk — a full decrypt per circle under the engine mutex — runs OFF the main actor
        // (stall detector, 2026-09-01: 1.66s parked in `syncWithContactsApply → backfillMailboxMedia
        // → social.feed`); only the enqueue decisions hop back.
        Task { @MainActor [weak self] in
            // `mine`: the carrying post/comment is my account's (see `MediaHolding.isBackgroundMirror`).
            let refsByCircle: [(cid: String, refs: [(ref: String, mine: Bool)], recent: [[String]])] = await engine.run { s in
                cids.map { cid in
                    let feed = s.feed(circleId: cid, nowMs: nowMs, viewerRetentionSecs: retention[cid] ?? nil)
                    var refs: [(ref: String, mine: Bool)] = []
                    // What I posted this week and nobody else can fetch yet is waited for: not a spare copy.
                    let recent = feed.filter { $0.isMe && !$0.unsent && nowMs &- min(nowMs, $0.createdAt) < 7 * 86_400_000 }.map(\.media)
                    var seen = Set<String>()
                    // Newest posts first (feed is reverse-chronological).
                    for item in feed {
                        for r in item.media where seen.insert(r).inserted { refs.append((r, item.isMe)) }
                        for c in item.comments {
                            for r in c.media where seen.insert(r).inserted { refs.append((r, c.isMe)) }
                        }
                    }
                    return (cid, refs, recent)
                }
            }
            guard let self, self.engine === engine else { return }
            for c in refsByCircle {
                for media in c.recent {
                    for ref in self.authoredMediaRefs(media) where !MediaStore.isSynthetic(ref) && MediaStore.shared.has(ref)
                        && !self.friendsCanWatch([ref], circleId: c.cid) {
                        MediaBackupQueue.shared.enqueue(ref, circleId: c.cid, engine: engine, priority: true, media: media)
                    }
                }
            }
            // What the record says is stored is looked at again, a few items a pass.
            let ownPosted = refsByCircle.flatMap { c in c.refs.filter { $0.mine }.map { (ref: $0.ref, circleId: c.cid) } }
            Task { @MainActor in await SharedStore.auditStoredMedia(mine: ownPosted, engine: engine) }
            for (cid, refs, _) in refsByCircle {
                var ownEnqueued = 0
                var mirrorEnqueued = 0
                let ownCap = MediaHolding.perCircleCap(hostingRelay: hosting, phone: phone, mirror: false)
                let mirrorCap = MediaHolding.perCircleCap(hostingRelay: hosting, phone: phone, mirror: true)
                let ownRelay = RelayHost.shared.serving ? RelayHost.shared.nodeId : ""
                for (ref, mine) in refs {
                    if ownEnqueued >= ownCap && mirrorEnqueued >= mirrorCap { break }
                    guard MediaStore.shared.has(ref), !MediaBackupBackoff.shouldSkip(ref) else { continue }
                    // Skip only when EVERY relay this circle publishes to already holds it. The old
                    // test was "any relay a DIFFERENT DEVICE can read" — one remote copy stopped the
                    // mirroring forever, so a blob that landed on the NAS never reached this Mac's
                    // relay (and vice versa), and any relay adopted, recovered, or GC-swept afterwards
                    // stayed empty for good. Redundancy across relays is the entire point of having
                    // several: a peer polls the relays IT knows, not the one that happened to win the
                    // race here. Exactly the per-(relay,key) shape the EVENT upload path needed.
                    //
                    // A ref this device DOWNLOADED from a relay is recorded as held there (restore →
                    // ledger), so a recovered history no longer looks unbacked here. `s3:` pseudo-relays
                    // compare as the ledger's "s3" (`MediaHolding.ledgerDests`) — compared raw, a circle
                    // with an S3 entry could never be satisfied and was re-enqueued every sweep.
                    let wanted = RelayMailboxStore.shared.relays(forCircle: cid)
                    let heldRemotely = MediaBackupLedger.hasAnyRemote(ref, ownRelayHex: ownRelay)
                    guard MediaHolding.needsBackfill(wanted: wanted,
                                                     held: Set(MediaBackupLedger.destinations(for: ref)),
                                                     heldRemotely: heldRemotely) else { continue }
                    if MediaHolding.isBackgroundMirror(mine: mine, heldRemotely: heldRemotely) {
                        guard mirrorEnqueued < mirrorCap else { continue }
                        mirrorEnqueued += 1
                    } else {
                        guard ownEnqueued < ownCap else { continue }
                        ownEnqueued += 1
                    }
                    MediaBackupQueue.shared.enqueue(ref, circleId: cid, engine: engine, mine: mine)
                }
            }
        }
    }

    /// Apply a relay to every circle + make it the default (used by the in-app RelayHost).
    func broadcastRelayNode(_ nodeHex: String) {
        adoptRelayNode(nodeHex, circleIds: circles.map(\.id), setDefault: true)
    }

    /// Relay node ids announced TO us as relays this process (frame 19) — never superseded as stale
    /// account ids (see `RelayAddress.supersededAccountRelays`).
    private var announcedRelayNodes: Set<String> = []

    /// Relay announces (frame 19) that beat this device's copy of the circle's key — see
    /// `RelayAnnounceParking`. Bounded (64), expiring (1 h), de-duplicated.
    private let parkedRelayAnnounces = RelayAnnounceParking()

    private var introNudgedAt: [String: UInt64] = [:]   // "author|circle" -> last nudge (ms)

    /// A friend authored media for a circle this device knows no relay for: ask them to re-announce
    /// theirs (a Hello makes them re-send frame 19), at most once per `NoRelayMediaPolicy.introNudgeEveryMs`
    /// per (author, circle).
    private func nudgeAuthorToAnnounceRelay(circleId: String, author: String) {
        guard !SharedStore.hasMailbox(circleId), author.count == 64 else { return }
        let key = "\(author)|\(circleId)"
        let nowMs = now()
        guard NoRelayMediaPolicy.introNudgeDue(hasRelay: false, lastNudgeMs: introNudgedAt[key], nowMs: nowMs) else { return }
        introNudgedAt[key] = nowMs
        if introNudgedAt.count > 500 { introNudgedAt.removeAll() }
        guard let name = circles.first(where: { $0.id == circleId })?.name,
              let hello = helloPayload(circleId: circleId, circleName: name) else { return }
        HavenLog.sync("no relay known for \(circleId.prefix(12)) — asking \(author.prefix(8)) to re-announce theirs")
        sendIroh(0, hello, to: author)
    }

    /// Re-process parked relay announces (a key may have landed). Cheap when nothing is parked; the
    /// ones still unopenable are parked again by `handleRelayNode`.
    private func retryParkedRelayAnnounces() {
        for p in parkedRelayAnnounces.drain(nowMs: now()) {
            var payload = Data()
            lpAppend(&payload, Data(p.circleId.utf8))
            payload.append(p.sealed)                    // [LP cid][sealed] — frame 19's layout
            let frame = payload
            Task { await self.handleRelayNode(frame) }
        }
    }

    private func handleRelayNode(_ payload: Data) async {
        guard let engine else { return }
        var off = 0
        guard let cidData = lpRead(payload, &off) else { return }
        let circleId = String(data: cidData, encoding: .utf8) ?? ""
        let sealed = payload.subdata(in: (payload.startIndex + off)..<payload.endIndex)
        guard !circleId.isEmpty, !sealed.isEmpty else { return }
        // Both engine reads (open the announce, list the members for the stale-relay sweep below) in
        // ONE gate hold off the main actor. Stall detector, 2026-09-01: 4.09s parked on main in
        // `pullMailbox → handleRelayNode → memberHexes → contactNodeIds` during a foreground drain.
        // (The sender hex the open returns was never used; the envelope is authenticated by the open.)
        let read: (data: Data, members: [String], sender: String)? = await engine.run { s in
            guard let opened = s.openCircleMediaSender(circleId: circleId, sealed: sealed) else { return nil }
            return (opened.data, s.contactNodeIds(circleId: circleId), opened.senderHex)
        }
        guard self.engine === engine else { return }
        guard let read else {
            // Not openable YET: this device does not hold the circle's key. Dropping the announce meant
            // a freshly (re)installed device never learned its first relay (an invite carries device
            // ids, not a relay) and ran relay-less. Park it and retry when keys may have landed
            // (next hello / event / mailbox pass) — `RelayAnnounceParking`, Android/desktop parity.
            parkedRelayAnnounces.park(circleId: circleId, sealed: sealed, nowMs: now())
            return
        }
        // A relay announce opened: the "Finding a relay…" placeholders retry on the next sweep.
        MediaTransferState.shared.setFindingRelay([])
        guard var nodeHex = String(data: read.data, encoding: .utf8) else { return }
        let data = read.data
        // Extended announce: JSON {node, urls, token} also carries the relay's plain-HTTP media
        // interface (the reliable cross-NAT path). Legacy announces are the bare 64-hex id.
        var announcedUrls: [String] = []
        var announcedToken = ""
        var announcedAddedAt: UInt64 = 0
        var announcedDerp: String?
        var announcedTurn: [String] = []
        var announcedTurnUser = ""
        var announcedTurnPass = ""
        if nodeHex.hasPrefix("{"),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            // Raw values: they are vetted below, once we know who sent the announce.
            announcedUrls = (obj["urls"] as? [String] ?? []).filter { $0.hasPrefix("http") }
            announcedToken = obj["token"] as? String ?? ""
            announcedAddedAt = (obj["addedAt"] as? NSNumber)?.uint64Value ?? 0
            if let d = obj["derp"] as? String, d.hasPrefix("http") { announcedDerp = d }
            if let arr = obj["turn"] as? [String] {
                announcedTurn = arr.filter { $0.hasPrefix("turn:") || $0.hasPrefix("turns:") }
            } else if let s = obj["turn"] as? String, s.hasPrefix("turn:") || s.hasPrefix("turns:") {
                announcedTurn = [s]
            }
            announcedTurnUser = obj["turnUser"] as? String ?? ""
            announcedTurnPass = obj["turnPass"] as? String ?? ""
            if announcedTurnUser.isEmpty, !announcedTurn.isEmpty { announcedTurnUser = "haven" }
            if announcedTurnPass.isEmpty, !announcedTurn.isEmpty, !announcedToken.isEmpty {
                announcedTurnPass = announcedToken
            }
            nodeHex = (obj["node"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard nodeHex.count == 64 else { return }
                // A contact RE-ANNOUNCED a circle relay. Reactivating a deactivated/forgotten entry is allowed
        // ONLY when the announce comes from the relay's OWNER — the announced id is one of the sender's
        // own authorized device ids (their in-app relay; that's what lets your Mac's relay come back on
        // your iPhone when the Mac itself re-announces it), or their account id (a legacy account-id
        // relay). A THIRD-PARTY echo must never resurrect it: every member re-announces every relay
        // they hold proof-of-life for, so a relay the user deliberately deleted — but which is still
        // RUNNING somewhere (an old docker container, a forgotten daemon) — bounced back within one
        // sync tick, forever (the "deleted relays keep coming back" zombie loop). Non-owner announces
        // of a tombstoned relay are dropped entirely; brand-new relays still auto-pool below.
        let lower = nodeHex.lowercased()
        // A relay the user DELETED must STAY deleted — a passive frame-19 re-announce (from ANY
        // device, including the relay's owner reopening the app) must NEVER auto-resurrect it. That
        // auto-resurrect was the "I delete a relay and it keeps coming back" loop: an owner echo (or a
        // re-adopt feedback loop) carried an adoption stamp newer than our deletion and un-forgot it
        // every sync tick. A deleted relay now comes back ONLY when the USER explicitly re-adds it in
        // the UI (adoptRelayNode → self-sync `relay-readd`, LWW), never from an announce. So: drop the
        // announce entirely for a forgotten relay, and never re-add it below.
        if RelayMailboxStore.shared.isForgotten(lower) { return }
        // The inviter announcing a relay we're still pending on = we're a member now; retry what it
        // refused instead of waiting out a backoff (no-op for any relay not pending enrollment).
        RelayEnrollment.triggerNow(relays: [lower], reason: "relay announce")
        // NEVER let an announce tell us about our OWN running relay. The live front door is
        // authoritative; an announce blob is only ever a stale photograph of it.
        //
        // Announces are content-addressed over a randomized seal, so each one is a distinct mailbox
        // key and they accumulate — and `forgetSeenPrefix` (the re-open after a key commit) un-sees
        // the whole circle prefix, re-offering WEEKS of our own older announces, each naming
        // whichever free trycloudflare hostname was live that day. Adopting one overwrote our
        // httpUrls/derpUrl with a dead hostname, and changing the fabric triggers a full transport
        // rebind — which detached the relay, minted a NEW tunnel hostname, and published yet another
        // announce for the next pass to adopt. That is the relay "cycling", the ever-rotating URL
        // the iPhone could never resolve, and (via the rebind) the dead relay-client cache that
        // stopped media and DMs from crossing at all.
        if RelayHost.shared.enabled, !RelayHost.shared.nodeId.isEmpty,
           lower == RelayHost.shared.nodeId.lowercased() {
            return
        }
        // A contact advertised their circle relay → ADD it to our redundant set for this circle, so
        // members automatically pool relays (more redundancy, no manual setup) — desktop parity.
        // Vet the announced endpoints. A relay we already hold endpoints for is only re-pointed by its
        // owner (or one of my own devices); anyone else's announce may still pool the relay but cannot
        // change where its traffic goes. Every URL must be https on a public host (the owner may also
        // give a plain-http RFC1918 LAN address).
        let heldEndpoints: Bool = {
            guard let e = RelayMailboxStore.shared.entries[lower] else { return false }
            return !(e.httpUrls ?? []).isEmpty || !(e.derpUrl ?? "").isEmpty || !(e.turnUrls ?? []).isEmpty
        }()
        // Parity with the core rule: an announce never re-points a relay we already hold endpoints for
        // (the relay's own published interface re-teaches a rotated address); it may only introduce a new one.
        let mayChangeEndpoints = !heldEndpoints
        if !mayChangeEndpoints {
            announcedUrls = []; announcedToken = ""; announcedDerp = nil; announcedTurn = []
        }
        announcedUrls = announcedUrls.filter { RelayAnnounceTrust.acceptableHttpUrl($0) }
        if let d = announcedDerp, !RelayAnnounceTrust.acceptableDerpUrl(d) { announcedDerp = nil }
        announcedTurn = announcedTurn.filter { RelayAnnounceTrust.acceptableTurnUrl($0) }
        announcedRelayNodes.insert(lower)
        let wasNew = !RelayMailboxStore.shared.relays(forCircle: circleId).contains(lower)
        // Propagate the announced adoption stamp (not now()) so the freshest legit re-add flows across
        // the circle without any echo fabricating a new timestamp.
        RelayMailboxStore.shared.add(circleId: circleId, nodeHex: nodeHex, adoptedAtMs: announcedAddedAt)
        // Record the relay's announced HTTP media interface (the reliable cross-NAT path).
        let hadPublicHttp: Bool = {
            let prev = RelayMailboxStore.shared.httpInterface(lower)?.urls ?? []
            return prev.contains { $0.hasPrefix("https://") }
        }()
        if !announcedUrls.isEmpty, !announcedToken.isEmpty {
            let held = RelayMailboxStore.shared.httpInterface(lower)
            let entry = RelayMailboxStore.shared.entries[lower]
            let nowMs = now()
            if RelayAddress.isStaleRevert(replacedInterfaces[lower], announced: announcedUrls,
                                          token: announcedToken, nowMs: nowMs) {
                HavenLog.relay("relay \(lower.prefix(8)): ignoring a stale echo of the http interface it moved off")
            } else {
                if let oldUrls = entry?.httpUrls, !oldUrls.isEmpty,
                   oldUrls != announcedUrls || entry?.httpToken != announcedToken {
                    replacedInterfaces[lower] = RelayAddress.Replaced(urls: oldUrls, token: entry?.httpToken ?? "", atMs: nowMs)
                }
                RelayMailboxStore.shared.setHttpInterface(lower, urls: announcedUrls, token: announcedToken)
                // New/rotated free CF hostname — stop skipping the old cool-down window. ONLY for a
                // changed interface: a plain re-announce of a relay that just died must not send us
                // straight back to its dead door (see `RelayAddress.urlsToForgive`).
                for u in RelayAddress.urlsToForgive(held: held, announced: announcedUrls, token: announcedToken) {
                    SharedStore.clearHttpUrlBad(u)
                }
            }
        }
        let nowPublicHttp = announcedUrls.contains { $0.hasPrefix("https://") }
        // Haven fabric: DERP URL so peers prefer this box over n0 for live NAT.
        if let announcedDerp {
            RelayMailboxStore.shared.setDerpUrl(lower, url: announcedDerp)
        }
        if !announcedTurn.isEmpty {
            RelayMailboxStore.shared.setTurn(lower, urls: announcedTurn, user: announcedTurnUser, pass: announcedTurnPass)
        }
        // SUPERSEDE stale account-id relays. Under the per-device transport a relay is ALWAYS a device id,
        // never an account id. A relay-list entry equal to a member's (or our own) ACCOUNT id is a dead
        // leftover from the pre-device-seed transport (when the relay WAS the account id) — nothing serves it,
        // and every media fetch burns a full 30s timeout on it (the "2 relays, one is the account id" bug).
        // Learning a real (device) relay for this circle means those account-id entries are obsolete → drop
        // them so the reachable device relay is what gets dialed. (Safe under the all-devices-on-154 cutover.)
        var staleAccounts = Set(read.members.map { $0.lowercased() })
        staleAccounts.insert(AccountStore.currentNodeHex().lowercased())
        let superseded = RelayAddress.supersededAccountRelays(
            entries: RelayMailboxStore.shared.relays(forCircle: circleId).map { $0.lowercased() },
            learned: lower, accountIds: staleAccounts
        ) { a in
            // Live evidence: announced to us as a relay, or it announced an HTTP interface.
            announcedRelayNodes.contains(a) || !(RelayMailboxStore.shared.httpInterface(a)?.urls ?? []).isEmpty
        }
        for a in superseded {
            RelayMailboxStore.shared.remove(circleId: circleId, nodeHex: a)
        }
        // New relay OR first time we learn a public HTTPS media URL (LAN-only → trycloudflare
        // after host fix): push past posts+media so "previously shared content" finally lands.
        if wasNew || (!hadPublicHttp && nowPublicHttp) {
            backfillMailbox(circleIds: [circleId])
            backfillMailboxMedia(circleIds: [circleId])
        }
        Task { await BackgroundUploader.shared.flush() }   // deliver posts we couldn't send before
        pollMailboxNow()
    }

    // MARK: - Relay interface self-heal (rotated/never-learned HTTP front doors)

    /// Last fetch attempt per relay, so a media-miss storm can't hammer the same relay.
    private var relayInterfaceRefreshMs: [String: UInt64] = [:]
    /// Per relay: the HTTP interface a frame-19 (or the relay's own doc) moved us OFF, and when —
    /// so a stale echo of it can't flip us back (`RelayAddress.isStaleRevert`).
    private var replacedInterfaces: [String: RelayAddress.Replaced] = [:]

    /// Relays that offer TURN whose credentials are expiring, expired or not the time-limited shape.
    private func relaysNeedingTurnRefresh() -> [String] {
        let nowS = TurnCredentialPolicy.nowSeconds()
        return RelayMailboxStore.shared.entries.compactMap { hex, e -> String? in
            guard e.active, hex.count == 64, let t = e.turnUrls, !t.isEmpty,
                  TurnCredentialPolicy.needsRefresh(e.turnUser, now: nowS) else { return nil }
            return hex.lowercased()
        }
    }
    func turnCredentialsNeedRefresh() -> Bool { !relaysNeedingTurnRefresh().isEmpty }

    /// Before a call: re-read each relay's own interface (`haven/relay/__interface__`) for fresh
    /// `turnUser` / `turnPass`, bounded by `timeout` seconds. Only the TURN pair is adopted here (the
    /// rest of the interface follows the normal refresh). On failure the call goes ahead without TURN.
    func refreshTurnCredentials(timeout: TimeInterval = 3) async {
        let targets = relaysNeedingTurnRefresh()
        guard !targets.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for hex in targets { group.addTask { @MainActor in await self.fetchTurnCredentials(hex) } }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
            await group.next()
            group.cancelAll()
        }
    }

    private func fetchTurnCredentials(_ lower: String) async {
        guard let c = await RelayClients.client(lower),
              let data = await c.get(key: "haven/relay/__interface__"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["node"] as? String)?.lowercased() == lower,
              let user = obj["turnUser"] as? String, let pass = obj["turnPass"] as? String,
              !user.isEmpty, !pass.isEmpty,
              TurnCredentialPolicy.mayUse(user, now: TurnCredentialPolicy.nowSeconds()) else { return }
        let published = RelayAnnounceTrust.interfaceTurn(obj["turn"] as? [String] ?? [],
                                                         ownerAdded: RelayMailboxStore.shared.entries[lower]?.isOwnerAdded ?? false)
        let urls = published.isEmpty ? (RelayMailboxStore.shared.entries[lower]?.turnUrls ?? []) : published
        guard !urls.isEmpty else { return }
        RelayMailboxStore.shared.setTurn(lower, urls: urls, user: user, pass: pass)
    }

    /// Fetch a relay's SELF-PUBLISHED interface (`haven/relay/__interface__` — its current public
    /// HTTP URLs + token + DERP/TURN, written by the relay process at startup) over the iroh
    /// channel that still works, and adopt it exactly like a frame-19 announce. This is the
    /// self-heal for the failure that stranded media while posts flowed: a CLI relay restart
    /// rotates its free-tunnel URL, every client keeps polling the mailbox over iroh (fine) and
    /// fetching media over a front door that no longer exists (dead) — and the paste-wire flow
    /// only ever ran once at adopt time. After adopting we re-announce, so members with no iroh
    /// reach — including builds older than this one — learn the URL from the mailbox.
    func refreshRelayInterfaceIfNeeded(_ nodeHex: String, force: Bool = false) {
        let lower = nodeHex.lowercased()
        // Only when we hold no HTTP interface, or every URL we hold is in its bad window — OR a
        // caller has just WATCHED the front door fail (`force`).
        //
        // Holding a URL is not evidence it works. A rotated free-tunnel hostname stays a perfectly
        // well-formed https URL forever, and `httpUrlBad` only marks it during a short cooldown
        // after a request fails — so this guard almost always early-returned and the device stayed
        // pinned to a front door that no longer exists. The one mechanism that can learn the new
        // hostname over iroh was therefore unreachable exactly when it was needed. Android had the
        // identical bug and the identical fix; this side was missed.
        if !force, let http = RelayMailboxStore.shared.httpInterface(lower),
           http.urls.contains(where: { !SharedStore.httpUrlBad($0) }) { return }
        let nowMs = now()
        // A caller that WATCHED the front door fail (`force`: a 401 on a rotated token, a dead call
        // hairpin) may ask once a minute; the speculative media-miss path keeps the 5-minute gap.
        // At 5 minutes for both, a relay whose token rotated right after an unrelated refresh stayed
        // refused for up to five minutes (e2e `multirelay`: 305 s to recover).
        let minGap: UInt64 = force ? 60_000 : 300_000
        if let last = relayInterfaceRefreshMs[lower], nowMs &- last < minGap { return }
        relayInterfaceRefreshMs[lower] = nowMs
        Task { @MainActor in
            guard let c = await RelayClients.client(lower) else { return }
            guard let data = await c.get(key: "haven/relay/__interface__"),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  // A relay may only describe ITSELF — the key is served from its own store, but
                  // never adopt a doc whose node field disagrees with who we asked.
                  (obj["node"] as? String)?.lowercased() == lower,
                  let token = obj["token"] as? String, !token.isEmpty
            else { return }
            // The relay describes itself, but the document is REMOTE data: urls, derp and turn all get
            // the same vetting as an announce (core's shared predicate), judged by who added the relay.
            let ownerAdded = RelayMailboxStore.shared.entries[lower]?.isOwnerAdded ?? false
            let urls = RelayAnnounceTrust.interfaceUrls(obj["urls"] as? [String] ?? [], ownerAdded: ownerAdded)
            guard !urls.isEmpty else { return }
            HavenLog.relay("relay interface \(lower.prefix(10)): learned \(urls.count) url(s) over iroh — adopting + re-announcing")
            // The relay's own doc is authoritative: adopt it even over a guarded revert, and guard
            // what it replaced against stale frame-19 echoes (RelayAddress.isStaleRevert).
            if let e = RelayMailboxStore.shared.entries[lower], let oldUrls = e.httpUrls, !oldUrls.isEmpty,
               oldUrls != urls || e.httpToken != token {
                self.replacedInterfaces[lower] = RelayAddress.Replaced(urls: oldUrls, token: e.httpToken ?? "", atMs: self.now())
            } else if let r = self.replacedInterfaces[lower], Set(r.urls) == Set(urls), r.token == token {
                self.replacedInterfaces[lower] = nil   // the relay really did move back
            }
            RelayMailboxStore.shared.setHttpInterface(lower, urls: urls, token: token)
            for u in urls { SharedStore.clearHttpUrlBad(u) }
            if let derp = RelayAnnounceTrust.interfaceDerp(obj["derp"] as? String, ownerAdded: ownerAdded) {
                RelayMailboxStore.shared.setDerpUrl(lower, url: derp)
            }
            let turn = RelayAnnounceTrust.interfaceTurn(obj["turn"] as? [String] ?? [], ownerAdded: ownerAdded)
            if !turn.isEmpty {
                RelayMailboxStore.shared.setTurn(lower, urls: turn,
                                                 user: obj["turnUser"] as? String ?? "",
                                                 pass: obj["turnPass"] as? String ?? "")
            }
            // React like a frame-19 that taught us a public URL: pull what we were missing and
            // push what the circle was missing, then re-announce so everyone else learns it too.
            let circles = RelayMailboxStore.shared.relaysByCircle
                .filter { $0.value.contains(lower) }.map(\.key)
            if !circles.isEmpty {
                backfillMailbox(circleIds: circles)
                backfillMailboxMedia(circleIds: circles)
            }
            pollMailboxNow()
            reannounceOwnRelay()
        }
    }

    // MARK: - Pre-signed S3 pool (advanced mailbox without sharing credentials)

    func memberHexes(circleId: String) -> [String] { cachedMembers(circleId) }

    /// (circleId, all member hexes incl. me) for every circle — the relay's membership allow-list
    /// (audit transport-F4). `social` is private, so RelayHost gets the data through this accessor.
    func circleMemberships() -> [(String, [String])] {
        guard engine != nil else { return [] }
        return circles.map { c in
            var accounts = memberHexes(circleId: c.id)
            if !myNodeHex.isEmpty, !accounts.contains(myNodeHex) { accounts.append(myNodeHex) }
            // Authorize each member at the TRANSPORT layer by their DEVICE ids (Option 1 — peers connect as
            // their device), keeping the account id too for any pre-multidevice peer. Includes MY OWN device
            // ids, so a sibling device can read this host's mailbox. De-duplicated.
            var ids: [String] = []
            for a in accounts {
                if !ids.contains(a) { ids.append(a) }
                for d in cachedDeviceIds(a) where !ids.contains(d) { ids.append(d) }
            }
            return (c.id, ids)
        }
    }
    func sealCirclePresign(circleId: String, data: Data) async -> Data? {
        guard let engine else { return nil }
        return await engine.run { try? $0.sealCircleMedia(circleId: circleId, data: data) }
    }
    func openCirclePresign(circleId: String, sealed: Data) async -> Data? {
        guard let engine else { return nil }
        return await engine.run { $0.openCircleMedia(circleId: circleId, sealed: sealed) }
    }

    /// Broadcast the bootstrap GET URL for a circle's pre-signed-URL pool (sealed to the circle).
    func broadcastPresignBootstrap(circleId: String, getURL: String) {
        guard let engine, let data = getURL.data(using: .utf8) else { return }
        Task { @MainActor [weak self] in
            let sealed = await engine.run { try? $0.sealCircleMedia(circleId: circleId, data: data) }
            guard let self, self.engine === engine, let sealed else { return }
            var p = Data(); self.lpAppend(&p, Data(circleId.utf8)); p.append(sealed)
            let members = self.dialTargets(circleId)
            for m in members { self.sendIroh(20, p, to: m) }
            self.nearbyBroadcast(20, p)
            self.originateRelay(dests: members, inner: self.frame(20, p))
        }
    }

    private func handlePresignBootstrap(_ payload: Data) {
        guard let engine else { return }
        var off = 0
        guard let cidData = lpRead(payload, &off) else { return }
        let circleId = String(data: cidData, encoding: .utf8) ?? ""
        let sealed = payload.subdata(in: (payload.startIndex + off)..<payload.endIndex)
        guard !circleId.isEmpty, !sealed.isEmpty else { return }
        Task { @MainActor [weak self] in
            let data = await engine.run { $0.openCircleMedia(circleId: circleId, sealed: sealed) }
            guard let self, self.engine === engine, let data,
                  let url = String(data: data, encoding: .utf8), url.hasPrefix("http") else { return }
            PresignStore.shared.setBootstrap(circleId: circleId, getURL: url)
            self.backfillMailbox(circleIds: [circleId])             // re-upload my past posts to the pool
            Task { await BackgroundUploader.shared.flush() }   // deliver posts we couldn't send before
            self.pollMailboxNow()
        }
    }

    /// Send a call signaling/audio frame to a peer (direct, over the internet transport).
    ///
    /// The frame is SEALED + SIGNED to the recipient before it leaves this device (audit R1): the
    /// SDP/ICE/control body is encrypted so a relay on the frame-9 forward path can neither read
    /// candidate IPs nor rewrite the DTLS-SRTP fingerprint, and it carries our Ed25519 signature so
    /// the recipient proves the sender instead of trusting the plaintext `from` prefix. If sealing
    /// fails (no engine, or the recipient isn't a known member we can seal to) we send NOTHING —
    /// there is deliberately no plaintext fallback, so a relay can't force a downgrade to the old
    /// spoofable/rewritable form.
    // MARK: - "Tell me when this media is back"

    /// Ask a post's AUTHOR to re-upload media a relay has swept, and remember that I asked.
    ///
    /// The request rides the sealed frame path, which means the circle mailbox carries it: an author
    /// who is offline for a week gets it the moment they next sync. That is the whole mechanism —
    /// nothing is parked on a relay by hand, and no relay change was needed.
    /// Refs already proven openable, and refs already asked about — so a probe runs once per ref
    /// per launch and an author is asked at most once per ref per launch.
    private static var mediaProbed = Set<String>()
    private static var mediaAskedForReseal = Set<String>()

    /// HELD is not the same as READABLE, and only one of those is what a user sees.
    ///
    /// A blob we hold but cannot open is excluded from the missing sweep — the bytes ARE on disk —
    /// so nothing notices and nothing repairs it. Media is sealed once to a fixed recipient list and
    /// never re-sealed, so a member who joined after a post can never open its media: the bytes
    /// arrive perfectly and decrypt to nothing, forever, while the post's text renders fine. Android
    /// hit exactly this and sat at "0 missing" with 23 broken tiles.
    ///
    /// So actually TEST a few held refs per pass and ask the author to re-seal the failures. Bounded
    /// per pass (an open attempt is real crypto over real bytes) and once per ref per launch, so the
    /// total cost is the size of the library rather than a rate.
    private var verifyHeldMediaInFlight = false
    /// The last feed walk's refs, and the engine generation + circle list it was taken at.
    private var verifyRefsCache: (gen: UInt64, circleIds: [String],
                                  refs: [(cid: String, postId: String, authorShort: String, ref: String)])?
    /// Held blobs larger than this are not probed (read whole to attempt an open).
    nonisolated static let verifyHeldMediaMaxBytes = 32 * 1024 * 1024
    func verifyHeldMedia(limit: Int = 6) {
        guard let engine, !verifyHeldMediaInFlight else { return }
        // This walked `social.feed` for EVERY circle and ran up to `limit` media decrypts ON THE MAIN
        // ACTOR every pass (stall detector, 2026-09-01: 0.61s in `syncWithContactsNow →
        // requestMissingMedia → verifyHeldMedia → openCircleMedia`, exposed once the mutex park in
        // front of it was gone). Three hops now: the feed walk on the engine actor, the held-bytes
        // lookup on main (MediaStore is main-actor), the open attempts off-main again, bookkeeping and
        // the re-seal asks back on main. Same bounds — `limit` opens per pass, once per ref per launch,
        // the same circle → post → media order — and one pass in flight at a time.
        verifyHeldMediaInFlight = true
        let circleIds = circles.map(\.id)
        let nowMs = now()
        Task { @MainActor [weak self] in
            // 1. Every media ref in feed order (cheap strings; the per-pass bound is applied on main).
            //
            // This pass runs every 2–5 s while the fast media timer is armed, and the walk decodes
            // EVERY circle's feed under the engine lock. The list can only change when an engine
            // call that mutates state has run, so reuse the last walk while the engine's mutation
            // generation is unchanged (and the circle set with it).
            let engineGen = await engine.mutationGeneration()
            let refs: [(cid: String, postId: String, authorShort: String, ref: String)]
            if let cached = self?.verifyRefsCache, cached.gen == engineGen, cached.circleIds == circleIds {
                refs = cached.refs
            } else {
                refs = await engine.run(readOnly: true) { s in
                    var out: [(cid: String, postId: String, authorShort: String, ref: String)] = []
                    for cid in circleIds {
                        for item in s.feed(circleId: cid, nowMs: nowMs, viewerRetentionSecs: nil) {
                            for ref in item.media { out.append((cid, item.id, item.authorShort, ref)) }
                        }
                    }
                    return out
                }
                self?.verifyRefsCache = (engineGen, circleIds, refs)
            }
            // 2. The first `limit` unprobed, HELD refs (main actor: an in-memory lookup), then their
            //    bytes read OFF-main — a whole-file read on main per ref was a stall per video.
            var candidates: [(cid: String, postId: String, authorShort: String, ref: String, url: URL)] = []
            for r in refs where candidates.count < limit {
                if MediaStore.isSynthetic(r.ref) || Self.mediaProbed.contains(r.ref) { continue }
                guard MediaStore.shared.has(r.ref), let url = MediaStore.shared.storagePath(for: r.ref) else { continue }
                Self.mediaProbed.insert(r.ref)
                candidates.append((r.cid, r.postId, r.authorShort, r.ref, url))
            }
            // 3. Apple holds PLAINTEXT, not the seal (see HeldMediaProbe): a content-addressed ref
            //    whose digest matches is readable by definition, with no crypto. Only what fails
            //    that (or has no digest to check) is read and handed to the engine below. Probing
            //    plaintext with `openCircleMedia` failed for EVERY held ref, so this sweep used to
            //    report the whole library "held-but-unreadable" and set peers re-sealing it.
            let toRead = candidates
            let picked: [(cid: String, postId: String, authorShort: String, ref: String,
                          digestMatches: Bool?, bytes: Data)] =
                await Task.detached(priority: .utility) {
                    toRead.compactMap { c in
                        // Bounded: a multi-hundred-MB clip must not be hashed or pulled into RAM to probe it.
                        let size = (try? c.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                        guard size > 0, size <= Self.verifyHeldMediaMaxBytes else { return nil }
                        let digestMatches: Bool? = MediaStore.isVerifiable(c.ref)
                            ? MediaStore.verify(c.ref, fileAt: c.url) : nil
                        if digestMatches == true { return nil }   // the plaintext the ref names
                        guard let data = try? Data(contentsOf: c.url) else { return nil }
                        return (c.cid, c.postId, c.authorShort, c.ref, digestMatches, data)
                    }
                }.value
            // 4. The crypto, off-main — only for bytes that are not provably the right plaintext.
            let toOpen = picked
            let allCircles = circleIds
            let verdicts: [(cid: String, postId: String, authorShort: String, ref: String,
                            verdict: HeldMediaVerdict, plaintext: Data?)] = toOpen.isEmpty ? [] :
                await engine.run(readOnly: true) { s in
                    toOpen.map { c in
                        var plaintext: Data?
                        let verdict = HeldMediaProbe.classify(
                            digestMatches: c.digestMatches,
                            opensAsSeal: {
                                plaintext = s.openCircleMedia(circleId: c.cid, sealed: c.bytes)
                                    ?? allCircles.lazy.compactMap { s.openCircleMedia(circleId: $0, sealed: c.bytes) }.first
                                return plaintext != nil
                            },
                            parsesAsEnvelope: {
                                HeldMediaProbe.diagnosisSaysEnvelope(s.mediaOpenDiagnosis(circleId: c.cid, sealed: c.bytes))
                            })
                        return (c.cid, c.postId, c.authorShort, c.ref, verdict, plaintext)
                    }
                }
            guard let self else { return }
            self.verifyHeldMediaInFlight = false
            guard self.engine === engine else { return }
            for v in verdicts {
                switch v.verdict {
                case .readable:
                    continue
                case .sealedAtRest:
                    // Our own store, our own repair: keep the plaintext the seal opened to.
                    if let p = v.plaintext, await MediaStore.shared.storeAsync(v.ref, p) {
                        HavenLog.sync("held media \(v.ref.prefix(10)) was sealed at rest — stored its plaintext")
                    }
                case .corrupt:
                    // Not the bytes the ref names — re-sealing them would only spread them. Drop the
                    // local copy; the missing-media sweep fetches the real one like any other gap.
                    HavenLog.sync("held media \(v.ref.prefix(10)) does not match its content address — dropping it to re-fetch")
                    MediaStore.shared.delete(v.ref)
                case .sealedUnopenable:
                    guard !Self.mediaAskedForReseal.contains(v.ref) else { continue }
                    Self.mediaAskedForReseal.insert(v.ref)
                    HavenLog.sync("held-but-unreadable \(v.ref.prefix(10)) — asking \(v.authorShort.prefix(8)) to re-seal")
                    self.requestMediaWhenAvailable(ref: v.ref, circleId: v.cid, postId: v.postId, authorShort: v.authorShort)
                }
            }
        }
    }

    /// `manual` = a PERSON tapped "Notify me when it's back". The held-but-unreadable sweep calls
    /// this too, constantly and on its own, and those asks must stay silent — see MediaWantedStore.
    func requestMediaWhenAvailable(ref: String, circleId: String, postId: String, authorShort: String,
                                   manual: Bool = false) {
        // MY OWN MEDIA NEEDS NOBODY'S PERMISSION.
        //
        // A held-but-unreadable blob I authored used to end here: ContactsStore cannot resolve ME —
        // I am not my own contact — so it logged "author not resolvable" and gave up, every launch,
        // forever. Observed on device: four refs authored by this account, all bailing, while
        // friend-authored refs in the same sweep sent their asks fine.
        //
        // There is nothing to ask for. If I still hold the plaintext I can re-seal it locally to the
        // CURRENT recipient set, which is exactly what the request would have asked a peer to do.
        if authorShort.isEmpty || myNodeHex.lowercased().hasPrefix(authorShort.lowercased()) {
            guard let engine, MediaStore.shared.has(ref) else {
                // NO PLAINTEXT ON *THIS* DEVICE — which on a multi-device account is not the same as
                // "there is nothing to ask for". It means asking the device that does have it.
                //
                // This used to log and give up, on the reasoning above that my own media needs
                // nobody's permission. True of the ACCOUNT, false of the DEVICE: a post made on the
                // phone leaves the Mac holding no bytes at all, so every ask for it died right here —
                // including the one behind "Notify me when it's back", which therefore did nothing
                // whatsoever on the one platform where the media was actually missing. The ask is the
                // ordinary frame-3 media request, which now reaches my own devices (see askForMedia)
                // and, on arrival, also prompts them to re-check the relay copy
                // (`reverifyBackupAfterDirectAsk`) — so a stored copy that went bad gets repaired at
                // the source rather than just streamed peer-to-peer this once.
                HavenLog.sync("media-wanted \(ref.prefix(10)): MINE but no plaintext here — asking my other devices")
                MediaWantedStore.shared.add(ref, manual: manual)
                mediaReqCircle[ref] = circleId
                var ask = Data(myNodeHex.utf8); ask.append(Data(ref.utf8))
                liveDeliverToMyDevices(3, ask)
                nearbyBroadcast(3, ask)
                return
            }
            HavenLog.sync("media-wanted \(ref.prefix(10)): MINE — re-sealing locally, no peer needed")
            MediaBackupQueue.shared.enqueue(ref, circleId: circleId, engine: engine, priority: true)
            return
        }
        guard let authorHex = ContactsStore.shared.idHex(forNodePrefix: authorShort) else {
            HavenLog.sync("media-wanted \(ref.prefix(10)): author not resolvable — cannot ask")
            return
        }
        MediaWantedStore.shared.add(ref, manual: manual)
        var f = Data(myNodeHex.utf8)
        lpAppend(&f, Data(ref.utf8))
        lpAppend(&f, Data(circleId.utf8))
        lpAppend(&f, Data(postId.utf8))
        sendCallFrame(31, f, to: authorHex)
        HavenLog.sync("media-wanted \(ref.prefix(10)) → author \(authorHex.prefix(8))")
    }

    /// Author side: someone wants media from a post of mine that a relay no longer holds. If I still
    /// have the original, put it back on a relay we share and tell them when it lands.
    ///
    /// This is the point of the feature: media stays reachable for as long as its AUTHOR keeps a
    /// copy, rather than for as long as a relay's retention window.
    private func handleMediaWanted(_ payload: Data) {
        guard payload.count > 64, let engine else { return }
        let from = String(data: payload.prefix(64), encoding: .utf8) ?? ""
        guard from.count == 64, isContact(from) else { return }   // only my circle may ask
        let body = payload.subdata(in: (payload.startIndex + 64)..<payload.endIndex)
        var off = 0
        guard let refD = lpRead(body, &off), let cidD = lpRead(body, &off), let pidD = lpRead(body, &off) else { return }
        let ref = String(data: refD, encoding: .utf8) ?? ""
        let circleId = String(data: cidD, encoding: .utf8) ?? ""
        let postId = String(data: pidD, encoding: .utf8) ?? ""
        guard !ref.isEmpty, !circleId.isEmpty else { return }
        // Only serve a circle they're actually in — a request names a circle, and naming one is not
        // the same as belonging to it.
        guard memberHexes(circleId: circleId).contains(where: { $0.hasPrefix(from.prefix(16)) }) else {
            HavenLog.sync("media-wanted \(ref.prefix(10)) from \(from.prefix(8)) — not a member of \(circleId.prefix(12)), ignoring")
            return
        }
        guard MediaStore.shared.has(ref) else {
            HavenLog.sync("media-wanted \(ref.prefix(10)) from \(from.prefix(8)) — I don't hold it either")
            return
        }
        // Holding the SEALED blob is not enough to repair it. An asker who cannot open a blob is,
        // almost always, not one of its recipients — media is sealed once to a fixed list and never
        // re-sealed, so anyone who joined later is permanently excluded. Fixing that needs a FRESH
        // seal, which needs the PLAINTEXT. Re-uploading a sealed copy someone else produced puts the
        // very same recipient list back and then answers "it's back" — true, and useless: the asker
        // re-fetches identical bytes, fails identically, and asks again forever. Only the device that
        // still holds the original can repair this; stay quiet so the ask reaches one that can.
        guard MediaStore.shared.hasLocalFile(ref) else {
            HavenLog.sync("media-wanted \(ref.prefix(10)) from \(from.prefix(8)) — I hold only a SEALED copy, not the plaintext; cannot re-seal, not answering")
            return
        }
        // BOUNDED. Re-uploading a whole blob is expensive and TRIGGERED BY SOMEONE ELSE, so an
        // unbounded version lets any circle member spend my upload bandwidth by asking repeatedly,
        // and lets concurrent asks for one ref each start their own upload. Not the sync-tick shape
        // of the roster leak, but the same class: an attacker-triggered unbounded network operation.
        //
        // A repeat ask inside the cooldown is ANSWERED from the earlier upload rather than ignored —
        // cheaper and also honest, since the blob really is back on the relay.
        if mediaWantedInFlight.contains(ref) {
            HavenLog.sync("media-wanted \(ref.prefix(10)): already uploading — \(from.prefix(8)) will get the reply")
            return
        }
        // A repeat ask is answered from the earlier upload — but ONLY once this ref has actually
        // been RE-SEALED at least once in this session. The 10-minute timer alone could swallow the
        // very first repair: a peer that could not open a blob asked, we had served that ref minutes
        // earlier for an unrelated reason, and we replied "it's back" without re-sealing. Nothing
        // changed, they re-fetched identical bytes, failed identically, and asked again — so whether
        // a photo ever got repaired depended on where its ask landed in the window, which reads as
        // "some media loads, some doesn't, at random". A ref we HAVE re-sealed is genuinely as good
        // as it will get until the circle changes, so caching that answer is honest and bounded.
        if !mediaResealedThisSession.contains(ref) {
            HavenLog.sync("media-wanted \(ref.prefix(10)): never re-sealed this session — repairing rather than answering from cache")
        } else if let at = mediaWantedServedAt[ref], Date().timeIntervalSince(at) < 600 {
            HavenLog.sync("media-wanted \(ref.prefix(10)): served recently — answering \(from.prefix(8)) without re-uploading")
            sendMediaAvailable(ref: ref, circleId: circleId, postId: postId, to: from)
            return
        }
        HavenLog.sync("media-wanted \(ref.prefix(10)) from \(from.prefix(8)) — re-uploading to a shared relay")
        mediaWantedInFlight.insert(ref)
        Task { @MainActor in
            defer { self.mediaWantedInFlight.remove(ref) }
            // reseal: a peer asking means THEY cannot open it. Re-uploading the cached seal would
            // put back bytes addressed to the same recipients that already excluded them.
            let ok = await SharedStore.backup(ref: ref, circleId: circleId, engine: engine, force: true, reseal: true)
            guard ok else {
                HavenLog.sync("media-wanted \(ref.prefix(10)): re-upload failed — they'll re-ask")
                return
            }
            self.mediaWantedServedAt[ref] = Date()
            self.mediaResealedThisSession.insert(ref)
            if self.mediaWantedServedAt.count > 500 { self.mediaWantedServedAt.removeAll() }
            if self.mediaResealedThisSession.count > 1000 { self.mediaResealedThisSession.removeAll() }
            self.sendMediaAvailable(ref: ref, circleId: circleId, postId: postId, to: from)
            HavenLog.sync("media-wanted \(ref.prefix(10)): back on a relay, told \(from.prefix(8))")
        }
    }

    /// Refs genuinely RE-SEALED since launch. The serve cache may only answer for these: a ref we
    /// have never re-sealed has nothing to answer WITH, and saying "it's back" about bytes we did
    /// not touch is what let a broken photo stay broken while both sides reported success.
    private var mediaResealedThisSession = Set<String>()

    /// Refs currently being re-uploaded, and when each was last served — see the bounding note above.
    private func sendMediaAvailable(ref: String, circleId: String, postId: String, to peer: String) {
        var f = Data(myNodeHex.utf8)
        lpAppend(&f, Data(ref.utf8))
        lpAppend(&f, Data(circleId.utf8))
        lpAppend(&f, Data(postId.utf8))
        sendCallFrame(32, f, to: peer)
    }

    /// Author-side push-ahead: a FRESH post's blob just reached a relay (MediaBackupQueue priority
    /// lane) — proactively tell the whole circle with the SAME frame-32 shape as the ask-back
    /// reply (sendCallFrame covers iroh + the frame-9 relay forward + the HTTP live lane), plus a
    /// silent push so a backgrounded member wakes and prefetches. This is what makes media drop in
    /// WITH the post instead of on the recipient's next 90s sweep. postId is best-effort (a
    /// deep-link nicety); the receiver keys on the ref.
    func announceMediaLanded(ref: String, circleId: String) {
        guard engine != nil else { return }
        let post = messages(in: circleId).first(where: { item in
            // An original is there for whoever asks for it; announcing it made every device load it.
            item.isMe && !MediaVariants.allOriginals(in: item.media).contains(ref) && (item.media.contains(ref)
                          || MediaVariants.allThumbs(in: item.media).contains(ref)
                          || MediaVariants.allPosters(in: item.media).contains(ref))
        })
        // Only a FRESH post's media is news. The upload lane's "just queued" test also matched old
        // media re-uploaded because one friend asked for it (media-wanted re-seal) — and then woke
        // EVERY member with a push plus call-lane frames to all their devices, per blob: hundreds
        // of silent pushes to a circle while a friend scrolled an old feed. The asker is answered
        // on its own path; the rest of the circle doesn't need to hear about a years-old photo.
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        guard let post, nowMs &- post.createdAt < 600_000 else { return }
        let postId = post.id
        var f = Data(myNodeHex.utf8)
        lpAppend(&f, Data(ref.utf8))
        lpAppend(&f, Data(circleId.utf8))
        lpAppend(&f, Data(postId.utf8))
        for member in memberHexes(circleId: circleId) {
            sendCallFrame(32, f, to: member)
            PushManager.shared.wake(member, ciphertext: nil, event: nil, silent: true)
        }
        HavenLog.sync("media-landed \(ref.prefix(10)) announced to circle \(circleId.prefix(12))")
    }

    /// Requester side: media I asked about is back. Notify with a deep link straight to the post.
    private func handleMediaAvailable(_ payload: Data) {
        guard payload.count > 64 else { return }
        let from = String(data: payload.prefix(64), encoding: .utf8) ?? ""
        guard from.count == 64, isContact(from) else { return }
        let body = payload.subdata(in: (payload.startIndex + 64)..<payload.endIndex)
        var off = 0
        guard let refD = lpRead(body, &off), let cidD = lpRead(body, &off), let pidD = lpRead(body, &off) else { return }
        let ref = String(data: refD, encoding: .utf8) ?? ""
        let circleId = String(data: cidD, encoding: .utf8) ?? ""
        let postId = String(data: pidD, encoding: .utf8) ?? ""
        // "It's on a relay, fetch it there" is no use to a device that knows no relay for this circle.
        // The requestMedia below asks the author directly; also nudge them to re-announce their relay.
        if !SharedStore.hasMailbox(circleId) { nudgeAuthorToAnnounceRelay(circleId: circleId, author: from) }
        guard MediaWantedStore.shared.isWanted(ref) else {
            // Not something we asked for → an author's push-ahead announce (their fresh post's
            // media just landed on a relay). Prefetch it anyway — bounded, deduped, and
            // data-saver aware (videos stay tap-to-play under super data saver). No notification:
            // the POST's banner is the news; this is just its media arriving on time.
            guard !MediaStore.isSynthetic(ref), !MediaStore.shared.has(ref),
                  !EvictedMediaStore.shared.contains(ref) else { return }
            if SettingsStore.shared.dataSaverActive,
               !(ref.hasPrefix("img_") || ref.hasPrefix("i:") || ref.hasPrefix("aud_")
                 || ref.hasPrefix("a:") || ref.hasPrefix("file_")) { return }
            let nowMs = now()
            if let last = announcedMediaAt[ref], nowMs &- last < 60_000 { return }
            announcedMediaAt[ref] = nowMs
            if announcedMediaAt.count > 500 { announcedMediaAt.removeAll() }
            MediaFetchBackoff.clear(ref)   // it's on a relay NOW — restart any parked schedule
            waitingForSenderMedia.remove(ref)
            requestMedia(ref, circleId: circles.contains(where: { $0.id == circleId }) ? circleId : nil)
            HavenLog.sync("media-available \(ref.prefix(10)): announced by \(from.prefix(8)) — prefetching")
            return
        }
        // Take the manual flag BEFORE clear() drops it.
        let personAsked = MediaWantedStore.shared.takeManual(ref)
        MediaWantedStore.shared.clear(ref)
        unavailableMedia.remove(ref)
        waitingForSenderMedia.remove(ref)
        MediaFetchBackoff.clear(ref)
        EvictedMediaStore.shared.clear(ref)
        requestMedia(ref)   // pull it now, while we know it's there
        // Silent unless the user personally asked. The held-but-unreadable sweep asks on its own,
        // for media the user has never heard of — a night of automatic repair arriving as a stack of
        // "X put back the media you asked for" is the report this fixes. The fetch above still runs;
        // what a user wants is the picture to appear, which it does either way.
        guard personAsked else {
            HavenLog.sync("media-wanted \(ref.prefix(10)): author says it's back — fetching (automatic, no notification)")
            return
        }
        let who = ContactsStore.shared.name(forNodePrefix: from) ?? "Someone"
        NotificationManager.shared.notify(
            title: "Media is available again",
            body: "\(who) put back the media you asked for.",
            dedupeKey: "media-back-\(ref)",
            deepLink: postId.isEmpty ? nil : "haven://p/\(circleId)/\(postId)")
        HavenLog.sync("media-wanted \(ref.prefix(10)): author says it's back — fetching")
    }

    /// My OWN other devices' node ids (excluding this one and my account id) — who to tell when a
    /// ringing call has been handled here. Empty until their roster is known, which is the honest
    /// answer: with no roster there is no way to address them.
    func myOtherDeviceHexes() -> [String] {
        guard engine != nil else { return [] }
        let mine = myDeviceNodeHex.lowercased()
        let account = myNodeHex.lowercased()
        return cachedDeviceIds(account)
            .map { $0.lowercased() }
            .filter { $0 != mine && $0 != account }
    }

    func sendCallFrame(_ type: UInt8, _ payload: Data, to nodeHex: String) {
        // `seal_media` can only seal to a recipient it can RESOLVE to a bundle: our own account, a
        // circle member, or a known device bundle. If none match it throws and this guard drops the
        // frame silently — nothing is transmitted and nothing is recorded. For an ACCEPT (11) that is
        // indistinguishable from the network eating it: the callee has already flipped itself in-call,
        // so it looks connected while the caller waits out the full invite timer. Say so.
        // SEALING RUNS OFF THE MAIN ACTOR. This is per-frame crypto, and ICE emits a candidate
        // frame per candidate — dozens during setup, each one previously sealing on the main
        // thread while the user was tapping mute/video/flip. Combined with the AVCaptureSession
        // work (now also off-main, see WebRTCCall.captureQueue) that is what made in-call controls
        // feel dead. The hop back for delivery keeps send ordering on one actor as before.
        guard let engine else { return }
        // A call is the user saying "this person, now": a peer sitting in a 2–30 min dial backoff from
        // earlier failures must be tried immediately, not when the cooldown happens to expire.
        if CallDialPolicy.forgivesBackoff(type) { forgiveDials(accountHex: nodeHex) }
        Task.detached(priority: .userInitiated) {
            // ONE SEAL PER DEVICE. A frame sealed to the callee's ACCOUNT key opens only on a device
            // that holds that key — a linked device that never received the seed (every browser, and
            // any device linked the seedless way) got the frame and could not open it, so it never
            // rang. Each device the account's signed roster names gets its own copy, sealed to that
            // device's key and addressed to its id; an account with no known devices, and any device
            // whose key is not known yet, keeps the account-sealed frame. Desktop parity:
            // `Engine::send_call_frame`.
            let accountSealed = await engine.run {
                try? $0.sealCallFrame(recipientNodeHex: nodeHex, frameType: type, data: payload)
            }
            let known = await engine.run { $0.deviceNodeIdsFor(accountHex: nodeHex) }
            let dests = known.isEmpty ? [nodeHex] : known
            var sent = 0
            for dest in dests {
                var sealed = accountSealed
                if dest.lowercased() != nodeHex.lowercased() {
                    let own = await engine.run {
                        try? $0.sealCallFrame(recipientNodeHex: dest, frameType: type, data: payload)
                    }
                    if let own, !own.isEmpty { sealed = own }
                }
                guard let sealed, !sealed.isEmpty else { continue }
                await MainActor.run { FeedStore.shared.deliverSealedCallFrame(type, sealed, to: dest) }
                sent += 1
            }
            if sent == 0 {
                HavenLog.call("call frame type=\(type) NOT SENT to \(nodeHex.prefix(8)) — seal failed (recipient unresolvable: \(known.count) known device id(s))")
            }
        }
    }

    /// Fan a SEALED call frame out over every transport. Split from `sendCallFrame` so the crypto
    /// can happen off the main actor while delivery stays serialized here.
    fileprivate func deliverSealedCallFrame(_ type: UInt8, _ sealed: Data, to nodeHex: String) {
        let wire = frame(type, sealed)
        sendIroh(type, sealed, to: nodeHex)
        // Cross-NAT fallback: hop the same SEALED frame LIVE through the circle relays (frame 9 — the
        // relay host unwraps + sends it onward over its own connections). The nearby originateRelay
        // flood never leaves the room, so a callee whose direct dial back to the caller failed had
        // NO way to deliver the ACCEPT — the push rang her, but the answer died in the NAT. The relay
        // only ever handles the sealed blob; it cannot read or alter the signaling.
        var dests = engine == nil ? [] : cachedDeviceIds(nodeHex)
        if !dests.contains(where: { $0.lowercased() == nodeHex.lowercased() }) { dests.append(nodeHex) }
        if dests.count <= 1 {
            for h in deviceHints(for: nodeHex) where !dests.contains(where: { $0.lowercased() == h }) {
                dests.append(h)
                if dests.count >= 3 { break }
            }
        }
        originateRelayInternet(dests: dests, inner: wire)
        guard CallDialPolicy.usesCallMailbox(type) else { return }
        // HTTP live-lane: account + roster devices only (avoid flooding every historical hint).
        let liveDests = dests
        // ONLY circles the destination is actually in.
        //
        // This passed EVERY circle, and uploadLiveCallFrames loops circles x dests x relays — so one
        // sealed call frame became ~60 HTTP PUTs on a device in 10 circles with 6 destinations.
        // Measured as a 110-line burst of `live-call http-put OK` in an otherwise quiet minute, and
        // it is the largest remaining radio user after the fan-out floor landed.
        //
        // A PUT into a circle the destination is not a member of is waste BY DEFINITION: they cannot
        // read that circle's mailbox, so the frame can never be ingested from it. This narrows the
        // work without narrowing reachability — every circle that could actually carry the frame is
        // still used, which is what makes the cross-NAT ACCEPT fallback work.
        //
        // Falls back to every circle if membership cannot be resolved, so an unknown roster degrades
        // to the old behaviour rather than dropping the call's answer.
        let me = nodeHex.lowercased()
        let member = self.circles.map(\.id).filter { cid in
            cachedMembers(cid).contains { $0.lowercased() == me }   // members cache — no engine lock on main (0.49s park at +12s of launch)
        }
        let cids = member.isEmpty ? self.circles.map(\.id) : member
        Task { await SharedStore.uploadLiveCallFrames(circleIds: cids, dests: liveDests, frame: wire) }
    }

    /// Originate a frame-9 live forward of `inner` to `dests` via up to 3 adopted INTERNET relays
    /// (same wire format as emitRelay, but sent over iroh to the relay host instead of flooded to
    /// the nearby mesh). The host's handleRelay forwards `inner` to each dest it can reach.
    private func originateRelayInternet(dests: [String], inner: Data) {
        let destBytes = dests.compactMap { nodeIdBytes($0) }
        guard !destBytes.isEmpty else { return }
        let id = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        seenRelay.insert(id.map { String(format: "%02x", $0) }.joined())   // don't reprocess our own
        var p = Data()
        p.append(id)
        p.append(Self.relayTTL)
        p.append(UInt8(min(destBytes.count, 255)))
        for d in destBytes.prefix(255) { p.append(d) }
        p.append(inner)
        let myAcct = AccountStore.currentNodeHex().lowercased()
        let myDev = myDeviceNodeHex.lowercased()
        var sent = 0
        for relayHex in RelayMailboxStore.shared.allRelays() {
            let h = relayHex.lowercased()
            if h.hasPrefix("s3:") || h == myAcct || h == myDev { continue }
            sendIroh(9, p, to: relayHex)
            sent += 1
            if sent >= 3 { break }
        }
    }

    /// Notify a callee via push that a call is coming in (so they're alerted even if the app
    /// isn't foregrounded). A sealed "Incoming call" banner the NSE decrypts. (True ring-from-
    /// killed needs a VoIP push — a follow-on.)
    func pushCallInvite(to nodeHex: String, callerName: String) {
        guard let engine else {
            HavenLog.call("pushCallInvite SKIPPED for \(nodeHex.prefix(8)) — no engine yet")
            return
        }
        // Seal {caller name, caller node id} to the callee. Their PushKit handler decrypts it and
        // shows the system incoming-call screen via CallKit (ring-from-killed). Worker stays blind.
        let json = (try? JSONSerialization.data(withJSONObject: ["t": callerName, "h": myNodeHex, "ts": PushReplayGuard.currentMs()])) ?? Data()
        Task { @MainActor in
            let sealed = await engine.run { try? $0.sealSignedNotification(recipientNodeHex: nodeHex, data: json) }
            // A nil seal still rings (the callee falls back to "Someone"), but it means the recipient
            // bundle didn't resolve — worth knowing, since that same lookup gates the call frames.
            if sealed == nil { HavenLog.call("pushCallInvite: seal FAILED for \(nodeHex.prefix(8)) — ringing unnamed") }
            PushManager.shared.callPush(to: nodeHex, ciphertext: sealed?.base64EncodedString())
        }
    }

    // MARK: - Mesh relay  [9] payload = [msgId(16)][ttl(1)][destCount(1)][dest×32…][inner frame]
    // Lets an internet-connected nearby peer forward a sealed frame it can't read toward
    // its destination. The routing header is cleartext (dest ids + msg id + ttl); the
    // wrapped payload stays end-to-end encrypted. Relays never decrypt — they just route.

    private static let relayTTL: UInt8 = 4
    private var seenRelay = Set<String>()

    /// Originate a relayable copy of a frame, flooded over the nearby mesh.
    private func originateRelay(dests: [String], inner: Data) {
        var id = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        seenRelay.insert(id.map { String(format: "%02x", $0) }.joined())
        emitRelay(msgId: &id, ttl: Self.relayTTL, dests: dests, inner: inner)
    }

    private func emitRelay(msgId: inout Data, ttl: UInt8, dests: [String], inner: Data) {
        let destBytes = dests.compactMap { nodeIdBytes($0) }
        guard !destBytes.isEmpty else { return }
        var p = Data()
        p.append(msgId)
        p.append(ttl)
        p.append(UInt8(min(destBytes.count, 255)))
        for d in destBytes.prefix(255) { p.append(d) }
        p.append(inner)
        nearby?.broadcast(frame(9, p), class: .control)
    }

    private func handleRelay(_ payload: Data) {
        guard payload.count >= 18 else { return }
        let s = payload.startIndex
        var msgId = payload.subdata(in: s..<(s + 16))
        let key = msgId.map { String(format: "%02x", $0) }.joined()
        guard !seenRelay.contains(key) else { return }   // dedup / loop protection
        seenRelay.insert(key)
        if seenRelay.count > 2000 { seenRelay.removeAll() }
        let ttl = payload[s + 16]
        let destCount = Int(payload[s + 17])
        var off = 18
        guard payload.count >= off + destCount * 32 else { return }
        var dests: [String] = []
        for _ in 0..<destCount {
            dests.append(nodeHex(payload.subdata(in: (s + off)..<(s + off + 32))))
            off += 32
        }
        let inner = payload.subdata(in: (s + off)..<payload.endIndex)
        guard !inner.isEmpty else { return }

        let me = myNodeHex
        // If it's for me, process it as a normal inbound frame.
        if dests.contains(me) {
            handleInbound(inner, viaNearby: true)
        }
        // Forward to any other destinations we can reach, and keep it hopping nearby.
        guard ttl > 0 else { return }
        for dest in dests where dest != me {
            sendRaw(inner, to: dest)            // over the internet, if we can reach them
        }
        emitRelay(msgId: &msgId, ttl: ttl - 1, dests: dests, inner: inner)   // re-flood nearby
    }

    /// Send an already-framed payload as-is (used to forward relayed frames).
    private func sendRaw(_ framed: Data, to nodeHex: String) {
        guard let node else { return }
        Task { [weak self] in
            do {
                try await node.sendToNode(nodeIdHex: nodeHex, payload: framed)
                await MainActor.run { self?.lastSendError = nil }
            }
            catch { await MainActor.run { self?.lastSendError = error.localizedDescription } }
        }
    }

    private func nodeIdBytes(_ hexStr: String) -> Data? {
        guard hexStr.count == 64 else { return nil }
        var d = Data(); var i = hexStr.startIndex
        while i < hexStr.endIndex {
            let j = hexStr.index(i, offsetBy: 2)
            guard let b = UInt8(hexStr[i..<j], radix: 16) else { return nil }
            d.append(b); i = j
        }
        return d
    }

    // The circle each in-flight media ref was requested for — so when a peer delivers it we re-mirror
    // the blob to THAT circle's relay (sealing under the right circle), making friends' media durable.
    private var mediaReqCircle: [String: String] = [:]

    // MARK: - Media transfer  [3] request(ref) → [4] sealed media back

    /// Ask contacts for any media our feed references but we don't hold the bytes for.
    /// Actively (re-)request one media ref from every contact, nearby, and the shared
    /// store. Safe to call repeatedly — re-sent chunks just fill the gaps a lossy transfer
    /// left, which is what large videos need (one dropped chunk otherwise hangs forever).
    /// `circleId` names the circle the ref belongs to — it defaults to the active one, but a DM thread
    /// must pass its own: the active circle is whatever feed is behind the conversation, and using it
    /// would re-mirror a DM's media to the wrong circle's relay.
    func requestMedia(_ ref: String, circleId: String? = nil) {
        guard let engine, !MediaStore.isSynthetic(ref), !MediaStore.shared.has(ref) else { return }
        #if os(iOS)
        // Pocketed: refuse. Peer mesh ask + URLSession restore outlive the wake completion and
        // are what still racked multi-hour Background after the 1.4.1/1.4.2 parks. Media lands
        // when the user opens the app (or via NSE app-group prefetch).
        guard appIsForeground else { return }
        #endif
        let circle = circleId ?? activeCircleId
        mediaReqCircle[ref] = circle   // remember the circle so a peer-delivered blob re-mirrors correctly
        let myHex = myNodeHex
        var payload = Data(myHex.utf8); payload.append(Data(ref.utf8))
        // Always include the ref's OWN circle, even if it isn't in `circles` yet — a DM's relay copy
        // lives under its dm: circle, and restoring only from the circles list would skip it.
        var circleIds = circles.map { $0.id }
        if !circleIds.contains(circle) { circleIds.append(circle) }
        // RELAY FIRST, peers only on a miss. This used to fire the peer ask AND the relay restore
        // together, so every view of a missing photo (and every frame-32 "it's on the relay now")
        // also made every holder start streaming it — the relay copy won the race and the peer
        // streams were pure waste, on phones that may have been in a call. A partial in flight
        // still resumes straight away (frame 33 carries only the missing windows).
        // Media is mirrored to every known relay, so ANY circle's mailbox can hold it (restore walks
        // them all) — the same test the missing-media sweep uses.
        let circleHasRelay = circleIds.contains { SharedStore.hasMailbox($0) }
        guard circleHasRelay, incoming[ref] == nil else {
            if !circleHasRelay {
                // No relay known for any circle: nothing can be fetched from a relay, so the placeholder
                // must not imply the SENDER is at fault. The author is asked directly (below) — a
                // relay-less device is re-asked straight away, so they reach "hints exhausted" and
                // stream — and nudged to re-announce their relay when their hint arrives
                // (`handleMediaAvailable`, `NoRelayMediaPolicy`).
                noteMediaFindingRelay(ref)
            }
            if mayDirectAsk(ref, circleHasRelay: circleHasRelay) { askForMedia(ref: ref, myHex: myHex, plain: payload) }
            return
        }
        // The author is right here: ask them now, beside the relay. With no internet the relay
        // lookup takes its whole timeout to say nothing.
        if authorIsNearby(ref), !HeavyWorkMonitor.current.suspendHeavyIO { askForMedia(ref: ref, myHex: myHex, plain: payload) }
        guard relayRestoreInFlight.insert(ref).inserted else { return }   // already on its way
        // A chunked restore raises a spinner by itself (noteRestoreProgress); make sure something
        // lowers it if the bytes stop coming.
        watchTransfer(ref, markUnavailableOnStall: false)
        Task { @MainActor in
            defer { self.relayRestoreInFlight.remove(ref); self.sweepHeldBackMedia(soon: !self.smallMediaRefs.contains(ref)) }
            if await SharedStore.restore(ref: ref, circleIds: circleIds, engine: engine) != nil {
                mediaArrived(ref); MediaFetchBackoff.clear(ref)
                QaMediaStats.bump("received_via_relay")
                autoSaveReceived(ref)   // media-only: MediaArrivals re-renders the tiles, no feed rebuild
            } else if !MediaStore.shared.has(ref), self.mayDirectAsk(ref, circleHasRelay: true) {
                self.askForMedia(ref: ref, myHex: myHex, plain: payload)
            }
        }
    }

    // MARK: - Friends who are right here

    private func isNearbyFriend(_ hex: String) -> Bool {
        hex != myNodeHex && isContact(hex) && (nearby?.isConnected(account: hex) ?? false)
    }

    private func authorIsNearby(_ ref: String) -> Bool {
        guard let short = mediaRefAuthor[ref], short != Self.selfAuthorMark,
              let hex = ContactsStore.shared.idHex(forNodePrefix: short) else { return false }
        return isNearbyFriend(hex)
    }

    private var lastLookForNearbyMs: UInt64 = 0
    /// Search for nearby phones for a while: when I share something large, and when something fresh
    /// is not on a relay yet. Searching stops by itself, which left two phones side by side unaware
    /// of each other. At most once a minute, in the foreground, and never while heavy work is held.
    func lookForNearby(seconds: TimeInterval = 45) {
        let nowMs = now()
        guard appIsForeground, !HeavyWorkMonitor.current.suspendHeavyIO,
              nowMs &- lastLookForNearbyMs > 60_000 else { return }
        lastLookForNearbyMs = nowMs
        nearby?.nudgeDiscovery(parkAfter: seconds, evenIfConnected: true)
    }

    /// Requester patience (`HeavyWorkPolicy.mayDirectAskAfterRelayMiss`): may a relay miss for `ref`
    /// fall through to asking peers directly right now?
    private func mayDirectAsk(_ ref: String, circleHasRelay: Bool) -> Bool {
        let nowMs = now()
        let age = mediaRefBornAt[ref].map { nowMs >= $0 ? nowMs &- $0 : 0 }
        let ok = HeavyWorkPolicy.mayDirectAskAfterRelayMiss(
            small: smallMediaRefs.contains(ref), circleHasRelay: circleHasRelay, ageMs: age,
            userInitiated: false, holderNearby: authorIsNearby(ref), HeavyWorkMonitor.current)
        // A fresh item the relay does not have yet may be on a phone in this room: look for it.
        if !ok, !authorIsNearby(ref) { lookForNearby() }
        if !ok { HavenLog.relay("MEDIA-FETCH ref=\(ref.prefix(10)): relay miss — waiting for the relay, not asking peers (\(HeavyWorkMonitor.current.suspendHeavyIO ? HeavyWorkMonitor.current.reason : "fresh"))") }
        return ok
    }
    /// Thumb / poster / preview refs seen by the feed scan — ≤32 KB, exempt from the heavy-I/O gate.
    private var smallMediaRefs = Set<String>()

    // MARK: - Missing-media fetch lanes (fresh vs old)
    //
    // FRESH lane: refs referenced by events created < 5 min ago retry on a fast bounded backoff
    // (5s → 10s → 20s → 45s → 90s, then every 90s while still fresh) on their OWN 5s timer — so a post's media drops in
    // seconds after the author's upload lands, instead of waiting out a flat 90s throttle. The
    // fresh state is in-memory: freshness itself expires in minutes.
    //
    // OLD lane: everything else grows 90s → 5m → 30m → 6h (mirror of MediaBackupBackoff), with
    // the schedule PERSISTED so a relaunch doesn't snap a long-dead ref back to the tight cadence
    // — that reset was a steady heat source on every open. After the last round the ref moves to
    // `unavailableMedia` (the placeholder's Retry / Ask-for-it-back state); a tap retry or a fresh
    // ingest of the same ref restarts the schedule.
    private static let freshEventMs: UInt64 = 5 * 60_000
    /// Older than this and a newly-ingested post is BACKFILL (archive import / history sync), not
    /// news — its full-size media prefetch becomes lazy. See the `backfill` gate in `scan`.
    /// A week is comfortably past anything the live feed treats as recent, so normal posting and
    /// normal catch-up after a few days offline are untouched.
    private static let backfillLazyMs: UInt64 = 7 * 24 * 60 * 60 * 1000
    private var fastReq: [String: (n: Int, due: UInt64)] = [:]
    private var fastMediaTimer: Timer?
    /// Refs whose spent backoff has already been given its one free attempt this launch, and how many
    /// such attempts are left overall — see the `exhausted` branch in `requestMissingMedia`.
    private var retriedExhaustedThisLaunch: Set<String> = []
    private var exhaustedRetryBudget = 24
    /// Last resume ask per ref with a live, growing partial — the heartbeat that keeps a peer transfer
    /// moving once the sender's one-pass serve ends. See the in-flight branch in `requestMissingMedia`.
    private var resumeAskAt: [String: UInt64] = [:]
    private var thumbReqAt: [String: UInt64] = [:]   // thumbs: plain 90s throttle, no lanes
    private var lastMediaScanMs: UInt64 = 0
    /// Rotating pointer over non-active circles — one extra circle scanned per pass (bounded),
    /// covering them all across successive passes.
    private var otherCircleScanIdx = 0

    /// Keep the fresh-lane 5s timer armed exactly while fresh refs are still retrying.
    private func armFastMediaTimer(_ active: Bool) {
        if active {
            #if os(iOS)
            // Never arm while pocketed — a 5s media retry loop under a wake assertion is the
            // residual that still showed multi-hour Background after 1.4.1/1.4.2.
            guard appIsForeground else { return }
            #endif
            guard fastMediaTimer == nil else { return }
            fastMediaTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    #if os(iOS)
                    guard self.appIsForeground else {
                        self.armFastMediaTimer(false)
                        return
                    }
                    #endif
                    self.lastMediaScanMs = 0   // the fresh lane bypasses the 2s scan gate
                    self.requestMissingMedia()
                }
            }
        } else {
            fastMediaTimer?.invalidate()
            fastMediaTimer = nil
        }
    }

    /// Run a media-prefetch pass now, because the network just got better.
    ///
    /// Low-data mode suppresses media prefetch on a constrained link (`docs/SATELLITE-DESIGN.md` §5).
    /// Without this, the bytes that were held back wait for whatever happens to refresh the feed
    /// next — which, for someone who put their phone away off-grid and pulled it out again in
    /// coverage, can be a long time. This is the moment the deferred half of a satellite post
    /// completes itself, so it fires on the transition rather than on a timer.
    ///
    /// Cheap and idempotent: `requestMissingMedia` already skips refs that are present, in flight,
    /// or deliberately evicted.
    func nudgeMediaPrefetchNow() {
        requestMissingMedia()
        // Both halves of a deferred post complete here. Receiving is `requestMissingMedia` above;
        // SENDING is the backup queue, which holds everything but the preview while the link is
        // ultra-constrained (`MediaBackupQueue.drain`). Without this kick the queue waits for its
        // own next pass, and the photo someone sent from a dead zone stays half-delivered after
        // they are plainly back on Wi-Fi.
        if let engine { MediaBackupQueue.shared.drainPersisted(engine: engine) }
    }

    private func requestMissingMedia() {
        #if os(iOS)
        // Pocketed: no media scan, no peer asks, no restore Tasks. slimBackgroundSync owns
        // envelopes only; media loads on the next open. Without this, ingest side-effects of a
        // push wake re-arm the 5s lane and keep the radio warm past completionHandler.
        guard appIsForeground else { return }
        #endif
        #if DEBUG
        let hasTransport = node != nil || nearby != nil || debugAssumeTransport
        #else
        let hasTransport = node != nil || nearby != nil
        #endif
        guard let engine, hasTransport else { return }
        // The scan below is O(items × media) with a stat() per ref (MediaStore.has) — cap it to
        // once per 2s on the main actor; per-ref request throttles below stay unchanged.
        let nowMs = now()
        // `&-` here and wherever the wall clock is subtracted: it can step BACKWARDS (a time
        // correction), and an unsigned `-` then traps and takes the app down. Wrapped, the gap
        // reads as "long ago".
        guard nowMs &- lastMediaScanMs > 2_000 else { sweepHeldBackMedia(); return }
        lastMediaScanMs = nowMs
        // held != readable — a blob we hold but cannot open is invisible to the scan below. Runs
        // off-main now, and rides this 2s cap instead of walking every circle's feed per call.
        verifyHeldMedia()
        let myHex = myNodeHex
        // Skip synthetic refs (geo: location pins): they carry no fetchable bytes, so counting them
        // keeps nbMediaPending pinned above 0 forever and fires a doomed restore each sweep.
        // Skip refs the user DELIBERATELY evicted (cleanup screen / local-limit sweep). Auto-refetching
        // them would silently undo the space the user just freed — they re-download only on an explicit
        // "Download" tap (downloadEvicted clears the eviction first). Still fetch media never seen yet.
        // Skip session-unopenable refs: the bytes ARE on a relay and can't be decrypted — re-pulling
        // the same bad blob every sweep repaired nothing and cost a full download each time.
        let dataSaver = SettingsStore.shared.dataSaverActive
        var missing: [String: (circleId: String, fresh: Bool, at: UInt64)] = [:]
        var thumbs: [String: String] = [:]   // thumb image ref → circle (prefetched unconditionally)
        func scan(_ item: FeedItemFfi, circleId: String) {
            let fresh = nowMs >= item.createdAt && nowMs &- item.createdAt < Self.freshEventMs
            // BACKFILL IS LAZY. A post whose creation date is far older than now did not just
            // happen — it arrived from an archive import or a history sync. Prefetching those
            // eagerly is how one member importing a back-catalogue turns into every other member
            // silently downloading gigabytes: an Instagram archive is ~370 posts / 1100 files / 1.2 GB,
            // and a viewer on the DEFAULT retention (0 = forever) expires none of it, so every last
            // byte would land on their phone the moment they opened the circle.
            //
            // Thumbs and posters below are deliberately still prefetched — they are ≤32 KB by
            // contract and are what makes the feed look right — so backfilled history renders
            // immediately as browsable tiles and the full photo/video downloads when it is actually
            // opened (`requestMedia` on tap). Fresh posts are unaffected: real news still arrives
            // eagerly, which is what makes media feel instant in a live circle.
            let backfill = nowMs >= item.createdAt && nowMs &- item.createdAt > Self.backfillLazyMs
            // Super data saver: only prefetch posters/images/audio/files — never full videos or
            // original companions. Videos download when the user taps play; originals via the menu.
            let candidates: [String] = backfill ? []
                : dataSaver ? MediaVariants.dataSaverPrefetchRefs(item.media)
                : MediaVariants.withoutOriginals(item.media)
            // NOTE: `unopenableMedia` is deliberately NOT a gate here — it gates the RELAY half of
            // `fetch` instead. The flag means "the stored copy we downloaded could not be decrypted",
            // which is a statement about a relay blob and nothing else. Excluding the ref from the
            // scan also silenced the PEER ask, which travels a different lane under a different key
            // (the account-derived own-media key) and is frequently the one that works — so a relay
            // copy sealed to a recipient set we're not in would kill an own-device transfer that was
            // actively succeeding, mid-flight, and nothing ever re-asked. Observed exactly that: a
            // peer transfer died at 823/1231 chunks the moment a relay copy failed to open.
            for ref in candidates where !MediaStore.isSynthetic(ref) && !MediaStore.shared.has(ref)
                && !EvictedMediaStore.shared.contains(ref) {
                if missing[ref] == nil || fresh { missing[ref] = (circleId, fresh, item.createdAt) }
                // Who to ask (author first) and how fresh it is (relay patience) — see askForMedia.
                noteMediaOrigin([ref], authorShort: item.authorShort, isMe: item.isMe, createdAt: item.createdAt)
            }
            // Thumb companions prefetch for EVERY post regardless of lane/data saver — ≤32KB by
            // contract, and they're what makes the loading placeholder look like the photo.
            for t in MediaVariants.allThumbs(in: item.media)
                where !MediaStore.shared.has(t) && !unopenableMedia.contains(t) {
                thumbs[t] = circleId
                noteMediaOrigin([t], authorShort: item.authorShort, isMe: item.isMe, createdAt: item.createdAt)
            }
            // PREVIEWS ride the same priority lane, and must: a preview ref is named only INSIDE its
            // marker and never listed in `item.media`, so nothing else ever asks for it. Without
            // this a satellite post arrives with a `preview:` marker pointing at bytes the receiver
            // never requests — observed exactly that, with the 8 KB preview absent while the 500 KB
            // original had been served instead.
            for v in MediaVariants.allPreviews(in: item.media)
                where !MediaStore.shared.has(v) && !unopenableMedia.contains(v) {
                thumbs[v] = circleId
                noteMediaOrigin([v], authorShort: item.authorShort, isMe: item.isMe, createdAt: item.createdAt)
            }
            // POSTERS ride the same priority lane, for the same reason: a poster is a small still,
            // not a video. It used to queue in `missing` behind the full-size clips — so the tile
            // had no poster for as long as the video backlog took, and fell back to generating one
            // locally from the received file. That is the wrong fix twice over: it is expensive
            // (every attempt costs a VideoToolbox decode session, and exhausting them is what
            // produces `-11800 / -12433 … not retrying this file`), and it is unnecessary, because
            // the sender already cut a poster and shipped it — we simply had not fetched it yet.
            // Prefetching it means the tile is right on arrival and no decode session is spent.
            for p in MediaVariants.allPosters(in: item.media)
                where !MediaStore.shared.has(p) && !unopenableMedia.contains(p) {
                thumbs[p] = circleId
                noteMediaOrigin([p], authorShort: item.authorShort, isMe: item.isMe, createdAt: item.createdAt)
            }
            for c in item.comments {
                // Same lazy rule as the post itself — a backfilled thread's attachments load on tap.
                let cands: [String] = backfill ? []
                    : dataSaver ? MediaVariants.dataSaverPrefetchRefs(c.media) : MediaVariants.withoutOriginals(c.media)
                for ref in cands where !MediaStore.isSynthetic(ref) && !MediaStore.shared.has(ref)
                    && !EvictedMediaStore.shared.contains(ref) && !unopenableMedia.contains(ref) {
                    if missing[ref] == nil || fresh { missing[ref] = (circleId, fresh, c.createdAt) }
                    noteMediaOrigin([ref], authorShort: c.authorShort, isMe: c.isMe, createdAt: c.createdAt)
                }
                for t in MediaVariants.allThumbs(in: c.media) + MediaVariants.allPosters(in: c.media)
                    where !MediaStore.shared.has(t) && !unopenableMedia.contains(t) {
                    thumbs[t] = circleId
                    noteMediaOrigin([t], authorShort: c.authorShort, isMe: c.isMe, createdAt: c.createdAt)
                }
            }
        }
        for item in items { scan(item, circleId: activeCircleId) }
        // ALL circles, newest-first, budget-bounded: rotate one NON-active circle per pass so its
        // posts prefetch too — media used to download only for the circle you were LOOKING at, so
        // switching circles always meant a wall of placeholders. DMs keep their own dedicated path
        // (requestMissingDMMedia, driven off ingest).
        let others = circles.map(\.id).filter { $0 != activeCircleId && !$0.hasPrefix("dm:") }
        if !others.isEmpty {
            otherCircleScanIdx = (otherCircleScanIdx + 1) % others.count
            let cid = others[otherCircleScanIdx]
            for item in messages(in: cid).sorted(by: { $0.createdAt > $1.createdAt }).prefix(12) {
                scan(item, circleId: cid)
            }
        }
        let circleIds = circles.map { $0.id }
        // "Media waiting" = the persistent wanted-set, not this pass's partial view. Gave-up refs
        // ("No longer available") are out until a retry clears that.
        let unavailableNow = unavailableMedia
        wantedMedia.discover(missing.keys.filter { !unavailableNow.contains($0) })
        if nowMs &- lastWantedPruneMs > 30_000 {
            lastWantedPruneMs = nowMs
            wantedMedia.prune { missing[$0] == nil
                && (MediaStore.shared.has($0) || EvictedMediaStore.shared.contains($0) || unavailableNow.contains($0)) }
        }
        publishWantedCount()
        let hasMailbox = circleIds.contains(where: { SharedStore.hasMailbox($0) })
        if smallMediaRefs.count > 5000 { smallMediaRefs.removeAll() }
        smallMediaRefs.formUnion(thumbs.keys)

        // One fetch attempt for `ref` — relay-first, then the peer ask (shared tail of both lanes).
        // RELAY-FIRST: pull the stored copy from the circle's mailbox (own hosted store → relay
        // HTTP :8674 → S3 → iroh blob, in that order inside restore). Only if there is NO mailbox,
        // or the stored copy can't be fetched, fall back to asking an online author/peer directly.
        func fetch(_ ref: String, circleId: String) {
            mediaReqCircle[ref] = circleId
            sweptCircle[ref] = circleId
            if !smallMediaRefs.contains(ref) { QaMediaStats.bump("missing_media_fetches") }
            var payload = Data(myHex.utf8)          // 64-byte requester id
            payload.append(Data(ref.utf8))
            let directAsk = { self.askForMedia(ref: ref, myHex: myHex, plain: payload) }
            // The relay's copy is present and undecryptable: re-pulling it repairs nothing and costs a
            // full download every sweep — that is what this flag is for. It bounds the RELAY half
            // only. The peer ask still goes out, because it carries different bytes under a different
            // key and is exactly the lane that can still succeed here.
            if unopenableMedia.contains(ref) {
                if self.mayDirectAsk(ref, circleHasRelay: false) { directAsk() }
                return
            }
            if hasMailbox {
                downloadingMedia.insert(ref)   // honest placeholder: an AUTO restore IS a download
                relayRestoreInFlight.insert(ref)
                // The spinner stays up through the relay AND a direct ask that follows a miss; the
                // watchdog takes it down only when no bytes have arrived for a while.
                watchTransfer(ref, markUnavailableOnStall: false)
                Task { @MainActor in
                    defer { self.relayRestoreInFlight.remove(ref); self.sweepHeldBackMedia(soon: !self.smallMediaRefs.contains(ref)) }
                    if let bytes = await SharedStore.restore(ref: ref, circleIds: circleIds, engine: engine) {
                        HavenLog.relay("MEDIA-FETCH ok ref=\(ref.prefix(10)) bytes=\(bytes) via=relay")
                        self.mediaArrived(ref)
                        QaMediaStats.bump("received_via_relay")
                        MediaFetchBackoff.clear(ref); self.fastReq[ref] = nil
                        self.autoSaveReceived(ref)
                    } else if SharedStore.takeStoppedRestore(ref) {
                        // No post shows it any more (its author made it smaller): nothing to ask anyone for.
                        self.transferWatch[ref] = nil
                        self.downloadingMedia.remove(ref)
                        return
                    // A relay REFUSED us rather than lacking the blob: publish our device roster to it
                    // and try once more. Without this the fetch degrades to a peer ask that only works
                    // while the author happens to be online — which is exactly how media a few days old
                    // became permanently unreachable while fresh media (author still around) looked fine.
                    } else if await SharedStore.healForbiddenRelays(engine: engine),
                              let bytes = await SharedStore.restore(ref: ref, circleIds: circleIds, engine: engine) {
                        HavenLog.relay("MEDIA-FETCH ok ref=\(ref.prefix(10)) bytes=\(bytes) via=relay (after roster publish)")
                        self.mediaArrived(ref)
                        QaMediaStats.bump("received_via_relay")
                        MediaFetchBackoff.clear(ref); self.fastReq[ref] = nil
                        self.autoSaveReceived(ref)
                    } else if self.mayDirectAsk(ref, circleHasRelay: true) {
                        // Relay didn't have it (or unreachable) → ask a peer. NOT for a fresh ref:
                        // the author's upload is most likely still running, and asking now is what
                        // made their phone stream the file itself (see HeavyWorkPolicy). Frame 32 or
                        // the next retry of this lane pulls it from the relay instead.
                        HavenLog.relay("MEDIA-FETCH miss ref=\(ref.prefix(10)) — relay had none, asking peers")
                        directAsk()
                    } else if !MediaStore.shared.has(ref) {
                        // Relay-first patience (or heavy work paused): nothing is downloading now. If the
                        // relays answered without it, `restore` already marked it "Waiting for sender…".
                        self.transferWatch[ref] = nil
                        self.downloadingMedia.remove(ref)
                    }
                    if !MediaStore.shared.has(ref) { self.scheduleUnreachableRetry(ref, circleId: circleId) }
                }
            } else if self.mayDirectAsk(ref, circleHasRelay: false) {
                HavenLog.relay("MEDIA-FETCH ref=\(ref.prefix(10)) no-mailbox → peer-only")
                directAsk()           // no mailbox in any circle → peer-to-peer is the only path
            }
        }

        // At most so many downloads at a time (`RestoreAdmission`), counting what earlier passes started.
        // What is held back is looked at again as soon as one of them ends (`sweepHeldBackMedia`).
        var running: [RestoreAdmission.Lane: Int] = [:]
        var onScreenRunning: [RestoreAdmission.Lane: Int] = [:]
        // A download whose post no longer names it: its author has made the video smaller since. It would hold a
        // place, and the connection, for the large copy nobody will see while the small one waits.
        for ref in relayRestoreInFlight where sweptCircle[ref] == activeCircleId && !smallMediaRefs.contains(ref)
            && missing[ref] == nil && !mediaOnScreen.contains(ref) && !isNamed(ref, in: activeCircleId) {
            SharedStore.stopRestore(ref)
        }
        for ref in relayRestoreInFlight {
            running[restoreLane(ref), default: 0] += 1
            if mediaOnScreen.contains(ref) { onScreenRunning[restoreLane(ref), default: 0] += 1 }
        }
        mediaHeldBack = false
        func admit(_ ref: String) -> Bool {
            if relayRestoreInFlight.contains(ref) { return false }   // still downloading: nothing to ask
            let lane = restoreLane(ref)
            let seen = mediaOnScreen.contains(ref)
            guard seen ? RestoreAdmission.admitsOnScreen(lane, running: running[lane, default: 0], onScreen: onScreenRunning[lane, default: 0])
                       : RestoreAdmission.admits(lane, running: running[lane, default: 0]) else {
                mediaHeldBack = true
                return false
            }
            running[lane, default: 0] += 1
            if seen { onScreenRunning[lane, default: 0] += 1 }
            return true
        }

        // FRESH lane: 5s/10s/20s/45s/90s, then every 90s until the ref stops being fresh.
        var fastActive = false
        // Full-size prefetch waits out a call / Low Power Mode / heat (thumbs above never do); the
        // gate lifting re-runs this pass (`heavyWorkLifted`), so nothing needs to stay armed.
        let prefetchSuspended = ThermalPolicy.suspendHeavyIO
        // …except what someone is looking at: that is no prefetch.
        let whilePaused = ThermalPolicy.isSeriousOrWorse ? 0 : DownloadOrder.onScreenWhilePaused(HeavyWorkMonitor.current)
        func mayLoad(_ ref: String) -> Bool {
            guard prefetchSuspended else { return true }
            guard mediaOnScreen.contains(ref) else { return false }
            if onScreenRunning[.video, default: 0] + onScreenRunning[.other, default: 0] < whilePaused { return true }
            if whilePaused > 0 { mediaHeldBack = true }
            return false
        }
        let ordered = DownloadOrder.sorted(missing.map { ref, info in
            .init(ref: ref, onScreen: mediaOnScreen.contains(ref), video: restoreLane(ref) == .video, createdAt: info.at)
        }).compactMap { w in missing[w.ref].map { (w.ref, $0) } }
        // What someone is looking at goes before all the rest, however old its post is. A free place went to the newest
        // post's next video each time, so an hour-old video on screen came after every one of them.
        let looked = ordered.filter { mediaOnScreen.contains($0.0) }, unlooked = ordered.filter { !mediaOnScreen.contains($0.0) }
        var fastBudget = ThermalPolicy.mediaBudget(8)
        func loadFresh(_ refs: [(String, (circleId: String, fresh: Bool, at: UInt64))]) {
          for (ref, info) in refs where info.fresh && mayLoad(ref) {
            let st = fastReq[ref] ?? (n: 0, due: 0)
            // No "spent" park: a fresh ref keeps its slow cadence until it stops being fresh (it
            // then ages into the old lane). See `FreshMediaLane`.
            fastActive = true
            guard nowMs >= st.due, fastBudget > 0, admit(ref) else { continue }
            fastBudget -= 1
            fastReq[ref] = (n: st.n + 1, due: nowMs + FreshMediaLane.gap(afterAttempt: st.n))
            fetch(ref, circleId: info.circleId)
          }
        }

        // OLD lane: parked entirely at .serious+ (thermal), halved budget at .fair.
        var budget = ThermalPolicy.mediaBudget(12)
        func loadOld(_ refs: [(String, (circleId: String, fresh: Bool, at: UInt64))]) {
            guard !ThermalPolicy.parkMediaRetries || whilePaused > 0 else { return }
            for (ref, info) in refs where !info.fresh && mayLoad(ref) {
                guard budget > 0 else { break }
                // AN ACTIVE PEER TRANSFER OUTRANKS THE RELAY BACKOFF.
                //
                // The ladder below is about RELAY fetches — how long to wait before re-asking a store
                // that hasn't got the bytes. A partial that is still GROWING is the opposite case: the
                // bytes are arriving. But a serve is one pass over the file and then it ends, so the
                // remainder only moves if we send another resume ask — and the backoff (or the
                // one-attempt-per-launch rule below it) silences exactly that. Observed: an own-device
                // transfer climbed 823 → 889 → 1101 of 1231 chunks and then stopped dead, with the
                // sender online and holding the rest, because nothing was left to ask again.
                //
                // Throttled per ref so this is a heartbeat, not a flood; `askForMedia` sends frame 33
                // with our bitmap, so each ask costs the sender only the windows we still lack.
                if let partial = incoming[ref], !partial.got.isEmpty, partial.got.count < partial.total {
                    let last = resumeAskAt[ref] ?? 0
                    guard nowMs &- last >= 10_000 else { continue }
                    resumeAskAt[ref] = nowMs
                    if resumeAskAt.count > 500 { resumeAskAt = resumeAskAt.filter { missing[$0.key] != nil } }
                    budget -= 1
                    // It is visibly arriving — don't leave the card claiming it never will.
                    unavailableMedia.remove(ref)
                    HavenLog.net("media resume ref=\(ref.prefix(10)): \(partial.got.count)/\(partial.total) held — re-asking for the rest")
                    var payload = Data(myHex.utf8); payload.append(Data(ref.utf8))
                    askForMedia(ref: ref, myHex: myHex, plain: payload)
                    continue
                }
                if MediaFetchBackoff.exhausted(ref) {
                    // Every round spent → the honest end state (placeholder offers Retry and
                    // Ask-for-it-back; a tap or fresh ingest clears the backoff and starts over).
                    //
                    // ONE FRESH ATTEMPT PER LAUNCH before parking it again. The schedule is persisted
                    // on purpose — resetting it on every open was a steady heat source — but the
                    // consequence was that a ref which spent its rounds was never tried again by
                    // ANYTHING: not a new app version, not a relay coming back, not a different
                    // network, not the author re-uploading. "It will never load" was literally true,
                    // and only a manual tap could change it. That is also how a bug fixed in the code
                    // stays invisible in the field: the repaired fetch path is gated shut upstream and
                    // never runs. (Found exactly that way — a stuck video sat at n=4 while the fix for
                    // it shipped underneath, untouched.)
                    //
                    // Bounded twice over: once per ref per launch (the set), and a small per-launch
                    // budget so a library full of long-dead refs can't turn a cold start into a fetch
                    // storm. The persisted schedule is deliberately NOT cleared — this is one extra
                    // attempt, not a restart of the ladder.
                    if exhaustedRetryBudget > 0, !retriedExhaustedThisLaunch.contains(ref), !admit(ref) { continue }
                    guard exhaustedRetryBudget > 0, retriedExhaustedThisLaunch.insert(ref).inserted else {
                        unavailableMedia.insert(ref)
                        if wantedMedia.arrived(ref) { publishWantedCount() }   // given up — no longer "waiting"
                        continue
                    }
                    exhaustedRetryBudget -= 1
                    budget -= 1
                    HavenLog.relay("MEDIA-FETCH ref=\(ref.prefix(10)): rounds spent — one fresh attempt for this launch")
                    // `unavailableMedia` is left alone: if this attempt works `mediaArrived` clears it,
                    // and if it doesn't the placeholder never flickered out of its honest state.
                    fetch(ref, circleId: info.circleId)
                    continue
                }
                // On screen it is asked for again within a minute; the long waits are for what nobody is looking at.
                let looking = mediaOnScreen.contains(ref) && nowMs &- (onScreenTryAt[ref] ?? 0) > 60_000
                guard MediaFetchBackoff.due(ref) || looking, admit(ref) else { continue }
                if mediaOnScreen.contains(ref) { onScreenTryAt[ref] = nowMs }
                budget -= 1
                MediaFetchBackoff.recordAttempt(ref)
                fetch(ref, circleId: info.circleId)
            }
        }
        loadFresh(looked)
        loadOld(looked)
        loadFresh(unlooked)
        loadOld(unlooked)
        if fastReq.count > 500 { fastReq = fastReq.filter { missing[$0.key] != nil } }
        armFastMediaTimer(fastActive)

        // Thumbs: no lanes, no data-saver gate, no thermal budget — a plain 90s per-ref throttle.
        for (t, cid) in thumbs {
            if let at = thumbReqAt[t], nowMs &- at < 90_000 { continue }
            guard admit(t) else { continue }
            thumbReqAt[t] = nowMs
            fetch(t, circleId: cid)
        }
        // Only the ones whose 90 s are over: emptying it let every pass ask for all of them again.
        if thumbReqAt.count > 2000 { thumbReqAt = thumbReqAt.filter { nowMs &- $0.value < 90_000 } }
    }

    /// Which of the sweep's download lanes a ref belongs to.
    private func restoreLane(_ ref: String) -> RestoreAdmission.Lane {
        if smallMediaRefs.contains(ref) { return .companion }
        return MediaKind(ref: ref) == .video ? .video : .other
    }
    /// Missing photos and videos on screen now (`MissingMediaPlaceholder`): they load first.
    private(set) var mediaOnScreen = Set<String>()
    /// Who shows each of them. The card is drawn anew when its still arrives: the new view comes before the old one goes,
    /// and the old one's leaving took the video off the list while it was in plain sight, so it loaded last.
    private var onScreenViews: [String: Set<UUID>] = [:]
    private static let someView = UUID()
    private var onScreenTryAt: [String: UInt64] = [:]
    /// The circle each ref was last fetched for by the sweep.
    private var sweptCircle: [String: String] = [:]
    /// `view` tells apart the views that show the same file; leaving without one means that nothing shows it any more.
    func setOnScreen(_ ref: String, _ on: Bool, by view: UUID? = nil) {
        guard on else {
            if let view { onScreenViews[ref]?.remove(view) } else { onScreenViews[ref] = nil }
            if onScreenViews[ref]?.isEmpty != false { onScreenViews[ref] = nil; mediaOnScreen.remove(ref) }
            return
        }
        guard !MediaStore.isSynthetic(ref) else { return }
        onScreenViews[ref, default: []].insert(view ?? Self.someView)
        guard mediaOnScreen.insert(ref).inserted else { return }
        if onScreenTryAt.count > 500 { onScreenTryAt.removeAll() }
        if sweptCircle.count > 5_000 { sweptCircle.removeAll() }
        mediaHeldBack = true
        sweepHeldBackMedia(soon: true)
    }
    /// Any post, story or comment of the circle still lists `ref`, whatever this pass chose to load.
    private func isNamed(_ ref: String, in circleId: String) -> Bool {
        messages(in: circleId).contains { $0.media.contains(ref) || $0.comments.contains { $0.media.contains(ref) } }
    }
    /// The last sweep left something waiting for a download slot.
    private var mediaHeldBack = false
    private var heldBackSweepArmed = false
    /// A download ended: give its slot to what the last sweep held back. One sweep per burst of
    /// endings, after the sweep's own 2 s limit has passed; `soon` for a full-size file or one that came on screen, when a
    /// second between two sweeps is enough: six videos one after another spent 12 seconds just waiting for the next to start.
    private func sweepHeldBackMedia(soon: Bool = false) {
        guard mediaHeldBack, !heldBackSweepArmed else { return }
        heldBackSweepArmed = true
        let since = now() &- lastMediaScanMs, wait: UInt64 = !soon ? 2_100 : since < 1_000 ? 1_200 - since : 200
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: wait * 1_000_000)
            guard let self else { return }
            self.heldBackSweepArmed = false
            if soon { self.lastMediaScanMs = 0 }
            self.requestMissingMedia()
        }
    }

    /// A relay restore that missed only because no relay could be REACHED is looked at again once the parked
    /// front door is forgiven, instead of waiting for the next sweep (minutes later).
    private var unreachableRetries: [String: Int] = [:]
    private func scheduleUnreachableRetry(_ ref: String, circleId: String) {
        let only = SharedStore.takeRestoreOnlyUnreachable(ref)
        let prior = unreachableRetries[ref] ?? 0
        guard let delayMs = NoRelayMediaPolicy.unreachableRetryDelayMs(onlyUnreachable: only, priorRetries: prior) else { return }
        unreachableRetries[ref] = prior + 1
        if unreachableRetries.count > 2000 { unreachableRetries.removeAll() }
        HavenLog.relay("MEDIA-FETCH ref=\(ref.prefix(10)): only unreachable relays — trying again in \(delayMs / 1000)s (\(prior + 1) of \(NoRelayMediaPolicy.maxUnreachableRetries))")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard let self, !MediaStore.shared.has(ref) else { return }
            self.requestMedia(ref, circleId: circleId)
        }
    }

    private func handleMediaRequest(_ payload: Data) {
        guard payload.count > 64 else { return }
        let requesterHex = String(data: payload.prefix(64), encoding: .utf8) ?? ""
        let ref = String(data: payload.dropFirst(64), encoding: .utf8) ?? ""
        guard requesterHex.count == 64, !ref.isEmpty else { return }
        // Resolved ONCE. This runs on the main actor, and the path was stat()ed twice per request —
        // here for the log line and again at the serve branch below. Harmless for one ask, not for
        // a peer draining a backlog of them.
        let localURL = MediaStore.shared.storagePath(for: ref)
        let haveLocal = localURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        HavenLog.net("media REQ ref=\(ref.prefix(20)) have=\(haveLocal) from=\(requesterHex.prefix(8))")
        // ULTRA-CONSTRAINED LINK: serve only what may cross it.
        //
        // The upload gate covered MediaBackupQueue — pushing blobs to relays — and nothing else. A
        // peer that simply ASKS for media went through this path, which served whatever was on disk
        // regardless of the link. On a forced satellite link the far side ended up with the 500 KB
        // original and NOT the 8 KB preview: exactly the two things reversed. Refusing here is safe
        // — the requester re-asks, and once the constraint clears the full copy goes as normal.
        if LowDataMonitor.shared.effective == .ultra,
           !MediaStore.shared.maySendOnUltraConstrained(ref) {
            HavenLog.net("media REQ ref=\(ref.prefix(12)) — refused, link is ultra-constrained")
            return
        }
        if haveLocal, requesterHex == myNodeHex { HistoryHandoff.shared.noteSending(ref: ref) }   // my other device, mid-handoff
        if haveLocal, let url = localURL {
            if servingNow.contains("\(ref)|\(requesterHex)") {
                HavenLog.net("media REQ ref=\(ref.prefix(12)) — already streaming to \(requesterHex.prefix(8)), ignoring")
            } else if requesterHex == myNodeHex,
                      servingNow.filter({ $0.hasSuffix("|\(requesterHex)") }).count >= Self.maxOwnStreams {
                // A dozen concurrent own-device streams split one rate-limited link twelve ways, and
                // a 200 KB photo sat behind 4 GB of video. Cap it; the asker re-asks (smallest first).
                HavenLog.net("media REQ ref=\(ref.prefix(12)) — \(Self.maxOwnStreams) own-device streams already running, deferring")
            } else {
                relayFirstServe(ref: ref, requesterHex: requesterHex) { [weak self] in
                    guard let self, self.shouldServeNearby(ref, requester: requesterHex) else { return }
                    self.sendMediaChunks(ref: ref, fileURL: url, to: requesterHex)
                }
            }
            return
        }
        // I don't hold it locally. A circle backup volunteer used to RESTORE the whole blob from the
        // relay and then stream it peer-to-peer — two full transfers on this device to deliver bytes
        // the requester could have pulled from that very relay. Point them at it instead (frame 32),
        // bounded like every other hint; the requester's own relay fetch does the rest.
        guard SharedStore.isVolunteering, requesterHex != myNodeHex, isContact(requesterHex) else { return }
        let cid = mediaReqCircle[ref] ?? ""
        guard !cid.isEmpty, SharedStore.hasMailbox(cid), noteRelayHint(ref: ref, to: requesterHex) else { return }
        HavenLog.net("media REQ ref=\(ref.prefix(12)) — volunteer, not holding it: hinting \(requesterHex.prefix(8)) at the relay")
        QaMediaStats.bump("relay_hints_sent")
        sendMediaAvailable(ref: ref, circleId: cid, postId: "", to: requesterHex)
    }

    // MARK: - Relay-first serving

    /// Relay hints (frame 32) sent per `ref|requester`: how many, and when the window opened.
    private var relayHintsSent: [String: (n: Int, at: UInt64)] = [:]
    private static let relayHintWindowMs: UInt64 = 30 * 60_000
    /// Requesters waiting for OUR upload of a ref to land: ref → requester → circle id.
    private var hintOnUpload: [String: [String: String]] = [:]

    private func relayHintCount(ref: String, requester: String) -> Int {
        guard let e = relayHintsSent["\(ref)|\(requester)"], now() &- e.at < Self.relayHintWindowMs else { return 0 }
        return e.n
    }

    /// Record one hint; false once the per-window budget is spent (the caller then stays quiet).
    private func noteRelayHint(ref: String, to requester: String) -> Bool {
        let key = "\(ref)|\(requester)"
        let nowMs = now()
        var e = relayHintsSent[key] ?? (n: 0, at: nowMs)
        if nowMs &- e.at >= Self.relayHintWindowMs { e = (n: 0, at: nowMs) }
        guard e.n < HeavyWorkPolicy.maxRelayHints else { return false }
        e.n += 1
        relayHintsSent[key] = e
        if relayHintsSent.count > 2000 { relayHintsSent.removeAll() }
        return true
    }

    /// The serving half of "the relay is the media path" (`HeavyWorkPolicy.decideServe`).
    ///
    /// A friend asking for a blob that a relay holds — or that our own upload is about to put there —
    /// is pointed at the relay (frame 32) instead of being streamed a KEM-sealed chunk at a time from
    /// this phone. Streaming to friends is for circles with NO relay, or for a requester that keeps
    /// asking after `maxRelayHints` hints (its relay fetch fails for a reason a hint cannot fix), and
    /// never during a call, in Low Power Mode, or warm. `serve` runs only for a `.stream` verdict.
    private func relayFirstServe(ref: String, requesterHex: String, serve: @escaping @MainActor () -> Void) {
        let own = requesterHex == myNodeHex
        if !own { QaMediaStats.bump("media_requests_from_friends") }
        let decide: @MainActor (String?) -> Void = { [weak self] cid in
            guard let self else { return }
            let ownRelay = RelayHost.shared.serving ? RelayHost.shared.nodeId : ""
            let req = HeavyWorkPolicy.ServeRequest(
                isOwnDevice: own,
                isHandoffTarget: own && !HistoryHandoff.shared.handoffTargets.isEmpty,
                onRelay: MediaBackupLedger.hasAnyRemote(ref, ownRelayHex: ownRelay),
                uploadPending: MediaBackupQueue.shared.hasPending(ref) || self.reverifyInFlight.contains(ref),
                uploadStalled: MediaBackupBackoff.isStalled(ref),
                circleHasRelay: cid.map { SharedStore.hasMailbox($0) } ?? false,
                hintsAlreadySent: self.relayHintCount(ref: ref, requester: requesterHex),
                requesterNearby: !own && cid != nil && self.isNearbyFriend(requesterHex))
            let verdict = HeavyWorkPolicy.decideServe(req, HeavyWorkMonitor.current)
            #if DEBUG
            if verdict == .stream, !own {
                // WHICH blobs still stream to friends, and why — so a red `relayfirst` names its cause.
                QaMediaStats.directServe(ref: ref, role: self.serveRefRole[ref]?.rawValue ?? (cid == nil ? "unresolved" : "cached"),
                                         why: HeavyWorkPolicy.streamReason(req, circleKnown: cid != nil))
            }
            #endif
            switch verdict {
            case .stream:
                // They came to US for bytes we believe are backed up — so a relay didn't serve them.
                // That is a signal about our own backup copy (see reverifyBackupAfterDirectAsk).
                if req.onRelay { self.reverifyBackupAfterDirectAsk(ref) }
                serve()
            case .hintRelay:
                guard let cid, self.noteRelayHint(ref: ref, to: requesterHex) else { return }
                HavenLog.net("media REQ ref=\(ref.prefix(12)) from=\(requesterHex.prefix(8)) — on a relay: hinting instead of streaming")
                self.reverifyBackupAfterDirectAsk(ref)
                self.sendMediaAvailable(ref: ref, circleId: cid, postId: "", to: requesterHex)
                QaMediaStats.bump("relay_hints_sent")
            case .hintWhenUploaded:
                guard self.noteRelayHint(ref: ref, to: requesterHex) else { return }
                HavenLog.net("media REQ ref=\(ref.prefix(12)) from=\(requesterHex.prefix(8)) — our relay upload is pending: finishing it first")
                self.hintOnUpload[ref, default: [:]][requesterHex] = cid ?? ""
                if self.hintOnUpload.count > 500 { self.hintOnUpload.removeAll() }
                MediaBackupQueue.shared.promote(ref)
                QaMediaStats.bump("relay_hints_deferred")
            case .decline(let why):
                QaMediaStats.declined(why)
                HavenLog.net("media REQ ref=\(ref.prefix(12)) from=\(requesterHex.prefix(8)) — not serving: \(why)")
            }
        }
        if own { decide(mediaReqCircle[ref]); return }
        if let cid = mediaReqCircle[ref] { decide(cid); return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            decide(await self.circleId(holding: ref))
        }
    }

    /// `MediaBackupQueue` confirmed `ref` on a relay: answer everyone who asked us for it while the
    /// upload was pending (frame 32 → they pull it from the relay now).
    func mediaBackupLanded(ref: String, circleId: String) {
        QaMediaStats.bump("relay_uploads_landed")
        // After this pass has recorded where it landed.
        Task { @MainActor [weak self] in self?.announceWatchablePosts() }
        guard let waiting = hintOnUpload.removeValue(forKey: ref) else { return }
        for (requester, cid) in waiting {
            let circle = cid.isEmpty ? circleId : cid
            if requester == myNodeHex { continue }   // own devices re-ask on their own lane
            HavenLog.net("media ref=\(ref.prefix(12)) landed on a relay — telling \(requester.prefix(8))")
            sendMediaAvailable(ref: ref, circleId: circle, postId: "", to: requester)
            QaMediaStats.bump("relay_hints_sent")
        }
    }

    /// The heavy-I/O gate lifted (call ended, cooled down, Low Power Mode off): resume what it parked
    /// now, rather than on each lane's next timer.
    func heavyWorkLifted() {
        guard let engine else { return }
        HavenLog.net("heavy-work gate lifted — resuming media prefetch + relay uploads")
        lastMediaScanMs = 0
        requestMissingMedia()
        // …including files that failed while the phone was held back, and were waiting that out.
        MediaBackupQueue.shared.tryAgainNow(engine: engine)
    }

    /// Refs whose relay backup a direct ask has already prompted us to re-check.
    private var backupReverifiedAt: [String: UInt64] = [:]
    /// Once an hour per ref. A peer that still can't fetch re-asks on a timer, and a re-verify must
    /// never be allowed to become a re-upload storm.
    private static let backupReverifyIntervalMs: UInt64 = 3_600_000
    /// When the last re-probe was admitted, for ANY ref.
    private var lastBackupReverifyAtMs: UInt64 = 0
    /// Floor on the gap between two re-probes, whatever refs they are for.
    ///
    /// The per-ref hour cannot bound a burst of DISTINCT refs, and a burst is the normal case: a
    /// newly added friend holds none of our media and asks for all of it at once. Each probe walks
    /// every circle's feed through the single engine actor, so without this the fan-out is the
    /// size of their backlog. Two seconds keeps the signal — a genuinely bad relay copy is still
    /// found, just not all of them in the same breath — while keeping the app responsive.
    private static let backupReverifyMinGapMs: UInt64 = 2_000

    /// A peer asked us DIRECTLY for a blob we hold — meaning they could not fetch it from any relay
    /// we share. That is the only signal in the system that a STORED copy has gone bad, and until now
    /// nothing listened to it.
    ///
    /// `MediaBackupLedger` is write-once: a ref confirmed on a relay is never probed again. Right
    /// while a stored blob is immutable and complete; wrong the moment one isn't. A relay copy that
    /// is missing chunks stays missing forever — every reader stalls on the same absent window, and
    /// this device goes on showing the post with a confident "backed up" tick. Re-probing on a direct
    /// ask closes that loop with a signal that is cheap, rare, and exactly correlated with the failure.
    ///
    /// Deliberately NOT `force`: this is a probe. It re-uploads only the windows a destination turns
    /// out to actually lack (see `holdsCompleteBlob`), and does nothing when every copy checks out.
    @MainActor private func reverifyBackupAfterDirectAsk(_ ref: String) {
        guard let engine, !MediaStore.isSynthetic(ref) else { return }
        // Already queued / uploading: the re-probe would only race the upload that is about to
        // settle the question. And a probe is a relay round-trip plus a possible re-upload — heavy
        // I/O the call / thermal / Low Power gate defers like the rest.
        if MediaBackupQueue.shared.hasPending(ref) || reverifyInFlight.contains(ref)
            || ThermalPolicy.suspendHeavyIO { return }
        let nowMs = now()
        if let at = backupReverifiedAt[ref], nowMs &- at < Self.backupReverifyIntervalMs { return }
        // A SECOND brake, on the rate rather than on each ref.
        //
        // The per-ref hour above stops one blob being re-probed in a loop; it does nothing about
        // MANY refs, because each one is its own key. A peer that just joined holds none of our
        // media and asks for all of it, so every ask is a distinct ref and the per-ref throttle
        // never fires once — which is exactly how a friend added on a never-expiring link froze
        // the app shortly after launch. Each admitted probe walks every circle's feed through the
        // one engine actor ("One call at a time"), so the fan-out, not the individual probe, is
        // what has to be bounded.
        if nowMs &- lastBackupReverifyAtMs < Self.backupReverifyMinGapMs {
            HavenLog.sync("media REQ \(ref.prefix(10)): re-probe skipped, another ran <\(Self.backupReverifyMinGapMs)ms ago")
            return
        }
        lastBackupReverifyAtMs = nowMs
        backupReverifiedAt[ref] = nowMs
        if backupReverifiedAt.count > 2000 { backupReverifiedAt.removeAll() }
        reverifyInFlight.insert(ref)
        Task { @MainActor in
            defer { self.reverifyInFlight.remove(ref) }
            guard let cid = await self.circleId(holding: ref), self.engine === engine else { return }
            MediaBackupLedger.forget(ref)   // the verdict we're re-testing
            HavenLog.sync("media REQ \(ref.prefix(10)): asked directly for media we backed up — re-probing its relay copies")
            if await SharedStore.backup(ref: ref, circleId: cid, engine: engine) {
                self.mediaBackupLanded(ref: ref, circleId: cid)
            }
        }
    }
    /// Refs whose relay copy a re-probe is checking/repairing right now — counted as "upload pending"
    /// by the relay-first serve (the ledger entry is forgotten for the duration).
    private var reverifyInFlight = Set<String>()

    /// The circle whose feed references `ref` — the one whose relays are supposed to hold its bytes.
    ///
    /// The walk is expensive in a way its cost does not advertise: one `s.feed` per circle, each of
    /// which reduces that circle's whole history on the engine actor. It read `mediaReqCircle` but
    /// never WROTE it — and that cache is only ever filled on the paths where WE ask for media, so
    /// on the serving side it missed every single time and re-walked from scratch. Remember the
    /// answer, so a peer re-asking for the same ref (or resuming it) costs one lookup.
    private func circleId(holding ref: String) async -> String? {
        if let cid = mediaReqCircle[ref] { return cid }
        guard let engine else { return nil }
        let cids = circles.map(\.id)
        let nowMs = now()
        // Result type spelled out: the closure used to be the function's own `return`, so it
        // inherited `String?` from the signature. Binding it to a local drops that context and
        // Swift infers `String` from the `return cid` above, which the `return nil` then fails.
        // Companion-aware: a thumb or preview is named only inside its `thumb:`/`preview:` marker,
        // so a plain `media.contains(ref)` never found one — and a serve that finds no circle
        // assumes no relay and streams the blob peer-to-peer (MediaVariants.role).
        let found: (cid: String, role: MediaVariants.Role)? = await engine.run(readOnly: true) { s -> (cid: String, role: MediaVariants.Role)? in
            for cid in cids {
                for item in s.feed(circleId: cid, nowMs: nowMs, viewerRetentionSecs: nil) {
                    if let r = MediaVariants.role(of: ref, in: item.media) { return (cid, r) }
                    for c in item.comments {
                        if let r = MediaVariants.role(of: ref, in: c.media) { return (cid, r) }
                    }
                }
            }
            return nil
        }
        if let found {
            mediaReqCircle[ref] = found.cid
            serveRefRole[ref] = found.role
            if serveRefRole.count > 2000 { serveRefRole.removeAll() }
            return found.cid
        }
        // Not in any feed we can read (yet) — but if our own relay upload of it is queued, THAT
        // job knows the circle the blob is headed for.
        if let cid = MediaBackupQueue.shared.circleId(forPending: ref) {
            mediaReqCircle[ref] = cid
            return cid
        }
        return nil
    }
    /// What each served ref is to its post (QA attribution of direct serves — `relay_first`).
    private var serveRefRole: [String: MediaVariants.Role] = [:]

    /// Frame 33 — a RESUME request: `[requesterHex 64][u16 refLen][ref][u32 total][bitmap]`.
    ///
    /// Frame 3 is deliberately left exactly as it was for a first request — the ref is its unlengthed
    /// remainder, so there is nowhere to put a resume hint without breaking every existing parser, and
    /// a first request has no bitmap to send anyway. This is the re-request that carries one, so the
    /// serve can skip everything the requester already holds. An un-upgraded peer simply ignores it
    /// and the requester falls back to frame 3, so nothing regresses.
    ///
    /// Carries strictly LESS authority than frame 3 (it asks for a subset of the same bytes), so it
    /// gets frame 3's treatment — plaintext with the blocked-sender check — rather than the sealed
    /// call-frame path. Sealing it would buy nothing while making it fail wherever its own fallback
    /// still works.
    private func handleMediaResumeRequest(_ payload: Data) {
        guard let (requesterHex, ref, claimed, bitmap) = ReassemblyStore.decodeResume(payload) else { return }
        guard let url = MediaStore.shared.storagePath(for: ref),
              FileManager.default.fileExists(atPath: url.path) else { return }
        // Same ultra-constrained gate as a first request (frame 3): a resume is a serve too, and its
        // relay-first branch can promote the full upload.
        guard HeavyWorkPolicy.mayMoveOverLink(ultraConstrained: LowDataMonitor.shared.effective == .ultra,
                                              satelliteSafe: MediaStore.shared.maySendOnUltraConstrained(ref)) else {
            HavenLog.net("media RESUME ref=\(ref.prefix(12)) — refused, link is ultra-constrained")
            return
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let total = max(1, (size + Self.mediaChunkSize - 1) / Self.mediaChunkSize)
        // A total that disagrees with ours means their partial was built against different bytes —
        // their bitmap indexes something else, so honouring it would leave permanent holes. Send the
        // whole file and let the content-address check at adopt() sort out which copy is real.
        // This check is also what bounds the expansion below: the bitmap only becomes a set of indices
        // once its size is pinned to a file WE hold, never to a total the peer picked.
        let missing = Set(0..<total).subtracting(total == claimed ? ReassemblyStore.indices(bitmap, total: total) : [])
        guard !missing.isEmpty else { return }   // they have it all; the last chunk is presumably in flight
        HavenLog.net("media RESUME ref=\(ref.prefix(12)) from=\(requesterHex.prefix(8)): \(missing.count)/\(total) chunks still needed")
        if servingNow.contains("\(ref)|\(requesterHex)") {
            HavenLog.net("media RESUME ref=\(ref.prefix(12)) — already streaming to \(requesterHex.prefix(8)), ignoring")
        } else if requesterHex == myNodeHex,
                  servingNow.filter({ $0.hasSuffix("|\(requesterHex)") }).count >= Self.maxOwnStreams {
            HavenLog.net("media RESUME ref=\(ref.prefix(12)) — \(Self.maxOwnStreams) own-device streams already running, deferring")
        } else {
            // Same relay-first / heavy-I/O gate as a first request (frame 3).
            relayFirstServe(ref: ref, requesterHex: requesterHex) { [weak self] in
                guard let self, self.shouldServeNearby(ref, requester: requesterHex, isResume: true) else { return }
                self.sendMediaChunks(ref: ref, fileURL: url, to: requesterHex, missing: missing)
            }
        }
    }

    /// Rebuild in-memory reassembly state from disk at launch, so a transfer that was 99% done when
    /// the app died continues instead of starting over.
    @MainActor private func restoreReassemblies() {
        for r in ReassemblyStore.shared.restore() {
            let url = MediaStore.storageDir.appendingPathComponent(r.part)
            // Already adopted while we were away (relay restore, another device) — drop the scratch.
            guard !MediaStore.shared.has(r.ref) else {
                try? FileManager.default.removeItem(at: url)
                ReassemblyStore.shared.clear(r.ref)
                continue
            }
            let got = ReassemblyStore.indices(r.got, total: r.total)
            incoming[r.ref] = IncomingMedia(tempURL: url, total: r.total, got: got)
            HavenLog.net("media RESUME restored ref=\(r.ref.prefix(12)): \(got.count)/\(r.total) chunks already on disk")
        }
    }

    /// The ask for a ref we hold a partial of: frame 33 with our bitmap, else the plain frame 3.
    ///
    /// Returns nil when there's nothing to resume, so callers keep their existing frame-3 path
    /// byte-for-byte — the common case stays compatible with every peer in the field.
    @MainActor private func resumeAsk(ref: String, myHex: String) -> Data? {
        guard let entry = incoming[ref], !entry.got.isEmpty, entry.total > 0 else { return nil }
        return ReassemblyStore.encodeResume(myHex: myHex, ref: ref, total: entry.total, got: entry.got)
    }

    /// Refs with a resume ask outstanding, so a burst of requests can't spawn a fallback task each.
    private var resumeFallbackPending: Set<String> = []

    /// Ask for the missing chunks, falling back to a full frame-3 request if nothing comes back.
    ///
    /// An un-upgraded peer drops frame 33 on the floor and says nothing, so silence is the only signal
    /// we get. One bounded task per ref (never more — a peer re-requesting can't pile these up), and
    /// it does nothing at all if chunks did start arriving.
    ///
    /// MY OWN DEVICES GET THE ASK TOO. This used to fan out over iroh to `ContactsStore.contacts`
    /// and nothing else — and your own phone is not a contact, it lives in the account's device
    /// roster. So the only lane that ever carried an own-device media ask was the nearby (Multipeer)
    /// mesh, which needs both devices on the same LAN and actually peered. When it isn't, a video
    /// your phone is holding right there is unreachable from your Mac for as long as both sit open,
    /// with no diagnosis anywhere: the fetch just kept "asking peers" that could never answer.
    @MainActor private func askForMedia(ref: String, myHex: String, plain: Data) {
        let friends = mediaAskFriends(ref)
        guard let resume = resumeAsk(ref: ref, myHex: myHex) else {
            nearbyBroadcast(3, plain)
            for hex in friends { sendIroh(3, plain, to: hex) }
            liveDeliverToMyDevices(3, plain)
            return
        }
        nearbyBroadcast(33, resume)
        for hex in friends { sendIroh(33, resume, to: hex) }
        liveDeliverToMyDevices(33, resume)
        guard resumeFallbackPending.insert(ref).inserted else { return }
        let before = incoming[ref]?.got.count ?? 0
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self else { return }
            self.resumeFallbackPending.remove(ref)
            guard !MediaStore.shared.has(ref), (self.incoming[ref]?.got.count ?? 0) == before else { return }
            HavenLog.net("media RESUME ref=\(ref.prefix(12)): no answer to frame 33 — falling back to a full request")
            self.nearbyBroadcast(3, plain)
            for hex in friends { self.sendIroh(3, plain, to: hex) }
            self.liveDeliverToMyDevices(3, plain)
        }
    }

    /// Who, among my FRIENDS, a direct media ask goes to over iroh.
    ///
    /// It used to be every contact, every time — so every holder in the circle answered at once and
    /// each streamed the whole file (that is how an author's phone ended up serving the same video to
    /// several people while its own relay upload was still running). Ask the AUTHOR first: they hold
    /// it by definition. My own media → no friend at all (my own devices get the ask separately).
    /// After `targetedAsksBeforeBroadcast` targeted asks with no bytes, widen to every contact so
    /// media whose author is offline can still come from another holder.
    @MainActor private func mediaAskFriends(_ ref: String) -> [String] {
        let n = (directAskCount[ref] ?? 0) + 1
        directAskCount[ref] = n
        if directAskCount.count > 2000 { directAskCount.removeAll() }
        let all = ContactsStore.shared.contacts.map(\.idHex)
        guard n <= HeavyWorkPolicy.targetedAsksBeforeBroadcast, let author = mediaRefAuthor[ref] else { return all }
        if author == Self.selfAuthorMark { return [] }
        if let hex = ContactsStore.shared.idHex(forNodePrefix: author) { return [hex] }
        return all
    }
    /// Direct asks sent per ref this session (drives the author-first → everyone widening).
    private var directAskCount: [String: Int] = [:]
    /// Ref → author short id (or `selfAuthorMark`) and ref → authored-at ms, learned from the feed scan.
    private var mediaRefAuthor: [String: String] = [:]
    private var mediaRefBornAt: [String: UInt64] = [:]
    private static let selfAuthorMark = "<me>"

    /// Remember who authored `refs` and when (bounded caches; the scan refills them).
    private func noteMediaOrigin(_ refs: [String], authorShort: String, isMe: Bool, createdAt: UInt64) {
        if mediaRefAuthor.count > 5000 { mediaRefAuthor.removeAll(); mediaRefBornAt.removeAll() }
        for r in refs {
            mediaRefAuthor[r] = isMe ? Self.selfAuthorMark : authorShort
            mediaRefBornAt[r] = createdAt
        }
    }

    /// Serves currently streaming, keyed `ref|requester`.
    ///
    /// A serve is SLOW by construction — 32 KB chunks, a KEM seal each, 12 ms apart — so a 50 MB
    /// video takes ~19s and a 200 MB one over a minute. The requester re-asks every ~30s while it
    /// waits, and the 25s throttle below would happily let that second request start ANOTHER full
    /// serve of the same file. Three or four of those pile up, compete on the main actor, and none
    /// of them ever finishes — so the media never arrives and the requester asks again, forever.
    /// (Field evidence: one video re-requested 16 times in 20 minutes.)
    ///
    /// One serve per ref per requester at a time. A re-request during a transfer is exactly the
    /// case where doing nothing is right — the bytes are already on their way.
    private var servingNow: Set<String> = []
    private var servedAt: [String: UInt64] = [:]
    /// Rate-limit serving a media ref over nearby: the Mac re-requests every cycle while it waits, so
    /// without this the iPhone re-served the same blobs hundreds of times (↑323 for ~18 items), flooding
    /// MultipeerConnectivity's serial send queue so NOTHING actually drained to the peer. One serve per
    /// ref+requester per 25s lets the queue clear and the chunks really deliver.
    ///
    /// **Resume is exempt** (short 3s floor only): a rate-limit abort used to stamp `servedAt` and then
    /// reject frame-33 resumes for 25s, so partial videos never refilled holes.
    /// Concurrent media streams to my own other devices (see handleMediaRequest).
    private static let maxOwnStreams = 3

    private func shouldServeNearby(_ ref: String, requester: String? = nil, isResume: Bool = false) -> Bool {
        let nowMs = now()
        let key = requester.map { "\(ref)|\($0.prefix(16))" } ?? ref
        let window: UInt64 = isResume ? 3_000 : 25_000
        if let last = servedAt[key], nowMs &- last < window { return false }
        servedAt[key] = nowMs
        if servedAt.count > 4000 { servedAt.removeAll() }
        return true
    }

    private var pushedNearby = Set<String>()
    /// Opportunistically PUSH the media I hold to nearby own devices, sealed to my account (only my own
    /// devices can open it). Rides the nearby mesh — the reliable own-device channel when iroh is blocked —
    /// so a linked Mac gets my photos WITHOUT relying on the request/response round-trip (which wasn't
    /// delivering). Deduplicated (each ref pushed once per peer session) + budgeted, and every item is an
    /// independent broadcast so one large/slow item can't stall the rest. `freshPeer` re-pushes everything
    /// for a newly-connected sibling that has nothing yet.
    private func pushOwnMediaNearby(freshPeer: Bool = false) {
        guard engine != nil, nearby != nil else { return }
        // Unsolicited bulk push — the first thing to drop during a call / Low Power Mode / heat.
        // The sibling still asks for what it needs (frame 3), which goes through the same gate.
        guard !ThermalPolicy.suspendHeavyIO else { return }
        if freshPeer { pushedNearby.removeAll() }
        let me = myNodeHex
        var refs: [String] = []
        for item in items { refs.append(contentsOf: item.media); for c in item.comments { refs.append(contentsOf: c.media) } }
        // Only a couple per pass — the link is slow; the rest follow on later ticks. And only what the
        // link may carry: on an ultra-constrained link, previews only; held originals stay unmarked and
        // go on the first pass after the link improves (see `OwnMediaPush`).
        let ultra = LowDataMonitor.shared.effective == .ultra
        let picked = OwnMediaPush.pick(refs, alreadyPushed: &pushedNearby, budget: 2,
            eligible: { ref in
                guard SharedLocation.parse(ref) == nil, let url = MediaStore.shared.storagePath(for: ref) else { return false }
                return FileManager.default.fileExists(atPath: url.path)
            },
            mayMoveOverLink: { ref in
                HeavyWorkPolicy.mayMoveOverLink(ultraConstrained: ultra,
                                                satelliteSafe: MediaStore.shared.maySendOnUltraConstrained(ref))
            })
        for ref in picked {
            guard let url = MediaStore.shared.storagePath(for: ref) else { continue }
            guard shouldServeNearby(ref, requester: me) else { continue }
            sendMediaChunks(ref: ref, fileURL: url, to: me)
        }
        if pushedNearby.count > 5000 { pushedNearby.removeAll() }
    }

    /// A symmetric key derived from the ACCOUNT seed — both of the user's own devices derive the identical
    /// key, so own-device media chunks sealed with it always open on the sibling. KEM-sealing-to-self was
    /// unreliable (the engine's per-device identity made decap fail), which is why media between a user's
    /// own devices never decrypted. Mirrors how the (working) self-sync slot uses an account-derived key.
    static func ownMediaKey() -> SymmetricKey? {
        guard let seed = AccountStore.storedSeed() else { return nil }
        let k = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: seed),
                                       salt: Data("haven-own-media-v1".utf8),
                                       info: Data(), outputByteCount: 32)
        return k
    }

    /// Stream a media file to the requester as individually-sealed chunks — low memory,
    /// large-file friendly. Chunk N's plaintext goes at offset N*chunkSize on reassembly.
    ///
    /// `missing` (from a resume request, frame 33) restricts the stream to the chunks the requester
    /// says it still needs. Skipping is free — no seal, no send, no pacing sleep — so a transfer that
    /// died on its last chunk costs one chunk to finish rather than the whole file again. `nil` sends
    /// everything, which is what a first request (frame 3) always means.
    private func sendMediaChunks(ref: String, fileURL url: URL, to requesterHex: String, missing: Set<Int>? = nil,
                                 finished: (@MainActor (Bool) -> Void)? = nil) {
        guard let engine, let handle = try? FileHandle(forReadingFrom: url) else { finished?(false); return }
        // Marked for the whole stream and cleared when it ends (however it ends) — see `servingNow`.
        let serveKey = "\(ref)|\(requesterHex)"
        servingNow.insert(serveKey)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let total = max(1, (size + Self.mediaChunkSize - 1) / Self.mediaChunkSize)
        SyncMetrics.shared.nbMediaOut += 1
        let refData = Data(ref.utf8)
        let chunkSize = Self.mediaChunkSize
        let nearby = self.nearby
        let node = self.node
        // OWN-device (requester is my own account): read + symmetric-seal + broadcast entirely on a
        // BACKGROUND queue. This loop streams thousands of chunks; running it on the main actor (as it did)
        // made the whole UI lag while syncing. It needs no engine, so it's safe off-main.
        if requesterHex == myNodeHex, let ownKey = Self.ownMediaKey() {
            QaMediaStats.bump("served_direct_own")
            // NearbyTransport is not Sendable; broadcast/backlog APIs are used from this exclusive
            // utility queue only for the duration of the serve (same process, serialized by us).
            nonisolated(unsafe) let mesh = nearby
            // MY OWN DEVICES ALSO GET THE BYTES OVER IROH. This serve was nearby-ONLY while the
            // friend path below has always mirrored each chunk to `node.sendToNode` — so own-device
            // media had exactly one transport, the local Multipeer mesh, and off that LAN there was
            // no way at all for one of your devices to hand a blob to another. Combined with the ask
            // never reaching a sibling over iroh (see `askForMedia`), your own media between your own
            // devices was strictly LAN-only, which is not how any other frame in this app behaves.
            // + the device(s) a history handoff is being served to: the cached own roster can lag a
            // device that just joined, and without its id the only path left was the rate-limited mesh.
            var ownTargetList = myOtherDeviceTargets()
            for t in HistoryHandoff.shared.handoffTargets where !ownTargetList.contains(t) { ownTargetList.append(t) }
            let ownTargets = DirectStreamTargets(ownTargetList)
            // With no sibling on the nearby link, the internet copy must not wait for that link's
            // budget: it held every piece to 256 KB/s for nobody. (Checked once: a sibling that turns
            // up mid-stream still gets its pieces over iroh, and asks for any it lacks.)
            let meshReaches = mesh?.mayReach(account: requesterHex) ?? false
            // BOUNDED in-flight iroh sends. This loop runs on a plain dispatch queue and cannot await,
            // so each chunk's send is a detached Task — and without a gate a 1,231-chunk video spawns
            // 1,231 of them as fast as the file reads, with no backpressure whatsoever. The link then
            // drops what it can't keep up with, `try?` swallows every failure, and the transfer simply
            // stops partway with nothing logged. (Observed: a serve that died at 823/1,231.) The
            // semaphore turns the loop's own pace into the link's pace: it blocks once four sends are
            // outstanding, which is the backpressure the nearby lane already gets from
            // `broadcastWaiting`.
            let irohGate = DispatchSemaphore(value: 4)
            DispatchQueue.global(qos: .utility).async { [weak self] in
                defer {
                    try? handle.close()
                    Task { @MainActor in self?.servingNow.remove(serveKey) }
                }
                let started = Date()
                var sentBytes = 0
                for index in 0..<total {
                    if let missing, !missing.contains(index) { continue }   // requester already has it
                    // A call started / Low Power Mode / hot mid-stream: stop here. The sibling holds
                    // a partial and resumes (frame 33) from this exact chunk once the gate lifts.
                    if HeavyWorkMonitor.current.suspendHeavyIO {
                        HavenLog.net("media serve ref=\(ref.prefix(12)): paused at chunk \(index)/\(total) — \(HeavyWorkMonitor.current.reason)")
                        break
                    }
                    try? handle.seek(toOffset: UInt64(index) * UInt64(chunkSize))
                    let chunk = autoreleasepool { handle.readData(ofLength: chunkSize) }   // or the pool grows to the file's size
                    if chunk.isEmpty { break }
                    guard let sealed = try? AES.GCM.seal(chunk, using: ownKey).combined else { break }
                    let frame = Self.chunkFrame(refData: refData, index: index, total: total, sealed: sealed)
                    let out = Data([5]) + frame
                    // Every sibling, over iroh, alongside the mesh broadcast. The chunk is sealed with
                    // the ACCOUNT-derived key, so only this user's own devices can open it however it
                    // travelled — the two lanes carry identical bytes and whichever arrives first wins
                    // at reassembly (chunks are content-addressed and idempotent).
                    var next = node == nil ? DirectStreamTargets.Next.nobody : ownTargets.next()
                    // Only the internet can carry this: wait for the first sibling to answer (or for
                    // every dial to give up). With the nearby link carrying it too, just go on.
                    while !meshReaches, next == .wait {
                        Thread.sleep(forTimeInterval: 0.1)
                        next = ownTargets.next()
                    }
                    if let node, case .send(let live) = next {
                        let first = sentBytes == 0
                        if !first { irohGate.wait() }   // the first piece is a dial, maybe a long one
                        for t in live where first {
                            Task.detached { ownTargets.note(t, sent: (try? await node.sendToNode(nodeIdHex: t, payload: out)) != nil) }
                        }
                        if !first {
                            Task.detached {
                                defer { irohGate.signal() }
                                for t in live {
                                    ownTargets.note(t, sent: (try? await node.sendToNode(nodeIdHex: t, payload: out)) != nil)
                                }
                            }
                        }
                    }
                    sentBytes += out.count
                    if !meshReaches {
                        if next == .nobody {
                            HavenLog.net("media serve ref=\(ref.prefix(12)): none of my other devices is reachable at chunk \(index)/\(total)")
                            break
                        }
                        let pause = DirectStreamPace.pause(sent: sentBytes, elapsed: Date().timeIntervalSince(started))
                        if pause > 0 { Thread.sleep(forTimeInterval: pause) }
                        continue
                    }
                    // Wait for rate tokens — do NOT abort mid-video after one miss (photos fit the
                    // burst; multi‑MB videos did not and left partial reassemblies).
                    //
                    // A mesh give-up no longer ends the serve when iroh is carrying it too: with no
                    // peer on the nearby mesh at all, `broadcastWaiting` fails on chunk 0 and the old
                    // `break` abandoned the whole transfer — including the iroh copy that was working.
                    if mesh?.broadcastWaiting(out, class: .bulk, maxWaitMs: 8_000) != true {
                        HavenLog.net("media serve ref=\(ref.prefix(12)): nearby rate-limit at chunk \(index)/\(total)")
                        if next == .nobody { break }
                    }
                    // Soft backpressure: pause if Multipeer backlog is high, but keep going.
                    if mesh?.sendBacklogHigh == true {
                        Thread.sleep(forTimeInterval: 0.20)
                    }
                }
            }
            return
        }
        // FRIEND path: per-recipient KEM seal needs the engine — one `run` per chunk on the engine
        // actor (it used to seal every chunk on the main actor, the whole transfer long).
        nonisolated(unsafe) let mesh = nearby
        // A friend who is here: the nearby link alone, at its faster pace. Each piece also went over
        // the internet and the loop waited for that copy, so with no upload speed the nearby one
        // crawled behind sends that were never going to arrive.
        let toNearby = isNearbyFriend(requesterHex)
        if toNearby { NearbyTransport.friendStream(true) }
        // An older Haven nearby is not recognised as this friend, so it still gets both copies. When
        // nobody nearby can be them, the pieces go over the internet alone and do not wait for the
        // nearby link's budget (256 KB/s, spent on whoever else is in the room).
        let meshReaches = toNearby || (nearby?.mayReach(account: requesterHex) ?? false)
        // A friend is addressed by ACCOUNT id and only their DEVICES answer (`DialOrder`), as in
        // `sendIroh`. These pieces used to go to the account id itself, where a current Haven does not
        // listen, with the failure ignored: a friend who was not in the room never got one.
        let cachedIds = deviceIdsCache[requesterHex.lowercased()]
        let hints = deviceHints(for: requesterHex)
        QaMediaStats.bump("served_direct_friend")
        Task.detached(priority: .utility) { [weak self] in
            defer {
                try? handle.close()
                if toNearby { NearbyTransport.friendStream(false) }
                Task { @MainActor in self?.servingNow.remove(serveKey) }
            }
            // BOUNDED in-flight iroh sends, like the own-device path's semaphore: an unbounded
            // detached send per chunk had no backpressure at all, so a video queued hundreds of
            // sends as fast as the engine could seal them — radio and CPU flat out, on a phone that
            // may be in a call. At most `irohWindow` outstanding; the loop awaits the oldest.
            let irohWindow = 4
            var irohInFlight: [Task<Void, Never>] = []
            var complete = true
            var targets = DirectStreamTargets([])
            if !toNearby, node != nil {
                var ids = cachedIds ?? []
                if cachedIds == nil {
                    ids = await engine.run { $0.deviceNodeIdsFor(accountHex: requesterHex) }
                    let learned = ids
                    await MainActor.run { [weak self] in self?.adoptDeviceIds([requesterHex.lowercased(): learned]) }
                }
                targets = DirectStreamTargets(DialOrder.targets(account: requesterHex, resolved: ids, hints: hints))
            }
            let friendDevices = targets
            let started = Date()
            var sentBytes = 0
            for index in 0..<total {
                if let missing, !missing.contains(index) { continue }   // requester already has it
                // Friend serving is the first thing the heavy-I/O gate drops (a call, Low Power
                // Mode, .fair+). Stop mid-file; the requester resumes from its bitmap later.
                let conditions = HeavyWorkMonitor.current
                if !(toNearby ? conditions.nearbyServingAllowed : conditions.peerServingAllowedForFriends) {
                    HavenLog.net("media serve ref=\(ref.prefix(12)) → \(requesterHex.prefix(8)): paused at chunk \(index)/\(total) — \(HeavyWorkMonitor.current.reason)")
                    complete = false
                    break
                }
                try? handle.seek(toOffset: UInt64(index) * UInt64(chunkSize))
                let chunk = autoreleasepool { handle.readData(ofLength: chunkSize) }   // as in the own-device loop
                if chunk.isEmpty { break }
                // A failed seal abandons the transfer MID-FILE, leaving the requester with a partial
                // set it can never complete — say so rather than stopping silently. (With resume, that
                // partial is no longer a dead end: the requester re-asks for exactly what's missing.)
                guard let sealed = await engine.run({ try? $0.sealMedia(recipientNodeHex: requesterHex, data: chunk) }) else {
                    HavenLog.net("media serve ref=\(ref.prefix(12)) → \(requesterHex.prefix(8)): seal FAILED at chunk \(index); transfer abandoned")
                    complete = false
                    break
                }
                let out = Data([5]) + Self.chunkFrame(refData: refData, index: index, total: total, sealed: sealed)
                var next = toNearby || node == nil ? DirectStreamTargets.Next.nobody : friendDevices.next()
                while !meshReaches, next == .wait {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    next = friendDevices.next()
                }
                if meshReaches {
                    // Same wait-for-tokens path as own-device serve — friend videos must not abort early.
                    let sent = mesh?.broadcastWaiting(out, class: .bulk, maxWaitMs: 8_000,
                                                      toAccount: toNearby ? requesterHex : nil) ?? false
                    if !sent, next == .nobody {
                        HavenLog.net("media serve ref=\(ref.prefix(12)) → \(requesterHex.prefix(8)): rate-limit give-up at chunk \(index)/\(total)")
                        complete = false
                        break
                    }
                } else if next == .nobody {
                    HavenLog.net("media serve ref=\(ref.prefix(12)) → \(requesterHex.prefix(8)): no device of theirs is reachable at chunk \(index)/\(total)")
                    complete = false
                    break
                }
                if let node, case .send(let live) = next {
                    let send = Task.detached {
                        await withTaskGroup(of: Void.self) { group in
                            for t in live {
                                group.addTask {
                                    friendDevices.note(t, sent: (try? await node.sendToNode(nodeIdHex: t, payload: out)) != nil)
                                }
                            }
                        }
                    }
                    // The first piece dials every device they have, and one that is asleep takes 30 s
                    // to fail: it must not fill the window of the one that asked.
                    if sentBytes > 0 {
                        if irohInFlight.count >= irohWindow { await irohInFlight.removeFirst().value }
                        irohInFlight.append(send)
                    }
                }
                sentBytes += out.count
                if !meshReaches {
                    let pause = DirectStreamPace.pause(sent: sentBytes, elapsed: Date().timeIntervalSince(started))
                    if pause > 0 { try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
                }
                QaMediaStats.bump("served_direct_friend_bytes", chunk.count)
            }
            for t in irohInFlight { await t.value }
            if let finished {
                let done = complete
                await MainActor.run { finished(done) }
            }
        }
    }

    /// Pure frame layout — `nonisolated` so media serve can build frames off the main actor.
    nonisolated private static func chunkFrame(refData: Data, index: Int, total: Int, sealed: Data) -> Data {
        var f = Data()
        let rl = UInt16(refData.count)
        f.append(UInt8(rl & 0xff)); f.append(UInt8(rl >> 8))
        f.append(refData)
        for v in [UInt32(index), UInt32(total)] {
            f.append(UInt8(v & 0xff)); f.append(UInt8((v >> 8) & 0xff))
            f.append(UInt8((v >> 16) & 0xff)); f.append(UInt8((v >> 24) & 0xff))
        }
        f.append(sealed)
        return f
    }

    private func handleMediaChunk(_ payload: Data) {
        guard engine != nil, payload.count >= 2 else { return }
        let lb = [UInt8](payload.prefix(2))
        let refLen = Int(UInt16(lb[0]) | UInt16(lb[1]) << 8)
        guard payload.count >= 2 + refLen + 8 else { return }
        let ref = String(data: payload.subdata(in: 2..<(2 + refLen)), encoding: .utf8) ?? ""
        var off = 2 + refLen
        let index = Int(Self.readU32(payload, off)); off += 4
        let total = Int(Self.readU32(payload, off)); off += 4
        let sealed = payload.subdata(in: off..<payload.count)
        // Both numbers are the sender's word: `total` sizes a bitmap and `index` an offset in the file.
        guard !ref.isEmpty, ReassemblyRecord.plausible(index: index, total: total), !MediaStore.shared.has(ref) else { return }

        // Reassembly entry (temp file) is created on the main actor; the heavy decrypt + disk write run on a
        // dedicated SERIAL queue (serial = no concurrent writes to the same temp file), so thousands of
        // chunks never block the UI. Only the cheap bookkeeping returns to main.
        // A chunk whose total disagrees with the partial we're building means the sender is streaming
        // DIFFERENT bytes than the ones already on disk (a re-encode, or a resumed transfer against a
        // changed file). Mixing the two would interleave two files at the same offsets and only surface
        // as a digest mismatch after the whole thing finished — throw the stale partial away and start
        // this one clean. Matters more now that partials outlive the app and can be days old.
        if let prior = incoming[ref], prior.total != total {
            HavenLog.net("media ref=\(ref.prefix(12)): chunk total \(total) != partial's \(prior.total) — discarding the stale partial")
            try? FileManager.default.removeItem(at: prior.tempURL)
            ReassemblyStore.shared.clear(ref)
            incoming[ref] = nil
        }
        let fresh = incoming[ref] == nil
        let entry = incoming[ref] ?? IncomingMedia(tempURL: MediaStore.shared.makeTempFile(), total: total, got: [])
        incoming[ref] = entry
        let tempURL = entry.tempURL
        // Register the reassembly the moment it starts, so even a transfer interrupted seconds in has
        // a durable home to resume into (and so the launch sweep knows to spare its partial).
        if fresh {
            ReassemblyStore.shared.note(ref: ref, part: tempURL.lastPathComponent,
                                        total: entry.total, got: entry.got, force: true)
        }
        let chunkSize = Self.mediaChunkSize
        let ownKey = Self.ownMediaKey()
        // Receive backpressure: if the decrypt+write queue is already backed up, DROP this chunk — the
        // reassembly stays incomplete and it's re-requested / re-sent. Prevents an unbounded queue → jetsam.
        if Self.mediaBacklogWouldDrop(adding: sealed.count, cap: Self.mediaBacklogCap) { return }
        Self.mediaQueue.async { [weak self] in
            // Own-device chunks are symmetric (account-key); friend chunks are KEM. Try symmetric first.
            var plain: Data? = nil
            if let ownKey, let box = try? AES.GCM.SealedBox(combined: sealed), let p = try? AES.GCM.open(box, using: ownKey) {
                plain = p
            }
            if let plain {
                defer { Self.adjustMediaBacklog(-sealed.count) }
                // A piece that could not be written (disk full) is not "got": it is asked for again.
                guard Self.writeChunk(plain, at: UInt64(index) * UInt64(chunkSize), of: tempURL) else { return }
                Task { @MainActor in self?.finishChunk(ref: ref, index: index) }
            } else {
                // KEM (friend) open needs the engine → on its actor, then the bookkeeping on main (rare path).
                Task { @MainActor in
                    defer { Self.adjustMediaBacklog(-sealed.count) }   // counted until opened, not until queued
                    guard let self, let engine = self.engine else { return }
                    guard let kp = await engine.run({ $0.openMedia(sealed: sealed) }) else { return }
                    guard Self.writeChunk(kp, at: UInt64(index) * UInt64(chunkSize), of: tempURL) else { return }
                    self.finishChunk(ref: ref, index: index)
                }
            }
        }
    }

    /// The throwing `FileHandle` calls: the plain `write(_:)` raises an exception Swift cannot catch when
    /// the disk is full, and the app is gone.
    nonisolated private static func writeChunk(_ bytes: Data, at offset: UInt64, of file: URL) -> Bool {
        guard let fh = try? FileHandle(forWritingTo: file) else { return false }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: offset)
            try fh.write(contentsOf: bytes)
            return true
        } catch { return false }
    }

    private static let mediaQueue = DispatchQueue(label: "haven.media.reassembly", qos: .utility)

    /// Thread-safe backlog accounting for the reassembly queue (not MainActor — called from
    /// `mediaQueue` and the main actor receive path).
    nonisolated private static func adjustMediaBacklog(_ delta: Int) {
        mediaBacklogLock.lock(); mediaBacklogBytes += delta; mediaBacklogLock.unlock()
    }
    nonisolated private static func mediaBacklogWouldDrop(adding n: Int, cap: Int) -> Bool {
        mediaBacklogLock.lock(); defer { mediaBacklogLock.unlock() }
        if mediaBacklogBytes > cap { return true }
        mediaBacklogBytes += n
        return false
    }
    // Backpressure for the receive queue: chunks arriving faster than they're decrypted+written piled up
    // here and ballooned memory to multi-GB → jetsam. Drop incoming chunks past this cap (re-requested).
    nonisolated private static let mediaBacklogLock = NSLock()
    nonisolated(unsafe) private static var mediaBacklogBytes = 0
    nonisolated private static let mediaBacklogCap = 8 * 1024 * 1024

    /// Bookkeeping after a chunk's plaintext is written to the temp file (main-actor state).
    @MainActor private func finishChunk(ref: String, index: Int) {
        guard var entry = incoming[ref] else { return }
        entry.got.insert(index)
        incoming[ref] = entry
        guard entry.got.count >= entry.total else {
            // Checkpoint the progress (debounced inside the store) so an interruption resumes here
            // rather than at chunk 0. Recorded only AFTER the bytes are on disk — see ReassemblyStore.
            ReassemblyStore.shared.note(ref: ref, part: entry.tempURL.lastPathComponent,
                                        total: entry.total, got: entry.got)
            // Direct chunks drive the same i/n as a relay restore (coalesced to ~10 Hz there), and the
            // spinner stays up exactly while they keep coming.
            noteRestoreProgress(ref, done: entry.got.count, total: entry.total)
            if transferWatch[ref] == nil { watchTransfer(ref, markUnavailableOnStall: false) }
            return
        }
        // Whether adopt succeeds or rejects the bytes on a digest mismatch, this reassembly is over:
        // on rejection it has already discarded the temp file, so leaving the record behind would
        // resurrect a bitmap whose bytes are gone and stall the ref forever.
        //
        // The verify (a streaming SHA-256 over the whole file — seconds for a big video) and the move
        // run off-main in `adoptAsync`; the bookkeeping that closes this reassembly stays synchronous
        // so a late duplicate chunk cannot find a half-finished entry, and the outcome handling
        // (arrival / progress clear, auto-save, re-mirror) runs back on main once it completes —
        // the same steps, in the same order, as the synchronous adopt did.
        let temp = entry.tempURL
        ReassemblyStore.shared.clear(ref)
        incoming[ref] = nil
        let circle = mediaReqCircle[ref] ?? activeCircleId
        mediaReqCircle[ref] = nil
        Task { @MainActor [weak self] in
            // The media views re-render via `MediaArrivals` (adoptAsync notes it) — no feed rebuild.
            let adopted = await MediaStore.shared.adoptAsync(ref, from: temp)
            guard let self else { return }
            if adopted { self.mediaArrived(ref); QaMediaStats.bump("received_via_direct") } else { self.clearRestoreProgress(ref) }
            self.autoSaveReceived(ref)
            // DURABILITY: this blob just arrived peer-to-peer, which means the relay didn't have it (or
            // we'd have restored it from there). Re-mirror it to the circle's relay so it survives the
            // author going offline or the relay evicting the author's copy — any online member
            // repopulates it. Sealing uses the circle we requested it for. The backup ledger + probe
            // make redundant re-mirrors a cheap no-op.
            if let engine = self.engine {
                MediaBackupQueue.shared.enqueue(ref, circleId: circle, engine: engine)
            }
        }
    }

    private static func readU32(_ d: Data, _ off: Int) -> UInt32 {
        let s = d.startIndex + off
        return UInt32(d[s]) | UInt32(d[s + 1]) << 8 | UInt32(d[s + 2]) << 16 | UInt32(d[s + 3]) << 24
    }

    private func nodeHex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    func isContact(_ idHex: String) -> Bool {
        ContactsStore.shared.contacts.contains { $0.idHex == idHex }
    }

    /// Ingest one HELLO. Returns `consumed`: true when the hello was APPLIED or deliberately
    /// dropped — safe for a mailbox caller to mark its slot seen. False means NOT applied
    /// (engine not ready, held for connection approval, verification hold, transient engine
    /// failure): the mailbox slot must stay UNCLAIMED so a later poll retries — once the gate
    /// clears (user approves, contacts sync converges) the SAME slot re-processes and the
    /// circle grant riding it finally applies. Marking held hellos seen is exactly how the
    /// E2E stub's circle invite evaporated: claimed at fetch, quarantined at the approval
    /// gate, seen forever. `why` feeds the one-line claim diag in pullMailbox.
    ///
    /// Async since the read model: the verification, the device→account lookup and the circle
    /// membership check are one engine READ pass; the decisions run on the main actor against the
    /// contact / block / tombstone stores; the circle create + bundle add (and the first-page re-seal
    /// for the reply) are a WRITE pass. Every one of those used to run on main per hello, and a
    /// mailbox pass hands over hellos in bursts.
    @discardableResult
    /// `old`: a handshake from before this device lost its history, read again only to learn who is in the
    /// circle (see `LostHistory.isOldHello`).
    private func handleHello(_ payload: Data, viaNearby: Bool = false, senderDevice: String? = nil, old: Bool = false) async -> (consumed: Bool, why: String) {
        guard let engine else { return (false, "engine-not-ready") }
        // [LP circleId][LP circleName][LP bundle][signed profile]
        var off = 0
        guard let circleIdData = lpRead(payload, &off),
              let circleNameData = lpRead(payload, &off),
              let bundle = lpRead(payload, &off), bundle.count >= 32 else { return (true, "malformed") }
        let circleId = String(data: circleIdData, encoding: .utf8) ?? ""
        let circleName = String(data: circleNameData, encoding: .utf8) ?? "Circle"
        guard !circleId.isEmpty else { return (true, "malformed") }
        let profileBlob = payload.subdata(in: (payload.startIndex + off)..<payload.endIndex)
        let idHex = nodeHex(bundle.prefix(32))
        // A hello delivered DIRECTLY teaches us the sender's dialable device id for this account —
        // the reply-path bootstrap (their signed roster supersedes; a wrong hint only misroutes
        // sealed frames, same trust model as invite-link hints).
        if let senderDevice, senderDevice.count == 64, senderDevice.lowercased() != idHex.lowercased() {
            recordDeviceHints(accountHex: idHex, deviceIds: [senderDevice])
        }
        // A handshake from ANOTHER OF MY OWN DEVICES (linked → same identity, same node id). NEVER treat
        // it as a stranger's connection request ("connect with yourself") — just trade self-sync slots so
        // the two devices converge. This is the fix for the "asked to connect with an identity of myself
        // when linking my Mac" bug.
        if idHex == myNodeHex {
            // D8: a seedless device can't MINT its own account-signed profile card (no account key), so it
            // caches the primary's signed card — carried on this self-hello — and rebroadcasts it verbatim.
            if SeedlessState.isEnabled, !profileBlob.isEmpty { await engine.run { $0.setCachedProfile(blob: profileBlob) } }
            if let slot = await SelfSyncCoordinator.shared.sealedLocalSlot(engine: engine) { nearbyBroadcast(23, slot) }
            return (true, "self-device")
        }
        // ONE read pass for everything the decisions below ask the engine.
        struct HelloReads {
            let account: String?        // the account this device id belongs to (device→account), if known
            let engineKnows: Bool       // the engine already lists this account in one of my circles
            let name: String?           // the verified profile name
            let vhex: String?           // BLAKE3 verification hex of the bundle
            let card: ProfileCardFfi?   // the verified business card (nil when the blob is empty / bad)
            let inCircle: Bool          // this circle exists and already lists them (a re-handshake)
        }
        let removedContact = ContactsStore.shared.isContactRemoved(idHex)
        let reads: HelloReads = await engine.run(readOnly: true) { s in
            HelloReads(account: s.accountForDevice(deviceHex: idHex)?.lowercased(),
                       engineKnows: !removedContact && s.circles().contains { c in
                           s.contactNodeIds(circleId: c.id).contains { $0.lowercased() == idHex.lowercased() }
                       },
                       name: s.verifyProfile(bundle: bundle, blob: profileBlob),
                       vhex: try? s.bundleVerificationHex(bundle: bundle),
                       card: profileBlob.isEmpty ? nil : s.verifyProfileCard(bundle: bundle, blob: profileBlob),
                       inCircle: s.circles().contains { $0.id == circleId }
                           && s.contactNodeIds(circleId: circleId).contains { $0.lowercased() == idHex.lowercased() })
        }
        guard self.engine === engine else { return (false, "engine-replaced") }
        // A hello carrying a DEVICE bundle of an account we ALREADY know is not a new person. A linked
        // (seedless) device signs with its own key and carries its own bundle, so without this it lands
        // as a SECOND contact for someone we're already connected to: a connection request from an
        // identity we're already connected to, which — once accepted — shows as "Someone" and is never
        // online, because a contact record built from a device id names no account to route to.
        //
        // The device→account mapping comes from their ACCOUNT-SIGNED roster (`verify_devroster`), so a
        // stranger cannot claim to be somebody's device; an unknown device id maps to nothing and still
        // takes the normal approval path below.
        if let account = reads.account, account != idHex.lowercased() {
            recordDeviceHints(accountHex: account, deviceIds: [idHex])
            HavenLog.sync("hello from \(idHex.prefix(8)) is a DEVICE of known account \(account.prefix(8)) — recorded as their device, not a new contact")
            return (true, "known-device")
        }
        // Blocked people get dropped entirely — no add, no re-add.
        if ConnectionsStore.shared.isBlocked(idHex) { return (true, "blocked") }
        // Someone new reaching us through our invite → hold for approval (don't auto-add).
        // One person scans; the other gets asked, with safety words to verify.
        if !isContact(idHex) {
            // ENGINE-KNOWN MEMBER: the ENGINE already lists this account in one of my circles —
            // an established relationship (I invited or approved them, possibly on a linked
            // device before ContactsStore converged, or ContactsStore lagged a restore). They
            // are not "someone new": re-gating them as a stranger strands every hello they
            // send — on a hosting Mac the circle grant riding the hello was quarantined as a
            // pending request nobody could see, and the circle never formed. Same principle
            // as the device-of-known-account rule above, at account level. Adopt the contact
            // record and continue the normal handshake. A contact the user explicitly REMOVED
            // (LWW tombstone) still takes the approval path.
            if reads.engineKnows {
                let name = reads.name ?? "Someone"
                ContactsStore.shared.add(name: name.isEmpty ? "Someone" : name, idHex: idHex, verificationHex: reads.vhex)
                HavenLog.sync("hello from \(idHex.prefix(8)) is an engine-known circle member — adopted as contact, handshake continues")
            } else {
                // BUT: a non-contact Hello that arrived over the NEARBY mesh is just proximity — another
                // Haven user happened to be in Bluetooth/Wi-Fi range. That must NOT pop a connection request
                // (it did, repeatedly, for everyone nearby). Real new connections come from scanning an
                // invite, which sends a TARGETED Hello over iroh/relay (viaNearby == false) — those still ask.
                if viaNearby || old { return (true, "nearby-stranger") }
                // I ignored this request: their app repeats its hello whenever it runs.
                if ConnectionsStore.shared.isIgnored(idHex) { return (true, "ignored") }
                let name = reads.name ?? "Someone"
                let vhex = reads.vhex ?? ""
                let display = name.isEmpty ? "Someone" : name
                ConnectionsStore.shared.addPending(ConnectionRequest(
                    idHex: idHex, name: display, bundle: bundle,
                    safetyWords: SafetyWords.words(fromHex: vhex)))
                NotificationManager.shared.notify(title: "New connection",
                                                  body: "\(display) wants to connect",
                                                  dedupeKey: "req-\(idHex)")
                ActivityStore.shared.note(id: "req-\(idHex)", kind: "connect",
                                          actorHex: idHex, actorShort: String(idHex.prefix(8)),
                                          snippet: "\(display) wants to connect")
                // NOT consumed: the grant this hello carries must survive until the user decides.
                // Approval re-processes the same mailbox slot on the next poll and applies it.
                return (false, "held-for-approval")
            }
        }
        if let expected = ContactsStore.shared.verification(forNodePrefix: idHex),
           let actual = reads.vhex,
           expected != actual {
            // NOT consumed: the local expectation may be stale (self-sync lag / re-verify) —
            // keep the slot until it clears or the mailbox TTL expires. Same body → same key,
            // so a permanently-wrong hello is bounded by the TTL, not retried forever.
            return (false, "verification-mismatch")
        }
        // A DM circle is strictly its two encoded parties — never let a third party (e.g. a
        // contact who picked up a broadcast Hello) handshake their way into someone else's DM.
        if circleId.hasPrefix("dm:") && !dmCircleAllows(circleId, idHex) { return (true, "dm-third-party") }
        // A member you explicitly removed from this circle must NOT auto-rejoin on their handshake —
        // but silently DROPPING it made a removal permanent AND mutual. The tombstone only ever
        // clears on YOUR side when YOU re-add them, so once two people had removed each other
        // neither could reconnect by any route: their deliberate request died on your tombstone,
        // yours died on theirs, and both sides just saw "waiting" forever. Ask instead of dropping —
        // consent is still required, nothing auto-rejoins, and approving clears the tombstone.
        // Proximity and DM hellos keep dropping: neither is a deliberate request.
        if ConnectionsStore.shared.isRemovedFromCircle(idHex, circleId: circleId) {
            if viaNearby || old || circleId.hasPrefix("dm:") { return (true, "removed-from-circle") }
            if ConnectionsStore.shared.isIgnored(idHex) { return (true, "ignored") }
            let name = reads.name ?? "Someone"
            let vhex = reads.vhex ?? ""
            let display = name.isEmpty ? "Someone" : name
            ConnectionsStore.shared.addPending(ConnectionRequest(
                idHex: idHex, name: display, bundle: bundle,
                safetyWords: SafetyWords.words(fromHex: vhex)))
            NotificationManager.shared.notify(title: "New connection",
                                              body: "\(display) wants to connect",
                                              dedupeKey: "req-\(idHex)")
            ActivityStore.shared.note(id: "req-\(idHex)", kind: "connect",
                                      actorHex: idHex, actorShort: String(idHex.prefix(8)),
                                      snippet: "\(display) wants to connect")
            // NOT consumed — the grant must survive until the user decides (stranger parity).
            return (false, "removed-needs-approval")
        }
        // A circle/DM the user DELETED must not be re-created by a bare handshake (LWW) — respect the
        // deletion. The user re-opens it explicitly (startDM/createCircle) if they want it back.
        if circleId != "default", CircleDeletionStore.isDeleted(circleId) { return (true, "circle-deleted") }
        // Ensure the circle exists on our side, then add the sender to it (the WRITE pass).
        let isNewCircle = circleId != "default" && !circles.contains { $0.id == circleId }
        // A re-handshake (the circle exists and already lists them) changes nothing in the engine:
        // createCircle and addContactBundle are both no-ops for it. Skipping the call also skips the
        // persist below — every live hello from a friend used to export the whole engine.
        let added: Bool = reads.inCircle ? true : await engine.run { s in
            s.createCircle(id: circleId, name: circleName)
            return (try? s.addContactBundle(circleId: circleId, bundle: bundle)) != nil
        }
        guard self.engine === engine else { return (false, "engine-replaced") }
        if isNewCircle, !old {
            let who = ContactsStore.shared.name(forNodePrefix: idHex) ?? "Someone"
            NotificationManager.shared.notify(title: "Added to a circle",
                                              body: "\(who) added you to “\(circleName)”",
                                              dedupeKey: "circle-\(circleId)")
            ActivityStore.shared.note(id: "circle-\(circleId)", kind: "circle", circleId: circleId,
                                      actorHex: idHex, actorShort: String(idHex.prefix(8)),
                                      snippet: "\(who) added you to “\(circleName)”")
        }
        guard added else {
            return (false, "engine-add-failed")   // transient — leave the slot for the next poll
        }
        dialTargetsCache.removeAll()   // a just-handshaked member must be dialable now, not in 10s
        // "Heard" only when the hello came over a LIVE lane. A mailbox hello can be minutes old and
        // says nothing about reachability — recording it made the next sync pass treat the peer as
        // warm and skip the hello/roster that completes the handshake on their side.
        if viaNearby || senderDevice != nil { recordHeard(idHex) }
        // Fresh reachability evidence (a live-lane hello, or a brand-new member): clear their dial
        // backoff. Not for every old mailbox hello from a known member — that is no evidence at all.
        if senderDevice != nil || !reads.engineKnows {
            forgiveDials(accountHex: idHex, extra: senderDevice.map { [$0] } ?? [])
        }
        if !reads.inCircle {
            HavenPerf.shared.noteInboundChange("hello c=\(circleId.prefix(10))")
            persist()
        }
        await reloadCircles()
        if old { refresh(); return (true, "applied-again") }
        if let card = reads.card, !card.name.isEmpty {
            ContactsStore.shared.setCard(idHex: idHex, name: card.name, bio: card.bio, link: card.link,
                                         avatar: card.avatar, emoji: card.emoji)
        }
        // Reply so the circle is mutual + back-fill its posts to them — but at most once per peer
        // per cooldown window. A hello reply is itself a hello, so a peer that echoes ours back
        // (e.g. a different client that doesn't suppress its own reply) would otherwise trigger an
        // INFINITE handshake ping-pong, each round re-verifying signatures + re-rendering our
        // avatar + re-sending every post — which pins the main thread and freezes the app.
        let replyKey = "\(idHex)|\(circleId)"
        let now = Date()
        if let last = lastHelloReply[replyKey], now.timeIntervalSince(last) < 20 {
            refresh()
            return (true, "applied")   // already handshaked this peer/circle very recently — don't echo back
        }
        lastHelloReply[replyKey] = now
        let isDM = circleId.hasPrefix("dm:")
        if let hello = helloPayload(circleId: circleId, circleName: circleName) {
            sendIroh(0, hello, to: idHex)
            if circleId == "default" { nearbyBroadcast(0, hello) }
            let meHex = myNodeHex
            Task { await SharedStore.putHello(circleId: circleId, toHex: idHex, fromHex: meHex, hello: hello, force: true) }
        }
        // A PAGE, not the whole history — see "Lazy history (wire 34)".
        //
        // This is the moment someone is added, and it used to re-seal and ship every event I have
        // ever authored to the circle. For an account carrying an imported archive that is hundreds
        // of envelopes and the entire media backlog behind them, before the new member has looked at
        // anything. They get the newest screenful now and ask for older pages as they scroll, the
        // same way media is fetched only when a tile appears.
        //
        // DMs are exempt: a conversation is read from the beginning and is small enough that paging
        // it would cost a round trip to save nothing.
        //
        // The re-seal is a signature per event — engine work, on its actor.
        let firstPage: [Data] = await engine.run { s in
            isDM ? s.syncEnvelopes(circleId: circleId)
                 : s.syncEnvelopesPage(circleId: circleId, beforeMs: 0, limit: Self.historyPageSize)
        }
        await durableKeyState(engine, within: Self.keyStateSoon)
        guard self.engine === engine else { return (true, "applied") }
        for env in firstPage {
            sendIroh(1, eventPayload(circleId, env), to: idHex)
            if !isDM { nearbyBroadcast(1, eventPayload(circleId, env)) }
            Task { await SharedStore.uploadEvent(circleId: circleId, env: env) }
        }
        // …and tell THIS peer where the circle's relays are, now, behind the events (which carry
        // the key the announce is sealed under). Android has always done this in its per-peer
        // sync; here a peer learned the relays only from the broadcast re-announce — every ten
        // minutes on a phone — or from the relay's own mailbox, which they cannot read before
        // they know the relay. A friend with no relay of their own, whose invite I took, was left
        // with nowhere to exchange anything with me for minutes: nothing of theirs arrived.
        await announceRelays(circleId: circleId, to: idHex, engine: engine)
        refresh()
        return (true, "applied")
    }

    /// How many relay announces each peer has been sent directly (by account hex) — what a test
    /// reads; nothing in the app does.
    private(set) var relayAnnouncesSent: [String: Int] = [:]

    /// The relays worth telling a peer about for `circleId`: the ones with proof of life in the
    /// last five minutes or a public HTTPS address, plus one this device is hosting — the same
    /// rule `reannounceOwnRelay` broadcasts by. Announcing every relay ever learned made dead
    /// relay ids echo around the mesh forever.
    func relaysWorthAnnouncing(circleId: String) -> [String] {
        var hexes = RelayMailboxStore.shared.relays(forCircle: circleId).filter { hex in
            guard !hex.hasPrefix("s3:"), hex.count == 64 else { return false }
            if RelayHealth.shared.provenAlive(hex, withinMs: 300_000) { return true }
            let urls = RelayMailboxStore.shared.httpInterface(hex)?.urls ?? []
            return urls.contains { $0.hasPrefix("https://") && RelayMailboxStore.urlReachableByOthers($0) }
        }
        if RelayHost.shared.serving, RelayHost.shared.nodeId.count == 64, !hexes.contains(RelayHost.shared.nodeId) {
            hexes.append(RelayHost.shared.nodeId)
        }
        return hexes
    }

    /// Send one peer the circle's relay announces (frame 19), sealed under the circle's key.
    private func announceRelays(circleId: String, to idHex: String, engine: Engine) async {
        let plains = relaysWorthAnnouncing(circleId: circleId).map { relayAnnounceData($0) }
        guard !plains.isEmpty else { return }
        let sealed: [Data] = await engine.run { s in
            plains.compactMap { try? s.sealCircleMedia(circleId: circleId, data: $0) }
        }
        guard self.engine === engine else { return }
        for blob in sealed {
            var p = Data(); lpAppend(&p, Data(circleId.utf8)); p.append(blob)
            sendIroh(19, p, to: idHex)
        }
        relayAnnouncesSent[idHex.lowercased(), default: 0] += sealed.count
        HavenLog.relay("relay announce → \(idHex.prefix(8)) circle=\(circleId.prefix(12)) relays=\(sealed.count)")
    }
    /// Cooldown to break handshake ping-pong (see handleHello). Keyed by "<peerHex>|<circleId>".
    private var lastHelloReply: [String: Date] = [:]

    /// "<acctHex>|<circleId>" keys whose next fan-out hello must NOT be warm-skipped —
    /// populated at invite time so the circle grant always ships immediately.
    private var pendingForcedHellos: Set<String> = []
    func forceHelloNextSync(_ idHex: String, circleId: String) {
        pendingForcedHellos.insert("\(idHex.lowercased())|\(circleId)")
    }

    /// `senderDevice` = the authenticated transport id this frame arrived from (nil for nearby /
    /// relay-unwrapped frames), used to tell a CONTACT's delivery apart from one of my own devices'.
    private func handleEvent(_ payload: Data, senderDevice: String? = nil, viaNearby: Bool = false) {
        guard let engine else { return }
        // [LP circleId][sealed envelope]
        var off = 0
        guard let circleIdData = lpRead(payload, &off) else { return }
        let circleId = String(data: circleIdData, encoding: .utf8) ?? ""
        let envelope = payload.subdata(in: (payload.startIndex + off)..<payload.endIndex)
        guard !circleId.isEmpty, !envelope.isEmpty else { return }
        // Did this come from one of MY devices? Those already have it; re-sharing would only waste
        // radio. Do NOT treat `viaNearby` as own-device: Multipeer also carries CONTACT content when
        // a friend is in the room, and suppressing fan-out there left my other linked devices
        // (off-mesh / different network) without the event until a slow catch-up — or never, if
        // their mailbox path was unauthorized. Loop safety is `receive` returning true only for NEW
        // events (siblings that already hold it stop here).
        // Snapshot own-device ids OFF the hot path's main-thread lock chain: mine set is small and
        // changes only on link/revoke — cache for a few seconds so burst receives don't call
        // deviceNodeIdsFor on main while utility workers hold the engine.
        let fromOwnDevice = senderDevice.map { self.isOwnDeviceHex($0) } ?? false
        // receive() verifies + decrypts — real CPU per frame, and event frames arrive in BURSTS
        // during a sync. Do the crypto off-main; hop back only for the (already-coalesced) applies.
        Task { @MainActor [weak self] in
            let outcome = await engine.run { s in
                Self.receiveOutcome(s, circleId: circleId, envelope: envelope)
            }
            guard outcome.applied else { return }
            guard let self, self.engine === engine else { return }
            #if DEBUG
            HavenPerf.shared.noteApplied("live c=\(circleId.prefix(10)) tag=\(envelope.first.map { String(format: "%02x", $0) } ?? "--") from=\(senderDevice?.prefix(8) ?? "?") own=\(fromOwnDevice) nearby=\(viaNearby)")
            #endif
            // FAN OUT to my other devices. A sender dials the device ids its copy of my roster
            // resolves — often just one — so a DM delivered straight to my Mac never reached my
            // iPhone, which was left waiting on a mailbox poll (and got nothing at all if the
            // relay refused it). The send path has always done this for my OWN posts via
            // liveDeliverToMyDevices; the receive path must for CONTACT posts too.
            // Only a real change fans out / pushes — a roster repeat is already on my other devices.
            if !fromOwnDevice, outcome == .changed {
                self.liveDeliverToMyDevices(1, payload)
                // Internet/relay path only: Multipeer already flooded the local mesh, so
                // re-broadcasting nearby would amplify. Off-mesh siblings still need iroh above.
                if !viaNearby {
                    self.nearbyBroadcast(1, payload, class: .bulk)
                }
                // Linked-device push path: iroh live-deliver reaches an awake Mac, but a Mac that
                // is only hosting in the background (or whose APNs silent path is flaky) still
                // needs the sealed event inline on a content-available push. Mailbox poll already
                // does this; live contact delivery was the remaining hole for
                // "iPhone got mom's notification, linked Mac stayed empty".
                PushManager.shared.syncSelf(event: envelope.base64EncodedString())
            }
            // Hearing a message is proof of life — refresh "last seen" for a DM's partner.
            if circleId.hasPrefix("dm:"), let partner = self.dmPartnerHex(circleId) { self.recordHeard(partner) }
            self.invalidateMessagesCache(circleId)
            self.invalidateSyncBundle(circleId)
            // coalesced — a sync burst writes once, not per event; a roster repeat owes no export
            if outcome == .changed {
                HavenPerf.shared.noteInboundChange("live c=\(circleId.prefix(10)) tag=\(envelope.first.map { String(format: "%02x", $0) } ?? "--")")
                self.schedulePersist()
            }
            self.scheduleRefresh()             // coalesced feed rebuild
            self.scheduleRequestMissingMedia() // coalesced media pull (scans the whole feed)
            self.scheduleCircleSideEffects(circleId)  // notify + badge + DM media, coalesced off-main
        }
    }

    /// Cached set of my account + device hexes for own-device fan-out gating (handleEvent hot path).
    private var ownDeviceHexCache: (at: UInt64, set: Set<String>) = (0, [])
    private func isOwnDeviceHex(_ hex: String) -> Bool {
        let nowMs = now()
        if nowMs &- ownDeviceHexCache.at > 15_000 || ownDeviceHexCache.set.isEmpty {
            guard engine != nil else { return false }
            var s = Set(cachedDeviceIds(myNodeHex).map { $0.lowercased() })   // the read model, never the engine
            s.insert(myNodeHex.lowercased())
            s.insert(myDeviceNodeHex.lowercased())
            ownDeviceHexCache = (nowMs, s)
        }
        return ownDeviceHexCache.set.contains(hex.lowercased())
    }

    /// Coalesce notify/badge/DM-media side effects after ingest. A mailbox batch used to call
    /// `notifyNewest` → `messages(in:)` → full `feed()` **per envelope on the main actor**, which
    /// is the Mac beachball under concurrent export/receive.
    private var pendingSideEffectCircles = Set<String>()
    private var sideEffectsPending = false
    private func scheduleCircleSideEffects(_ circleId: String) {
        pendingSideEffectCircles.insert(circleId)
        guard !sideEffectsPending else { return }
        sideEffectsPending = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            let cids = self.pendingSideEffectCircles
            self.pendingSideEffectCircles.removeAll(keepingCapacity: true)
            self.sideEffectsPending = false
            await self.runCircleSideEffects(cids)
        }
    }
    @MainActor
    private func runCircleSideEffects(_ cids: Set<String>) async {
        guard let engine, !cids.isEmpty else { return }
        let retentionByCid = Dictionary(uniqueKeysWithValues: cids.map {
            ($0, CircleSettingsStore.shared.retentionSecs($0))
        })
        let nowMs = now()
        var gens: [String: UInt64] = [:]
        for cid in cids { gens[cid] = messagesGeneration[cid] ?? 0 }
        // One feed() per touched circle, serialized with other engine work — never on main.
        let feeds: [String: [FeedItemFfi]] = await engine.run { s in
            var out: [String: [FeedItemFfi]] = [:]
            for cid in cids {
                out[cid] = s.feed(circleId: cid, nowMs: nowMs,
                                  viewerRetentionSecs: retentionByCid[cid] ?? nil)
            }
            return out
        }
        guard self.engine === engine else { return }
        var anyDM = false
        for cid in cids {
            let raw = feeds[cid] ?? []
            storeMessages(cid, raw, readAt: nowMs, generation: gens[cid])   // the read model, published
            let cutoff = dmClearedBefore[cid]
            let items = cutoff.map { c in raw.filter { $0.createdAt >= c } } ?? raw
            applyNotifyFromItems(items, circleId: cid)
            if cid.hasPrefix("dm:") {
                anyDM = true
                requestMissingDMMedia(cid)
            } else {
                bumpUnseenFromItems(items, circleId: cid)
            }
        }
        if anyDM { recomputeUnreadDMs() }
        // Refresh the in-app activity list off this same coalesced pass (its own engine hop,
        // deduped by event id — an ingest burst pulls once).
        ActivityStore.shared.pull(engine: engine)
    }

    private static func newestToAnnounce(_ items: [FeedItemFfi]) -> FeedItemFfi? {
        AlertHold.newest(items.filter { !$0.isMe }, at: \.createdAt, takenBack: \.unsent) { NotificationManager.shared.hasNotified($0.id) }
    }

    /// Same rules as `notifyNewest` but with a pre-fetched feed (no engine lock on main).
    private func applyNotifyFromItems(_ items: [FeedItemFfi], circleId: String) {
        guard let newest = Self.newestToAnnounce(items) else { return }
        guard now() &- newest.createdAt < 10 * 60 * 1000 else { return }
        // Mirror into the in-app activity list — the list must be complete even when the banner
        // is suppressed (foreground, deduped, unauthorized). Same event id as the engine pull.
        ActivityStore.shared.noteFeedItem(newest, circleId: circleId)
        let name = ContactsStore.shared.name(forNodePrefix: newest.authorShort) ?? "Someone"
        // A locked circle shows only "New activity"; otherwise the notification-privacy level
        // (Settings) caps the banner exactly as the NSE does for pushes.
        let banner = LocalBannerPrivacy.banner(name: name, isDM: circleId.hasPrefix("dm:"), isStory: newest.story,
                                         body: newest.body,
                                         locked: CircleSettingsStore.shared.biometricRequired(circleId),
                                         detail: SharedNotificationPrivacy.detail)
        let show = {
            NotificationManager.shared.notify(title: banner.title, body: banner.body, dedupeKey: newest.id,
                                              deepLink: DeepLink.interactionLink(circleId: circleId, postId: newest.id))
        }
        #if os(macOS)
        // The text is in; its pictures may still be on their way. The Mac keeps running, so its banner
        // waits for a look at them (bounded). On iPhone the notification extension does this: a
        // background app is about to be suspended, and a banner held here could come hours late.
        guard !canSee(newest) else { show(); return }
        guard heldBanners.insert(newest.id).inserted else { return }
        Task { @MainActor [weak self] in
            _ = await AlertHold.wait { [weak self] in self?.canSee(newest) ?? true }
            self?.heldBanners.remove(newest.id)
            show()
        }
        #else
        show()
        #endif
    }
    /// Items whose banner is waiting for their pictures.
    private var heldBanners: Set<String> = []

    /// Same rules as `bumpUnseen` with a pre-fetched feed.
    private func bumpUnseenFromItems(_ items: [FeedItemFfi], circleId: String) {
        if circleId.hasPrefix("dm:") { return }   // watermark path via recomputeUnreadDMs
        let inbound = items.filter { !$0.isMe && !$0.unsent }
        guard let newest = inbound.max(by: { $0.createdAt < $1.createdAt }) else { return }
        guard now() &- newest.createdAt < 5 * 60 * 1000 else { return }
        guard lastCountedUnseen[circleId] != newest.id else { return }
        lastCountedUnseen[circleId] = newest.id
        if lastCountedUnseen.count > 500 { lastCountedUnseen.removeAll() }
        unseenCircle += 1
    }

    func markCircleSeen() { unseenCircle = 0 }

    /// Inbound messages in a DM newer than its read watermark (see `DMReadStore`).
    func unreadMessages(in circleId: String) -> Int {
        let wm = DMReadStore.shared.watermark(circleId)
        return messages(in: circleId).filter { !$0.isMe && !$0.unsent && $0.createdAt > wm }.count
    }

    /// The user is viewing a DM thread: advance its watermark past the newest visible message and
    /// refresh the badges. (Opening the Messages TAB marks nothing read — only actually viewing a
    /// conversation does.)
    func markThreadRead(_ circleId: String) {
        let newest = messages(in: circleId).map(\.createdAt).max() ?? 0
        DMReadStore.shared.markRead(circleId, newestMessageAt: newest)
        recomputeUnreadDMs()
    }

    /// Messages-tab badge = number of CONVERSATIONS with unread messages. Watermark-based, not a
    /// session counter — it survives relaunch and clears only when threads are actually read.
    func recomputeUnreadDMs() {
        let n = dmCircles.reduce(0) { $0 + (unreadMessages(in: $1.id) > 0 ? 1 : 0) }
        if n != unseenMessages { unseenMessages = n }
    }

    /// True while a contact-roster pull pass is running. Without it the 20s sync tick spawned a fresh
    /// pass every time regardless of whether the previous one had finished — and each pass makes
    /// network calls with 60s timeouts, so they overlapped and accumulated without bound.
    private var rosterPullInFlight = false

    /// Media re-uploads someone else asked for: what's in flight, and when each ref was last served.
    /// Both bound an operation a PEER triggers — without them a circle member can spend my upload
    /// bandwidth at will, and concurrent asks for one ref each start their own upload.
    private var mediaWantedInFlight: Set<String> = []
    private var mediaWantedServedAt: [String: Date] = [:]
    /// Per-ref throttle for acting on unsolicited frame-32 announces (the author push-ahead).
    private var announcedMediaAt: [String: UInt64] = [:]

    /// The newest inbound item already counted toward each circle's badge.
    ///
    /// Without this the badge only ever climbed. `bumpUnseen` runs on ANY change in a circle — a
    /// history backfill, an epoch-rotation re-seal, a reaction to an old post, a re-sync of a message
    /// already shown — and it incremented every time as long as the newest inbound item happened to
    /// be less than five minutes old. So ONE recent post could raise the badge indefinitely while
    /// nothing new had actually arrived. `notifyNewest` right below already dedupes by item id for
    /// precisely this reason; the badge never did.
    ///
    /// Deliberately NOT cleared by `markCircleSeen`: after you've read the circle, a later re-sync of
    /// that same message must not be counted as new again.
    private var lastCountedUnseen: [String: String] = [:]

    /// Count a fresh inbound item as "unseen" for the badge (ignores historical back-fill).
    private func bumpUnseen(_ circleId: String) {
        if circleId.hasPrefix("dm:") { recomputeUnreadDMs(); return }   // DMs: watermark-based, always exact
        let inbound = messages(in: circleId).filter { !$0.isMe && !$0.unsent }
        guard let newest = inbound.max(by: { $0.createdAt < $1.createdAt }) else { return }
        guard now() &- newest.createdAt < 5 * 60 * 1000 else { return }   // recent only
        guard lastCountedUnseen[circleId] != newest.id else { return }    // already counted this one
        lastCountedUnseen[circleId] = newest.id
        if lastCountedUnseen.count > 500 { lastCountedUnseen.removeAll() }   // bound it
        unseenCircle += 1
    }

    /// Post a local notification for the newest inbound item in a circle (no server).
    private func notifyNewest(in circleId: String) {
        guard let newest = Self.newestToAnnounce(messages(in: circleId)) else { return }
        // FRESH items only (mirrors bumpUnseen). This fires on ANY change in the circle — a
        // history backfill, an epoch-rotation re-seal, a reaction to an old post — and then
        // notifies about the newest EXISTING message, not what actually arrived. Combined with
        // a wiped/fresh dedupe store that meant the same old message notified again and again;
        // an old message re-surfacing is never worth a banner.
        guard now() &- newest.createdAt < 10 * 60 * 1000 else { return }
        ActivityStore.shared.noteFeedItem(newest, circleId: circleId)   // list stays complete (see applyNotifyFromItems)
        let name = ContactsStore.shared.name(forNodePrefix: newest.authorShort) ?? "Someone"
        // A biometric-locked circle must not spill its content (or even who/where) onto the lock
        // screen — mirror the NSE's redaction for this in-process notification path too.
        // A locked circle shows only "New activity"; otherwise the notification-privacy level
        // (Settings) caps the banner exactly as the NSE does for pushes.
        let banner = LocalBannerPrivacy.banner(name: name, isDM: circleId.hasPrefix("dm:"), isStory: newest.story,
                                         body: newest.body,
                                         locked: CircleSettingsStore.shared.biometricRequired(circleId),
                                         detail: SharedNotificationPrivacy.detail)
        NotificationManager.shared.notify(title: banner.title, body: banner.body, dedupeKey: newest.id,
                                          deepLink: DeepLink.interactionLink(circleId: circleId, postId: newest.id))
    }
}

// MARK: - Relay history resync hooks (RelayHistoryResync.swift)
//
// The deep relay pass lives in its own file; these are the few FeedStore internals it needs. Nothing
// here fans out, pushes, or notifies — history that arrives this way is old news.
extension FeedStore {
    var relayHistoryEngine: Engine? { engine }

    /// Save the engine state NOW (not on the debounce): the resync commits a batch's keys to its
    /// journal and the seen-set only after the events they carry are on disk. Same shape as the
    /// history handoff's page save — whatever was waiting on the debounced export rides this one.
    func relayHistorySave() async -> Bool {
        guard let engine else { return false }
        persistDebouncePending = false
        persistReason = ""
        let waiting = afterPersist
        afterPersist.removeAll()
        deferredMarkKeys = 0
        let destination: @Sendable () async -> URL? = { [weak self] in await self?.persistDestination(for: engine) }
        let saved = await StatePersister.shared.persist(engine: engine, reason: "relay-history", to: destination)
        for f in waiting { f(saved) }
        return saved
    }

    /// Events landed in these circles: drop the stale reads and repaint once.
    func relayHistoryLanded(circleIds: Set<String>) {
        for cid in circleIds { invalidateMessagesCache(cid); invalidateSyncBundle(cid) }
        refresh()
    }

    func relayHistoryMediaLanded(_ ref: String) { mediaArrived(ref) }
}

/// A link grant (frame 29) that was issued, kept so it can be sent again.
///
/// The grant goes out once, when the owner confirms. If it is lost on the way (the new device
/// reloading, either side changing network, a dropped connection) the new device keeps asking with
/// the same request, and a ticket that has been used answers nothing. So the primary remembers
/// what it issued and, for the ticket's remaining life, repeats it — to the device it was issued
/// for and to no other. Nothing new is signed and no confirmation is skipped: the owner already
/// approved exactly this device, and these are the bytes they approved.
struct IssuedEnrollGrant {
    let secret: Data
    let deviceHex: String
    let grant: Data
    let issuedAt: UInt64

    /// The grant to send again, if `payload` is a genuine request under the same ticket, from the
    /// same device, while the ticket would still have been live. `nil` for anything else.
    func repeatFor(request payload: Data, now: UInt64) -> Data? {
        guard now >= issuedAt, now - issuedAt < 600,
              let req = try? enrollVerifyRequest(secret: secret, wire: payload, now: now, maxAgeSecs: 600) else { return nil }
        let asking = req.deviceBundle.prefix(32).map { String(format: "%02x", $0) }.joined()
        return asking == deviceHex.lowercased() ? grant : nil
    }
}

// MARK: - Custom emoji, GIF reactions (docs/GIFS-AND-CUSTOM-EMOJI.md)

extension FeedStore {
    /// Why an add / GIF reaction was refused, in words a person can read.
    struct EmojiAddError: Error, Equatable { let message: String }

    /// The last GIF the app staged or reacted with — `last_gif` in the QA dump.
    static var qaLastGif: [String: Any] = [:]
    /// The last emoji/GIF QA op and its error — `last_op` in the QA dump.
    static var qaLastOp: [String: Any] = [:]

    static func emojiEntry(_ e: CircleEmojiFfi) -> EmojiSetEntry {
        EmojiSetEntry(name: e.name, ref: e.contentRef, animated: e.animated, width: Int(e.w), height: Int(e.h),
                      bytes: Int(e.bytes), author: e.author, token: e.token)
    }

    /// Reload one circle's custom emoji set from the engine's reducer into `CustomEmojiStore`.
    func refreshEmojiSet(_ circleId: String) {
        guard let engine else { return }
        Task { @MainActor [weak self] in
            let set = await engine.run(readOnly: true) { s in s.circleEmoji(circleId: circleId) }
            guard let self, self.engine === engine else { return }
            CustomEmojiStore.shared.setCircle(circleId, set.map(Self.emojiEntry))
        }
    }

    /// Add a custom emoji to a circle from the add sheet: the picked image is already within the caps
    /// (`EmojiImagePrep`); the core's sniffer and cap checks run again here regardless.
    func addCustomEmoji(circleId: String, name: String, prepared p: EmojiImagePrep.Prepared) async -> Result<Void, EmojiAddError> {
        guard let engine else { return .failure(.init(message: String(localized: "Haven isn't ready yet."))) }
        guard EmojiName.isValid(name) else { return .failure(.init(message: String(localized: "Use lowercase letters, numbers, - or _ (up to 32)."))) }
        guard !CustomEmojiStore.shared.circleSet(circleId).contains(where: { $0.name == name }) else {
            return .failure(.init(message: String(localized: "That name is already used in this circle.")))
        }
        // The core decides what the bytes are — never the file name or a type the picker reported.
        guard let info = emojiSniffImage(bytes: p.data) else { return .failure(.init(message: String(localized: "Couldn't read that image."))) }
        let cap = info.animated ? EmojiLimits.emojiAnimatedBytes : EmojiLimits.emojiStaticBytes
        guard p.data.count <= cap, Int(max(info.w, info.h)) <= EmojiLimits.emojiMaxEdge else {
            return .failure(.init(message: String(localized: "That image is too big. Emoji can be up to 256 px, 256 KB (2 MB if animated).")))
        }
        guard let ref = await MediaStore.shared.addAnimatedImage(data: p.data) else {
            return .failure(.init(message: String(localized: "Couldn't store that image.")))
        }
        let ts = now()
        guard let a = await authorEvent(engine, circleId: circleId, createdAt: nil, { s in
            try s.addEmoji(circleId: circleId, name: name, contentRef: ref, animated: info.animated,
                           w: info.w, h: info.h, bytes: UInt64(p.data.count), createdAt: ts)
        }), self.engine === engine else {
            return .failure(.init(message: String(localized: "Couldn't add that emoji.")))
        }
        enqueueAuthoredMedia([ref], circleId: circleId, engine: engine)   // upload before broadcast
        broadcastEvent(circleId, a, silent: true)
        refreshEmojiSet(circleId)
        return .success(())
    }

    /// The raw-bytes entry (QA driver, drag-and-drop): `autoFit` runs the same resize the add sheet
    /// does; without it, anything over the caps is refused as it arrived.
    func addCustomEmoji(circleId: String, name: String, imageData: Data, autoFit: Bool) async -> Result<Void, EmojiAddError> {
        if autoFit {
            switch await Task.detached(priority: .userInitiated, operation: { EmojiImagePrep.prepare(imageData) }).value {
            case .success(let p): return await addCustomEmoji(circleId: circleId, name: name, prepared: p)
            case .failure: return .failure(.init(message: String(localized: "That image is too big or unreadable.")))
            }
        }
        guard let info = emojiSniffImage(bytes: imageData) else { return .failure(.init(message: String(localized: "Couldn't read that image."))) }
        return await addCustomEmoji(circleId: circleId, name: name,
                                    prepared: .init(data: imageData, animated: info.animated, width: Int(info.w), height: Int(info.h)))
    }

    /// Remove a custom emoji you added.
    func removeCustomEmoji(circleId: String, name: String) {
        guard let engine else { return }
        let ts = now()
        Task { @MainActor [weak self] in
            guard let self, let a = await self.authorEvent(engine, circleId: circleId, createdAt: nil, { s in
                try s.removeEmoji(circleId: circleId, name: name, createdAt: ts)
            }), self.engine === engine else { return }
            self.broadcastEvent(circleId, a, silent: true)
            self.refreshEmojiSet(circleId)
        }
    }

    /// React with a GIF: the (≤ 2 MB, animated) image is stored as ordinary sealed media, queued for
    /// the circle's relay BEFORE the reaction goes out, and the reaction is `gif:<ref>`.
    func reactGif(circleId: String, target: String, data: Data) async -> Result<Void, EmojiAddError> {
        guard let engine else { return .failure(.init(message: String(localized: "Haven isn't ready yet."))) }
        guard let info = emojiSniffImage(bytes: data), info.animated else {
            return .failure(.init(message: String(localized: "That isn't an animated image.")))
        }
        guard data.count <= EmojiLimits.reactionBytes else {
            Self.qaLastGif = ["animated": true, "bytes": data.count, "attached": false]
            return .failure(.init(message: String(localized: "That GIF is too big for a reaction. The limit is 2 MB.")))
        }
        guard let ref = await MediaStore.shared.addAnimatedImage(data: data), let reaction = ReactionKind.gifReaction(forRef: ref) else {
            return .failure(.init(message: String(localized: "Couldn't store that GIF.")))
        }
        enqueueAuthoredMedia([ref], circleId: circleId, engine: engine)
        Self.qaLastGif = ["animated": true, "bytes": data.count, "attached": true]
        await reactMessageNow(in: circleId, target, reaction)
        return .success(())
    }
}

#if DEBUG
extension FeedStore {
    /// The dump's `emoji` section — exact shape in docs/GIFS-AND-CUSTOM-EMOJI.md ▸ Soren QA coverage.
    private func qaEmojiDump(_ snapshot: [QaCircleSnapshot]) -> [String: Any] {
        let store = CustomEmojiStore.shared
        var resolved = 0, unresolved = 0
        var chips = (emoji: 0, custom: 0, gif: 0)
        func count(body: String, circleId: String) {
            for seg in EmojiToken.segments(body) {
                if case .emoji(let n, let r) = seg {
                    if store.resolve(name: n, ref8: r, circleId: circleId) != nil { resolved += 1 } else { unresolved += 1 }
                }
            }
        }
        func count(reactions: [ReactionFfi]) {
            for r in reactions {
                switch ReactionKind.parse(r.emoji) {
                case .custom?: chips.custom += 1
                case .gif?: chips.gif += 1
                default: chips.emoji += 1
                }
            }
        }
        for snap in snapshot {
            for item in snap.items where !item.unsent {
                count(body: item.body, circleId: snap.circle.id)
                count(reactions: item.reactions)
                for c in item.comments {
                    count(body: c.body, circleId: snap.circle.id)
                    count(reactions: c.reactions)
                }
            }
        }
        let m = AnimationCoordinator.shared.qaCounts
        let last = Self.qaLastGif
        return [
            "circle_set": store.circleSet(activeCircleId).map {
                ["name": $0.name, "ref": $0.ref, "animated": $0.animated, "bytes": $0.bytes] as [String: Any]
            },
            "inline": ["resolved": resolved, "unresolved": unresolved],
            "relay_packs": RelayEmojiPacks.shared.qaDump(),
            "reaction_chips": ["emoji": chips.emoji, "custom": chips.custom, "gif": chips.gif],
            "motion": ["mode": MotionStore.shared.qaName, "playing": m.playing, "resting": m.resting,
                       "max_playing_large": m.maxPlayingLarge] as [String: Any],
            "last_gif": ["animated": (last["animated"] as? Bool) ?? false, "bytes": (last["bytes"] as? Int) ?? 0,
                         "attached": (last["attached"] as? Bool) ?? false] as [String: Any],
        ]
    }
}
#endif

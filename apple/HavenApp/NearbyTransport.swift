import Foundation
import MultipeerConnectivity
#if canImport(UIKit)
import UIKit
#endif

/// Nearby offline transport over MultipeerConnectivity — spans Bluetooth + peer-to-peer
/// Wi-Fi with no internet or router, and forms a small mesh. It carries the exact same
/// sealed protocol frames ([type][payload]) as the iroh path, so two phones in the same
/// room sync even fully offline. The bytes are already E2E-encrypted by the core; the
/// Multipeer link adds its own transport encryption on top.
///
/// ## Heat / flood policy
///
/// Field log (Mac↔iPhone): continuous Multipeer at ~kpkt/s cooked the phone. Two rules:
///
/// 1. **Discovery only when needed** — advertise/browse for a short window at start or
///    `nudgeDiscovery()`, then park if nobody connects. Session stays up while peers exist.
/// 2. **Send rate limit** — token bucket on outbound frames (moderate sustained rate). Control
///    frames (hello, roster, small signals) get priority; media/history bulk shares the bucket
///    and is paced so neither side can flood the link.
///
/// ## Bonjour cancel crash
///
/// Field (Haven + HavenStub): `EXC_BREAKPOINT` in `_CFAssertMismatchedTypeID` →
/// `CFRunLoopSourceInvalidate` → `_BrowserCancel(__CFNetServiceBrowser*)` when Multipeer
/// discovery is stop/start thrash'd. CFNetwork's browser cancel is async on the main run
/// loop; double-stop, stop-while-start, or reusing a half-cancelled browser traps. We:
/// - track explicit start flags (never double-stop),
/// - settle ≥1s between stop and start,
/// - nil delegates + **retire** the old browser/advertiser (keep alive until cancel finishes)
///   and build fresh ones for the next start.
final class NearbyTransport: NSObject {
    private let serviceType = "haven-circle"   // 1–15 chars, lowercase + hyphens
    private let peerID: MCPeerID
    private let session: MCSession
    /// Rebuilt after every stop — never reuse a Multipeer discovery object mid-cancel.
    private var advertiser: MCNearbyServiceAdvertiser
    private var browser: MCNearbyServiceBrowser

    private let onInbound: (Data) -> Void
    private let onPeerConnected: () -> Void
    /// All MCSession reads/writes happen here, never on the main thread.
    private let sendQueue = DispatchQueue(label: "haven.nearby.send", qos: .utility)

    // MARK: - Rate limit (token bucket)

    /// Sustained outbound budget. Field heat needed a ceiling, but media chunks are 32 KB sealed
    /// (~34–40 KB frames): at 64 KB/s a multi‑MB video finished the 192 KB burst then **hard-aborted**
    /// (one 50 ms retry could never refill a full chunk). Photos fit the burst; videos did not.
    /// ~256 KB/s keeps Multipeer well below the kpkt/s flood while finishing videos in reasonable time.
    private static let bytesPerSecond: Double = 256 * 1024
    private static let burstBytes: Double = 512 * 1024
    /// Cap control-ish frames so a hello storm still can't fill the queue.
    private static let maxFramesPerSecond: Double = 24
    private static let burstFrames: Double = 48

    /// A history handoff between my own devices (both open, usually charging) is the one time the
    /// everyday heat budget is the wrong trade: at 256 KB/s a 4 GB library takes most of a day.
    /// Set by `HistoryHandoff` while a transfer is active; the thermal gate there still parks it.
    nonisolated(unsafe) static var handoffBoost = false
    /// The boost only applies while heavy I/O is allowed — never during a call, in Low Power Mode,
    /// or hot (`HeavyWorkMonitor`); a handoff in progress drops back to the normal pace then.
    private static var boosted: Bool { (handoffBoost || friendStreams > 0) && !HeavyWorkMonitor.current.suspendHeavyIO }

    /// Media being sent to a friend who is right here. They are waiting for it, so it goes at the
    /// faster pace too: at the everyday 256 KB/s a five-minute video took about ten minutes.
    nonisolated(unsafe) private static var friendStreams = 0
    private static let friendStreamsLock = NSLock()
    static func friendStream(_ started: Bool) {
        friendStreamsLock.lock(); defer { friendStreamsLock.unlock() }
        friendStreams = max(0, friendStreams + (started ? 1 : -1))
    }
    private static var rateBytes: Double { boosted ? 3 * 1024 * 1024 : bytesPerSecond }
    private static var rateBurstBytes: Double { boosted ? 6 * 1024 * 1024 : burstBytes }
    private static var rateFrames: Double { boosted ? 120 : maxFramesPerSecond }
    private static var rateBurstFrames: Double { boosted ? 240 : burstFrames }

    private let rateLock = NSLock()
    private var byteTokens: Double = NearbyTransport.burstBytes
    private var frameTokens: Double = NearbyTransport.burstFrames
    private var lastRefill = Date()
    private var droppedBulk = 0

    /// True while advertise and/or browse are running.
    private(set) var isDiscovering = false
    private var parkWorkItem: DispatchWorkItem?
    /// Pending delayed start — Multipeer/Bonjour must not restart mid-cancel.
    private var restartWorkItem: DispatchWorkItem?
    /// Explicit flags: double `stopBrowsingForPeers` races CFNetwork `_BrowserCancel`.
    private var isAdvertising = false
    private var isBrowsing = false
    /// Wall-clock of last browse/advertise stop — restarts wait so `_BrowserCancel` can finish.
    private var lastDiscoveryStopAt: Date = .distantPast
    /// Minimum gap after stop before start again (Bonjour cancel is async on the run loop).
    /// 0.75s was still too short under macOS 27 + Multipeer advertiser concurrent publish.
    private static let discoveryRestartSettle: TimeInterval = 1.5
    // MARK: - Static retire pool (main-confined)
    //
    // Stopped/failed browser/advertiser objects must stay alive until CFNetwork's async
    // `_BrowserCancel` runloop source finishes — freeing one in the same runloop turn as its
    // cancel is the `_CFAssertMismatchedTypeID` EXC_BREAKPOINT. The pool used to live on the
    // INSTANCE, so deinit (reconfigure / seedless enroll / bringOnline re-entry tearing the
    // transport down) dropped the retiring objects along with the instance — exactly the
    // same-turn free the pool exists to prevent. Process-wide + main-confined instead: it
    // outlives every instance and purges ≥3s after the LAST retire.
    nonisolated(unsafe) private static var retiredPool: [AnyObject] = []
    nonisolated(unsafe) private static var retiredPurgeWork: DispatchWorkItem?
    /// Park objects in the static pool (hops to main if needed — deinit runs anywhere).
    static func retireToPool(_ objects: [AnyObject]) {
        guard !objects.isEmpty else { return }
        let park = {
            retiredPool.append(contentsOf: objects)
            retiredPurgeWork?.cancel()
            let work = DispatchWorkItem { retiredPool.removeAll(); retiredPurgeWork = nil }
            retiredPurgeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
        }
        if Thread.isMainThread { park() } else { DispatchQueue.main.async(execute: park) }
    }

    /// `displayName` should be our node id hex (truncated to Multipeer's 63-byte limit).
    init(displayName: String, onInbound: @escaping (Data) -> Void, onPeerConnected: @escaping () -> Void) {
        self.onInbound = onInbound
        self.onPeerConnected = onPeerConnected
        let name = String(displayName.prefix(60))
        peerID = MCPeerID(displayName: name.isEmpty ? "haven" : name)
        session = MCSession(peer: peerID, securityIdentity: nil, encryptionPreference: .required)
        advertiser = MCNearbyServiceAdvertiser(peer: peerID, discoveryInfo: nil, serviceType: serviceType)
        browser = MCNearbyServiceBrowser(peer: peerID, serviceType: serviceType)
        super.init()
        session.delegate = self
        advertiser.delegate = self
        browser.delegate = self
    }

    deinit {
        // Best-effort: tear down without hopping threads (deinit is non-isolated).
        advertiser.delegate = nil
        browser.delegate = nil
        session.delegate = nil
        if isAdvertising { advertiser.stopAdvertisingPeer() }
        if isBrowsing { browser.stopBrowsingForPeers() }
        session.disconnect()
        // Push the freshly-cancelled objects into the STATIC pool so they outlive this instance —
        // never free a browser in the same runloop turn as its cancel (the Bonjour cancel crash).
        NearbyTransport.retireToPool([advertiser, browser])
    }

    private let peersLock = NSLock()
    private var peersSnapshot: [MCPeerID] = []
    private var cachedPeers: [MCPeerID] {
        peersLock.lock(); defer { peersLock.unlock() }
        return peersSnapshot
    }

    var hasConnectedPeers: Bool { !cachedPeers.isEmpty }

    /// Is one of this account's devices on the nearby link right now?
    func isConnected(account: String) -> Bool {
        cachedPeers.contains { HeavyWorkPolicy.nearbyPeer($0.displayName, isAccount: account) }
    }

    /// Could one of this account's devices be on the nearby link (older versions included)?
    func mayReach(account: String) -> Bool {
        HeavyWorkPolicy.nearbyMayReach(cachedPeers.map(\.displayName), account: account)
    }

    /// While something is waiting to cross to a friend, search even though a link is already up:
    /// one of my own devices being connected must not stop a friend's phone being found.
    private var searchWhileConnected = false

    /// Start discovery (advertise + browse). Parks after `parkAfter` if still alone.
    func start(parkAfter: TimeInterval = 60) {
        // Multipeer advertiser/browser expect main-thread lifecycle; hop if called off-main.
        if Thread.isMainThread {
            startDiscovery(parkAfter: parkAfter)
        } else {
            DispatchQueue.main.async { [weak self] in self?.startDiscovery(parkAfter: parkAfter) }
        }
    }

    /// Re-open discovery briefly (force-sync, Storage, multi-device UI).
    func nudgeDiscovery(parkAfter: TimeInterval = 45, evenIfConnected: Bool = false) {
        if Thread.isMainThread {
            if evenIfConnected { searchWhileConnected = true }
            startDiscovery(parkAfter: parkAfter)
        } else {
            DispatchQueue.main.async { [weak self] in
                if evenIfConnected { self?.searchWhileConnected = true }
                self?.startDiscovery(parkAfter: parkAfter)
            }
        }
    }

    private func startDiscovery(parkAfter: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(.main))
        // HAVEN_NO_NET: Multipeer is the loudest lane of all in a test lab — Bonjour advertise +
        // browse over AWDL/Bluetooth, and every other Haven client on the same Wi-Fi can invite us.
        // Gated here rather than in `start`, because `nudgeDiscovery` and the settle-window restart
        // both re-enter at this point. `bringOnline()` never builds a transport under the flag, so
        // this is a backstop for a foreground nudge against a transport built before it was set.
        guard !HavenNet.offline else { return }
        parkWorkItem?.cancel()
        restartWorkItem?.cancel()
        restartWorkItem = nil

        // Already have a live peer — discovery not needed; park without thrashing stop/start.
        if !cachedPeers.isEmpty, !searchWhileConnected {
            stopDiscoveryIfNeeded()
            isDiscovering = false
            return
        }

        // Already advertising+browsing: only refresh the park timer (no re-start of Bonjour).
        if isAdvertising && isBrowsing {
            isDiscovering = true
            schedulePark(after: parkAfter)
            return
        }

        // After a recent stop, wait for CFNetwork's async `_BrowserCancel` to finish.
        let sinceStop = Date().timeIntervalSince(lastDiscoveryStopAt)
        let settle = Self.discoveryRestartSettle
        if sinceStop < settle, lastDiscoveryStopAt != .distantPast {
            let delay = settle - sinceStop
            let work = DispatchWorkItem { [weak self] in
                self?.startDiscovery(parkAfter: parkAfter)
            }
            restartWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return
        }

        beginDiscoveryNow(parkAfter: parkAfter)
    }

    private func beginDiscoveryNow(parkAfter: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard cachedPeers.isEmpty || searchWhileConnected else {
            stopDiscoveryIfNeeded()
            isDiscovering = false
            return
        }
        // Partial state (e.g. only advertising): stop cleanly and wait a settle, never start
        // browse while advertiser is mid-flight or vice versa — that races CFNetService.
        if isAdvertising != isBrowsing {
            stopDiscoveryIfNeeded()
            let work = DispatchWorkItem { [weak self] in
                self?.startDiscovery(parkAfter: parkAfter)
            }
            restartWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.discoveryRestartSettle, execute: work)
            return
        }
        if !isAdvertising {
            advertiser.startAdvertisingPeer()
            isAdvertising = true
        }
        if !isBrowsing {
            browser.startBrowsingForPeers()
            isBrowsing = true
        }
        isDiscovering = true
        schedulePark(after: parkAfter)
    }

    private func schedulePark(after parkAfter: TimeInterval) {
        parkWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.cachedPeers.isEmpty || self.searchWhileConnected {
                self.searchWhileConnected = false
                self.parkDiscovery()
            }
        }
        parkWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + parkAfter, execute: work)
    }

    /// Stop advertise/browse but keep any live session (no disconnect).
    func parkDiscovery() {
        if Thread.isMainThread {
            parkDiscoveryOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in self?.parkDiscoveryOnMain() }
        }
    }

    private func parkDiscoveryOnMain() {
        dispatchPrecondition(condition: .onQueue(.main))
        searchWhileConnected = false
        parkWorkItem?.cancel()
        parkWorkItem = nil
        restartWorkItem?.cancel()
        restartWorkItem = nil
        stopDiscoveryIfNeeded()
        isDiscovering = false
    }

    /// Pocketed hard park: stop discovery AND drop live Multipeer sessions.
    ///
    /// `parkDiscovery` alone is not enough — a connected (or flapping) MCSession keeps AWDL /
    /// Bluetooth warm, and peer-left then re-opens Bonjour for 45s. Settings → Battery shows that
    /// as hours of Background with zero messages. Foregrounding re-nudges discovery.
    func disconnectForBackground() {
        if Thread.isMainThread {
            disconnectForBackgroundOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in self?.disconnectForBackgroundOnMain() }
        }
    }

    private func disconnectForBackgroundOnMain() {
        dispatchPrecondition(condition: .onQueue(.main))
        parkDiscoveryOnMain()
        session.disconnect()
        peersLock.lock(); peersSnapshot = []; peersLock.unlock()
    }

    /// True when iOS would count us as pocketed — used to refuse auto-rediscovery on peer leave.
    private static var isAppPocketed: Bool {
        #if os(iOS)
        return UIApplication.shared.applicationState == .background
        #else
        return false
        #endif
    }

    /// Call only on main. Idempotent — never double-stop Multipeer discovery.
    private func stopDiscoveryIfNeeded() {
        dispatchPrecondition(condition: .onQueue(.main))
        var didStop = false
        if isAdvertising {
            // Detach before stop so late Bonjour callbacks don't re-enter us mid-cancel.
            advertiser.delegate = nil
            advertiser.stopAdvertisingPeer()
            Self.retireToPool([advertiser])
            isAdvertising = false
            didStop = true
        }
        if isBrowsing {
            browser.delegate = nil
            browser.stopBrowsingForPeers()
            Self.retireToPool([browser])
            isBrowsing = false
            didStop = true
        }
        if didStop {
            lastDiscoveryStopAt = Date()
            // Fresh objects for the next start — never call startBrowsing on a browser that
            // still has a `_BrowserCancel` source pending (the EXC_BREAKPOINT path).
            rebuildDiscoveryObjects()
        }
    }

    private func rebuildDiscoveryObjects() {
        dispatchPrecondition(condition: .onQueue(.main))
        let adv = MCNearbyServiceAdvertiser(peer: peerID, discoveryInfo: nil, serviceType: serviceType)
        let br = MCNearbyServiceBrowser(peer: peerID, serviceType: serviceType)
        adv.delegate = self
        br.delegate = self
        advertiser = adv
        browser = br
    }

    func stop() {
        if Thread.isMainThread {
            stopOnMain()
        } else {
            // Never main.sync from an arbitrary queue (deadlock risk if main waits on us).
            DispatchQueue.main.async { [weak self] in self?.stopOnMain() }
        }
    }

    private func stopOnMain() {
        dispatchPrecondition(condition: .onQueue(.main))
        parkDiscoveryOnMain()
        session.disconnect()
        peersLock.lock(); peersSnapshot = []; peersLock.unlock()
    }

    private let backlogLock = NSLock()
    private var backlogBytes = 0
    static let sendBacklogCap = 2 * 1024 * 1024   // 2 MB unsent — tighter than old 4 MB flood
    var sendBacklogHigh: Bool {
        backlogLock.lock(); defer { backlogLock.unlock() }
        return backlogBytes > Self.sendBacklogCap
    }

    /// Control frame = small, high-value (hello, announce, signal). Bulk = history/media.
    enum SendClass {
        case control   // ≤ 2 KB — always try to send (still framed/sec limited lightly)
        case bulk      // history + media — full token bucket
    }

    /// Send a frame to every connected nearby peer. Returns false if dropped by rate limit / backlog.
    /// `account` sends to that account's devices alone, and reports false when none is connected.
    @discardableResult
    func broadcast(_ frame: Data, class sendClass: SendClass = .bulk, toAccount account: String? = nil) -> Bool {
        if let account, !isConnected(account: account) { return false }
        backlogLock.lock(); let backlog = backlogBytes; backlogLock.unlock()
        if frame.count > 8192 && backlog > Self.sendBacklogCap { return false }

        let cost = Double(frame.count)
        rateLock.lock()
        refillTokensLocked()
        let needFrames = sendClass == .control ? 0.25 : 1.0
        let needBytes = sendClass == .control ? min(cost, 2048) : cost
        if frameTokens < needFrames || byteTokens < needBytes {
            if sendClass == .bulk {
                droppedBulk += 1
                if droppedBulk % 50 == 1 {
                    NSLog("haven nearby: rate-limit drop bulk size=%d (dropped≈%d)", frame.count, droppedBulk)
                }
            }
            rateLock.unlock()
            if sendClass == .control {
                enqueuePaced(frame, waitMs: 40, toAccount: account)
                return true
            }
            return false
        }
        frameTokens -= needFrames
        byteTokens -= needBytes
        rateLock.unlock()

        enqueuePaced(frame, waitMs: sendClass == .bulk && frame.count > 4096 && !Self.boosted ? 12 : 0, toAccount: account)
        return true
    }

    /// Send bulk/media frames **waiting** for rate tokens instead of aborting the stream.
    @discardableResult
    func broadcastWaiting(_ frame: Data, class sendClass: SendClass = .bulk, maxWaitMs: Int = 8_000,
                          toAccount account: String? = nil) -> Bool {
        let deadline = Date().addingTimeInterval(Double(maxWaitMs) / 1_000.0)
        var attempt = 0
        while Date() < deadline {
            if broadcast(frame, class: sendClass, toAccount: account) { return true }
            if let account, !isConnected(account: account) { return false }   // they left
            attempt += 1
            let need = max(Double(frame.count), 1024)
            let sec = min(0.35, max(0.01, need / Self.rateBytes))
            Thread.sleep(forTimeInterval: sec)
            if sendBacklogHigh {
                Thread.sleep(forTimeInterval: 0.15)
            }
            if attempt == 1 || attempt % 20 == 0 {
                NSLog("haven nearby: waiting for rate tokens size=%d attempt=%d", frame.count, attempt)
            }
        }
        return false
    }

    private func refillTokensLocked() {
        let now = Date()
        let dt = now.timeIntervalSince(lastRefill)
        lastRefill = now
        if dt > 0 {
            byteTokens = min(Self.rateBurstBytes, byteTokens + dt * Self.rateBytes)
            frameTokens = min(Self.rateBurstFrames, frameTokens + dt * Self.rateFrames)
        }
    }

    private func enqueuePaced(_ frame: Data, waitMs: Int, toAccount account: String? = nil) {
        backlogLock.lock(); backlogBytes += frame.count; backlogLock.unlock()
        sendQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.backlogLock.lock()
                self.backlogBytes -= frame.count
                self.backlogLock.unlock()
            }
            if waitMs > 0 {
                Thread.sleep(forTimeInterval: Double(waitMs) / 1000.0)
            }
            let peers = self.cachedPeers.filter { peer in
                account.map { HeavyWorkPolicy.nearbyPeer(peer.displayName, isAccount: $0) } ?? true
            }
            guard !peers.isEmpty else { return }
            try? self.session.send(frame, toPeers: peers, with: .reliable)
        }
    }
}

extension NearbyTransport {
    /// Connected mesh peers right now (diagnostics).
    var connectedPeerCount: Int { cachedPeers.count }
}

extension NearbyTransport: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        let peers = session.connectedPeers
        peersLock.lock(); peersSnapshot = peers; peersLock.unlock()
        if state == .connected {
            onPeerConnected()
            // Discovery not needed while connected — session carries traffic.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.searchWhileConnected else { return }   // still looking for a friend
                self.parkDiscoveryOnMain()
            }
        } else if peers.isEmpty {
            // Peer left / Multipeer flap: debounced rediscovery (settle delay inside startDiscovery).
            // Never re-open Bonjour while pocketed — that is pure radio heat with nobody looking,
            // and is how a disconnect-at-lock-screen becomes multi-hour Background battery.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard !Self.isAppPocketed else {
                    NSLog("haven nearby: peer left while pocketed — not rediscovering")
                    return
                }
                self.startDiscovery(parkAfter: 45)
            }
        }
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        onInbound(data)
    }
    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

extension NearbyTransport: MCNearbyServiceAdvertiserDelegate {
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        invitationHandler(true, session)
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        // Mark inactive so a later start rebuilds rather than double-starting a dead advertiser.
        // The failed object goes into the STATIC retire pool (CFNetwork may still be cancelling
        // its half-published service) and a fresh one takes its place; stamping the stop time
        // makes the next start wait out the settle window like any other stop.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            advertiser.delegate = nil
            NearbyTransport.retireToPool([advertiser])
            self.lastDiscoveryStopAt = Date()
            if advertiser === self.advertiser {
                self.isAdvertising = false
                self.isDiscovering = self.isBrowsing
                let adv = MCNearbyServiceAdvertiser(peer: self.peerID, discoveryInfo: nil, serviceType: self.serviceType)
                adv.delegate = self
                self.advertiser = adv
            }
        }
    }
}

extension NearbyTransport {
    /// Both sides of a pair discover each other at once; if both invited, Multipeer would build two
    /// sessions that fight. Only the lexicographically smaller display name (the node id hex) invites,
    /// so for any two distinct peers exactly one of them does. Equal names (the same identity on two
    /// devices) never invite either way — see reference_multipeer_same_identity_tiebreak.
    static func shouldInvite(local: String, remote: String) -> Bool { local < remote }
}

extension NearbyTransport: MCNearbyServiceBrowserDelegate {
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        if Self.shouldInvite(local: self.peerID.displayName, remote: peerID.displayName) {
            browser.invitePeer(peerID, to: session, withContext: nil, timeout: 15)
        }
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        // Same treatment as the advertiser above: retire the failed browser into the static pool,
        // stamp the stop time, and build a fresh replacement for the next start.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            browser.delegate = nil
            NearbyTransport.retireToPool([browser])
            self.lastDiscoveryStopAt = Date()
            if browser === self.browser {
                self.isBrowsing = false
                self.isDiscovering = self.isAdvertising
                let br = MCNearbyServiceBrowser(peer: self.peerID, serviceType: self.serviceType)
                br.delegate = self
                self.browser = br
            }
        }
    }
}

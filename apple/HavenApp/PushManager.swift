#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import UserNotifications
// PushKit (VoIP pushes) is iOS/Catalyst-only — there's no PushKit on native macOS.
#if os(iOS)
import PushKit
#endif

/// Talks to the self-hosted Haven push relay (a blind Cloudflare Worker). Registers this
/// device's APNs token under our pseudonymous node id, and asks the relay to wake circle
/// members when we post/message — so notifications arrive even when the app is killed
/// (background fetch is unreliable; this is the real fix).
///
/// v1 sends a generic alert ("New message") — no content leaves the device. Showing the
/// actual text needs a Notification Service Extension (later), which is purely additive.
@MainActor
final class PushManager: NSObject, ObservableObject {
    static let shared = PushManager()

    /// The push relay this install talks to.
    ///
    /// This used to be a compile-time constant, which meant the project could only ever have ONE
    /// push relay, forever, and pointing at a different one required shipping three app updates.
    /// That is a single point of failure attached to one person's Cloudflare account — see
    /// `docs/SUCCESSION.md`. It is now an override with the current worker as the default, so a
    /// successor operator (or a self-hoster) can redirect an already-installed app.
    ///
    /// Empty string is a MEANINGFUL value: "no push relay". Everything degrades to mailbox polling
    /// — foreground sync plus best-effort `BGAppRefresh` — rather than breaking. See
    /// `docs/NOTIFICATIONS-FALLBACK.md` for exactly what that does and does not deliver.
    static let relayOverrideKey = "HavenPushRelayURL"

    static var relay: String {
        // `object(forKey:)`, not `string(forKey:)`, so an explicitly-set empty string ("disable
        // push entirely") is distinguishable from "never configured" and is honoured.
        guard let v = UserDefaults.standard.object(forKey: relayOverrideKey) as? String else {
            return defaultRelay
        }
        return v
    }

    /// The relay used when nothing has been configured. Still ours, still the fast path.
    static let defaultRelay = "https://haven-push.wemiller.workers.dev"

    /// Point this install at a different push relay, or pass `""` to turn push off entirely and
    /// rely on polling. `nil` restores the default.
    static func setRelay(_ url: String?) {
        guard let url else {
            UserDefaults.standard.removeObject(forKey: relayOverrideKey)
            return
        }
        UserDefaults.standard.set(url, forKey: relayOverrideKey)
    }

    /// Whether push is configured at all. When false the app must not imply push-speed delivery.
    static var pushEnabled: Bool { !relay.isEmpty }

    /// Ask for permission + register for remote notifications (call at launch).
    func start() {
        // HAVEN_NO_NET: registering for remote notifications is an APNs round trip whose token then
        // goes to the relay. The two `HavenApp` call sites already guard; this covers the rest.
        guard !HavenNet.offline else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else {
                // Notifications are off (declined, or turned off in Settings since): take this device off the relay.
                Task { @MainActor in self.syncAuthorization() }
                return
            }
            DispatchQueue.main.async { PlatformApp.registerForRemoteNotifications() }
        }
        // A removal that could not be sent last time goes now, unless this launch registers (registering
        // cancels a removal for the same token first; `registered(deviceToken:)` flushes what is left).
    }

    // MARK: - Registration state (what the relay holds for this device)
    //
    // Kept in UserDefaults so a removal can be retried on a later launch and so the OS permission can be
    // compared with what the relay was told. Tokens are device-local; they were already sent to the relay.

    private static let tokenKey = "haven.push.token"
    private static let voipTokenKey = "haven.push.voipToken"
    private static let lastRegisteredKey = "haven.push.lastRegisteredAt"
    private static let pendingRemovalsKey = "haven.push.pendingRemovals"
    private static let legacyCleanupKey = "haven.push.legacyCleanupDone"
    private var cleaningLegacyToken = false
    private var legacyCleanupAttemptedThisLaunch = false

    private var lastToken: String {
        get { UserDefaults.standard.string(forKey: Self.tokenKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: Self.tokenKey) }
    }
    private var lastVoipToken: String {
        get { UserDefaults.standard.string(forKey: Self.voipTokenKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: Self.voipTokenKey) }
    }
    private var pendingRemovals: [PushRegistrationPolicy.Removal] {
        get {
            (UserDefaults.standard.data(forKey: Self.pendingRemovalsKey))
                .flatMap { try? JSONDecoder().decode([PushRegistrationPolicy.Removal].self, from: $0) } ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.pendingRemovalsKey) }
    }
    private var hasRegistration: Bool { !lastToken.isEmpty || !lastVoipToken.isEmpty }

    /// Compare the OS notification permission with what the relay was told. Called at launch and
    /// whenever the app returns to the foreground: permission revoked in Settings → remove this device
    /// from the relay; permission on and the last registration a week old → register again.
    func syncAuthorization() {
        guard !HavenNet.offline, Self.pushEnabled else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let auth: PushRegistrationPolicy.Authorization
            switch settings.authorizationStatus {
            case .denied: auth = .denied
            case .notDetermined: auth = .notDetermined
            default: auth = .authorized
            }
            Task { @MainActor in self.apply(auth) }
        }
    }

    private func apply(_ auth: PushRegistrationPolicy.Authorization) {
        let action = PushRegistrationPolicy.action(for: auth, hasRegistration: hasRegistration,
                                                   legacyCleanupDone: UserDefaults.standard.bool(forKey: Self.legacyCleanupKey))
        switch action {
        case .removeLegacy:
            // Notifications were already off before this version stored a token: take whatever token the OS
            // still gives us off the relay once (registered(deviceToken:) queues it instead of registering).
            // It is marked done only when a token actually arrives, so a request the OS never answers is
            // asked again next launch (once per launch), and it never outlives the permission being off.
            guard PushRegistrationPolicy.mayStartLegacyCleanup(attemptedThisLaunch: legacyCleanupAttemptedThisLaunch) else {
                flushUnregisters()
                return
            }
            legacyCleanupAttemptedThisLaunch = true
            cleaningLegacyToken = true
            PlatformApp.registerForRemoteNotifications()
            flushUnregisters()
        case .unregister:
            cleaningLegacyToken = false
            for r in PushRegistrationPolicy.removals(token: lastToken, voipToken: lastVoipToken) {
                pendingRemovals = PushRegistrationPolicy.queue(pendingRemovals, r)
            }
            lastToken = ""; lastVoipToken = ""
            UserDefaults.standard.removeObject(forKey: Self.lastRegisteredKey)
            flushUnregisters()
        case .register:
            cleaningLegacyToken = false   // notifications are on: the next token is a wanted registration
            UserDefaults.standard.set(true, forKey: Self.legacyCleanupKey)
            let last = UserDefaults.standard.object(forKey: Self.lastRegisteredKey) as? Date
            if PushRegistrationPolicy.reRegistrationDue(hasToken: !lastToken.isEmpty, hadPendingRemoval: !pendingRemovals.isEmpty,
                                                        lastRegisteredAt: last, now: Date()) {
                PlatformApp.registerForRemoteNotifications()
                if !lastVoipToken.isEmpty { registerVoip(lastVoipToken) }
            }
        case .nothing:
            // Still undecided or already cleaned: no token request of ours is waiting to be removed.
            if auth != .denied { cleaningLegacyToken = false }
            flushUnregisters()
        }
    }

    /// The OS could not hand out a device token. A legacy cleanup that was waiting for one stops waiting,
    /// so the next token (notifications turned on later, without a relaunch) is a wanted registration.
    /// The cleanup is not marked done, so the next launch asks again.
    func registrationFailed() {
        cleaningLegacyToken = false
    }

    /// Send every removal still owed to the relay, signed now by this identity. A removal the relay did
    /// not definitively answer stays queued for the next launch.
    func flushUnregisters() {
        guard !HavenNet.offline, Self.pushEnabled else { return }
        for r in pendingRemovals where PushRegistrationPolicy.sendDue(r, now: Date()) {
            guard let nodeId = myNodeId() else { return }
            pendingRemovals = pendingRemovals.map { $0 == r ? PushRegistrationPolicy.Removal(token: r.token, voip: r.voip, attempts: r.attempts, lastTryAt: Date().timeIntervalSince1970) : $0 }
            let signed = signedReg(token: r.material)
            guard !signed.isEmpty else { return }
            sendRemoval(r, nodeId: nodeId, signed: signed) { settled in
                Task { @MainActor in
                    if settled { self.pendingRemovals.removeAll { $0 == r } }
                    else { self.pendingRemovals = PushRegistrationPolicy.afterFailedSend(self.pendingRemovals, r, now: Date()) }
                }
            }
        }
    }

    /// The identity is being erased or replaced: tell the relay to forget this device under the OLD
    /// identity while its key can still sign. Best effort and not retried (nothing is left to sign a
    /// retry); if it cannot be sent, the relay's 120-day expiry removes the row.
    func unregisterAll(account: Account) {
        guard !HavenNet.offline, Self.pushEnabled else { return }
        let nodeId = account.nodeIdHex()
        let removals = PushRegistrationPolicy.removals(token: lastToken, voipToken: lastVoipToken)
            + pendingRemovals
        for r in removals {
            let ts = UInt64(Date().timeIntervalSince1970)
            let sig = account.signPushRegistration(token: r.material, tsSecs: ts)
            sendRemoval(r, nodeId: nodeId, signed: ["ts": ts, "sig": sig.base64EncodedString()]) { _ in }
        }
        lastToken = ""; lastVoipToken = ""; pendingRemovals = []
        UserDefaults.standard.removeObject(forKey: Self.lastRegisteredKey)
    }

    private func sendRemoval(_ r: PushRegistrationPolicy.Removal, nodeId: String, signed: [String: Any],
                             done: @escaping (Bool) -> Void) {
        guard let url = URL(string: Self.relay + r.path) else { return done(false) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["nodeId": nodeId, "token": r.token].merging(signed) { $1 })
        HavenHTTP.session.dataTask(with: req) { _, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode
            HavenLog.call("push \(r.path) \(status.map(String.init) ?? "no answer")")
            done(PushRegistrationPolicy.isSettled(status: status))
        }.resume()
    }
    #if os(iOS)
    private var voipRegistry: PKPushRegistry?
    #endif

    /// Register for PushKit VoIP pushes so calls ring even from a fully-killed/locked device.
    /// The VoIP push is a blind doorbell: it carries only the caller's name SEALED to us; the
    /// worker can't read it, and isn't in the call (signaling = sealed iroh, media = P2P).
    /// No PushKit on native macOS — no-op there.
    func startVoip() {
        #if os(iOS)
        guard !HavenNet.offline else { return }   // HAVEN_NO_NET: the VoIP token goes to the relay
        guard voipRegistry == nil else { return }
        let r = PKPushRegistry(queue: .main)
        r.delegate = self
        r.desiredPushTypes = [.voIP]
        voipRegistry = r
        #endif
    }

    fileprivate func voipTokenInvalidated() {
        let r = PushRegistrationPolicy.removals(token: nil, voipToken: lastVoipToken)
        for x in r { pendingRemovals = PushRegistrationPolicy.queue(pendingRemovals, x) }
        lastVoipToken = ""
        flushUnregisters()
    }

    func registerVoip(_ tokenHex: String) {
        guard let nodeId = myNodeId() else { return }
        lastVoipToken = tokenHex
        pendingRemovals = PushRegistrationPolicy.cancelling(pendingRemovals, registered: tokenHex, voip: true)
        post("/register-voip", ["nodeId": nodeId, "token": tokenHex, "sandbox": isSandbox].merging(signedReg(token: tokenHex)) { $1 })
        flushUnregisters()
    }

    /// Wake a peer for an incoming call (VoIP push). `ciphertext` = caller name sealed to them.
    func callPush(to nodeId: String, ciphertext: String?) {
        guard !nodeId.isEmpty else { return }
        post("/call", ["nodeId": nodeId, "ciphertext": ciphertext ?? "_"])
    }

    /// APNs handed us a device token → register it with the relay under our node id.
    func registered(deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        guard cleaningLegacyToken else { fileRegistration(hex); return }
        // A token that was asked for only to remove what an older version left. Removed only while
        // notifications are still off: if they were turned on while it was on its way, it is wanted.
        cleaningLegacyToken = false
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let auth: PushRegistrationPolicy.Authorization
            switch settings.authorizationStatus {
            case .denied: auth = .denied
            case .notDetermined: auth = .notDetermined
            default: auth = .authorized
            }
            Task { @MainActor in
                switch PushRegistrationPolicy.tokenUse(cleaningLegacy: true, auth: auth) {
                case .removeLegacy:
                    UserDefaults.standard.set(true, forKey: Self.legacyCleanupKey)
                    self.pendingRemovals = PushRegistrationPolicy.queue(self.pendingRemovals, .init(token: hex, voip: false))
                    self.flushUnregisters()
                case .register:
                    UserDefaults.standard.set(true, forKey: Self.legacyCleanupKey)
                    self.fileRegistration(hex)
                }
            }
        }
    }

    private func fileRegistration(_ hex: String) {
        lastToken = hex
        UserDefaults.standard.set(Date(), forKey: Self.lastRegisteredKey)
        pendingRemovals = PushRegistrationPolicy.cancelling(pendingRemovals, registered: hex, voip: false)
        guard let nodeId = myNodeId() else { return }
        // platform tells the relay how to push: iOS gets alert+NSE; macOS gets a silent
        // content-available push it decrypts in-process (no NSE on macOS).
        #if os(macOS)
        let platform = "macos"
        #else
        let platform = "ios"
        #endif
        post("/register", ["nodeId": nodeId, "token": hex, "sandbox": isSandbox, "platform": platform].merging(signedReg(token: hex)) { $1 })
        flushUnregisters()      // what is still owed (a different token, a VoIP one) goes now
        flushWebPushRevokes()   // a browser revoked while offline is reported now
    }

    /// Register as an S3-bucket owner so the worker's cron can send a silent push to re-mint
    /// pre-signed URLs before they expire. (No-op if push isn't set up — the app re-mints on
    /// launch + a local reminder covers it.)
    func registerStorageOwner() {
        guard !lastToken.isEmpty, let nodeId = myNodeId() else { return }
        post("/register-owner", ["nodeId": nodeId, "token": lastToken, "sandbox": isSandbox].merging(signedReg(token: lastToken)) { $1 })
    }

    /// Ask the relay to wake a (possibly offline) peer. `ciphertext` is the base64 of a blob
    /// sealed to *that* peer (so only they can read it); the relay forwards it blind and the
    /// peer's Notification Service Extension decrypts it into the real banner. Pass `nil` when
    /// we can't seal — the relay then shows a generic "New activity" alert.
    /// `event` is the base64 of the sealed circle event itself; when present (and small enough)
    /// the relay inlines it in the push so the recipient's NSE stashes it and the app ingests it
    /// with no mailbox round-trip (push-inline sync).
    /// `silent` delivers the event WITHOUT a banner — a content-available push, same as `syncSelf`.
    /// For a republish that carries no news: re-optimizing already-shared media rewrites the post to
    /// name the smaller blob, and alerting the whole circle for each one would turn a storage chore
    /// into a notification storm (25 posts x every member, for content nobody wrote).
    func wake(_ nodeId: String, ciphertext: String? = nil, event: String? = nil, silent: Bool = false) {
        guard !nodeId.isEmpty else { return }
        var body: [String: Any] = ["nodeId": nodeId, "ciphertext": ciphertext ?? "_"]
        // The Worker inlines an event only while payload + event stays under ~3900 chars; bigger ones (a re-sealed or
        // hybrid-signed envelope is 9-88 KB) are dropped there. Do not upload what it will throw away.
        if let event, event.utf8.count <= Self.inlineMaxB64 { body["event"] = event }
        if silent { body["silent"] = true }
        post("/notify", body)
    }

    /// Largest base64 event the push Worker will inline (push/worker.js budgets 3900 for payload + event).
    static let inlineMaxB64 = 3_000

    /// Multi-device: sync an event we authored to our OWN other devices (linked to this
    /// identity). A `silent` push (no banner) so we don't self-notify; the other devices stash
    /// the inline event and ingest it — no mailbox needed.
    func syncSelf(event: String) {
        guard let nodeId = myNodeId() else { return }
        // Too big to inline → the Worker would drop the event and send a bare wake; my other devices pull it from the
        // mailbox on their next poll anyway, so a catch-up stream must not become a /notify per envelope.
        guard event.utf8.count <= Self.inlineMaxB64 else { return }
        post("/notify", ["nodeId": nodeId, "event": event, "silent": true])
    }

    /// Wake my OWN other devices with no event — a silent "check in". The history handoff uses it so
    /// a pocketed old phone looks at the account lane now instead of on its next scheduled wake.
    func wakeMyDevices() {
        guard let nodeId = myNodeId() else { return }
        post("/notify", ["nodeId": nodeId, "silent": true])
    }

    private var isSandbox: Bool {
        #if DEBUG
        return true   // Xcode/dev builds use the APNs sandbox
        #else
        return false  // TestFlight / App Store = production
        #endif
    }

    private func myNodeId() -> String? {
        guard let seed = AccountStore.storedSeed(), let acct = try? Account.fromSeed(seed: seed) else { return nil }
        return acct.nodeIdHex()
    }

    /// Signed registration fields (audit F5): a timestamp + the identity's Ed25519 signature over
    /// (nodeId, token, ts), so the worker can confirm the registration is genuinely ours and reject a
    /// token-hijack attempt registering under our node id.
    private func signedReg(token: String) -> [String: Any] {
        guard let seed = AccountStore.storedSeed(), let acct = try? Account.fromSeed(seed: seed) else { return [:] }
        let ts = UInt64(Date().timeIntervalSince1970)
        let sig = acct.signPushRegistration(token: token, tsSecs: ts)
        return ["ts": ts, "sig": sig.base64EncodedString()]
    }

    // MARK: - A revoked browser's Web Push registration

    static let webRevokesKey = "haven.push.webRevokes"

    /// The account revoked a browser: tell the push worker to drop that browser's endpoint and to
    /// refuse its credential from now on (`/unregister-web`, signed by the account). Queued until
    /// the worker answers, so a revocation made offline is delivered on a later launch.
    func revokeWebPush(deviceHex: String) {
        let hex = deviceHex.lowercased()
        var pending = UserDefaults.standard.stringArray(forKey: Self.webRevokesKey) ?? []
        if !pending.contains(hex) {
            pending.append(hex)
            UserDefaults.standard.set(pending, forKey: Self.webRevokesKey)
        }
        flushWebPushRevokes()
    }

    /// Send every queued revocation. Called on a revocation and whenever this device registers.
    func flushWebPushRevokes() {
        let pending = UserDefaults.standard.stringArray(forKey: Self.webRevokesKey) ?? []
        guard !pending.isEmpty, !HavenNet.offline, Self.pushEnabled, let nodeId = myNodeId(),
              let url = URL(string: Self.relay + "/unregister-web") else { return }
        for hex in pending {
            let signed = signedReg(token: "webpush-revoke-v1:\(hex)")
            guard !signed.isEmpty else { return }   // no account key here: a linked device cannot revoke
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["nodeId": nodeId, "deviceId": hex].merging(signed) { $1 })
            HavenHTTP.session.dataTask(with: req) { _, resp, _ in
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return }   // stays queued
                DispatchQueue.main.async {
                    let left = (UserDefaults.standard.stringArray(forKey: Self.webRevokesKey) ?? []).filter { $0 != hex }
                    UserDefaults.standard.set(left, forKey: Self.webRevokesKey)
                    HavenLog.call("push /unregister-web ok")
                }
            }.resume()
        }
    }

    /// Every push-worker call reports its outcome. This was fire-and-forget: a rejected registration
    /// (401 from `verifyReg`) or a `/call` that never rang looked identical to success from the device,
    /// so "calls don't ring" was undiagnosable from the client side. The body is logged only for a
    /// FAILING status — it carries no secret (tokens are already the thing being registered), and on
    /// success there's nothing to say.
    private func post(_ path: String, _ body: [String: Any]) {
        // HAVEN_NO_NET: every push-worker call funnels through here — register, remint, /call, /flag.
        // Gated at the transport rather than by forcing `pushEnabled` false, which would also flip
        // the settings copy the screenshot harness captures.
        guard !HavenNet.offline else { return }
        // No relay configured = push deliberately off. Fail silently and let polling carry it;
        // `URL(string: "/register")` would otherwise be a relative URL and a confusing failure.
        guard Self.pushEnabled, let url = URL(string: Self.relay + path) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        HavenHTTP.session.dataTask(with: req) { data, resp, err in
            if let err {
                HavenLog.call("push \(path) FAILED to send: \(err.localizedDescription)")
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 {
                HavenLog.call("push \(path) ok")
            } else {
                let reply = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                HavenLog.call("push \(path) HTTP \(code): \(reply.prefix(200))")
            }
        }.resume()
    }
}

#if os(iOS)
extension PushManager: PKPushRegistryDelegate {
    /// The shared push-sender directory, topped up from the in-process contact list: a VoIP push can
    /// launch the app before the engine has refreshed the mirror (e.g. the first call after an update),
    /// and a contact's account id alone is enough to recognise the usual account-signed push.
    @MainActor static func pushSenderDirectory() -> [String: SharedPushSenders.Entry] {
        var dir = SharedPushSenders.read()
        let fallback = SharedPushSenders.directory(
            contacts: ContactsStore.shared.contacts.map { ($0.idHex, $0.displayName, []) },
            blocked: Set(ConnectionsStore.shared.blocked))
        for (k, v) in fallback where dir[k] == nil { dir[k] = v }
        // Blocked wins over a stale mirror entry.
        let blocked = Set(ConnectionsStore.shared.blocked.map { $0.lowercased() })
        return dir.filter { !blocked.contains($0.key) && !blocked.contains($0.value.a) }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        let hex = credentials.token.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in self.registerVoip(hex) }
    }
    /// PushKit says this VoIP token is no longer valid: the relay must stop holding it.
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        Task { @MainActor in self.voipTokenInvalidated() }
    }

    /// A VoIP push arrived — we MUST report a call to CallKit before `completion()` on EVERY path,
    /// ringing or not (iOS terminates the app otherwise). `handleVoipPush` guarantees the report;
    /// a push that shouldn't ring becomes a placeholder call that's ended immediately. The registry
    /// runs on the main queue, so we're already main-isolated here (and CallManager.shared — which
    /// owns the CXProvider — is created synchronously on this thread if this push launched us).
    nonisolated func pushRegistry(_ registry: PKPushRegistry,
                                  didReceiveIncomingPushWith payload: PKPushPayload,
                                  for type: PKPushType,
                                  completion: @escaping () -> Void) {
        MainActor.assumeIsolated {
            var caller: VoipPushCaller?
            if let e = payload.dictionaryPayload["e"] as? String, e != "_",
               let sealed = Data(base64Encoded: e), let seed = SharedSeed.read(),
               // Authenticated open: only a validly-signed caller payload rings the phone (audit H2).
               let opened = openSignedNotificationWithSeed(seed: seed, blob: sealed) {
                // …and only a KNOWN, non-blocked contact whose proven signer matches the caller it
                // claims, named as we know them. Anyone else still gets PushKit's mandatory CallKit
                // report, as a generic call that is ended at once (VoipPushPolicy → reportAndEnd).
                caller = VoipPushCaller.authenticated(opened: opened.data, signerHex: opened.senderHex,
                                                      directory: Self.pushSenderDirectory())
            }
            CallManager.shared.handleVoipPush(caller: caller)
            completion()
        }
    }
}
#endif

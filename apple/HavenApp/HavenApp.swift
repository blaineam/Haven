import SwiftUI
import MillerKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

#if !os(macOS)
/// Receives the APNs device token + remote-notification wakes (SwiftUI App needs a delegate
/// for these callbacks).
final class HavenAppDelegate: NSObject, UIApplicationDelegate {
    /// What the app is currently allowed to rotate to. The story camera pins this to `.portrait`
    /// while capturing; everywhere else it returns to [`defaultMask`].
    static var orientationLock: UIInterfaceOrientationMask = HavenAppDelegate.defaultMask

    /// iPhone is portrait-only; iPad rotates freely.
    ///
    /// Haven's phone layout is designed portrait — feed, composer, story canvas — and rotating it
    /// gains nothing while breaking the story canvas's portrait assumption. iPad is a different
    /// shape of device where landscape is genuinely useful, so it keeps every orientation. (The
    /// Info.plist still DECLARES landscape for iPhone: that's what lets AVKit take a video
    /// full-screen landscape, which is the one place a phone should rotate. This runtime mask is
    /// what governs Haven's own UI.)
    static var defaultMask: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Start P2P networking immediately on launch — including a background VoIP wake — so an
        // incoming call answered from the CallKit screen can connect without the user first
        // opening the app. (Previously configure() only ran when the SwiftUI view appeared.)
        Task { @MainActor in FeedStore.shared.configureForCurrentIdentity() }   // seeded or seedless (S4)
        Task { @MainActor in await RelayMailboxStore.shared.migratePublicHttpUrls() }   // public http relay URLs -> https where it answers
        // PushKit REQUIRES its registry to exist by the end of didFinishLaunching: a VoIP push
        // that launches the killed app in the BACKGROUND never renders a view, so the old
        // `.onAppear`-only startVoip() meant no registry existed, the queued call push had
        // nowhere to land, and the phone simply didn't ring unless Haven had been foregrounded
        // since boot. Synchronous on purpose (a queued Task can land after launch returns);
        // didFinishLaunching runs on the main thread, so main-actor isolation holds. The
        // onAppear call remains — startVoip is idempotent.
        // …except under the offline/screenshot harness: HAVEN_NO_NET means "this process talks to
        // nothing" (see `HavenNet`), and PushKit registration is a relay round trip — it registers
        // a VoIP token with the push worker. The onAppear startVoip below is already gated the same
        // way; `PushManager` refuses at its own door too, so neither is load-bearing on its own.
        if !HavenNet.offline {
            MainActor.assumeIsolated { PushManager.shared.startVoip() }
        }
        #if os(iOS)
        // A previous broadcast may have died without cleaning up: its last screen frame must not stay on disk.
        BroadcastIPC.removeFrameFile()
        // Bring up the Apple Watch companion bridge (thin client over WCSession). No-op if
        // there's no paired Watch; it just vends recent threads + accepts quick replies.
        WatchSessionManager.shared.start()
        // CarPlay + Siri: mirror a privacy-filtered thread snapshot for the Intents extension and
        // drain what Siri queued (send / mark read). See docs/CARPLAY.md.
        MainActor.assumeIsolated { CarPlayBridge.shared.start() }
        #endif
        #if targetEnvironment(macCatalyst)
        // Let the Mac app run as an invisible background relay (hide the dock icon when the window
        // is closed while serving as a relay; restore it on relaunch).
        MacAgent.installSceneObservers()
        #endif
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in PushManager.shared.registered(deviceToken: deviceToken) }
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in PushManager.shared.registrationFailed() }
    }
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        // A silent push (e.g. multi-device self-sync) carries the sealed event inline but doesn't
        // run the NSE — stash it here so the app ingests it on the next sync.
        PushEnvelopeGate.queue(userInfo: userInfo)
        let remint = userInfo["remint"] != nil
        // Explicit content coordinates (inline event, sealed banner, call). Remint-only cron must
        // NOT count as content — that path used to forceSync and always report .newData, so a
        // nightly URL refresh looked like hours of Background with zero messages.
        //
        // A silent content-available push with none of those keys still means "check mailbox"
        // (the worker drops large bodies), but remint-alone never does.
        let hasContentKeys = userInfo["ev"] != nil || userInfo["e"] != nil || userInfo["call"] != nil
        let contentWake = hasContentKeys || !remint
        Task { @MainActor in
            // Pocketed process wake (incl. cold launch with no scenePhase): hard-park timers /
            // Multipeer before any work. Without this, appIsForeground stayed true and heartbeats
            // kept the radio warm for the whole assertion window.
            FeedStore.shared.syncForegroundFromSystem()
            if remint { PresignStore.shared.remintAllOwned() }
            // Already on screen → the live timers own delivery; don't stack another full wake.
            if PlatformApp.isActive {
                if contentWake { FeedStore.shared.syncBecauseOfPush() }
                completionHandler(contentWake ? .newData : .noData)
                return
            }
            // Remint-only: mint URLs, report .noData, suspend. No flush, no mailbox LIST.
            guard contentWake else {
                completionHandler(.noData)
                return
            }
            // SLIM only. forceSync opens Multipeer for ~45s and fans hello+roster to every contact
            // — pure heat on a pocket content-available wake. Empty poll → .noData so iOS can
            // suspend us immediately; new data → short finish then done.
            await BackgroundUploader.shared.flush()
            let got = await FeedStore.shared.slimBackgroundSync()
            // Re-park after work in case ingest side-effects armed anything.
            FeedStore.shared.syncForegroundFromSystem()
            completionHandler(got ? .newData : .noData)
        }
    }
}
#else
/// Native macOS delegate — same APNs token + remote-notification handling via AppKit. No
/// orientation lock (irrelevant on Mac); no background-fetch completion handler on macOS.
final class HavenAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG && HAVEN_QA_STUB
        QaExitTrace.install()
        #endif
        // Before anything can start the relay's tunnel: reap a cloudflared a previous run left
        // behind, and make sure this run's connectors die with the app (quit or crash).
        MainActor.assumeIsolated { CloudflaredTunnel.shared.installLifecycleGuards() }
        Task { @MainActor in FeedStore.shared.configureForCurrentIdentity() }   // seeded or seedless (S4)
        Task { @MainActor in await RelayMailboxStore.shared.migratePublicHttpUrls() }   // public http relay URLs -> https where it answers
        // Resume serving as a circle relay if the user left it on (mirrors iOS startIfEnabled).
        Task { @MainActor in RelayHost.shared.startIfEnabled() }
    }

    /// When the relay is ON, closing the window must NOT quit — Haven keeps forwarding INVISIBLY (no
    /// dock icon, no menu bar); re-launching brings the window back. With the relay off it behaves like
    /// a normal Mac app and quits when the last window closes.
    ///
    /// A call is never ended by window bookkeeping: with the main window closed, the ring window is
    /// the LAST window, and accepting swaps it out — which quit Haven mid-call (e2e 2026-10-06:
    /// HavenStub exited cleanly 0.7 s after "caller goes LIVE", no crash report, exit context
    /// "unknown"). While ringing, connecting or in a call, closing the last window never quits.
    #if DEBUG && HAVEN_QA_STUB
    func applicationWillTerminate(_ notification: Notification) {
        QaExitTrace.note("applicationWillTerminate (calls: inCall=\(CallManager.shared.inCall) ringing=\(CallManager.shared.ringing))")
    }
    #endif

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if RelayHost.shared.enabled { MacAgent.goInvisible(); return false }
        let call = CallManager.shared
        if call.inCall || call.connecting || call.ringing { return false }
        return true
    }

    /// Re-launching (or clicking the dock pin) while running invisibly: become a normal app again and
    /// open the window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MacAgent.goVisible()
        return true   // let AppKit/SwiftUI restore or re-create the main window
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in PushManager.shared.registered(deviceToken: deviceToken) }
    }
    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in PushManager.shared.registrationFailed() }
    }
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        if PushEnvelopeGate.queue(userInfo: userInfo) {
            // iOS reaches its drain via forceSync() at the end of its handler; macOS had no equivalent,
            // so a stashed envelope sat here until the next launch while its banner was already up.
            Task { @MainActor in FeedStore.shared.ingestPushInbox() }
        }
        // Sync even when no event rode along — the worker drops `ev` over ~3900 bytes, so a large
        // message arrives as a banner and nothing else unless we go and fetch it.
        Task { @MainActor in FeedStore.shared.syncBecauseOfPush() }
        if userInfo["remint"] != nil {
            Task { @MainActor in PresignStore.shared.remintAllOwned() }
        }
        // macOS has no Notification Service Extension, so the relay sends a silent push carrying
        // the sealed banner `e`; decrypt it IN-PROCESS (same seed-only FFI the iOS NSE uses) and
        // post a local notification. The relay never sees plaintext. Locked circles are redacted.
        let isCall = userInfo["call"] != nil   // /call fallback (no PushKit on macOS)
        if let e = userInfo["e"] as? String, let sealed = Data(base64Encoded: e),
           let seed = SharedSeed.read(),
           // Authenticated open (as on iOS): the blob must be validly signed by its sender.
           let opened = openSignedNotificationWithSeed(seed: seed, blob: sealed),
           let raw = try? JSONSerialization.jsonObject(with: opened.data) as? [String: Any] {
            // The signer must be a non-blocked contact (matching any caller the payload claims); the
            // title is the name WE know them by, never the payload's own `t`. An unknown sender gets
            // the generic banner with no tap route and nothing prefetched.
            let signer = SharedPushSenders.trustedSender(signerHex: opened.senderHex,
                                                         claimedPeerHex: raw["h"] as? String,
                                                         directory: SharedPushSenders.read())
            // A circle-bound banner also needs the signer to be a member of the circle it names: the
            // app's own live membership first (works on builds with no shared container), then the
            // mirror. A byte-identical blob seen before is a replay and reads as unknown.
            var members = SharedCircleMembers.readState() ?? [:]
            if let cid = raw["c"] as? String, !cid.isEmpty,
               let live = MainActor.assumeIsolated({ FeedStore.shared.liveMemberAccounts(of: cid) }) {
                members[cid] = Set(live.map { $0.lowercased() })
            }
            var sender: SharedPushSenders.Entry? = nil
            if let signer {
                let named = (raw["c"] as? String) ?? ""
                let isMember = named.isEmpty || SharedCircleMembers.isMember(accountHex: signer.a, circleId: named, state: members)
                if isMember, PushGuardCore.judge(senderHex: opened.senderHex, blob: sealed, data: opened.data).mayShow { sender = signer }
            }
            let obj: [String: Any] = sender == nil ? [:] : raw
            let locked: Bool = (obj["c"] as? String).map { cid in
                // The app owns the lock flags: ask it directly (works on every macOS build, including
                // ones with no shared container); the mirror can only add strictness.
                MainActor.assumeIsolated { CircleSettingsStore.shared.biometricRequired(cid) }
                    || (SharedLockedCircles.readState()?.contains(cid) ?? false)
            } ?? false
            let detail = SharedNotificationPrivacy.detail
            let fallbackBody = isCall ? "📞 Incoming call — open Haven to answer" : "New message"
            let shown = SharedNotificationPrivacy.displayBody(full: (obj["b"] as? String) ?? fallbackBody,
                                                              privateBody: obj["bp"] as? String,
                                                              kind: isCall ? "call" : obj["k"] as? String,
                                                              detail: detail)
            let title: String
            let body: String
            if let sender, !locked {
                title = shown.titleUsesName ? sender.n : "Haven"
                body = shown.body
            } else {
                title = "Haven"
                body = locked ? "New activity in a locked circle" : "New activity"
            }
            let cid = obj["c"] as? String
            let postId = obj["p"] as? String
            let mailboxKey = obj["mk"] as? String
            let mediaRefs = (obj["mr"] as? [String]) ?? []
            let deep: String? = {
                guard let c = cid, !c.isEmpty else { return nil }
                // A story tap lands in the story viewer, not the feed.
                if (obj["k"] as? String) == "story", let p = postId, !p.isEmpty {
                    return DeepLink.storyLink(circleId: c, postId: p)
                }
                return DeepLink.interactionLink(circleId: c, postId: postId)
            }()
            // Same App-Group hint the NSE writes (item retried by the foreground fast-path if the
            // in-process prefetch below loses its race with a slow relay).
            if let cid, !cid.isEmpty, !locked {
                SharedPushHintWriter.append(c: cid, mk: mailboxKey,
                                            mr: mediaRefs.isEmpty ? nil : mediaRefs, p: postId)
            }
            Task { @MainActor in
                // Full engine in-process (no NSE limits): bring in the exact envelope + media the push
                // named BEFORE the banner posts, so it opens onto content that is already there.
                // Bounded (AlertHold): a dead relay delays the banner, never loses it; the prefetch
                // itself keeps running past the bound.
                if let cid, !cid.isEmpty {
                    let prefetch = Task { @MainActor in
                        // `ev` already delivered the envelope inline — media only, then.
                        await FeedStore.shared.prefetchPush(circleId: cid,
                                                            mailboxKey: userInfo["ev"] == nil ? mailboxKey : nil,
                                                            mediaRefs: mediaRefs, postId: postId,
                                                            waitUpTo: AlertHold.seconds)
                    }
                    _ = await withTaskGroup(of: Void.self) { group in
                        group.addTask { _ = await prefetch.value }
                        group.addTask { try? await Task.sleep(nanoseconds: UInt64((AlertHold.seconds + 2) * 1_000_000_000)) }
                        await group.next()
                        group.cancelAll()   // cancels the waiters, not the prefetch task itself
                    }
                }
                // Up to 2.4.4 (741) taking something back was announced: fetch it, say nothing.
                guard (obj["k"] as? String) != "unsend" else { return }
                NotificationManager.shared.notify(title: title, body: body, dedupeKey: e, deepLink: deep)
            }
        } else if isCall {
            // Call doorbell we couldn't decrypt (it's sealed+signed for the PushKit opener) —
            // still surface SOMETHING rather than staying silent.
            Task { @MainActor in
                NotificationManager.shared.notify(title: "Haven", body: "📞 Incoming call — open Haven to answer",
                                                  dedupeKey: "call:\(Date().timeIntervalSince1970)")
            }
        }
        Task { @MainActor in FeedStore.shared.forceSync() }
    }
}
#endif

@main
struct HavenApp: App {
    // .utility gates: 10 launches / 7 days / 3 published posts.
    @StateObject private var rating = RatingManager(gates: .utility)
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @NSApplicationDelegateAdaptor(HavenAppDelegate.self) private var appDelegate
    #else
    @UIApplicationDelegateAdaptor(HavenAppDelegate.self) private var appDelegate
    #endif

    init() {
        // A write to a socket the other side already closed raises SIGPIPE, whose default action
        // ends the process silently — no crash report, exit reason "unknown". Rust ignores it in its
        // own binaries, but not as a library inside this app, so a call's relay socket dropping
        // killed Haven mid-call (e2e 2026-10-07: HavenStub, signal 13, a second after "hairpin
        // paired"). Ignored process-wide, before any networking starts: the write fails with EPIPE
        // and the existing error paths handle it.
        signal(SIGPIPE, SIG_IGN)
        // Before any request: keep the framework-default URLCache in memory only (Cache.db disk
        // writes, 2.0.0 (633) diagnostic). Our own traffic uses the cache-less HavenHTTP.session.
        HavenHTTP.disableSharedDiskCache()
        // The install date, recorded before anything creates an account (the dated default of the hosted
        // relay's older request signature; see InstallRecord).
        InstallRecord.ensure()
        // UI-test launches (DEBUG only): wipe this app's own state BEFORE any store reads it, and
        // turn animations off. A no-op for every other launch, and compiled out of Release.
        UITestMode.applyAtLaunch()
        #if DEBUG && HAVEN_QA_STUB && os(macOS)
        // e2e fleet's HavenStub only: a hermetic run (HAVEN_QA_STUB_RESET=1) wipes the stub's own
        // container state here, because nothing outside the sandbox may touch it. See QaFiles.
        QaFiles.applyStubResetAtLaunch()
        #endif
        // Register the background-refresh task at launch (required before didFinishLaunching).
        NotificationManager.shared.registerBackgroundTask()
        BackgroundPosting.shared.start()   // lets a post finish after its author has left
        NotificationManager.shared.registerTapRouting()   // notification taps route to what they're about
        // Start watching the path BEFORE anything can send: the core answers every "may I send
        // this?" against the constraint reported here, and an unseeded monitor would answer the
        // first few as if the link were unconstrained.
        LowDataMonitor.shared.start()
        // Calls (Haven + cellular/FaceTime), thermal, Low Power Mode → the heavy-media-I/O gate.
        HeavyWorkMonitor.shared.start()
        #if DEBUG
        // Names any main-thread freeze (symbolicated stack in the unified log /
        // stdout) instead of leaving it to guesswork. DEBUG-only; never ships.
        MainThreadStallDetector.shared.start()
        // Owner's thermal report (build runs warm): thermal state + process CPU% + top threads,
        // every 30s, to Library/Caches/HavenThermal.log. DEBUG-only; never ships.
        ThermalSampler.shared.start()
        #endif
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            #if DEBUG
            if ProcessInfo.processInfo.environment["HAVEN_CAPTION_HARNESS"] == "1" {
                CaptionHarness()
            } else if ProcessInfo.processInfo.environment["HAVEN_SCRIM_HARNESS"] == "1" {
                ScrimHarness()
            } else if ProcessInfo.processInfo.environment["HAVEN_OG_HARNESS"] == "1" {
                OGHarness()
            } else {
                mainRoot
            }
            #else
            mainRoot
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                CircleSettingsStore.shared.resyncLockedMirror()   // the extensions' lock set must match the app's, always
                CallManager.shared.syncIdleTimer()   // never inherit a stale assertion across a resume
                AudioCoordinator.shared.appBecameActive()   // allow playback again now we're foreground
                // On screen → the mailbox poll stops using the aggressive idle stretch. Someone
                // reading without tapping is not idle, they are waiting. See mailboxPollInterval.
                FeedStore.shared.setForeground(true)
                // Notifications turned off in Settings → leave the relay; on → renew a week-old registration.
                PushManager.shared.syncAuthorization()
                // Drain anything the NSE stashed while we were away. SharedInbox has always promised
                // "next launch/foreground" and only ever delivered the launch half — so a message that
                // arrived by push while backgrounded stayed invisible until the app was cold-started,
                // even though its banner had already been shown. Cheap: no-ops when the queue is empty.
                FeedStore.shared.ingestPushInbox()
                // Banner-only pushes (body too big for inline `ev`) never fill the inbox — still pull
                // the mailbox so posts/stories/DMs/reactions appear when you open the app.
                FeedStore.shared.syncBecauseOfPush()
                // Refresh the activity list (bell badge) — what happened while we were away.
                FeedStore.shared.pullActivity()
                #if os(iOS)
                // Re-read the ring/silent switch: it may well have been flipped while we were away.
                SilentSwitch.startMonitoring()
                #endif
                // Back to the foreground — if we're sitting on a locked circle, prompt at once.
                let cid = FeedStore.shared.activeCircleId
                if BiometricGate.shared.isLocked(cid) { BiometricGate.shared.unlock(cid) }
            case .background:
                // Hard-parks Multipeer + timer-driven radio (see FeedStore.setForeground). Without
                // that park, any leftover UIApplication assertion kept the 15s/30s heartbeats firing
                // in the pocket and Settings reported hours of Background with no messages.
                FeedStore.shared.setForeground(false)
                #if os(iOS)
                SilentSwitch.stopMonitoring()   // no reason to keep probing off-screen
                #endif
                // Only true backgrounding pauses + blocks audio. (.inactive is too twitchy on macOS — it
                // fires whenever the window loses key focus, which was stopping music in normal use. macOS
                // app-switch is handled by NSApplication.didResignActive in AudioCoordinator instead.)
                AudioCoordinator.shared.pauseForBackground()
                NotificationManager.shared.scheduleRefresh()
                #if os(iOS)
                NotificationManager.shared.scheduleHistoryProcessing()
                NotificationManager.shared.scheduleFinishPosts()
                #endif
                BiometricGate.shared.relockAll()   // re-lock biometric circles on the way out
                // Re-derive the screen-awake assertion. A latched `isIdleTimerDisabled` from a call
                // that never tore down cleanly would otherwise keep the phone from sleeping for the
                // rest of the app's life; foregrounding again re-asserts it if a call really is up.
                CallManager.shared.syncIdleTimer()
                SharedStore.flushSeenMailbox()     // persist the ingestion cursor NOW (survive a kill)
                SpilledDefaults.shared.flush()     // per-media maps (aspects, backoff, evictions…)
                PersonalStores.flush()             // contacts, profile, block list…
                // One short flush of authored envelopes still in the queue — then suspend. Media
                // backup does its own single budgeted pass (no 2s re-arm while pocketed).
                Task { await BackgroundUploader.shared.flush() }
            default: break
            }
        }

        // No menu-bar item: the relay's controls (run-as-relay, start-at-login) live in-app under
        // Settings, and when the window is closed while relaying the app runs fully invisibly (the
        // delegate drops the dock icon; re-launching restores the window).
    }

    @ViewBuilder private var mainRoot: some View {
        RootView()
            .environmentObject(rating)
            .task { rating.recordLaunch() }
            // A published post is the completed outcome Haven exists for. The
            // counter only advances past FeedStore.post's success guard, so a
            // failed seal can never count or trigger the ask.
            .onChange(of: FeedStore.shared.publishedPostCount) { _, _ in
                rating.recordSignificantAction()
            }
            .requestReviewAfterSuccess(rating, when: FeedStore.shared.publishedPostCount > 0 && PlansOffer.center.mayAskForReview)
            .onAppear {
                #if os(macOS)
                // Screenshot harness: force a 1440×900pt window (Retina 2× = 2880×1800 — the exact
                // App Store Mac canvas) so every capture is identically sized regardless of any
                // saved window frame from a previous launch.
                if DemoEnv.isDemo {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        if let w = NSApp.windows.first(where: { $0.isVisible }) ?? NSApp.windows.first {
                            w.setFrame(NSRect(x: 80, y: 80, width: 1440, height: 900), display: true)
                        }
                    }
                }
                #endif
                #if os(iOS)
                // TEMPORARY: a launch marker, so the diagnostic log channel can be verified end to end
                // before anyone is asked to reproduce anything.
                // Track the hardware silent switch for as long as we're on screen: silenced → muted
                // (no autoplay until the user taps unmute); ringer on → autoplay until they mute.
                // Probing only at launch meant flipping the switch did nothing until the app was
                // force-quit; monitoring applies it within a couple of seconds. Changes are
                // edge-triggered, so an explicit in-app tap still wins until the switch actually moves.
                SilentSwitch.startMonitoring()
                #endif
                // Screenshot/offline harness: never raise the system notification prompt or
                // touch the push relay — it would photobomb the captures and needs the network.
                guard !HavenNet.offline else { return }
                NotificationManager.shared.requestAuthorization()
                PushManager.shared.start()   // register for real push via the relay
                PushManager.shared.startVoip()   // PushKit VoIP so calls ring from killed/locked
            }
    }
}

/// An incoming invite link, wrapped so it can drive an item-based sheet.
struct PendingInvite: Identifiable {
    let id = UUID()
    let link: String
}

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var accountStore = AccountStore()
    @ObservedObject private var profile = ProfileStore.shared
    @ObservedObject private var palette = PaletteStore.shared
    @ObservedObject private var contacts = ContactsStore.shared
    /// The root reads three values from the feed store (two badges + the active circle). It observes
    /// `FeedBadges`, which mirrors exactly those, instead of the whole store — every feed rebuild,
    /// DM snapshot and members fill used to re-evaluate the entire tab scaffold.
    @ObservedObject private var badges = FeedBadges.shared
    private var feedStore: FeedStore { FeedStore.shared }
    @ObservedObject private var connections = ConnectionsStore.shared
    @ObservedObject private var linkPresenter = LinkPresenter.shared
    @ObservedObject private var deepLinks = DeepLinkRouter.shared
    #if os(iOS)
    @ObservedObject private var shareRouter = ShareRouter.shared   // share-sheet hand-off (iOS only)
    #endif
    @ObservedObject private var call = CallManager.shared          // drives the minimized "Call" tab
    @ObservedObject private var terms = TermsStore.shared          // zero-tolerance terms gate (1.2)

    @State private var tab: String = {
        // The harness's starting tab is DEBUG-only, like the rest of the demo launch flags.
        #if DEBUG
        return ProcessInfo.processInfo.environment["HAVEN_TAB"] ?? "circle"
        #else
        return "circle"
        #endif
    }()
    /// Reopened by tapping the import banner (the sheet is dismissible mid-import by design).
    @State private var showImportSheet = false
    @State private var showConnect = false
    // Persisted so the "add your first friend" sheet shows once, not on every cold launch
    // (it was firing whenever you have no contacts yet).
    @AppStorage("haven.onboardInviteShown") private var didPrompt = false
    /// An incoming invite link. Driving the sheet from this *item* (not a separate bool)
    /// guarantees the ConnectView gets the link on the first open — `.sheet(isPresented:)`
    /// with a separate state captured a stale (nil) link, which is why it took two taps.
    @State private var pendingInvite: PendingInvite?

    /// Blur when the app isn't frontmost and the active circle is biometric-locked.
    private var shouldPrivacyBlur: Bool {
        scenePhase != .active && CircleSettingsStore.shared.biometricRequired(badges.activeCircleId)
    }

    var body: some View {
        Group {
            if !profile.onboarded {
                OnboardingView(profile: profile, accountStore: accountStore)
                    .transition(.opacity)
            } else if !terms.accepted {
                // Already onboarded but never agreed to the terms — upgraders, restored
                // identities, and linked devices (whose flows skip onboarding's final step).
                // Nobody uses Haven without agreeing (App Review 1.2).
                TermsGateView()
                    .transition(.opacity)
            } else {
                // Colours are read at draw time, not observed — a new palette needs the tree rebuilt.
                // `tab` and the sheets' state live up here, so you land back on the same tab.
                main.id(palette.epoch)
            }
        }
        .animation(HavenTheme.smooth, value: profile.onboarded)
        .animation(HavenTheme.smooth, value: terms.accepted)
        // Privacy: while a biometric-locked circle is active, blur the app whenever it isn't
        // frontmost — this is what the app-switcher snapshot captures, so locked content never
        // leaks there. The lock screen takes over on return.
        .overlay {
            if shouldPrivacyBlur {
                PrivacyBlurView()
                    .transition(.opacity).ignoresSafeArea()
            }
        }
        .animation(.easeInOut(duration: 0.18), value: shouldPrivacyBlur)
        #if os(iOS)
        // Siri / CarPlay "call X on Haven": the Intents extension resolved who, the app places the call.
        .onContinueUserActivity(SiriCallRouter.activityType) { activity in
            SiriCallRouter.handle(activity)
        }
        #endif
        .onOpenURL { url in
            #if os(iOS)
            // The Share Extension handed off items via the App Group inbox — import + route them.
            if url.scheme == "haven", url.host == "share" {
                Task { await ShareRouter.shared.ingest() }
                return
            }
            #endif
            #if DEBUG
            // Matrix multi-device QA: haven://qa?story=&post=&dm_to=&dm=&call_to=
            if FeedStore.shared.handleMatrixQaURL(url) { return }
            #endif
            // Profile/post deep links (haven://u/… , haven://p/…) route in-app.
            if DeepLinkRouter.shared.handle(url, tab: &tab) { return }
            // Otherwise it's an invite link — "<id>.<verify>" in the URL fragment
            // (haven://invite#… or https://…/#…), so the web link loads on any static host.
            let s = url.absoluteString
            guard let frag = url.fragment, frag.contains(".") else { return }
            tab = "you"
            pendingInvite = PendingInvite(link: s)   // item-driven sheet → correct on first open
        }
        // Shared links open inside Haven (in-app browser) from anywhere — posts, comments, bios.
        // (No macSheetFrame — the browser sets its own wide frame; adding both fights over size.)
        .plusPaywall()
        .modifier(PlansOfferHost(tab: tab))
        .sheet(item: $linkPresenter.presented) { presented in
            InAppBrowserView(url: presented.url)
        }
        // An in-app post route (the story viewer's "View post" chip) can't reach `tab` itself — it asks
        // for the switch here. Only ever set for a locked circle, so the lock screen can take over.
        .onReceive(deepLinks.$requestedTab.compactMap { $0 }) { t in
            tab = t
            // Next tick, not inline: `@Published` publishes from `willSet`, so this closure runs
            // BEFORE the router has written the value. An inline `= nil` is overwritten the moment
            // the assignment that woke us completes, leaving a tab request stuck as "pending" — which
            // then replays on every later subscription and drags the user off whatever tab they had
            // chosen since.
            DispatchQueue.main.async {
                if deepLinks.requestedTab == t { deepLinks.requestedTab = nil }
            }
        }
        // Profile / specific-post / story deep links open as a sheet. (DM and circle links don't
        // route here at all: the tab switch + DMDraftStore/setActiveCircle land IN the content —
        // the old `.dm`/`.circle` sheets only ever floated redundant or blank cards over it.)
        .sheet(item: $deepLinks.route) { route in
            switch route {
            case .profile(let nodeHex):
                NavigationStack {
                    UserProfileView(authorHex: nodeHex,
                                    name: ContactsStore.shared.name(forNodePrefix: nodeHex) ?? "Profile")
                }
            case .post(let circleId, let postId):
                PostLinkView(circleId: circleId, postId: postId)
            case .story(let circleId, let postId):
                StoryLinkView(circleId: circleId, postId: postId)
            }
        }
    }

    private var main: some View {
        tabs
        #if os(iOS)
        // The share queue may only drain once THIS exists.
        //
        // A share that launches Haven lands in `onOpenURL` before the tab content is composed, so
        // the post draft was published to a FeedView with no subscriber yet and the story sheet was
        // presented into a view still mid-launch-transition — both silently dropped. The symptom
        // was "it only loads after I switch tabs and come back", because that re-fires the onAppear
        // that pulls the draft. Gating on the UI being on screen fixes both without any guesswork
        // about timing.
        .onAppear {
            ShareRouter.shared.uiReady = true
            Task { await ShareRouter.shared.ingest() }
        }
        #endif
    }

    private var tabs: some View {
        tabsCore
            .sheet(isPresented: $showImportSheet) {
                let cid = FeedStore.shared.activeCircleId
                InstagramImportView(
                    circleId: cid,
                    circleName: CircleSettingsStore.shared.displayName(
                        cid, real: FeedStore.shared.circles.first(where: { $0.id == cid })?.name ?? "your circle"))
            }
            // Pick up an import the app was killed in the middle of. No-op when there is nothing
            // pending, so this costs a UserDefaults read on a normal launch.
            .task {
                InstagramImporter.shared.resumeIfNeeded()
                // Identifications refused on a previous run are still worth asking about — "later"
                // is exactly when Shazam is willing to talk.
                ShazamRetryQueue.shared.start()
            }
    }

    private var tabsCore: some View {
        TabView(selection: $tab) {
            FeedView(account: accountStore.account, seed: accountStore.account.secretSeed(), friendName: "Friend")
                .id(accountStore.account.nodeIdHex())
                .havenImportBanner { showImportSheet = true }
                .tag("circle")
                .tabItem { Label("Circle", systemImage: "sparkles") }
                // Pending circle-approval prompts surface on the Circle tab (that's where the
                // banner lives), alongside unseen posts — NOT on You.
                .badge(badges.unseenCircle + connections.pending.count)
            NavigationStack { MessagesView(account: accountStore.account) }
                .havenImportBanner { showImportSheet = true }
                .tag("messages")
                .tabItem { Label("Messages", systemImage: "bubble.left.and.bubble.right.fill") }
                .badge(badges.unseenMessages)
            YouView(
                account: accountStore.account,
                accountStore: accountStore,
                profile: profile,
                contacts: contacts,
                onReset: { accountStore.reset() }
            )
            .havenImportBanner { showImportSheet = true }
            .tag("you")
            .tabItem { Label("You", systemImage: "person.crop.circle.fill") }
            // While a call is minimized, a green "Call" tab appears on the right — tap it to reopen
            // the call screen. (Selecting it just restores the call and bounces back to the prior tab.)
            if call.minimized && (call.inCall || call.connecting) {
                Color.clear
                    .tag("call")
                    .tabItem { Label("Call", systemImage: "phone.fill") }
            }
        }
        .tint(HavenTheme.pink)
        .onChange(of: tab) { old, t in
            if t == "call" {
                CallManager.shared.minimized = false   // reopen the full call screen…
                tab = old                               // …and don't actually leave the current tab
                return
            }
            // Both the circle feed AND the profile ("You"/friend) feed are scrollable post feeds that
            // auto-play the centered post's music + video. Entering either re-enables autoplay (clears the
            // "backgrounded" gate that pauseForBackground set) so returning from a non-feed tab doesn't
            // leave music dead; a tab with no post feed (Messages) still silences it.
            if t == "circle" || t == "you" {
                AudioCoordinator.shared.appBecameActive()        // foreground feed tab → autoplay allowed
                if t == "circle" {
                    feedStore.markCircleSeen()
                    // The circle post is already centered (no onChange fires), so resume its song directly.
                    AudioCoordinator.shared.ensureMusicPlaying()
                }
                // The profile ("you") feed re-lays-out on appear, so its own centre detection starts the
                // right post's music — resuming here would briefly play the previous circle song instead.
            } else {
                AudioCoordinator.shared.pauseForBackground()    // left the feed → silence post music + video
            }
            // Opening the Messages tab does NOT clear the badge — it counts conversations with
            // unread messages (per-thread watermarks in DMReadStore) and clears per conversation
            // as each thread is actually read.
        }
        .overlay {
            CallOverlay()
                .animation(HavenTheme.smooth, value: CallManager.shared.connecting)
                .animation(HavenTheme.smooth, value: CallManager.shared.inCall)
                .animation(HavenTheme.smooth, value: CallManager.shared.ringing)
                .animation(HavenTheme.smooth, value: CallManager.shared.minimized)
        }
        // Manual "add a friend" (onboarding / the + button) — no incoming link.
        .sheet(isPresented: $showConnect) {
            ConnectView(account: accountStore.account, contacts: contacts, incomingLink: nil).macSheetFrame()
        }
        // Invite deep link — the item carries the link, so ConnectView gets it immediately.
        .sheet(item: $pendingInvite) { invite in
            ConnectView(account: accountStore.account, contacts: contacts, incomingLink: invite.link).macSheetFrame()
        }
        // Share-sheet hand-off: pick DM / post / story for items shared from another app.
        #if os(iOS)
        // `onDismiss` matters: swiping the sheet away flips `present` back to false but would leave
        // the router still holding that share's media and route, and the next drain would then
        // reopen the sheet showing the OLD content. Resetting on dismissal keeps the queue moving.
        .sheet(isPresented: $shareRouter.present, onDismiss: { shareRouter.dismiss() }) {
            ShareRouteView()
        }
        // "Add to your Story" from the share sheet — a full-screen editor on the root, the same way
        // every other story opens. It used to live inside the routing sheet, which meant presenting
        // a full-screen cover from a sheet that was itself appearing at launch.
        .havenFullScreenCover(isPresented: $shareRouter.openStoryDirectly) { ShareStoryComposer() }
        // "Share as Post" hands the media to the FEED's composer (circle switcher, song, location),
        // so the only thing left is to be looking at it.
        .onReceive(shareRouter.$openPostComposer) { open in if open { tab = "circle" } }
        #endif
        .onChange(of: scenePhase) { _, phase in
            // If we booted before the keychain was readable, swap the real identity back in
            // once we're active + unlocked (never silently keeps a throwaway identity).
            if phase == .active {
                accountStore.reloadIfTemporary()
                // A release launch that found the Keychain locked waits rather than booting a
                // stand-in identity (FeedStore.configureForCurrentIdentity); boot now if it did.
                if !FeedStore.shared.engineReady { FeedStore.shared.configureForCurrentIdentity() }
                #if os(iOS)
                CarPlayBridge.shared.drain()
                Task { await ShareRouter.shared.ingest() }   // foreground fallback if open-URL didn't fire
                // Refresh the share sheet's conversation suggestions. Messages that arrived while
                // Haven was closed are exactly the ones the user is most likely to reply to, and
                // nothing donates on their behalf until we come back.
                ShareSuggestions.donateRecent()
                #endif
            }
        }
        .onAppear {
            accountStore.reloadIfTemporary()
            // The engine boots off the main actor; the share-sheet drain runs once it exists
            // (immediately when it already does). A cold launch straight from a share hits
            // `onOpenURL` BEFORE this, when there was no engine to send with.
            FeedStore.shared.configureForCurrentIdentity {   // seeded or seedless (S4)
                #if os(iOS)
                CarPlayBridge.shared.drain()
                CarPlayBridge.shared.publish()
                Task { await ShareRouter.shared.ingest() }
                #endif
                // Screenshot harness: bring up the group-call overlay over the seeded feed. This
                // must run AFTER the boot: the demo cast is seeded inside it, and `startDemoCall`
                // bails on an empty cast. With the boot off the main actor (1.8.3) the old
                // placement below fired first and the call scene silently never appeared.
                if DemoEnv.scene == .call { DemoSeeder.startDemoCall() }
            }
            if ProcessInfo.processInfo.environment["HAVEN_OPEN_CONNECT"] == "1" {
                showConnect = true
                return
            }
            // Gently walk first-time users into adding their first person.
            guard !didPrompt,
                  contacts.contacts.isEmpty,
                  ProcessInfo.processInfo.environment["HAVEN_SKIP_ONBOARDING"] != "1",
                  !UITestMode.skipsOnboarding
            else { return }
            didPrompt = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { showConnect = true }
        }
    }
}

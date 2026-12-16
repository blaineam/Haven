package com.blaineam.haven.core

import android.content.Context
import android.util.Log
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.snapshots.SnapshotStateList
import androidx.compose.runtime.snapshots.SnapshotStateMap
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import kotlinx.coroutines.android.asCoroutineDispatcher
import org.webrtc.AudioTrack
import org.webrtc.Camera2Enumerator
import org.webrtc.CameraVideoCapturer
import org.webrtc.DefaultVideoDecoderFactory
import org.webrtc.DefaultVideoEncoderFactory
import org.webrtc.EglBase
import org.webrtc.MediaConstraints
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.SurfaceTextureHelper
import org.webrtc.VideoSource
import org.webrtc.VideoTrack

/**
 * Mesh group calls, the Android counterpart of the iOS CallManager. A call is a sessionId + a
 * roster of node-id hexes; every participant opens one [WebRTCPeer] to every other (full mesh,
 * no SFU). 1:1 is just a 2-person group. The lexicographically smaller hex offers (glare-free).
 * SDP/ICE ride frames 16/17/18 over Haven's sealed channel; media is DTLS-SRTP.
 *
 * In-app call UI (no Telecom yet) — matches the iOS Mac-Catalyst in-app overlay path.
 */
object CallManager {
    private const val TAG = "CallManager"

    // Observable UI state.
    val ringing = mutableStateOf(false)
    val connecting = mutableStateOf(false)
    val inCall = mutableStateOf(false)
    /** Media path to the peer is up (ICE connected / relayed). Drives the "Connecting…" → "Connected" status. */
    val mediaConnected = mutableStateOf(false)
    /** True for the WHOLE call lifecycle (ringing → connecting → in progress). Feed/story media
     *  playback checks this so post music previews and video audio never compete with the call.
     *  Reading it inside a Composable subscribes to all three states (recomposes on any flip). */
    val callInProgress: Boolean get() = ringing.value || connecting.value || inCall.value
    val peerName = mutableStateOf("")
    val micOn = mutableStateOf(true)
    /** Calls START AUDIO-ONLY, matching Apple. The video TRACK is still created and published up
     *  front (see [startCamera]) — only disabled — so turning the camera on later is instant and
     *  needs no renegotiation. */
    val cameraOn = mutableStateOf(false)
    /** Speakerphone (loudspeaker) vs earpiece. Defaults ON for a video call, OFF for voice-only —
     *  set when audio starts; the user can flip it any time (iOS parity). */
    val speakerOn = mutableStateOf(true)
    /** The user's explicit speaker/earpiece tap this call (null = untouched: speaker unless a car /
     *  headset / Bluetooth output is attached — [CallRoutePolicy]). */
    private var speakerChoice: Boolean? = null

    /** The live call's session id ("" when idle) — Telecom pairs its connection to a call by it. */
    val liveSessionId: String get() = sessionId

    /**
     * True from the moment a call starts ringing / dialing until teardown. A plain volatile mirror of the
     * Compose call state: Telecom reads it from the main thread, and a callback racing the call thread must
     * not see a stale "idle" (that refused a ringing call as "no longer ringing").
     */
    @Volatile var telecomLive = false; private set
    private var routeCallback: android.media.AudioDeviceCallback? = null
    /** In-app minimized call (small floating tile + tap to restore), iOS parity. */
    val minimized = mutableStateOf(false)
    /** Sharing this device's screen into the call instead of the camera. */
    val screenShare = mutableStateOf(false)
    /** Other participants (hex), drives the video grid. */
    val participants: SnapshotStateList<String> = mutableStateListOf()
    /** Remote video track per participant, attached by the UI renderers. */
    val remoteVideo: SnapshotStateMap<String, VideoTrack?> = mutableStateMapOf()
    /** A peer's incoming SCREEN-share track (its second `screen0` video track), rendered aspect-fit. */
    val remoteScreen: SnapshotStateMap<String, VideoTrack?> = mutableStateMapOf()
    /** Peers whose camera is currently OFF — show their avatar, not a frozen last frame. */
    val remoteCameraOff: SnapshotStateList<String> = mutableStateListOf()
    /**
     * The local camera track. Compose STATE, not a plain var: the call screen composes before
     * [startCamera] creates the track, and a plain var never told the self-preview tile to rebind —
     * it stayed attached to `null` and the caller never saw themselves.
     */
    private val localVideoState = mutableStateOf<VideoTrack?>(null)
    var localVideo: VideoTrack?
        get() = localVideoState.value
        private set(value) { localVideoState.value = value }

    lateinit var eglBase: EglBase; private set

    private lateinit var appContext: Context

    /** [init] has run. Entry points are ignored before it (see [onCall]); a process with no UI boots it via [CallRuntime]. */
    val isReady: Boolean get() = this::appContext.isInitialized
    private var myHex: String = ""
    private var factory: PeerConnectionFactory? = null
    private var audioTrack: AudioTrack? = null
    private var videoSource: VideoSource? = null
    private var capturer: CameraVideoCapturer? = null
    private var surfaceHelper: SurfaceTextureHelper? = null
    private var screenCapturer: org.webrtc.VideoCapturer? = null
    private var screenSurfaceHelper: SurfaceTextureHelper? = null
    private var screenVideoSource: VideoSource? = null
    private var screenTrack: VideoTrack? = null   // the shared "screen0" track added to every peer
    /** Consent granted, waiting for the mediaProjection foreground promotion to land. */
    private var screenShareStarting = false
    private var screenCaptureSize: Pair<Int, Int>? = null
    /** Re-sizes the capture when the device rotates (the virtual display does not follow). */
    private var screenDisplayListener: android.hardware.display.DisplayManager.DisplayListener? = null

    private var sessionId: String = ""

    /// QA visibility ONLY. A leg stuck in a call reports `in_call: true` and nothing else, which is
    /// not enough to tell WHY: whether it is in the session that ended, in a different one, or how
    /// it joined at all. Four attempts at the stuck-call bug were reasoned from source because these
    /// two facts were not observable.
    val qaSessionId: String get() = sessionId
    /** DEBUG dump: each peer's ICE state, by account hex (Apple's `call.peers` parity). */
    val qaPeerIce: Map<String, String> get() = runCatching { lastIce.mapValues { it.value.name.lowercase() } }.getOrDefault(emptyMap())
    @Volatile var qaLastCallEvent: String = "none"
        private set
    fun qaNoteCallEvent(what: String) { qaLastCallEvent = what }

    /**
     * QA ONLY: pin routing to the pre-31 [legacySpeakerphone] path on a device that would otherwise
     * take the API 31+ one. minSdk is 29, so that fallback SHIPS to real users — and every Android
     * in the QA fleet is API 35, which means without this switch the fallback is verified by the
     * compiler and nothing else. Same rationale, and the same BuildConfig.DEBUG-gated call site
     * (QaDriver), as LowDataMonitor.debugForced. Re-routes on set so a flip mid-call takes effect.
     */
    @Volatile var qaForceLegacyRoute = false
        set(v) { field = v; onCall { if (mediaStarted) applySpeaker() } }

    /// QA visibility ONLY. What the OS says audio is routed to RIGHT NOW, read back from the
    /// platform rather than from [speakerOn]. The toggle's own flag cannot catch a route that was
    /// requested and refused — and refusal is exactly how `setCommunicationDevice` fails, by
    /// returning false rather than throwing. Without this the e2e call step can only prove that a
    /// boolean flipped, which is what let the routing itself ship on compile checks alone.
    /// QA visibility ONLY. Which communication routes the platform offers this device AT ALL. The
    /// emulator answers "speaker" and nothing else — it models no earpiece — so asserting that
    /// speaker-off REACHES the earpiece is unsatisfiable there, and a suite that cannot tell that
    /// apart from a routing bug reports a permanent RED everyone learns to ignore.
    val qaAudioDevices: String get() = runCatching {
        if (android.os.Build.VERSION.SDK_INT >= 31)
            audioManager().availableCommunicationDevices.joinToString(",") { routeName(it.type) }
        else "pre31"
    }.getOrDefault("?")

    val qaAudioRoute: String get() = runCatching {
        val am = audioManager()
        if (modernRouting()) routeName(am.communicationDevice?.type)
        else if (legacySpeakerphoneOn(am)) "speaker" else "earpiece"
    }.getOrDefault("?")

    private var isCaller = false
    private var mediaStarted = false
    /** Set when the free-tier call size refused an action; the UI shows the Plus sheet and clears it. Direct build only. */
    val callSizeRefused = androidx.compose.runtime.mutableStateOf(false)

    private val roster = HashSet<String>()                 // includes me
    private val peers = HashMap<String, WebRTCPeer>()
    /** Our random half of each pair's hairpin media key, and the peer's once its offer or answer
     *  arrives (first one kept, so a later frame cannot swap the key mid-call). See [HairpinSeal]. */
    private val hairpinHalves = HashMap<String, ByteArray>()
    private val peerHairpinHalves = HashMap<String, ByteArray>()

    // Callee-side bounded ring (iOS parity). The caller gives up dialing at ~30s, but its hangup
    // (frame 12) is fire-and-forget — if it never arrives (caller offline, dropped frame, or a
    // stale invite replayed late through a relay hop), we'd ring FOREVER. Ringing always stops
    // after this timeout and the call is treated as missed.
    private const val RING_TIMEOUT_MS = 60_000L

    /** How long a caller dials before giving up — matches the 45 s VoIP-push expiry the worker uses, so a callee whose
     *  phone never rang is not left dialing forever. */
    private const val DIAL_TIMEOUT_MS = 45_000L
    /** Invites older than this (per the sender's frame-21 timestamp) never start a ring — the
     *  caller stopped dialing long ago. Generous enough to absorb ordinary clock skew. */
    private const val INVITE_MAX_AGE_SECS = 180L
    /** How long an ended session's tombstone suppresses re-ringing. Just outlasts the caller's
     *  ~30s invite retransmit burst: declining mustn't re-ring when our hangup frame is lost, but
     *  a deliberate redial — or being re-added to a group call we left (addToCall reuses the
     *  session id) — rings normally once the burst is over. */
    /** Must OUTLIVE [INVITE_MAX_AGE_SECS], or an ended call rings again.
     *
     *  A caller retransmits its invite, and the relay can hand one over late, so the same session id
     *  keeps arriving. `endedSessions` is what says "we already dealt with that" — but at 45s it
     *  expired long before the 180s window in which an invite is still considered fresh, leaving
     *  ~135s where a retransmit found no tombstone and re-opened the call screen on its own, over
     *  and over. A tombstone that does not outlive the thing it suppresses suppresses nothing. */
    private const val ENDED_TOMBSTONE_MS = (INVITE_MAX_AGE_SECS + 30L) * 1000L
    /**
     * The thread ALL call state lives on — deliberately NOT main.
     *
     * Every WebRTC construction step blocks its caller on WebRTC's own threads or on system services:
     * the factory starts its threads and audio device module, `createAudioSource` / `createPeerConnection`
     * block on the signaling and network threads (the first peer starts the network monitor, which
     * makes ConnectivityManager binder calls), and the camera enumerator and the audio router are
     * binder calls to cameraserver / audioserver. On the loaded e2e emulator (gate-8, 2026-10-01
     * 21:00) an accept parked MAIN in that chain for 61 s ("Skipped 4338 frames"); the call's own
     * `startForCall` foreground-service start was queued behind it and the process was killed for it
     * ("executing service … ConnectionService, waited 47031ms" → ForegroundServiceDidNotStartInTime),
     * taking the call, the ring-clear and the screen share that followed down with it.
     *
     * One serial thread keeps the old single-threaded invariant (`peers`, `roster`, `hairpinPeers` are
     * plain collections) without ever making main wait: every public entry point hops here via
     * [onCall], inbound frames are handled here, and WebRTC callbacks post here. Compose state written
     * from here is ordinary snapshot state, which is safe to write off main.
     */
    private val callThread = android.os.HandlerThread("haven-call").apply { start() }
    private val callHandler = android.os.Handler(callThread.looper)
    private val callDispatcher = callHandler.asCoroutineDispatcher("haven-call")
    /** Main — ONLY for the genuinely main-thread APIs (the UI music player). */
    private val uiHandler = android.os.Handler(android.os.Looper.getMainLooper())

    fun isOnCallThread(): Boolean = android.os.Looper.myLooper() == callThread.looper

    /** Run [block] on the call thread: inline when already there (nested entry points stay in
     *  order), otherwise queued in arrival order. Never blocks the caller. */
    private fun onCall(block: () -> Unit) {
        // Before [init] there is no appContext (and no engine to dial through): a call entry that arrives
        // first in a cold, UI-less process (the car, a voice launch) would crash the process on the first
        // lateinit read. Drop it loudly; callers that can start calls go through [CallRuntime.whenReady].
        if (!isReady) { Log.w(TAG, "call entry before init — ignored"); return }
        if (isOnCallThread()) block() else callHandler.post(block)
    }

    /** QA only: run [block] on the call thread and wait (bounded) for it, so a driver op completes
     *  before the next command is read. Never call from main. */
    fun runOnCallThreadAndWait(timeoutMs: Long, block: () -> Unit): Boolean {
        if (isOnCallThread()) { block(); return true }
        val done = java.util.concurrent.CountDownLatch(1)
        callHandler.post { try { block() } finally { done.countDown() } }
        return done.await(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS)
    }
    private val ringTimeoutRunnable = Runnable { ringTimedOut() }
    /** Sessions that already ended locally (declined / hung up / timed out / completed), with when.
     *  A caller retransmits the invite every 2.5s and relay hops can replay copies late — none of
     *  those may re-ring a session we've already left. */
    private val endedSessions = HashMap<String, Long>()

    /** Peers whose media is currently relayed over the /webrtc/hairpin WebSocket (ICE failed). */
    private val hairpinPeers = HashSet<String>()
    /** Last ICE state per peer (call thread) — what [scheduleHairpinRace] reads. */
    private val lastIce = HashMap<String, PeerConnection.IceConnectionState>()
    /** The newest camera-state stamp applied from each peer, and the last one I sent. */
    private val cameraStampSeen = HashMap<String, Long>()
    private var cameraStampSent = 0L

    // Active-speaker detection (Apple parity). Same threshold and debounce, so a group call
    // highlights the same person on every platform at the same moment.
    /** Loudest participant right now — a peer hex, "" for me, or null for nobody. */
    val activeSpeaker = mutableStateOf<String?>(null)
    /** How many consecutive polls each candidate has led, for debounce (key "" = me). */
    private val speakerStreak = HashMap<String, Int>()
    private const val SPEAKING_THRESHOLD = 0.02
    private const val SPEAKER_DEBOUNCE = 2
    private var speakerPolling = false
    private val speakerRunnable = object : Runnable {
        override fun run() {
            pollAudioLevels()
            if (speakerPolling) callHandler.postDelayed(this, 1_000)
        }
    }
    /** How long a RELAYED peer may go completely silent before we treat it as gone. ICE cannot tell
     *  us — it is failed by definition on this path — so the relay's own inbound clock has to. */
    private const val RELAY_SILENCE_DROP_SECS = 20L

    /**
     * Haven-first ICE — parity with Apple [HavenFabric].
     * Prefs `haven.fabric.derpUrls` + `turnUrls`/`turnUser`/`turnPass`.
     *
     * The decision lives in [FabricIcePolicy.plan] so the unit tests pin what actually ships; this
     * function only translates that plan into WebRTC's types. It used to make its own call and
     * override the policy object, which meant [FabricIcePolicyTest] passed while describing
     * behaviour no device had.
     *
     * Call *signaling* rides sealed iroh over fabric DERP / direct QUIC regardless.
     */
    private fun iceServers(): List<PeerConnection.IceServer> {
        val prefs = appContext.getSharedPreferences("haven.fabric", android.content.Context.MODE_PRIVATE)
        val plan = FabricIcePolicy.plan(
            derp = prefs.getStringSet("derpUrls", emptySet()).orEmpty(),
            turn = prefs.getStringSet("turnUrls", emptySet()).orEmpty(),
            user = prefs.getString("turnUser", "") ?: "",
            pass = SecretPrefs.get(prefs, "fabric", "turnPass") ?: "",
        )
        val servers = mutableListOf<PeerConnection.IceServer>()
        if (plan.turnUrls.isNotEmpty()) {
            servers.add(
                PeerConnection.IceServer.builder(plan.turnUrls)
                    .setUsername(plan.turnUser)
                    .setPassword(plan.turnPass)
                    .createIceServer(),
            )
        }
        if (plan.stunUrls.isNotEmpty()) {
            servers.add(PeerConnection.IceServer.builder(plan.stunUrls).createIceServer())
        }
        servers.addAll(plan.google.map { PeerConnection.IceServer.builder(it).createIceServer() })
        if (plan.usesGoogleStun) Log.i(TAG, "ice: no Haven relay for this call — falling back to public STUN")
        return servers
    }

    @Synchronized   // RootScreen (main) and CallRuntime (a UI-less process) may both bring this up
    fun init(context: Context, myNodeHex: String) {
        if (this::appContext.isInitialized) { myHex = myNodeHex; return }
        appContext = context.applicationContext
        myHex = myNodeHex
        CallMediaBridge.init(appContext)
        eglBase = EglBase.create()
        PeerConnectionFactory.initialize(
            PeerConnectionFactory.InitializationOptions.builder(appContext)
                .createInitializationOptions()
        )
        HavenNet.callRouter = { type, body -> receive(type, body) }
        TelecomCalls.register(appContext)   // self-managed phone account; harmless if the platform refuses
    }

    private val sdpReplay = SdpReplay()

    /**
     * Inbound call frame, called OFF main by HavenNet. Opening + verifying it is an engine call
     * that waits on the engine lock — on main that parked the UI behind any background ingest or
     * state export for as long as it ran. So it opens HERE, and only the verified plaintext hops to
     * the call thread, where all of CallManager's signaling state lives. Each caller suspends until
     * that thread has handled its frame, so frames from one lane keep their arrival order.
     */
    private suspend fun receive(type: Int, sealedBody: ByteArray) {
        val body = openCallFrame(type, sealedBody)
        // Only a frame that OPENED is remembered: a forged copy must not shadow the real one.
        if (body != null && !sdpReplay.firstTime(type, sealedBody)) {
            Log.i(TAG, "call frame type=$type already applied (a late copy by another route) — ignored")
            return
        }
        kotlinx.coroutines.withContext(callDispatcher) { handle(type, body) }
    }

    /**
     * Outbound signaling leaves main the same way: sealing is an engine call, and the transport fans
     * the frame out through the engine's device roster. ONE serial lane, so frames reach the wire in
     * the order the signaling state machine produced them (an offer before its ICE candidates).
     */
    private val sendLane = java.util.concurrent.Executors.newSingleThreadExecutor { r ->
        Thread(r, "haven-call-send").apply { isDaemon = true }
    }

    private fun ensureFactory(): PeerConnectionFactory =
        factory ?: PeerConnectionFactory.builder()
            // HW H.264 High + VP8/VP9/AV1 (software fallback built in). If the HW H.264 encoder
            // refuses to initialise, libwebrtc switches the sender to the next negotiated codec.
            // The wrapper only LOGS which encoder each sender got, for field diagnosis.
            .setVideoEncoderFactory(LoggingEncoderFactory(
                DefaultVideoEncoderFactory(eglBase.eglBaseContext, true, true)))
            .setVideoDecoderFactory(DefaultVideoDecoderFactory(eglBase.eglBaseContext))
            // Echo on speaker: the default audio module trusts each phone's built-in (hardware) echo
            // canceller, and on many Android devices that one is weak or absent on the loudspeaker,
            // so the far end hears itself. Force libwebrtc's own AEC3 + noise suppression instead —
            // the same canceller the iOS side runs — and keep the VOICE_COMMUNICATION source so the
            // platform does not also double-process the signal.
            .setAudioDeviceModule(
                org.webrtc.audio.JavaAudioDeviceModule.builder(appContext)
                    .setUseHardwareAcousticEchoCanceler(false)
                    .setUseHardwareNoiseSuppressor(false)
                    .setAudioSource(android.media.MediaRecorder.AudioSource.VOICE_COMMUNICATION)
                    .createAudioDeviceModule())
            .createPeerConnectionFactory().also { factory = it }

    // ---- Sealed + signed call signaling (audit R1) ----

    /** Seal + sign a call frame to [to] before handing it to the transport. The SDP/ICE/control body
     *  is encrypted to the recipient (so a relay on the frame-9 forward path can't read candidate IPs
     *  or rewrite the DTLS-SRTP fingerprint) and carries our Ed25519 signature (so the recipient
     *  proves the sender). No plaintext fallback: if sealing fails we send NOTHING, so a relay can't
     *  force a downgrade to the old spoofable form. Mirrors iOS `FeedStore.sendCallFrame`. */
    private fun send(type: Int, body: ByteArray, to: String) {
        sendLane.execute { runCatching { sendNow(type, body, to) }.onFailure { Log.w(TAG, "call frame type=$type send failed", it) } }
    }

    private fun sendNow(type: Int, body: ByteArray, to: String) {
        // seal_media can only seal to a recipient it can RESOLVE to a bundle: our own account, a circle
        // member, or a known device bundle. If none match it throws and this drops the frame silently —
        // nothing is transmitted and nothing is recorded. For an ACCEPT that is indistinguishable from
        // the network eating it: the callee has already flipped itself in-call, so it looks connected
        // while the caller waits out the full invite timer. Say so. iOS parity.
        //
        // ONE SEAL PER DEVICE. A frame sealed to the callee's ACCOUNT key opens only on a device that
        // holds that key — a linked device that never received the seed (every browser, and any
        // device linked the seedless way) got the frame and could not open it, so it never rang.
        // Each device the account's signed roster names gets its own copy, sealed to that device's
        // key and addressed to its id; an account with no known devices, and any device whose key
        // is not known yet, keeps the account-sealed frame. Desktop/iOS parity.
        val seal = { hex: String -> runCatching { HavenNet.engine.sealCallFrame(hex, type.toUByte(), body) }.getOrNull()?.takeIf { it.isNotEmpty() } }
        val accountSealed = seal(to)
        val known = runCatching { HavenNet.engine.deviceNodeIdsFor(to) }.getOrDefault(emptyList())
        var sent = 0
        for (dest in known.ifEmpty { listOf(to) }) {
            val sealed = (if (dest.equals(to, ignoreCase = true)) null else seal(dest)) ?: accountSealed ?: continue
            HavenNet.sendCallFrame(type, sealed, dest)
            sent++
        }
        if (sent == 0) {
            Log.i(TAG, "call frame type=$type NOT SENT to ${to.take(8)} — seal failed " +
                "(recipient unresolvable: ${known.size} known device id(s))")
        }
    }

    /** Seal + send a NON-call frame that must be as unforgeable as a call frame — today the media
     *  frames 31/32 (HavenNet). They aren't call signaling, but "re-upload this blob" and "your media
     *  is back" are exactly as abusable as an invite if they can be forged, so they borrow this path
     *  rather than growing a second, subtly-different sealing implementation. */
    fun sealedSend(type: Int, body: ByteArray, to: String) = send(type, body, to)

    /** [openCallFrame] for the same non-call frames — one verification implementation, so a guard
     *  fixed here is fixed for every sealed frame type. Returns the verified plaintext, or null. */
    fun openSealed(type: Int, sealedBody: ByteArray): ByteArray? = openCallFrame(type, sealedBody)

    // ---- Starting / joining ----

    private fun invitees(): List<String> = (roster - myHex).sorted()
    private fun rosterCsv(): String = roster.sorted().joinToString(",")

    /** Start (or join) a call with the given OTHER participant hexes. 1:1 = [partnerHex]. */
    /**
     * Start a call. Goes out through Telecom when it is available ([TelecomCalls.place]) so the system
     * and the car know about it; the engine then dials from the connection callback. Anything Telecom
     * can't or won't do (unregistered, refused, a live call to add people to) dials directly.
     */
    fun startCall(others: List<String>, name: String, session: String? = null) = onCall {
        if (!TelecomCalls.place(others, name, session)) startCallOnCall(others, name, session)
    }

    /** The engine's own dial path — what Telecom's connection callback (and the fallback) invoke. */
    fun startCallDirect(others: List<String>, name: String, session: String? = null) = onCall { startCallOnCall(others, name, session) }

    private fun startCallOnCall(others: List<String>, name: String, session: String?) {
        // Direct build, free tier: at most 3 people (counting me) in a call I start. Local check; nothing is sent.
        if (!inCall.value && !ringing.value && !connecting.value && !Entitlement.callSizeAllowed(others.toSet().size + 1)) {
            Log.i(TAG, "startCall refused — free tier call size"); callSizeRefused.value = true; return
        }
        if (inCall.value || ringing.value || connecting.value) {
            // Already in a call → treat as adding people.
            others.forEach { roster.add(it) }
            refreshParticipants(); return
        }
        // Claim the mic under a typed foreground service BEFORE capture starts, so switching apps
        // mid-call doesn't have Android silently cut it (one-way audio: they hear you, you hear them,
        // but nothing of yours reaches them).
        ConnectionService.startForCall(appContext)
        sessionId = session ?: "and-${myHex.take(8)}-${System.nanoTime()}"
        roster.clear(); roster.addAll(others); roster.add(myHex)
        peerName.value = name
        isCaller = true
        telecomLive = true
        connecting.value = true
        CallTones.startRingback()   // dial tone until the first peer connects (Apple CallTones parity)
        callHandler.removeCallbacks(ringTimeoutRunnable)
        callHandler.postDelayed(ringTimeoutRunnable, DIAL_TIMEOUT_MS)   // nobody answers → stop dialing and hang up
        uiHandler.post { com.blaineam.haven.ui.MusicPlayer.stop() }   // call audio owns the stage from the first dial
        refreshParticipants()
        // Frame 21 group invite to everyone.
        val frame = CallWire.groupInvite(myHex, sessionId, name, rosterCsv())
        invitees().forEach { send(CallWire.GROUP_INVITE, frame, it) }
        // Wake each callee that isn't running Haven (VoIP push on iOS, FCM on Android) — the frame above only
        // rings one that is already polling.
        invitees().forEach { HavenNet.pushCallInvite(it, name, myHex) }
        startMesh()
    }

    /** Add people to the IN-PROGRESS call: invite the newcomers and re-broadcast the updated roster so
     *  everyone (old + new) meshes together. No-op for anyone already in or not in a call. */
    fun addToCall(hexes: List<String>) = onCall { addToCallOnCall(hexes) }

    private fun addToCallOnCall(hexes: List<String>) {
        if (!(inCall.value || connecting.value)) return
        val fresh = hexes.filter { it != myHex && !roster.contains(it) }
        if (fresh.isEmpty()) return
        if (!Entitlement.callSizeAllowed(roster.size + fresh.size)) { callSizeRefused.value = true; return }
        roster.addAll(fresh)
        refreshParticipants()
        // Frame 21 with the NEW roster — to the newcomers (so they ring/join) AND existing members (so
        // they learn the newcomer and open a peer to them; handleGroupInvite fills the mesh in).
        val frame = CallWire.groupInvite(myHex, sessionId, peerName.value, rosterCsv())
        invitees().forEach { send(CallWire.GROUP_INVITE, frame, it) }
        fresh.forEach { HavenNet.pushCallInvite(it, peerName.value, myHex) }
        if (mediaStarted) fresh.forEach { connectPeerIfNeeded(it) }
    }

    /** Contacts still addable to the current call (not already in it, not blocked). Called from the
     *  UI, so it reads the [participants] SNAPSHOT — `roster` belongs to the call thread. */
    fun addableContacts(): List<Contact> {
        val inCall = participants.toSet()
        return HavenNet.contacts.filter { it.idHex != myHex && it.idHex !in inCall && !HavenNet.blocked.contains(it.idHex) }
    }

    /**
     * Answer the ringing call.
     *
     * ANSWERING A CALL THAT IS NOT THERE IS NOT AN ANSWER. This picked up unconditionally, so a
     * stale answer — a notification tapped after the caller gave up, or a ring a replayed frame had
     * already torn down — left the device `in_call` with an EMPTY session: `invitees()` is empty so
     * no ACCEPT frame goes anywhere, the caller never connects, and only the local hangup button
     * clears the state. It is the same "no session means no negotiation" hole [validSession] closes
     * on the receive side, reached from the UI instead of the wire, and it made the QA matrix report
     * a green accept for a call that had never rung. The already-answered guard is iOS
     * `reallyAccept` parity (CallKit echoes the answer back).
     */
    fun accept() = onCall { acceptOnCall() }

    private fun acceptOnCall() {
        if (inCall.value) { Log.i(TAG, "accept ignored — already in the call"); return }
        if (ringing.value && !Entitlement.callSizeAllowed(maxOf(roster.size, 1))) { callSizeRefused.value = true; hangup(); return }
        if (sessionId.isEmpty() || !ringing.value) {
            Log.i(TAG, "accept ignored — nothing ringing (session=${sessionId.take(8)} ringing=${ringing.value})")
            return
        }
        runCatching { Notifications.clearIncomingCall(appContext) }
        callHandler.removeCallbacks(ringTimeoutRunnable)
        ringing.value = false
        inCall.value = true; CallTones.stop()
        TelecomCalls.onEngineActive()
        ConnectionService.startForCall(appContext)   // same mic claim as the outbound path
        notifyOwnDevicesHandled()   // stop my OTHER devices ringing before they can join and take the audio
        invitees().forEach { send(CallWire.ACCEPT, CallWire.accept(myHex, sessionId), it) }
        startMesh()
        invitees().forEach { connectPeerIfNeeded(it) }
    }

    fun decline() = hangup()

    /**
     * Tell my OTHER devices this ringing call was handled here (answered or declined), so they stop
     * ringing and never join.
     *
     * Every device of mine rings — that part is right. Nothing told the losers to stand down, so the
     * one I didn't answer on kept its session live, completed signalling when the offer arrived, and
     * joined the mesh: "I answered on my phone and my Mac took the audio", then the reverse when I
     * touched the Mac. Two devices in one call also explains one of them sounding choppy — they were
     * competing, not degraded.
     *
     * Sealed PER DEVICE rather than to my account, so a seedless device (which holds no account key)
     * can open it too. iOS CallManager.notifyOwnDevicesHandled parity.
     */
    private fun notifyOwnDevicesHandled(ended: Boolean = false) {
        if (sessionId.isEmpty()) return
        val sid = sessionId
        val frame = CallWire.handledElsewhere(myHex, sid)
        val type = if (ended) CallWire.ENDED_ELSEWHERE else CallWire.HANDLED_ELSEWHERE
        // Resolving my other devices reads the engine roster — on the send lane, not main.
        sendLane.execute {
            val others = runCatching { HavenNet.myOtherDeviceHexes() }.getOrDefault(emptyList())
            if (others.isEmpty()) return@execute
            Log.i(TAG, "call ${sid.take(8)} handled here — standing down ${others.size} other device(s) of mine")
            others.forEach { runCatching { sendNow(type, frame, it) } }
        }
    }

    /**
     * Another of MY devices answered or declined this call: stop ringing and tear down.
     *
     * Deliberately narrow. It only silences a call this device is still RINGING — never one already
     * answered here ([inCall]), so a late-arriving frame can't hang up a conversation in progress —
     * and only when the sender is my own account, which the frame's signature proves in
     * [openCallFrame] before dispatch. iOS CallManager.handleHandledElsewhere parity.
     */
    private fun handleHandledElsewhere(body: ByteArray) {
        val a = CallWire.parseAccept(body) ?: return
        if (a.from != myHex) return   // only MY account may silence my ring
        if (!ringing.value || inCall.value || a.sessionId != sessionId) {
            Log.i(TAG, "handled-elsewhere for ${a.sessionId.take(8)} ignored " +
                "(ringing=${ringing.value} inCall=${inCall.value} mine=${sessionId.take(8)})")
            return
        }
        Log.i(TAG, "call ${a.sessionId.take(8)} was handled on another of my devices — standing down")
        endedSessions[a.sessionId] = System.currentTimeMillis()   // a retransmitted invite must not re-ring us
        teardown()
    }

    /**
     * My account ENDED this session on another device: tear down whatever state we are in — ringing
     * OR already answered.
     *
     * [handleHandledElsewhere] deliberately ignores a device that has already answered, so that a
     * late frame cannot kill a live conversation. That guard also meant an established call ended on
     * one device left my OTHER devices sitting in a dead call with no way out. This frame is the
     * explicit end, and is narrowly guarded the same way: my own account only, matching session only.
     * iOS CallManager.handleEndedElsewhere parity.
     */
    private fun handleEndedElsewhere(body: ByteArray) {
        val a = CallWire.parseAccept(body) ?: return
        if (a.from != myHex) return                      // only MY account may end my call
        // Match the live session — or an EMPTY one. in_call with no session id is an inconsistent
        // state by construction (the zombie above); when my own account says a session ended and
        // this device cannot even name the session it is in, tearing down is the only sane answer.
        if (a.sessionId != sessionId && sessionId.isNotEmpty()) return
        Log.i(TAG, "call ${a.sessionId.take(8)} ended on another of my devices — tearing down")
        endedSessions[a.sessionId] = System.currentTimeMillis()
        teardown()
    }

    fun hangup() = onCall { hangupOnCall() }

    private fun hangupOnCall() {
        endReason = if (ringing.value && !isCaller) TelecomPolicy.End.REJECTED else TelecomPolicy.End.LOCAL
        // Declining counts as handling it: silence my other devices too, or they keep ringing after I
        // have dismissed the call here.
        // Stand down my OTHER devices on any end, not just a decline. The hangup below goes to
        // invitees() — the roster minus my own account — so nothing ever told my other devices an
        // ESTABLISHED call had ended, and they sat in it indefinitely. Observed on a QA fleet: iOS
        // and the Mac stub hung up while Android and desktop did not. The receiving side stays
        // narrow (it only silences a device still RINGING), so this cannot tear down a conversation
        // someone is actively having elsewhere. iOS CallManager.reallyEnd parity.
        notifyOwnDevicesHandled(ended = true)
        // The hangup is one fire-and-forget UDP frame; a single drop makes the far side wait out the
        // ICE timeout (~seconds) instead of ending promptly. Send it a few times — it's idempotent on
        // receipt. Capture targets before teardown clears the roster.
        val targets = invitees().toList()
        val h = callHandler
        repeat(3) { i ->
            val sid = sessionId
            h.postDelayed({ targets.forEach { send(CallWire.HANGUP, CallWire.hangup(myHex, sid), it) } }, 90L * i)
        }
        teardown()
    }

    // ---- Inbound signaling (opened off main by [receive], handled on the call thread) ----

    /** Open + verify a sealed+signed call frame (audit R1) BEFORE any signaling logic sees it: reject
     *  anything we can't decrypt or whose Ed25519 signature doesn't verify against the carried sender
     *  bundle for this recipient + frame type (a relay-forged, relay-rewritten, or replayed-as-another-
     *  type frame all fail), and reject one whose proven sender doesn't match the self-declared `from`
     *  the sub-handlers key on. Runs identically for direct and frame-9-relayed frames — authentication
     *  is the signature, not the transport id. Returns the verified PLAINTEXT body, or null to drop. */
    private fun openCallFrame(type: Int, sealedBody: ByteArray): ByteArray? {
        val opened = runCatching { HavenNet.engine.openCallFrame(type.toUByte(), sealedBody) }.getOrNull() ?: return null
        val verified = opened.senderHex.lowercase()
        val plaintext = opened.data
        if (verified.length != 64 || plaintext.size < 64) return null
        val declared = runCatching { String(plaintext.copyOfRange(0, 64), Charsets.UTF_8) }.getOrNull()?.lowercase() ?: ""
        // Seed-drop S4 (D9): a seedless sender signs call frames with its DEVICE key, so the proven
        // signer is the device hex while the plaintext `from` names the ACCOUNT (what contacts key on).
        // Accept iff the verified device resolves to the declared account; legacy account-signed frames
        // keep verified == declared. Either way the sub-handlers still see the account hex as `from`.
        if (declared != verified) {
            val acct = runCatching { HavenNet.engine.accountForDevice(verified) }.getOrNull()?.lowercase()
            if (acct == null || acct != declared) return null
        }
        if (HavenNet.blocked.contains(declared)) return null
        return plaintext
    }

    private fun handle(type: Int, opened: ByteArray?) {
        val body = opened ?: run {
            // A frame that arrives and CANNOT BE OPENED is invisible otherwise — it looks identical
            // to one that never arrived, which is precisely the ambiguity that made the stuck-call
            // bug unreadable from the outside.
            qaNoteCallEvent("recv-unopenable:$type")
            return
        }
        qaNoteCallEvent("recv:$type")
        when (type) {
            CallWire.GROUP_INVITE -> handleGroupInvite(body)
            CallWire.INVITE -> CallWire.parseInviteName(body)?.let { (from, name) ->
                if (!knownContact(from)) return@let
                // GLARE: we are ringing THEM while they are ringing US. Both sides used to swallow
                // the other's invite here ("already active → just merge the roster"), so two people
                // who called each other at the same moment both sat listening to ringback and NEITHER
                // call ever connected. They obviously both want this call — so connect it.
                //
                // Both devices run this identical logic, so they must agree without another round
                // trip: the session id is derived from the two hexes in sorted order, and the lower
                // hex takes the caller role for negotiation politeness. Each side also sends an
                // ACCEPT, which drives the other's normal accept path if it gets there first.
                // iOS parity (CallManager.handleInvite).
                if (isCaller && !inCall.value && roster.contains(from)) {
                    val a = myHex.lowercase()
                    val b = from.lowercase()
                    sessionId = "glare:" + minOf(a, b) + "-" + maxOf(a, b)
                    isCaller = a < b
                    callHandler.removeCallbacks(ringTimeoutRunnable)
                    ringing.value = false
                    connecting.value = false
                    inCall.value = true; CallTones.stop()
                    TelecomCalls.onEngineActive()
                    Log.i(TAG, "glare with ${from.take(8)} — both dialing, adopting shared session ${sessionId.take(20)}")
                    send(CallWire.ACCEPT, CallWire.accept(myHex, sessionId), from)
                    startMesh()
                    connectPeerIfNeeded(from)
                    return@let
                }
                // Already in a call → the sender is joining, not ringing us afresh (iOS parity).
                if (inCall.value || ringing.value || connecting.value) {
                    if (roster.add(from)) refreshParticipants()
                    return@let
                }
                incoming(from, name, "legacy:$from", setOf(from, myHex))
            }
            CallWire.ACCEPT -> handleAccept(body)
            CallWire.HANGUP -> handleHangup(body)
            CallWire.HANDLED_ELSEWHERE -> handleHandledElsewhere(body)
            CallWire.ENDED_ELSEWHERE -> handleEndedElsewhere(body)
            CallWire.CAMERA -> handleCameraState(body)
            CallWire.OFFER -> handleOffer(body)
            CallWire.ANSWER -> handleAnswer(body)
            CallWire.ICE -> handleIce(body)
        }
    }

    private fun handleGroupInvite(body: ByteArray) {
        // Every rejection here says WHY. Invites were arriving and vanishing — 52 of them ingested
        // from the relay with no ring and no line explaining it — because four of the five ways out
        // of this function were silent `return`s.
        val g = CallWire.parseGroupInvite(body)
        if (g == null) { Log.i(TAG, "invite DROPPED — unparseable (${body.size} B)"); return }
        if (!knownContact(g.from)) {
            Log.i(TAG, "invite DROPPED from ${g.from.take(8)} — not a known contact (F3); known=${HavenNet.contacts.size}")
            return
        }
        // Optional 4th field (newer senders): the invite's send time. A copy older than the
        // caller's entire dialing window is a replay — a relay hop or reconnect delivering it
        // long after the caller gave up. It must not ring (or resurrect a session's roster).
        val age = g.sentAt?.let { System.currentTimeMillis() / 1000 - it }
        if (age != null && age > INVITE_MAX_AGE_SECS) {
            Log.i(TAG, "dropping stale invite (age=${age}s session=${g.sessionId.take(12)})")
            return
        }
        val members = (g.roster + g.from + myHex).toSet()
        if (inCall.value || ringing.value || connecting.value) {
            Log.i(TAG, "invite from ${g.from.take(8)} session=${g.sessionId.take(12)} — busy " +
                "(inCall=${inCall.value} ringing=${ringing.value} connecting=${connecting.value} mine=${sessionId.take(12)})")
            if (sessionId == g.sessionId) {
                // The caller is STILL retransmitting → our once-sent ACCEPT may never have
                // landed. Re-send it; the caller's retry loop is frame 11's retry channel
                // (Apple parity — replaces inferring "answered" from media).
                if (inCall.value && !isCaller) resendAccept()
                val added = members - roster
                roster.addAll(members); refreshParticipants()
                if (mediaStarted) added.filter { it != myHex }.forEach { connectPeerIfNeeded(it) }
            }
            return
        }
        // A 1:1 call is titled by the CALLER. The sender's invite carries the thread title as THEY see it,
        // which for a 1:1 is the callee's own name — so ringing with it shows "you" on the lock screen and the
        // car (Apple CallManager parity: members <= 2 → the caller's display name; only a group keeps its title).
        val title = if (members.size <= 2) HavenNet.displayName(g.from.take(8)) else g.groupName
        incoming(g.from, title, g.sessionId, members)
    }

    private fun incoming(from: String, name: String, session: String, members: Set<String>) {
        if (recentlyEnded(session)) {
            Log.i(TAG, "invite DROPPED session=${session.take(12)} — tombstoned (we already left it)")
            return
        }
        Log.i(TAG, "INCOMING call from ${from.take(8)} session=${session.take(12)} — ringing + notifying")
        sessionId = session
        roster.clear(); roster.addAll(members)
        peerName.value = name
        isCaller = false
        telecomLive = true
        ringing.value = true
        acquireCallWakeLock()
        startRingTimeout()
        // Ring the PHONE, not just the app. Without this the call existed only inside a screen the
        // callee had to already be looking at — the process knew, and said nothing.
        runCatching { Notifications.showIncomingCall(appContext, name) }
        TelecomCalls.reportIncoming()   // let the system / car know too; the notification above stays the UI
        uiHandler.post { com.blaineam.haven.ui.MusicPlayer.stop() }   // stop the song preview before the ring
        refreshParticipants()
    }

    /** Arm the callee-side bounded ring. Cleared by accept and by teardown (decline, hangup, end). */
    private fun startRingTimeout() {
        callHandler.removeCallbacks(ringTimeoutRunnable)
        callHandler.postDelayed(ringTimeoutRunnable, RING_TIMEOUT_MS)
    }

    /** Nobody answered and no hangup ever arrived — stop ringing and record a missed call. */
    private fun ringTimedOut() {
        if (inCall.value) return
        if (isCaller && connecting.value) {
            // Caller side: nobody picked up. Hang up properly so the callee's late ring is cancelled too.
            Log.i(TAG, "dial timeout after ${DIAL_TIMEOUT_MS / 1000}s — no answer, hanging up (session=${sessionId.take(12)})")
            hangupOnCall()
            return
        }
        if (!ringing.value) return
        Log.i(TAG, "ring timeout after ${RING_TIMEOUT_MS / 1000}s — ending as missed (session=${sessionId.take(12)})")
        val who = peerName.value
        endReason = TelecomPolicy.End.MISSED
        teardown()
        runCatching {
            Notifications.notify(appContext, "Missed call", if (who.isEmpty()) "You missed a call" else "You missed a call from $who")
        }
    }

    /** Did a session end here recently enough that a fresh invite for it must be ignored? */
    private fun recentlyEnded(sid: String): Boolean {
        val endedAt = endedSessions[sid] ?: return false
        return System.currentTimeMillis() - endedAt < ENDED_TOMBSTONE_MS
    }

    /** Re-send frame 11 for the live session — the caller's invite retransmits call this until
     *  one ACCEPT actually lands (they stop retransmitting then). */
    private fun resendAccept() {
        invitees().forEach { send(CallWire.ACCEPT, CallWire.accept(myHex, sessionId), it) }
    }

    private fun handleAccept(body: ByteArray) {
        val a = CallWire.parseAccept(body) ?: return
        if (!validSession(a.sessionId) || !knownContact(a.from)) return   // only a contact accepts (F3)
        connecting.value = false; inCall.value = true; CallTones.stop()
        // The media may have connected while the callee was still ringing; the answer is what makes it "Connected".
        mediaConnected.value = lastIce.values.any {
            it == PeerConnection.IceConnectionState.CONNECTED || it == PeerConnection.IceConnectionState.COMPLETED
        }
        TelecomCalls.onEngineActive()
        if (roster.add(a.from)) refreshParticipants()
        startMesh()
        connectPeerIfNeeded(a.from)
    }

    /** Strictly later than the last one sent: two toggles in one millisecond are still ordered. */
    private fun nextCameraStamp(): Long {
        cameraStampSent = maxOf(System.currentTimeMillis(), cameraStampSent + 1)
        return cameraStampSent
    }

    private fun handleCameraState(body: ByteArray) {
        val (from, on) = CallWire.parseCameraState(body) ?: return
        if (!roster.contains(from)) return   // only a participant
        // A frame older than one already applied is a late copy off the slower lane: dropped, so
        // "on" cannot overwrite the "off" that followed it. No stamp (an older sender) = apply.
        CallWire.cameraStamp(body)?.let { stamp ->
            if (stamp < (cameraStampSeen[from] ?: 0L)) return
            cameraStampSeen[from] = stamp
        }
        if (on) remoteCameraOff.remove(from) else if (!remoteCameraOff.contains(from)) remoteCameraOff.add(from)
    }

    private fun handleHangup(body: ByteArray) {
        val from = CallWire.parseHangup(body) ?: return
        // Gate on the session, like every other signal handler. A retransmitted or late-relayed BYE
        // from an EARLIER call used to tear down whichever call was live when it landed — an
        // outgoing call whose screen appears and vanishes, or a connected call that hangs itself up
        // for no visible reason. Frames from older builds carry no session id; those still apply, so
        // this only ever tightens behaviour.
        //
        // Read the session with the ACCEPT-shaped parser, which is the shape frame 12 actually has.
        // Reading it with parseSignal looked identical and gated NOTHING — see
        // [CallWire.hangupAppliesTo], which owns this decision so a unit test can hold it.
        if (!CallWire.hangupAppliesTo(body, sessionId)) {
            val sid = CallWire.parseAccept(body)?.sessionId ?: ""
            Log.i(TAG, "HANGUP IGNORED from ${from.take(8)} for session ${sid.take(8)} — ours is ${sessionId.take(8)} (stale/replayed)")
            return
        }
        // Said out loud: a call that ends for no visible reason is otherwise indistinguishable,
        // in the log, from one this device ended itself.
        Log.i(TAG, "HANGUP from ${from.take(8)} for session ${sessionId.take(12)} — dropping them")
        dropPeer(from)
        if ((roster - myHex).isEmpty()) {
            // Hung up before we answered = a missed call; after = the far end ending it.
            endReason = if (ringing.value && !isCaller) TelecomPolicy.End.MISSED else TelecomPolicy.End.REMOTE
            teardown()
        }
    }

    private fun handleOffer(body: ByteArray) {
        val s = CallWire.parseSignal(body, sessionId) ?: return
        if (!validSession(s.sessionId) || s.from !in roster) return   // only a participant negotiates (F3)
        if (!mediaStarted) startMesh()
        val sdp = CallSignal.decodeSdp(s.json) ?: return
        CallSignal.hairpinHalf(s.json)?.let { peerHairpinHalves.putIfAbsent(s.from, it) }
        peerFor(s.from).onRemoteOffer(sdp.sdp)
    }

    private fun handleAnswer(body: ByteArray) {
        val s = CallWire.parseSignal(body, sessionId) ?: return
        if (!validSession(s.sessionId) || s.from !in roster) return
        val sdp = CallSignal.decodeSdp(s.json) ?: return
        CallSignal.hairpinHalf(s.json)?.let { peerHairpinHalves.putIfAbsent(s.from, it) }
        peers[s.from]?.onRemoteAnswer(sdp.sdp)
    }

    private fun handleIce(body: ByteArray) {
        val s = CallWire.parseSignal(body, sessionId) ?: return
        if (!validSession(s.sessionId) || s.from !in roster) return
        val c = CallSignal.decodeCandidate(s.json) ?: return
        peerFor(s.from).addRemoteCandidate(c.candidate, c.mLineIndex, c.mid)
    }

    // NO SESSION MEANS NO NEGOTIATION. The old `|| sessionId.isEmpty()` clause accepted any media
    // signal while this device was in no call at all — so one late OFFER/ANSWER from a still-active
    // peer rebuilt a mesh (`startMesh` → in_call=true) with sessionId still "", and from that state
    // the teardown frame is rejected forever (`sid != ""`). Observed exactly: a leg stuck with
    // {in_call:true, session:"", last_event:recv:ANSWER} that no hangup could reach. Out-of-order
    // signals arriving before the invite are retransmitted and re-polled; dropping them here costs a
    // retry, not the call.
    private fun validSession(sid: String) = sessionId.isNotEmpty() && sid == sessionId

    /// Call frames are sealed + SIGNATURE-verified before dispatch (audit R1), so `hex` here is the
    /// cryptographically-PROVEN sender, not a self-asserted one. This gate applies AUTHORIZATION on
    /// top of that: a stranger who can sign as themselves still can't ring you, inject participants,
    /// or negotiate a call unless they're a known contact (audit F3, iOS parity).
    private fun knownContact(hex: String): Boolean = HavenNet.contacts.any { it.idHex == hex }

    // ---- Media + mesh ----

    private fun startMesh() {
        acquireCallWakeLock()   // outgoing calls never pass through `incoming`, so claim it here too
        if (mediaStarted) return
        mediaStarted = true
        connecting.value = connecting.value && !inCall.value
        // The relay's TURN credentials are time-limited: refresh them (briefly) before any peer is built, so
        // ICE never starts with a pair that is about to lapse or already has. Runs on the call thread.
        if (HavenNet.turnCredentialsNeedRefresh()) {
            runCatching { kotlinx.coroutines.runBlocking { HavenNet.refreshTurnCredentials() } }
        }
        val f = ensureFactory()
        // Audio. Put the audio system into in-communication mode and route to the loudspeaker by
        // default (so a video call is hands-free); the speaker toggle flips it to the earpiece.
        // Without MODE_IN_COMMUNICATION + speaker, ICE can show Connected while playout is silent
        // or stuck on the earpiece at near-zero volume (iOS parity "connected but no audio").
        runCatching {
            // Mode FIRST: on API 31+ a communication-device selection only sticks once the audio
            // system is in communication mode, so routing before this line is silently dropped.
            audioManager().mode = android.media.AudioManager.MODE_IN_COMMUNICATION
            // An attached car / headset / Bluetooth output is the user's choice — don't pin the
            // loudspeaker over it (and follow it if it connects or leaves mid-call).
            decideDefaultSpeaker()
            watchOutputDevices()
            // One routing path for start, toggle and re-assert. This used to be its own copy of the
            // speakerphone write, which is exactly how a start and a toggle come to disagree about
            // what "speaker on" means on a device where only one of the two paths was updated.
            applySpeaker()
            TelecomCalls.mirrorSpeaker(speakerOn.value)
            // Re-assert after a beat — some devices ignore the first speakerphone flip at start.
            callHandler.postDelayed({
                if (mediaStarted) applySpeaker()
            }, 400)
        }
        val audioSource = f.createAudioSource(MediaConstraints().apply {
            // Prefer hardware AEC/NS when available (same intent as iOS googEchoCancellation*).
            optional.add(MediaConstraints.KeyValuePair("googEchoCancellation", "true"))
            optional.add(MediaConstraints.KeyValuePair("googAutoGainControl", "true"))
            optional.add(MediaConstraints.KeyValuePair("googNoiseSuppression", "true"))
        })
        audioTrack = f.createAudioTrack("haven-audio", audioSource).apply { setEnabled(micOn.value) }
        // Video (front camera).
        startCamera(f)
        // Open the hairpin sockets NOW, alongside ICE, rather than at the moment ICE gives up. The
        // WebSocket handshake plus the relay's pairing round-trip is dead time on top of ICE's own
        // ~30s failure timeout, and a call that only starts negotiating its fallback after that has
        // already lost the user. Pairing is idle until CallMediaBridge actually pushes frames.
        // Apple parity (startMesh → CallHairpin.openForRoster).
        runCatching { CallHairpin.openForRoster(appContext, sessionId, myHex, invitees()) }
        // Dial everyone we already know (callee dials too, glare rule prevents double offers).
        invitees().forEach { connectPeerIfNeeded(it) }
        startSpeakerDetection()
    }

    /**
     * Bring the camera up and publish the track — ALWAYS, even for a call that starts audio-only.
     *
     * The track is created and then disabled, rather than not created at all, because a track added
     * after the peer connections exist needs a full renegotiation round trip; an existing-but-
     * disabled track flips on instantly with [toggleCamera]. That is also what makes "start audio,
     * turn the camera on later" work at all.
     *
     * Every failure path here says WHY. The three `?: return`s used to be silent — `onFailure` never
     * sees them, because returning early is not throwing — so a device that enumerated no camera
     * left `localVideo` null, and the camera button then did nothing forever with not one line
     * logged to explain it.
     */
    /** CPU wake lock held for the lifetime of a call. */
    private var callWakeLock: android.os.PowerManager.WakeLock? = null

    /**
     * Keep the CPU running for the duration of a call.
     *
     * The foreground service keeps the PROCESS alive, but it does not stop the device suspending
     * when the screen goes off — and a suspended CPU stops encoding and shipping audio, so the call
     * goes silent (or drops on the far side's silence timer) the moment the phone is pocketed or the
     * display times out. A partial wake lock is the narrow fix: CPU only, no screen, released the
     * instant the call ends. Bounded by a generous timeout so a leaked lock can never outlive a call
     * and quietly drain the battery.
     */
    private fun acquireCallWakeLock() {
        if (callWakeLock?.isHeld == true) return
        runCatching {
            val pm = appContext.getSystemService(android.content.Context.POWER_SERVICE) as android.os.PowerManager
            val wl = pm.newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "haven:call")
            wl.setReferenceCounted(false)
            wl.acquire(4 * 60 * 60 * 1000L)   // hard ceiling; teardown releases far sooner
            callWakeLock = wl
            Log.i(TAG, "call wake lock acquired — CPU stays up while the screen may sleep")
        }.onFailure { Log.w(TAG, "call wake lock failed", it) }
    }

    private fun releaseCallWakeLock() {
        runCatching { callWakeLock?.takeIf { it.isHeld }?.release() }
        callWakeLock = null
    }

    private fun startCamera(f: PeerConnectionFactory) {
        runCatching {
            val enumerator = Camera2Enumerator(appContext)
            val names = enumerator.deviceNames
            if (names.isEmpty()) { Log.w(TAG, "camera: Camera2Enumerator found NO devices — video cannot be enabled"); return }
            val front = names.firstOrNull { enumerator.isFrontFacing(it) } ?: names.first()
            val cap = enumerator.createCapturer(front, null)
            if (cap == null) { Log.w(TAG, "camera: createCapturer returned null for '$front' (${names.size} device(s) seen)"); return }
            capturer = cap
            val src = f.createVideoSource(false); videoSource = src
            surfaceHelper = SurfaceTextureHelper.create("CaptureThread", eglBase.eglBaseContext)
            cap.initialize(surfaceHelper, appContext, src.capturerObserver)
            localVideo = f.createVideoTrack("haven-video", src).apply { setEnabled(cameraOn.value) }
            // Publish the TRACK unconditionally (fixed m-lines, see the call site) but only open the
            // CAMERA when it is actually wanted. Starting capture here regardless meant every audio
            // call held the camera open for its whole duration — privacy indicator lit, battery
            // burning, for a camera nobody had switched on.
            if (cameraOn.value) startCapture(cap)
            Log.i(TAG, "camera: track published on '$front' (enabled=${cameraOn.value}, capturing=${cameraOn.value})")
        }.onFailure { Log.w(TAG, "camera start failed", it) }
    }

    private fun connectPeerIfNeeded(peer: String): WebRTCPeer {
        val conn = peerFor(peer)
        // Tell them the camera state UP FRONT. The video track is published from the start (so the
        // m-line never changes mid-call) but starts DISABLED — and a disabled WebRTC track does not
        // stop sending, it sends BLACK FRAMES. Without this the far end renders a black rectangle
        // and reasonably concludes the video is broken, when the camera is simply off. Peers that
        // know show the avatar instead. Only the toggle announced this before, so the state every
        // call actually STARTS in was the one never sent.
        runCatching {
            send(CallWire.CAMERA, CallWire.cameraState(myHex, sessionId, cameraOn.value, nextCameraStamp()), peer)
        }
        if (myHex < peer && mediaStarted) conn.makeOffer()   // smaller hex offers
        return conn
    }

    private fun peerFor(peer: String): WebRTCPeer = peers.getOrPut(peer) {
        WebRTCPeer(
            peerHex = peer,
            factory = ensureFactory(),
            iceServers = iceServers(),
            localAudio = audioTrack,
            localVideo = localVideo,
            onLocalSdp = { type, sdp ->
                val t = if (type == "offer") CallWire.OFFER else CallWire.ANSWER
                send(t, CallWire.signal(myHex, sessionId, CallSignal.encodeSdp(type, sdp, hairpinHalves.getOrPut(peer) { HairpinSeal.randomHalf() })), peer)
            },
            onLocalIce = { cand, m, mid ->
                send(CallWire.ICE, CallWire.signal(myHex, sessionId, CallSignal.encodeCandidate(cand, m, mid)), peer)
            },
            onRemoteVideo = { track -> remoteVideo[peer] = track },
            onRemoteScreen = { track -> remoteScreen[peer] = track },
            onRemoteScreenEnded = { remoteScreen[peer] = null },
            onIceState = { s -> onPeerIceState(peer, s) },
            // Apple parity (CallManager.swift `c.polite = myHex > peer`): the larger hex yields.
            polite = myHex > peer,
        ).also { conn ->
            scheduleHairpinRace(peer, conn)
            // Joined while I'm already sharing: the screen rides this peer's first negotiation
            // (no immediate offer — that would collide with the initial one).
            screenTrack?.let {
                Log.i(ScreenSharePolicy.LOG_TAG, "peer ${peer.take(8)} joined mid-share — attaching screen track")
                conn.addScreenTrack(it, renegotiate = false)
            }
        }
    }

    /**
     * ICE lifecycle for one peer — and, on FAILED, the hairpin relay.
     *
     * Nothing watched ICE state on Android before this: `onIceConnectionChange` logged and returned.
     * So when ICE could not pair (two hard NATs, no reachable TURN — the ordinary case on mobile
     * carriers) the call simply stayed in "connecting" forever, which is the field report about
     * calls to and from Android ringing, being accepted, and never connecting. Apple has relayed
     * media over `/webrtc/hairpin` for this exact case all along.
     */
    private fun onPeerIceState(peer: String, s: PeerConnection.IceConnectionState) {
        // Hop to the call thread before touching ANY call state. This callback arrives on WebRTC's
        // signalling thread, while `peers`, `roster` and `hairpinPeers` are plain unsynchronised
        // collections that the frame handler mutates from its own thread — every other entry point
        // in this file (handleAccept, handleHangup, the ring timeout) is call-thread-driven.
        // Racing a HashMap from two threads corrupts it, and the corruption surfaces far from here.
        callHandler.post { onPeerIceStateOnCall(peer, s) }
    }

    /** Race the relay against the direct path for [peer] (see [HairpinRace]). Call thread. */
    private fun scheduleHairpinRace(peer: String, conn: WebRTCPeer, check: Int = 1) {
        callHandler.postDelayed({
            when (HairpinRace.decide(
                peerAlive = peers[peer] === conn,
                relaying = hairpinPeers.contains(peer),
                ice = lastIce[peer],
                ringing = ringing.value,
                inCall = inCall.value,
            )) {
                HairpinRace.Verdict.RELAY -> {
                    Log.i(TAG, "direct media not up in ${HairpinRace.GRACE_MS}ms — racing hairpin for ${peer.take(8)}")
                    startHairpin(peer)
                }
                HairpinRace.Verdict.WAIT ->
                    if (check < HairpinRace.MAX_CHECKS) scheduleHairpinRace(peer, conn, check + 1)
                HairpinRace.Verdict.DONE -> Unit
            }
        }, HairpinRace.GRACE_MS)
    }

    private fun onPeerIceStateOnCall(peer: String, s: PeerConnection.IceConnectionState) {
        if (peers.containsKey(peer)) lastIce[peer] = s
        when (s) {
            PeerConnection.IceConnectionState.CONNECTED,
            PeerConnection.IceConnectionState.COMPLETED -> {
                // Transport event only. Early media must not answer a RINGING callee (the
                // inCall+ringing poison) and must not flip a CALLER before the peer accepted —
                // inCall moves on ACCEPT alone; lost accepts heal via re-accept-on-retransmit.
                if (ringing.value) return
                // A CALLER whose peer has not accepted yet: the iPhone's VoIP ring negotiates media early, so ICE
                // connects while it is still ringing. Clearing `connecting` here dismissed the call screen ~1 s
                // after dialing and left the ringback playing over nothing. Stay in the dialing state — the
                // ACCEPT (handleAccept) is what establishes the call and reads the ICE state it already has.
                if (!inCall.value) return
                mediaConnected.value = true   // media path is up (status: Connected + timer)
                connecting.value = false
                // ICE RECOVERED while we were relaying — drop back to WebRTC's own (better) path.
                // Leaving both running is two full media pipelines for one call, which is heat and
                // bandwidth for no gain. Apple parity.
                if (CallMediaBridge.isRelaying(peer)) {
                    CallMediaBridge.deactivate(peer)
                    hairpinPeers.remove(peer)
                    Log.i(TAG, "ice recovered ${peer.take(8)} — hairpin relay stopped")
                }
            }
            PeerConnection.IceConnectionState.FAILED -> startHairpin(peer)
            PeerConnection.IceConnectionState.CLOSED -> {
                dropPeer(peer)
                if ((roster - myHex).isEmpty()) teardown()
            }
            PeerConnection.IceConnectionState.DISCONNECTED -> {
                // A transient blip, OR the peer left and their fire-and-forget hangup never arrived.
                // Give it a grace period, then drop — but NEVER drop a peer whose media is riding the
                // hairpin: when the relay carries the call, ICE legitimately sits failed. That is the
                // whole reason we relayed. The relay's own inbound clock is the liveness signal.
                //
                // The check belongs to THIS connection and to a link that is STILL down. It used to
                // ask only "is there a peer by this name?", so (1) a blip that recovered inside the
                // grace was dropped anyway, six seconds after it had healed, and (2) a check left
                // over from a call that had since ended hung up the NEXT call with the same person
                // — call back within six seconds of a drop and the new call died. [DisconnectGrace].
                val conn = peers[peer]
                callHandler.postDelayed({
                    if (!DisconnectGrace.stillDown(sameConnection = conn != null && peers[peer] === conn, ice = lastIce[peer])) {
                        return@postDelayed
                    }
                    if (CallMediaBridge.isRelaying(peer)) {
                        val quiet = CallMediaBridge.silenceSecs(peer)
                        if (quiet != null && quiet > RELAY_SILENCE_DROP_SECS) {
                            Log.i(TAG, "relay silent ${quiet}s for ${peer.take(8)} — peer gone, ending")
                            dropPeer(peer)
                            if ((roster - myHex).isEmpty()) teardown()
                        }
                        return@postDelayed
                    }
                    dropPeer(peer)
                    if ((roster - myHex).isEmpty()) teardown()
                }, DisconnectGrace.GRACE_MS)
            }
            else -> Unit
        }
    }

    // ---- Active-speaker detection (Apple parity) ----

    private fun startSpeakerDetection() {
        if (speakerPolling) return
        speakerPolling = true
        callHandler.postDelayed(speakerRunnable, 1_000)
    }

    private fun stopSpeakerDetection() {
        speakerPolling = false
        callHandler.removeCallbacks(speakerRunnable)
        speakerStreak.clear()
        activeSpeaker.value = null
    }

    /**
     * One stats read per connection, then pick the loudest. 1 s, not faster: each poll walks a FULL
     * stats report per connection, and a highlight only needs about that much responsiveness.
     * A 1:1 call skips entirely — with one remote peer there is nothing to disambiguate, so the
     * highlight is not worth any stats traffic at all.
     */
    private fun pollAudioLevels() {
        val conns = peers.entries.toList()
        if (conns.size <= 1) {
            if (activeSpeaker.value != null) activeSpeaker.value = null
            speakerStreak.clear()
            return
        }
        var remaining = conns.size
        var bestPeer = ""
        var bestRemote = 0.0
        var myLevel = 0.0
        for ((hex, peer) in conns) {
            peer.audioLevels { inbound, outbound ->
                callHandler.post {
                    if (inbound > bestRemote) { bestRemote = inbound; bestPeer = hex }
                    if (outbound > myLevel) myLevel = outbound
                    remaining -= 1
                    if (remaining == 0) resolveActiveSpeaker(bestPeer, bestRemote, myLevel)
                }
            }
        }
    }

    /** Decide the active speaker, with a short debounce so a blip doesn't steal the highlight. */
    private fun resolveActiveSpeaker(bestPeer: String, bestRemote: Double, myLevel: Double) {
        val candidate: String? = when {
            myLevel >= SPEAKING_THRESHOLD && micOn.value && myLevel >= bestRemote -> ""
            bestRemote >= SPEAKING_THRESHOLD -> bestPeer
            else -> null
        }
        if (candidate == null) {
            speakerStreak.clear()
            if (activeSpeaker.value != null) activeSpeaker.value = null
            return
        }
        val streak = (speakerStreak[candidate] ?: 0) + 1
        speakerStreak.clear(); speakerStreak[candidate] = streak
        if (streak >= SPEAKER_DEBOUNCE && activeSpeaker.value != candidate) {
            activeSpeaker.value = candidate
        }
    }

    /** Bring the hairpin relay up for a peer whose ICE cannot pair. Idempotent. */
    private fun startHairpin(peer: String) {
        if (ringing.value) return   // never relay-activate an unanswered call (early-media poison)
        // Relayed media is sealed between the peers; a peer that sent no key (an older build) gets none.
        if (hairpinHalves[peer] == null || peerHairpinHalves[peer] == null) {
            Log.w(TAG, "no hairpin key for ${peer.take(8)} — not relaying unencrypted")
            return
        }
        if (!hairpinPeers.add(peer)) return
        Log.i(TAG, "ice failed ${peer.take(8)} — relaying media over /webrtc/hairpin")
        // The relay IS the media path now, so the call is CONNECTED. Without saying so the UI sits on
        // "connecting" while audio is already flowing, and the dialing tone keeps looping.
        connecting.value = false
        inCall.value = true; CallTones.stop(); mediaConnected.value = true
        TelecomCalls.onEngineActive()
        CallMediaBridge.activate(
            remote = peer,
            sessionId = sessionId,
            me = myHex,
            // While sharing, the relay carries the SCREEN (the thing the user chose to show).
            localVideoTrack = screenTrack ?: localVideo,
            eglBase = eglBase,
            factory = ensureFactory(),
            myHalf = hairpinHalves[peer],
            peerHalf = peerHairpinHalves[peer],
        )
    }

    /**
     * Hand the microphone between WebRTC's audio device and the hairpin bridge's own recorder. Two
     * capture clients conflict, so when the relay takes over audio (ICE failed) WebRTC's dead audio
     * path is silenced; restored if ICE recovers. Only ever reached on the failed path, so it cannot
     * disturb a working direct call. Apple parity (`setNativeAudioSuspendedForHairpin`).
     */
    fun setNativeAudioSuspendedForHairpin(suspended: Boolean) = onCall { setNativeAudioSuspendedForHairpinOnCall(suspended) }

    private fun setNativeAudioSuspendedForHairpinOnCall(suspended: Boolean) {
        nativeAudioSuspended = suspended
        applyNativeMic()
    }

    /**
     * The relay produced a decoded remote video track — publish it into the same map the call UI
     * renders, so relayed video appears with no view changes.
     */
    fun adoptHairpinRemoteVideo(peer: String, track: VideoTrack) {
        callHandler.post { remoteVideo[peer] = track }
    }

    fun dropHairpinRemoteVideo(peer: String) {
        callHandler.post { if (remoteVideo[peer]?.id()?.startsWith("hairpin-") == true) remoteVideo.remove(peer) }
    }

    /** When the current call last had at least one live peer. Drives [checkStuckCall]. */
    private var lastPeerSeenMs = 0L

    /**
     * A call with no peers is not a call. End it.
     *
     * Teardown normally arrives with a hangup — but a hangup is one fire-and-forget frame, and if it
     * is lost (or gated, or the far end dies) nothing else ever clears `inCall`. The state then
     * sticks FOREVER: every later invite takes the "already in a call, they must be joining" branch,
     * so the phone stops ringing altogether and no notification is raised. That is a call that
     * worked once and then silently made the device unreachable — far worse than a dropped call,
     * because nothing on screen says anything is wrong.
     *
     * 45s with zero peers is well beyond any legitimate reconnect (ICE gives up sooner, and the
     * hairpin's own silence drop is 20s), so this only ever fires on a call that is already dead.
     */
    /** Called from the 2s live-call lane. Main-thread hop: call state is main-only. */
    fun noticeStuckCall() = onCall { checkStuckCall() }

    private fun checkStuckCall() {
        if (!inCall.value) { lastPeerSeenMs = 0L; return }
        val now = System.currentTimeMillis()
        if (peers.isNotEmpty()) { lastPeerSeenMs = now; return }
        if (lastPeerSeenMs == 0L) { lastPeerSeenMs = now; return }
        if (now - lastPeerSeenMs < 45_000) return
        Log.i(TAG, "call ${sessionId.take(12)} has had NO peers for 45s — ending a call that is already gone")
        hangup()
    }

    private fun dropPeer(peer: String) {
        if (hairpinPeers.remove(peer)) CallMediaBridge.deactivate(peer)
        lastIce.remove(peer)
        CallHairpin.close(peer)
        peers.remove(peer)?.close()
        roster.remove(peer)
        remoteVideo.remove(peer)
        remoteScreen.remove(peer); remoteCameraOff.remove(peer)
        refreshParticipants()
    }

    private fun refreshParticipants() {
        val others = (roster - myHex).sorted()
        participants.clear(); participants.addAll(others)
    }

    // ---- Controls ----

    fun toggleMic() = onCall { micOn.value = !micOn.value; applyNativeMic() }

    /** Is WebRTC's own audio path parked because the hairpin relay owns the microphone? While it is, un-muting
     *  must NOT re-enable the WebRTC track: two capture clients on one mic is the conflict the park exists to avoid. */
    private var nativeAudioSuspended = false

    private fun applyNativeMic() { audioTrack?.setEnabled(micOn.value && !nativeAudioSuspended) }
    fun toggleSpeaker() = onCall {
        speakerOn.value = !speakerOn.value
        speakerChoice = speakerOn.value
        applySpeaker()
        TelecomCalls.mirrorSpeaker(speakerOn.value)
    }

    /**
     * The system reported a route change we did not ask for (the driver picked Bluetooth on the car's
     * screen, the system call controls): follow it as an explicit choice — [TelecomPolicy.RouteArbiter]
     * guarantees it is a real change, never Telecom's initial default.
     */
    fun adoptSystemRoute(speaker: Boolean) = onCall {
        speakerChoice = speaker
        speakerOn.value = speaker
        applySpeaker()
    }

    /** Speaker is the call default only while nothing external is attached; a tap always wins. */
    private fun decideDefaultSpeaker() {
        val am = runCatching { audioManager() }.getOrNull() ?: return
        val types = am.getDevices(android.media.AudioManager.GET_DEVICES_OUTPUTS).map { it.type }
        val want = CallRoutePolicy.wantsSpeaker(speakerChoice, CallRoutePolicy.hasExternalOutput(types))
        if (speakerOn.value != want) speakerOn.value = want
    }

    private fun watchOutputDevices() {
        if (routeCallback != null) return
        val cb = object : android.media.AudioDeviceCallback() {
            private fun reroute() = callHandler.post {
                if (!mediaStarted || speakerChoice != null) return@post
                decideDefaultSpeaker(); applySpeaker()
                TelecomCalls.mirrorSpeaker(speakerOn.value)
            }
            override fun onAudioDevicesAdded(added: Array<out android.media.AudioDeviceInfo>) { reroute() }
            override fun onAudioDevicesRemoved(removed: Array<out android.media.AudioDeviceInfo>) { reroute() }
        }
        routeCallback = cb
        runCatching { audioManager().registerAudioDeviceCallback(cb, callHandler) }
    }

    private fun audioManager(): android.media.AudioManager =
        appContext.getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager

    /**
     * Route audio to the loudspeaker or the earpiece per [speakerOn]. Bluetooth/wired headsets, when
     * present, take over regardless — the OS honors the connected route over this flag.
     *
     * TWO PATHS, because the platform changed shape at API 31 and minSdk is 29: `isSpeakerphoneOn`
     * was deprecated in favour of naming an actual device with `setCommunicationDevice`.
     *
     * They are not interchangeable, and the difference is precisely the headset promise above. The
     * old flag was a HINT the framework weighed against whatever was plugged in — "a headset wins"
     * came for free. `setCommunicationDevice` is an OVERRIDE, so selecting the earpiece on
     * speaker-off would yank a live call out of a connected headset and into the user's ear.
     * Speaker-off therefore names the earpiece only when there is no external route to honor, and
     * otherwise CLEARS the selection and lets the framework choose — which is what the old flag
     * did by itself.
     */
    private fun applySpeaker() {
        val am = runCatching { audioManager() }.getOrNull() ?: return
        val want = speakerOn.value
        runCatching {
            if (modernRouting()) {
                val available = am.availableCommunicationDevices
                val target = when {
                    want -> available.firstOrNull { it.type == android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
                    // Speaker off with something plugged in or paired: clearing hands the call to it.
                    available.any { isExternalRoute(it.type) } -> null
                    else -> available.firstOrNull { it.type == android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }
                }
                if (target == null) {
                    // Either a headset to honor, or a device that enumerated no such built-in —
                    // "let the platform decide" is the right answer for both.
                    am.clearCommunicationDevice()
                } else if (!am.setCommunicationDevice(target)) {
                    // It REPORTS failure instead of throwing, so an unchecked return is a call that
                    // quietly keeps playing out of the wrong speaker with nothing logged.
                    Log.w(TAG, "audio: device type ${target.type} refused — route unchanged")
                }
                // What was asked, what the OS granted, and what it had to offer. A routing report
                // that names only the request cannot tell "device refused" from "device absent",
                // and those have different fixes — one per toggle is not chatty.
                Log.i(TAG, "audio: want=${if (want) "speaker" else "earpiece"}" +
                    " → ${routeName(am.communicationDevice?.type)}" +
                    " (available: ${available.joinToString { routeName(it.type) }})")
            } else {
                legacySpeakerphone(am, want)
            }
        }.onFailure { Log.w(TAG, "audio: could not route to ${if (want) "speaker" else "earpiece"}", it) }
    }

    /** API 31+ device selection, unless QA has pinned the pre-31 fallback for a run. */
    private fun modernRouting(): Boolean = android.os.Build.VERSION.SDK_INT >= 31 && !qaForceLegacyRoute

    /** Routes that are NOT this phone's own speaker/earpiece — a headset the user chose by plugging
     *  it in or pairing it, and which an explicit earpiece selection would override. */
    private fun isExternalRoute(type: Int): Boolean =
        type != android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER &&
            type != android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE

    /** Pre-31 routing. The deprecated flag is the ONLY API on 29/30, and minSdk is 29 — so this is
     *  a supported path, not a leftover. Isolated here so the suppression covers one line. */
    @Suppress("DEPRECATION")
    private fun legacySpeakerphone(am: android.media.AudioManager, on: Boolean) { am.isSpeakerphoneOn = on }

    @Suppress("DEPRECATION")
    private fun legacySpeakerphoneOn(am: android.media.AudioManager): Boolean = am.isSpeakerphoneOn

    /** AudioDeviceInfo type → the short name [qaAudioRoute] reports. */
    private fun routeName(type: Int?): String = when (type) {
        null -> "none"
        android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
        android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "earpiece"
        android.media.AudioDeviceInfo.TYPE_WIRED_HEADSET,
        android.media.AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "wired"
        android.media.AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "bluetooth"
        android.media.AudioDeviceInfo.TYPE_USB_HEADSET,
        android.media.AudioDeviceInfo.TYPE_USB_DEVICE -> "usb"
        else -> "type:$type"
    }
    /** Open the camera at the best resolution it will accept. */
    private fun startCapture(cap: org.webrtc.VideoCapturer): Boolean {
        if (capturing) return true
        // Fall back down the ladder: a 1280x720@30 request is fine on modern hardware and simply
        // FAILS on older sensors — and a failed startCapture leaves an enabled track publishing
        // nothing, which the far end renders as a permanently black tile rather than an error.
        for ((w, h, fps) in listOf(Triple(1280, 720, 30), Triple(960, 540, 30), Triple(640, 480, 30), Triple(640, 480, 15))) {
            val ok = runCatching { cap.startCapture(w, h, fps); true }.getOrElse {
                Log.w(TAG, "camera: startCapture ${w}x$h@$fps failed (${it.message})"); false
            }
            if (ok) { capturing = true; Log.i(TAG, "camera: capturing at ${w}x$h@$fps"); return true }
        }
        Log.w(TAG, "camera: every capture format was refused — this device cannot publish video")
        return false
    }

    private fun stopCapture() {
        val cap = capturer ?: return
        if (!capturing) return
        runCatching { cap.stopCapture() }.onFailure { Log.w(TAG, "camera: stopCapture failed", it) }
        capturing = false
        Log.i(TAG, "camera: released")
    }

    /** True while the camera hardware is actually open. */
    private var capturing = false

    fun toggleCamera() = onCall { toggleCameraOnCall() }

    private fun toggleCameraOnCall() {
        cameraOn.value = !cameraOn.value
        // If the track is missing the camera never came up — say so instead of no-opping in silence,
        // and try once more now (permission may have been granted since, or the camera may have been
        // held by another app when the call started).
        if (localVideo == null) {
            Log.w(TAG, "camera: no local video track — retrying capture now")
            // NOTE: peers created before this point have no video sender, so a track recovered here
            // reaches them only after the next renegotiation. The real guarantee is that
            // `startCamera` now publishes the track up front (disabled) so this path stays rare.
            runCatching { startCamera(ensureFactory()) }
        }
        // Drive the CAPTURER, not just the track. Enabling a track whose capture session never
        // delivered a frame publishes black forever — the far end sees a dead tile and there is
        // nothing on screen to say why. Turning the camera on now always opens a fresh session.
        val cap = capturer
        if (cameraOn.value) {
            // A camera that would not open (permission denied, held by another app) must not leave
            // the button lit while a black tile publishes — flip back OFF so the UI tells the truth.
            if (cap == null || !startCapture(cap)) { Log.w(TAG, "camera: capture did not start — leaving the camera off"); cameraOn.value = false }
        } else stopCapture()
        localVideo?.setEnabled(cameraOn.value)
            ?: Log.w(TAG, "camera: still no track after retry — this device cannot publish video")
        // Tell every peer so they swap to my avatar instead of freezing on my last camera frame.
        val on = cameraOn.value
        val stamp = nextCameraStamp()
        invitees().forEach { send(CallWire.CAMERA, CallWire.cameraState(myHex, sessionId, on, stamp), it) }
    }
    fun switchCamera() = onCall { if (!screenShare.value) capturer?.switchCamera(null) }

    /**
     * Begin sharing the screen as a SECOND video track ("screen0", stream "screen"), added alongside
     * the camera — not a swap. The remote renders it in its own aspect-fit tile (matching the iOS
     * protocol), and the camera keeps streaming. Adding the track renegotiates each peer (the sharer
     * offers, the peer answers).
     *
     * [resultCode]/[data] come from the system MediaProjection consent dialog (launched by the UI).
     * Capture only starts once the mediaProjection foreground promotion has actually landed — see
     * [ConnectionService.startForProjection] for why that ordering is the whole bug on Android 14+.
     */
    fun startScreenShare(resultCode: Int, data: android.content.Intent) = onCall { startScreenShareOnCall(resultCode, data) }

    private fun startScreenShareOnCall(resultCode: Int, data: android.content.Intent) {
        if (screenShare.value || screenShareStarting) return
        if (sessionId.isEmpty()) return
        screenShareStarting = true
        QaStats.resetShare()
        val session = sessionId
        val t0 = android.os.SystemClock.elapsedRealtime()
        Log.i(ScreenSharePolicy.LOG_TAG, "consent ok (result=$resultCode, sdk=${android.os.Build.VERSION.SDK_INT}) — " +
            "promoting FGS to mediaProjection")
        // The promotion callback lands on MAIN (onStartCommand) — hop back before touching state.
        ConnectionService.startForProjection(appContext) { ready -> onCall { projectionPromoted(ready, session, t0, data) } }
    }

    private fun projectionPromoted(ready: Boolean, session: String, t0: Long, data: android.content.Intent) {
        screenShareStarting = false
        val waited = android.os.SystemClock.elapsedRealtime() - t0
        QaStats.shareFgsReady = ready; QaStats.shareFgsWaitMs = waited
        QaStats.shareFgsReadyAtMs = System.currentTimeMillis()
        Log.i(ScreenSharePolicy.LOG_TAG, "FGS mediaProjection ready=$ready after ${waited}ms")
        if (sessionId != session || screenShare.value) {
            Log.i(ScreenSharePolicy.LOG_TAG, "call ended/changed while promoting — not capturing")
            ConnectionService.stopProjection(appContext)
            return
        }
        beginScreenCapture(data)
    }

    private fun beginScreenCapture(data: android.content.Intent) {
        runCatching {
            val f = ensureFactory()
            val (dw, dh) = displaySize()
            val (w, h) = ScreenSharePolicy.captureSize(dw, dh)
            Log.i(ScreenSharePolicy.LOG_TAG, "display ${dw}x$dh -> capture ${w}x$h @${ScreenSharePolicy.FPS}fps")
            val src = f.createVideoSource(true)   // isScreencast=true tunes the encoder for screen content
            screenVideoSource = src
            val helper = SurfaceTextureHelper.create("ScreenCapture", eglBase.eglBaseContext)
            screenSurfaceHelper = helper
            val cap = org.webrtc.ScreenCapturerAndroid(data, object : android.media.projection.MediaProjection.Callback() {
                override fun onStop() {
                    Log.i(ScreenSharePolicy.LOG_TAG, "MediaProjection stopped by the system/user")
                    callHandler.post { stopScreenShare() }
                }
            })
            screenCapturer = cap
            cap.initialize(helper, appContext, src.capturerObserver)
            cap.startCapture(w, h, ScreenSharePolicy.FPS)
            QaStats.shareCaptureStartAtMs = System.currentTimeMillis()
            QaStats.shareCaptureW = w; QaStats.shareCaptureH = h
            screenCaptureSize = w to h
            val track = f.createVideoTrack(WebRTCPeer.SCREEN_TRACK_ID, src)
            screenTrack = track
            Log.i(ScreenSharePolicy.LOG_TAG, "capture started; adding screen track to ${peers.size} peer(s)")
            peers.values.forEach { runCatching { it.addScreenTrack(track) } }
            // A relayed (hairpin) call has no second video lane: ship the screen instead of the
            // camera while sharing, like the WebRTC path's promoted screen tile.
            if (CallMediaBridge.anyRelaying()) CallMediaBridge.setLocalVideoTrack(track, eglBase)
            watchRotation()
            screenShare.value = true
            // Proof of life for the field log: a projection that granted but never produces frames
            // shows up here as 0, distinguishing "capture dead" from "encode/transport dead".
            callHandler.postDelayed({
                (screenCapturer as? org.webrtc.ScreenCapturerAndroid)?.let {
                    Log.i(ScreenSharePolicy.LOG_TAG, "frames captured after 3s: ${it.numCapturedFrames}")
                }
            }, 3_000)
        }.onFailure {
            Log.e(ScreenSharePolicy.LOG_TAG, "screen share start failed", it)
            QaStats.shareStartError = it.toString().take(200)
            releaseScreenCapture()
            ConnectionService.stopProjection(appContext)
        }
    }

    /** The default display's current size in pixels, oriented as the user holds it now. */
    private fun displaySize(): Pair<Int, Int> {
        val display = runCatching {
            appContext.getSystemService(android.hardware.display.DisplayManager::class.java)
                ?.getDisplay(android.view.Display.DEFAULT_DISPLAY)
        }.getOrNull()
        val mode = display?.mode
        if (mode != null && mode.physicalWidth > 0 && mode.physicalHeight > 0) {
            // Mode sizes are in the display's NATURAL orientation; swap when rotated a quarter turn.
            val quarter = display.rotation == android.view.Surface.ROTATION_90 ||
                display.rotation == android.view.Surface.ROTATION_270
            val natW = mode.physicalWidth; val natH = mode.physicalHeight
            return if (quarter) natH to natW else natW to natH
        }
        val dm = appContext.resources.displayMetrics
        return dm.widthPixels to dm.heightPixels
    }

    /** Resize the capture on rotation so a landscape screen is not squeezed into a portrait frame. */
    private fun watchRotation() {
        val dmgr = appContext.getSystemService(android.hardware.display.DisplayManager::class.java) ?: return
        val l = object : android.hardware.display.DisplayManager.DisplayListener {
            override fun onDisplayAdded(displayId: Int) {}
            override fun onDisplayRemoved(displayId: Int) {}
            override fun onDisplayChanged(displayId: Int) {
                if (displayId != android.view.Display.DEFAULT_DISPLAY) return
                val cap = screenCapturer as? org.webrtc.ScreenCapturerAndroid ?: return
                val (dw, dh) = displaySize()
                val size = ScreenSharePolicy.captureSize(dw, dh)
                if (size == screenCaptureSize) return
                Log.i(ScreenSharePolicy.LOG_TAG, "display now ${dw}x$dh -> capture ${size.first}x${size.second}")
                screenCaptureSize = size
                runCatching { cap.changeCaptureFormat(size.first, size.second, ScreenSharePolicy.FPS) }
                    .onFailure { Log.w(ScreenSharePolicy.LOG_TAG, "capture resize failed", it) }
            }
        }
        dmgr.registerDisplayListener(l, callHandler)
        screenDisplayListener = l
    }

    /** Release every screen-capture object. Safe to call repeatedly. */
    private fun releaseScreenCapture() {
        screenDisplayListener?.let { l ->
            runCatching {
                appContext.getSystemService(android.hardware.display.DisplayManager::class.java)
                    ?.unregisterDisplayListener(l)
            }
        }
        screenDisplayListener = null
        screenCaptureSize = null
        runCatching { screenCapturer?.stopCapture() }
        runCatching { screenCapturer?.dispose() }; screenCapturer = null
        runCatching { screenSurfaceHelper?.dispose() }; screenSurfaceHelper = null
        runCatching { screenTrack?.dispose() }; screenTrack = null
        runCatching { screenVideoSource?.dispose() }; screenVideoSource = null
    }

    /** QA dump: share lifecycle state and frames the capturer has produced (DEBUG qa driver only). */
    val qaScreenShareState: String
        get() = when { screenShare.value -> "sharing"; screenShareStarting -> "starting"; else -> "idle" }
    val qaScreenFramesCaptured: Int
        get() = ((screenCapturer as? org.webrtc.ScreenCapturerAndroid)?.numCapturedFrames ?: 0L).toInt()

    /** Stop screen sharing: remove the screen track from every peer (renegotiate) and tear it down. */
    fun stopScreenShare() = onCall { stopScreenShareOnCall() }

    private fun stopScreenShareOnCall() {
        if (!screenShare.value && screenTrack == null) return
        Log.i(ScreenSharePolicy.LOG_TAG, "stopping screen share")
        screenShare.value = false
        peers.values.forEach { runCatching { it.removeScreenTrack() } }
        // Hand the relay back to the camera BEFORE the screen track is disposed under its sink.
        if (CallMediaBridge.anyRelaying()) CallMediaBridge.setLocalVideoTrack(localVideo, eglBase)
        releaseScreenCapture()
        // Drop only the mediaProjection type; the call keeps its own (microphone) service.
        ConnectionService.stopProjection(appContext)
    }

    fun toggleScreenShare(resultCode: Int, data: android.content.Intent) = onCall {
        if (screenShare.value) stopScreenShareOnCall() else startScreenShareOnCall(resultCode, data)
    }

    /** Why the call is ending, set by whoever decides to end it; read once by [teardown] for Telecom. */
    private var endReason: TelecomPolicy.End? = null

    private fun teardown() {
        CallTones.stop()   // every end path (hang up, dial timeout, remote hangup, failure) silences the ringback
        val end = endReason ?: TelecomPolicy.End.LOCAL
        endReason = null
        telecomLive = false
        runCatching { TelecomCalls.onEngineEnded(end) }
        // Answered, declined, missed, or the caller gave up — in every case stop ringing the phone.
        runCatching { Notifications.clearIncomingCall(appContext) }
        releaseCallWakeLock()
        // Give the mic back. Holding a microphone-typed service after the call is a standing
        // privacy indicator for a mic nobody is using.
        runCatching { ConnectionService.endCall(appContext) }
        // Remember the session so the caller's still-in-flight invite retransmits can't re-ring it.
        if (sessionId.isNotEmpty()) {
            endedSessions[sessionId] = System.currentTimeMillis()
            if (endedSessions.size > 50) {   // prune long-expired tombstones
                val now = System.currentTimeMillis()
                endedSessions.entries.removeAll { now - it.value >= ENDED_TOMBSTONE_MS }
            }
        }
        callHandler.removeCallbacks(ringTimeoutRunnable)
        stopSpeakerDetection()
        // Tear the relay down BEFORE the peers: it holds a microphone, two codecs and a WebSocket
        // per remote, none of which any other path releases.
        runCatching { CallMediaBridge.stopAll() }
        runCatching { CallHairpin.closeAll() }
        hairpinPeers.clear()
        hairpinHalves.clear(); peerHairpinHalves.clear()
        lastIce.clear()
        cameraStampSeen.clear()
        peers.values.forEach { it.close() }; peers.clear()
        releaseScreenCapture()
        screenShareStarting = false
        screenShare.value = false
        runCatching { capturer?.stopCapture() }
        capturing = false   // teardown releases the camera; the next call opens a fresh session
        runCatching { capturer?.dispose() }; capturer = null
        runCatching { surfaceHelper?.dispose() }; surfaceHelper = null
        localVideo = null
        remoteVideo.clear(); remoteScreen.clear(); remoteCameraOff.clear(); participants.clear(); roster.clear()
        // Hand audio back to the system (drop in-communication mode + loudspeaker routing).
        // ORDER MATTERS on 31+: drop the selection while still IN communication mode. An explicit
        // communication device outlives the call otherwise, and the next thing to open the mic —
        // this app's own next call included — inherits a route nobody chose.
        runCatching {
            val am = audioManager()
            if (modernRouting()) am.clearCommunicationDevice()
            else legacySpeakerphone(am, false)
            am.mode = android.media.AudioManager.MODE_NORMAL
        }
        routeCallback?.let { cb -> runCatching { audioManager().unregisterAudioDeviceCallback(cb) } }
        routeCallback = null
        speakerChoice = null
        speakerOn.value = true   // default for the next call
        // …and so is the camera: OFF. Every call starts audio-only; the camera comes on when the
        // person turns it on. This was never reset, so a call that ended with the camera on left
        // the NEXT call — one merely answered included — capturing and sending video from its
        // first second, with nobody having asked for it. (Apple resets `videoOn` at the same point.)
        cameraOn.value = false
        sessionId = ""; mediaStarted = false; isCaller = false; nativeAudioSuspended = false
        ringing.value = false; connecting.value = false; inCall.value = false; minimized.value = false; CallTones.stop(); mediaConnected.value = false
        peerName.value = ""
    }
}

/** Pass-through encoder factory that logs which implementation each video sender got — the one
 *  fact a field report of "the far end never sees my screen" needs and logcat never showed. */
private class LoggingEncoderFactory(private val inner: org.webrtc.VideoEncoderFactory) : org.webrtc.VideoEncoderFactory {
    override fun createEncoder(info: org.webrtc.VideoCodecInfo): org.webrtc.VideoEncoder? {
        val enc = inner.createEncoder(info)
        Log.i(ScreenSharePolicy.LOG_TAG, "encoder for ${info.name} ${info.params}: " +
            (enc?.let { e ->
                // Native-wrapped encoders (software VP8/VP9, the HW→SW fallback) throw from the
                // Java-side accessors — the class name is what identifies them.
                val name = runCatching { e.implementationName }.getOrDefault(e.javaClass.simpleName)
                val hw = runCatching { e.isHardwareEncoder.toString() }.getOrDefault("?")
                "$name hw=$hw"
            } ?: "NONE").also { QaStats.noteEncoder("${info.name}: $it") })
        return enc
    }
    override fun getSupportedCodecs(): Array<org.webrtc.VideoCodecInfo> = inner.supportedCodecs
    override fun getImplementations(): Array<org.webrtc.VideoCodecInfo> = inner.implementations
    override fun getEncoderSelector(): org.webrtc.VideoEncoderFactory.VideoEncoderSelector? = inner.encoderSelector
}

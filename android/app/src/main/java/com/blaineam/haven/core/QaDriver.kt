package com.blaineam.haven.core

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.blaineam.haven.BuildConfig
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import uniffi.haven_ffi.LinkConstraint

/**
 * qa-cmd v2 — the Android leg of the cross-platform QA driver contract (docs/QA.md).
 * DEBUG builds only; every entry point below is a no-op in release.
 *
 * Consumes a one-shot `files/qa/qa-cmd.json` drop file (deleted after one consume) on
 * (a) a 1.5s poll while the app is foregrounded and (b) the `haven://qa` deep link, then answers
 * with `files/qa/qa-dump-<applicationId>.json` — refreshed after every op and on
 * `{"op":"dump"}`. Ops call the SAME HavenNet paths the UI uses (post / postStory / sendDm /
 * react / comment / ProfileStore.save + syncWithContacts / createCircle / addToCircle /
 * storeFile / markThreadRead), so a green E2E run exercises real author paths, not a test lane.
 * Content ops honor an explicit `circle_id` (known circles only; missing/unknown → the same
 * target the UI would use). Active-cadence honesty: every mutating op bumps activity + polls the
 * mailbox now; `dump` only marks the user active (see [apply]).
 *
 * Fleet plumbing (Scripts/qa-e2e-bootstrap.sh):
 *  - `files/qa/qa-seed.txt` (`haven-seed:…`) is adopted at startup IF this install has no
 *    identity yet — the same restore path Onboarding uses — so the emulator joins the fleet
 *    account. An onboarded (or seedless) install is NEVER overwritten.
 *  - `files/qa/qa-device-hex.txt` gets the account + device transport hexes at startup so
 *    the harness can authorize this device on the HavenStub relay (HTTP signs as the device id).
 *
 * THE CHANNEL LIVES IN THE APP'S INTERNAL `filesDir/qa/` — never shared storage. It used to be
 * `/sdcard/Download`, where MediaProvider owns a row per file: after a reinstall (owner UID change)
 * or over a long run those rows rotted, every dump rename failed ("MediaProvider: Database update
 * failed while renaming"), and the harness read a frozen dump while the app was healthy. The
 * debuggable build lets the harness reach filesDir with `run-as`: it reads with
 * `adb exec-out run-as <pkg> cat files/qa/…` and writes by pushing to /data/local/tmp and
 * run-as-copying into `files/qa/<name>.tmp` + `mv` (atomic — the driver never sees half a file).
 * Every file the driver writes is tmp + rename in the same dir. `filesDir/<name>` and
 * `/data/local/tmp/<name>` stay accepted as fallbacks for staged inputs (older matrix scripts).
 */
object QaDriver {
    private const val TAG = "HavenQA"
    private const val POLL_MS = 1_500L

    private val fallbackDir = File("/data/local/tmp")

    private lateinit var appContext: Context
    private val handler = Handler(Looper.getMainLooper())
    /** Ops run serialized off-main — author paths block on the engine (feed() re-opens envelopes). */
    private val exec = java.util.concurrent.Executors.newSingleThreadExecutor { r -> Thread(r, "haven-qa") }
    @Volatile private var polling = false
    @Volatile private var wroteIdentity = false
    /** Signature of a consumed drop we could NOT delete (the /data/local/tmp fallback is
     *  shell-owned) — guards against re-applying the same command every tick. */
    @Volatile private var undeletableSig: String? = null
    /** Signature of an unparseable drop — deleted only once it's stable across two ticks, so a
     *  file caught mid-`adb push` gets a second read instead of being discarded half-written. */
    @Volatile private var badDropSig: String? = null

    /** Bumped by the `screen_share` op; CallUI's InCall observes it and opens the SAME
     *  MediaProjection consent prompt its share button does. */
    val screenShareAsk = androidx.compose.runtime.mutableIntStateOf(0)

    /** Set by the `screen_perturb` op: CallUI's InCall repaints a counter every 200ms, so a screen
     *  share has changing pixels to capture — MediaProjection only emits a frame when the screen
     *  changes, and a still call screen made "frames keep growing" a coincidence of repaints. */
    val screenPerturb = androidx.compose.runtime.mutableStateOf(false)

    /** The whole harness channel: `filesDir/qa/` (see the class doc for why not /sdcard). */
    private fun qaDir(context: Context): File = File(context.filesDir, "qa").apply { mkdirs() }
    private val dumpFile get() = File(qaDir(appContext), "qa-dump-${BuildConfig.APPLICATION_ID}.json")

    // ---- startup ---------------------------------------------------------------------------

    /**
     * QA seed adoption — MUST run before anything boots the engine (MainActivity.onCreate, before
     * setContent). If the harness staged `qa-seed.txt` and this install has no identity yet, adopt
     * it exactly like Onboarding's `adopt` (importSeed + markOnboarded); RootScreen then inits
     * HavenNet from the imported seed, so no restart is needed at this point in the lifecycle.
     * Never overwrites an existing identity: an onboarded or seedless install returns untouched.
     */
    fun adoptSeedIfPresent(context: Context) {
        if (!BuildConfig.DEBUG) return
        // filesDir/qa (the harness run-as-stages the seed there — the app can always read its own
        // filesDir, and SELinux blocks app reads of /data/local/tmp on modern images); the older
        // locations stay as fallbacks. Uses the passed context — runs before start() sets appContext.
        val f = listOf(File(qaDir(context), "qa-seed.txt"), File(context.filesDir, "qa-seed.txt"), File(fallbackDir, "qa-seed.txt"))
            .firstOrNull { runCatching { it.isFile && it.length() > 0 }.getOrDefault(false) } ?: return
        val profile = ProfileStore.get(context)
        if (profile.onboarded) return                               // identity in use — never overwrite
        val text = runCatching { f.readText() }.getOrNull()?.trim().orEmpty()
        if (!text.startsWith("haven-seed:")) return
        // Pre-seed the identity prefs BEFORE HavenCore is ever built (importSeed on a live
        // singleton only rewrites prefs — the running engine keeps the minted account until a
        // restart the QA boot never does, which is why the emulator ran under a stray account).
        if (HavenCore.qaPreseed(context, text.removePrefix("haven-seed:"))) {
            profile.markOnboarded()   // profile name/emoji arrive via device sync, like the UI path
            // The fleet device stands in for an installed, signed-in user, so the terms gate has been
            // agreed too (desktop's qa_fleet does the same). Left shut, RootScreen never shows the app
            // and never calls HavenNet.start(): no node, no mailbox heartbeat, and the leg only hears
            // the relay when the periodic worker runs, minutes apart. DEBUG only, and only when a seed
            // is adopted; the gate itself is exercised by its own tests.
            TermsGateState.get(context).accept()
            Log.i(TAG, "qa-seed pre-seeded — joining the fleet account")
        } else {
            Log.w(TAG, "qa-seed present but not adopted (identity already exists or invalid)")
        }
    }

    /** Arm the driver (MainActivity.onCreate, DEBUG only). Identity dump happens once ready. */
    fun start(context: Context) {
        if (!BuildConfig.DEBUG) return
        appContext = context.applicationContext
        QaPerf.startWatchdog()   // the dump's perf.mainStall* — DEBUG only
        PrefsChurn.start(appContext)   // per-minute SharedPreferences write rates — DEBUG only
    }

    /** 1.5s drop-file poll — runs only while the app is foregrounded (MainActivity.onResume). */
    fun onResume() {
        if (!BuildConfig.DEBUG || polling) return
        QaPerf.foreground = true
        polling = true
        handler.post(tick)
    }

    fun onPause() {
        QaPerf.foreground = false
        polling = false
        handler.removeCallbacks(tick)
    }

    /** `haven://qa` — poke the consumer now. True when the link was ours (caller stops routing). */
    fun handleUrl(link: String?): Boolean {
        if (!BuildConfig.DEBUG) return false
        val uri = runCatching { Uri.parse(link?.trim().orEmpty()) }.getOrNull() ?: return false
        if (!uri.scheme.equals("haven", ignoreCase = true)) return false
        if (!uri.host.equals("qa", ignoreCase = true)) return false
        consume()
        return true
    }

    private val tick = object : Runnable {
        override fun run() {
            if (!polling) return
            consume()
            handler.postDelayed(this, POLL_MS)
        }
    }

    // ---- consume + dispatch ----------------------------------------------------------------

    /** One-shot consume: read → delete → apply → refresh the dump. Left in place until HavenNet is
     *  ready so an early drop is honored on the next tick instead of being lost. */
    private fun consume() {
        if (!::appContext.isInitialized || !HavenNet.isReady) return
        if (!wroteIdentity) { wroteIdentity = true; exec.execute { writeIdentity() } }
        val f = staged("qa-cmd.json") ?: return
        val text = runCatching { f.readText() }.getOrNull() ?: return
        if (text.isBlank()) return
        val sig = "${f.absolutePath}:${f.lastModified()}:${f.length()}"
        val cmd = runCatching { JSONObject(text) }.getOrNull()
        if (cmd == null) {
            // Might be a half-pushed file — give it one more tick; a stable broken drop is discarded.
            if (sig == badDropSig) {
                runCatching { f.delete() }; badDropSig = null
                Log.w(TAG, "qa-cmd drop: invalid JSON — discarded")
            } else badDropSig = sig
            return
        }
        badDropSig = null
        if (!runCatching { f.delete() }.getOrDefault(false)) {
            if (sig == undeletableSig) return   // already applied this exact drop
            undeletableSig = sig
        }
        exec.execute {
            runCatching { apply(cmd) }
                .onFailure { Log.w(TAG, "qa-cmd ${cmd.optString("op")} failed: ${it.message}") }
            // Building the dump reads the engine and a dozen stores; a throw there (not just in the
            // file write) freezes the channel, so it is logged with its stack, not just a message.
            runCatching { writeDump() }
                .onFailure { Log.w(TAG, "qa-dump write failed: $it", it) }
        }
    }

    /** Every op that MUTATES state (i.e. everything but `dump`) — each stands in for a real user
     *  actively driving the app, so it snaps sync cadence tight and polls the mailbox now. */
    private val MUTATING_OPS = setOf(
        "post", "story", "dm", "react", "comment", "profile",
        "circle_create", "circle_invite", "file", "music_post", "mark_read", "wire_relay", "add_relay",
        "connect_link", "emoji_add", "emoji_remove", "gif_react", "gif_post",
    )

    /** The last `relay_link` op's link (dump `relay_link`). */
    @Volatile private var qaRelayLink: String = ""
    /** The last `pair_answer` op's outcome (`sent`, `not_a_code`, `expired`, `not_primary`, `unreachable`). */
    @Volatile private var qaPairAnswer: String = ""
    /** The last `web_access` op's reading of the circle. */
    @Volatile private var qaWebAccess: JSONObject = JSONObject()

    private fun apply(cmd: JSONObject) {
        val op = cmd.optString("op").trim().lowercase()
        // Call ops are CallManager (call-thread) state — see [QaOpThreads]. Hop, and wait so the
        // op still completes before the next command is read, exactly as it did on this thread.
        if (QaOpThreads.needsCallThread(op) && !CallManager.isOnCallThread()) {
            CallManager.runOnCallThreadAndWait(30_000) { apply(cmd) }
            return
        }
        Log.i(TAG, "qa-cmd op=$op body=${cmd.optString("body").take(40)}")
        // A qa op represents a user ACTIVELY using the app. Mutating ops reset the adaptive idle
        // stretch exactly like the foreground hook (RootScreen → bumpActivity) and — once the
        // author path has run — poll the mailbox NOW so the authored burst uploads immediately.
        // `dump` only marks the user active: forcing a poll there would fake the measured
        // convergence latency (a receiver must converge at its real active-cadence poll).
        val mutating = op in MUTATING_OPS
        if (mutating) HavenNet.bumpActivity() else if (op == "dump") HavenNet.markUserActive()
        try {
            dispatch(op, cmd)
        } finally {
            if (mutating) HavenNet.pollMailboxNow()
        }
    }

    private fun dispatch(op: String, cmd: JSONObject) {
        val body = cmd.optString("body")
        // Content ops author into an explicitly-requested KNOWN circle; a missing/unknown
        // `circle_id` keeps today's behavior (active circle; stories → the default circle).
        val explicit = explicitCircle(cmd)
        val circle = explicit ?: HavenNet.activeCircle.value
        when (op) {
            // QA: force the link constraint so the satellite path can be exercised off a satellite.
            // ULTRA is otherwise unreachable in an emulator — see LowDataMonitor.debugForced.
            // This whole driver is BuildConfig.DEBUG-gated already.
            // QA: approve every pending connection request.
            //
            // Nothing in the driver could do this, so a fleet where account B reached A's OTHER
            // devices as a stranger simply stopped — Android sat on an un-approvable "Matrix Stub
            // Host" request forever and every assertion about B's content failed for a reason that
            // had nothing to do with the product. An automated suite cannot wait for a tap.
            "approve_connections" -> {
                val reqs = HavenNet.pending.toList()
                reqs.forEach { runCatching { HavenNet.approve(it) } }
                Log.i("HavenQA", "approve_connections: approved ${reqs.size}")
            }
            // QA: scan/paste a `haven://` invite — the same connectByLink the scanner calls (Apple's
            // `connect_link`). Lets a test make this account a contact of one it was not seeded with.
            "connect_link" -> {
                val ok = HavenNet.connectByLink(cmd.optString("uri"))
                Log.i("HavenQA", "connect_link: started=$ok")
            }
            "link_constraint" -> LowDataMonitor.debugForced = when (cmd.optString("level").lowercase()) {
                "ultra" -> LinkConstraint.ULTRA
                "low" -> LinkConstraint.LOW
                "normal" -> LinkConstraint.NORMAL
                else -> null   // "auto" (or anything else) hands control back to the real monitor
            }
            "post" -> HavenNet.post(circle, body, stageMedia(cmd, circle))
            // Calls: android was the ONLY leg that could neither place nor answer a call under
            // test — its entire CallManager shipped changes on compile checks alone (reported:
            // "i dont see android testing calls which is concerning"). Same vocabulary as iOS.
            "call" -> {
                val to = cmd.optString("dm_to").trim().lowercase()
                if (to.length == 64) {
                    val name = HavenNet.contacts.firstOrNull { it.idHex.equals(to, ignoreCase = true) }?.name ?: "Friend"
                    CallManager.startCall(listOf(to), name)
                }
            }
            "call_accept" -> CallManager.accept()
            // The camera button. Idempotent, like Apple's `call_video`: toggles only when the state
            // differs from what was asked.
            "call_video" -> {
                val want = cmd.optString("on") != "false" && cmd.optBoolean("on", true)
                if (CallManager.cameraOn.value != want) CallManager.toggleCamera()
            }
            // The speaker toggle is the one call control whose effect lands OUTSIDE the app — in the
            // platform's audio router — so without a driver op it cannot be tested at all, which is
            // how the routing came to ship on compile checks alone. `on` sets an explicit state;
            // omit it for a plain toggle.
            "call_speaker" -> {
                val want = if (cmd.has("on")) cmd.optBoolean("on") else !CallManager.speakerOn.value
                if (CallManager.speakerOn.value != want) CallManager.toggleSpeaker()
            }
            // QA: pin routing to the pre-31 fallback. minSdk is 29 so that branch ships, but every
            // Android in the fleet is API 35 — without this it is exercised by nothing.
            "call_route_legacy" -> CallManager.qaForceLegacyRoute = cmd.optBoolean("on", true)
            "call_end" -> CallManager.hangup()
            // Screen share through the REAL consent path: on=true asks CallUI to launch the system
            // MediaProjection prompt (the harness drives the dialog with uiautomator); on=false is
            // the stop button.
            "screen_share" -> {
                if (cmd.optBoolean("on", true)) handler.post { screenShareAsk.intValue++ }
                else handler.post { CallManager.stopScreenShare() }
            }
            "screen_perturb" -> {
                val on = cmd.optBoolean("on", true)
                handler.post { screenPerturb.value = on }
            }
            // Point call ICE at a TURN server the harness names ({"urls":[...],"user","pass"}), as a circle
            // relay's announce would: the e2e's circle has no relay, and the Docker-host emulator and the
            // guest share no UDP path. Empty `urls` clears it. Same prefs [CallManager.iceServers] reads.
            "ice_override" -> {
                val urls = cmd.optJSONArray("urls")?.let { a -> (0 until a.length()).map { a.optString(it) } }.orEmpty()
                    .filter { it.startsWith("turn:") || it.startsWith("turns:") }.toSet()
                val prefs = appContext.getSharedPreferences("haven.fabric", android.content.Context.MODE_PRIVATE)
                prefs.edit().putStringSet("turnUrls", urls).putString("turnUser", cmd.optString("user")).apply()
                SecretPrefs.put(prefs, "fabric", "turnPass", cmd.optString("pass"))
            }
            // Force HeavyWorkPolicy's suspendHeavyIO (as a call / Battery Saver / heat would) so the
            // e2e can prove the serve gate without a real call. {"suspend":false} lifts it.
            "heavy_work_override" ->
                HeavyWorkMonitor.qaOverride(cmd.optBoolean("suspend", true), cmd.optString("reason"))
            "story" -> {
                val caption = cmd.optString("caption").ifEmpty { body }
                val storyCircle = explicit ?: DEFAULT_CIRCLE
                HavenNet.postStory(caption, stageMedia(cmd, storyCircle).firstOrNull(), circleId = storyCircle)
            }
            "dm" -> {
                val to = cmd.optString("dm_to").trim().lowercase()
                val contact = HavenNet.contacts.firstOrNull { it.idHex.equals(to, ignoreCase = true) }
                if (to.length != 64 || contact == null) {
                    Log.w(TAG, "qa dm: no contact ${to.take(8)} — add via qa-peer/HELLO first"); return
                }
                val cid = HavenNet.startDm(contact)
                HavenNet.sendDm(cid, body, stageMedia(cmd, cid))
            }
            "react" -> {
                val target = cmd.optString("target_id")
                val cid = circleOf(target) ?: run { Log.w(TAG, "qa react: no circle holds ${target.take(12)}"); return }
                HavenNet.react(cid, target, cmd.optString("emoji").ifEmpty { "❤️" })
            }
            // Custom emoji / GIF ops — the SAME EmojiLibrary entry points the UI and the keyboard
            // paste handler use (sniff → caps → seal → add_emoji). A rejection lands in the dump's
            // `emoji.last_op.error`, never as a silent no-op.
            "emoji_add" -> {
                val bytes = b64(cmd) ?: run { Log.w(TAG, "qa emoji_add: no image_b64"); return }
                EmojiLibrary.addEmoji(circle, cmd.optString("name"), bytes)
            }
            "emoji_remove" -> EmojiLibrary.removeEmoji(circle, cmd.optString("name"))
            "gif_react" -> {
                val target = cmd.optString("target_id")
                val cid = circleOf(target) ?: run { Log.w(TAG, "qa gif_react: no circle holds ${target.take(12)}"); return }
                val bytes = b64(cmd) ?: run { Log.w(TAG, "qa gif_react: no image_b64"); return }
                EmojiLibrary.reactWithGif(cid, target, bytes)
            }
            "gif_post" -> {
                val bytes = b64(cmd) ?: run { Log.w(TAG, "qa gif_post: no image_b64"); return }
                val r = EmojiLibrary.stageForAttachment(circle, bytes)
                if (r is Ingest.Ok) HavenNet.post(circle, body, listOf(r.ref))
            }
            "motion" -> MotionPrefs.set(MotionSetting.fromKey(cmd.optString("mode").lowercase()))
            // Fetch every adopted relay's emoji packs NOW (bypasses the 15-minute poll).
            "relay_emoji_refresh" -> RelayEmojiPacks.refreshIfStale(force = true)
            "comment" -> {
                val target = cmd.optString("target_id")
                val cid = circleOf(target) ?: run { Log.w(TAG, "qa comment: no circle holds ${target.take(12)}"); return }
                HavenNet.comment(cid, target, body, stageMedia(cmd, cid))
            }
            "profile" -> {
                // The exact EditProfileScreen save path: mutate + save (LWW stamps) + re-share card.
                val profile = ProfileStore.get(appContext)
                profile.displayName = cmd.optString("name").trim()
                profile.save()
                HavenNet.syncWithContacts()
            }
            "circle_create" -> HavenNet.createCircle(cmd.optString("name").ifEmpty { "QA Circle" })
            "circle_invite" -> {
                val to = cmd.optString("dm_to").trim().lowercase()
                if (to.length == 64) HavenNet.addToCircle(circle, to)
                else Log.w(TAG, "qa circle_invite: bad dm_to")
            }
            "file" -> {
                val src = resolve(cmd.optString("file_path"))
                    ?: run { Log.w(TAG, "qa file: missing ${cmd.optString("file_path").take(60)}"); return }
                val ref = LocalMedia.storeFile(circle, src.readBytes())
                HavenNet.post(circle, body, listOf(ref))
            }
            "music_post" -> {
                val m = cmd.optJSONObject("music") ?: JSONObject()
                val track = HavenNet.trackFromLink(
                    m.optString("url").ifEmpty { "qa://track" },
                    m.optString("title"), m.optString("artist"),
                )
                HavenNet.post(circle, body, music = track)
            }
            "mark_read" -> HavenNet.markThreadRead(circle)
            // Settings ▸ Devices ▸ "Load history from your relays", headless (dump `relay_history`).
            "relay_history_resync" -> {
                if (cmd.optBoolean("reset_journal", false)) RelayHistoryResync.resetJournal()
                RelayHistoryResync.start()
            }
            "relay_history_cancel" -> RelayHistoryResync.cancel()
            // The banner's "Cancel transfer" on a sending phone (Apple's op of the same name).
            "history_cancel" -> HistoryHandoff.shared?.cancelTransfer()
            "wire_relay" -> {
                val hex = cmd.optString("hex").lowercase()
                val urlsArr = cmd.optJSONArray("urls")
                val urls = if (urlsArr != null) (0 until urlsArr.length()).map { urlsArr.getString(it) } else emptyList()
                val token = cmd.optString("token")
                val derp = cmd.optString("derp")   // optional QA-DERP url (emulator → stub fabric route)
                if (hex.length == 64 && urls.isNotEmpty()) HavenNet.qaWireRelay(hex, urls, token, derp)
                else Log.w(TAG, "wire_relay: bad args hex=${hex.take(8)} urls=${urls.size}")
            }
            // QA: the relay link Settings hands to `haven-relay run --link` (the active circle —
            // Android's link is per circle). Exposed as the dump's `relay_link`.
            "relay_link" -> qaRelayLink = HavenNet.relayLink(explicit ?: HavenNet.activeCircle.value) ?: ""
            // QA: Settings → Relays → paste. The same adoptRelay the paste box calls: a bare node id
            // or the interface JSON `haven-relay` prints; announced to every circle (frame 19).
            "add_relay" -> {
                val raw = cmd.optJSONObject("relay")?.toString() ?: cmd.optString("relay")
                if (raw.isNotBlank()) HavenNet.adoptRelay(raw, setDefault = cmd.optBoolean("default", false))
                else Log.w(TAG, "add_relay: no relay")
            }
            // QA: Settings → Devices → "Link a browser or device that shows a code". Answers the
            // `haven-pair:` code another device (a browser) is showing — the same call the screen
            // makes; the outcome is the dump's `pair_answer`, the request it leads to `enroll_pending`.
            "pair_answer" -> {
                val code = cmd.optString("code")
                qaPairAnswer = kotlinx.coroutines.runBlocking { HavenNet.answerPairCode(code) }.name.lowercase()
            }
            // QA: "Link this device" on the confirmation a link request raises.
            "enroll_confirm" -> HavenNet.confirmSeedlessEnroll()
            // QA: the "Allow this circle in web browsers" switch.
            "web_access" -> {
                val cid = explicit ?: com.blaineam.haven.core.DEFAULT_CIRCLE
                // Without `allow` the op only READS the circle's standing (another member's answer
                // changes it after the switch was flipped here).
                if (cmd.has("allow")) HavenNet.setCircleWebAccess(cid, cmd.optBoolean("allow", true))
                val st = HavenNet.circleWebAccess(cid)
                qaWebAccess = JSONObject().put("circle_id", cid).put("allowed", st?.allowed ?: false)
                    .put("mine", st?.mine ?: false).put("can_sign", st?.canSign ?: false)
                    .put("waiting_on", st?.waitingOn?.size ?: 0)
            }
            "dump" -> {}   // every branch refreshes the dump on the way out
            // Zero the dump's `perf` counters so an e2e step measures only what follows.
            "perf_reset" -> QaPerf.reset()
            else -> Log.w(TAG, "qa-cmd unknown op=$op")
        }
    }

    /** An explicit `circle_id` from the drop, honored only when this device actually HOLDS that
     *  circle — unknown (or deleted) ids return null so the caller keeps today's default target
     *  instead of authoring into a void. */
    private fun explicitCircle(cmd: JSONObject): String? {
        val want = cmd.optString("circle_id").trim()
        if (want.isEmpty()) return null
        val known = runCatching { HavenNet.engine.circles() }.getOrDefault(emptyList())
            .any { it.id == want && !CircleDeletion.isDeleted(it.id) }
        if (!known) Log.w(TAG, "qa-cmd: unknown circle_id ${want.take(12)} — keeping the default target")
        return if (known) want else null
    }

    /** Which circle holds [postId] — reactions/comments arrive with only a target id. */
    private fun circleOf(postId: String): String? {
        if (postId.isEmpty()) return null
        val social = HavenNet.engine
        for (c in runCatching { social.circles() }.getOrDefault(emptyList())) {
            val feed = runCatching { social.feed(c.id, nowMs(), null) }.getOrDefault(emptyList())
            if (feed.any { it.id == postId }) return c.id
        }
        return null
    }

    // ---- media staging ---------------------------------------------------------------------

    /** `photo_path` / `video_path` point at adb-staged files (`media` kind falls back to a
     *  synthetic fixture) — mirrors MainActivity's v1 `qaBuildMediaRefs`, but drop-file driven. */
    private fun stageMedia(cmd: JSONObject, circleId: String): List<String> {
        val kind = cmd.optString("media").trim().lowercase()
        val out = ArrayList<String>()
        val photo = resolve(cmd.optString("photo_path"))
        if (photo != null) {
            out += LocalMedia.store(circleId, photo.readBytes(), isVideo = false)
        } else if (kind == "photo") {
            val bmp = android.graphics.Bitmap.createBitmap(640, 480, android.graphics.Bitmap.Config.ARGB_8888)
            bmp.eraseColor(android.graphics.Color.rgb(30, 144, 255))
            val baos = java.io.ByteArrayOutputStream()
            bmp.compress(android.graphics.Bitmap.CompressFormat.JPEG, 85, baos)
            bmp.recycle()
            out += LocalMedia.store(circleId, baos.toByteArray(), isVideo = false)
        }
        val video = resolve(cmd.optString("video_path"))
        if (video != null) {
            val prepared = LocalMedia.prepareVideo(appContext, Uri.fromFile(video), circleId)
            if (!prepared.isEmpty) out += prepared.mediaRefs
            else out += LocalMedia.store(circleId, video.readBytes(), isVideo = true)
        } else if (kind == "video") {
            Log.w(TAG, "qa media: video requested but no video_path — skip")
        }
        if (out.isNotEmpty()) Log.i(TAG, "qa media refs=${out.joinToString { it.take(16) }}")
        return out
    }

    /** An adb-staged input by name: filesDir/qa/ first, then filesDir/ and /data/local/tmp/ (the
     *  older matrix scripts' conventions). Only a finished file is ever seen: the harness stages as
     *  `<name>.tmp` and renames. */
    private fun staged(name: String): File? {
        if (!::appContext.isInitialized) return null
        return listOf(File(qaDir(appContext), name), File(appContext.filesDir, name), File(fallbackDir, name))
            .firstOrNull { runCatching { it.isFile && it.length() > 0 }.getOrDefault(false) }
    }

    /** A driver-supplied absolute path, or the same basename under the fallback dir. */
    private fun resolve(path: String): File? {
        val trimmed = path.trim()
        if (trimmed.isEmpty()) return null
        val f = File(trimmed)
        if (runCatching { f.isFile && f.canRead() }.getOrDefault(false)) return f
        return staged(f.name)
    }

    // ---- dump ------------------------------------------------------------------------------

    /** Account + device transport hexes, one per line — pulled + authorized by the bootstrap. */
    private fun writeIdentity() {
        runCatching {
            val account = HavenNet.accountNodeHex
            val device = runCatching { HavenNet.engine.myDeviceNodeHex() }.getOrDefault("")
            val lines = listOf(account, device).filter { it.length == 64 }.joinToString("\n")
            writeAtomically(File(qaDir(appContext), "qa-device-hex.txt"), lines + "\n")
            Log.i(TAG, "qa-device-hex written account=${account.take(12)} device=${device.take(12)}")
        }.onFailure { Log.w(TAG, "qa-device-hex write failed: ${it.message}") }
        runCatching { writeDump() }   // a startup dump so the orchestrator's sanity check has one
            .onFailure { Log.w(TAG, "qa-dump write failed (startup): $it", it) }
    }

    /** The v2 dump: posts (with media presence), DMs by peer, profile, circles — same reads the
     *  UI does (engine.feed with the circle's retention; HavenNet.messages for DM watermarks). */
    private fun writeDump() {
        if (!HavenNet.isReady) return
        val social = HavenNet.engine
        val o = JSONObject()
            .put("device", "android")
            .put("account_hex", runCatching { HavenNet.accountNodeHex }.getOrDefault(""))
            .put("ts_ms", System.currentTimeMillis())

        val myAcct = runCatching { HavenNet.accountNodeHex }.getOrDefault("").lowercase()
        val all = runCatching { social.circles() }.getOrDefault(emptyList())
            .filter { !CircleDeletion.isDeleted(it.id) }

        val posts = JSONArray()
        val circles = JSONArray()
        val ownPosts = ArrayList<Pair<String, List<String>>>()   // relay_first upload-before-broadcast check
        for (c in all.filter { !it.id.startsWith("dm:") }) {
            val feed = runCatching {
                social.feed(c.id, nowMs(), CircleSettings.retentionSecs(c.id))
            }.getOrDefault(emptyList())
            for (item in feed) {
                if (item.unsent) continue
                if (item.isMe) ownPosts += item.id to realRefs(item.media)
                posts.put(postRow(item, c.id))
            }
            circles.put(JSONObject()
                .put("id", c.id)
                .put("name", c.name)
                .put("members", JSONArray(HavenNet.membersOf(c.id).map { it.idHex })))
        }
        o.put("posts", posts)

        val dms = JSONObject()
        for (c in all.filter { it.id.startsWith("dm:") }) {
            val others = HavenNet.dmMemberHexes(c.id).filter { it.lowercase() != myAcct }
            val key = others.joinToString(",").ifEmpty { c.id }
            val rows = JSONArray()
            for (m in HavenNet.messages(c.id)) {
                if (m.unsent) continue
                rows.put(JSONObject()
                    .put("id", m.id)
                    .put("body", m.body)
                    .put("media_present", JSONArray(realRefs(m.media).map { LocalMedia.has(it) })))
            }
            dms.put(key, rows)
        }
        o.put("dms", dms)

        o.put("profile", JSONObject().put("name", ProfileStore.get(appContext).displayName))
        // Call state. Absent until now, which is why a stuck call could never be caught here: the
        // e2e call step only asserts on ios and stub, so this leg could sit in a DEAD call while the
        // suite reported green. Exactly that happened — an established call ended on iOS left
        // Android in a call with no way out, and only someone looking at the screen could tell.
        o.put("call", JSONObject()
            .put("ringing", runCatching { CallManager.ringing.value }.getOrDefault(false))
            .put("in_call", runCatching { CallManager.inCall.value }.getOrDefault(false))
            // WHICH session, and what this leg last applied. `in_call` alone cannot distinguish a
            // leg that ignored the teardown from one that is in a DIFFERENT session than the one
            // that ended — and every handler here is gated on the session id matching.
            .put("session", runCatching { CallManager.qaSessionId }.getOrDefault(""))
            .put("last_event", runCatching { CallManager.qaLastCallEvent }.getOrDefault("?"))
            // What we ASKED for and what the OS GRANTED, as two fields — they agree until the
            // routing is broken, and then the pair names the failure instead of hiding it.
            .put("speaker_on", runCatching { CallManager.speakerOn.value }.getOrDefault(false))
            .put("audio_route", runCatching { CallManager.qaAudioRoute }.getOrDefault("?"))
            // What the hardware even OFFERS. Without it, "speaker-off did not reach the earpiece"
            // cannot be told apart from "this device has no earpiece" — which is every emulator.
            .put("audio_devices", runCatching { CallManager.qaAudioDevices }.getOrDefault("?"))
            // Who is in the call and what is arriving — Apple's vocabulary, so one test reads both.
            .put("video_on", runCatching { CallManager.cameraOn.value }.getOrDefault(false))
            .put("participants", JSONArray(runCatching { CallManager.participants.toList() }.getOrDefault(emptyList())))
            .put("remote_video_tracks", JSONArray(runCatching {
                CallManager.remoteVideo.filter { it.value != null && !CallManager.remoteCameraOff.contains(it.key) }.keys.toList()
            }.getOrDefault(emptyList())))
            // Peers who said their video slot is off: their tile shows an avatar, not their track.
            .put("remote_camera_off", JSONArray(runCatching { CallManager.remoteCameraOff.toList() }.getOrDefault(emptyList())))
            .put("peers", JSONObject(runCatching { CallManager.qaPeerIce }.getOrDefault(emptyMap()) as Map<*, *>)))
        o.put("circles", circles)
        o.put("emoji", runCatching { emojiSection(all) }.getOrElse { JSONObject().put("error", it.toString()) })
        // Relay-first media counters + the heavy-work gate (e2e `relayfirst` / `callgate`).
        val relayFirst = QaStats.relayFirst(ownPosts)
        o.put("relay_first", relayFirst)
        o.put("heavy_work", relayFirst.optJSONObject("heavy_work"))
        o.put("launch", QaStats.launch())
        o.put("relay_backoff", JSONObject()
            .put("pending_enrollment", JSONArray(runCatching { HavenNet.qaPendingEnrollment }.getOrDefault(emptyList())))
            .put("pending_enrollment_refusals", QaStats.count("pending_enrollment_refusals")))
        o.put("contacts", JSONArray(HavenNet.contacts.map { JSONObject().put("hex", it.idHex).put("name", it.name) }))
        // Per-relay view (e2e `multirelay`): URLs, token fingerprint, health, circles, HTTP outcomes.
        o.put("relay_stats", runCatching { HavenNet.qaRelayStats() }.getOrDefault(JSONArray()))
        o.put("relay_link", qaRelayLink)
        o.put("pair_answer", qaPairAnswer)
        o.put("enroll_pending", HavenNet.seedlessPendingRequest.value?.name ?: "")
        o.put("web_access", qaWebAccess)
        // Screen share (e2e `screenshare`): lifecycle, consent, FGS ordering, capture, sender, encoder.
        val fgsAt = QaStats.shareFgsReadyAtMs; val capAt = QaStats.shareCaptureStartAtMs
        o.put("screen_share", JSONObject()
            .put("state", runCatching { CallManager.qaScreenShareState }.getOrDefault("?"))
            .put("consent_result", QaStats.shareConsent)
            .put("consent_attempts", QaStats.shareConsentAttempts)
            .put("attempts", QaStats.shareAttempts)
            .put("fgs_ready", QaStats.shareFgsReady ?: JSONObject.NULL)
            .put("fgs_ready_ms", QaStats.shareFgsWaitMs)
            .put("fgs_ready_before_capture", QaStats.shareFgsReady == true && fgsAt > 0 && capAt > 0 && fgsAt <= capAt)
            .put("capture_w", QaStats.shareCaptureW)
            .put("capture_h", QaStats.shareCaptureH)
            .put("frames_captured", runCatching { CallManager.qaScreenFramesCaptured }.getOrDefault(0))
            .put("sender_params_ok", QaStats.shareSenderParamsOk ?: JSONObject.NULL)
            .put("encoders", JSONArray(QaStats.encoders()))
            .put("start_error", QaStats.shareStartError))
        // What the engine is HOLDING BACK. A short feed alone cannot distinguish "never arrived"
        // from "arrived and could not be opened", and those have opposite fixes — this leg once
        // read as a delivery failure while sitting on 8 parked envelopes.
        o.put("delivery", runCatching { JSONObject(social.diagDeliveryJson()) }.getOrNull())
        // Fork forensics — session-only chain, dump is the only window (see desktop twin).
        o.put("tree_chain", runCatching { org.json.JSONArray(social.debugTreeChainJson()) }.getOrNull())
        // Responsiveness counters — names shared with Apple, a contract with the e2e (docs/QA.md).
        o.put("perf", QaPerf.snapshot())
        // The honest-progress UI (sync pill, media transfers, wanted/received, history handoff) —
        // same field names as the Apple dump; schema in docs/QA.md ▸ "Progress fields".
        runCatching { HavenNet.qaProgressJson() }.getOrNull()?.let { prog ->
            for (k in prog.keys()) o.put(k, prog.get(k))
        }

        writeAtomically(dumpFile, o.toString())
    }

    /** tmp + rename in the SAME internal dir, retried, every failure logged WITH its exception
     *  (the harness greps `qa-dump write failed` out of logcat when a channel freezes) — see [QaFiles]. */
    private fun writeAtomically(dest: File, text: String) {
        val err = QaFiles.writeAtomically(dest, text) { attempt, e ->
            Log.w(TAG, "qa-dump write failed (${dest.name}, attempt $attempt): $e", e)
        }
        if (err != null) throw err
    }

    /** `image_b64` of an op as bytes (the harness ships fixtures inline). */
    private fun b64(cmd: JSONObject): ByteArray? =
        cmd.optString("image_b64").takeIf { it.isNotEmpty() }
            ?.let { runCatching { android.util.Base64.decode(it, android.util.Base64.DEFAULT) }.getOrNull() }

    /** Dump section `emoji`: set, inline-token resolution, reaction chips, motion state, last GIF. */
    private fun emojiSection(circles: List<uniffi.haven_ffi.CircleInfoFfi>): JSONObject {
        val set = ArrayList<CircleEmojiEntry>()
        val texts = ArrayList<Pair<String, String>>()
        val reactions = ArrayList<String>()
        for (c in circles) {
            set += CircleEmojiStore.entries(c.id)
            val items = runCatching {
                if (c.id.startsWith("dm:")) HavenNet.messages(c.id)
                else HavenNet.engine.feed(c.id, nowMs(), CircleSettings.retentionSecs(c.id))
            }.getOrDefault(emptyList())
            for (item in items) {
                if (item.unsent) continue
                texts += c.id to item.body
                reactions += item.reactions.map { it.emoji }
                for (cm in item.comments) { if (cm.unsent) continue; texts += c.id to cm.body; reactions += cm.reactions.map { it.emoji } }
            }
        }
        return EmojiDump.section(set, texts, reactions,
            resolves = { cid, name, ref8 -> CircleEmojiStore.resolve(cid, name, ref8) != null },
            motion = AnimationHost.qaSnapshot(), lastGif = EmojiLibrary.lastGif, lastOp = EmojiLibrary.lastOp,
            relayPacks = RelayEmojiPacks.qaSnapshot())
    }

    private fun postRow(item: uniffi.haven_ffi.FeedItemFfi, circleId: String): JSONObject {
        val real = realRefs(item.media)
        val reactions = JSONObject()
        for (r in item.reactions) reactions.put(r.emoji, r.count.toInt())
        val comments = JSONArray()
        for (cm in item.comments) {
            if (cm.unsent) continue
            comments.put(JSONObject().put("id", cm.id).put("body", cm.body))
        }
        return JSONObject()
            .put("id", item.id)
            .put("body", item.body)
            .put("circle", circleId)
            .put("story", item.story)
            .put("caption", if (item.story) item.body else JSONObject.NULL)
            .put("media_refs", JSONArray(real))
            .put("media_present", JSONArray(real.map { LocalMedia.has(it) }))
            // Companion MARKERS (`preview:`/`thumb:`/`poster:`/`orig:`) and whether the blobs they
            // name are here. Apple and desktop already report these; Android never did, and that
            // alone made every satellite assertion against this leg UNPASSABLE — the orchestrator
            // resolves a post's content ref THROUGH its `preview:` marker, so with no markers the
            // predicate is false no matter what the device actually holds.
            //
            // It read as a delivery failure for several runs while the dump showed, in the same
            // breath, `media_present=[true]` and `parked=0`: the photo was here the whole time.
            .put("media_markers", JSONArray(item.media.filter { LocalMedia.isSynthetic(it) }))
            .put("companions_present", JSONObject().apply {
                for (m in item.media) {
                    val companion = MediaVariants.parsePreview(m)?.second
                        ?: MediaVariants.parseThumb(m)?.second
                        ?: MediaVariants.parsePoster(m)?.second
                        ?: MediaVariants.parseOriginal(m)?.second
                    if (companion != null) put(companion, LocalMedia.has(companion))
                }
            })
            .put("reactions", reactions)
            .put("comments", comments)
    }

    /** Fetchable blobs only — `thumb:`/`poster:`-style markers aren't bytes and must not be able
     *  to fail the orchestrator's media-blob gate. */
    private fun realRefs(media: List<String>): List<String> = media.filter { !LocalMedia.isSynthetic(it) }
}
